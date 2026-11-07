//! Tests for the streaming deterministic walk iterator.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const types = @import("types.zig");
const iterator = @import("iterator.zig");
const walk = @import("../walk.zig");

const iterate = iterator.iterate;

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

    const collected = try walk.collect(a, tmp.dir, io, .{});
    defer walk.free(a, collected);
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
        const collected = try walk.collect(a, tmp.dir, io, options);
        defer walk.free(a, collected);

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
