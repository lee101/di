const std = @import("std");
const common = @import("common.zig");
const Ctx = common.Ctx;
const Stdio = common.Stdio;

const specs = [_]common.OptSpec{
    .{ .id = 'a', .short = 'a', .long = "multiple" },
    .{ .id = 's', .short = 's', .long = "suffix", .arg = .required },
};

const Parsed = struct { multiple: bool = false, suffix: ?[]const u8 = null, n: usize = 0, first: usize = 0 };

fn scan(argv: []const []const u8, err: ?*std.Io.Writer, ops: ?*std.ArrayList([]const u8), alloc: std.mem.Allocator) !?Parsed {
    var res: Parsed = .{};
    var p = common.Parser.init(argv, &specs, err);
    while (true) {
        const it = (p.next() catch return null) orelse break;
        switch (it) {
            .operand => |o| {
                res.n += 1;
                if (ops) |l| try l.append(alloc, o);
            },
            .opt => |m| switch (m.id) {
                'a' => res.multiple = true,
                's' => {
                    res.suffix = m.arg.?;
                    res.multiple = true;
                },
                else => unreachable,
            },
        }
    }
    return res;
}

pub fn supports(argv: []const []const u8) bool {
    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const pr = (scan(argv, null, null, fba.allocator()) catch return false) orelse return false;
    if (pr.n == 0) return false;
    if (!pr.multiple and pr.n > 2) return false;
    return true;
}

fn base(name: []const u8, suffix: ?[]const u8) []const u8 {
    var end = name.len;
    while (end > 1 and name[end - 1] == '/') end -= 1;
    var s = name[0..end];
    if (s.len == 1 and s[0] == '/') return s;
    if (s.len == 0) return s;
    const start = if (std.mem.findScalarLast(u8, s, '/')) |i| i + 1 else 0;
    s = s[start..];
    if (suffix) |suf| {
        if (suf.len > 0 and suf.len < s.len and std.mem.endsWith(u8, s, suf)) s = s[0 .. s.len - suf.len];
    }
    return s;
}

pub fn run(ctx: *Ctx, argv: []const []const u8, io: Stdio) u8 {
    return runImpl(ctx, argv, io) catch |e| common.finish(e, argv[0], io);
}

fn runImpl(ctx: *Ctx, argv: []const []const u8, io: Stdio) common.IoError!u8 {
    var ops: std.ArrayList([]const u8) = .empty;
    defer ops.deinit(ctx.alloc);
    const pr = (try scan(argv, io.err, &ops, ctx.alloc)) orelse return 1;
    if (ops.items.len == 0) {
        common.errRaw(io, "{s}: missing operand\nTry '{s} --help' for more information.\n", .{ argv[0], argv[0] });
        return 1;
    }
    if (!pr.multiple and ops.items.len > 2) {
        common.errRaw(io, "{s}: extra operand '{s}'\nTry '{s} --help' for more information.\n", .{ argv[0], ops.items[2], argv[0] });
        return 1;
    }
    if (pr.multiple) {
        for (ops.items) |o| try common.putLine(io.out, base(o, pr.suffix));
    } else {
        try common.putLine(io.out, base(ops.items[0], if (ops.items.len == 2) ops.items[1] else null));
    }
    return 0;
}

fn t(argv: []const []const u8, want: []const u8) !void {
    return common.expectRun(run, argv, "", want, 0);
}

test "basename" {
    try t(&.{ "basename", "/a/b/c.txt" }, "c.txt\n");
    try t(&.{ "basename", "/a/b/c.txt", ".txt" }, "c\n");
    try t(&.{ "basename", "c.txt", "c.txt" }, "c.txt\n");
    try t(&.{ "basename", "a//" }, "a\n");
    try t(&.{ "basename", "///" }, "/\n");
    try t(&.{ "basename", "-a", "x/y", "z/w" }, "y\nw\n");
    try t(&.{ "basename", "-s", ".c", "x/y.c" }, "y\n");
}
