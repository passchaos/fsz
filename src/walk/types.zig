//! Shared types for `walk.collect` and `walk.iterate`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const path = @import("../path.zig");

pub const Entry = struct {
    /// Owned relative path using the platform separator. Free with
    /// `deinit`/`walk.free`.
    path: []u8,
    kind: Io.File.Kind,
    size: u64,
    /// Modification time in nanoseconds since the Unix epoch.
    mtime: i96,
    /// Inode number (0 when the platform does not expose one).
    inode: u64,

    /// Frees the owned path. The `Entry` value itself is not allocated.
    pub fn deinit(self: Entry, allocator: Allocator) void {
        allocator.free(self.path);
    }
};

/// A zero-allocation view returned by `Iterator.nextBorrowed`.
///
/// `path` points into the iterator's scratch buffer and is valid only until
/// the next `nextBorrowed`/`next` call or `Iterator.deinit`.
pub const BorrowedEntry = struct {
    path: []const u8,
    kind: Io.File.Kind,
    size: u64,
    mtime: i96,
    inode: u64,
};

pub const Options = struct {
    /// Maximum depth relative to `dir`. Direct children have depth 1.
    /// `null` means unlimited; `0` yields no entries.
    max_depth: ?usize = null,
    /// Follow symlinks to directories and report target kinds. Default false.
    follow_symlinks: bool = false,
    include_dirs: bool = true,
    /// Includes regular files and all non-directory entries (symlinks,
    /// fifos, sockets, devices).
    include_files: bool = true,
    /// If set, only non-directory entries whose extension equals this string
    /// are included. Directories are unaffected.
    extension: ?[]const u8 = null,
    /// Skip entries whose basename starts with `.` and do not descend into
    /// them.
    skip_hidden: bool = false,
};

/// Joins a relative directory prefix and a basename with the platform
/// separator. An empty prefix yields just the name.
pub fn joinRel(allocator: Allocator, parent: []const u8, name: []const u8) Allocator.Error![]u8 {
    if (parent.len == 0) return allocator.dupe(u8, name);
    const out = try allocator.alloc(u8, parent.len + 1 + name.len);
    @memcpy(out[0..parent.len], parent);
    out[parent.len] = path.sep;
    @memcpy(out[parent.len + 1 ..], name);
    return out;
}
