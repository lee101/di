const std = @import("std");
const common = @import("common.zig");
const Ctx = common.Ctx;
const Stdio = common.Stdio;

const specs = [_]common.OptSpec{};

pub fn supports(argv: []const []const u8) bool {
    var p = common.Parser.init(argv, &specs, null);
    var n: usize = 0;
    while (true) {
        const it = (p.next() catch return false) orelse break;
        switch (it) {
            .operand => |o| {
                n += 1;
                if (o.len >= 2 and o[0] == '/' and o[1] == '/') return false;
            },
            .opt => return false,
        }
    }
    return n > 0;
}

fn dir(name: []const u8) []const u8 {
    var end = name.len;
    while (end > 1 and name[end - 1] == '/') end -= 1;
    if (end == 0) return ".";
    const s = name[0..end];
    if (s.len == 1 and s[0] == '/') return "/";
    const slash = std.mem.findScalarLast(u8, s, '/') orelse return ".";
    var e = slash;
    while (e > 0 and s[e - 1] == '/') e -= 1;
    if (e == 0) return "/";
    return s[0..e];
}

pub fn run(ctx: *Ctx, argv: []const []const u8, io: Stdio) u8 {
    _ = ctx;
    var p = common.Parser.init(argv, &specs, io.err);
    var n: usize = 0;
    while (true) {
        const it = (p.next() catch return 1) orelse break;
        switch (it) {
            .operand => |o| {
                n += 1;
                common.putLine(io.out, dir(o)) catch return common.exit_sigpipe;
            },
            .opt => unreachable,
        }
    }
    return 0;
}

fn t(argv: []const []const u8, want: []const u8) !void {
    return common.expectRun(run, argv, "", want, 0);
}

test "dirname" {
    try t(&.{ "dirname", "/a/b/c" }, "/a/b\n");
    try t(&.{ "dirname", "a" }, ".\n");
    try t(&.{ "dirname", "/a" }, "/\n");
    try t(&.{ "dirname", "a/b//" }, "a\n");
    try t(&.{ "dirname", "a//b" }, "a\n");
    try t(&.{ "dirname", "/" }, "/\n");
    try t(&.{ "dirname", "x/y", "z" }, "x\n.\n");
}
