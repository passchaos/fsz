//! Tests for `path.zig`.

const std = @import("std");
const path = @import("path.zig");
const testing = std.testing;

test "normalize basic" {
    const a = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "", "." },
        .{ ".", "." },
        .{ "a/b", "a/b" },
        .{ "a//b///c", "a/b/c" },
        .{ "a/./b", "a/b" },
        .{ "a/b/..", "a" },
        .{ "a/../../b", "../b" },
        .{ "../a", "../a" },
        .{ "/a/b/../c", "/a/c" },
        .{ "/..", "/" },
        .{ "/", "/" },
        .{ "///a", "/a" },
        .{ "a/", "a" },
    };
    for (cases) |c| {
        const got = try path.normalize(a, c[0]);
        defer a.free(got);
        try testing.expectEqualStrings(c[1], got);
    }
}

test "normalize absolute stays above root" {
    const got = try path.normalize(testing.allocator, "/../../x");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("/x", got);
}

test "join" {
    const a = testing.allocator;
    const got = try path.join(a, &.{ "a", "b", "c" });
    defer a.free(got);
    try testing.expectEqualStrings("a/b/c", got);

    const got2 = try path.join(a, &.{ "", "a", "", "b/" });
    defer a.free(got2);
    try testing.expectEqualStrings("a/b", got2);

    const got3 = try path.join(a, &.{});
    defer a.free(got3);
    try testing.expectEqualStrings(".", got3);
}

test "isAbsolute" {
    try testing.expect(path.isAbsolute("/a"));
    try testing.expect(path.isAbsolute("/"));
    try testing.expect(!path.isAbsolute("a/b"));
    try testing.expect(!path.isAbsolute(""));
}

test "basename dirname extension stem" {
    try testing.expectEqualStrings("", path.basename(""));
    try testing.expectEqualStrings("", path.basename("/"));
    try testing.expectEqualStrings("b", path.basename("/a/b"));
    try testing.expectEqualStrings("b", path.basename("/a/b///"));
    try testing.expectEqualStrings(".", path.dirname("a"));
    try testing.expectEqualStrings("a", path.dirname("a/b"));
    try testing.expectEqualStrings("/", path.dirname("/a"));
    try testing.expectEqualStrings("/", path.dirname("/"));
    try testing.expectEqualStrings(".", path.dirname(""));
    try testing.expectEqualStrings(".gz", path.extension("a.tar.gz"));
    try testing.expectEqualStrings("", path.extension(".bashrc"));
    try testing.expectEqualStrings("", path.extension("a"));
    try testing.expectEqualStrings(".", path.extension("a."));
    try testing.expectEqualStrings("a.tar", path.stem("a.tar.gz"));
    try testing.expectEqualStrings(".bashrc", path.stem(".bashrc"));
    try testing.expectEqualStrings("a", path.stem("a."));
}

test "relative" {
    const a = testing.allocator;
    const cases = [_][3][]const u8{
        .{ "/a/b", "/a/b", "." },
        .{ "/a/b", "/a/c", "../c" },
        .{ "/a/b/c", "/a", "../.." },
        .{ "/a", "/a/b/c", "b/c" },
        .{ "a/b", "a/b/c", "c" },
        .{ ".", "a/b", "a/b" },
        .{ "a/b", ".", "../.." },
    };
    for (cases) |c| {
        const got = try path.relative(a, c[0], c[1]);
        defer a.free(got);
        try testing.expectEqualStrings(c[2], got);
    }
    try testing.expectError(error.DifferentRoots, path.relative(a, "/a", "b"));
    try testing.expectError(error.DifferentRoots, path.relative(a, "a", "/b"));
}

test "sanitizeRelative" {
    const a = testing.allocator;
    const ok = try path.sanitizeRelative(a, "a/./b/../c");
    defer a.free(ok);
    try testing.expectEqualStrings("a/c", ok);

    try testing.expectError(error.AbsolutePath, path.sanitizeRelative(a, "/etc/passwd"));
    try testing.expectError(error.PathEscape, path.sanitizeRelative(a, "../x"));
    try testing.expectError(error.PathEscape, path.sanitizeRelative(a, "a/../../x"));
    try testing.expectError(error.InvalidPath, path.sanitizeRelative(a, "a\x00b"));
    try testing.expectError(error.EmptyPath, path.sanitizeRelative(a, ""));
    try testing.expectError(error.EmptyPath, path.sanitizeRelative(a, "."));
}

test "resolve joins and normalizes, absolute wins" {
    const a = testing.allocator;
    const cases = [_][3][]const u8{
        .{ "/base", "child", "/base/child" },
        .{ "/base/", "./child", "/base/child" },
        .{ "/base", "../x", "/x" },
        .{ "/base", "/abs/../path", "/path" },
        .{ "", "a/b", "a/b" },
        .{ "base", "", "base" },
        .{ "base", ".", "base" },
        .{ "/base", "", "/base" },
    };
    for (cases) |c| {
        const got = try path.resolve(a, c[0], c[1]);
        defer a.free(got);
        try testing.expectEqualStrings(c[2], got);
    }
}

test "isSubpath lexical and strict" {
    try testing.expect(path.isSubpath("a", "a/b"));
    try testing.expect(path.isSubpath("a/b", "a/b/c/d"));
    try testing.expect(path.isSubpath("/", "/a"));
    try testing.expect(path.isSubpath("/a", "/a/b/../c"));
    try testing.expect(path.isSubpath(".", "a"));
    try testing.expect(path.isSubpath("a", "a/./b"));
    try testing.expect(path.isSubpath("..", "../a"));

    // Equal paths are not strict subpaths.
    try testing.expect(!path.isSubpath("a", "a"));
    try testing.expect(!path.isSubpath("a/./b", "a/b"));
    try testing.expect(!path.isSubpath("/a", "/a"));

    // Prefix-looking names are not containment.
    try testing.expect(!path.isSubpath("a", "ab"));
    try testing.expect(!path.isSubpath("/a", "/ab/c"));

    // `..` is resolved before comparing.
    try testing.expect(!path.isSubpath("a", "a/../b"));
    try testing.expect(!path.isSubpath("/a", "/a/../../b"));
    try testing.expect(!path.isSubpath("a", "../a/b"));

    // Relative/absolute mismatch.
    try testing.expect(!path.isSubpath("/a", "a/b"));
    try testing.expect(!path.isSubpath("a", "/a/b"));

    // Parent deeper than child.
    try testing.expect(!path.isSubpath("a/b", "a"));
    try testing.expect(!path.isSubpath("/a/b", "/a"));
}

test "withExtension replace append and remove" {
    const a = testing.allocator;
    const cases = [_][3][]const u8{
        .{ "a.txt", ".md", "a.md" },
        .{ "a.txt", "md", "a.md" },
        .{ "a", ".md", "a.md" },
        .{ "a", "md", "a.md" },
        .{ "dir/a.tar.gz", ".json", "dir/a.tar.json" },
        .{ "dir/a.tar.gz", "", "dir/a.tar" },
        .{ "a.txt", "", "a" },
        .{ "a.", "", "a" },
        .{ ".bashrc", ".json", ".bashrc.json" },
        .{ ".bashrc", "", ".bashrc" },
        .{ "dir/.bashrc", "json", "dir/.bashrc.json" },
        .{ "a/b///", ".x", "a/b.x" },
        .{ "/", ".x", "/" },
    };
    for (cases) |c| {
        const got = try path.withExtension(a, c[0], c[1]);
        defer a.free(got);
        try testing.expectEqualStrings(c[2], got);
    }
}
