//! Durability barriers.
//!
//! `syncFile` is `fsync`-equivalent. `syncDir` flushes directory metadata
//! (entry creation/rename/unlink) on POSIX. On Windows there is no reliable
//! directory-handle flush contract, so `syncDir` returns `error.Unsupported`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const path_mod = @import("path.zig");

pub const SyncError = Io.File.SyncError || error{Unsupported};

/// Flushes file contents and metadata to stable storage.
pub fn syncFile(file: Io.File, io: Io) SyncError!void {
    return file.sync(io);
}

/// Flushes file contents and the metadata required to retrieve them.
///
/// On POSIX this uses `fdatasync`, which avoids flushing unrelated metadata
/// such as timestamps. Platforms without it fall back to `syncFile`.
pub fn syncFileData(file: Io.File, io: Io) !void {
    if (comptime @hasDecl(std.posix, "fdatasync") and builtin.os.tag != .windows) {
        return std.posix.fdatasync(file.handle);
    }
    return syncFile(file, io);
}

/// Flushes directory metadata to stable storage.
///
/// The directory is reopened as a read-only descriptor because some `Dir`
/// handles (for example O_PATH descriptors) cannot be fsync'ed directly.
pub fn syncDir(dir: Io.Dir, io: Io) !void {
    if (comptime builtin.os.tag == .windows) return error.Unsupported;
    var as_file = try dir.openFile(io, ".", .{ .allow_directory = true });
    defer as_file.close(io);
    return as_file.sync(io);
}

/// Flushes whatever object `path` refers to: a regular file or a directory.
///
/// Relative paths are resolved against the current working directory.
pub fn syncPath(io: Io, path: []const u8) !void {
    if (path.len == 0) return error.FileNotFound;
    const cwd = Io.Dir.cwd();
    const abs = path_mod.isAbsolute(path);

    const st = try cwd.statFile(io, path, .{});

    if (st.kind == .directory) {
        var dir = if (abs)
            try Io.Dir.openDirAbsolute(io, path, .{})
        else
            try cwd.openDir(io, path, .{});
        defer dir.close(io);
        return syncDir(dir, io);
    }

    var file = if (abs)
        try Io.Dir.openFileAbsolute(io, path, .{})
    else
        try cwd.openFile(io, path, .{});
    defer file.close(io);
    return syncFile(file, io);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "sync file, file data, dir, and path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "hello" });

    {
        var f = try tmp.dir.openFile(io, "a.txt", .{ .mode = .read_write });
        defer f.close(io);
        try syncFile(f, io);
        try syncFileData(f, io);
    }

    try syncDir(tmp.dir, io);

    const a = testing.allocator;
    var abs_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const abs_len = try tmp.dir.realPath(io, &abs_buf);
    const abs_file = try path_mod.join(a, &.{ abs_buf[0..abs_len], "a.txt" });
    defer a.free(abs_file);
    const abs_dir = try path_mod.join(a, &.{abs_buf[0..abs_len]});
    defer a.free(abs_dir);

    try syncPath(io, abs_file);
    try syncPath(io, abs_dir);
}

test "syncPath rejects empty" {
    try testing.expectError(error.FileNotFound, syncPath(testing.io, ""));
}
