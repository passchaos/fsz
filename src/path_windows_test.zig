//! Tests for `path_windows.zig`. These run on every host because the helpers
//! are pure lexical functions.

const std = @import("std");
const win = @import("path_windows.zig");
const testing = std.testing;

fn expectNormalized(input: []const u8, expected: []const u8) !void {
    const got = try win.normalize(testing.allocator, input);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

fn expectResolved(base: []const u8, input: []const u8, expected: []const u8) !void {
    const got = try win.resolve(testing.allocator, base, input);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "windows isAbsolute" {
    try testing.expect(win.isAbsolute("C:\\"));
    try testing.expect(win.isAbsolute("C:/"));
    try testing.expect(win.isAbsolute("c:\\Users\\x"));
    try testing.expect(win.isAbsolute("\\\\server\\share"));
    try testing.expect(win.isAbsolute("//server/share/file"));
    try testing.expect(win.isAbsolute("\\rooted"));
    try testing.expect(win.isAbsolute("/rooted"));

    try testing.expect(!win.isAbsolute(""));
    try testing.expect(!win.isAbsolute("C:"));
    try testing.expect(!win.isAbsolute("C:relative"));
    try testing.expect(!win.isAbsolute("relative\\path"));
}

test "windows normalize drive and rooted paths" {
    try expectNormalized("C:\\a\\..\\b", "C:\\b");
    try expectNormalized("c:/a//b/./c", "c:\\a\\b\\c");
    try expectNormalized("C:\\..\\..\\x", "C:\\x");
    try expectNormalized("C:\\", "C:\\");
    try expectNormalized("C:", "C:");
    try expectNormalized("C:a\\..\\b", "C:b");
    try expectNormalized("C:..\\b", "C:..\\b");
    try expectNormalized("\\a\\..\\b", "\\b");
    try expectNormalized("\\..\\..\\x", "\\x");
    try expectNormalized("/", "\\");
}

test "windows normalize UNC paths" {
    try expectNormalized("\\\\server\\share", "\\\\server\\share");
    try expectNormalized("//server//share/a/../b", "\\\\server\\share\\b");
    try expectNormalized("\\\\server\\share\\..\\..\\..\\x", "\\\\server\\share\\x");
    try expectNormalized("\\\\server\\share\\", "\\\\server\\share");
}

test "windows normalize relative paths" {
    try expectNormalized("", ".");
    try expectNormalized(".", ".");
    try expectNormalized("a\\b\\..\\c", "a\\c");
    try expectNormalized("a\\..\\..\\b", "..\\b");
    try expectNormalized("..\\a\\..", "..");
}

test "windows resolve" {
    try expectResolved("C:\\a\\b", "c\\d", "C:\\a\\b\\c\\d");
    try expectResolved("C:\\a\\b", "..\\..\\..\\x", "C:\\x");
    try expectResolved("C:\\a\\b", "D:\\x", "D:\\x");
    try expectResolved("C:\\a\\b", "\\x", "C:\\x");
    try expectResolved("C:relative\\base", "\\x", "C:\\x");
    try expectResolved("C:\\a\\b", "C:child", "C:\\a\\b\\child");
    try expectResolved("C:\\a\\b", "D:child", "D:child");
    try expectResolved("\\\\server\\share\\a", "b\\c", "\\\\server\\share\\a\\b\\c");
    try expectResolved("\\\\server\\share\\a", "\\\\other\\share\\x", "\\\\other\\share\\x");
    try expectResolved("", "a\\..\\b", "b");
}

test "windows isSubpath" {
    try testing.expect(win.isSubpath("C:\\a", "C:\\a\\b"));
    try testing.expect(win.isSubpath("C:\\a", "c:\\A\\B\\c.txt"));
    try testing.expect(win.isSubpath("C:\\a", "C:\\a\\..\\a\\b"));
    try testing.expect(win.isSubpath("\\\\server\\share\\a", "\\\\SERVER\\SHARE\\a\\b"));
    try testing.expect(win.isSubpath("\\a", "\\a\\b"));
    try testing.expect(win.isSubpath("a", "a\\b"));

    try testing.expect(!win.isSubpath("C:\\a", "C:\\a"));
    try testing.expect(!win.isSubpath("C:\\a", "C:\\b\\a"));
    try testing.expect(!win.isSubpath("C:\\a", "D:\\a\\b"));
    try testing.expect(!win.isSubpath("C:\\a", "C:a\\b"));
    try testing.expect(!win.isSubpath("\\\\server\\share", "\\\\server\\other\\x"));
    try testing.expect(!win.isSubpath("C:\\a\\b", "C:\\a"));
    try testing.expect(!win.isSubpath("C:\\a", "C:\\a\\..\\b"));
}
