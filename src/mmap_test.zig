//! Tests for `mmap.zig`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;
const Map = @import("mmap.zig").Map;
const path = @import("path.zig");

fn absolute(tmp: *testing.TmpDir, io: Io, name: []const u8) ![]u8 {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    return path.join(testing.allocator, &.{ buf[0..n], name });
}

test "read-only mapping" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "data.bin", .data = "hello world" });

    const abs = try absolute(&tmp, io, "data.bin");
    defer testing.allocator.free(abs);
    var map = try Map.openReadOnly(io, abs);
    defer map.deinit();

    try testing.expectEqualStrings("hello world", map.bytes());
    try map.flush();
}

test "read-write mapping flush" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "data.bin", .data = "hello world" });

    const abs = try absolute(&tmp, io, "data.bin");
    defer testing.allocator.free(abs);
    var map = try Map.openReadWrite(io, abs);
    try testing.expectEqual(@as(usize, 11), map.bytes().len);
    map.bytesMut()[0] = 'H';
    try map.flush();
    map.deinit();

    const data = try tmp.dir.readFileAlloc(io, "data.bin", testing.allocator, .limited(64));
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("Hello world", data);
}

test "flushRange syncs a page-aligned subrange" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var data: [8192]u8 = undefined;
    @memset(&data, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "range.bin", .data = &data });

    const abs = try absolute(&tmp, io, "range.bin");
    defer testing.allocator.free(abs);
    var map = try Map.openReadWrite(io, abs);
    defer map.deinit();

    map.bytesMut()[4096] = 'y';
    try map.flushRange(4096, 1);

    const read = try tmp.dir.readFileAlloc(io, "range.bin", testing.allocator, .limited(8193));
    defer testing.allocator.free(read);
    try testing.expectEqual(@as(u8, 'y'), read[4096]);
}

test "empty file maps as empty" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "empty.bin", .data = "" });

    const abs = try absolute(&tmp, io, "empty.bin");
    defer testing.allocator.free(abs);
    var map = try Map.openReadWrite(io, abs);
    defer map.deinit();
    try testing.expectEqual(@as(usize, 0), map.bytes().len);
    try testing.expectEqual(@as(usize, 0), map.bytesMut().len);
    try map.flush();
}

test "missing file and directory rejected" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const missing = try absolute(&tmp, io, "nope.bin");
    defer testing.allocator.free(missing);
    try testing.expectError(error.FileNotFound, Map.openReadOnly(io, missing));
    try tmp.dir.createDir(io, "dir", .default_dir);
    const dir_path = try absolute(&tmp, io, "dir");
    defer testing.allocator.free(dir_path);
    try testing.expectError(error.IsDir, Map.openReadOnly(io, dir_path));
}

test "window mapping reads subrange and to end" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var data: [8192]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));
    try tmp.dir.writeFile(io, .{ .sub_path = "window.bin", .data = &data });

    const abs = try absolute(&tmp, io, "window.bin");
    defer testing.allocator.free(abs);

    {
        var map = try Map.openWindow(io, abs, .{ .offset = 4096, .len = 4 });
        defer map.deinit();
        try testing.expectEqual(@as(u64, 4096), map.offset);
        try testing.expectEqual(@as(usize, 4), map.bytes().len);
        try testing.expectEqualSlices(u8, data[4096..4100], map.bytes());
        try testing.expect(!map.whole_file);
    }

    {
        var map = try Map.openWindow(io, abs, .{ .offset = 4096 });
        defer map.deinit();
        try testing.expectEqual(@as(usize, 4096), map.bytes().len);
        try testing.expectEqualSlices(u8, data[4096..], map.bytes());
    }

    {
        var map = try Map.openWindow(io, abs, .{ .offset = 8192 });
        defer map.deinit();
        try testing.expectEqual(@as(usize, 0), map.bytes().len);
    }
}

test "writable window mutates only the subrange" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var data: [8192]u8 = undefined;
    @memset(&data, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "window.bin", .data = &data });

    const abs = try absolute(&tmp, io, "window.bin");
    defer testing.allocator.free(abs);

    var map = try Map.openWindow(io, abs, .{ .offset = 4096, .len = 4, .writable = true });
    map.bytesMut()[0] = 'Y';
    try map.flush();
    map.deinit();

    const after = try tmp.dir.readFileAlloc(io, "window.bin", testing.allocator, .limited(8193));
    defer testing.allocator.free(after);
    try testing.expectEqual(@as(usize, 8192), after.len);
    try testing.expectEqual(@as(u8, 'x'), after[4095]);
    try testing.expectEqual(@as(u8, 'Y'), after[4096]);
    try testing.expectEqual(@as(u8, 'x'), after[4097]);
}

test "invalid window offsets and ranges" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "small.bin", .data = "0123456789" });

    const abs = try absolute(&tmp, io, "small.bin");
    defer testing.allocator.free(abs);

    try testing.expectError(error.UnalignedOffset, Map.openWindow(io, abs, .{ .offset = 1 }));
    try testing.expectError(error.UnalignedOffset, Map.openWindow(io, abs, .{ .offset = 100 }));
    try testing.expectError(error.InvalidRange, Map.openWindow(io, abs, .{
        .offset = std.heap.pageSize(),
    }));
    try testing.expectError(error.InvalidRange, Map.openWindow(io, abs, .{
        .len = 11,
    }));
}

test "resize whole-file writable mapping" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "grow.bin", .data = "abcd" });

    const abs = try absolute(&tmp, io, "grow.bin");
    defer testing.allocator.free(abs);

    var map = try Map.openReadWrite(io, abs);
    defer map.deinit();
    try testing.expect(map.whole_file);
    try testing.expectEqual(@as(usize, 4), map.bytes().len);

    try map.resize(8);
    try testing.expectEqual(@as(usize, 8), map.bytes().len);
    try testing.expectEqualStrings("abcd", map.bytes()[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, map.bytes()[4..8]);
    map.bytesMut()[7] = 'z';
    try map.flush();

    const grown = try tmp.dir.readFileAlloc(io, "grow.bin", testing.allocator, .limited(64));
    defer testing.allocator.free(grown);
    try testing.expectEqualStrings("abcd\x00\x00\x00z", grown);

    try map.resize(2);
    try testing.expectEqual(@as(usize, 2), map.bytes().len);
    try testing.expectEqualStrings("ab", map.bytes());
    try map.flush();

    const shrunk = try tmp.dir.readFileAlloc(io, "grow.bin", testing.allocator, .limited(64));
    defer testing.allocator.free(shrunk);
    try testing.expectEqualStrings("ab", shrunk);

    try map.resize(0);
    try testing.expectEqual(@as(usize, 0), map.bytes().len);
    try map.flush();
}

test "resize grow writes new region and survives reopen" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "reopen.bin", .data = "abcd" });

    const abs = try absolute(&tmp, io, "reopen.bin");
    defer testing.allocator.free(abs);

    {
        var map = try Map.openReadWrite(io, abs);
        defer map.deinit();
        try map.resize(8);
        @memcpy(map.bytesMut()[4..8], "efgh");
        try map.flush();
    }

    {
        var map = try Map.openReadOnly(io, abs);
        defer map.deinit();
        try testing.expectEqualStrings("abcdefgh", map.bytes());
    }

    {
        var map = try Map.openReadWrite(io, abs);
        defer map.deinit();
        try map.resize(3);
        try map.flush();
    }

    const st = try tmp.dir.statFile(io, "reopen.bin", .{});
    try testing.expectEqual(@as(u64, 3), st.size);
    const shrunk = try tmp.dir.readFileAlloc(io, "reopen.bin", testing.allocator, .limited(64));
    defer testing.allocator.free(shrunk);
    try testing.expectEqualStrings("abc", shrunk);
}

test "resize rejects read-only and window maps" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var data: [8192]u8 = undefined;
    @memset(&data, 'q');
    try tmp.dir.writeFile(io, .{ .sub_path = "map.bin", .data = &data });

    const abs = try absolute(&tmp, io, "map.bin");
    defer testing.allocator.free(abs);

    {
        var map = try Map.openReadOnly(io, abs);
        defer map.deinit();
        try testing.expectError(error.NotWritable, map.resize(16));
    }
    {
        var map = try Map.openWindow(io, abs, .{ .offset = 4096, .writable = true });
        defer map.deinit();
        try testing.expectError(error.InvalidResize, map.resize(16));
    }
}

test "advise applies or degrades explicitly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "advice.bin", .data = "advice" });

    const abs = try absolute(&tmp, io, "advice.bin");
    defer testing.allocator.free(abs);

    var map = try Map.openReadOnly(io, abs);
    defer map.deinit();
    const supported = switch (builtin.os.tag) {
        .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly, .illumos => true,
        else => false,
    };
    if (comptime supported) {
        try map.advise(.normal);
        try map.advise(.sequential);
        try map.advise(.will_need);
        try map.advise(.dont_need);
    } else {
        try testing.expectError(error.Unsupported, map.advise(.normal));
    }
}
