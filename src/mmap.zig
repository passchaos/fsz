//! Read-only, shared read-write, and page-aligned window memory mappings.
//!
//! The mapping is `MAP_SHARED`; writes through `bytesMut` become visible to
//! other mappings after `flush`. Zero-length files (and zero-length windows)
//! produce an empty mapping.
//!
//! `resize` is limited to writable mappings that cover the whole file. A
//! window mapping cannot be resized because the file length is not the
//! mapping length; it returns `error.InvalidResize`. Growing extends the file
//! before remapping; shrinking remaps before truncating the file.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const path = @import("path.zig");
const sys = if (builtin.os.tag == .windows)
    @import("mmap_unsupported.zig")
else
    @import("mmap_posix.zig");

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
pub const Advice = sys.Advice;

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
            memory = try sys.mapMemory(len, options.writable, file, options.offset);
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
            try sys.sync(m);
        }
    }

    /// Synchronizes a page-aligned subrange of the mapping. `offset` must be a
    /// multiple of the system page size; `len` is clamped to the mapping end.
    /// A no-op for read-only maps and empty ranges.
    pub fn flushRange(self: *Map, offset: usize, len: usize) !void {
        if (!self.writable) return;
        if (self.memory) |m| {
            if (offset >= m.len or len == 0) return;
            try sys.syncRange(m, offset, len);
        }
    }

    /// Changes the file length of a writable map that covers the whole file.
    ///
    /// Returns `error.NotWritable` for read-only maps and `error.InvalidResize`
    /// for window maps. Growing extends the file first (new bytes are zeroes)
    /// and then remaps; shrinking remaps first and then truncates the file.
    /// The mapping is `MAP_SHARED`, so new pages are visible through the
    /// mapping immediately after the remap.
    ///
    /// If remapping fails after the old mapping was released, the map is left
    /// empty and the error is returned. A failed grow leaves the file extended;
    /// a failed shrink leaves the file at its old length.
    pub fn resize(self: *Map, new_len: u64) !void {
        if (!self.writable) return error.NotWritable;
        if (!self.whole_file) return error.InvalidResize;
        if (new_len > std.math.maxInt(usize)) return error.FileTooBig;

        const new_len_usize: usize = @intCast(new_len);
        if (new_len_usize == self.mapped_len) return;

        if (new_len_usize > self.mapped_len) {
            // Extend first so every newly mapped page has a backing file range.
            try self.file.setLength(self.io, new_len);
            try self.remap(new_len_usize);
        } else {
            // Drop the tail of the mapping before truncating so a later access
            // cannot fault on pages beyond EOF.
            try self.remap(new_len_usize);
            try self.file.setLength(self.io, new_len);
        }
    }

    fn remap(self: *Map, len: usize) !void {
        if (len == 0) {
            if (self.memory) |m| sys.unmap(m);
            self.memory = null;
            self.mapped_len = 0;
            return;
        }

        if (self.memory) |m| {
            // `mremap` avoids unmapping and re-faulting the existing pages.
            // A failure leaves the old mapping intact, so fall back below.
            if (sys.remap(m, len)) |resized| {
                self.memory = resized;
                self.mapped_len = len;
                return;
            } else |_| {}
            sys.unmap(m);
        }
        self.memory = null;
        self.mapped_len = 0;
        self.memory = try sys.mapMemory(len, true, self.file, 0);
        self.mapped_len = len;
    }

    /// Applies `madvise(2)` advice to the mapping. Linux-only; other platforms
    /// return `error.Unsupported`. Empty mappings are a no-op.
    pub fn advise(self: *Map, advice: Advice) !void {
        if (self.memory == null or self.memory.?.len == 0) return;
        try sys.advise(self.memory.?, advice);
    }

    /// Unmaps the region and closes the file. Does not implicitly flush.
    pub fn deinit(self: *Map) void {
        if (self.memory) |m| sys.unmap(m);
        self.file.close(self.io);
        self.* = undefined;
    }
};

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

test {
    _ = @import("mmap_test.zig");
}
