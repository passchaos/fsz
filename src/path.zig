//! Lexical path manipulation.
//!
//! These helpers never touch the filesystem. Separators follow the host
//! platform (`/` on POSIX, `\` on Windows); on Windows both `/` and `\` are
//! accepted as input separators.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';

pub fn isSep(c: u8) bool {
    return c == '/' or (builtin.os.tag == .windows and c == '\\');
}

fn isSepAt(p: []const u8, i: usize) bool {
    return i < p.len and isSep(p[i]);
}

/// True for a POSIX absolute path, a Windows drive path (`C:\x`), or a
/// Windows UNC path (`\\server\share`).
pub fn isAbsolute(p: []const u8) bool {
    if (p.len == 0) return false;
    if (isSep(p[0])) {
        if (builtin.os.tag == .windows and p.len > 1 and isSep(p[1])) return true;
        return true;
    }
    if (builtin.os.tag == .windows and p.len >= 3 and
        std.ascii.isAlphabetic(p[0]) and p[1] == ':' and isSep(p[2]))
    {
        return true;
    }
    return false;
}

const Root = struct {
    /// Number of leading bytes that belong to the root prefix.
    len: usize,
    absolute: bool,
};

fn rootOf(p: []const u8) Root {
    if (p.len == 0) return .{ .len = 0, .absolute = false };
    if (builtin.os.tag == .windows) {
        if (p.len >= 2 and isSep(p[0]) and isSep(p[1])) {
            // UNC: \\server\share is the root.
            var i: usize = 2;
            var slashes: usize = 0;
            while (i < p.len and slashes < 2) : (i += 1) {
                if (isSep(p[i])) slashes += 1;
            }
            return .{ .len = i, .absolute = true };
        }
        if (p.len >= 2 and std.ascii.isAlphabetic(p[0]) and p[1] == ':') {
            return .{ .len = 2, .absolute = p.len >= 3 and isSep(p[2]) };
        }
    }
    if (isSep(p[0])) return .{ .len = 1, .absolute = true };
    return .{ .len = 0, .absolute = false };
}

fn driveOf(p: []const u8) []const u8 {
    if (builtin.os.tag != .windows or p.len < 2) return "";
    if (!std.ascii.isAlphabetic(p[0]) or p[1] != ':') return "";
    return p[0..2];
}

const ComponentIter = struct {
    p: []const u8,
    i: usize,

    fn next(self: *ComponentIter) ?[]const u8 {
        while (self.i < self.p.len and isSep(self.p[self.i])) self.i += 1;
        if (self.i >= self.p.len) return null;
        const start = self.i;
        while (self.i < self.p.len and !isSep(self.p[self.i])) self.i += 1;
        return self.p[start..self.i];
    }
};

/// Lexically normalizes `p`: collapses separators, removes `.` components,
/// resolves `..` where possible, and removes trailing separators.
///
/// Absolute paths never climb above their root. Relative paths keep leading
/// `..` components. An empty or fully-collapsed relative path becomes `.`.
pub fn normalize(alloc: Allocator, p: []const u8) Allocator.Error![]u8 {
    const root = rootOf(p);
    const prefix = p[0..root.len];

    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(alloc);

    var it: ComponentIter = .{ .p = p[root.len..], .i = 0 };
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) {
            if (parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
                _ = parts.pop();
            } else if (!root.absolute) {
                try parts.append(alloc, comp);
            }
            continue;
        }
        try parts.append(alloc, comp);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    if (root.len > 0) {
        try out.appendSlice(alloc, prefix);
        if (!(builtin.os.tag == .windows and prefix.len == 2)) {
            // A bare drive prefix gets a separator only when a component follows.
        }
    }

    if (parts.items.len == 0) {
        if (root.absolute) {
            if (out.items.len == 0) {
                try out.append(alloc, sep);
            } else if (!isSepAt(out.items, out.items.len - 1)) {
                try out.append(alloc, sep);
            }
            return out.toOwnedSlice(alloc);
        }
        if (root.len > 0) {
            // Windows drive-relative path such as `C:`.
            return out.toOwnedSlice(alloc);
        }
        return alloc.dupe(u8, ".");
    }

    for (parts.items) |comp| {
        const needs_sep = (out.items.len > 0) or (root.len > 0 and root.absolute);
        if (needs_sep and !isSepAt(out.items, out.items.len - 1)) {
            try out.append(alloc, sep);
        }
        try out.appendSlice(alloc, comp);
    }
    return out.toOwnedSlice(alloc);
}

/// Joins `parts` with the platform separator and normalizes the result.
///
/// Empty parts are ignored. Absolute parts are not treated specially; use
/// `relative`/`join` on already-classified components when that matters.
pub fn join(alloc: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(alloc);
    for (parts) |part| {
        if (part.len == 0) continue;
        if (joined.items.len > 0 and !isSepAt(joined.items, joined.items.len - 1)) {
            try joined.append(alloc, sep);
        }
        try joined.appendSlice(alloc, part);
    }
    return normalize(alloc, joined.items);
}

/// Final component of `p`, without trailing separators. Returns `""` for an
/// empty path or a path that consists only of separators.
pub fn basename(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 0 and isSep(p[end - 1])) end -= 1;
    if (end == 0) return "";
    var start = end;
    while (start > 0 and !isSep(p[start - 1])) start -= 1;
    return p[start..end];
}

/// Directory portion of `p`, without trailing separators.
///
/// Returns `.` when there is no directory component and `/` for the POSIX
/// root. This is intentionally non-optional for ergonomic joining.
pub fn dirname(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 0 and isSep(p[end - 1])) end -= 1;
    if (end == 0) return if (p.len > 0) p[0..1] else ".";
    var start = end;
    while (start > 0 and !isSep(p[start - 1])) start -= 1;
    var d_end = start;
    while (d_end > 0 and isSep(p[d_end - 1])) d_end -= 1;
    if (d_end == 0) return if (isSep(p[0])) p[0..1] else ".";
    return p[0..d_end];
}

/// Extension including the leading dot, or `""` when absent.
/// A leading dot in the basename is not treated as an extension separator.
pub fn extension(p: []const u8) []const u8 {
    const base = basename(p);
    const idx = std.mem.lastIndexOfScalar(u8, base, '.') orelse return p[p.len..];
    if (idx == 0) return p[p.len..];
    return base[idx..];
}

/// Basename without its extension. Leading-dot names are returned unchanged.
pub fn stem(p: []const u8) []const u8 {
    const base = basename(p);
    const ext = extension(p);
    if (ext.len == 0) return base;
    return base[0 .. base.len - ext.len];
}

pub const RelativeError = Allocator.Error || error{DifferentRoots};

/// Computes a relative path that reaches `to` from the directory `from`.
///
/// Both paths are normalized first. If they have different roots (one is
/// absolute and the other is not, or Windows drives differ), returns
/// `error.DifferentRoots`.
pub fn relative(alloc: Allocator, from: []const u8, to: []const u8) RelativeError![]u8 {
    const from_norm = try normalize(alloc, from);
    defer alloc.free(from_norm);
    const to_norm = try normalize(alloc, to);
    defer alloc.free(to_norm);

    if (isAbsolute(from_norm) != isAbsolute(to_norm)) return error.DifferentRoots;
    if (builtin.os.tag == .windows) {
        const a = driveOf(from_norm);
        const b = driveOf(to_norm);
        if (a.len != b.len or !std.ascii.eqlIgnoreCase(a, b)) return error.DifferentRoots;
    }

    const from_root = rootOf(from_norm);
    const to_root = rootOf(to_norm);
    if (from_root.absolute != to_root.absolute) return error.DifferentRoots;

    var fit: ComponentIter = .{ .p = from_norm[from_root.len..], .i = 0 };
    var tit: ComponentIter = .{ .p = to_norm[to_root.len..], .i = 0 };

    var from_comps: std.ArrayList([]const u8) = .empty;
    defer from_comps.deinit(alloc);
    var to_comps: std.ArrayList([]const u8) = .empty;
    defer to_comps.deinit(alloc);
    while (fit.next()) |c| {
        if (!std.mem.eql(u8, c, ".")) try from_comps.append(alloc, c);
    }
    while (tit.next()) |c| {
        if (!std.mem.eql(u8, c, ".")) try to_comps.append(alloc, c);
    }

    var common: usize = 0;
    while (common < from_comps.items.len and common < to_comps.items.len and
        std.mem.eql(u8, from_comps.items[common], to_comps.items[common]))
    {
        common += 1;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var i = common;
    while (i < from_comps.items.len) : (i += 1) {
        if (out.items.len > 0) try out.append(alloc, sep);
        try out.appendSlice(alloc, "..");
    }
    i = common;
    while (i < to_comps.items.len) : (i += 1) {
        if (out.items.len > 0) try out.append(alloc, sep);
        try out.appendSlice(alloc, to_comps.items[i]);
    }
    if (out.items.len == 0) return alloc.dupe(u8, ".");
    return out.toOwnedSlice(alloc);
}

pub const SanitizeError = Allocator.Error || error{
    EmptyPath,
    AbsolutePath,
    PathEscape,
    InvalidPath,
};

/// Validates and normalizes a path that must stay relative to a directory.
///
/// Rejects NUL bytes, absolute paths, empty input, and any normalized path
/// that starts with `..`. Lexical `..` components that do not escape (for
/// example `a/../b`) are collapsed and accepted.
pub fn sanitizeRelative(alloc: Allocator, p: []const u8) SanitizeError![]u8 {
    if (p.len == 0) return error.EmptyPath;
    if (std.mem.indexOfScalar(u8, p, 0) != null) return error.InvalidPath;
    if (isAbsolute(p)) return error.AbsolutePath;
    if (builtin.os.tag == .windows and driveOf(p).len > 0) return error.AbsolutePath;

    const norm = try normalize(alloc, p);
    errdefer alloc.free(norm);

    if (std.mem.eql(u8, norm, "..") or
        (norm.len >= 3 and std.mem.startsWith(u8, norm, "..") and isSep(norm[2])))
    {
        return error.PathEscape;
    }
    if (std.mem.eql(u8, norm, ".")) return error.EmptyPath;
    return norm;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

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
        const got = try normalize(a, c[0]);
        defer a.free(got);
        try testing.expectEqualStrings(c[1], got);
    }
}

test "normalize absolute stays above root" {
    const got = try normalize(testing.allocator, "/../../x");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("/x", got);
}

test "join" {
    const a = testing.allocator;
    const got = try join(a, &.{ "a", "b", "c" });
    defer a.free(got);
    try testing.expectEqualStrings("a/b/c", got);

    const got2 = try join(a, &.{ "", "a", "", "b/" });
    defer a.free(got2);
    try testing.expectEqualStrings("a/b", got2);

    const got3 = try join(a, &.{});
    defer a.free(got3);
    try testing.expectEqualStrings(".", got3);
}

test "isAbsolute" {
    try testing.expect(isAbsolute("/a"));
    try testing.expect(isAbsolute("/"));
    try testing.expect(!isAbsolute("a/b"));
    try testing.expect(!isAbsolute(""));
}

test "basename dirname extension stem" {
    try testing.expectEqualStrings("", basename(""));
    try testing.expectEqualStrings("", basename("/"));
    try testing.expectEqualStrings("b", basename("/a/b"));
    try testing.expectEqualStrings("b", basename("/a/b///"));
    try testing.expectEqualStrings(".", dirname("a"));
    try testing.expectEqualStrings("a", dirname("a/b"));
    try testing.expectEqualStrings("/", dirname("/a"));
    try testing.expectEqualStrings("/", dirname("/"));
    try testing.expectEqualStrings(".", dirname(""));
    try testing.expectEqualStrings(".gz", extension("a.tar.gz"));
    try testing.expectEqualStrings("", extension(".bashrc"));
    try testing.expectEqualStrings("", extension("a"));
    try testing.expectEqualStrings(".", extension("a."));
    try testing.expectEqualStrings("a.tar", stem("a.tar.gz"));
    try testing.expectEqualStrings(".bashrc", stem(".bashrc"));
    try testing.expectEqualStrings("a", stem("a."));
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
        const got = try relative(a, c[0], c[1]);
        defer a.free(got);
        try testing.expectEqualStrings(c[2], got);
    }
    try testing.expectError(error.DifferentRoots, relative(a, "/a", "b"));
    try testing.expectError(error.DifferentRoots, relative(a, "a", "/b"));
}

test "sanitizeRelative" {
    const a = testing.allocator;
    const ok = try sanitizeRelative(a, "a/./b/../c");
    defer a.free(ok);
    try testing.expectEqualStrings("a/c", ok);

    try testing.expectError(error.AbsolutePath, sanitizeRelative(a, "/etc/passwd"));
    try testing.expectError(error.PathEscape, sanitizeRelative(a, "../x"));
    try testing.expectError(error.PathEscape, sanitizeRelative(a, "a/../../x"));
    try testing.expectError(error.InvalidPath, sanitizeRelative(a, "a\x00b"));
    try testing.expectError(error.EmptyPath, sanitizeRelative(a, ""));
    try testing.expectError(error.EmptyPath, sanitizeRelative(a, "."));
}
