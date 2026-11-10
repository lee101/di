const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const common = @import("common.zig");
const regex = @import("regex.zig");
const Ctx = common.Ctx;
const Stdio = common.Stdio;
const Alloc = std.mem.Allocator;

const Tk = enum { num, str, re, name, dollar, lp, rp, lb, rb, semi, comma, nl, plus, minus, star, eq, ne, lt, le, gt, ge, match, nomatch, not, andand, oror, assign, padd, psub, pmul, inc, dec, eof };
const Token = struct { k: Tk, s: []const u8 = "", n: f64 = 0 };

const Node = union(enum) {
    num: f64,
    str: []const u8,
    field: *Node,
    nr,
    nf,
    var_: usize,
    bin: struct { op: u8, a: *Node, b: *Node },
    neg: *Node,
    not: *Node,
    cmp: struct { op: Tk, a: *Node, b: *Node },
    match: struct { neg: bool, a: ?*Node, re: *regex.Regex },
    and_: struct { a: *Node, b: *Node },
    or_: struct { a: *Node, b: *Node },
    cat: struct { a: *Node, b: *Node },
    assign: struct { v: usize, op: u8, e: *Node },
    incdec: struct { v: usize, d: f64, pre: bool },
};

const Stmt = union(enum) { print: []const *Node, expr: *Node };
const Rule = struct { pat: ?*Node, body: ?[]const Stmt };

const Prog = struct {
    begin: []const Stmt = &.{},
    rules: []const Rule = &.{},
    end: []const Stmt = &.{},
    has_begin: bool = false,
    has_end: bool = false,
    nvars: usize = 0,
};

const Parser = struct {
    a: Alloc,
    src: []const u8,
    pos: usize = 0,
    tok: Token = .{ .k = .eof },
    prev_value: bool = false,
    names: std.ArrayList([]const u8) = .empty,
    opts: regex.Options,
    no_gt: bool = false,
    bad: bool = false,

    fn fail(self: *Parser) error{Unsupported} {
        self.bad = true;
        return error.Unsupported;
    }

    fn lex(self: *Parser) error{Unsupported}!void {
        const s = self.src;
        while (self.pos < s.len and (s[self.pos] == ' ' or s[self.pos] == '\t' or s[self.pos] == '\r')) self.pos += 1;
        if (self.pos >= s.len) {
            self.tok = .{ .k = .eof };
            return;
        }
        const c = s[self.pos];
        const start = self.pos;
        self.pos += 1;
        const nx: u8 = if (self.pos < s.len) s[self.pos] else 0;
        var k: Tk = undefined;
        switch (c) {
            '\n' => k = .nl,
            '#' => {
                while (self.pos < s.len and s[self.pos] != '\n') self.pos += 1;
                return self.lex();
            },
            '\\' => {
                if (nx == '\n') {
                    self.pos += 1;
                    return self.lex();
                }
                return self.fail();
            },
            '$' => k = .dollar,
            '(' => k = .lp,
            ')' => k = .rp,
            '{' => k = .lb,
            '}' => k = .rb,
            ';' => k = .semi,
            ',' => k = .comma,
            '+' => {
                if (nx == '+') {
                    self.pos += 1;
                    k = .inc;
                } else if (nx == '=') {
                    self.pos += 1;
                    k = .padd;
                } else k = .plus;
            },
            '-' => {
                if (nx == '-') {
                    self.pos += 1;
                    k = .dec;
                } else if (nx == '=') {
                    self.pos += 1;
                    k = .psub;
                } else k = .minus;
            },
            '*' => {
                if (nx == '=') {
                    self.pos += 1;
                    k = .pmul;
                } else if (nx == '*') return self.fail() else k = .star;
            },
            '=' => {
                if (nx == '=') {
                    self.pos += 1;
                    k = .eq;
                } else k = .assign;
            },
            '!' => {
                if (nx == '=') {
                    self.pos += 1;
                    k = .ne;
                } else if (nx == '~') {
                    self.pos += 1;
                    k = .nomatch;
                } else k = .not;
            },
            '<' => {
                if (nx == '=') {
                    self.pos += 1;
                    k = .le;
                } else k = .lt;
            },
            '>' => {
                if (nx == '=') {
                    self.pos += 1;
                    k = .ge;
                } else if (nx == '>') return self.fail() else k = .gt;
            },
            '~' => k = .match,
            '&' => {
                if (nx != '&') return self.fail();
                self.pos += 1;
                k = .andand;
            },
            '|' => {
                if (nx != '|') return self.fail();
                self.pos += 1;
                k = .oror;
            },
            '"' => {
                var buf: std.ArrayList(u8) = .empty;
                while (true) {
                    if (self.pos >= s.len or s[self.pos] == '\n') return self.fail();
                    const d = s[self.pos];
                    self.pos += 1;
                    if (d == '"') break;
                    if (d == '\\') {
                        if (self.pos >= s.len) return self.fail();
                        const e = s[self.pos];
                        self.pos += 1;
                        switch (e) {
                            'n' => buf.append(self.a, '\n') catch return self.fail(),
                            't' => buf.append(self.a, '\t') catch return self.fail(),
                            '\\' => buf.append(self.a, '\\') catch return self.fail(),
                            '"' => buf.append(self.a, '"') catch return self.fail(),
                            '/' => buf.append(self.a, '/') catch return self.fail(),
                            else => return self.fail(),
                        }
                    } else buf.append(self.a, d) catch return self.fail();
                }
                self.tok = .{ .k = .str, .s = buf.items };
                return;
            },
            '/' => {
                if (self.prev_value) return self.fail();
                var i = self.pos;
                while (i < s.len and s[i] != '/') : (i += 1) {
                    if (s[i] == '\n') return self.fail();
                    if (s[i] == '\\') {
                        i += 1;
                        if (i >= s.len or !std.ascii.isAscii(s[i]) or std.ascii.isAlphanumeric(s[i])) return self.fail();
                    }
                    if (s[i] == '[' or s[i] == '{') return self.fail();
                }
                if (i >= s.len) return self.fail();
                self.tok = .{ .k = .re, .s = s[self.pos..i] };
                self.pos = i + 1;
                return;
            },
            '0'...'9', '.' => {
                var i = self.pos;
                while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.')) i += 1;
                if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
                    var j = i + 1;
                    if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
                    if (j < s.len and std.ascii.isDigit(s[j])) {
                        while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
                        i = j;
                    }
                }
                if (i < s.len and (std.ascii.isAlphabetic(s[i]) or s[i] == '_')) return self.fail();
                const v = std.fmt.parseFloat(f64, s[start..i]) catch return self.fail();
                self.pos = i;
                self.tok = .{ .k = .num, .n = v };
                return;
            },
            'a'...'z', 'A'...'Z', '_' => {
                var i = self.pos;
                while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_')) i += 1;
                self.pos = i;
                self.tok = .{ .k = .name, .s = s[start..i] };
                return;
            },
            else => return self.fail(),
        }
        self.tok = .{ .k = k };
    }

    fn adv(self: *Parser) error{Unsupported}!void {
        self.prev_value = switch (self.tok.k) {
            .num, .str, .re, .name, .rp => true,
            else => false,
        };
        try self.lex();
    }

    fn node(self: *Parser, n: Node) error{Unsupported}!*Node {
        const p = self.a.create(Node) catch return self.fail();
        p.* = n;
        return p;
    }

    fn varIdx(self: *Parser, name: []const u8) error{Unsupported}!usize {
        const bad = [_][]const u8{ "BEGIN", "END", "if", "else", "while", "for", "do", "function", "func", "getline", "printf", "print", "delete", "in", "next", "nextfile", "exit", "return", "break", "continue", "length", "substr", "index", "split", "sub", "gsub", "match", "sprintf", "sin", "cos", "atan2", "exp", "log", "sqrt", "int", "rand", "srand", "tolower", "toupper", "system", "close", "fflush", "FS", "OFS", "ORS", "RS", "FNR", "FILENAME", "NR", "NF", "SUBSEP", "RSTART", "RLENGTH", "CONVFMT", "OFMT", "ENVIRON", "ARGV", "ARGC", "ERRNO", "RT", "IGNORECASE", "PROCINFO", "BEGINFILE", "ENDFILE" };
        for (bad) |b| if (std.mem.eql(u8, b, name)) return self.fail();
        for (self.names.items, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
        self.names.append(self.a, name) catch return self.fail();
        return self.names.items.len - 1;
    }

    fn compileRe(self: *Parser, pat: []const u8) error{Unsupported}!*regex.Regex {
        var unesc: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < pat.len) : (i += 1) {
            if (pat[i] == '\\' and i + 1 < pat.len and pat[i + 1] == '/') {
                i += 1;
                unesc.append(self.a, '/') catch return self.fail();
            } else unesc.append(self.a, pat[i]) catch return self.fail();
        }
        const re = regex.Regex.compile(self.a, &.{unesc.items}, self.opts) catch return self.fail();
        if (self.opts.unicode != .none and re.sensitive) return self.fail();
        return re;
    }

    fn primary(self: *Parser) error{Unsupported}!*Node {
        const t = self.tok;
        switch (t.k) {
            .num => {
                try self.adv();
                return self.node(.{ .num = t.n });
            },
            .str => {
                try self.adv();
                return self.node(.{ .str = t.s });
            },
            .re => {
                try self.adv();
                return self.node(.{ .match = .{ .neg = false, .a = null, .re = try self.compileRe(t.s) } });
            },
            .dollar => {
                try self.adv();
                const inner = try self.primary();
                return self.node(.{ .field = inner });
            },
            .lp => {
                const sv = self.no_gt;
                self.no_gt = false;
                try self.adv();
                const e = try self.expr();
                if (self.tok.k != .rp) return self.fail();
                self.no_gt = sv;
                try self.adv();
                return e;
            },
            .minus => {
                try self.adv();
                return self.node(.{ .neg = try self.unary() });
            },
            .plus => {
                try self.adv();
                return self.unary();
            },
            .not => {
                try self.adv();
                return self.node(.{ .not = try self.unary() });
            },
            .inc, .dec => {
                try self.adv();
                if (self.tok.k != .name) return self.fail();
                const v = try self.varIdx(self.tok.s);
                try self.adv();
                return self.node(.{ .incdec = .{ .v = v, .d = if (t.k == .inc) 1 else -1, .pre = true } });
            },
            .name => {
                if (std.mem.eql(u8, t.s, "NR")) {
                    try self.adv();
                    return self.node(.nr);
                }
                if (std.mem.eql(u8, t.s, "NF")) {
                    try self.adv();
                    return self.node(.nf);
                }
                const v = try self.varIdx(t.s);
                try self.adv();
                if (self.tok.k == .lp) return self.fail();
                switch (self.tok.k) {
                    .inc, .dec => {
                        const d: f64 = if (self.tok.k == .inc) 1 else -1;
                        try self.adv();
                        return self.node(.{ .incdec = .{ .v = v, .d = d, .pre = false } });
                    },
                    .assign, .padd, .psub, .pmul => {
                        const op: u8 = switch (self.tok.k) {
                            .assign => '=',
                            .padd => '+',
                            .psub => '-',
                            else => '*',
                        };
                        try self.adv();
                        const e = try self.ternaryFree();
                        return self.node(.{ .assign = .{ .v = v, .op = op, .e = e } });
                    },
                    else => return self.node(.{ .var_ = v }),
                }
            },
            else => return self.fail(),
        }
    }

    fn unary(self: *Parser) error{Unsupported}!*Node {
        return self.primary();
    }

    fn mul(self: *Parser) error{Unsupported}!*Node {
        var l = try self.unary();
        while (self.tok.k == .star) {
            try self.adv();
            const r = try self.unary();
            l = try self.node(.{ .bin = .{ .op = '*', .a = l, .b = r } });
        }
        return l;
    }

    fn add(self: *Parser) error{Unsupported}!*Node {
        var l = try self.mul();
        while (self.tok.k == .plus or self.tok.k == .minus) {
            const op: u8 = if (self.tok.k == .plus) '+' else '-';
            try self.adv();
            const r = try self.mul();
            l = try self.node(.{ .bin = .{ .op = op, .a = l, .b = r } });
        }
        return l;
    }

    fn startsTerm(self: *Parser) bool {
        return switch (self.tok.k) {
            .num, .str, .dollar, .lp, .name, .not, .inc, .dec => true,
            else => false,
        };
    }

    fn concat(self: *Parser) error{Unsupported}!*Node {
        var l = try self.add();
        while (self.startsTerm() and self.tok.k != .not) {
            const r = try self.add();
            l = try self.node(.{ .cat = .{ .a = l, .b = r } });
        }
        return l;
    }

    fn comparison(self: *Parser) error{Unsupported}!*Node {
        const l = try self.concat();
        switch (self.tok.k) {
            .eq, .ne, .lt, .le, .ge => {},
            .gt => if (self.no_gt) return l,
            .match, .nomatch => {
                const neg = self.tok.k == .nomatch;
                try self.adv();
                if (self.tok.k != .re) return self.fail();
                const re = try self.compileRe(self.tok.s);
                try self.adv();
                return self.node(.{ .match = .{ .neg = neg, .a = l, .re = re } });
            },
            else => return l,
        }
        const op = self.tok.k;
        try self.adv();
        const r = try self.concat();
        return self.node(.{ .cmp = .{ .op = op, .a = l, .b = r } });
    }

    fn andExpr(self: *Parser) error{Unsupported}!*Node {
        var l = try self.comparison();
        while (self.tok.k == .andand) {
            try self.adv();
            const r = try self.comparison();
            l = try self.node(.{ .and_ = .{ .a = l, .b = r } });
        }
        return l;
    }

    fn expr(self: *Parser) error{Unsupported}!*Node {
        var l = try self.andExpr();
        while (self.tok.k == .oror) {
            try self.adv();
            const r = try self.andExpr();
            l = try self.node(.{ .or_ = .{ .a = l, .b = r } });
        }
        return l;
    }

    fn ternaryFree(self: *Parser) error{Unsupported}!*Node {
        return self.expr();
    }

    fn skipTerm(self: *Parser) error{Unsupported}!void {
        while (self.tok.k == .nl or self.tok.k == .semi) try self.adv();
    }

    fn stmts(self: *Parser) error{Unsupported}![]const Stmt {
        var list: std.ArrayList(Stmt) = .empty;
        try self.skipTerm();
        while (self.tok.k != .rb) {
            if (self.tok.k == .eof) return self.fail();
            if (self.tok.k == .name and std.mem.eql(u8, self.tok.s, "print")) {
                try self.adv();
                var items: std.ArrayList(*Node) = .empty;
                const sv = self.no_gt;
                self.no_gt = true;
                defer self.no_gt = sv;
                if (self.tok.k != .semi and self.tok.k != .nl and self.tok.k != .rb) {
                    while (true) {
                        items.append(self.a, try self.expr()) catch return self.fail();
                        if (self.tok.k == .comma) {
                            try self.adv();
                            continue;
                        }
                        break;
                    }
                }
                list.append(self.a, .{ .print = items.items }) catch return self.fail();
            } else {
                const e = try self.expr();
                list.append(self.a, .{ .expr = e }) catch return self.fail();
            }
            if (self.tok.k != .semi and self.tok.k != .nl and self.tok.k != .rb) return self.fail();
            try self.skipTerm();
        }
        return list.items;
    }

    fn program(self: *Parser) error{Unsupported}!Prog {
        var p: Prog = .{};
        var rules: std.ArrayList(Rule) = .empty;
        try self.lex();
        try self.skipTerm();
        while (self.tok.k != .eof) {
            if (self.tok.k == .name and (std.mem.eql(u8, self.tok.s, "BEGIN") or std.mem.eql(u8, self.tok.s, "END"))) {
                const is_begin = self.tok.s[0] == 'B';
                try self.adv();
                if (self.tok.k != .lb) return self.fail();
                try self.adv();
                const body = try self.stmts();
                try self.adv();
                if (is_begin) {
                    if (p.has_begin) return self.fail();
                    p.begin = body;
                    p.has_begin = true;
                } else {
                    if (p.has_end) return self.fail();
                    p.end = body;
                    p.has_end = true;
                }
            } else {
                var pat: ?*Node = null;
                if (self.tok.k != .lb) pat = try self.expr();
                var body: ?[]const Stmt = null;
                if (self.tok.k == .lb) {
                    try self.adv();
                    body = try self.stmts();
                    try self.adv();
                }
                rules.append(self.a, .{ .pat = pat, .body = body }) catch return self.fail();
            }
            try self.skipTerm();
        }
        p.rules = rules.items;
        p.nvars = self.names.items.len;
        return p;
    }
};

const Kind = enum { uninit, num, str, strnum };
const Val = struct { kind: Kind = .uninit, n: f64 = 0, s: []const u8 = "" };

fn lookNumeric(s: []const u8) ?f64 {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n')) i += 1;
    var e = s.len;
    while (e > i and (s[e - 1] == ' ' or s[e - 1] == '\t' or s[e - 1] == '\n')) e -= 1;
    if (i >= e) return null;
    const body = s[i..e];
    const j = numPrefix(body);
    if (j == 0 or j != body.len) return null;
    return std.fmt.parseFloat(f64, body) catch null;
}

fn numPrefix(s: []const u8) usize {
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    const ds = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    var digits = i - ds;
    if (i < s.len and s[i] == '.') {
        i += 1;
        const fs = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        digits += i - fs;
    }
    if (digits == 0) return 0;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var k = i + 1;
        if (k < s.len and (s[k] == '+' or s[k] == '-')) k += 1;
        if (k < s.len and std.ascii.isDigit(s[k])) {
            while (k < s.len and std.ascii.isDigit(s[k])) k += 1;
            i = k;
        }
    }
    return i;
}

fn strToNum(s: []const u8) f64 {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n')) i += 1;
    const rest = s[i..];
    const j = numPrefix(rest);
    if (j == 0) return 0;
    return std.fmt.parseFloat(f64, rest[0..j]) catch 0;
}

fn fmtNum(a: Alloc, v: f64) ![]const u8 {
    if (std.math.isNan(v) or std.math.isInf(v)) return error.Unsupported;
    if (v == @floor(v)) {
        if (@abs(v) < 1e18) return std.fmt.allocPrint(a, "{d}", .{@as(i64, @intFromFloat(v))});
        return std.fmt.allocPrint(a, "{d:.0}", .{v});
    }
    var tmp: [64]u8 = undefined;
    const e = std.fmt.bufPrint(&tmp, "{e:.5}", .{v}) catch return error.Unsupported;
    var neg = false;
    var body: []const u8 = e;
    if (body[0] == '-') {
        neg = true;
        body = body[1..];
    }
    const epos = std.mem.findScalar(u8, body, 'e') orelse return error.Unsupported;
    const exp = std.fmt.parseInt(i32, body[epos + 1 ..], 10) catch return error.Unsupported;
    var digits: [6]u8 = undefined;
    var nd: usize = 0;
    for (body[0..epos]) |c| if (c != '.') {
        digits[nd] = c;
        nd += 1;
    };
    var out: std.ArrayList(u8) = .empty;
    if (neg) try out.append(a, '-');
    var last: usize = nd;
    while (last > 1 and digits[last - 1] == '0') last -= 1;
    if (exp < -4 or exp >= 6) {
        try out.append(a, digits[0]);
        if (last > 1) {
            try out.append(a, '.');
            try out.appendSlice(a, digits[1..last]);
        }
        const ea: u32 = @intCast(if (exp < 0) -exp else exp);
        try out.append(a, 'e');
        try out.append(a, if (exp < 0) '-' else '+');
        if (ea < 10) try out.append(a, '0');
        const es = try std.fmt.allocPrint(a, "{d}", .{ea});
        try out.appendSlice(a, es);
    } else if (exp >= 0) {
        const ip: usize = @intCast(exp + 1);
        var k: usize = 0;
        while (k < ip) : (k += 1) try out.append(a, if (k < nd) digits[k] else '0');
        if (last > ip) {
            try out.append(a, '.');
            try out.appendSlice(a, digits[ip..last]);
        }
    } else {
        try out.appendSlice(a, "0.");
        var z: i32 = -exp - 1;
        while (z > 0) : (z -= 1) try out.append(a, '0');
        try out.appendSlice(a, digits[0..last]);
    }
    return out.items;
}

const Interp = struct {
    a: Alloc,
    prog: *const Prog,
    vars: []Val,
    out: *Io.Writer,
    sep: ?u8,
    nr: f64 = 0,
    fnr: f64 = 0,
    fname: []const u8 = "",
    keep: std.ArrayList(u8) = .empty,
    line: []const u8 = "",
    fields: std.ArrayList([]const u8) = .empty,
    split_done: bool = false,
    scratch: std.heap.ArenaAllocator,

    fn split(self: *Interp) !void {
        if (self.split_done) return;
        self.split_done = true;
        self.fields.clearRetainingCapacity();
        const l = self.line;
        if (self.sep) |c| {
            if (l.len == 0) return;
            var it = std.mem.splitScalar(u8, l, c);
            while (it.next()) |f| try self.fields.append(self.a, f);
        } else {
            var i: usize = 0;
            while (true) {
                while (i < l.len and (l[i] == ' ' or l[i] == '\t' or l[i] == '\n')) i += 1;
                if (i >= l.len) break;
                const s = i;
                while (i < l.len and l[i] != ' ' and l[i] != '\t' and l[i] != '\n') i += 1;
                try self.fields.append(self.a, l[s..i]);
            }
        }
    }

    fn fieldVal(self: *Interp, idx: f64) !Val {
        if (idx < 0) return error.FieldNeg;
        if (idx != @floor(idx)) return error.Unsupported;
        const k: usize = @intFromFloat(idx);
        if (k == 0) return self.strnum(self.line);
        try self.split();
        if (k > self.fields.items.len) return .{ .kind = .str, .s = "" };
        return self.strnum(self.fields.items[k - 1]);
    }

    fn strnum(_: *Interp, s: []const u8) Val {
        if (lookNumeric(s)) |n| return .{ .kind = .strnum, .n = n, .s = s };
        return .{ .kind = .str, .s = s };
    }

    fn toNum(v: Val) f64 {
        return switch (v.kind) {
            .uninit => 0,
            .num, .strnum => v.n,
            .str => strToNum(v.s),
        };
    }

    fn toStr(self: *Interp, v: Val) ![]const u8 {
        return switch (v.kind) {
            .uninit => "",
            .num => try fmtNum(self.scratch.allocator(), v.n),
            .str, .strnum => v.s,
        };
    }

    fn truthy(v: Val) bool {
        return switch (v.kind) {
            .uninit => false,
            .num, .strnum => v.n != 0,
            .str => v.s.len > 0,
        };
    }

    fn eval(self: *Interp, n: *const Node) anyerror!Val {
        switch (n.*) {
            .num => |v| return .{ .kind = .num, .n = v },
            .str => |s| return .{ .kind = .str, .s = s },
            .nr => return .{ .kind = .num, .n = self.nr },
            .nf => {
                try self.split();
                return .{ .kind = .num, .n = @floatFromInt(self.fields.items.len) };
            },
            .var_ => |i| return self.vars[i],
            .field => |e| {
                const iv = try self.eval(e);
                return self.fieldVal(toNum(iv));
            },
            .bin => |b| {
                const x = toNum(try self.eval(b.a));
                const y = toNum(try self.eval(b.b));
                return .{ .kind = .num, .n = switch (b.op) {
                    '+' => x + y,
                    '-' => x - y,
                    else => x * y,
                } };
            },
            .neg => |e| return .{ .kind = .num, .n = -toNum(try self.eval(e)) },
            .not => |e| return .{ .kind = .num, .n = if (truthy(try self.eval(e))) 0 else 1 },
            .and_ => |b| return .{ .kind = .num, .n = if (truthy(try self.eval(b.a)) and truthy(try self.eval(b.b))) 1 else 0 },
            .or_ => |b| return .{ .kind = .num, .n = if (truthy(try self.eval(b.a)) or truthy(try self.eval(b.b))) 1 else 0 },
            .cat => |b| {
                const x = try self.toStr(try self.eval(b.a));
                const y = try self.toStr(try self.eval(b.b));
                const r = try std.mem.concat(self.scratch.allocator(), u8, &.{ x, y });
                return .{ .kind = .str, .s = r };
            },
            .match => |m| {
                const s = if (m.a) |e| try self.toStr(try self.eval(e)) else self.line;
                const hit = m.re.find(s, 0) != null;
                return .{ .kind = .num, .n = if (hit != m.neg) 1 else 0 };
            },
            .cmp => |c| {
                const x = try self.eval(c.a);
                const y = try self.eval(c.b);
                const xnum = x.kind == .num or x.kind == .strnum or x.kind == .uninit;
                const ynum = y.kind == .num or y.kind == .strnum or y.kind == .uninit;
                var ord: std.math.Order = undefined;
                if (xnum and ynum) {
                    const p = toNum(x);
                    const q = toNum(y);
                    if (std.math.isNan(p) or std.math.isNan(q)) return error.Unsupported;
                    ord = std.math.order(p, q);
                } else {
                    ord = std.mem.order(u8, try self.toStr(x), try self.toStr(y));
                }
                const r = switch (c.op) {
                    .eq => ord == .eq,
                    .ne => ord != .eq,
                    .lt => ord == .lt,
                    .le => ord != .gt,
                    .gt => ord == .gt,
                    else => ord != .lt,
                };
                return .{ .kind = .num, .n = if (r) 1 else 0 };
            },
            .assign => |as| {
                const rhs = try self.eval(as.e);
                const cur = toNum(self.vars[as.v]);
                const nv: Val = switch (as.op) {
                    '=' => switch (rhs.kind) {
                        .str, .strnum => .{ .kind = rhs.kind, .n = rhs.n, .s = try self.a.dupe(u8, rhs.s) },
                        else => rhs,
                    },
                    '+' => .{ .kind = .num, .n = cur + toNum(rhs) },
                    '-' => .{ .kind = .num, .n = cur - toNum(rhs) },
                    else => .{ .kind = .num, .n = cur * toNum(rhs) },
                };
                self.vars[as.v] = nv;
                return nv;
            },
            .incdec => |d| {
                const old = toNum(self.vars[d.v]);
                self.vars[d.v] = .{ .kind = .num, .n = old + d.d };
                return .{ .kind = .num, .n = if (d.pre) old + d.d else old };
            },
        }
    }

    fn exec(self: *Interp, body: []const Stmt) !void {
        for (body) |st| {
            switch (st) {
                .expr => |e| _ = try self.eval(e),
                .print => |items| {
                    if (items.len == 0) {
                        try common.put(self.out, self.line);
                    } else for (items, 0..) |it, i| {
                        if (i > 0) try common.putByte(self.out, ' ');
                        try common.put(self.out, try self.toStr(try self.eval(it)));
                    }
                    try common.putByte(self.out, '\n');
                },
            }
        }
        _ = self.scratch.reset(.retain_capacity);
    }
};

const Cli = struct { prog: []const u8, sep: ?u8, files: []const []const u8 };

fn parseCli(a: Alloc, argv: []const []const u8) ?Cli {
    var sep: ?u8 = null;
    var i: usize = 1;
    var prog: ?[]const u8 = null;
    while (i < argv.len) : (i += 1) {
        const x = argv[i];
        if (x.len >= 2 and x[0] == '-' and x[1] == 'F') {
            const v = if (x.len > 2) x[2..] else blk: {
                i += 1;
                if (i >= argv.len) return null;
                break :blk argv[i];
            };
            if (std.mem.eql(u8, v, "\\t")) {
                sep = '\t';
            } else if (v.len == 1 and v[0] != ' ' and v[0] != '\\' and v[0] != 't') {
                sep = v[0];
            } else return null;
        } else if (std.mem.eql(u8, x, "--")) {
            i += 1;
            break;
        } else if (x.len > 0 and x[0] == '-' and x.len > 1) {
            return null;
        } else break;
    }
    if (i >= argv.len) return null;
    prog = argv[i];
    i += 1;
    var files: std.ArrayList([]const u8) = .empty;
    while (i < argv.len) : (i += 1) {
        const f = argv[i];
        if (std.mem.findScalar(u8, f, '=') != null) {
            const eq = std.mem.findScalar(u8, f, '=').?;
            if (eq > 0 and (std.ascii.isAlphabetic(f[0]) or f[0] == '_')) return null;
        }
        files.append(a, f) catch return null;
    }
    return .{ .prog = prog.?, .sep = sep, .files = files.items };
}

fn parseProg(a: Alloc, src: []const u8, env: ?*const common.EnvView) ?struct { p: Prog, names: usize } {
    const utf8 = if (env) |e| common.isUtf8Locale(e) else false;
    if (env) |e| if (common.ctypeKind(e) == .other) return null;
    var ps: Parser = .{ .a = a, .src = src, .opts = .{ .syntax = .ere, .unicode = if (utf8) .glibc else .none, .line_mode = true } };
    const p = ps.program() catch return null;
    return .{ .p = p, .names = ps.names.items.len };
}

pub fn supports(argv: []const []const u8) bool {
    return check(argv, null);
}

pub fn supportsEnv(env: *const common.EnvView, argv: []const []const u8) bool {
    return check(argv, env);
}

fn check(argv: []const []const u8, env: ?*const common.EnvView) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cli = parseCli(a, argv) orelse return false;
    _ = parseProg(a, cli.prog, env) orelse return false;
    if (std.mem.findScalar(u8, cli.prog, '\n') != null) return false;
    return true;
}

var gawk_cache: ?bool = null;

fn isGawk() bool {
    if (gawk_cache) |c| return c;
    var cur: [256]u8 = undefined;
    var path: []const u8 = "/usr/bin/awk";
    var hops: usize = 0;
    var r = false;
    var bufs: [2][256]u8 = undefined;
    while (hops < 6) : (hops += 1) {
        var z: [257]u8 = undefined;
        @memcpy(z[0..path.len], path);
        z[path.len] = 0;
        const rc = linux.readlink(@ptrCast(&z), &bufs[hops & 1], 255);
        if (linux.errno(rc) != .SUCCESS) break;
        const t = bufs[hops & 1][0..rc];
        if (t.len > 0 and t[0] == '/') {
            @memcpy(cur[0..t.len], t);
            path = cur[0..t.len];
        } else {
            const slash = std.mem.findScalarLast(u8, path, '/') orelse 0;
            const n = slash + 1 + t.len;
            if (n > cur.len) break;
            var tmp: [256]u8 = undefined;
            @memcpy(tmp[0 .. slash + 1], path[0 .. slash + 1]);
            @memcpy(tmp[slash + 1 ..][0..t.len], t);
            @memcpy(cur[0..n], tmp[0..n]);
            path = cur[0..n];
        }
    }
    r = std.mem.endsWith(u8, path, "/gawk");
    gawk_cache = r;
    return r;
}

pub fn supportsFs(cwd: []const u8, env: *const common.EnvView, argv: []const []const u8) bool {
    _ = env;
    if (!isGawk()) return false;
    var buf: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const cli = parseCli(fba.allocator(), argv) orelse return false;
    for (cli.files) |f| {
        if (std.mem.eql(u8, f, "-")) continue;
        var z: [common.path_max + 1]u8 = undefined;
        var pb: [common.path_max]u8 = undefined;
        const full = common.joinCwd(&pb, cwd, f) catch return false;
        if (full.len >= z.len) return false;
        @memcpy(z[0..full.len], full);
        z[full.len] = 0;
        var sx: linux.Statx = undefined;
        const rc = linux.statx(linux.AT.FDCWD, @ptrCast(&z), 0, .{ .TYPE = true, .MODE = true }, &sx);
        if (linux.errno(rc) != .SUCCESS or sx.mode & 0o170000 != 0o100000) return false;
        const orc = linux.open(@ptrCast(&z), .{ .ACCMODE = .RDONLY }, 0);
        if (linux.errno(orc) != .SUCCESS) return false;
        _ = linux.close(@intCast(orc));
    }
    return true;
}

const FatalCtx = struct { fname: []const u8 = "", fnr: u64 = 0 };
var fatal_ctx: FatalCtx = .{};

pub fn run(ctx: *Ctx, argv: []const []const u8, io: Stdio) u8 {
    return runImpl(ctx, argv, io) catch |e| switch (e) {
        error.WriteFailed => common.exit_sigpipe,
        error.FieldNeg => blk: {
            io.out.flush() catch {};
            if (fatal_ctx.fname.len > 0) {
                common.errFmt(io, argv[0], "cmd. line:1: (FILENAME={s} FNR={d}) fatal: attempt to access field -1", .{ fatal_ctx.fname, fatal_ctx.fnr });
            } else common.errFmt(io, argv[0], "cmd. line:1: fatal: attempt to access field -1", .{});
            break :blk 2;
        },
        else => common.finish(e, "awk", io),
    };
}

fn runImpl(ctx: *Ctx, argv: []const []const u8, io: Stdio) !u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const cli = parseCli(a, argv) orelse return 2;
    const pp = parseProg(a, cli.prog, ctx.env) orelse return 2;
    const prog = pp.p;
    const vars = try a.alloc(Val, pp.names);
    @memset(vars, .{});
    var it: Interp = .{ .a = a, .prog = &prog, .vars = vars, .out = io.out, .sep = cli.sep, .scratch = std.heap.ArenaAllocator.init(ctx.alloc) };
    defer it.scratch.deinit();
    try it.exec(prog.begin);
    if (prog.rules.len > 0 or prog.has_end) {
        const files: []const []const u8 = if (cli.files.len == 0) &.{"-"} else cli.files;
        fatal_ctx = .{};
        for (files) |f| {
            it.fnr = 0;
            fatal_ctx.fname = f;
            var inp: common.Input = .{};
            inp.open(ctx, io, f) catch {
                common.errFmt(io, "awk", "fatal: cannot open file `{s}' for reading: No such file or directory", .{f});
                return 2;
            };
            defer inp.close();
            var lr = common.LineReader.init(ctx.alloc, inp.r, '\n');
            defer lr.deinit();
            while (try lr.next()) |ln| {
                it.nr += 1;
                it.fnr += 1;
                fatal_ctx.fnr = @intFromFloat(it.fnr);
                if (prog.has_end) {
                    it.keep.clearRetainingCapacity();
                    try it.keep.appendSlice(a, ln.bytes);
                    it.line = it.keep.items;
                } else it.line = ln.bytes;
                it.split_done = false;
                for (prog.rules) |rule| {
                    if (rule.pat) |p| if (!Interp.truthy(try it.eval(p))) continue;
                    if (rule.body) |b| try it.exec(b) else {
                        try common.put(io.out, it.line);
                        try common.putByte(io.out, '\n');
                    }
                }
            }
        }
        try it.exec(prog.end);
    }
    return 0;
}

fn tcase(argv: []const []const u8, input: []const u8, want: []const u8) !void {
    return common.expectRun(run, argv, input, want, 0);
}

test "awk" {
    try tcase(&.{ "awk", "{print $2}" }, "a b c\nd e\n", "b\ne\n");
    try tcase(&.{ "awk", "-F,", "{s+=$2} END{print s}" }, "a,1\nb,2.5\n", "3.5\n");
    try tcase(&.{ "awk", "NR==2" }, "x\ny\nz\n", "y\n");
    try tcase(&.{ "awk", "/b/{print NR\":\"$0}" }, "abc\nxyz\nb\n", "1:abc\n3:b\n");
}
