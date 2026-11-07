//! Deterministic recursive directory collection and streaming.
//!
//! Unlike `std.Io.Dir.walk`, entries are yielded in deterministic
//! depth-first order: each directory's names are sorted before it is
//! traversed. Entries include size/mtime metadata and can optionally follow
//! symlinks. Symlink cycles are detected by canonical path when following is
//! enabled.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const types = @import("walk/types.zig");
const iterator_mod = @import("walk/iterator.zig");
const unsorted_mod = @import("walk/unsorted.zig");

pub const Entry = types.Entry;
pub const BorrowedEntry = types.BorrowedEntry;
pub const Options = types.Options;
pub const Iterator = iterator_mod.Iterator;
pub const iterate = iterator_mod.iterate;
pub const UnsortedIterator = unsorted_mod.Iterator;
pub const iterateUnsorted = unsorted_mod.iterate;

/// Collects entries beneath `dir` in deterministic depth-first order.
///
/// This is a convenience wrapper around `iterate`; the result is
/// materialized and sorted by the same per-directory rule. `dir` does not
/// need to have been opened with `iterate`. Free the result with `free` or
/// each `Entry.deinit` plus the slice.
///
/// For streaming without materializing the tree, use `iterate`. Its
/// `nextBorrowed` yields the same order without allocating a path per entry;
/// the path is valid only until the next iterator call.
pub fn collect(
    allocator: Allocator,
    dir: Io.Dir,
    io: Io,
    options: Options,
) ![]Entry {
    var it = try iterate(allocator, dir, io, options);
    defer it.deinit();

    var list: std.ArrayList(Entry) = .empty;
    errdefer {
        for (list.items) |entry| entry.deinit(allocator);
        list.deinit(allocator);
    }

    while (try it.next()) |entry| {
        list.append(allocator, entry) catch |err| {
            entry.deinit(allocator);
            return err;
        };
    }
    return list.toOwnedSlice(allocator);
}

/// Frees all entry paths and the slice itself.
pub fn free(allocator: Allocator, entries: []Entry) void {
    for (entries) |entry| entry.deinit(allocator);
    allocator.free(entries);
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

fn collectWithAllocator(allocator: Allocator, dir: Io.Dir, io: Io) !void {
    const entries = try collect(allocator, dir, io, .{});
    free(allocator, entries);
}

test "collect survives allocation failure" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try buildTree(tmp.dir, io);
    try testing.checkAllAllocationFailures(
        testing.allocator,
        collectWithAllocator,
        .{ tmp.dir, io },
    );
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
