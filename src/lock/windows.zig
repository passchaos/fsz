//! Windows `LockFileEx`/`UnlockFileEx` lock backend.
//!
//! Zig 0.16 does not wrap these functions, so the raw kernel32 declarations
//! and the minimal `OVERLAPPED` layout live here. Timeout handling lives in
//! the platform-independent retry loop in `lock.zig`.
//!
//! Runtime status: compile-verified only on this Linux host.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const windows = std.os.windows;

pub const supported = builtin.os.tag == .windows;

comptime {
    if (!supported) @compileError("src/lock/windows.zig is only for Windows targets");
}

const LOCKFILE_FAIL_IMMEDIATELY: windows.DWORD = 0x00000001;
const LOCKFILE_EXCLUSIVE_LOCK: windows.DWORD = 0x00000002;
const whole_file_low: windows.DWORD = 0xFFFFFFFF;
const whole_file_high: windows.DWORD = 0xFFFFFFFF;

/// Minimal layout-compatible OVERLAPPED. Zig 0.16 does not declare it.
const OVERLAPPED = extern struct {
    Internal: windows.ULONG_PTR = 0,
    InternalHigh: windows.ULONG_PTR = 0,
    Offset: windows.DWORD = 0,
    OffsetHigh: windows.DWORD = 0,
    hEvent: ?windows.HANDLE = null,
};

extern "kernel32" fn LockFileEx(
    hFile: windows.HANDLE,
    dwFlags: windows.DWORD,
    dwReserved: windows.DWORD,
    nNumberOfBytesToLockLow: windows.DWORD,
    nNumberOfBytesToLockHigh: windows.DWORD,
    lpOverlapped: *OVERLAPPED,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn UnlockFileEx(
    hFile: windows.HANDLE,
    dwReserved: windows.DWORD,
    nNumberOfBytesToUnlockLow: windows.DWORD,
    nNumberOfBytesToUnlockHigh: windows.DWORD,
    lpOverlapped: *OVERLAPPED,
) callconv(.winapi) windows.BOOL;

pub fn tryLock(file: Io.File, exclusive: bool) !bool {
    var overlapped: OVERLAPPED = .{};
    const flags: windows.DWORD = LOCKFILE_FAIL_IMMEDIATELY |
        (if (exclusive) LOCKFILE_EXCLUSIVE_LOCK else 0);

    if (LockFileEx(file.handle, flags, 0, whole_file_low, whole_file_high, &overlapped) != windows.BOOL.FALSE) {
        return true;
    }
    return switch (windows.GetLastError()) {
        .LOCK_VIOLATION => false,
        .NOT_ENOUGH_MEMORY => error.SystemResources,
        .INVALID_FUNCTION, .INVALID_PARAMETER, .NOT_SUPPORTED => error.Unsupported,
        else => error.Unexpected,
    };
}

pub fn blockingLock(file: Io.File, exclusive: bool) !void {
    var overlapped: OVERLAPPED = .{};
    const flags: windows.DWORD = if (exclusive) LOCKFILE_EXCLUSIVE_LOCK else 0;

    if (LockFileEx(file.handle, flags, 0, whole_file_low, whole_file_high, &overlapped) != windows.BOOL.FALSE) {
        return;
    }
    return switch (windows.GetLastError()) {
        .LOCK_VIOLATION => error.WouldBlock,
        .NOT_ENOUGH_MEMORY => error.SystemResources,
        .INVALID_FUNCTION, .INVALID_PARAMETER, .NOT_SUPPORTED => error.Unsupported,
        else => error.Unexpected,
    };
}

/// Windows has no in-place mode conversion, so unlock and re-lock. If the new
/// mode is unavailable the previous mode is reacquired best-effort.
pub fn setMode(file: Io.File, was_exclusive: bool, want_exclusive: bool) !void {
    if (was_exclusive == want_exclusive) return;
    unlock(file);
    const acquired = tryLock(file, want_exclusive) catch |err| {
        _ = tryLock(file, was_exclusive) catch {};
        return err;
    };
    if (acquired) return;
    _ = tryLock(file, was_exclusive) catch {};
    return error.WouldBlock;
}

pub fn unlock(file: Io.File) void {
    var overlapped: OVERLAPPED = .{};
    _ = UnlockFileEx(file.handle, 0, whole_file_low, whole_file_high, &overlapped);
}
