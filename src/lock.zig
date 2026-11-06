//! Advisory whole-file locks using Linux open-file-description (OFD) fcntl
//! locks.
//!
//! On non-Linux platforms `acquire` returns `error.Unsupported`. Lock files
//! are created if they do not exist, but their contents are never truncated.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Io = std.Io;
const path = @import("path.zig");

pub const Mode = enum { exclusive, shared };
pub const Wait = enum {
    blocking,
    @"try",
    /// Poll until a deadline. Only meaningful with `acquireTimeout`;
    /// `acquire` returns `error.TimeoutNotSpecified` for this value.
    timeout,
};

/// Poll interval used by `acquireTimeout` while the lock is held elsewhere.
pub const timeout_poll_interval_ns: u64 = std.time.ns_per_ms;

/// An owned lock. The lock is released by `release`/`deinit`; closing the
/// descriptor also releases it at the kernel level.
pub const FileLock = struct {
    io: Io,
    file: Io.File,
    held: bool,

    /// Acquires a lock on `file_path`. Relative paths are resolved against the
    /// current working directory. A missing file is created.
    ///
    /// With `.try`, `error.WouldBlock` is returned when the lock is
    /// unavailable. With `.blocking`, the call waits until it can be acquired.
    pub fn acquire(io: Io, file_path: []const u8, mode: Mode, wait: Wait) !FileLock {
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        return switch (wait) {
            .blocking => acquireLinux(io, file_path, mode, true),
            .@"try" => acquireLinux(io, file_path, mode, false),
            .timeout => error.TimeoutNotSpecified,
        };
    }

    /// Acquires a lock, polling a non-blocking OFD lock until `timeout_ns`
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
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        var file = try openLockFile(io, file_path);
        errdefer file.close(io);

        var flock: linux.Flock = std.mem.zeroes(linux.Flock);
        flock.type = lockType(mode);
        flock.whence = linux.SEEK.SET;

        const start = nowNs(io);
        const deadline: ?i96 = if (timeout_ns == std.math.maxInt(u64))
            null
        else
            start + @as(i96, @intCast(timeout_ns));

        while (true) {
            const rc = linux.fcntl(file.handle, linux.F.OFD_SETLK, @intFromPtr(&flock));
            switch (linux.errno(rc)) {
                .SUCCESS => return .{ .io = io, .file = file, .held = true },
                .INTR => continue,
                .AGAIN, .ACCES => {
                    const now = nowNs(io);
                    var sleep_ns: u64 = timeout_poll_interval_ns;
                    if (deadline) |d| {
                        if (now >= d) return error.WouldBlock;
                        const remaining: u64 = @intCast(d - now);
                        if (remaining < sleep_ns) sleep_ns = remaining;
                    }
                    try Io.sleep(io, .{ .nanoseconds = sleep_ns }, .awake);
                },
                .DEADLK => return error.Deadlock,
                .NOLCK, .NOMEM => return error.SystemResources,
                .INVAL, .NOSYS, .OPNOTSUPP => return error.Unsupported,
                else => return error.Unexpected,
            }
        }
    }

    /// Releases the lock and closes the descriptor. Idempotent.
    pub fn release(self: *FileLock) void {
        if (!self.held) return;
        if (comptime builtin.os.tag == .linux) {
            var flock: linux.Flock = std.mem.zeroes(linux.Flock);
            flock.type = linux.F.UNLCK;
            flock.whence = linux.SEEK.SET;
            _ = linux.fcntl(self.file.handle, linux.F.OFD_SETLK, @intFromPtr(&flock));
        }
        self.file.close(self.io);
        self.held = false;
    }

    pub fn deinit(self: *FileLock) void {
        self.release();
        self.* = undefined;
    }
};

fn lockType(mode: Mode) i16 {
    return switch (mode) {
        .exclusive => linux.F.WRLCK,
        .shared => linux.F.RDLCK,
    };
}

fn acquireLinux(io: Io, file_path: []const u8, mode: Mode, blocking: bool) !FileLock {
    var file = try openLockFile(io, file_path);
    errdefer file.close(io);

    var flock: linux.Flock = std.mem.zeroes(linux.Flock);
    flock.type = lockType(mode);
    flock.whence = linux.SEEK.SET;
    const cmd: i32 = if (blocking) linux.F.OFD_SETLKW else linux.F.OFD_SETLK;

    while (true) {
        const rc = linux.fcntl(file.handle, cmd, @intFromPtr(&flock));
        switch (linux.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            .AGAIN, .ACCES => return error.WouldBlock,
            .DEADLK => return error.Deadlock,
            .NOLCK, .NOMEM => return error.SystemResources,
            .INVAL, .NOSYS, .OPNOTSUPP => return error.Unsupported,
            else => return error.Unexpected,
        }
    }

    return .{ .io = io, .file = file, .held = true };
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
