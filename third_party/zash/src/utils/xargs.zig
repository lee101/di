const std = @import("std");
const Io = std.Io;
const common = @import("common.zig");
const registry = @import("registry.zig");
const Ctx = common.Ctx;
const Stdio = common.Stdio;
const Alloc = std.mem.Allocator;

const default_limit: usize = 131072;

const specs = [_]common.OptSpec{
    .{ .id = 'n', .short = 'n', .long = "max-args", .arg = .required },
    .{ .id = 'I', .short = 'I', .arg = .required },
    .{ .id = 'I', .long = "replace", .arg = .required },
    .{ .id = '0', .short = '0', .long = "null" },
    .{ .id = 'r', .short = 'r', .long = "no-run-if-empty" },
    .{ .id = 'P', .short = 'P', .long = "max-procs", .arg = .required },
    .{ .id = 'd', .short = 'd', .long = "delimiter", .arg = .required },
    .{ .id = 's', .short = 's', .long = "max-chars", .arg = .required },
};

const Opts = struct {
    max_args: usize = 0,
    repl: ?[]const u8 = null,
    null_sep: bool = false,
    no_run_empty: bool = false,
    delim: ?u8 = null,
    limit: usize = default_limit,
    cmd: []const []const u8 = &.{},
};

fn parseDelim(s: []const u8) ?u8 {
    if (s.len == 1) return s[0];
    if (s.len == 2 and s[0] == '\\') return switch (s[1]) {
        'n' => '\n',
        't' => '\t',
        '0' => 0,
        '\\' => '\\',
        'a' => 7,
        'b' => 8,
        'f' => 12,
        'r' => '\r',
        'v' => 11,
        else => null,
    };
    return null;
}

fn parseOpts(argv: []const []const u8, err: ?*Io.Writer) ?Opts {
    var o: Opts = .{};
    var p = common.Parser.init(argv, &specs, err);
    p.posix = true;
    var cmd_start: usize = argv.len;
    var seen: usize = 0;
    while (true) {
        const it = (p.next() catch return null) orelse break;
        switch (it) {
            .operand => {
                seen += 1;
                cmd_start = p.i - 1;
                break;
            },
            .opt => |m| switch (m.id) {
                'n' => {
                    const v = common.parseUint(m.arg.?) orelse return null;
                    if (v == 0 or v > 1 << 30) return null;
                    o.max_args = @intCast(v);
                },
                'I' => {
                    if (m.arg.?.len == 0) return null;
                    o.repl = m.arg.?;
                },
                '0' => o.null_sep = true,
                'r' => o.no_run_empty = true,
                'P' => {
                    const v = common.parseUint(m.arg.?) orelse return null;
                    if (v != 1) return null;
                },
                'd' => o.delim = parseDelim(m.arg.?) orelse return null,
                's' => {
                    const v = common.parseUint(m.arg.?) orelse return null;
                    if (v < 128 or v > default_limit) return null;
                    o.limit = @intCast(v);
                },
                else => unreachable,
            },
        }
    }
    if (o.null_sep and o.delim != null) return null;
    if (o.repl != null and (o.max_args != 0 or o.delim != null and false)) return null;
    o.cmd = argv[cmd_start..];
    return o;
}

fn cmdName(o: Opts) []const u8 {
    return if (o.cmd.len > 0) o.cmd[0] else "echo";
}

pub fn supports(argv: []const []const u8) bool {
    const o = parseOpts(argv, null) orelse return false;
    const name = cmdName(o);
    if (std.mem.eql(u8, name, "echo")) return true;
    if (std.mem.eql(u8, name, "xargs")) return false;
    var buf: [64][]const u8 = undefined;
    if (o.cmd.len + 1 > buf.len) return false;
    for (o.cmd, 0..) |a, i| {
        if (o.repl) |r| {
            if (std.mem.find(u8, a, r) != null) return false;
        }
        buf[i] = a;
    }
    buf[o.cmd.len] = "x";
    return registry.supports(buf[0 .. o.cmd.len + 1]);
}

const Runner = struct {
    ctx: *Ctx,
    io: Stdio,
    o: Opts,
    initial: std.ArrayList([]const u8) = .empty,
    initial_chars: usize = 0,
    batch: std.ArrayList([]u8) = .empty,
    chars: usize = 0,
    status: u8 = 0,
    stop: ?u8 = null,
    ran: bool = false,

    fn call(self: *Runner, argv: []const []const u8) common.IoError!void {
        self.ran = true;
        var empty: Io.Reader = .fixed("");
        const name = argv[0];
        var st: u8 = undefined;
        if (std.mem.eql(u8, name, "echo") and registry.lookup("echo") == null) {
            st = echoRun(self.io.out, argv[1..]) catch return error.WriteFailed;
        } else {
            const f = registry.lookup(name) orelse return error.WriteFailed;
            st = f(self.ctx, argv, .{ .in = &empty, .out = self.io.out, .err = self.io.err });
        }
        if (st == 0) return;
        if (st == common.exit_sigpipe) {
            common.errFmt(self.io, "xargs", "{s}: terminated by signal 13", .{name});
            self.stop = 125;
        } else if (st == 255) {
            common.errFmt(self.io, "xargs", "{s}: exited with status 255; aborting", .{name});
            self.stop = 124;
        } else self.status = 123;
    }

    fn flush(self: *Runner) common.IoError!void {
        if (self.stop != null) return;
        const a = self.ctx.alloc;
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(a);
        try args.appendSlice(a, self.initial.items);
        for (self.batch.items) |b| try args.append(a, b);
        try self.call(args.items);
        for (self.batch.items) |b| a.free(b);
        self.batch.clearRetainingCapacity();
        self.chars = self.initial_chars;
    }

    fn replaceRun(self: *Runner, value: []const u8) common.IoError!void {
        const a = self.ctx.alloc;
        const r = self.o.repl.?;
        var args: std.ArrayList([]const u8) = .empty;
        defer {
            for (args.items) |x| a.free(x);
            args.deinit(a);
        }
        for (self.initial.items) |arg| {
            const size = std.mem.replacementSize(u8, arg, r, value);
            const out = try a.alloc(u8, size);
            _ = std.mem.replace(u8, arg, r, value, out);
            try args.append(a, out);
        }
        try self.call(args.items);
    }

    fn item(self: *Runner, tok: []const u8) common.IoError!void {
        if (self.stop != null) return;
        const a = self.ctx.alloc;
        if (self.o.repl != null) return self.replaceRun(tok);
        if (self.batch.items.len > 0 and self.chars + tok.len + 1 > self.o.limit) try self.flush();
        if (self.stop != null) return;
        try self.batch.append(a, try a.dupe(u8, tok));
        self.chars += tok.len + 1;
        if (self.o.max_args != 0 and self.batch.items.len >= self.o.max_args) try self.flush();
    }
};

pub fn run(ctx: *Ctx, argv: []const []const u8, io: Stdio) u8 {
    return runImpl(ctx, argv, io) catch |e| common.finish(e, "xargs", io);
}

const Tk = enum { out, tok, sq, dq, bs };

fn runImpl(ctx: *Ctx, argv: []const []const u8, io: Stdio) common.IoError!u8 {
    const o = parseOpts(argv, io.err) orelse return 1;
    var r: Runner = .{ .ctx = ctx, .io = io, .o = o };
    const a = ctx.alloc;
    defer {
        for (r.batch.items) |b| a.free(b);
        r.batch.deinit(a);
        r.initial.deinit(a);
    }
    if (o.cmd.len == 0) {
        try r.initial.append(a, "echo");
        r.initial_chars = 5;
    } else for (o.cmd) |c| {
        try r.initial.append(a, c);
        r.initial_chars += c.len + 1;
    }
    r.chars = r.initial_chars;
    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(a);
    var state: Tk = .out;
    var any_item = false;
    const raw = o.null_sep or o.delim != null;
    const delim: u8 = if (o.null_sep) 0 else o.delim orelse 0;
    var line_start = true;
    while (try common.nextChunk(io.in)) |chunk| {
        for (chunk) |c| {
            if (r.stop != null) break;
            if (raw) {
                if (c == delim) {
                    try r.item(cur.items);
                    any_item = true;
                    cur.clearRetainingCapacity();
                } else try cur.append(a, c);
                continue;
            }
            switch (state) {
                .out, .tok => {
                    if (c == '\n') {
                        if (state == .tok) {
                            try r.item(cur.items);
                            any_item = true;
                            cur.clearRetainingCapacity();
                        }
                        state = .out;
                        line_start = true;
                    } else if ((c == ' ' or c == '\t') and (o.repl == null or line_start)) {
                        if (state == .tok) {
                            if (o.repl != null) {
                                try cur.append(a, c);
                            } else {
                                try r.item(cur.items);
                                any_item = true;
                                cur.clearRetainingCapacity();
                                state = .out;
                            }
                        }
                    } else if ((c == ' ' or c == '\t') and o.repl != null) {
                        try cur.append(a, c);
                        state = .tok;
                    } else {
                        line_start = false;
                        state = .tok;
                        switch (c) {
                            '\'' => state = .sq,
                            '"' => state = .dq,
                            '\\' => state = .bs,
                            else => try cur.append(a, c),
                        }
                    }
                },
                .sq, .dq => {
                    const q: u8 = if (state == .sq) '\'' else '"';
                    if (c == q) {
                        state = .tok;
                    } else if (c == '\n') {
                        if (r.batch.items.len > 0) try r.flush();
                        common.errFmt(io, "xargs", "unmatched {s} quote; by default quotes are special to xargs unless you use the -0 option", .{if (q == '"') "double" else "single"});
                        return 1;
                    } else try cur.append(a, c);
                },
                .bs => {
                    try cur.append(a, c);
                    state = .tok;
                },
            }
        }
        if (r.stop != null) break;
    }
    if (r.stop) |s| return s;
    if ((state == .sq or state == .dq) and cur.items.len == 0) state = .out;
    if (state == .bs) state = if (cur.items.len == 0) .out else .tok;
    switch (state) {
        .sq, .dq => {
            if (r.batch.items.len > 0) try r.flush();
            common.errFmt(io, "xargs", "unmatched {s} quote; by default quotes are special to xargs unless you use the -0 option", .{if (state == .dq) "double" else "single"});
            return 1;
        },
        else => {},
    }
    if (raw) {
        if (cur.items.len > 0) {
            try r.item(cur.items);
            any_item = true;
        }
    } else if (state == .tok and cur.items.len > 0) {
        try r.item(cur.items);
        any_item = true;
    }
    if (r.stop) |s| return s;
    if (o.repl != null) return r.status;
    if (r.batch.items.len > 0) try r.flush() else if (!any_item and !o.no_run_empty) try r.call(r.initial.items);
    if (r.stop) |s| return s;
    return r.status;
}

fn echoRun(w: *Io.Writer, args: []const []const u8) !u8 {
    var i: usize = 0;
    var nl = true;
    var esc = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (a.len < 2 or a[0] != '-') break;
        var ok = true;
        for (a[1..]) |c| if (c != 'n' and c != 'e' and c != 'E') {
            ok = false;
        };
        if (!ok) break;
        for (a[1..]) |c| switch (c) {
            'n' => nl = false,
            'e' => esc = true,
            else => esc = false,
        };
    }
    var first = true;
    while (i < args.len) : (i += 1) {
        if (!first) try w.writeByte(' ');
        first = false;
        const a = args[i];
        if (!esc) {
            try w.writeAll(a);
            continue;
        }
        var k: usize = 0;
        while (k < a.len) : (k += 1) {
            if (a[k] != '\\' or k + 1 >= a.len) {
                try w.writeByte(a[k]);
                continue;
            }
            k += 1;
            switch (a[k]) {
                'a' => try w.writeByte(7),
                'b' => try w.writeByte(8),
                'c' => return 0,
                'e' => try w.writeByte(27),
                'f' => try w.writeByte(12),
                'n' => try w.writeByte('\n'),
                'r' => try w.writeByte('\r'),
                't' => try w.writeByte('\t'),
                'v' => try w.writeByte(11),
                '\\' => try w.writeByte('\\'),
                '0' => {
                    var v: u32 = 0;
                    var d: usize = 0;
                    while (d < 3 and k + 1 < a.len and a[k + 1] >= '0' and a[k + 1] <= '7') : (d += 1) {
                        k += 1;
                        v = v * 8 + (a[k] - '0');
                    }
                    try w.writeByte(@truncate(v));
                },
                'x' => {
                    var v: u32 = 0;
                    var d: usize = 0;
                    while (d < 2 and k + 1 < a.len and std.ascii.isHex(a[k + 1])) : (d += 1) {
                        k += 1;
                        v = v * 16 + (std.fmt.charToDigit(a[k], 16) catch 0);
                    }
                    if (d == 0) {
                        try w.writeAll("\\x");
                    } else try w.writeByte(@truncate(v));
                },
                else => {
                    try w.writeByte('\\');
                    try w.writeByte(a[k]);
                },
            }
        }
    }
    if (nl) try w.writeByte('\n');
    return 0;
}
