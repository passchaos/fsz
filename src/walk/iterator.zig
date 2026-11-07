//! Streaming deterministic directory walk.
//!
//! Entries are yielded depth-first. The names of each directory are sorted
//! before it is traversed, so the order is deterministic and identical to
//! `walk.collect`. Only the not-yet-consumed names along the current DFS path
//! are retained; the walk never materializes the whole tree.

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
    /// Reused scratch buffer for `nextBorrowed` paths.
    path_buf: std.ArrayList(u8),

    const Name = struct {
        name: []u8,
        /// Kind reported by the directory iterator. May be `.unknown` on
        /// filesystems that do not provide `d_type`.
        kind: Io.File.Kind,
        chunk_index: usize,
    };

    const Chunk = struct {
        memory: []u8,
        used: usize = 0,
        live: usize = 0,
    };

    const Loaded = struct {
        names: std.ArrayList(Name),
        chunks: std.ArrayList(Chunk),

        fn deinit(self: *Loaded, allocator: Allocator) void {
            for (self.chunks.items) |chunk| {
                if (chunk.memory.len > 0) allocator.free(chunk.memory);
            }
            self.chunks.deinit(allocator);
            self.names.deinit(allocator);
            self.* = .{ .names = .empty, .chunks = .empty };
        }
    };

    const Frame = struct {
        dir: Io.Dir,
        /// Owned relative prefix for entries in this directory (empty at the
        /// root).
        rel_dir: []u8,
        /// Owned basenames sorted bytewise, allocated from `chunks`.
        names: std.ArrayList(Name),
        /// Name storage chunks; a chunk is freed when all of its names are
        /// consumed.
        chunks: std.ArrayList(Chunk),
        index: usize,
        /// Depth of the directory itself; its entries have `depth + 1`.
        depth: usize,
        cycle_key: ?[]u8,
    };

    /// Returns the next entry with a borrowed path. The path is valid until
    /// the next `next`/`nextBorrowed` call or `deinit`.
    pub fn nextBorrowed(self: *Iterator) !?types.BorrowedEntry {
        while (self.stack.items.len > 0) {
            const frame_index = self.stack.items.len - 1;
            var top = &self.stack.items[frame_index];
            if (top.index >= top.names.items.len) {
                self.popFrame();
                continue;
            }

            const item = top.names.items[top.index];
            top.index += 1;
            const name = item.name;
            // Release after this iteration. `pushChild` may move the frame,
            // so release through the stable stack index.
            defer self.releaseName(&self.stack.items[frame_index], item);

            if (self.options.skip_hidden and name[0] == '.') continue;

            const child_depth = top.depth + 1;
            if (self.options.max_depth) |max| {
                if (child_depth > max) continue;
            }

            const followed = self.options.follow_symlinks;

            // When not following symlinks and the iterator already reported a
            // usable kind, avoid a stat for entries that are neither included
            // nor directories that must be descended. Directory-only descent
            // does not need metadata either.
            if (!followed and item.kind != .unknown) {
                const known_is_dir = item.kind == .directory;
                var known_include = if (known_is_dir)
                    self.options.include_dirs
                else
                    self.options.include_files;
                if (!known_is_dir and known_include) {
                    if (self.options.extension) |ext| {
                        known_include = std.mem.eql(u8, path.extension(name), ext);
                    }
                }
                const known_descend = known_is_dir and
                    (if (self.options.max_depth) |max| child_depth < max else true);

                if (!known_include and !known_descend) continue;

                if (known_descend and !known_include) {
                    try self.setPath(top.rel_dir, name);
                    const opened = top.dir.openDir(self.io, name, .{
                        .iterate = true,
                        .follow_symlinks = false,
                    }) catch |err| switch (err) {
                        error.FileNotFound, error.NotDir, error.SymLinkLoop => null,
                        else => return err,
                    };
                    if (opened) |child| {
                        self.pushChild(child, self.path_buf.items, child_depth) catch |err| {
                            child.close(self.io);
                            return err;
                        };
                    }
                    continue;
                }
            }
            const st = top.dir.statFile(self.io, name, .{ .follow_symlinks = followed }) catch |err| blk: {
                // A dangling symlink is still a visible entry when following
                // is enabled; fall back to the link metadata.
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

    /// Returns the next entry with an owned path. The caller frees it with
    /// `Entry.deinit`/`walk.free`.
    pub fn next(self: *Iterator) !?types.Entry {
        const borrowed = try self.nextBorrowed() orelse return null;
        const owned = try self.allocator.dupe(u8, borrowed.path);
        return .{
            .path = owned,
            .kind = borrowed.kind,
            .size = borrowed.size,
            .mtime = borrowed.mtime,
            .inode = borrowed.inode,
        };
    }

    fn releaseName(self: *Iterator, frame: *Frame, item: Name) void {
        const chunk = &frame.chunks.items[item.chunk_index];
        std.debug.assert(chunk.live > 0);
        chunk.live -= 1;
        if (chunk.live == 0 and chunk.memory.len > 0) {
            self.allocator.free(chunk.memory);
            chunk.memory = &.{};
            chunk.used = 0;
        }
    }

    fn setPath(self: *Iterator, rel_dir: []const u8, name: []const u8) !void {
        self.path_buf.clearRetainingCapacity();
        if (rel_dir.len > 0) {
            try self.path_buf.appendSlice(self.allocator, rel_dir);
            try self.path_buf.append(self.allocator, path.sep);
        }
        try self.path_buf.appendSlice(self.allocator, name);
    }

    /// Releases all pending names, directory handles, and cycle-detection
    /// state. Entries already returned to the caller are not freed.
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

    fn pushChild(self: *Iterator, child: Io.Dir, rel: []const u8, depth: usize) !void {
        var cycle_key: ?[]u8 = null;
        if (self.options.follow_symlinks) {
            var buf: [Io.Dir.max_path_bytes]u8 = undefined;
            if (child.realPath(self.io, &buf)) |len| {
                // A canonical path already on the ancestry stack would make
                // this subtree a cycle. Stop descending but keep the entry.
                // The caller only closes `child` on error, so close it here.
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

        var loaded = try loadNames(self.allocator, child, self.io);
        errdefer loaded.deinit(self.allocator);

        try self.stack.append(self.allocator, .{
            .dir = child,
            .rel_dir = child_rel,
            .names = loaded.names,
            .chunks = loaded.chunks,
            .index = 0,
            .depth = depth,
            .cycle_key = cycle_key,
        });
        loaded.names = .empty;
        loaded.chunks = .empty;
    }

    fn popFrame(self: *Iterator) void {
        var frame = self.stack.pop().?;
        if (frame.cycle_key) |key| {
            _ = self.visited.remove(key);
            self.allocator.free(key);
        }
        frame.dir.close(self.io);
        // Consumed names have already released their chunks. Free any chunks
        // that still contain pending names.
        for (frame.chunks.items) |chunk| {
            if (chunk.memory.len > 0) self.allocator.free(chunk.memory);
        }
        frame.chunks.deinit(self.allocator);
        frame.names.deinit(self.allocator);
        self.allocator.free(frame.rel_dir);
    }
};

/// Opens `dir` and returns a streaming iterator over its contents.
///
/// `dir` does not need to have been opened with `iterate`; a fresh handle for
/// `.` is opened and owned by the iterator. The returned iterator must be
/// deinitialized even if iteration stops early.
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

    var loaded = try loadNames(allocator, root, io);
    errdefer loaded.deinit(allocator);
    const rel_dir = try allocator.dupe(u8, "");
    errdefer allocator.free(rel_dir);

    try self.stack.append(allocator, .{
        .dir = root,
        .rel_dir = rel_dir,
        .names = loaded.names,
        .chunks = loaded.chunks,
        .index = 0,
        .depth = 0,
        .cycle_key = null,
    });
    loaded.names = .empty;
    loaded.chunks = .empty;
    return self;
}

fn loadNames(allocator: Allocator, dir: Io.Dir, io: Io) !Iterator.Loaded {
    const chunk_size: usize = 4096;

    var names: std.ArrayList(Iterator.Name) = .empty;
    var chunks: std.ArrayList(Iterator.Chunk) = .empty;
    errdefer {
        for (chunks.items) |chunk| {
            if (chunk.memory.len > 0) allocator.free(chunk.memory);
        }
        chunks.deinit(allocator);
        names.deinit(allocator);
    }

    var current_chunk: ?usize = null;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name.len == 0) continue;
        const name_len = entry.name.len;

        var chunk_index = current_chunk orelse blk: {
            const memory = try allocator.alloc(u8, @max(chunk_size, name_len));
            chunks.append(allocator, .{ .memory = memory }) catch |err| {
                allocator.free(memory);
                return err;
            };
            const index = chunks.items.len - 1;
            current_chunk = index;
            break :blk index;
        };

        var chunk = &chunks.items[chunk_index];
        if (chunk.used + name_len > chunk.memory.len) {
            const memory = try allocator.alloc(u8, @max(chunk_size, name_len));
            chunks.append(allocator, .{ .memory = memory }) catch |err| {
                allocator.free(memory);
                return err;
            };
            chunk_index = chunks.items.len - 1;
            current_chunk = chunk_index;
            chunk = &chunks.items[chunk_index];
        }

        const start = chunk.used;
        @memcpy(chunk.memory[start .. start + name_len], entry.name);
        chunk.used += name_len;
        chunk.live += 1;
        try names.append(allocator, .{
            .name = chunk.memory[start .. start + name_len],
            .kind = entry.kind,
            .chunk_index = chunk_index,
        });
    }

    std.mem.sort(Iterator.Name, names.items, {}, lessThanName);
    return .{ .names = names, .chunks = chunks };
}

fn lessThanName(_: void, lhs: Iterator.Name, rhs: Iterator.Name) bool {
    return std.mem.order(u8, lhs.name, rhs.name) == .lt;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectPaths(entries: []const types.Entry, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, entries.len);
    for (entries, expected) |entry, want| {
        try testing.expectEqualStrings(want, entry.path);
    }
}

test "borrowed iteration yields the same deterministic order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/one.txt", .data = "1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root.txt", .data = "r" });

    var it = try iterate(testing.allocator, tmp.dir, io, .{});
    defer it.deinit();

    const expected = [_][]const u8{ "a", "a/one.txt", "root.txt" };
    var index: usize = 0;
    while (try it.nextBorrowed()) |entry| {
        try testing.expect(index < expected.len);
        try testing.expectEqualStrings(expected[index], entry.path);
        index += 1;
    }
    try testing.expectEqual(expected.len, index);
}

test "iterate order matches collect on a mixed tree" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    try tmp.dir.createDirPath(io, "a/b");
    try tmp.dir.createDirPath(io, "z");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "file before dir" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/one.txt", .data = "one" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/two.zig", .data = "two" });
    try tmp.dir.writeFile(io, .{ .sub_path = "z/three.txt", .data = "three" });

    const expected = [_][]const u8{
        "a",
        "a/b",
        "a/b/two.zig",
        "a/one.txt",
        "a.txt",
        "z",
        "z/three.txt",
    };

    const collected = try @import("../walk.zig").collect(a, tmp.dir, io, .{});
    defer @import("../walk.zig").free(a, collected);
    try expectPaths(collected, &expected);

    var it = try iterate(a, tmp.dir, io, .{});
    defer it.deinit();
    var streamed: std.ArrayList(types.Entry) = .empty;
    defer {
        for (streamed.items) |entry| entry.deinit(a);
        streamed.deinit(a);
    }
    while (try it.next()) |entry| try streamed.append(a, entry);
    try expectPaths(streamed.items, &expected);
}

test "iterate filters match collect" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    try tmp.dir.createDirPath(io, "sub/deep");
    try tmp.dir.createDirPath(io, ".hidden_dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "root.txt", .data = "r" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root.bin", .data = "b" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/one.txt", .data = "1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/deep/two.txt", .data = "2" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".hidden_dir/x.txt", .data = "x" });

    const cases = [_]types.Options{
        .{},
        .{ .max_depth = 1 },
        .{ .max_depth = 2, .include_dirs = false },
        .{ .include_files = false },
        .{ .extension = ".txt" },
        .{ .skip_hidden = true },
        .{ .skip_hidden = true, .extension = ".txt", .max_depth = 2 },
        .{ .max_depth = 0 },
    };

    for (cases) |options| {
        const collected = try @import("../walk.zig").collect(a, tmp.dir, io, options);
        defer @import("../walk.zig").free(a, collected);

        var it = try iterate(a, tmp.dir, io, options);
        defer it.deinit();

        var index: usize = 0;
        while (try it.next()) |entry| {
            defer entry.deinit(a);
            try testing.expect(index < collected.len);
            try testing.expectEqualStrings(collected[index].path, entry.path);
            try testing.expectEqual(collected[index].kind, entry.kind);
            try testing.expectEqual(collected[index].size, entry.size);
            index += 1;
        }
        try testing.expectEqual(collected.len, index);
    }
}

test "early deinit mid-iteration does not leak" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    try tmp.dir.createDirPath(io, "a/b/c");
    try tmp.dir.createDirPath(io, "d/e");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/c/file.txt", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "d/e/other.txt", .data = "y" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root.txt", .data = "z" });

    var it = try iterate(a, tmp.dir, io, .{});
    var seen: usize = 0;
    while (try it.next()) |entry| {
        var e = entry;
        defer e.deinit(a);
        seen += 1;
        if (seen == 2) break;
    }
    try testing.expect(seen == 2);
    it.deinit();
}

test "symlink cycle detection while streaming" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/file.txt", .data = "data" });
    try tmp.dir.symLink(io, "real", "link", .{ .is_directory = true });
    try tmp.dir.symLink(io, ".", "loop", .{ .is_directory = true });

    var it = try iterate(a, tmp.dir, io, .{ .follow_symlinks = true });
    defer it.deinit();

    var paths: std.ArrayList([]const u8) = .empty;
    defer {
        for (paths.items) |p| a.free(p);
        paths.deinit(a);
    }
    while (try it.next()) |entry| {
        try paths.append(a, entry.path);
    }

    const expected = [_][]const u8{ "link", "link/file.txt", "loop", "real", "real/file.txt" };
    try testing.expectEqual(expected.len, paths.items.len);
    for (paths.items, expected) |got, want| {
        try testing.expectEqualStrings(want, got);
    }
}
