//! Linux reflink copying via `FICLONE`.
//!
//! Reflink shares data extents copy-on-write, so it is effectively free on
//! filesystems that support it (btrfs, XFS). Unsupported filesystems and
//! cross-device copies return `error.ReflinkUnsupported` so callers can fall
//! back to a byte copy.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const linux = std.os.linux;

/// `_IOW(0x94, 9, int)` from `linux/fs.h`.
const FICLONE: u32 = 0x40049409;

pub const ReflinkError = error{ReflinkUnsupported};

/// Clones `src_name` into `dst_name` when the platform and filesystem support
/// it. Returns `true` on success and `error.ReflinkUnsupported` when the
/// caller should use a normal copy instead.
pub fn copy(
    io: Io,
    src_dir: Io.Dir,
    src_name: []const u8,
    dst_dir: Io.Dir,
    dst_name: []const u8,
    permissions: Io.File.Permissions,
    replace: bool,
) !bool {
    if (comptime builtin.os.tag != .linux) return error.ReflinkUnsupported;

    var src = src_dir.openFile(io, src_name, .{ .mode = .read_only }) catch {
        return error.ReflinkUnsupported;
    };
    defer src.close(io);

    var atomic = try dst_dir.createFileAtomic(io, dst_name, .{
        .permissions = permissions,
        .replace = replace,
    });
    var committed = false;
    defer if (!committed) atomic.deinit(io);

    while (true) {
        const rc = linux.ioctl(atomic.file.handle, FICLONE, @intCast(src.handle));
        switch (linux.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.ReflinkUnsupported,
        }
    }

    if (replace) {
        try atomic.replace(io);
    } else {
        try atomic.link(io);
    }
    committed = true;
    return true;
}
