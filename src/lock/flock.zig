//! macOS/BSD `flock` lock backend.
//!
//! `flock` locks are associated with the open file description, so separate
//! opens conflict as the public API requires. Timeout handling lives in the
//! platform-independent retry loop in `lock.zig`; this file only performs one
//! non-blocking attempt or one blocking call.
//!
//! Runtime status: compile-verified only on this Linux host.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;

pub const supported = switch (builtin.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};

comptime {
    if (!supported) @compileError("src/lock/flock.zig is only for macOS/BSD targets");
}

/// `flock(2)`. Declared locally so this backend does not depend on whether
/// `std.posix.system` exposes the libc wrapper for a given BSD target.
extern "c" fn flock(fd: posix.fd_t, operation: c_int) c_int;

pub fn tryLock(file: Io.File, exclusive: bool) !bool {
    const base: c_int = if (exclusive) posix.LOCK.EX else posix.LOCK.SH;
    const op: c_int = base | @as(c_int, posix.LOCK.NB);
    while (true) {
        switch (posix.errno(flock(file.handle, op))) {
            .SUCCESS => return true,
            .INTR => continue,
            .AGAIN, .ACCES => return false,
            .NOLCK, .NOMEM => return error.SystemResources,
            .OPNOTSUPP => return error.Unsupported,
            else => return error.Unexpected,
        }
    }
}

pub fn blockingLock(file: Io.File, exclusive: bool) !void {
    const op: c_int = if (exclusive) posix.LOCK.EX else posix.LOCK.SH;
    while (true) {
        switch (posix.errno(flock(file.handle, op))) {
            .SUCCESS => return,
            .INTR => continue,
            .AGAIN, .ACCES => return error.WouldBlock,
            .NOLCK, .NOMEM => return error.SystemResources,
            .OPNOTSUPP => return error.Unsupported,
            else => return error.Unexpected,
        }
    }
}

pub fn unlock(file: Io.File) void {
    while (true) {
        switch (posix.errno(flock(file.handle, posix.LOCK.UN))) {
            .SUCCESS => return,
            .INTR => continue,
            // Unlocking an already-unlocked descriptor is harmless.
            .AGAIN, .ACCES => return,
            else => return,
        }
    }
}
