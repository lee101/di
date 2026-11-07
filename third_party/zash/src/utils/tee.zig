const std = @import("std");
const Io = std.Io;
const common = @import("common.zig");
const Ctx = common.Ctx;
const Stdio = common.Stdio;

pub fn supports(argv: []const []const u8) bool {
    for (argv[1..]) |a| {
        if (a.len > 0 and a[0] == '-') return false;
    }
    return argv.len <= 9;
}

pub fn run(ctx: *Ctx, argv: []const []const u8, io: Stdio) u8 {
    return runImpl(ctx, argv, io) catch |e| common.finish(e, argv[0], io);
}

fn runImpl(ctx: *Ctx, argv: []const []const u8, io: Stdio) common.IoError!u8 {
    var files: [8]?Io.File = @splat(null);
    var status: u8 = 0;
    for (argv[1..], 0..) |name, i| {
        var pb: [common.path_max]u8 = undefined;
        const full = common.joinCwd(&pb, ctx.cwd, name) catch {
            common.fileErrReason(ctx, io, argv[0], "", name, false, "", "File name too long");
            status = 1;
            continue;
        };
        files[i] = Io.Dir.cwd().createFile(ctx.io, full, .{}) catch |e| {
            common.fileErrReason(ctx, io, argv[0], "", name, false, "", common.errnoText(e));
            status = 1;
            continue;
        };
    }
    defer for (files) |f| if (f) |file| file.close(ctx.io);
    while (try common.nextChunk(io.in)) |chunk| {
        for (&files, 0..) |*slot, i| {
            const f = slot.* orelse continue;
            f.writeStreamingAll(ctx.io, chunk) catch |e| {
                common.fileErrReason(ctx, io, argv[0], "", argv[i + 1], false, "", common.errnoText(e));
                status = 1;
                slot.* = null;
                f.close(ctx.io);
            };
        }
        try common.put(io.out, chunk);
    }
    return status;
}

test "tee stdout" {
    try common.expectRun(run, &.{"tee"}, "a\nb\n", "a\nb\n", 0);
}
