//! In-process bash for captured commands, via the zash library.
//!
//! A forked child interprets the script with zash and its stdio wired to
//! pipes, so the parent keeps the ordinary child-process lifecycle
//! (output capture, timeout, cancellation, process-group kill). Scripts zash
//! cannot parse, background jobs, and commands naming a user-defined alias or
//! function are left to real bash. FX_ZASH=0 disables this path.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const compress = @import("../shared/compress.zig");

const Allocator = std.mem.Allocator;

pub const supported = builtin.os.tag == .linux;

pub fn enabled() bool {
    if (comptime !supported) return false;
    const value = io_mod.getenv("FX_ZASH") orelse return true;
    return !std.mem.eql(u8, value, "0");
}

/// True when zash can run `command` with bash-equivalent behavior. `defined`
/// reports a profile alias or function name that zash cannot see.
pub fn eligible(scratch: Allocator, command: []const u8, defined: anytype) bool {
    if (comptime !supported) return false;
    if (command.len == 0 or std.mem.findScalar(u8, command, 0) != null) return false;
    if (breakerOpen()) return false;
    var words = std.mem.tokenizeAny(u8, command, " \t\r\n;|&()<>{}`$\"'=");
    while (words.next()) |word| {
        if (defined.defines(word) or isDenied(word)) return false;
    }
    const zash = @import("zash");
    return switch (zash.parser.parse(scratch, command, .{})) {
        .err => false,
        .ok => |list| for (list.items) |item| {
            if (item.background) break false;
        } else true,
    };
}

pub const NoNames = struct {
    pub fn defines(_: NoNames, _: []const u8) bool {
        return false;
    }
};

pub const SpawnError = error{ OutOfMemory, PipeFailed, ForkFailed, InvalidCwd };

/// Forks a zash interpreter for `command`. The returned child owns the read
/// ends of its stdout and stderr pipes and leads its own process group.
/// `env` replaces the inherited environment when set.
pub fn spawn(
    scratch: Allocator,
    command: []const u8,
    cwd: []const u8,
    env: ?*const std.process.Environ.Map,
) SpawnError!std.process.Child {
    if (comptime !supported) unreachable;
    const cwd_z = try scratch.dupeZ(u8, cwd);
    const command_z = try scratch.dupeZ(u8, command);
    const envp = try buildEnvp(scratch, env);

    var out_pipe: [2]std.c.fd_t = undefined;
    var err_pipe: [2]std.c.fd_t = undefined;
    const flags: std.posix.O = .{ .CLOEXEC = true };
    if (std.c.pipe2(&out_pipe, flags) != 0) return error.PipeFailed;
    if (std.c.pipe2(&err_pipe, flags) != 0) {
        _ = std.c.close(out_pipe[0]);
        _ = std.c.close(out_pipe[1]);
        return error.PipeFailed;
    }

    const pid = std.c.fork();
    if (pid < 0) {
        for ([_]std.c.fd_t{ out_pipe[0], out_pipe[1], err_pipe[0], err_pipe[1] }) |fd| _ = std.c.close(fd);
        return error.ForkFailed;
    }
    if (pid == 0) runChild(command_z, cwd_z, envp, out_pipe[1], err_pipe[1]);

    _ = std.c.close(out_pipe[1]);
    _ = std.c.close(err_pipe[1]);
    _ = std.c.setpgid(pid, pid);
    return .{
        .id = pid,
        .thread_handle = {},
        .stdin = null,
        .stdout = .{ .handle = out_pipe[0], .flags = .{ .nonblocking = false } },
        .stderr = .{ .handle = err_pipe[0], .flags = .{ .nonblocking = false } },
        .request_resource_usage_statistics = false,
    };
}

fn buildEnvp(scratch: Allocator, env: ?*const std.process.Environ.Map) ![]const ?[*:0]const u8 {
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    if (env) |map| {
        var it = map.iterator();
        while (it.next()) |entry| {
            const text = try std.fmt.allocPrintSentinel(scratch, "{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }, 0);
            try list.append(scratch, text.ptr);
        }
    } else {
        var index: usize = 0;
        while (std.c.environ[index]) |entry| : (index += 1) try list.append(scratch, entry);
    }
    try list.append(scratch, null);
    return list.items[0 .. list.items.len - 1];
}

fn runChild(
    command: [:0]const u8,
    cwd: [:0]const u8,
    envp: []const ?[*:0]const u8,
    out_fd: std.c.fd_t,
    err_fd: std.c.fd_t,
) noreturn {
    const zash = @import("zash");
    const interp = zash.interp;
    _ = std.c.setpgid(0, 0);
    var empty: std.posix.sigset_t = std.posix.sigemptyset();
    std.posix.sigprocmask(std.posix.SIG.SETMASK, &empty, null);
    for ([_]std.posix.SIG{ .PIPE, .INT, .QUIT, .TERM, .HUP, .CHLD }) |sig| {
        std.posix.sigaction(sig, &.{
            .handler = .{ .handler = std.posix.SIG.DFL },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        }, null);
    }
    const null_fd = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY });
    if (null_fd >= 0) _ = std.c.dup2(null_fd, 0);
    _ = std.c.dup2(out_fd, 1);
    _ = std.c.dup2(err_fd, 2);
    if (std.c.chdir(cwd.ptr) != 0) {
        _ = interp.sys.write_all(2, "bash: cd: failed to enter the working directory\n");
        std.c._exit(1);
    }
    const sh = interp.Shell.init(interp.alloc.allocator_instance, std.Io.Threaded.global_single_threaded.io()) catch std.c._exit(1);
    interp.setup(sh, envp, "bash") catch std.c._exit(1);
    const status = interp.run_script(sh, command, "bash: -c");
    std.c._exit(status);
}

// Circuit breaker. Consecutive zash failures (crash or unsupported-feature
// error) open it for a cooldown, during which every command runs in real
// bash; the first success after the cooldown closes it. Words that caused a
// failure are denied individually for the rest of the process and, via the
// log, for later runs.

const breaker_threshold: usize = 3;
const breaker_cooldown_ms: i64 = 10 * 60 * 1000;
const max_denied = 32;
const max_word = 32;

var consecutive_failures = std.atomic.Value(usize).init(0);
var open_until_ms = std.atomic.Value(i64).init(0);
var denied_mutex: std.Io.Mutex = .init;
var denied: [max_denied][max_word]u8 = undefined;
var denied_len: [max_denied]u8 = [_]u8{0} ** max_denied;
var denied_count: usize = 0;
var denied_loaded = false;

pub fn breakerOpen() bool {
    ensureDeniedLoaded();
    const until = open_until_ms.load(.acquire);
    return until != 0 and io_mod.milliTimestamp() < until;
}

pub fn recordSuccess() void {
    consecutive_failures.store(0, .release);
    open_until_ms.store(0, .release);
}

fn recordFailure() void {
    const n = consecutive_failures.fetchAdd(1, .acq_rel) + 1;
    if (n >= breaker_threshold) {
        open_until_ms.store(io_mod.milliTimestamp() + breaker_cooldown_ms, .release);
        consecutive_failures.store(0, .release);
    }
}

fn isDenied(word: []const u8) bool {
    if (word.len == 0 or word.len > max_word) return false;
    const zio = io_mod.getIo();
    denied_mutex.lockUncancelable(zio);
    defer denied_mutex.unlock(zio);
    for (0..denied_count) |i| {
        if (std.mem.eql(u8, denied[i][0..denied_len[i]], word)) return true;
    }
    return false;
}

fn deny(word: []const u8) void {
    if (word.len == 0 or word.len > max_word) return;
    if (isDenied(word)) return;
    const zio = io_mod.getIo();
    denied_mutex.lockUncancelable(zio);
    defer denied_mutex.unlock(zio);
    if (denied_count >= max_denied) return;
    @memcpy(denied[denied_count][0..word.len], word);
    denied_len[denied_count] = @intCast(word.len);
    denied_count += 1;
}

pub const Verdict = enum { ok, crashed, unsupported, not_found };

/// Classifies a finished zash run. `crashed` and `unsupported` mean the
/// result cannot be trusted and bash should run the command instead.
pub fn classify(signal: ?u32, exit_code: ?i64, stderr: []const u8) Verdict {
    if (signal) |sig| switch (sig) {
        4, 6, 7, 8, 11 => return .crashed,
        else => return .ok,
    };
    if (exit_code == null or exit_code.? == 0) return .ok;
    const markers = [_][]const u8{ "unsupported", "not implemented", "unimplemented", "not supported" };
    for (markers) |marker| {
        if (std.ascii.findIgnoreCase(stderr, marker) != null) return .unsupported;
    }
    if (exit_code.? == 127 and std.mem.find(u8, stderr, "command not found") != null) return .not_found;
    return .ok;
}

/// Reports a classified run: updates the breaker, learns the offending word
/// and appends to the unsupported-command log.
pub fn report(verdict: Verdict, command: []const u8, stderr: []const u8) void {
    switch (verdict) {
        .ok => return recordSuccess(),
        .not_found => {},
        .crashed, .unsupported => {
            recordFailure();
            deny(stderrWord(stderr));
        },
    }
    logUnsupported(verdict, command, stderr);
}

/// The leading `name:` token of the first stderr line, when it is one bare word.
fn stderrWord(stderr: []const u8) []const u8 {
    const line_end = std.mem.findScalar(u8, stderr, '\n') orelse stderr.len;
    const line = stderr[0..line_end];
    const colon = std.mem.findScalar(u8, line, ':') orelse return "";
    const word = line[0..colon];
    if (word.len == 0 or word.len > max_word) return "";
    for (word) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return "";
    return word;
}

// Unsupported-command log: hot JSONL plus zstd/deflate archives.

const log_hot_name = "zash-unsupported.jsonl";
const log_rotate_bytes: u64 = 128 * 1024;
const log_max_archives: usize = 8;
const log_command_bytes = 240;
const log_stderr_bytes = 160;
var log_mutex: std.Io.Mutex = .init;

fn logDir(buf: []u8) ?[]const u8 {
    const home = io_mod.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.fx/logs", .{home}) catch null;
}

fn jsonEscape(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r', '\t' => try w.writeByte(' '),
        0...8, 11, 12, 14...31 => {},
        else => try w.writeByte(c),
    };
}

fn logUnsupported(verdict: Verdict, command: []const u8, stderr: []const u8) void {
    var dir_buf: [512]u8 = undefined;
    const dir = logDir(&dir_buf) orelse return;
    var line_buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&line_buf);
    const cmd = command[0..@min(command.len, log_command_bytes)];
    const first_err = stderr[0..@min(std.mem.findScalar(u8, stderr, '\n') orelse stderr.len, log_stderr_bytes)];
    w.print("{{\"ts\":{d},\"verdict\":\"{s}\",\"word\":\"{s}\",\"cmd\":\"", .{
        @divTrunc(io_mod.milliTimestamp(), 1000), @tagName(verdict), stderrWord(stderr),
    }) catch return;
    jsonEscape(&w, cmd) catch return;
    w.writeAll("\",\"err\":\"") catch return;
    jsonEscape(&w, first_err) catch return;
    w.writeAll("\"}\n") catch return;

    const zio = io_mod.getIo();
    log_mutex.lockUncancelable(zio);
    defer log_mutex.unlock(zio);
    io_mod.makeDirRecursive(dir) catch return;
    var path_buf: [640]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, log_hot_name }) catch return;
    rotateLog(dir, path);
    var file = std.Io.Dir.createFileAbsolute(zio, path, .{ .truncate = false, .lock = .exclusive }) catch return;
    defer file.close(zio);
    _ = std.c.lseek(file.handle, 0, std.posix.SEEK.END);
    file.writeStreamingAll(zio, w.buffered()) catch {};
}

/// Moves a full hot log into a compressed archive and prunes old archives.
fn rotateLog(dir: []const u8, path: []const u8) void {
    const zio = io_mod.getIo();
    var file = std.Io.Dir.openFileAbsolute(zio, path, .{}) catch return;
    const size = (file.stat(zio) catch {
        file.close(zio);
        return;
    }).size;
    if (size < log_rotate_bytes) {
        file.close(zio);
        return;
    }
    const alloc = std.heap.page_allocator;
    const raw = io_mod.readFileToEnd(alloc, &file, 4 * log_rotate_bytes) catch {
        file.close(zio);
        return;
    };
    file.close(zio);
    defer alloc.free(raw);
    const packed_log = compress.compress(alloc, raw, .{ .level = 9 }) catch return;
    defer alloc.free(packed_log.bytes);
    var name_buf: [768]u8 = undefined;
    const archive = std.fmt.bufPrint(&name_buf, "{s}/zash-unsupported-{d}.{s}", .{
        dir, io_mod.milliTimestamp(), @tagName(packed_log.codec),
    }) catch return;
    io_mod.writeFileAtomic(alloc, archive, packed_log.bytes) catch return;
    var trunc = std.Io.Dir.createFileAbsolute(zio, path, .{ .truncate = true }) catch return;
    trunc.close(zio);
    pruneArchives(dir);
}

fn pruneArchives(dir_path: []const u8) void {
    const zio = io_mod.getIo();
    var dir = std.Io.Dir.openDirAbsolute(zio, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(zio);
    var names: [64][64]u8 = undefined;
    var lens: [64]u8 = undefined;
    var count: usize = 0;
    var it = dir.iterate();
    while (it.next(zio) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "zash-unsupported-") or entry.name.len > 63 or count >= 64) continue;
        @memcpy(names[count][0..entry.name.len], entry.name);
        lens[count] = @intCast(entry.name.len);
        count += 1;
    }
    if (count <= log_max_archives) return;
    // Names embed a millisecond timestamp, so lexical order is age order
    // while the digit count is stable.
    var remaining = count;
    while (remaining > log_max_archives) : (remaining -= 1) {
        var oldest: usize = 0;
        var found = false;
        for (0..count) |i| {
            if (lens[i] == 0) continue;
            if (!found or std.mem.order(u8, names[i][0..lens[i]], names[oldest][0..lens[oldest]]) == .lt) {
                oldest = i;
                found = true;
            }
        }
        if (!found) return;
        dir.deleteFile(zio, names[oldest][0..lens[oldest]]) catch {};
        lens[oldest] = 0;
    }
}

/// Seeds the deny list from words that failed at least twice in the hot log,
/// so a build learns from earlier runs.
fn ensureDeniedLoaded() void {
    if (@atomicLoad(bool, &denied_loaded, .acquire)) return;
    @atomicStore(bool, &denied_loaded, true, .release);
    var dir_buf: [512]u8 = undefined;
    const dir = logDir(&dir_buf) orelse return;
    var path_buf: [640]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, log_hot_name }) catch return;
    const zio = io_mod.getIo();
    var file = std.Io.Dir.openFileAbsolute(zio, path, .{}) catch return;
    defer file.close(zio);
    const alloc = std.heap.page_allocator;
    const raw = io_mod.readFileToEnd(alloc, &file, 4 * log_rotate_bytes) catch return;
    defer alloc.free(raw);
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var seen: [max_denied][max_word]u8 = undefined;
    var seen_len: [max_denied]u8 = [_]u8{0} ** max_denied;
    var seen_hits: [max_denied]u8 = [_]u8{0} ** max_denied;
    var seen_count: usize = 0;
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "\"verdict\":\"not_found\"") != null) continue;
        const key = "\"word\":\"";
        const at = std.mem.find(u8, line, key) orelse continue;
        const rest = line[at + key.len ..];
        const end = std.mem.findScalar(u8, rest, '"') orelse continue;
        const word = rest[0..end];
        if (word.len == 0 or word.len > max_word) continue;
        var slot: ?usize = null;
        for (0..seen_count) |i| {
            if (std.mem.eql(u8, seen[i][0..seen_len[i]], word)) slot = i;
        }
        if (slot == null and seen_count < max_denied) {
            @memcpy(seen[seen_count][0..word.len], word);
            seen_len[seen_count] = @intCast(word.len);
            slot = seen_count;
            seen_count += 1;
        }
        if (slot) |i| {
            seen_hits[i] +|= 1;
            if (seen_hits[i] == 2) deny(word);
        }
    }
}

test "classify separates crashes, unsupported features and missing commands" {
    try std.testing.expectEqual(Verdict.ok, classify(null, 0, ""));
    try std.testing.expectEqual(Verdict.ok, classify(15, null, ""));
    try std.testing.expectEqual(Verdict.crashed, classify(11, null, ""));
    try std.testing.expectEqual(Verdict.unsupported, classify(null, 2, "sed: -e expression #1, char 3: unsupported or invalid script\n"));
    try std.testing.expectEqual(Verdict.not_found, classify(null, 127, "foo: command not found\n"));
    try std.testing.expectEqual(Verdict.ok, classify(null, 1, "grep: no match\n"));
}

test "breaker opens after repeated failures and closes on success" {
    recordSuccess();
    try std.testing.expect(!breakerOpen());
    for (0..breaker_threshold) |_| recordFailure();
    try std.testing.expect(breakerOpen());
    recordSuccess();
    try std.testing.expect(!breakerOpen());
}

test "stderrWord accepts one bare command name only" {
    try std.testing.expectEqualStrings("sed", stderrWord("sed: bad\nmore"));
    try std.testing.expectEqualStrings("", stderrWord("bash: line 1: x"[0..0]));
    try std.testing.expectEqualStrings("", stderrWord("two words: x"));
}
