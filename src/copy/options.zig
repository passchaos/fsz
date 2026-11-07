//! Public option and statistics types for `copy.zig`.

const std = @import("std");

pub const SymlinkPolicy = enum {
    /// Recreate the symlink (default).
    copy,
    /// Do not copy symlinks.
    skip,
    /// Copy the target's contents as a regular file/directory.
    follow,
};

pub const HardlinkPolicy = enum {
    /// Copy file contents (default).
    copy,
    /// Try `link(2)`/`CreateHardLink` and fall back to copying when the
    /// platform or filesystem rejects hard links.
    link,
};

pub const CopyOptions = struct {
    /// Replace existing destination files/symlinks. Existing directories are
    /// merged regardless.
    overwrite: bool = false,
    /// Copy source permission bits.
    preserve_mode: bool = true,
    /// Copy the source modification time onto copied files and directories.
    /// Hard-linked files share the source inode and therefore already carry
    /// the source timestamps. Symlink timestamps are not preserved.
    preserve_times: bool = false,
    /// Hard-link regular files instead of copying their bytes when possible.
    hardlinks: HardlinkPolicy = .copy,
    symlinks: SymlinkPolicy = .copy,
    /// Recreate holes with Linux `SEEK_DATA`/`SEEK_HOLE` instead of writing
    /// zeroes. Filesystems without seek-extension support fall back to a
    /// normal byte copy.
    sparse: bool = false,
    /// Try a Linux `FICLONE` reflink before sparse or byte copying. The
    /// destination shares data extents copy-on-write; unsupported filesystems
    /// fall back to the normal path.
    reflink: bool = false,
    /// Copy extended attributes best-effort on Linux, including symlink
    /// attributes via the `l*xattr` syscalls. Unsupported filesystems and
    /// denied attributes are counted in `CopyStats.xattr_skipped`.
    preserve_xattrs: bool = false,
    /// Recursion guard for followed symlinks.
    max_depth: usize = 256,
};

pub const CopyStats = struct {
    files: usize = 0,
    dirs: usize = 0,
    symlinks: usize = 0,
    skipped: usize = 0,
    bytes: u64 = 0,
    /// Files successfully created as hard links.
    hardlinks: usize = 0,
    /// Files for which `.hardlinks = .link` was requested but the platform or
    /// filesystem rejected the link, so their bytes were copied instead.
    hardlink_fallbacks: usize = 0,
    /// Source bytes represented as holes in the destination by `.sparse`.
    sparse_bytes: u64 = 0,
    /// Files successfully created as reflinks.
    reflinks: usize = 0,
    /// Extended attributes successfully copied.
    xattrs: usize = 0,
    /// Extended attributes (or whole-file xattr operations) that were skipped.
    xattr_skipped: usize = 0,
};
