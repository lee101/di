const std = @import("std");
const common = @import("common.zig");

pub const common_mod = common;
pub const Ctx = common.Ctx;
pub const Stdio = common.Stdio;
pub const EnvView = common.EnvView;
pub const UtilFn = common.UtilFn;

pub const Entry = struct {
    name: []const u8,
    run: UtilFn,
    supports: common.SupportsFn,
    supports_env: ?common.SupportsEnvFn = null,
    supports_fs: ?common.SupportsFsFn = null,
};

pub const entries = [_]Entry{
    .{ .name = "head", .run = @import("head.zig").run, .supports = @import("head.zig").supports },
    .{ .name = "cat", .run = @import("cat.zig").run, .supports = @import("cat.zig").supports },
    .{ .name = "wc", .run = @import("wc.zig").run, .supports = @import("wc.zig").supports, .supports_env = @import("wc.zig").supportsEnv },
    .{ .name = "cut", .run = @import("cut.zig").run, .supports = @import("cut.zig").supports },
    .{ .name = "tr", .run = @import("tr.zig").run, .supports = @import("tr.zig").supports },
    .{ .name = "grep", .run = @import("grep.zig").run, .supports = @import("grep.zig").supports, .supports_env = @import("grep.zig").supportsEnv },
    .{ .name = "sed", .run = @import("sed.zig").run, .supports = @import("sed.zig").supports, .supports_env = @import("sed.zig").supportsEnv },
    .{ .name = "tail", .run = @import("tail.zig").run, .supports = @import("tail.zig").supports },
    .{ .name = "sort", .run = @import("sort.zig").run, .supports = @import("sort.zig").supports, .supports_env = @import("sort.zig").supportsEnv },
    .{ .name = "uniq", .run = @import("uniq.zig").run, .supports = @import("uniq.zig").supports, .supports_env = @import("uniq.zig").supportsEnv },
    .{ .name = "ls", .run = @import("ls.zig").run, .supports = @import("ls.zig").supports, .supports_env = @import("ls.zig").supportsEnv },
    .{ .name = "find", .run = @import("find.zig").run, .supports = @import("find.zig").supports, .supports_env = @import("find.zig").supportsEnv },
    .{ .name = "basename", .run = @import("basename.zig").run, .supports = @import("basename.zig").supports },
    .{ .name = "dirname", .run = @import("dirname.zig").run, .supports = @import("dirname.zig").supports },
    .{ .name = "seq", .run = @import("seq.zig").run, .supports = @import("seq.zig").supports },
    .{ .name = "tee", .run = @import("tee.zig").run, .supports = @import("tee.zig").supports },
    .{ .name = "git", .run = @import("git.zig").run, .supports = @import("git.zig").supports, .supports_fs = @import("git.zig").supportsFs },
    .{ .name = "rg", .run = @import("rg.zig").run, .supports = @import("rg.zig").supports, .supports_fs = @import("rg.zig").supportsFs },
    .{ .name = "xargs", .run = @import("xargs.zig").run, .supports = @import("xargs.zig").supports },
    .{ .name = "awk", .run = @import("awk.zig").run, .supports = @import("awk.zig").supports, .supports_env = @import("awk.zig").supportsEnv, .supports_fs = @import("awk.zig").supportsFs },
};

fn find(name: []const u8) ?*const Entry {
    for (&entries) |*e| if (std.mem.eql(u8, e.name, name)) return e;
    return null;
}

pub fn lookup(name: []const u8) ?UtilFn {
    return (find(name) orelse return null).run;
}

pub fn supports(argv: []const []const u8) bool {
    if (argv.len == 0) return false;
    const e = find(argv[0]) orelse return false;
    return e.supports(argv);
}

pub fn supportsEnv(env: *const EnvView, argv: []const []const u8) bool {
    if (argv.len == 0) return false;
    const e = find(argv[0]) orelse return false;
    if (!e.supports(argv)) return false;
    if (e.supports_env) |f| return f(env, argv);
    return true;
}

pub fn supportsFs(cwd: []const u8, env: *const EnvView, argv: []const []const u8) bool {
    const e = find(argv[0]) orelse return false;
    if (e.supports_fs) |f| return f(cwd, env, argv);
    return true;
}

pub fn stdinSensitive(argv: []const []const u8) bool {
    if (argv.len == 0 or !std.mem.eql(u8, argv[0], "rg")) return false;
    return @import("rg.zig").stdinSensitive(argv);
}

test {
    std.testing.refAllDecls(@This());
}
