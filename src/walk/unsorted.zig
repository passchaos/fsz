//! Unsorted streaming directory walk.
//!
//! Unlike `walk.iterate`, this does not collect or sort each directory's
//! names. It is intended for scanners such as the polling watcher and rescan,
//! which do not need deterministic order and benefit from avoiding a name
//! allocation per entry. Entries are yielded in filesystem iteration order.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const path = @import("../path.zig");
const types = @import("types.zig");

pub const Iterator = struct {
    allocator: Allocator,
    io: Io,
    options: types.Options,
    stack: std.ArrayList(Frame),
    /// Canonical paths of directories on the current ancestry stack. Used
    /// only when `follow_symlinks` is enabled.
    visited: std.StringHashMap(void),
    root_key: ?[]u8,
    /// Reused scratch buffer for returned paths.
    path_buf: std.ArrayList(u8),

    const Frame = struct {
        dir: Io.Dir,
        iter: Io.Dir.Iterator,
        /// Owned relative prefix for entries in this directory.
        rel_dir: []u8,
        /// Depth of the directory itself; its entries have `depth + 1`.
        depth: usize,
        cycle_key: ?[]u8,
    };

    /// Returns the next entry with a borrowed path, or `null` when done.
    /// The path is valid until the next call or `deinit`.
    pub fn nextBorrowed(self: *Iterator) !?types.BorrowedEntry {
        while (self.stack.items.len > 0) {
            var top = &self.stack.items[self.stack.items.len - 1];
            const maybe_entry = try top.iter.next(self.io);
            const entry = maybe_entry orelse {
                self.popFrame();
                continue;
            };

            const name = entry.name;
            if (name.len == 0) continue;
            if (self.options.skip_hidden and name[0] == '.') continue;

            const child_depth = top.depth + 1;
            if (self.options.max_depth) |max| {
                if (child_depth > max) continue;
            }

            const followed = self.options.follow_symlinks;
            const st = top.dir.statFile(self.io, name, .{ .follow_symlinks = followed }) catch |err| blk: {
                // A dangling symlink is still visible when following; fall
                // back to the link metadata.
                if (err == error.FileNotFound and followed) {
                    break :blk top.dir.statFile(self.io, name, .{ .follow_symlinks = false }) catch continue;
                }
                if (err == error.FileNotFound) continue;
                return err;
            };

            const is_dir = st.kind == .directory;
            var include = if (is_dir) self.options.include_dirs else self.options.include_files;
            if (!is_dir and include) {
                if (self.options.extension) |ext| {
                    include = std.mem.eql(u8, path.extension(name), ext);
                }
            }
            const descend = is_dir and
                (if (self.options.max_depth) |max| child_depth < max else true);

            if (include or descend) try self.setPath(top.rel_dir, name);

            if (descend) {
                const opened = top.dir.openDir(self.io, name, .{
                    .iterate = true,
                    .follow_symlinks = followed,
                }) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => null,
                    else => return err,
                };
                if (opened) |child| {
                    self.pushChild(child, self.path_buf.items, child_depth) catch |err| {
                        child.close(self.io);
                        return err;
                    };
                }
            }

            if (include) {
                return .{
                    .path = self.path_buf.items,
                    .kind = st.kind,
                    .size = st.size,
                    .mtime = st.mtime.nanoseconds,
                    .inode = @intCast(st.inode),
                };
            }
        }
        return null;
    }

    /// Releases all directory handles, path buffers, and cycle-detection
    /// state. Entries already returned are borrowed and become invalid.
    pub fn deinit(self: *Iterator) void {
        while (self.stack.items.len > 0) self.popFrame();
        if (self.root_key) |key| {
            _ = self.visited.remove(key);
            self.allocator.free(key);
            self.root_key = null;
        }
        self.visited.deinit();
        self.stack.deinit(self.allocator);
        self.path_buf.deinit(self.allocator);
        self.* = undefined;
    }

    fn setPath(self: *Iterator, rel_dir: []const u8, name: []const u8) !void {
        self.path_buf.clearRetainingCapacity();
        if (rel_dir.len > 0) {
            try self.path_buf.appendSlice(self.allocator, rel_dir);
            try self.path_buf.append(self.allocator, path.sep);
        }
        try self.path_buf.appendSlice(self.allocator, name);
    }

    fn pushChild(self: *Iterator, child: Io.Dir, rel: []const u8, depth: usize) !void {
        var cycle_key: ?[]u8 = null;
        if (self.options.follow_symlinks) {
            var buf: [Io.Dir.max_path_bytes]u8 = undefined;
            if (child.realPath(self.io, &buf)) |len| {
                if (self.visited.contains(buf[0..len])) {
                    child.close(self.io);
                    return;
                }
                const key = try self.allocator.dupe(u8, buf[0..len]);
                errdefer self.allocator.free(key);
                try self.visited.put(key, {});
                cycle_key = key;
            } else |_| {}
        }
        errdefer if (cycle_key) |key| {
            _ = self.visited.remove(key);
            self.allocator.free(key);
        };

        const child_rel = try self.allocator.dupe(u8, rel);
        errdefer self.allocator.free(child_rel);

        try self.stack.append(self.allocator, .{
            .dir = child,
            .iter = child.iterate(),
            .rel_dir = child_rel,
            .depth = depth,
            .cycle_key = cycle_key,
        });
    }

    fn popFrame(self: *Iterator) void {
        var frame = self.stack.pop().?;
        if (frame.cycle_key) |key| {
            _ = self.visited.remove(key);
            self.allocator.free(key);
        }
        frame.dir.close(self.io);
        self.allocator.free(frame.rel_dir);
    }
};

/// Opens `dir` and returns an unsorted streaming iterator over its contents.
/// The iterator must be deinitialized even if iteration stops early.
pub fn iterate(
    allocator: Allocator,
    dir: Io.Dir,
    io: Io,
    options: types.Options,
) !Iterator {
    var root = try dir.openDir(io, ".", .{
        .iterate = true,
        .follow_symlinks = options.follow_symlinks,
    });
    errdefer root.close(io);

    var self: Iterator = .{
        .allocator = allocator,
        .io = io,
        .options = options,
        .stack = .empty,
        .visited = .init(allocator),
        .root_key = null,
        .path_buf = .empty,
    };
    errdefer self.deinit();

    if (options.follow_symlinks) {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        if (root.realPath(io, &buf)) |len| {
            const key = try allocator.dupe(u8, buf[0..len]);
            errdefer allocator.free(key);
            try self.visited.put(key, {});
            self.root_key = key;
        } else |_| {}
    }

    const rel_dir = try allocator.dupe(u8, "");
    errdefer allocator.free(rel_dir);
    try self.stack.append(allocator, .{
        .dir = root,
        .iter = root.iterate(),
        .rel_dir = rel_dir,
        .depth = 0,
        .cycle_key = null,
    });
    return self;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn buildTree(dir: Io.Dir, io: Io) !void {
    try dir.createDirPath(io, "a/b");
    try dir.createDirPath(io, ".hidden_dir");
    try dir.writeFile(io, .{ .sub_path = "root.txt", .data = "root" });
    try dir.writeFile(io, .{ .sub_path = "a/one.txt", .data = "one" });
    try dir.writeFile(io, .{ .sub_path = "a/b/two.zig", .data = "two" });
    try dir.writeFile(io, .{ .sub_path = ".hidden", .data = "h" });
    try dir.writeFile(io, .{ .sub_path = ".hidden_dir/x.txt", .data = "x" });
}

fn expectSameSet(actual: []const []const u8, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected) |want| {
        var found = false;
        for (actual) |got| {
            if (std.mem.eql(u8, want, got)) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }
}

test "unsorted iteration matches collect set and filters" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try buildTree(tmp.dir, io);

    var it = try iterate(testing.allocator, tmp.dir, io, .{});
    defer it.deinit();

    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |p| testing.allocator.free(p);
        paths.deinit(testing.allocator);
    }
    while (try it.nextBorrowed()) |entry| {
        try paths.append(testing.allocator, try testing.allocator.dupe(u8, entry.path));
    }
    try expectSameSet(paths.items, &.{
        ".hidden",
        ".hidden_dir",
        ".hidden_dir/x.txt",
        "a",
        "a/b",
        "a/b/two.zig",
        "a/one.txt",
        "root.txt",
    });

    var filtered = try iterate(testing.allocator, tmp.dir, io, .{
        .extension = ".txt",
        .skip_hidden = true,
    });
    defer filtered.deinit();
    var count: usize = 0;
    while (try filtered.nextBorrowed()) |entry| {
        if (entry.kind == .directory) continue;
        count += 1;
        try testing.expect(std.mem.endsWith(u8, entry.path, ".txt"));
        try testing.expect(!std.mem.startsWith(u8, entry.path, "."));
    }
    try testing.expectEqual(@as(usize, 2), count);
}

test "unsorted iteration cuts symlink cycles" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/file.txt", .data = "data" });
    try tmp.dir.symLink(io, ".", "loop", .{ .is_directory = true });

    var it = try iterate(testing.allocator, tmp.dir, io, .{ .follow_symlinks = true });
    defer it.deinit();

    var count: usize = 0;
    while (try it.nextBorrowed()) |entry| {
        _ = entry;
        count += 1;
        try testing.expect(count < 100);
    }
    try testing.expect(count >= 3);
}

test "unsorted early deinit does not leak" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try buildTree(tmp.dir, io);

    var it = try iterate(testing.allocator, tmp.dir, io, .{});
    _ = try it.nextBorrowed();
    it.deinit();
}
