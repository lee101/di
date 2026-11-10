const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const common = @import("common.zig");
const regex = @import("regex.zig");
const grep = @import("grep.zig");
const git = @import("git.zig");
const Ctx = common.Ctx;
const Stdio = common.Stdio;
const Alloc = std.mem.Allocator;

const specs = [_]common.OptSpec{
    .{ .id = 'n', .short = 'n', .long = "line-number" },
    .{ .id = 'N', .short = 'N', .long = "no-line-number" },
    .{ .id = 'l', .short = 'l', .long = "files-with-matches" },
    .{ .id = 'c', .short = 'c', .long = "count" },
    .{ .id = 'w', .short = 'w', .long = "word-regexp" },
    .{ .id = 'x', .short = 'x', .long = "line-regexp" },
    .{ .id = 'F', .short = 'F', .long = "fixed-strings" },
    .{ .id = 'i', .short = 'i', .long = "ignore-case" },
    .{ .id = 's', .short = 's', .long = "case-sensitive" },
    .{ .id = 'e', .short = 'e', .long = "regexp", .arg = .required },
    .{ .id = 'g', .short = 'g', .long = "glob", .arg = .required },
    .{ .id = 't', .short = 't', .long = "type", .arg = .required },
    .{ .id = 'H', .short = 'H', .long = "with-filename" },
    .{ .id = 'I', .short = 'I', .long = "no-filename" },
    .{ .id = 'A', .short = 'A', .long = "after-context", .arg = .required },
    .{ .id = 'B', .short = 'B', .long = "before-context", .arg = .required },
    .{ .id = 'C', .short = 'C', .long = "context", .arg = .required },
    .{ .id = 1000, .long = "no-heading" },
    .{ .id = 1001, .long = "sort", .arg = .required },
    .{ .id = 1002, .long = "files" },
    .{ .id = 1003, .long = "color", .arg = .required },
};

const type_table = [_]struct { name: []const u8, globs: []const []const u8 }{
    .{ .name = "c", .globs = &.{ "*.[chH]", "*.[chH].in", "*.cats" } },
    .{ .name = "cpp", .globs = &.{ "*.[ChH]", "*.[ChH].in", "*.[ch]pp", "*.[ch]pp.in", "*.[ch]xx", "*.[ch]xx.in", "*.cc", "*.cc.in", "*.hh", "*.hh.in", "*.inl" } },
    .{ .name = "css", .globs = &.{ "*.css", "*.scss" } },
    .{ .name = "go", .globs = &.{"*.go"} },
    .{ .name = "html", .globs = &.{ "*.ejs", "*.htm", "*.html" } },
    .{ .name = "java", .globs = &.{ "*.java", "*.jsp", "*.jspx", "*.properties" } },
    .{ .name = "js", .globs = &.{ "*.cjs", "*.js", "*.jsx", "*.mjs", "*.vue" } },
    .{ .name = "json", .globs = &.{ "*.json", "*.sarif", "composer.lock" } },
    .{ .name = "md", .globs = &.{ "*.markdown", "*.md", "*.mdown", "*.mdwn", "*.mdx", "*.mkd", "*.mkdn" } },
    .{ .name = "py", .globs = &.{ "*.py", "*.pyi" } },
    .{ .name = "rust", .globs = &.{"*.rs"} },
    .{ .name = "toml", .globs = &.{ "*.toml", "Cargo.lock" } },
    .{ .name = "ts", .globs = &.{ "*.cts", "*.mts", "*.ts", "*.tsx" } },
    .{ .name = "txt", .globs = &.{"*.txt"} },
    .{ .name = "yaml", .globs = &.{ "*.yaml", "*.yml" } },
};

const Opts = struct {
    number: bool = false,
    list: bool = false,
    count: bool = false,
    word: bool = false,
    line: bool = false,
    fixed: bool = false,
    icase: bool = false,
    with_fn: ?bool = null,
    files: bool = false,
    after: i64 = -1,
    before: i64 = -1,
    patterns: std.ArrayList([]const u8) = .empty,
    globs: std.ArrayList([]const u8) = .empty,
    types: std.ArrayList([]const u8) = .empty,
    operands: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *Opts, a: Alloc) void {
        self.patterns.deinit(a);
        self.globs.deinit(a);
        self.types.deinit(a);
        self.operands.deinit(a);
    }
};

fn parse(a: Alloc, argv: []const []const u8, err: ?*Io.Writer) !?Opts {
    var o: Opts = .{};
    errdefer o.deinit(a);
    var p = common.Parser.init(argv, &specs, err);
    var ctx_n: ?i64 = null;
    while (true) {
        const it = (p.next() catch return null) orelse break;
        switch (it) {
            .operand => |x| try o.operands.append(a, x),
            .opt => |m| switch (m.id) {
                'n' => o.number = true,
                'N' => o.number = false,
                'l' => o.list = true,
                'c' => o.count = true,
                'w' => o.word = true,
                'x' => o.line = true,
                'F' => o.fixed = true,
                'i' => o.icase = true,
                's' => o.icase = false,
                'e' => try o.patterns.append(a, m.arg.?),
                'g' => try o.globs.append(a, m.arg.?),
                't' => try o.types.append(a, m.arg.?),
                'H' => o.with_fn = true,
                'I' => o.with_fn = false,
                'A', 'B', 'C' => {
                    const n = common.parseUint(m.arg.?) orelse return null;
                    if (n > 1 << 30) return null;
                    const v: i64 = @intCast(n);
                    switch (m.id) {
                        'A' => o.after = v,
                        'B' => o.before = v,
                        else => ctx_n = v,
                    }
                },
                1000 => {},
                1001 => if (!std.mem.eql(u8, m.arg.?, "path")) return null,
                1002 => o.files = true,
                1003 => if (!std.mem.eql(u8, m.arg.?, "never") and !std.mem.eql(u8, m.arg.?, "auto")) return null,
                else => unreachable,
            },
        }
    }
    if (ctx_n) |c| {
        if (o.after < 0) o.after = c;
        if (o.before < 0) o.before = c;
    }
    return o;
}

const Tok = union(enum) { lit: u8, any, star, class: Class, dslash, dall };
const Class = struct { neg: bool, ranges: []const [2]u8 };
const Alt = []const Tok;

fn expandBraces(a: Alloc, pat: []const u8, out: *std.ArrayList([]const u8)) !void {
    var i: usize = 0;
    while (i < pat.len) : (i += 1) {
        if (pat[i] == '\\') {
            i += 1;
            continue;
        }
        if (pat[i] == '[') {
            var j = i + 1;
            if (j < pat.len and (pat[j] == '!' or pat[j] == '^')) j += 1;
            if (j < pat.len and pat[j] == ']') j += 1;
            while (j < pat.len and pat[j] != ']') j += 1;
            if (j >= pat.len) return error.Invalid;
            i = j;
            continue;
        }
        if (pat[i] == '}') return error.Invalid;
        if (pat[i] == '{') {
            const close = std.mem.findScalarPos(u8, pat, i + 1, '}') orelse return error.Invalid;
            const body = pat[i + 1 .. close];
            if (std.mem.findScalar(u8, body, '{') != null) return error.Invalid;
            var parts = std.mem.splitScalar(u8, body, ',');
            while (parts.next()) |part| {
                const joined = try std.mem.concat(a, u8, &.{ pat[0..i], part, pat[close + 1 ..] });
                try expandBraces(a, joined, out);
            }
            return;
        }
    }
    try out.append(a, pat);
}

fn tokenize(a: Alloc, s: []const u8) !Alt {
    var toks: std.ArrayList(Tok) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        switch (c) {
            '\\' => {
                if (i + 1 >= s.len) return error.Invalid;
                try toks.append(a, .{ .lit = s[i + 1] });
                i += 2;
            },
            '?' => {
                try toks.append(a, .any);
                i += 1;
            },
            '*' => {
                var j = i;
                while (j < s.len and s[j] == '*') j += 1;
                const n = j - i;
                const before_ok = i == 0 or s[i - 1] == '/';
                if (n >= 2 and before_ok and j < s.len and s[j] == '/') {
                    try toks.append(a, .dslash);
                    i = j + 1;
                } else if (n >= 2 and before_ok and j == s.len) {
                    try toks.append(a, .dall);
                    i = j;
                } else {
                    try toks.append(a, .star);
                    i = j;
                }
            },
            '[' => {
                var j = i + 1;
                var neg = false;
                if (j < s.len and (s[j] == '!' or s[j] == '^')) {
                    neg = true;
                    j += 1;
                }
                var ranges: std.ArrayList([2]u8) = .empty;
                var first = true;
                while (j < s.len and (s[j] != ']' or first)) {
                    first = false;
                    const lo = s[j];
                    if (j + 2 < s.len and s[j + 1] == '-' and s[j + 2] != ']') {
                        try ranges.append(a, .{ lo, s[j + 2] });
                        j += 3;
                    } else {
                        try ranges.append(a, .{ lo, lo });
                        j += 1;
                    }
                }
                if (j >= s.len) return error.Invalid;
                try toks.append(a, .{ .class = .{ .neg = neg, .ranges = ranges.items } });
                i = j + 1;
            },
            else => {
                try toks.append(a, .{ .lit = c });
                i += 1;
            },
        }
    }
    return toks.items;
}

fn matchToks(t: []const Tok, ti: usize, s: []const u8, si: usize) bool {
    if (ti == t.len) return si == s.len;
    switch (t[ti]) {
        .lit => |c| return si < s.len and s[si] == c and matchToks(t, ti + 1, s, si + 1),
        .any => return si < s.len and s[si] != '/' and matchToks(t, ti + 1, s, si + 1),
        .class => |cl| {
            if (si >= s.len or s[si] == '/') return false;
            var hit = false;
            for (cl.ranges) |r| if (s[si] >= r[0] and s[si] <= r[1]) {
                hit = true;
            };
            return hit != cl.neg and matchToks(t, ti + 1, s, si + 1);
        },
        .star => {
            var j = si;
            while (true) {
                if (matchToks(t, ti + 1, s, j)) return true;
                if (j < s.len and s[j] != '/') j += 1 else return false;
            }
        },
        .dslash => {
            if (matchToks(t, ti + 1, s, si)) return true;
            var j = si;
            while (std.mem.findScalarPos(u8, s, j, '/')) |p| {
                j = p + 1;
                if (matchToks(t, ti + 1, s, j)) return true;
            }
            return false;
        },
        .dall => return true,
    }
}

const Verdict = enum { none, ignore, white };

const Glob = struct { alts: []const Alt, white: bool, only_dir: bool };
const Gi = struct {
    globs: []const Glob,

    fn matched(self: Gi, rel: []const u8, is_dir: bool) Verdict {
        var i = self.globs.len;
        while (i > 0) {
            i -= 1;
            const g = self.globs[i];
            if (g.only_dir and !is_dir) continue;
            for (g.alts) |al| if (matchToks(al, 0, rel, 0)) return if (g.white) .white else .ignore;
        }
        return .none;
    }
};

fn compileGlob(a: Alloc, text: []const u8, white: bool, only_dir: bool) !Glob {
    var exp: std.ArrayList([]const u8) = .empty;
    try expandBraces(a, text, &exp);
    var alts: std.ArrayList(Alt) = .empty;
    for (exp.items) |e| try alts.append(a, try tokenize(a, e));
    return .{ .alts = alts.items, .white = white, .only_dir = only_dir };
}

fn addLine(a: Alloc, raw: []const u8, list: *std.ArrayList(Glob)) !void {
    var line = std.mem.trimEnd(u8, raw, "\r");
    if (line.len > 0 and line[0] == '#') return;
    if (!std.mem.endsWith(u8, line, "\\ ")) line = std.mem.trimEnd(u8, line, " \t");
    if (line.len == 0) return;
    var white = false;
    var absolute = false;
    if (std.mem.startsWith(u8, line, "\\!") or std.mem.startsWith(u8, line, "\\#")) {
        line = line[1..];
        absolute = line[0] == '/';
    } else {
        if (line[0] == '!') {
            white = true;
            line = line[1..];
        }
        if (line.len > 0 and line[0] == '/') {
            line = line[1..];
            absolute = true;
        }
    }
    var only_dir = false;
    if (line.len > 0 and line[line.len - 1] == '/') {
        only_dir = true;
        line = line[0 .. line.len - 1];
        if (line.len > 0 and line[line.len - 1] == '\\') line = line[0 .. line.len - 1];
    }
    var actual = line;
    if (!absolute and std.mem.findScalar(u8, line, '/') == null) {
        if (!std.mem.startsWith(u8, line, "**/") and !std.mem.eql(u8, line, "**")) actual = try std.mem.concat(a, u8, &.{ "**/", line });
    }
    if (std.mem.endsWith(u8, actual, "/**")) actual = try std.mem.concat(a, u8, &.{ actual, "/*" });
    const g = compileGlob(a, actual, white, only_dir) catch return;
    try list.append(a, g);
}

fn parseGi(a: Alloc, text: []const u8) !?Gi {
    var list: std.ArrayList(Glob) = .empty;
    var body = text;
    if (std.mem.startsWith(u8, body, "\xef\xbb\xbf")) body = body[3..];
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| try addLine(a, l, &list);
    if (list.items.len == 0) return null;
    return .{ .globs = list.items };
}

const Level = struct { dir: []const u8, custom: ?Gi = null, ign: ?Gi = null, gi: ?Gi = null, ex: ?Gi = null, has_git: bool = false };

fn pathOf(a: Alloc, dir: []const u8, name: []const u8) ![:0]u8 {
    return std.mem.concatWithSentinel(a, u8, &.{ if (dir.len == 1) "" else dir, "/", name }, 0);
}

fn loadGi(a: Alloc, dir: []const u8, name: []const u8) ?Gi {
    const p = pathOf(a, dir, name) catch return null;
    const txt = git.readAll(a, p, 1 << 24) orelse return null;
    return (parseGi(a, txt) catch null);
}

fn loadLevel(a: Alloc, dir: []const u8, hint: ?*const [4]bool) Level {
    var lv: Level = .{ .dir = dir };
    const names = [_][]const u8{ ".rgignore", ".ignore", ".gitignore", ".git" };
    var present: [4]bool = undefined;
    for (names, 0..) |n, i| {
        if (hint) |h| {
            present[i] = h[i];
        } else {
            const p = pathOf(a, dir, n) catch {
                present[i] = false;
                continue;
            };
            present[i] = git.statxAt(p) != null;
        }
    }
    if (present[0]) lv.custom = loadGi(a, dir, ".rgignore");
    if (present[1]) lv.ign = loadGi(a, dir, ".ignore");
    if (present[2]) lv.gi = loadGi(a, dir, ".gitignore");
    if (present[3]) {
        lv.has_git = true;
        lv.ex = loadGi(a, dir, ".git/info/exclude");
    }
    return lv;
}

fn relTo(base: []const u8, path: []const u8) []const u8 {
    if (base.len == 1) return path[1..];
    return path[base.len + 1 ..];
}

const W = struct {
    a: Alloc,
    ctx: *Ctx,
    io: Stdio,
    gw: *grep.Walker,
    cwd: []const u8,
    levels: std.ArrayList(Level) = .empty,
    over: ?Gi = null,
    n_white: usize = 0,
    types: []const Alt = &.{},
    has_types: bool = false,
    files_mode: bool = false,
    searched: usize = 0,
    printed: bool = false,
    failed: bool = false,
    skipped: bool = false,

    fn chain(self: *W, abs: []const u8, is_dir: bool) Verdict {
        var m_c: Verdict = .none;
        var m_i: Verdict = .none;
        var m_g: Verdict = .none;
        var m_e: Verdict = .none;
        var any_git = false;
        for (self.levels.items) |l| if (l.has_git) {
            any_git = true;
        };
        var saw_git = false;
        var i = self.levels.items.len;
        while (i > 0) {
            i -= 1;
            const lv = &self.levels.items[i];
            const rel = relTo(lv.dir, abs);
            if (m_c == .none) if (lv.custom) |g| {
                m_c = g.matched(rel, is_dir);
            };
            if (m_i == .none) if (lv.ign) |g| {
                m_i = g.matched(rel, is_dir);
            };
            if (any_git and !saw_git) {
                if (m_g == .none) if (lv.gi) |g| {
                    m_g = g.matched(rel, is_dir);
                };
                if (m_e == .none) if (lv.ex) |g| {
                    m_e = g.matched(rel, is_dir);
                };
            }
            saw_git = saw_git or lv.has_git;
        }
        if (m_c != .none) return m_c;
        if (m_i != .none) return m_i;
        if (m_g != .none) return m_g;
        return m_e;
    }

    fn keep(self: *W, abs: []const u8, name: []const u8, is_dir: bool) bool {
        return self.keepSlow(abs, name, is_dir);
    }

    fn keepSlow(self: *W, abs: []const u8, name: []const u8, is_dir: bool) bool {
        const ov = self.overVerdict(abs, is_dir);
        if (ov == .ignore) return false;
        if (ov == .white) return true;
        var white = false;
        const m = self.chain(abs, is_dir);
        if (m == .ignore) return false;
        if (m == .white) white = true;
        if (self.has_types and !is_dir) {
            var hit = false;
            for (self.types) |al| if (matchToks(al, 0, name, 0)) {
                hit = true;
            };
            if (!hit) return false;
            white = true;
        }
        if (!white and name.len > 0 and name[0] == '.') return false;
        return true;
    }

    fn overVerdict(self: *W, abs: []const u8, is_dir: bool) Verdict {
        const o = self.over orelse return .none;
        const v = o.matched(relTo(self.cwd, abs), is_dir);
        return switch (v) {
            .ignore => .white,
            .white => .ignore,
            .none => if (!is_dir) .ignore else .none,
        };
    }

    fn visitFile(self: *W, disp: []const u8) common.IoError!void {
        if (self.files_mode) {
            try common.putLine(self.io.out, disp);
            self.printed = true;
            return;
        }
        self.searched += 1;
        try self.gw.searchFileKind(disp, true);
    }

    fn walkDir(self: *W, disp: []const u8, abs: []const u8) common.IoError!void {
        var list = common.readDirList(self.ctx, if (disp.len == 0) "." else disp) catch |e| {
            self.failed = true;
            const reason = common.errnoText(e);
            common.errFmt(self.io, "rg", "{s}: {s} (os error {d})", .{ if (disp.len == 0) "." else disp, reason, @as(u8, if (std.mem.eql(u8, reason, "Permission denied")) 13 else 2) });
            return;
        };
        defer list.deinit(self.ctx.alloc);
        std.mem.sort(common.DirEntry, list.items.items, {}, struct {
            fn lt(_: void, x: common.DirEntry, y: common.DirEntry) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);
        var hint: [4]bool = @splat(false);
        const hn = [_][]const u8{ ".rgignore", ".ignore", ".gitignore", ".git" };
        for (list.items.items) |e| for (hn, 0..) |n, i| if (std.mem.eql(u8, e.name, n)) {
            hint[i] = true;
        };
        try self.levels.append(self.a, loadLevel(self.a, abs, &hint));
        defer _ = self.levels.pop();
        for (list.items.items) |e| {
            var kind = e.kind;
            if (kind == .unknown) {
                const cp = try pathJoin(self.ctx.alloc, disp, e.name);
                defer self.ctx.alloc.free(cp);
                kind = common.statKind(self.ctx, cp, false) orelse continue;
            }
            if (kind != .file and kind != .directory) continue;
            const is_dir = kind == .directory;
            const cabs = try pathOf(self.a, abs, e.name);
            defer self.a.free(cabs);
            if (!self.keep(cabs, e.name, is_dir)) {
                if (!is_dir) self.skipped = true;
                continue;
            }
            const cd = try pathJoin(self.ctx.alloc, disp, e.name);
            defer self.ctx.alloc.free(cd);
            if (is_dir) try self.walkDir(cd, cabs) else try self.visitFile(cd);
        }
    }
};

fn pathJoin(a: Alloc, dir: []const u8, name: []const u8) ![]u8 {
    if (dir.len == 0) return a.dupe(u8, name);
    if (dir[dir.len - 1] == '/') return std.mem.concat(a, u8, &.{ dir, name });
    return std.mem.concat(a, u8, &.{ dir, "/", name });
}

fn normalize(a: Alloc, cwd: []const u8, operand: []const u8) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, if (cwd.len == 1) "" else cwd);
    var it = std.mem.splitScalar(u8, operand, '/');
    while (it.next()) |c| {
        if (c.len == 0 or std.mem.eql(u8, c, ".")) continue;
        if (std.mem.eql(u8, c, "..")) return null;
        try out.append(a, '/');
        try out.appendSlice(a, c);
    }
    if (out.items.len == 0) try out.append(a, '/');
    return out.items;
}

fn patternList(a: Alloc, o: *const Opts) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (o.patterns.items) |p| {
        if (std.mem.findScalar(u8, p, '\n') != null) return error.Invalid;
        var s: []const u8 = p;
        if (o.fixed) {
            var b: std.ArrayList(u8) = .empty;
            for (p) |c| {
                if (std.mem.findScalar(u8, "\\.+*?()|[]{}^$", c) != null) try b.append(a, '\\');
                try b.append(a, c);
            }
            s = b.items;
        }
        if (o.word) s = try std.mem.concat(a, u8, &.{ "\\b(?:", s, ")\\b" });
        if (o.line) s = try std.mem.concat(a, u8, &.{ "^(?:", s, ")$" });
        try out.append(a, s);
    }
    return out.items;
}

fn regexOpts(o: *const Opts) regex.Options {
    return .{ .syntax = .rust, .icase = o.icase, .unicode = .rust, .line_mode = true, .whole_line = false };
}

fn finalize(a: Alloc, o: *Opts, strict: bool) bool {
    if (o.files) {
        if (o.patterns.items.len > 0) return false;
        if (o.count or o.list or o.after >= 0 or o.before >= 0) return false;
    } else {
        if (o.patterns.items.len == 0) {
            if (o.operands.items.len == 0) return false;
            o.patterns.append(a, o.operands.items[0]) catch return false;
            _ = o.operands.orderedRemove(0);
        }
        if (o.count and o.list) return false;
        if ((o.count or o.list) and (o.after >= 0 or o.before >= 0)) return false;
    }
    for (o.globs.items) |g| {
        if (g.len == 0 or g[0] == '!') return false;
        var tmp = std.heap.ArenaAllocator.init(a);
        defer tmp.deinit();
        _ = compileGlob(tmp.allocator(), g, false, false) catch return false;
    }
    for (o.types.items) |t| {
        var ok = false;
        for (type_table) |tt| if (std.mem.eql(u8, tt.name, t)) {
            ok = true;
        };
        if (!ok) return false;
    }
    for (o.operands.items) |op| {
        if (op.len == 0 or op[0] == '/' or op[0] == '-') return false;
        var it = std.mem.splitScalar(u8, op, '/');
        while (it.next()) |c| if (std.mem.eql(u8, c, "..")) return false;
    }
    _ = strict;
    return true;
}

fn compileRe(a: Alloc, o: *const Opts) ?*regex.Regex {
    const pats = patternList(a, o) catch return null;
    const re = regex.Regex.compile(a, pats, regexOpts(o)) catch return null;
    return re;
}

pub fn supports(argv: []const []const u8) bool {
    const a = std.heap.smp_allocator;
    var o = (parse(a, argv, null) catch return false) orelse return false;
    defer o.deinit(a);
    if (!finalize(a, &o, true)) return false;
    if (!o.files) {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const re = compileRe(arena.allocator(), &o) orelse return false;
        defer re.deinit();
        if (re.nfa.states.items.len > 20000) return false;
    }
    return true;
}

pub fn stdinSensitive(argv: []const []const u8) bool {
    const a = std.heap.smp_allocator;
    var o = (parse(a, argv, null) catch return false) orelse return false;
    defer o.deinit(a);
    if (!finalize(a, &o, true)) return false;
    return !o.files and o.operands.items.len == 0;
}

fn fileSize0(path: [:0]const u8) bool {
    const sx = git.statxAt(path) orelse return true;
    return sx.size == 0;
}

pub fn supportsFs(cwd: []const u8, env: *const common.EnvView, argv: []const []const u8) bool {
    var buf: [1 << 17]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const a = fba.allocator();
    var o = (parse(a, argv, null) catch return false) orelse return false;
    if (!finalize(a, &o, true)) return false;
    if (env.get("RIPGREP_CONFIG_PATH") != null) return false;
    if (cwd.len == 0 or cwd[0] != '/') return false;
    var real: [common.path_max]u8 = undefined;
    const rl = linux.readlink("/proc/self/cwd", &real, real.len);
    if (linux.errno(rl) != .SUCCESS or !std.mem.eql(u8, real[0..rl], cwd)) return false;
    if (env.get("HOME")) |h| {
        const cands = [_][]const u8{ "/.config/git/ignore", "/.gitconfig", "/.config/git/config" };
        for (cands) |c| {
            const p = std.mem.concatWithSentinel(a, u8, &.{ h, c }, 0) catch return false;
            defer a.free(p);
            if (git.statxAt(p)) |sx| {
                if (c[c.len - 1] == 'e' and std.mem.endsWith(u8, c, "ignore")) {
                    if (sx.size > 0) return false;
                } else if (git.readAll(a, p, 1 << 20)) |t| {
                    defer a.free(t);
                    const low = a.dupe(u8, t) catch return false;
                    defer a.free(low);
                    for (low) |*ch| ch.* = std.ascii.toLower(ch.*);
                    if (std.mem.find(u8, low, "excludesfile") != null) return false;
                } else return false;
            }
        }
    }
    if (env.get("XDG_CONFIG_HOME")) |x| {
        const p = std.mem.concatWithSentinel(a, u8, &.{ x, "/git/ignore" }, 0) catch return false;
        if (git.statxAt(p) != null) return false;
    }
    for (o.operands.items) |op| {
        const full = std.mem.concatWithSentinel(a, u8, &.{ cwd, "/", op }, 0) catch return false;
        const sx = git.statxAt(full) orelse return false;
        const kind = sx.mode & 0o170000;
        if (kind == 0o040000) continue;
        if (kind != 0o100000 or sx.size > 4 << 20) return false;
        const txt = git.readAll(a, full, 4 << 20) orelse return false;
        defer a.free(txt);
        if (std.mem.findScalar(u8, txt, 0) != null) return false;
        if (txt.len >= 2 and (txt[0] == 0xff and txt[1] == 0xfe or txt[0] == 0xfe and txt[1] == 0xff)) return false;
    }
    return true;
}

pub fn run(ctx: *Ctx, argv: []const []const u8, io: Stdio) u8 {
    return runImpl(ctx, argv, io) catch |e| common.finish(e, "rg", io);
}

fn runImpl(ctx: *Ctx, argv: []const []const u8, io: Stdio) common.IoError!u8 {
    var o = (parse(ctx.alloc, argv, io.err) catch return error.OutOfMemory) orelse return 2;
    defer o.deinit(ctx.alloc);
    if (!finalize(ctx.alloc, &o, false)) return 2;
    var arena = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var re_opt: ?*regex.Regex = null;
    if (!o.files) re_opt = compileRe(ctx.alloc, &o) orelse return 2;
    defer if (re_opt) |r| r.deinit();

    const implicit = o.operands.items.len == 0;
    var dir_operand = implicit;
    if (!implicit) for (o.operands.items) |op| {
        if (common.statKind(ctx, op, true) == .directory) dir_operand = true;
    };
    const with_fn = o.with_fn orelse (dir_operand or o.operands.items.len > 1);
    var cfg: grep.Config = .{
        .rg = true,
        .binary = .without_match,
        .line_number = o.number,
        .count = o.count,
        .list_match = o.list,
        .after = o.after,
        .before = o.before,
    };
    if (cfg.list_match) cfg.count = false;
    const done0 = cfg.list_match;
    var sr: grep.Searcher = .{
        .ctx = ctx,
        .io = io,
        .cfg = cfg,
        .re = re_opt,
        .utf8 = true,
        .with_filename = with_fn,
        .out_quiet0 = cfg.count or done0,
        .done_on_match0 = done0,
        .ctx_enabled = cfg.after >= 0 or cfg.before >= 0,
    };
    defer sr.deinit();
    var rs: grep.RunState = .{};
    var any = false;
    var pr: grep.Parsed = .{};
    var gw: grep.Walker = .{ .ctx = ctx, .io = io, .sr = &sr, .rs = &rs, .pr = &pr, .any_selected = &any, .dir_decides = false };
    var w: W = .{ .a = a, .ctx = ctx, .io = io, .gw = &gw, .cwd = ctx.cwd, .files_mode = o.files };

    if (o.globs.items.len > 0) {
        var list: std.ArrayList(Glob) = .empty;
        for (o.globs.items) |g| try addLine(a, g, &list);
        w.over = .{ .globs = list.items };
        w.n_white = list.items.len;
    }
    if (o.types.items.len > 0) {
        w.has_types = true;
        var al: std.ArrayList(Alt) = .empty;
        for (o.types.items) |t| for (type_table) |tt| if (std.mem.eql(u8, tt.name, t)) {
            for (tt.globs) |g| try al.append(a, tokenize(a, g) catch continue);
        };
        w.types = al.items;
    }

    const ops: []const []const u8 = if (implicit) &.{""} else o.operands.items;
    for (ops) |op| {
        const abs = (try normalize(a, ctx.cwd, op)) orelse return 2;
        if (!implicit and common.statKind(ctx, op, true) == null) {
            common.errFmt(io, "rg", "{s}: No such file or directory (os error 2)", .{op});
            w.failed = true;
            continue;
        }
        const is_dir = implicit or common.statKind(ctx, op, true) == .directory;
        if (!is_dir) {
            try w.visitFile(op);
            continue;
        }
        w.levels.clearRetainingCapacity();
        var anc: std.ArrayList([]const u8) = .empty;
        var p: []const u8 = abs;
        while (p.len > 1) {
            const sl = std.mem.findScalarLast(u8, p, '/').?;
            p = if (sl == 0) "/" else p[0..sl];
            try anc.append(a, p);
        }
        var k = anc.items.len;
        while (k > 0) {
            k -= 1;
            try w.levels.append(a, loadLevel(a, anc.items[k], null));
        }
        try w.walkDir(op, abs);
    }
    if (o.files) return if (w.failed) 2 else if (w.printed) 0 else 1;
    if (rs.status_error or w.failed) return 2;
    if (w.searched == 0 and implicit) {
        common.errRaw(io, "rg: No files were searched, which means ripgrep probably applied a filter you didn't expect.\nRunning with --debug will show why files are being skipped.\n", .{});
        return 2;
    }
    return if (any) 0 else 1;
}
