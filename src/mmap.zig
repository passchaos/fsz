//! Read-only and shared read-write memory mapping.
//!
//! The mapping is `MAP_SHARED`; writes through `bytesMut` become visible to
//! other mappings after `flush`. Zero-length files produce an empty mapping.

const std = @import("std");
const Io = std.Io;
const path = @import("path.zig");

const page_size = std.heap.page_size_min;

pub const Map = struct {
    io: Io,
    file: Io.File,
    memory: ?[]align(page_size) u8,
    writable: bool,

    pub fn openReadOnly(io: Io, file_path: []const u8) !Map {
        return open(io, file_path, false);
    }

    pub fn openReadWrite(io: Io, file_path: []const u8) !Map {
        return open(io, file_path, true);
    }

    /// Read-only view. For a writable map this is still a const view; use
    /// `bytesMut` to mutate.
    pub fn bytes(self: *const Map) []const u8 {
        if (self.memory) |m| return m;
        return &.{};
    }

    /// Mutable view. Only valid for maps opened with `openReadWrite`.
    pub fn bytesMut(self: *Map) []u8 {
        std.debug.assert(self.writable);
        if (self.memory) |m| return m;
        return @constCast(@as([]const u8, &.{}));
    }

    /// Synchronizes mapped pages to the file. A no-op for read-only maps and
    /// empty files.
    pub fn flush(self: *Map) !void {
        if (!self.writable) return;
        if (self.memory) |m| {
            try std.posix.msync(m, std.posix.MSF.SYNC);
        }
    }

    /// Unmaps the region and closes the file. Does not implicitly flush.
    pub fn deinit(self: *Map) void {
        if (self.memory) |m| std.posix.munmap(m);
        self.file.close(self.io);
        self.* = undefined;
    }
};

fn open(io: Io, file_path: []const u8, writable: bool) !Map {
    const cwd = Io.Dir.cwd();
    const options: Io.Dir.OpenFileOptions = .{
        .mode = if (writable) .read_write else .read_only,
    };
    var file = if (path.isAbsolute(file_path))
        try Io.Dir.openFileAbsolute(io, file_path, options)
    else
        try cwd.openFile(io, file_path, options);
    errdefer file.close(io);

    const st = try file.stat(io);
    if (st.kind != .file) return error.IsDir;
    if (st.size > std.math.maxInt(usize)) return error.FileTooBig;

    var memory: ?[]align(page_size) u8 = null;
    if (st.size > 0) {
        memory = try std.posix.mmap(
            null,
            @intCast(st.size),
            .{ .READ = true, .WRITE = writable },
            .{ .TYPE = .SHARED },
            file.handle,
            0,
        );
    }

    return .{
        .io = io,
        .file = file,
        .memory = memory,
        .writable = writable,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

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
