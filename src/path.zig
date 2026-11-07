//! Lexical path manipulation.
//!
//! These helpers never touch the filesystem. Separators follow the host
//! platform (`/` on POSIX, `\` on Windows); on Windows both `/` and `\` are
//! accepted as input separators.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';

/// Platform-independent lexical Windows path helpers (drive letters, UNC
/// shares, both separators). Always available, including on POSIX hosts.
pub const windows = @import("path_windows.zig");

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

    // Component pointers are small and usually fit on the stack; only fall
    // back to the caller's allocator for unusually long paths.
    var stack = std.heap.stackFallback(1024, alloc);
    const temp = stack.get();
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(temp);

    var it: ComponentIter = .{ .p = p[root.len..], .i = 0 };
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) {
            if (parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
                _ = parts.pop();
            } else if (!root.absolute) {
                try parts.append(temp, comp);
            }
            continue;
        }
        try parts.append(temp, comp);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    if (root.len > 0) {
        try out.appendSlice(alloc, prefix);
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

    for (parts.items, 0..) |comp, index| {
        // A drive-relative root such as `C:` must not gain a separator before
        // its first component (`C:foo`, not `C:\foo`).
        const needs_sep = if (root.absolute)
            true
        else if (root.len > 0)
            index > 0
        else
            out.items.len > 0;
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
    var stack = std.heap.stackFallback(1024, alloc);
    const temp = stack.get();
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(temp);
    for (parts) |part| {
        if (part.len == 0) continue;
        if (joined.items.len > 0 and !isSepAt(joined.items, joined.items.len - 1)) {
            try joined.append(temp, sep);
        }
        try joined.appendSlice(temp, part);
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

    var stack = std.heap.stackFallback(1024, alloc);
    const temp = stack.get();
    var from_comps: std.ArrayList([]const u8) = .empty;
    defer from_comps.deinit(temp);
    var to_comps: std.ArrayList([]const u8) = .empty;
    defer to_comps.deinit(temp);
    while (fit.next()) |c| {
        if (!std.mem.eql(u8, c, ".")) try from_comps.append(temp, c);
    }
    while (tit.next()) |c| {
        if (!std.mem.eql(u8, c, ".")) try to_comps.append(temp, c);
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

/// Lexically resolves `p` against `base`: joins the two and normalizes the
/// result. If `p` is absolute it wins and `base` is ignored.
///
/// This never touches the filesystem and does not resolve symlinks. On POSIX,
/// Windows-style paths such as `C:\x` are ordinary relative components; on
/// Windows, drive and UNC prefixes are recognized by `isAbsolute`/`normalize`.
pub fn resolve(alloc: Allocator, base: []const u8, p: []const u8) Allocator.Error![]u8 {
    if (isAbsolute(p)) return normalize(alloc, p);
    if (base.len == 0) return normalize(alloc, p);
    return join(alloc, &.{ base, p });
}

/// Maximum number of components considered by `isSubpath`. Paths that exceed
/// this bound are reported as not contained.
pub const max_subpath_components: usize = 256;

const Component = struct {
    start: usize,
    end: usize,
};

/// Collects normalized components of `p` (without the root prefix). Returns
/// `null` when the component count exceeds `max_subpath_components`.
fn collectComponents(
    p: []const u8,
    root: Root,
    out: *[max_subpath_components]Component,
) ?usize {
    var len: usize = 0;
    var it: ComponentIter = .{ .p = p[root.len..], .i = 0 };
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) {
            if (len > 0) {
                const last = out[len - 1];
                const last_comp = p[last.start..last.end];
                if (!std.mem.eql(u8, last_comp, "..")) {
                    len -= 1;
                    continue;
                }
            }
            if (root.absolute) continue;
            if (len == max_subpath_components) return null;
            out[len] = .{
                .start = @intFromPtr(comp.ptr) - @intFromPtr(p.ptr),
                .end = @intFromPtr(comp.ptr) - @intFromPtr(p.ptr) + comp.len,
            };
            len += 1;
            continue;
        }
        if (len == max_subpath_components) return null;
        out[len] = .{
            .start = @intFromPtr(comp.ptr) - @intFromPtr(p.ptr),
            .end = @intFromPtr(comp.ptr) - @intFromPtr(p.ptr) + comp.len,
        };
        len += 1;
    }
    return len;
}

/// True when normalized `child` is strictly inside normalized `parent`.
///
/// Containment is lexical, not filesystem-based: symlinks are not resolved.
/// `..` components are resolved before comparing, so `a/../b` is not inside
/// `a`, and a child that climbs above its parent is rejected. Equal paths
/// (after normalization) return `false` because this is strict containment.
/// A relative/absolute mismatch, a Windows drive mismatch, or a path with more
/// than `max_subpath_components` components also returns `false`.
pub fn isSubpath(parent: []const u8, child: []const u8) bool {
    const parent_root = rootOf(parent);
    const child_root = rootOf(child);
    if (parent_root.absolute != child_root.absolute) return false;

    if (builtin.os.tag == .windows) {
        const pd = driveOf(parent);
        const cd = driveOf(child);
        if (pd.len != cd.len or !std.ascii.eqlIgnoreCase(pd, cd)) return false;
        if (parent_root.absolute and !std.ascii.eqlIgnoreCase(
            parent[0..parent_root.len],
            child[0..child_root.len],
        )) return false;
    }

    var parent_comps: [max_subpath_components]Component = undefined;
    var child_comps: [max_subpath_components]Component = undefined;
    const parent_len = collectComponents(parent, parent_root, &parent_comps) orelse return false;
    const child_len = collectComponents(child, child_root, &child_comps) orelse return false;

    if (child_len <= parent_len) return false;

    for (parent_comps[0..parent_len], child_comps[0..parent_len]) |pc, cc| {
        const a = parent[pc.start..pc.end];
        const b = child[cc.start..cc.end];
        const equal = if (builtin.os.tag == .windows)
            std.ascii.eqlIgnoreCase(a, b)
        else
            std.mem.eql(u8, a, b);
        if (!equal) return false;
    }
    return true;
}

/// Replaces the final extension of `p` with `ext`, or appends it when the
/// basename has no extension.
///
/// `ext` may include the leading dot or not (`"md"` and `".md"` both produce
/// `"a.md"`). An empty `ext` removes the existing extension. Leading-dot
/// basenames such as `.bashrc` have no extension and gain one when `ext` is
/// non-empty. Trailing separators are dropped. Returns `p` unchanged when it
/// has no basename (for example `"/"`).
pub fn withExtension(alloc: Allocator, p: []const u8, ext: []const u8) Allocator.Error![]u8 {
    const base = basename(p);
    if (base.len == 0) return alloc.dupe(u8, p);

    var end = p.len;
    while (end > 0 and isSep(p[end - 1])) end -= 1;
    var start = end;
    while (start > 0 and !isSep(p[start - 1])) start -= 1;
    // The prefix retains any directory portion (including separators);
    // trailing separators are dropped.
    const prefix = p[0..start];
    const new_stem = stem(p);
    const add_dot = ext.len > 0 and ext[0] != '.';
    const out_len = prefix.len + new_stem.len + ext.len + @intFromBool(add_dot);

    const out = try alloc.alloc(u8, out_len);
    @memcpy(out[0..prefix.len], prefix);
    var i = prefix.len;
    @memcpy(out[i .. i + new_stem.len], new_stem);
    i += new_stem.len;
    if (add_dot) {
        out[i] = '.';
        i += 1;
    }
    @memcpy(out[i..], ext);
    return out;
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

fn normalizeFuzz(_: void, smith: *std.testing.Smith) !void {
    var buf: [128]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buf));
    const out = try normalize(std.testing.allocator, buf[0..len]);
    defer std.testing.allocator.free(out);
}

test "normalize never panics" {
    try std.testing.fuzz({}, normalizeFuzz, .{});
}

test {
    _ = @import("path_test.zig");
    _ = @import("path_windows_test.zig");
}
