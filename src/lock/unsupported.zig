//! Explicit degradation for platforms without a native lock implementation.

const std = @import("std");
const Io = std.Io;

pub const supported = false;

pub fn tryLock(file: Io.File, exclusive: bool) !bool {
    _ = file;
    _ = exclusive;
    return error.Unsupported;
}

pub fn blockingLock(file: Io.File, exclusive: bool) !void {
    _ = file;
    _ = exclusive;
    return error.Unsupported;
}

pub fn setMode(file: Io.File, was_exclusive: bool, want_exclusive: bool) !void {
    _ = file;
    _ = was_exclusive;
    _ = want_exclusive;
    return error.Unsupported;
}

pub fn unlock(file: Io.File) void {
    _ = file;
}
