//! Read-only, shared read-write, and page-aligned window memory mappings.
//!
//! The mapping is `MAP_SHARED`; writes through `bytesMut` become visible to
//! other mappings after `flush`. Zero-length files (and zero-length windows)
//! produce an empty mapping.
//!
//! `resize` is limited to writable mappings that cover the whole file. A
//! window mapping cannot be resized because the file length is not the
//! mapping length; open a whole-file mapping instead.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const path = @import("path.zig");

const page_size = std.heap.page_size_min;

pub const WindowOptions = struct {
    /// Byte offset of the window. Must be a multiple of the system page size.
    offset: u64 = 0,
    /// Window length in bytes. `0` means "from `offset` to end of file".
    len: usize = 0,
    /// Open the underlying file read-write and map the window writable.
    writable: bool = false,
};

/// `madvise(2)` advice. Unsupported advice/platform combinations return
/// `error.Unsupported`; an empty mapping is always a no-op.
pub const Advice = enum {
    normal,
    random,
    sequential,
    will_need,
    dont_need,
    dont_fork,
    do_fork,
    mergeable,
    unmergeable,
    hugepage,
    no_hugepage,
    dont_dump,
    do_dump,
    wipe_on_fork,
    keep_on_fork,
    cold,
    pageout,
};

pub const Map = struct {
    io: Io,
    file: Io.File,
    memory: ?[]align(page_size) u8,
    writable: bool,
    /// Offset of this mapping in the file.
    offset: u64,
    /// Number of bytes mapped (excluding trailing page rounding).
    mapped_len: usize,
    /// True when `offset == 0` and the mapping covers the entire file at open
    /// time. Only these maps may be resized.
    whole_file: bool,

    pub fn openReadOnly(io: Io, file_path: []const u8) !Map {
        return openWindow(io, file_path, .{ .writable = false });
    }

    pub fn openReadWrite(io: Io, file_path: []const u8) !Map {
        return openWindow(io, file_path, .{ .writable = true });
    }

    /// Maps a page-aligned subrange of `file_path`.
    ///
    /// `options.offset` must be page-aligned. `options.len == 0` maps from
    /// `offset` to end of file. Non-zero lengths that extend past EOF return
    /// `error.InvalidRange`. An offset equal to the file size yields an empty
    /// mapping; an offset past EOF returns `error.InvalidRange`.
    pub fn openWindow(io: Io, file_path: []const u8, options: WindowOptions) !Map {
        const actual_page = std.heap.pageSize();
        if (options.offset % actual_page != 0) return error.UnalignedOffset;

        var file = try openFile(io, file_path, options.writable);
        errdefer file.close(io);

        const st = try file.stat(io);
        if (st.kind != .file) return error.IsDir;
        if (options.offset > st.size) return error.InvalidRange;

        const available = st.size - options.offset;
        const requested: u64 = if (options.len == 0) available else @as(u64, options.len);
        if (requested > available) return error.InvalidRange;
        if (requested > std.math.maxInt(usize)) return error.FileTooBig;

        const len: usize = @intCast(requested);
        var memory: ?[]align(page_size) u8 = null;
        if (len > 0) {
            memory = try std.posix.mmap(
                null,
                len,
                .{ .READ = true, .WRITE = options.writable },
                .{ .TYPE = .SHARED },
                file.handle,
                options.offset,
            );
        }

        return .{
            .io = io,
            .file = file,
            .memory = memory,
            .writable = options.writable,
            .offset = options.offset,
            .mapped_len = len,
            .whole_file = options.offset == 0 and @as(u64, len) == st.size,
        };
    }

    /// Read-only view. For a writable map this is still a const view; use
    /// `bytesMut` to mutate.
    pub fn bytes(self: *const Map) []const u8 {
        if (self.memory) |m| return m;
        return &.{};
    }

    /// Mutable view. Only valid for maps opened with `openReadWrite` or
    /// `openWindow(.{ .writable = true })`.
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

    /// Changes the file length of a writable map that covers the whole file.
    ///
    /// Returns `error.NotWritable` for read-only maps and `error.NotWholeFile`
    /// for window maps. Shrinking truncates the file; growing extends it with
    /// zeroes. The mapping is remapped in place. If remapping fails, the old
    /// mapping has already been released and the map is left empty; the error
    /// is returned.
    pub fn resize(self: *Map, new_len: u64) !void {
        if (!self.writable) return error.NotWritable;
        if (!self.whole_file) return error.NotWholeFile;
        if (new_len > std.math.maxInt(usize)) return error.FileTooBig;

        const new_len_usize: usize = @intCast(new_len);
        if (new_len_usize == self.mapped_len) return;

        if (self.memory) |m| {
            std.posix.munmap(m);
            self.memory = null;
        }
        self.mapped_len = 0;

        try self.file.setLength(self.io, new_len);

        if (new_len_usize > 0) {
            self.memory = try std.posix.mmap(
                null,
                new_len_usize,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .SHARED },
                self.file.handle,
                0,
            );
        }
        self.mapped_len = new_len_usize;
    }

    /// Applies `madvise(2)` advice to the mapping. Linux-only; other platforms
    /// return `error.Unsupported`. Empty mappings are a no-op.
    pub fn advise(self: *Map, advice: Advice) !void {
        if (self.memory == null or self.memory.?.len == 0) return;
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        try std.posix.madvise(self.memory.?.ptr, self.memory.?.len, adviceValue(advice));
    }

    /// Unmaps the region and closes the file. Does not implicitly flush.
    pub fn deinit(self: *Map) void {
        if (self.memory) |m| std.posix.munmap(m);
        self.file.close(self.io);
        self.* = undefined;
    }
};

fn adviceValue(advice: Advice) u32 {
    return switch (advice) {
        .normal => std.posix.MADV.NORMAL,
        .random => std.posix.MADV.RANDOM,
        .sequential => std.posix.MADV.SEQUENTIAL,
        .will_need => std.posix.MADV.WILLNEED,
        .dont_need => std.posix.MADV.DONTNEED,
        .dont_fork => std.posix.MADV.DONTFORK,
        .do_fork => std.posix.MADV.DOFORK,
        .mergeable => std.posix.MADV.MERGEABLE,
        .unmergeable => std.posix.MADV.UNMERGEABLE,
        .hugepage => std.posix.MADV.HUGEPAGE,
        .no_hugepage => std.posix.MADV.NOHUGEPAGE,
        .dont_dump => std.posix.MADV.DONTDUMP,
        .do_dump => std.posix.MADV.DODUMP,
        .wipe_on_fork => std.posix.MADV.WIPEONFORK,
        .keep_on_fork => std.posix.MADV.KEEPONFORK,
        .cold => std.posix.MADV.COLD,
        .pageout => std.posix.MADV.PAGEOUT,
    };
}

fn openFile(io: Io, file_path: []const u8, writable: bool) !Io.File {
    const cwd = Io.Dir.cwd();
    const options: Io.Dir.OpenFileOptions = .{
        .mode = if (writable) .read_write else .read_only,
    };
    return if (path.isAbsolute(file_path))
        Io.Dir.openFileAbsolute(io, file_path, options)
    else
        cwd.openFile(io, file_path, options);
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
        try testing.expectError(error.NotWholeFile, map.resize(16));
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
    if (comptime builtin.os.tag == .linux) {
        try map.advise(.normal);
        try map.advise(.sequential);
        try map.advise(.will_need);
        try map.advise(.dont_need);
    } else {
        try testing.expectError(error.Unsupported, map.advise(.normal));
    }
}
