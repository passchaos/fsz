//! Tests for recursive copying, sparse files, and extended attributes.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;
const copy = @import("copy.zig");
const sparse = @import("copy/sparse.zig");

const copyTree = copy.copyTree;
const removeTree = copy.removeTree;

fn reportsHoles(file: Io.File) bool {
    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const data_rc = linux.lseek(file.handle, 0, 3);
        if (linux.errno(data_rc) != .SUCCESS) return false;
        const hole_rc = linux.lseek(file.handle, 4, 4);
        if (linux.errno(hole_rc) != .SUCCESS) return false;
        return hole_rc > 4;
    }
    return false;
}

test "sparse copy preserves logical size and content" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    const size: u64 = 1 << 20;
    {
        var src = try tmp.dir.createFile(io, "sparse.bin", .{
            .read = true,
            .truncate = true,
        });
        defer src.close(io);
        try src.setLength(io, size);
        try src.writePositionalAll(io, "head", 0);
        try src.writePositionalAll(io, "tail", size - 4);
    }

    var probe = try tmp.dir.openFile(io, "sparse.bin", .{ .mode = .read_only });
    defer probe.close(io);
    const holes = reportsHoles(probe);

    const stats = try copy.copyTree(a, io, tmp.dir, "sparse.bin", tmp.dir, "sparse-copy.bin", .{
        .sparse = true,
    });
    try testing.expectEqual(@as(usize, 1), stats.files);
    try testing.expectEqual(size, stats.bytes);

    const dst_stat = try tmp.dir.statFile(io, "sparse-copy.bin", .{});
    try testing.expectEqual(size, dst_stat.size);

    const data = try tmp.dir.readFileAlloc(io, "sparse-copy.bin", a, .limited(size + 1));
    defer a.free(data);
    try testing.expectEqual(@as(usize, @intCast(size)), data.len);
    try testing.expectEqualStrings("head", data[0..4]);
    try testing.expectEqualStrings("tail", data[data.len - 4 ..]);
    for (data[4 .. data.len - 4]) |byte| {
        if (byte != 0) return error.TestUnexpectedResult;
    }

    if (holes) {
        // Filesystems report holes at their own granularity, so only require
        // that a meaningful hole was skipped rather than an exact byte count.
        try testing.expect(stats.sparse_bytes > 0);
        try testing.expect(sparse.supports(probe));
    }
}

fn setXattr(path: [*:0]const u8, name: [*:0]const u8, value: []const u8) bool {
    const linux = std.os.linux;
    const rc = linux.syscall5(
        .setxattr,
        @intFromPtr(path),
        @intFromPtr(name),
        @intFromPtr(value.ptr),
        value.len,
        0,
    );
    return linux.errno(rc) == .SUCCESS;
}

fn getXattr(path: [*:0]const u8, name: [*:0]const u8, buffer: []u8) ?usize {
    const linux = std.os.linux;
    const rc = linux.syscall4(
        .getxattr,
        @intFromPtr(path),
        @intFromPtr(name),
        @intFromPtr(buffer.ptr),
        buffer.len,
    );
    if (linux.errno(rc) != .SUCCESS) return null;
    return @min(rc, buffer.len);
}

test "reflink copy preserves content when supported" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    try tmp.dir.writeFile(io, .{ .sub_path = "reflink-src.txt", .data = "reflink payload" });
    const stats = try copy.copyTree(a, io, tmp.dir, "reflink-src.txt", tmp.dir, "reflink-dst.txt", .{
        .reflink = true,
    });
    if (stats.reflinks == 0) return error.SkipZigTest;

    const data = try tmp.dir.readFileAlloc(io, "reflink-dst.txt", a, .limited(64));
    defer a.free(data);
    try testing.expectEqualStrings("reflink payload", data);
}

test "symlink timestamps are preserved on Linux" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    try tmp.dir.symLink(io, "target", "link", .{});

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const abs = try std.fs.path.join(a, &.{ path_buf[0..n], "link" });
    defer a.free(abs);
    const abs_z = try a.dupeZ(u8, abs);
    defer a.free(abs_z);

    const stamp: i96 = 1_600_000_000_123_456_789;
    const sec: isize = @intCast(@divFloor(stamp, std.time.ns_per_s));
    const nsec: isize = @intCast(@mod(stamp, std.time.ns_per_s));
    const utime_omit: isize = (1 << 30) - 2;
    const times = [2]std.os.linux.timespec{
        .{ .sec = 0, .nsec = utime_omit },
        .{ .sec = sec, .nsec = nsec },
    };
    const rc = std.os.linux.utimensat(
        std.os.linux.AT.FDCWD,
        abs_z.ptr,
        &times,
        std.os.linux.AT.SYMLINK_NOFOLLOW,
    );
    if (std.os.linux.errno(rc) != .SUCCESS) return error.SkipZigTest;

    _ = try copy.copyTree(a, io, tmp.dir, "link", tmp.dir, "link-copy", .{
        .preserve_times = true,
    });

    const src = try tmp.dir.statFile(io, "link", .{ .follow_symlinks = false });
    const dst = try tmp.dir.statFile(io, "link-copy", .{ .follow_symlinks = false });
    try testing.expectEqual(src.mtime.nanoseconds, dst.mtime.nanoseconds);
}

test "xattr copy preserves user attributes when supported" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    try tmp.dir.writeFile(io, .{ .sub_path = "attr-src.txt", .data = "attributes" });

    const src_z = try tmp.dir.realPathFileAlloc(io, "attr-src.txt", a);
    defer a.free(src_z);
    if (!setXattr(src_z.ptr, "user.fsz_test", "value")) return error.SkipZigTest;

    const stats = try copy.copyTree(a, io, tmp.dir, "attr-src.txt", tmp.dir, "attr-dst.txt", .{
        .preserve_xattrs = true,
    });
    if (stats.xattrs == 0) return error.SkipZigTest;

    const dst_z = try tmp.dir.realPathFileAlloc(io, "attr-dst.txt", a);
    defer a.free(dst_z);
    var buffer: [32]u8 = undefined;
    const len = getXattr(dst_z.ptr, "user.fsz_test", &buffer) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("value", buffer[0..len]);
    try testing.expectEqual(@as(usize, 0), stats.xattr_skipped);
}

fn buildSource(dir: Io.Dir, io: Io) !void {
    try dir.createDirPath(io, "src/sub");
    try dir.writeFile(io, .{ .sub_path = "src/a.txt", .data = "alpha" });
    try dir.writeFile(io, .{ .sub_path = "src/sub/b.bin", .data = "bravo!" });
    try dir.symLink(io, "a.txt", "src/link.txt", .{});
    try dir.symLink(io, "sub", "src/linkdir", .{ .is_directory = true });
}

test "copy tree contents, modes, and symlinks" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try buildSource(tmp.dir, io);

    const stats = try copyTree(testing.allocator, io, tmp.dir, "src", tmp.dir, "dst", .{});
    try testing.expectEqual(@as(usize, 2), stats.files);
    try testing.expectEqual(@as(usize, 2), stats.dirs);
    try testing.expectEqual(@as(usize, 2), stats.symlinks);
    try testing.expectEqual(@as(u64, 11), stats.bytes);

    const a = try tmp.dir.readFileAlloc(io, "dst/a.txt", testing.allocator, .limited(64));
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("alpha", a);
    const b = try tmp.dir.readFileAlloc(io, "dst/sub/b.bin", testing.allocator, .limited(64));
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("bravo!", b);

    var link_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.readLink(io, "dst/link.txt", &link_buf);
    try testing.expectEqualStrings("a.txt", link_buf[0..n]);
}

test "overwrite policy" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try buildSource(tmp.dir, io);
    _ = try copyTree(testing.allocator, io, tmp.dir, "src", tmp.dir, "dst", .{});

    try testing.expectError(
        error.PathAlreadyExists,
        copyTree(testing.allocator, io, tmp.dir, "src", tmp.dir, "dst", .{}),
    );
    _ = try copyTree(testing.allocator, io, tmp.dir, "src", tmp.dir, "dst", .{ .overwrite = true });

    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.txt", .data = "changed" });
    _ = try copyTree(testing.allocator, io, tmp.dir, "src", tmp.dir, "dst", .{ .overwrite = true });
    const data = try tmp.dir.readFileAlloc(io, "dst/a.txt", testing.allocator, .limited(64));
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("changed", data);
}

test "symlink skip and follow" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try buildSource(tmp.dir, io);

    const skipped = try copyTree(testing.allocator, io, tmp.dir, "src", tmp.dir, "skip", .{
        .symlinks = .skip,
    });
    try testing.expectEqual(@as(usize, 2), skipped.files);
    try testing.expectEqual(@as(usize, 2), skipped.dirs);
    try testing.expectEqual(@as(usize, 0), skipped.symlinks);
    try testing.expectEqual(@as(usize, 2), skipped.skipped);

    const followed = try copyTree(testing.allocator, io, tmp.dir, "src", tmp.dir, "follow", .{
        .symlinks = .follow,
    });
    try testing.expectEqual(@as(usize, 0), followed.symlinks);
    try testing.expectEqual(@as(usize, 4), followed.files);
    try testing.expectEqual(@as(usize, 3), followed.dirs);

    const via_link = try tmp.dir.readFileAlloc(io, "follow/link.txt", testing.allocator, .limited(64));
    defer testing.allocator.free(via_link);
    try testing.expectEqualStrings("alpha", via_link);
    const in_linkdir = try tmp.dir.readFileAlloc(io, "follow/linkdir/b.bin", testing.allocator, .limited(64));
    defer testing.allocator.free(in_linkdir);
    try testing.expectEqualStrings("bravo!", in_linkdir);
}

test "preserve times for files and directories" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try buildSource(tmp.dir, io);

    const stamp: Io.Timestamp = .{ .nanoseconds = 1_600_000_000_123_456_789 };
    {
        var f = try tmp.dir.openFile(io, "src/a.txt", .{ .mode = .read_write });
        defer f.close(io);
        try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = stamp } });
    }
    {
        var d = try tmp.dir.openDir(io, "src/sub", .{});
        defer d.close(io);
        var f = try d.openFile(io, ".", .{ .mode = .read_only, .allow_directory = true });
        defer f.close(io);
        try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = stamp } });
    }

    const src_file = try tmp.dir.statFile(io, "src/a.txt", .{});
    const src_dir = try tmp.dir.statFile(io, "src/sub", .{});
    const stats = try copyTree(testing.allocator, io, tmp.dir, "src", tmp.dir, "dst", .{
        .preserve_times = true,
    });
    try testing.expectEqual(@as(usize, 2), stats.files);

    const dst_file = try tmp.dir.statFile(io, "dst/a.txt", .{});
    const dst_dir = try tmp.dir.statFile(io, "dst/sub", .{});
    try testing.expectEqual(src_file.mtime.nanoseconds, dst_file.mtime.nanoseconds);
    try testing.expectEqual(src_dir.mtime.nanoseconds, dst_dir.mtime.nanoseconds);
}

test "hardlink policy links files or falls back" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try buildSource(tmp.dir, io);

    const stats = try copyTree(testing.allocator, io, tmp.dir, "src", tmp.dir, "dst", .{
        .hardlinks = .link,
    });
    try testing.expectEqual(@as(usize, 2), stats.files);
    try testing.expectEqual(@as(usize, 2), stats.symlinks);

    const a = try tmp.dir.readFileAlloc(io, "dst/a.txt", testing.allocator, .limited(64));
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("alpha", a);

    if (stats.hardlink_fallbacks != 0) return error.SkipZigTest;
    try testing.expectEqual(@as(usize, 2), stats.hardlinks);
    try testing.expectEqual(@as(usize, 0), stats.hardlink_fallbacks);

    const src_st = try tmp.dir.statFile(io, "src/a.txt", .{});
    const dst_st = try tmp.dir.statFile(io, "dst/a.txt", .{});
    try testing.expectEqual(src_st.inode, dst_st.inode);

    const src_bin = try tmp.dir.statFile(io, "src/sub/b.bin", .{});
    const dst_bin = try tmp.dir.statFile(io, "dst/sub/b.bin", .{});
    try testing.expectEqual(src_bin.inode, dst_bin.inode);
}

test "copy single file and remove tree" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "one.txt", .data = "1" });

    _ = try copyTree(testing.allocator, io, tmp.dir, "one.txt", tmp.dir, "two.txt", .{});
    const data = try tmp.dir.readFileAlloc(io, "two.txt", testing.allocator, .limited(8));
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("1", data);

    try removeTree(io, tmp.dir, "two.txt", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "two.txt", .{}));

    try removeTree(io, tmp.dir, "missing", .{});
    try testing.expectError(error.FileNotFound, removeTree(io, tmp.dir, "missing", .{
        .ignore_missing = false,
    }));

    try buildSource(tmp.dir, io);
    try removeTree(io, tmp.dir, "src", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "src", .{}));
}

test {
    _ = @import("copy_test.zig");
}
