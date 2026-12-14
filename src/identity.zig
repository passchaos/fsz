//! Filesystem identity from metadata, without reading file contents.
//!
//! File and directory handles are borrowed; an identity owns no resources.
//! Linux uses device major/minor plus inode from statx. Windows uses a volume
//! serial number plus the file-stat inode. macOS/BSD use native st_dev/st_ino.
//! Linux is the runtime reference; foreign backends are compile-verified only.
//! Other platforms and unavailable identity metadata return error.Unsupported.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

/// An observed filesystem object identifier. Inodes may be reused after
/// deletion; this value is not a permanent identifier across time or hosts.
pub const Identity = struct {
    /// Filesystem device identifier, or the volume serial number on Windows.
    /// Opaque to callers; this is not a mount ID.
    device: u64,
    /// Native inode/file index, preserving all 64 bits on Windows.
    inode: u64,

    /// Both the device and inode must agree to identify the same object.
    pub fn eql(self: Identity, other: Identity) bool {
        return self.device == other.device and self.inode == other.inode;
    }
};

pub const Error = error{
    /// The platform, kernel, filesystem, or handle cannot supply identity.
    Unsupported,
    /// A borrowed file or directory handle is invalid or closed.
    InvalidHandle,
    /// A native metadata field cannot be represented by the target interface.
    IdentityOverflow,
    InputOutput,
} || Io.File.OpenError || Io.File.StatError;

/// Queries an already-open file without reading contents, seeking, or closing
/// the borrowed handle. The caller keeps the handle valid until this returns.
/// On Linux this also works after the open file has been renamed or unlinked.
pub fn fromFile(file: Io.File, io: Io) Error!Identity {
    try io.checkCancel();
    return switch (builtin.os.tag) {
        .linux => linuxIdentity(file.handle, io, "", std.os.linux.AT.EMPTY_PATH),
        .windows => windowsIdentity(file, io),
        .macos, .freebsd, .netbsd, .openbsd, .dragonfly => posixIdentity(file.handle, io, null),
        else => error.Unsupported,
    };
}

/// Follows symbolic links and queries metadata relative to the borrowed `dir`.
/// Absolute paths use the platform's normal absolute-path behavior. Linux and
/// macOS/BSD do not open the target (including FIFOs). Windows closes its
/// temporary handle before returning. Neither implementation reads contents.
pub fn fromPath(dir: Io.Dir, io: Io, path: []const u8) Error!Identity {
    try io.checkCancel();
    return switch (builtin.os.tag) {
        .linux => blk: {
            var buffer: [std.posix.PATH_MAX]u8 = undefined;
            const path_z = try Io.Threaded.pathToPosix(path, &buffer);
            break :blk linuxIdentity(dir.handle, io, path_z, std.os.linux.AT.NO_AUTOMOUNT);
        },
        .windows => blk: {
            const file = try dir.openFile(io, path, .{
                .path_only = true,
                .allow_directory = true,
                .follow_symlinks = true,
            });
            defer file.close(io);
            break :blk windowsIdentity(file, io);
        },
        .macos, .freebsd, .netbsd, .openbsd, .dragonfly => blk: {
            var buffer: [std.posix.PATH_MAX]u8 = undefined;
            const path_z = try Io.Threaded.pathToPosix(path, &buffer);
            break :blk posixIdentity(dir.handle, io, path_z);
        },
        else => error.Unsupported,
    };
}

fn linuxIdentity(handle: i32, io: Io, path: [*:0]const u8, flags: u32) Error!Identity {
    const linux = std.os.linux;
    while (true) {
        try io.checkCancel();
        var st = std.mem.zeroes(linux.Statx);
        switch (linux.errno(linux.statx(handle, path, flags, .{ .INO = true }, &st))) {
            .SUCCESS => {
                const result = try identityFromLinuxStat(&st);
                try io.checkCancel();
                return result;
            },
            .INTR => {
                try io.checkCancel();
                continue;
            },
            .ACCES => return error.AccessDenied,
            .PERM => return error.PermissionDenied,
            .BADF => return error.InvalidHandle,
            .NOENT => return error.FileNotFound,
            .NOTDIR => return error.NotDir,
            .LOOP => return error.SymLinkLoop,
            .NAMETOOLONG => return error.NameTooLong,
            .NOMEM => return error.SystemResources,
            .IO => return error.InputOutput,
            .OVERFLOW => return error.IdentityOverflow,
            .INVAL, .NOSYS, .OPNOTSUPP => return error.Unsupported,
            else => return error.Unexpected,
        }
    }
}

fn identityFromLinuxStat(st: *const std.os.linux.Statx) Error!Identity {
    if (!st.mask.INO) return error.Unsupported;
    // statx always reports the containing device major/minor. Packing both
    // u32 fields is injective and independent of libc's dev_t encoding or any
    // per-mount identifier.
    return .{
        .device = (@as(u64, st.dev_major) << 32) | st.dev_minor,
        .inode = st.ino,
    };
}

fn posixIdentity(handle: std.posix.fd_t, io: Io, path: ?[*:0]const u8) Error!Identity {
    while (true) {
        try io.checkCancel();
        var st: std.c.Stat = undefined;
        const rc = if (path) |path_z|
            std.c.fstatat(handle, path_z, &st, 0)
        else
            std.c.fstat(handle, &st);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                const result: Identity = .{
                    .device = unsignedBits(st.dev),
                    .inode = unsignedBits(st.ino),
                };
                try io.checkCancel();
                return result;
            },
            .INTR => {
                try io.checkCancel();
                continue;
            },
            .ACCES => return error.AccessDenied,
            .PERM => return error.PermissionDenied,
            .BADF => return error.InvalidHandle,
            .NOENT => return error.FileNotFound,
            .NOTDIR => return error.NotDir,
            .LOOP => return error.SymLinkLoop,
            .NAMETOOLONG => return error.NameTooLong,
            .ILSEQ => return error.BadPathName,
            .NOMEM => return error.SystemResources,
            .IO => return error.InputOutput,
            .OVERFLOW => return error.IdentityOverflow,
            .INVAL, .NOSYS, .OPNOTSUPP => return error.Unsupported,
            else => |err| {
                // NetBSD/OpenBSD also have a distinct ENOTSUP value.
                if (comptime builtin.os.tag == .netbsd or builtin.os.tag == .openbsd) {
                    if (err == .NOTSUP) return error.Unsupported;
                }
                return error.Unexpected;
            },
        }
    }
}

/// Preserve the native identifier bits, then zero-extend to the public width.
/// In particular, a signed Windows file index or Darwin dev_t may be negative.
fn unsignedBits(value: anytype) u64 {
    const Unsigned = std.meta.Int(.unsigned, @bitSizeOf(@TypeOf(value)));
    return @as(u64, @as(Unsigned, @bitCast(value)));
}

fn windowsIdentity(file: Io.File, io: Io) Error!Identity {
    const windows = std.os.windows;
    while (true) {
        try io.checkCancel();
        var status: windows.IO_STATUS_BLOCK = undefined;
        var volume: windows.FILE.FS_VOLUME_INFORMATION = undefined;
        switch (windows.ntdll.NtQueryVolumeInformationFile(
            file.handle,
            &status,
            &volume,
            @sizeOf(@TypeOf(volume)),
            .Volume,
        )) {
            // A longer volume label may not fit, but the fixed fields precede
            // it and remain valid on BUFFER_OVERFLOW.
            .SUCCESS, .BUFFER_OVERFLOW => {
                const st = try file.stat(io);
                const result: Identity = .{
                    .device = volume.VolumeSerialNumber,
                    // std.Io.File.INode is i64 on Windows. A negative signed
                    // interpretation still denotes a valid 64-bit file index.
                    .inode = unsignedBits(st.inode),
                };
                try io.checkCancel();
                return result;
            },
            .CANCELLED => {
                try io.checkCancel();
                // The native request can be canceled independently of Io.
                return error.Canceled;
            },
            .INVALID_HANDLE => return error.InvalidHandle,
            .ACCESS_DENIED => return error.AccessDenied,
            .INSUFFICIENT_RESOURCES, .NO_MEMORY => return error.SystemResources,
            .IO_DEVICE_ERROR => return error.InputOutput,
            .INVALID_DEVICE_REQUEST,
            .NOT_SUPPORTED,
            .NOT_IMPLEMENTED,
            .INVALID_INFO_CLASS,
            .INFO_LENGTH_MISMATCH,
            .OBJECT_TYPE_MISMATCH,
            => return error.Unsupported,
            else => return error.Unexpected,
        }
    }
}

test "identity native signed identifiers retain their high bits" {
    try std.testing.expectEqual(std.math.maxInt(u64), unsignedBits(@as(i64, -1)));
    try std.testing.expectEqual(@as(u64, 1) << 63, unsignedBits(@as(i64, std.math.minInt(i64))));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u32)), unsignedBits(@as(i32, -1)));
}

test "identity Linux statx requires inode metadata and retains full device fields" {
    var st = std.mem.zeroes(std.os.linux.Statx);
    st.ino = std.math.maxInt(u64);
    st.dev_major = std.math.maxInt(u32);
    st.dev_minor = std.math.maxInt(u32);
    try std.testing.expectError(error.Unsupported, identityFromLinuxStat(&st));
    st.mask.INO = true;
    const id = try identityFromLinuxStat(&st);
    try std.testing.expectEqual(std.math.maxInt(u64), id.device);
    try std.testing.expectEqual(std.math.maxInt(u64), id.inode);
    st.dev_major = 0;
    try std.testing.expect(!id.eql(try identityFromLinuxStat(&st)));
}

test {
    _ = @import("identity_test.zig");
}
