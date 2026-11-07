//! Advisory whole-file locks.
//!
//! Backends:
//! - Linux: open-file-description `F_OFD_SETLK`/`F_OFD_SETLKW` fcntl locks.
//! - macOS/BSD: `flock` with `LOCK_SH`/`LOCK_EX`/`LOCK_NB`.
//! - Windows: `LockFileEx`/`UnlockFileEx`.
//! - Other platforms: `error.Unsupported`.
//!
//! Runtime status: the Linux backend is runtime-tested on this host. The
//! macOS/BSD and Windows backends are compile-verified only and are not
//! claimed to be runtime-correct.
//!
//! Lock files are created if they do not exist, but their contents are never
//! truncated. `release` is idempotent on every backend.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const path = @import("path.zig");

const backend = switch (builtin.os.tag) {
    .linux => @import("lock/linux.zig"),
    .windows => @import("lock/windows.zig"),
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => @import("lock/flock.zig"),
    else => @import("lock/unsupported.zig"),
};

pub const Mode = enum { exclusive, shared };
pub const Wait = enum {
    blocking,
    @"try",
    /// Poll until a deadline. Only meaningful with `acquireTimeout`;
    /// `acquire` returns `error.TimeoutNotSpecified` for this value.
    timeout,
};

/// Initial poll interval used by `acquireTimeout` while the lock is held
/// elsewhere. The first few retries stay at this interval for low latency.
pub const timeout_poll_interval_ns: u64 = std.time.ns_per_ms;

/// Maximum backoff interval for long `acquireTimeout` waits.
pub const timeout_poll_max_interval_ns: u64 = 32 * std.time.ns_per_ms;

/// An owned lock. The lock is released by `release`/`deinit`; closing the
/// descriptor also releases it at the kernel level.
pub const FileLock = struct {
    io: Io,
    file: Io.File,
    held: bool,
    /// Mode most recently acquired with `acquire`/`setMode`.
    mode: Mode,

    /// Acquires a lock on `file_path`. Relative paths are resolved against the
    /// current working directory. A missing file is created.
    ///
    /// With `.try`, `error.WouldBlock` is returned when the lock is
    /// unavailable. With `.blocking`, the call waits until it can be acquired.
    pub fn acquire(io: Io, file_path: []const u8, mode: Mode, wait: Wait) !FileLock {
        if (comptime !backend.supported) return error.Unsupported;
        return switch (wait) {
            .blocking => acquireImpl(io, file_path, mode, true, 0),
            .@"try" => acquireImpl(io, file_path, mode, false, 0),
            .timeout => error.TimeoutNotSpecified,
        };
    }

    /// Acquires a lock, polling a non-blocking attempt until `timeout_ns`
    /// elapses. Returns `error.WouldBlock` when the deadline expires.
    ///
    /// `timeout_ns == 0` performs a single non-blocking attempt.
    /// `std.math.maxInt(u64)` polls indefinitely.
    pub fn acquireTimeout(
        io: Io,
        file_path: []const u8,
        mode: Mode,
        timeout_ns: u64,
    ) !FileLock {
        if (comptime !backend.supported) return error.Unsupported;
        return acquireImpl(io, file_path, mode, false, timeout_ns);
    }

    /// Changes the held lock between shared and exclusive without closing the
    /// descriptor. Returns `error.WouldBlock` when upgrading while another
    /// shared lock is held. A failed upgrade leaves the previous mode held on
    /// the Linux backend; the flock and Windows backends reacquire the
    /// previous mode best-effort.
    pub fn setMode(self: *FileLock, mode: Mode) !void {
        if (!self.held) return error.NotHeld;
        if (self.mode == mode) return;
        try backend.setMode(self.file, self.mode == .exclusive, mode == .exclusive);
        self.mode = mode;
    }

    /// Releases the lock and closes the descriptor. Idempotent.
    pub fn release(self: *FileLock) void {
        if (!self.held) return;
        backend.unlock(self.file);
        self.file.close(self.io);
        self.held = false;
    }

    pub fn deinit(self: *FileLock) void {
        self.release();
        self.* = undefined;
    }
};

fn acquireImpl(
    io: Io,
    file_path: []const u8,
    mode: Mode,
    blocking: bool,
    timeout_ns: u64,
) !FileLock {
    var file = try openLockFile(io, file_path);
    errdefer file.close(io);

    const exclusive = mode == .exclusive;
    if (blocking) {
        try backend.blockingLock(file, exclusive);
    } else if (timeout_ns == 0) {
        // `.try` and `acquireTimeout(..., 0)` are exactly one attempt.
        if (!try backend.tryLock(file, exclusive)) return error.WouldBlock;
    } else {
        const start = nowNs(io);
        const deadline: ?i96 = if (timeout_ns == std.math.maxInt(u64))
            null
        else
            start + @as(i96, @intCast(timeout_ns));

        var sleep_ns: u64 = timeout_poll_interval_ns;
        var fast_attempts: usize = 0;
        while (true) {
            if (try backend.tryLock(file, exclusive)) break;
            const now = nowNs(io);
            var wait_ns = sleep_ns;
            if (deadline) |d| {
                if (now >= d) return error.WouldBlock;
                const remaining: u64 = @intCast(d - now);
                if (remaining < wait_ns) wait_ns = remaining;
            }
            try Io.sleep(io, .{ .nanoseconds = wait_ns }, .awake);

            // Keep the first few retries responsive, then back off so a long
            // wait does not wake the thread every millisecond.
            if (fast_attempts < 8) {
                fast_attempts += 1;
            } else {
                sleep_ns = @min(sleep_ns * 2, timeout_poll_max_interval_ns);
            }
        }
    }

    return .{ .io = io, .file = file, .held = true, .mode = mode };
}

fn nowNs(io: Io) i96 {
    return Io.Timestamp.now(io, .awake).nanoseconds;
}

fn openLockFile(io: Io, file_path: []const u8) !Io.File {
    const cwd = Io.Dir.cwd();
    if (path.isAbsolute(file_path)) {
        return Io.Dir.openFileAbsolute(io, file_path, .{ .mode = .read_write }) catch |err| switch (err) {
            error.FileNotFound => Io.Dir.createFileAbsolute(io, file_path, .{
                .read = true,
                .truncate = false,
            }),
            else => return err,
        };
    }
    return cwd.openFile(io, file_path, .{ .mode = .read_write }) catch |err| switch (err) {
        error.FileNotFound => cwd.createFile(io, file_path, .{
            .read = true,
            .truncate = false,
        }),
        else => return err,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn absolute(tmp: *testing.TmpDir, io: Io, name: []const u8) ![]u8 {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    return path.join(testing.allocator, &.{ buf[0..n], name });
}

test "exclusive try lock conflicts and releases" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const abs = try absolute(&tmp, io, "lockfile");
    defer testing.allocator.free(abs);

    var first = try FileLock.acquire(io, abs, .exclusive, .@"try");
    defer first.deinit();

    try testing.expectError(error.WouldBlock, FileLock.acquire(io, abs, .exclusive, .@"try"));
    try testing.expectError(error.WouldBlock, FileLock.acquire(io, abs, .shared, .@"try"));

    first.release();
    var second = try FileLock.acquire(io, abs, .exclusive, .@"try");
    second.deinit();
}

test "shared locks coexist" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const abs = try absolute(&tmp, io, "lockfile");
    defer testing.allocator.free(abs);

    var a = try FileLock.acquire(io, abs, .shared, .@"try");
    defer a.deinit();
    var b = try FileLock.acquire(io, abs, .shared, .@"try");
    defer b.deinit();

    try testing.expectError(error.WouldBlock, FileLock.acquire(io, abs, .exclusive, .@"try"));
}

const HoldContext = struct {
    io: Io,
    path: []const u8,
    acquired: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
};

fn holdLock(ctx: *HoldContext) void {
    var lock = FileLock.acquire(ctx.io, ctx.path, .exclusive, .@"try") catch {
        ctx.failed.store(true, .release);
        ctx.acquired.store(true, .release);
        return;
    };
    defer lock.deinit();
    ctx.acquired.store(true, .release);
    while (!ctx.release.load(.acquire)) std.atomic.spinLoopHint();
}

test "acquireTimeout polls, times out, and later acquires" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const abs = try absolute(&tmp, io, "lockfile");
    defer testing.allocator.free(abs);

    var ctx: HoldContext = .{ .io = io, .path = abs };
    const thread = try std.Thread.spawn(.{}, holdLock, .{&ctx});
    var joined = false;
    defer if (!joined) {
        ctx.release.store(true, .release);
        thread.join();
    };

    const wait_deadline = nowNs(io) + 5 * std.time.ns_per_s;
    while (!ctx.acquired.load(.acquire)) {
        if (nowNs(io) >= wait_deadline) return error.TestUnexpectedResult;
        try Io.sleep(io, .{ .nanoseconds = 200 * std.time.ns_per_us }, .awake);
    }
    try testing.expect(!ctx.failed.load(.acquire));

    const started = nowNs(io);
    try testing.expectError(
        error.WouldBlock,
        FileLock.acquireTimeout(io, abs, .exclusive, 40 * std.time.ns_per_ms),
    );
    const elapsed = nowNs(io) - started;
    try testing.expect(elapsed >= 20 * std.time.ns_per_ms);
    try testing.expect(elapsed < 5 * std.time.ns_per_s);

    // Zero means one non-blocking attempt.
    try testing.expectError(
        error.WouldBlock,
        FileLock.acquireTimeout(io, abs, .exclusive, 0),
    );

    ctx.release.store(true, .release);
    thread.join();
    joined = true;

    var lock = try FileLock.acquireTimeout(io, abs, .exclusive, 5 * std.time.ns_per_s);
    lock.deinit();

    try testing.expectError(
        error.TimeoutNotSpecified,
        FileLock.acquire(io, abs, .exclusive, .timeout),
    );
}

test "does not truncate and creates missing file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const abs = try absolute(&tmp, io, "lockfile");
    defer testing.allocator.free(abs);
    try tmp.dir.writeFile(io, .{ .sub_path = "lockfile", .data = "keep" });

    var lock = try FileLock.acquire(io, abs, .exclusive, .@"try");
    lock.deinit();

    const data = try tmp.dir.readFileAlloc(io, "lockfile", testing.allocator, .limited(64));
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("keep", data);

    const missing = try absolute(&tmp, io, "created.lock");
    defer testing.allocator.free(missing);
    var created = try FileLock.acquire(io, missing, .exclusive, .@"try");
    created.deinit();
    _ = try tmp.dir.statFile(io, "created.lock", .{});
}

test "setMode upgrades and downgrades" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const abs = try absolute(&tmp, io, "mode.lock");
    defer testing.allocator.free(abs);

    var lock = try FileLock.acquire(io, abs, .shared, .@"try");
    defer lock.deinit();

    try lock.setMode(.exclusive);
    try testing.expectError(error.WouldBlock, FileLock.acquire(io, abs, .shared, .@"try"));
    try testing.expectError(error.WouldBlock, FileLock.acquire(io, abs, .exclusive, .@"try"));

    try lock.setMode(.shared);
    var shared = try FileLock.acquire(io, abs, .shared, .@"try");
    defer shared.deinit();
    try testing.expectError(error.WouldBlock, FileLock.acquire(io, abs, .exclusive, .@"try"));

    lock.release();
    try testing.expectError(error.NotHeld, lock.setMode(.exclusive));
}

test "setMode upgrade fails while another shared lock exists" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const abs = try absolute(&tmp, io, "mode.lock");
    defer testing.allocator.free(abs);

    var first = try FileLock.acquire(io, abs, .shared, .@"try");
    defer first.deinit();
    var second = try FileLock.acquire(io, abs, .shared, .@"try");
    defer second.deinit();

    try testing.expectError(error.WouldBlock, first.setMode(.exclusive));

    // The failed upgrade leaves `first` holding a shared lock.
    var third = try FileLock.acquire(io, abs, .shared, .@"try");
    defer third.deinit();
    try testing.expectError(error.WouldBlock, FileLock.acquire(io, abs, .exclusive, .@"try"));

    second.release();
    third.release();
    try first.setMode(.exclusive);
    try testing.expectError(error.WouldBlock, FileLock.acquire(io, abs, .shared, .@"try"));
}
