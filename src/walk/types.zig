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

/// Joins a directory prefix and a basename with the platform separator
/// without normalizing. The prefix must already be normalized. An empty prefix
/// yields just the name; a prefix with a trailing separator does not gain a
/// second one.
pub fn joinRel(allocator: Allocator, parent: []const u8, name: []const u8) Allocator.Error![]u8 {
    if (parent.len == 0) return allocator.dupe(u8, name);
    if (name.len == 0) return allocator.dupe(u8, parent);

    const needs_sep = parent[parent.len - 1] != path.sep;
    const out = try allocator.alloc(u8, parent.len + @intFromBool(needs_sep) + name.len);
    @memcpy(out[0..parent.len], parent);
    var index = parent.len;
    if (needs_sep) {
        out[index] = path.sep;
        index += 1;
    }
    @memcpy(out[index..], name);
    return out;
}

test "joinRel handles empty and trailing separators" {
    const testing = std.testing;
    const a = testing.allocator;

    const p1 = try joinRel(a, "", "a");
    defer a.free(p1);
    try testing.expectEqualStrings("a", p1);

    const expected = [3]u8{ 'x', path.sep, 'a' };
    const p2 = try joinRel(a, "x", "a");
    defer a.free(p2);
    try testing.expectEqualSlices(u8, &expected, p2);

    const parent_with_sep = [2]u8{ 'x', path.sep };
    const p3 = try joinRel(a, &parent_with_sep, "a");
    defer a.free(p3);
    try testing.expectEqualSlices(u8, &expected, p3);
}
