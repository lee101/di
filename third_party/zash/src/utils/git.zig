const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const common = @import("common.zig");
const Ctx = common.Ctx;
const Stdio = common.Stdio;

const pmax = common.path_max;
const banned_env = [_][]const u8{ "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_CEILING_DIRECTORIES", "GIT_DISCOVERY_ACROSS_FILESYSTEM", "GIT_NAMESPACE", "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR", "GIT_CONFIG_COUNT", "GIT_CONFIG_PARAMETERS", "GIT_REPLACE_REF_BASE", "GIT_CONFIG", "GIT_ALTERNATE_OBJECT_DIRECTORIES" };
const banned_config = [_][]const u8{ "worktree", "bare = true", "bare=true", "sparse", "splitindex", "include", "extensions", "sort", "alias", "quotepath", "ignorecase", "index" };

const Cmd = enum { ls_files, rev_parse, branch_current, tag_list };

const Plan = struct {
    cmd: Cmd,
    rp: enum { inside, abbrev_head, head, toplevel, prefix, bare, gitdir } = .inside,
    args: []const []const u8 = &.{},
};

fn isGlobChar(c: u8) bool {
    return c == '*' or c == '?';
}

fn pathspecOk(s: []const u8) bool {
    if (s.len == 0 or s[0] == '/' or s[0] == ':' or s[0] == '!' or s[0] == '-') return false;
    var comp_start: usize = 0;
    var i: usize = 0;
    while (i <= s.len) : (i += 1) {
        if (i == s.len or s[i] == '/') {
            const comp = s[comp_start..i];
            if (comp.len == 0 and i != s.len) return false;
            if (std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return false;
            comp_start = i + 1;
            continue;
        }
        const c = s[i];
        if (c == '[' or c == '\\' or c == '{' or c < 0x21 or c > 0x7e) return false;
    }
    return true;
}

fn plan(argv: []const []const u8) ?Plan {
    if (argv.len < 2) return null;
    const sub = argv[1];
    const rest = argv[2..];
    if (std.mem.eql(u8, sub, "ls-files")) {
        var args = rest;
        if (args.len > 0 and (std.mem.eql(u8, args[0], "-c") or std.mem.eql(u8, args[0], "--cached"))) args = args[1..];
        if (args.len > 0 and std.mem.eql(u8, args[0], "--")) args = args[1..];
        for (args) |a| if (!pathspecOk(a)) return null;
        return .{ .cmd = .ls_files, .args = args };
    }
    if (std.mem.eql(u8, sub, "rev-parse")) {
        if (rest.len == 1) {
            const a = rest[0];
            if (std.mem.eql(u8, a, "--is-inside-work-tree")) return .{ .cmd = .rev_parse, .rp = .inside };
            if (std.mem.eql(u8, a, "HEAD")) return .{ .cmd = .rev_parse, .rp = .head };
            if (std.mem.eql(u8, a, "--show-toplevel")) return .{ .cmd = .rev_parse, .rp = .toplevel };
            if (std.mem.eql(u8, a, "--show-prefix")) return .{ .cmd = .rev_parse, .rp = .prefix };
            if (std.mem.eql(u8, a, "--is-bare-repository")) return .{ .cmd = .rev_parse, .rp = .bare };
            if (std.mem.eql(u8, a, "--git-dir")) return .{ .cmd = .rev_parse, .rp = .gitdir };
        }
        if (rest.len == 2 and std.mem.eql(u8, rest[0], "--abbrev-ref") and std.mem.eql(u8, rest[1], "HEAD")) return .{ .cmd = .rev_parse, .rp = .abbrev_head };
        return null;
    }
    if (std.mem.eql(u8, sub, "branch")) {
        if (rest.len == 1 and std.mem.eql(u8, rest[0], "--show-current")) return .{ .cmd = .branch_current };
        return null;
    }
    if (std.mem.eql(u8, sub, "tag")) {
        var i: usize = 0;
        if (rest.len > 0 and (std.mem.eql(u8, rest[0], "-l") or std.mem.eql(u8, rest[0], "--list"))) i = 1;
        if (i == 0 and rest.len > 0) return null;
        for (rest[i..]) |a| {
            if (a.len == 0 or a[0] == '-') return null;
            for (a) |c| if (c == '[' or c == '\\' or c == '{' or c < 0x21 or c > 0x7e) return null;
        }
        return .{ .cmd = .tag_list, .args = rest[i..] };
    }
    return null;
}

pub fn supports(argv: []const []const u8) bool {
    return plan(argv) != null;
}

pub const Z = struct {
    buf: [pmax + 1]u8 = undefined,

    fn make(self: *Z, parts: []const []const u8) ?[:0]const u8 {
        var n: usize = 0;
        for (parts) |p| {
            if (n + p.len >= self.buf.len) return null;
            @memcpy(self.buf[n..][0..p.len], p);
            n += p.len;
        }
        self.buf[n] = 0;
        return self.buf[0..n :0];
    }
};

pub fn statxAt(path: [:0]const u8) ?linux.Statx {
    var sx: linux.Statx = undefined;
    const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true, .SIZE = true };
    const rc = linux.statx(linux.AT.FDCWD, path.ptr, linux.AT.NO_AUTOMOUNT, mask, &sx);
    if (linux.errno(rc) != .SUCCESS) return null;
    return sx;
}

pub fn readAll(a: std.mem.Allocator, path: [:0]const u8, max: usize) ?[]u8 {
    const rc = linux.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var sx: linux.Statx = undefined;
    const src = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true, .TYPE = true }, &sx);
    if (linux.errno(src) != .SUCCESS or sx.size > max) return null;
    const buf = a.alloc(u8, @intCast(sx.size)) catch return null;
    var got: usize = 0;
    while (got < buf.len) {
        const r = linux.read(fd, buf.ptr + got, buf.len - got);
        if (linux.errno(r) != .SUCCESS or r == 0) {
            a.free(buf);
            return null;
        }
        got += r;
    }
    return buf;
}

const Repo = struct {
    top: []const u8,
    prefix: []const u8,
    gitdir: [pmax]u8 = undefined,
    gitdir_len: usize = 0,

    fn dir(self: *const Repo) []const u8 {
        return self.gitdir[0..self.gitdir_len];
    }
};

fn discover(cwd: []const u8, env: *const common.EnvView, a: std.mem.Allocator) ?Repo {
    for (banned_env) |k| if (env.get(k) != null) return null;
    if (cwd.len == 0 or cwd[0] != '/' or cwd.len > pmax - 16) return null;
    if (std.mem.find(u8, cwd, "/.git") != null) return null;
    var real: [pmax]u8 = undefined;
    const rl = linux.readlink("/proc/self/cwd", &real, real.len);
    if (linux.errno(rl) != .SUCCESS or !std.mem.eql(u8, real[0..rl], cwd)) return null;
    const euid = linux.geteuid();
    var z: Z = .{};
    var d: []const u8 = cwd;
    const start = statxAt(z.make(&.{cwd}) orelse return null) orelse return null;
    while (true) {
        const gp = z.make(&.{ if (d.len == 1) "" else d, "/.git" }) orelse return null;
        if (statxAt(gp)) |sx| {
            if (sx.mode & 0o170000 != 0o040000 or sx.uid != euid) return null;
            var r: Repo = .{ .top = d, .prefix = if (d.len == 1) cwd[1..] else if (cwd.len > d.len) cwd[d.len + 1 ..] else "" };
            @memcpy(r.gitdir[0..gp.len], gp);
            r.gitdir_len = gp.len;
            const cfgp = z.make(&.{ gp, "/config" }) orelse return null;
            const cfg = readAll(a, cfgp, 65536) orelse return null;
            defer a.free(cfg);
            const lower = a.dupe(u8, cfg) catch return null;
            defer a.free(lower);
            for (lower) |*c| c.* = std.ascii.toLower(c.*);
            for (banned_config) |b| if (std.mem.find(u8, lower, b) != null) return null;
            return r;
        }
        if (d.len == 1) return null;
        const slash = std.mem.findScalarLast(u8, d, '/').?;
        d = if (slash == 0) "/" else d[0..slash];
        const ps = statxAt(z.make(&.{d}) orelse return null) orelse return null;
        if (ps.dev_major != start.dev_major or ps.dev_minor != start.dev_minor) return null;
    }
}

const Entry = struct { name: []const u8 };

const IndexIter = struct {
    data: []const u8,
    pos: usize,
    left: u32,
    version: u32,

    fn init(data: []const u8) ?IndexIter {
        if (data.len < 32 or !std.mem.eql(u8, data[0..4], "DIRC")) return null;
        const ver = std.mem.readInt(u32, data[4..8], .big);
        if (ver != 2 and ver != 3) return null;
        return .{ .data = data[0 .. data.len - 20], .pos = 12, .left = std.mem.readInt(u32, data[8..12], .big), .version = ver };
    }

    fn next(self: *IndexIter) error{Bad}!?[]const u8 {
        if (self.left == 0) return null;
        const d = self.data;
        if (self.pos + 62 > d.len) return error.Bad;
        const mode = std.mem.readInt(u32, d[self.pos + 24 ..][0..4], .big);
        const flags = std.mem.readInt(u16, d[self.pos + 60 ..][0..2], .big);
        if ((flags >> 12) & 3 != 0 or mode & 0o170000 == 0o040000) return error.Bad;
        var base: usize = 62;
        if (flags & 0x4000 != 0) {
            if (self.version < 3) return error.Bad;
            base = 64;
        }
        const start = self.pos + base;
        if (start > d.len) return error.Bad;
        const nl = std.mem.findScalar(u8, d[start..], 0) orelse return error.Bad;
        if (nl == 0 or (flags & 0xfff != 0xfff and nl != flags & 0xfff)) return error.Bad;
        self.pos += (base + nl + 8) & ~@as(usize, 7);
        self.left -= 1;
        return d[start..][0..nl];
    }

    fn tail(self: *IndexIter) bool {
        var p = self.pos;
        while (p < self.data.len) {
            if (p + 8 > self.data.len) return false;
            const sig = self.data[p..][0..4];
            if (std.mem.eql(u8, sig, "link") or std.mem.eql(u8, sig, "sdir")) return false;
            const sz = std.mem.readInt(u32, self.data[p + 4 ..][0..4], .big);
            p += 8 + sz;
        }
        return p == self.data.len;
    }
};

fn nameClean(n: []const u8) bool {
    for (n) |c| if (c < 0x20 or c > 0x7e or c == '"' or c == '\\') return false;
    return true;
}

const Map = struct {
    data: []const u8,

    fn open(gitdir: []const u8) ?Map {
        var z: Z = .{};
        const p = z.make(&.{ gitdir, "/index" }) orelse return null;
        const rc = linux.open(p.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return null;
        const fd: i32 = @intCast(rc);
        defer _ = linux.close(fd);
        var sx: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true, .TYPE = true }, &sx)) != .SUCCESS) return null;
        if (sx.size < 32 or sx.mode & 0o170000 != 0o100000) return null;
        const m = linux.mmap(null, sx.size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
        if (linux.errno(m) != .SUCCESS) return null;
        const ptr: [*]const u8 = @ptrFromInt(m);
        return .{ .data = ptr[0..sx.size] };
    }

    fn close(self: Map) void {
        _ = linux.munmap(@constCast(self.data.ptr), self.data.len);
    }
};

fn indexValid(m: Map) bool {
    var it = IndexIter.init(m.data) orelse return false;
    while (it.next() catch return false) |n| if (!nameClean(n)) return false;
    return it.tail();
}

fn lookupPacked(a: std.mem.Allocator, gitdir: []const u8, name: []const u8) ?[]u8 {
    var z: Z = .{};
    const pr = z.make(&.{ gitdir, "/packed-refs" }) orelse return null;
    const txt = readAll(a, pr, 1 << 26) orelse return null;
    defer a.free(txt);
    var lines = std.mem.splitScalar(u8, txt, '\n');
    while (lines.next()) |l| {
        if (l.len < 42 or l[0] == '#' or l[0] == '^') continue;
        const sp = std.mem.findScalar(u8, l, ' ') orelse continue;
        if (std.mem.eql(u8, l[sp + 1 ..], name)) return a.dupe(u8, l[0..sp]) catch null;
    }
    return null;
}

fn refSha(a: std.mem.Allocator, gitdir: []const u8, name: []const u8) ?[]u8 {
    var z: Z = .{};
    if (z.make(&.{ gitdir, "/", name })) |p| {
        if (readAll(a, p, 256)) |t| {
            const s = std.mem.trimEnd(u8, t, "\n");
            if (s.len == 40 or s.len == 64) {
                for (s) |c| if (!std.ascii.isHex(c)) {
                    a.free(t);
                    return null;
                };
                return a.dupe(u8, s) catch null;
            }
            a.free(t);
            return null;
        }
    }
    return lookupPacked(a, gitdir, name);
}

fn refExists(a: std.mem.Allocator, gitdir: []const u8, name: []const u8) bool {
    var z: Z = .{};
    if (z.make(&.{ gitdir, "/", name })) |p| if (statxAt(p) != null) return true;
    if (lookupPacked(a, gitdir, name)) |s| {
        a.free(s);
        return true;
    }
    return false;
}

const Head = struct { branch: ?[]const u8, sha: []const u8 };

fn headInfo(a: std.mem.Allocator, gitdir: []const u8) ?Head {
    var z: Z = .{};
    const hp = z.make(&.{ gitdir, "/HEAD" }) orelse return null;
    const t = readAll(a, hp, 512) orelse return null;
    const s = std.mem.trimEnd(u8, t, "\n");
    if (std.mem.startsWith(u8, s, "ref: refs/heads/")) {
        const br = s[16..];
        if (br.len == 0 or br[0] == '-' or !pathspecOk(br)) return null;
        const full = std.mem.concat(a, u8, &.{ "refs/heads/", br }) catch return null;
        const sha = refSha(a, gitdir, full) orelse return null;
        return .{ .branch = br, .sha = sha };
    }
    if (s.len == 40 or s.len == 64) {
        for (s) |c| if (!std.ascii.isHex(c)) return null;
        return .{ .branch = null, .sha = s };
    }
    return null;
}

fn abbrevOk(a: std.mem.Allocator, gitdir: []const u8, br: []const u8) bool {
    const pre = [_][]const u8{ "", "refs/", "refs/tags/", "refs/remotes/" };
    for (pre) |p| {
        const n = std.mem.concat(a, u8, &.{ p, br }) catch return false;
        defer a.free(n);
        if (refExists(a, gitdir, n)) return false;
    }
    const n = std.mem.concat(a, u8, &.{ "refs/remotes/", br, "/HEAD" }) catch return false;
    defer a.free(n);
    return !refExists(a, gitdir, n);
}

pub fn supportsFs(cwd: []const u8, env: *const common.EnvView, argv: []const []const u8) bool {
    const pl = plan(argv) orelse return false;
    var buf: [65536]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const a = fba.allocator();
    const repo = discover(cwd, env, a) orelse return false;
    switch (pl.cmd) {
        .ls_files => {
            const m = Map.open(repo.dir()) orelse return false;
            defer m.close();
            return indexValid(m);
        },
        .rev_parse => switch (pl.rp) {
            .head => return headInfo(a, repo.dir()) != null,
            .abbrev_head => {
                const h = headInfo(a, repo.dir()) orelse return false;
                if (h.branch) |b| return abbrevOk(a, repo.dir(), b);
                return true;
            },
            else => return true,
        },
        .branch_current => {
            const h = headInfo(a, repo.dir()) orelse return false;
            return h.branch != null;
        },
        .tag_list => return true,
    }
}

fn matchSpecs(specs: []const []const u8, name: []const u8) bool {
    if (specs.len == 0) return true;
    for (specs) |s| {
        var glob = false;
        for (s) |c| if (isGlobChar(c)) {
            glob = true;
        };
        if (glob) {
            if (common.globMatch(s, name, .{})) return true;
        } else {
            const t = std.mem.trimEnd(u8, s, "/");
            if (std.mem.eql(u8, name, t)) return true;
            if (name.len > t.len and name[t.len] == '/' and std.mem.startsWith(u8, name, t)) return true;
        }
    }
    return false;
}

pub fn run(ctx: *Ctx, argv: []const []const u8, io: Stdio) u8 {
    return runImpl(ctx, argv, io) catch |e| common.finish(e, argv[0], io);
}

fn runImpl(ctx: *Ctx, argv: []const []const u8, io: Stdio) common.IoError!u8 {
    const pl = plan(argv) orelse return 1;
    const repo = discover(ctx.cwd, ctx.env, ctx.alloc) orelse return 1;
    const gd = repo.dir();
    const w = io.out;
    switch (pl.cmd) {
        .ls_files => {
            const m = Map.open(gd) orelse return 1;
            defer m.close();
            var it = IndexIter.init(m.data) orelse return 1;
            var specs: std.ArrayList([]const u8) = .empty;
            defer {
                for (specs.items) |s| ctx.alloc.free(s);
                specs.deinit(ctx.alloc);
            }
            const pfx = repo.prefix;
            for (pl.args) |s| {
                const full = if (pfx.len == 0) try ctx.alloc.dupe(u8, s) else try std.mem.concat(ctx.alloc, u8, &.{ pfx, "/", s });
                try specs.append(ctx.alloc, full);
            }
            while (it.next() catch return 1) |n| {
                var rel = n;
                if (pfx.len > 0) {
                    if (n.len <= pfx.len or n[pfx.len] != '/' or !std.mem.startsWith(u8, n, pfx)) continue;
                    rel = n[pfx.len + 1 ..];
                }
                if (!matchSpecs(specs.items, n)) continue;
                try common.putLine(w, rel);
            }
        },
        .rev_parse => switch (pl.rp) {
            .inside => try common.putLine(w, "true"),
            .bare => try common.putLine(w, "false"),
            .toplevel => try common.putLine(w, repo.top),
            .prefix => {
                if (repo.prefix.len > 0) {
                    try common.put(w, repo.prefix);
                    try common.putByte(w, '/');
                }
                try common.putByte(w, '\n');
            },
            .gitdir => try common.putLine(w, if (repo.prefix.len == 0) ".git" else gd),
            .head => try common.putLine(w, (headInfo(ctx.alloc, gd) orelse return 1).sha),
            .abbrev_head => {
                const h = headInfo(ctx.alloc, gd) orelse return 1;
                try common.putLine(w, h.branch orelse "HEAD");
            },
        },
        .branch_current => {
            const h = headInfo(ctx.alloc, gd) orelse return 1;
            try common.putLine(w, h.branch orelse return 1);
        },
        .tag_list => {
            var names: std.ArrayList([]u8) = .empty;
            defer {
                for (names.items) |s| ctx.alloc.free(s);
                names.deinit(ctx.alloc);
            }
            var z: Z = .{};
            const tp = z.make(&.{ gd, "/refs/tags" }) orelse return 1;
            try collectTags(ctx, tp, "", &names);
            var zp: Z = .{};
            if (zp.make(&.{ gd, "/packed-refs" })) |pp| {
                if (readAll(ctx.alloc, pp, 1 << 26)) |txt| {
                    defer ctx.alloc.free(txt);
                    var lines = std.mem.splitScalar(u8, txt, '\n');
                    while (lines.next()) |l| {
                        if (l.len < 42 or l[0] == '#' or l[0] == '^') continue;
                        const sp = std.mem.findScalar(u8, l, ' ') orelse continue;
                        const rn = l[sp + 1 ..];
                        if (std.mem.startsWith(u8, rn, "refs/tags/")) try names.append(ctx.alloc, try ctx.alloc.dupe(u8, rn[10..]));
                    }
                }
            }
            std.mem.sort([]u8, names.items, {}, struct {
                fn lt(_: void, x: []u8, y: []u8) bool {
                    return std.mem.lessThan(u8, x, y);
                }
            }.lt);
            var prev: ?[]u8 = null;
            for (names.items) |n| {
                if (prev) |p| if (std.mem.eql(u8, p, n)) continue;
                prev = n;
                if (pl.args.len > 0) {
                    var hit = false;
                    for (pl.args) |pat| if (common.globMatch(pat, n, .{})) {
                        hit = true;
                    };
                    if (!hit) continue;
                }
                try common.putLine(w, n);
            }
        },
    }
    return 0;
}

fn collectTags(ctx: *Ctx, dirpath: []const u8, prefix: []const u8, out: *std.ArrayList([]u8)) common.IoError!void {
    var dir = Io.Dir.cwd().openDir(ctx.io, dirpath, .{ .iterate = true }) catch return;
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (it.next(ctx.io) catch return) |e| {
        if (std.mem.endsWith(u8, e.name, ".lock")) continue;
        const rel = if (prefix.len == 0) try ctx.alloc.dupe(u8, e.name) else try std.mem.concat(ctx.alloc, u8, &.{ prefix, "/", e.name });
        if (e.kind == .directory) {
            defer ctx.alloc.free(rel);
            const sub = try std.mem.concat(ctx.alloc, u8, &.{ dirpath, "/", e.name });
            defer ctx.alloc.free(sub);
            try collectTags(ctx, sub, rel, out);
        } else if (e.kind == .file) {
            try out.append(ctx.alloc, rel);
        } else ctx.alloc.free(rel);
    }
}

test "git supports" {
    try std.testing.expect(supports(&.{ "git", "ls-files" }));
    try std.testing.expect(supports(&.{ "git", "ls-files", "src", "*.py" }));
    try std.testing.expect(!supports(&.{ "git", "ls-files", "-m" }));
    try std.testing.expect(!supports(&.{ "git", "ls-files", "../x" }));
    try std.testing.expect(supports(&.{ "git", "rev-parse", "--abbrev-ref", "HEAD" }));
    try std.testing.expect(!supports(&.{ "git", "rev-parse", "--short", "HEAD" }));
    try std.testing.expect(supports(&.{ "git", "tag", "-l", "v*" }));
    try std.testing.expect(!supports(&.{ "git", "tag", "v1" }));
    try std.testing.expect(!supports(&.{ "git", "log" }));
}
