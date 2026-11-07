const std = @import("std");
const common = @import("common.zig");
const Ctx = common.Ctx;
const Stdio = common.Stdio;

fn parseInt(s: []const u8) ?i64 {
    var s2 = s;
    var neg = false;
    if (s2.len > 0 and s2[0] == '-') {
        neg = true;
        s2 = s2[1..];
    }
    if (s2.len == 0 or s2.len > 15) return null;
    var v: i64 = 0;
    for (s2) |c| {
        if (c < '0' or c > '9') return null;
        v = v * 10 + (c - '0');
    }
    return if (neg) -v else v;
}

const Range = struct { first: i64, inc: i64, last: i64 };

fn parse(argv: []const []const u8) ?Range {
    if (argv.len < 2 or argv.len > 4) return null;
    var v: [3]i64 = undefined;
    for (argv[1..], 0..) |a, i| v[i] = parseInt(a) orelse return null;
    return switch (argv.len) {
        2 => .{ .first = 1, .inc = 1, .last = v[0] },
        3 => .{ .first = v[0], .inc = 1, .last = v[1] },
        else => if (v[1] == 0) null else .{ .first = v[0], .inc = v[1], .last = v[2] },
    };
}

pub fn supports(argv: []const []const u8) bool {
    return parse(argv) != null;
}

pub fn run(ctx: *Ctx, argv: []const []const u8, io: Stdio) u8 {
    _ = ctx;
    const r = parse(argv) orelse return 1;
    var i = r.first;
    while (if (r.inc > 0) i <= r.last else i >= r.last) : (i += r.inc) {
        const w = io.out;
        if (i < 0) {
            common.putByte(w, '-') catch return common.exit_sigpipe;
            common.putUint(w, @intCast(-i)) catch return common.exit_sigpipe;
        } else common.putUint(w, @intCast(i)) catch return common.exit_sigpipe;
        common.putByte(w, '\n') catch return common.exit_sigpipe;
    }
    return 0;
}

fn t(argv: []const []const u8, want: []const u8) !void {
    return common.expectRun(run, argv, "", want, 0);
}

test "seq" {
    try t(&.{ "seq", "3" }, "1\n2\n3\n");
    try t(&.{ "seq", "2", "4" }, "2\n3\n4\n");
    try t(&.{ "seq", "5", "-2", "0" }, "5\n3\n1\n");
    try t(&.{ "seq", "-2", "1" }, "-2\n-1\n0\n1\n");
    try t(&.{ "seq", "0" }, "");
    try std.testing.expect(!supports(&.{ "seq", "1", "0", "3" }));
    try std.testing.expect(!supports(&.{ "seq", "1.5" }));
    try std.testing.expect(!supports(&.{ "seq", "-w", "3" }));
}
