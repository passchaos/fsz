//! Recursive removal for `copy.zig`.

const std = @import("std");
const Io = std.Io;

pub const RemoveOptions = struct {
    /// Missing paths are not an error.
    ignore_missing: bool = true,
};

/// Removes a file, symlink, or directory tree.
pub fn removeTree(io: Io, dir: Io.Dir, path_str: []const u8, options: RemoveOptions) !void {
    if (path_str.len == 0) return error.InvalidPath;
    _ = dir.statFile(io, path_str, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => {
            if (options.ignore_missing) return;
            return err;
        },
        else => return err,
    };
    try dir.deleteTree(io, path_str);
}
