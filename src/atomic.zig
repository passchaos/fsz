//! Atomic file replacement.
//!
//! Data is written to a uniquely named temporary file in the same directory,
//! optionally fsync'ed, and then renamed over the destination. Rename within
//! one directory is atomic on POSIX filesystems and on NTFS.

const std = @import("std");
const Io = std.Io;
const path = @import("path.zig");
const durable = @import("durable.zig");

pub const WriteOptions = struct {
    /// fsync the temporary file before renaming it into place.
    sync_data: bool = true,
    /// fsync the containing directory after the rename, making the rename
    /// itself durable across power loss.
    sync_dir: bool = false,
    /// Permissions for the new file. `null` uses the platform default.
    /// When replacing an existing file this replaces its permissions too.
    mode: ?Io.File.Permissions = null,
};

/// Writes `bytes` to `sub_path` inside `dir`, replacing an existing file
/// atomically. The temporary file is removed if any step fails.
pub fn writeFile(
    dir: Io.Dir,
    io: Io,
    sub_path: []const u8,
    bytes: []const u8,
    options: WriteOptions,
) !void {
    if (sub_path.len == 0 or sub_path[sub_path.len - 1] == '/') return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, sub_path, 0) != null) return error.InvalidPath;
    const base = path.basename(sub_path);
    if (base.len == 0) return error.InvalidPath;
    const parent = path.dirname(sub_path);

    var parent_dir = dir;
    var close_parent = false;
    if (!std.mem.eql(u8, parent, ".")) {
        parent_dir = try dir.openDir(io, parent, .{});
        close_parent = true;
    }
    defer if (close_parent) parent_dir.close(io);

    var name_buf: [Io.Dir.max_name_bytes + 64]u8 = undefined;
    var attempt: usize = 0;
    while (attempt < 32) : (attempt += 1) {
        var random_bytes: [8]u8 = undefined;
        io.random(&random_bytes);
        const random_value = std.mem.readInt(u64, &random_bytes, .little);
        const temp_name = std.fmt.bufPrint(&name_buf, ".{s}.fsz-tmp-{x}", .{
            base,
            random_value,
        }) catch return error.NameTooLong;

        const file = parent_dir.createFile(io, temp_name, .{
            .read = true,
            .truncate = true,
            .exclusive = true,
            .permissions = options.mode orelse .default_file,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };

        var temp_consumed = false;
        defer if (!temp_consumed) parent_dir.deleteFile(io, temp_name) catch {};

        {
            defer file.close(io);
            try file.writeStreamingAll(io, bytes);
            if (options.sync_data) try file.sync(io);
        }

        try parent_dir.rename(temp_name, parent_dir, base, io);
        temp_consumed = true;

        if (options.sync_dir) try durable.syncDir(parent_dir, io);
        return;
    }
    return error.PathAlreadyExists;
}

/// Writes to an absolute path. The parent directory must already exist.
pub fn writeFileAbsolute(
    io: Io,
    absolute_path: []const u8,
    bytes: []const u8,
    options: WriteOptions,
) !void {
    if (!path.isAbsolute(absolute_path)) return error.NotAbsolute;
    const parent = path.dirname(absolute_path);
    const base = path.basename(absolute_path);
    if (base.len == 0) return error.InvalidPath;
    var parent_dir = try Io.Dir.openDirAbsolute(io, parent, .{});
    defer parent_dir.close(io);
    return writeFile(parent_dir, io, base, bytes, options);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "write and overwrite" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    try writeFile(tmp.dir, io, "a.txt", "first", .{});
    const first = try tmp.dir.readFileAlloc(io, "a.txt", testing.allocator, .limited(64));
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("first", first);

    try writeFile(tmp.dir, io, "a.txt", "second", .{ .sync_dir = true });
    const second = try tmp.dir.readFileAlloc(io, "a.txt", testing.allocator, .limited(64));
    defer testing.allocator.free(second);
    try testing.expectEqualStrings("second", second);
}

test "write in subdirectory and no temp leftovers" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;

    try tmp.dir.createDir(io, "sub", .default_dir);
    try writeFile(tmp.dir, io, "sub/a.txt", "hello", .{ .sync_dir = true });

    var it = tmp.dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| {
        count += 1;
        try testing.expectEqualStrings("sub", entry.name);
    }
    try testing.expectEqual(@as(usize, 1), count);

    var sub = try tmp.dir.openDir(io, "sub", .{ .iterate = true });
    defer sub.close(io);
    var sub_it = sub.iterate();
    var sub_count: usize = 0;
    while (try sub_it.next(io)) |entry| {
        sub_count += 1;
        try testing.expectEqualStrings("a.txt", entry.name);
    }
    try testing.expectEqual(@as(usize, 1), sub_count);
}

test "mode is applied" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    try writeFile(tmp.dir, io, "secret", "x", .{
        .mode = .fromMode(0o600),
        .sync_data = false,
    });
    const st = try tmp.dir.statFile(io, "secret", .{});
    if (comptime @hasDecl(Io.File.Permissions, "toMode")) {
        try testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
    }
}

test "writeFileAbsolute" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &buf);
    const abs = try path.join(a, &.{ buf[0..dir_len], "abs.txt" });
    defer a.free(abs);

    try writeFileAbsolute(io, abs, "absolute", .{});
    const data = try tmp.dir.readFileAlloc(io, "abs.txt", a, .limited(64));
    defer a.free(data);
    try testing.expectEqualStrings("absolute", data);

    try testing.expectError(error.NotAbsolute, writeFileAbsolute(io, "relative.txt", "x", .{}));
}

test "invalid paths rejected" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try testing.expectError(error.InvalidPath, writeFile(tmp.dir, io, "", "x", .{}));
    try testing.expectError(error.InvalidPath, writeFile(tmp.dir, io, "dir/", "x", .{}));
}
