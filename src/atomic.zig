//! Atomic file replacement.
//!
//! Data is written to a uniquely named temporary file in the same directory,
//! optionally fsync'ed, and then renamed over the destination. Rename within
//! one directory is atomic on POSIX filesystems and on NTFS.

const std = @import("std");
const Io = std.Io;
const path = @import("path.zig");
const durable = @import("durable.zig");
const batch = @import("atomic/batch.zig");

pub const FileSpec = batch.FileSpec;
pub const BatchOptions = batch.BatchOptions;
pub const BatchStats = batch.BatchStats;
pub const writeMany = batch.writeMany;

pub const WriteOptions = struct {
    /// fsync the temporary file before renaming it into place.
    sync_data: bool = true,
    /// fsync the containing directory after the rename, making the rename
    /// itself durable across power loss.
    sync_dir: bool = false,
    /// Permissions for the new file. `null` uses the platform default unless
    /// `preserve_mode` applies. An explicit mode always wins.
    mode: ?Io.File.Permissions = null,
    /// When replacing an existing regular file and `mode == null`, reuse the
    /// existing file's permissions instead of the platform default.
    preserve_mode: bool = true,
    /// If the final rename fails with `error.CrossDevice`, copy the data to a
    /// fresh temporary file in the target directory and rename that instead.
    /// This is a last-resort fallback; the normal same-directory rename path
    /// is atomic and preferred.
    fallback_copy: bool = false,
};

/// Internal test hook: when set, the next rename attempt fails with this
/// error. Not part of the public API.
var test_force_rename_error: ?anyerror = null;

fn takeForcedRenameError() ?anyerror {
    const err = test_force_rename_error;
    test_force_rename_error = null;
    return err;
}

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

    const permissions = try targetPermissions(parent_dir, io, base, options);

    var name_buf: [Io.Dir.max_name_bytes + 64]u8 = undefined;
    const temp_name = try createTempWithData(
        parent_dir,
        io,
        base,
        bytes,
        options,
        permissions,
        &name_buf,
    );

    var temp_consumed = false;
    defer if (!temp_consumed) parent_dir.deleteFile(io, temp_name) catch {};

    if (takeForcedRenameError()) |forced| {
        try handleRenameError(forced, parent_dir, io, base, bytes, options, permissions);
        // The fallback consumed its own temp; the primary temp remains and is
        // removed by the defer.
        if (options.sync_dir) try durable.syncDir(parent_dir, io);
        return;
    }

    parent_dir.rename(temp_name, parent_dir, base, io) catch |err| {
        try handleRenameError(err, parent_dir, io, base, bytes, options, permissions);
        if (options.sync_dir) try durable.syncDir(parent_dir, io);
        return;
    };
    temp_consumed = true;

    if (options.sync_dir) try durable.syncDir(parent_dir, io);
}

fn targetPermissions(
    parent_dir: Io.Dir,
    io: Io,
    base: []const u8,
    options: WriteOptions,
) !Io.File.Permissions {
    if (options.mode) |mode| return mode;
    if (!options.preserve_mode) return .default_file;

    const st = parent_dir.statFile(io, base, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .default_file,
        else => return err,
    };
    if (st.kind != .file) return .default_file;
    return st.permissions;
}

fn createTempWithData(
    parent_dir: Io.Dir,
    io: Io,
    base: []const u8,
    bytes: []const u8,
    options: WriteOptions,
    permissions: Io.File.Permissions,
    name_buf: *[Io.Dir.max_name_bytes + 64]u8,
) ![]const u8 {
    var attempt: usize = 0;
    while (attempt < 32) : (attempt += 1) {
        var random_bytes: [8]u8 = undefined;
        io.random(&random_bytes);
        const random_value = std.mem.readInt(u64, &random_bytes, .little);
        const temp_name = std.fmt.bufPrint(name_buf, ".{s}.fsz-tmp-{x}", .{
            base,
            random_value,
        }) catch return error.NameTooLong;

        const file = parent_dir.createFile(io, temp_name, .{
            .read = true,
            .truncate = true,
            .exclusive = true,
            .permissions = permissions,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };

        var complete = false;
        defer {
            file.close(io);
            if (!complete) parent_dir.deleteFile(io, temp_name) catch {};
        }
        try file.writeStreamingAll(io, bytes);
        if (options.sync_data) try file.sync(io);
        complete = true;
        return temp_name;
    }
    return error.PathAlreadyExists;
}

fn handleRenameError(
    err: anyerror,
    parent_dir: Io.Dir,
    io: Io,
    base: []const u8,
    bytes: []const u8,
    options: WriteOptions,
    permissions: Io.File.Permissions,
) !void {
    if (err != error.CrossDevice) return err;
    if (!options.fallback_copy) return err;

    var fallback_buf: [Io.Dir.max_name_bytes + 64]u8 = undefined;
    const fallback_name = try createTempWithData(
        parent_dir,
        io,
        base,
        bytes,
        options,
        permissions,
        &fallback_buf,
    );
    var fallback_consumed = false;
    defer if (!fallback_consumed) parent_dir.deleteFile(io, fallback_name) catch {};

    try parent_dir.rename(fallback_name, parent_dir, base, io);
    fallback_consumed = true;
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

fn testPermissions(bits: u32) Io.File.Permissions {
    if (comptime @hasDecl(Io.File.Permissions, "fromMode")) {
        return .fromMode(@intCast(bits));
    }
    return .default_file;
}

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
        .mode = testPermissions(0o600),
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

test "preserve mode when replacing without explicit mode" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    try writeFile(tmp.dir, io, "keep", "one", .{
        .mode = testPermissions(0o700),
        .sync_data = false,
    });

    // Default preserve_mode reuses the existing file's permissions.
    try writeFile(tmp.dir, io, "keep", "two", .{ .sync_data = false });
    const preserved = try tmp.dir.statFile(io, "keep", .{});
    if (comptime @hasDecl(Io.File.Permissions, "toMode")) {
        try testing.expectEqual(@as(std.posix.mode_t, 0o700), preserved.permissions.toMode() & 0o777);
    }

    // Opting out restores the platform default (no execute bits from 0o666).
    try writeFile(tmp.dir, io, "keep", "three", .{
        .sync_data = false,
        .preserve_mode = false,
    });
    const reset = try tmp.dir.statFile(io, "keep", .{});
    if (comptime @hasDecl(Io.File.Permissions, "toMode")) {
        try testing.expectEqual(@as(std.posix.mode_t, 0), reset.permissions.toMode() & 0o111);
    }

    // An explicit mode always wins.
    try writeFile(tmp.dir, io, "keep", "four", .{
        .sync_data = false,
        .mode = testPermissions(0o640),
    });
    const explicit = try tmp.dir.statFile(io, "keep", .{});
    if (comptime @hasDecl(Io.File.Permissions, "toMode")) {
        try testing.expectEqual(@as(std.posix.mode_t, 0o640), explicit.permissions.toMode() & 0o777);
    }
}

test "cross-device rename fallback copies and cleans up" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    defer test_force_rename_error = null;

    test_force_rename_error = error.CrossDevice;
    try writeFile(tmp.dir, io, "fallback.txt", "fallback-data", .{
        .fallback_copy = true,
        .sync_data = false,
    });
    const data = try tmp.dir.readFileAlloc(io, "fallback.txt", testing.allocator, .limited(64));
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("fallback-data", data);

    var count: usize = 0;
    var it = tmp.dir.iterate();
    while (try it.next(io)) |entry| {
        count += 1;
        try testing.expectEqualStrings("fallback.txt", entry.name);
    }
    try testing.expectEqual(@as(usize, 1), count);

    // Without the fallback the cross-device error is returned and the
    // temporary file is removed.
    test_force_rename_error = error.CrossDevice;
    try testing.expectError(
        error.CrossDevice,
        writeFile(tmp.dir, io, "failed.txt", "x", .{
            .fallback_copy = false,
            .sync_data = false,
        }),
    );
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "failed.txt", .{}));

    count = 0;
    it = tmp.dir.iterate();
    while (try it.next(io)) |entry| {
        count += 1;
        try testing.expectEqualStrings("fallback.txt", entry.name);
    }
    try testing.expectEqual(@as(usize, 1), count);
}

test "invalid paths rejected" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try testing.expectError(error.InvalidPath, writeFile(tmp.dir, io, "", "x", .{}));
    try testing.expectError(error.InvalidPath, writeFile(tmp.dir, io, "dir/", "x", .{}));
}

test {
    _ = @import("atomic/batch.zig");
}
