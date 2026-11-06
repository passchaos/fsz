//! Deterministic recursive directory collection.
//!
//! Unlike `std.Io.Dir.walk`, results are sorted by relative path, include
//! size/mtime metadata, and can optionally follow symlinks. Symlink cycles
//! are detected by canonical path when following is enabled.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const path = @import("path.zig");

pub const Entry = struct {
    /// Owned relative path using `/` separators (platform separators on
    /// Windows). Free with `free`.
    path: []u8,
    kind: Io.File.Kind,
    size: u64,
    /// Modification time in nanoseconds since the Unix epoch.
    mtime: i96,
    /// Inode number (0 when the platform does not expose one).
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

/// Collects entries beneath `dir` in sorted order.
///
/// `dir` does not need to have been opened with `iterate`; this function
/// opens a fresh iterable handle for `.` and closes it before returning.
pub fn collect(
    allocator: Allocator,
    dir: Io.Dir,
    io: Io,
    options: Options,
) ![]Entry {
    var root = try dir.openDir(io, ".", .{
        .iterate = true,
        .follow_symlinks = options.follow_symlinks,
    });
    defer root.close(io);

    var list: std.ArrayList(Entry) = .empty;
    errdefer {
        for (list.items) |entry| allocator.free(entry.path);
        list.deinit(allocator);
    }

    var visited: std.StringHashMap(void) = .init(allocator);
    defer {
        var key_it = visited.keyIterator();
        while (key_it.next()) |key| allocator.free(key.*);
        visited.deinit();
    }

    if (options.follow_symlinks) {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        if (root.realPath(io, &buf)) |len| {
            const key = try allocator.dupe(u8, buf[0..len]);
            errdefer allocator.free(key);
            try visited.put(key, {});
        } else |_| {}
    }

    var ctx: Context = .{
        .allocator = allocator,
        .io = io,
        .options = options,
        .list = &list,
        .visited = &visited,
    };
    try ctx.walkDir(root, "", 0);

    std.mem.sort(Entry, list.items, {}, lessThanPath);
    return list.toOwnedSlice(allocator);
}

/// Frees all entry paths and the slice itself.
pub fn free(allocator: Allocator, entries: []Entry) void {
    for (entries) |entry| allocator.free(entry.path);
    allocator.free(entries);
}

fn lessThanPath(_: void, lhs: Entry, rhs: Entry) bool {
    return std.mem.order(u8, lhs.path, rhs.path) == .lt;
}

fn joinRel(allocator: Allocator, parent: []const u8, name: []const u8) Allocator.Error![]u8 {
    if (parent.len == 0) return allocator.dupe(u8, name);
    const out = try allocator.alloc(u8, parent.len + 1 + name.len);
    @memcpy(out[0..parent.len], parent);
    out[parent.len] = path.sep;
    @memcpy(out[parent.len + 1 ..], name);
    return out;
}

const Context = struct {
    allocator: Allocator,
    io: Io,
    options: Options,
    list: *std.ArrayList(Entry),
    visited: *std.StringHashMap(void),

    fn walkDir(self: *Context, parent: Io.Dir, rel_dir: []const u8, depth: usize) !void {
        if (self.options.max_depth) |max| {
            if (depth >= max) return;
        }

        var it = parent.iterate();
        while (try it.next(self.io)) |dir_entry| {
            const name = dir_entry.name;
            if (name.len == 0) continue;
            if (self.options.skip_hidden and name[0] == '.') continue;

            const child_depth = depth + 1;
            const rel = try joinRel(self.allocator, rel_dir, name);
            defer self.allocator.free(rel);

            const followed = self.options.follow_symlinks;
            const st = parent.statFile(self.io, name, .{ .follow_symlinks = followed }) catch |err| blk: {
                if (err == error.FileNotFound and dir_entry.kind == .sym_link) {
                    break :blk parent.statFile(self.io, name, .{ .follow_symlinks = false }) catch continue;
                }
                if (err == error.FileNotFound) continue;
                return err;
            };

            var kind = dir_entry.kind;
            if (followed and dir_entry.kind == .sym_link and st.kind != .sym_link) {
                kind = st.kind;
            }
            const is_dir = kind == .directory;

            var include = if (is_dir) self.options.include_dirs else self.options.include_files;
            if (!is_dir and include) {
                if (self.options.extension) |ext| {
                    include = std.mem.eql(u8, path.extension(rel), ext);
                }
            }

            if (include) {
                const owned = try self.allocator.dupe(u8, rel);
                errdefer self.allocator.free(owned);
                try self.list.append(self.allocator, .{
                    .path = owned,
                    .kind = kind,
                    .size = st.size,
                    .mtime = st.mtime.nanoseconds,
                    .inode = @intCast(st.inode),
                });
            }

            if (!is_dir) continue;
            if (self.options.max_depth) |max| {
                if (child_depth >= max) continue;
            }

            var child = parent.openDir(self.io, name, .{
                .iterate = true,
                .follow_symlinks = followed,
            }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => return err,
            };
            defer child.close(self.io);

            // Track canonical paths on the current ancestry stack only, so a
            // symlinked directory is still traversed once per path while
            // cycles are broken.
            var stack_key: ?[]u8 = null;
            if (followed) {
                var buf: [Io.Dir.max_path_bytes]u8 = undefined;
                if (child.realPath(self.io, &buf)) |len| {
                    if (self.visited.contains(buf[0..len])) continue;
                    const key = try self.allocator.dupe(u8, buf[0..len]);
                    errdefer self.allocator.free(key);
                    try self.visited.put(key, {});
                    stack_key = key;
                } else |_| {}
            }
            defer if (stack_key) |key| {
                _ = self.visited.remove(key);
                self.allocator.free(key);
            };

            try self.walkDir(child, rel, child_depth);
        }
    }
};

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

fn expectPaths(entries: []const Entry, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, entries.len);
    for (entries, expected) |entry, want| {
        try testing.expectEqualStrings(want, entry.path);
    }
}

test "collect sorted and metadata" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try buildTree(tmp.dir, io);

    const entries = try collect(testing.allocator, tmp.dir, io, .{});
    defer free(testing.allocator, entries);

    try expectPaths(entries, &.{
        ".hidden",
        ".hidden_dir",
        ".hidden_dir/x.txt",
        "a",
        "a/b",
        "a/b/two.zig",
        "a/one.txt",
        "root.txt",
    });

    for (entries) |entry| {
        if (std.mem.eql(u8, entry.path, "root.txt")) {
            try testing.expectEqual(@as(u64, 4), entry.size);
            try testing.expectEqual(Io.File.Kind.file, entry.kind);
            try testing.expect(entry.mtime != 0);
        }
        if (std.mem.eql(u8, entry.path, "a")) {
            try testing.expectEqual(Io.File.Kind.directory, entry.kind);
        }
    }
}

test "max_depth and include flags" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try buildTree(tmp.dir, io);

    {
        const entries = try collect(testing.allocator, tmp.dir, io, .{ .max_depth = 1 });
        defer free(testing.allocator, entries);
        try expectPaths(entries, &.{ ".hidden", ".hidden_dir", "a", "root.txt" });
    }
    {
        const entries = try collect(testing.allocator, tmp.dir, io, .{
            .max_depth = 1,
            .include_dirs = false,
        });
        defer free(testing.allocator, entries);
        try expectPaths(entries, &.{ ".hidden", "root.txt" });
    }
    {
        const entries = try collect(testing.allocator, tmp.dir, io, .{
            .include_files = false,
        });
        defer free(testing.allocator, entries);
        try expectPaths(entries, &.{ ".hidden_dir", "a", "a/b" });
    }
    {
        const entries = try collect(testing.allocator, tmp.dir, io, .{ .max_depth = 0 });
        defer free(testing.allocator, entries);
        try testing.expectEqual(@as(usize, 0), entries.len);
    }
}

test "extension filter and skip_hidden" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try buildTree(tmp.dir, io);

    {
        const entries = try collect(testing.allocator, tmp.dir, io, .{ .extension = ".txt" });
        defer free(testing.allocator, entries);
        try expectPaths(entries, &.{
            ".hidden_dir",
            ".hidden_dir/x.txt",
            "a",
            "a/b",
            "a/one.txt",
            "root.txt",
        });
    }
    {
        const entries = try collect(testing.allocator, tmp.dir, io, .{ .skip_hidden = true });
        defer free(testing.allocator, entries);
        try expectPaths(entries, &.{ "a", "a/b", "a/b/two.zig", "a/one.txt", "root.txt" });
    }
}

test "symlink policy and cycle detection" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/file.txt", .data = "data" });
    try tmp.dir.symLink(io, "real", "link", .{ .is_directory = true });
    try tmp.dir.symLink(io, ".", "loop", .{ .is_directory = true });

    {
        const entries = try collect(testing.allocator, tmp.dir, io, .{});
        defer free(testing.allocator, entries);
        try expectPaths(entries, &.{ "link", "loop", "real", "real/file.txt" });
        for (entries) |entry| {
            if (std.mem.eql(u8, entry.path, "link")) {
                try testing.expectEqual(Io.File.Kind.sym_link, entry.kind);
            }
        }
    }
    {
        const entries = try collect(testing.allocator, tmp.dir, io, .{ .follow_symlinks = true });
        defer free(testing.allocator, entries);
        // `loop` points at the root and is not descended into a second time.
        try expectPaths(entries, &.{
            "link",
            "link/file.txt",
            "loop",
            "real",
            "real/file.txt",
        });
    }
}
