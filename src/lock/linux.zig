//! Linux open-file-description (OFD) fcntl lock backend.
//!
//! OFD locks conflict between separate open descriptions, including two opens
//! in the same process, which matches the semantics expected by `FileLock`.
//! This backend is runtime-tested on Linux.

const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;

pub const supported = true;

pub fn tryLock(file: Io.File, exclusive: bool) !bool {
    var flock: linux.Flock = std.mem.zeroes(linux.Flock);
    flock.type = lockType(exclusive);
    flock.whence = linux.SEEK.SET;

    while (true) {
        const rc = linux.fcntl(file.handle, linux.F.OFD_SETLK, @intFromPtr(&flock));
        switch (linux.errno(rc)) {
            .SUCCESS => return true,
            .INTR => continue,
            .AGAIN, .ACCES => return false,
            .DEADLK => return error.Deadlock,
            .NOLCK, .NOMEM => return error.SystemResources,
            .INVAL, .NOSYS, .OPNOTSUPP => return error.Unsupported,
            else => return error.Unexpected,
        }
    }
}

pub fn blockingLock(file: Io.File, exclusive: bool) !void {
    var flock: linux.Flock = std.mem.zeroes(linux.Flock);
    flock.type = lockType(exclusive);
    flock.whence = linux.SEEK.SET;

    while (true) {
        const rc = linux.fcntl(file.handle, linux.F.OFD_SETLKW, @intFromPtr(&flock));
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            .AGAIN, .ACCES => return error.WouldBlock,
            .DEADLK => return error.Deadlock,
            .NOLCK, .NOMEM => return error.SystemResources,
            .INVAL, .NOSYS, .OPNOTSUPP => return error.Unsupported,
            else => return error.Unexpected,
        }
    }
}

/// Replaces the OFD lock with the requested mode. `F_OFD_SETLK` keeps the
/// existing lock when the new request conflicts, so a failed upgrade leaves
/// the shared lock intact.
pub fn setMode(file: Io.File, was_exclusive: bool, want_exclusive: bool) !void {
    _ = was_exclusive;
    var flock: linux.Flock = std.mem.zeroes(linux.Flock);
    flock.type = lockType(want_exclusive);
    flock.whence = linux.SEEK.SET;

    while (true) {
        const rc = linux.fcntl(file.handle, linux.F.OFD_SETLK, @intFromPtr(&flock));
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            .AGAIN, .ACCES => return error.WouldBlock,
            .DEADLK => return error.Deadlock,
            .NOLCK, .NOMEM => return error.SystemResources,
            .INVAL, .NOSYS, .OPNOTSUPP => return error.Unsupported,
            else => return error.Unexpected,
        }
    }
}

pub fn unlock(file: Io.File) void {
    var flock: linux.Flock = std.mem.zeroes(linux.Flock);
    flock.type = linux.F.UNLCK;
    flock.whence = linux.SEEK.SET;
    _ = linux.fcntl(file.handle, linux.F.OFD_SETLK, @intFromPtr(&flock));
}

fn lockType(exclusive: bool) i16 {
    return if (exclusive) linux.F.WRLCK else linux.F.RDLCK;
}
