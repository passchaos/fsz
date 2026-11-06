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
pub const Wait = enum { blocking, @"try" };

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
        return acquireLinux(io, file_path, mode, wait);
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

fn acquireLinux(io: Io, file_path: []const u8, mode: Mode, wait: Wait) !FileLock {
    var file = try openLockFile(io, file_path);
    errdefer file.close(io);

    var flock: linux.Flock = std.mem.zeroes(linux.Flock);
    flock.type = switch (mode) {
        .exclusive => linux.F.WRLCK,
        .shared => linux.F.RDLCK,
    };
    flock.whence = linux.SEEK.SET;
    const cmd: i32 = switch (wait) {
        .blocking => linux.F.OFD_SETLKW,
        .@"try" => linux.F.OFD_SETLK,
    };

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
