//! Tests for sparse and extended-attribute copying.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;
const copy = @import("copy.zig");
const sparse = @import("copy/sparse.zig");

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
