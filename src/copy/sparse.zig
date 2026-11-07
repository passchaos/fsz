//! Sparse file copying with Linux `SEEK_DATA`/`SEEK_HOLE`.
//!
//! Data extents are copied positionally and holes are recreated by extending
//! the destination to the source's logical size. Filesystems that do not
//! support the seek extensions report `error.SparseUnsupported`; callers fall
//! back to a normal byte copy.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const linux = std.os.linux;

/// Linux `SEEK_DATA`/`SEEK_HOLE` (uapi/linux/fs.h).
const seek_data: usize = 3;
const seek_hole: usize = 4;

const copy_chunk: usize = 128 * 1024;

pub const SparseError = error{
    SparseUnsupported,
};

/// Returns true when the filesystem backing `file` understands
/// `SEEK_DATA`/`SEEK_HOLE`. An empty file is trivially supported.
pub fn supports(file: Io.File) bool {
    if (comptime builtin.os.tag != .linux) return false;
    const result = seek(file, 0, seek_data) catch return false;
    _ = result;
    return true;
}

/// Copies `src_name` to `dst_name` without materializing holes.
///
/// Returns the number of source bytes that were represented as holes in the
/// destination. The destination is created atomically in `dst_dir` and
/// materialized with `replace` or an exclusive link, matching
/// `Io.Dir.copyFile`.
///
/// Returns `error.SparseUnsupported` before touching the destination when the
/// platform or filesystem does not support the seek extensions.
pub fn copy(
    io: Io,
    src_dir: Io.Dir,
    src_name: []const u8,
    dst_dir: Io.Dir,
    dst_name: []const u8,
    permissions: Io.File.Permissions,
    replace: bool,
) (SparseError || Io.File.OpenError || Io.File.StatError || Io.File.ReadPositionalError ||
    Io.File.WritePositionalError || Io.File.SetLengthError || Io.Dir.CreateFileAtomicError ||
    Io.File.Atomic.LinkError || Io.File.Atomic.ReplaceError || Allocator.Error)!u64 {
    if (comptime builtin.os.tag != .linux) return error.SparseUnsupported;

    var src = try src_dir.openFile(io, src_name, .{ .mode = .read_only });
    defer src.close(io);

    const st = try src.stat(io);
    const size = st.size;

    // Probe before creating the destination so an unsupported filesystem
    // leaves no temporary file behind.
    const probe = seek(src, 0, seek_data) catch |err| switch (err) {
        error.SparseUnsupported => return error.SparseUnsupported,
        else => return err,
    };
    _ = probe;

    var atomic = try dst_dir.createFileAtomic(io, dst_name, .{
        .permissions = permissions,
        .replace = replace,
    });
    defer atomic.deinit(io);

    var sparse_bytes: u64 = 0;
    var pos: u64 = 0;
    var buffer: [copy_chunk]u8 = undefined;
    var use_copy_range = true;

    while (pos < size) {
        const data_off = (seek(src, pos, seek_data) catch |err| switch (err) {
            error.SparseUnsupported => return error.SparseUnsupported,
            else => return err,
        }) orelse {
            sparse_bytes += size - pos;
            break;
        };
        if (data_off > pos) sparse_bytes += data_off - pos;
        if (data_off >= size) break;

        const hole_off = (seek(src, data_off, seek_hole) catch |err| switch (err) {
            error.SparseUnsupported => return error.SparseUnsupported,
            else => return err,
        }) orelse size;
        const end = @min(hole_off, size);
        if (end <= data_off) return error.SparseUnsupported;

        var off = data_off;
        while (off < end) {
            if (use_copy_range) {
                var in_off: i64 = @intCast(off);
                var out_off: i64 = @intCast(off);
                const want: usize = @intCast(@min(
                    end - off,
                    @as(u64, std.math.maxInt(usize)),
                ));
                const rc = linux.copy_file_range(
                    src.handle,
                    &in_off,
                    atomic.file.handle,
                    &out_off,
                    want,
                    0,
                );
                switch (linux.errno(rc)) {
                    .SUCCESS => {
                        if (rc == 0) {
                            use_copy_range = false;
                        } else {
                            off += @intCast(rc);
                            continue;
                        }
                    },
                    .INTR => continue,
                    // Cross-device, unsupported filesystems, and other
                    // kernel limitations fall back to positional I/O.
                    else => use_copy_range = false,
                }
            }

            const want: usize = @intCast(@min(end - off, buffer.len));
            const got = try src.readPositionalAll(io, buffer[0..want], off);
            if (got == 0) break;
            try atomic.file.writePositionalAll(io, buffer[0..got], off);
            off += got;
        }
        pos = end;
    }

    try atomic.file.setLength(io, size);

    if (replace) {
        try atomic.replace(io);
    } else {
        try atomic.link(io);
    }
    return sparse_bytes;
}

fn seek(file: Io.File, offset: u64, whence: usize) !?u64 {
    const signed: i64 = std.math.cast(i64, offset) orelse
        return error.SparseUnsupported;
    const rc = linux.lseek(file.handle, signed, whence);
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .NXIO => null,
        .INVAL, .OPNOTSUPP, .NOSYS => error.SparseUnsupported,
        .BADF => error.Unexpected,
        .IO => error.InputOutput,
        else => error.Unexpected,
    };
}
