//! Raw kqueue/kevent interfaces for the macOS/BSD watcher backend.
//!
//! Zig 0.16 exposes `std.posix.system.kqueue`/`kevent` but does not provide a
//! portable error-mapping wrapper for the watcher, so the syscall calls and
//! errno translation live here.

const std = @import("std");

/// Creates a kqueue descriptor.
pub fn openQueue() !i32 {
    const rc = std.posix.system.kqueue();
    switch (std.posix.errno(rc)) {
        .SUCCESS => return @intCast(rc),
        .MFILE, .NFILE => return error.SystemFdQuotaExceeded,
        .NOMEM => return error.SystemResources,
        else => return error.Unsupported,
    }
}

/// Submits `changes` and waits up to `timeout` for events into `events`.
/// A null timeout blocks indefinitely.
pub fn kevent(
    kq: i32,
    changes: []const std.posix.Kevent,
    events: []std.posix.Kevent,
    timeout: ?*const std.posix.timespec,
) !usize {
    const rc = std.posix.system.kevent(
        kq,
        changes.ptr,
        @intCast(changes.len),
        events.ptr,
        @intCast(events.len),
        timeout,
    );
    switch (std.posix.errno(rc)) {
        .SUCCESS => return @intCast(rc),
        .INTR => return error.Interrupted,
        .ACCES => return error.AccessDenied,
        .BADF => return error.WatcherClosed,
        .FAULT => return error.Unexpected,
        .INVAL => return error.Unsupported,
        .NOENT => return error.EventNotFound,
        .NOMEM => return error.SystemResources,
        .SRCH => return error.ProcessNotFound,
        else => return error.Unexpected,
    }
}
