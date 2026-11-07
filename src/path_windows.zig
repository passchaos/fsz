//! Pure lexical Windows path helpers.
//!
//! These functions are platform-independent: they always use Windows rules
//! (drive letters, UNC shares, both `/` and `\` separators) even when compiled
//! on Linux. They never touch the filesystem and never resolve symlinks.
//!
//! Recognized roots:
//! - drive-absolute: `C:\...` or `C:/...`
//! - drive-relative: `C:...` (relative to the current directory on drive C:)
//! - UNC: `\\server\share\...`
//! - rooted: `\...` or `/...` (root of the current drive)
//! - relative: anything else
//!
//! `..` components clamp at drive-absolute, UNC, and rooted roots. They are
//! preserved as leading components for relative and drive-relative paths.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_components: usize = 256;

fn isSep(c: u8) bool {
    return c == '\\' or c == '/';
}

fn isDriveStart(p: []const u8) bool {
    return p.len >= 2 and std.ascii.isAlphabetic(p[0]) and p[1] == ':';
}

pub const RootKind = enum {
    relative,
    rooted,
    drive_absolute,
    drive_relative,
    unc,
};

pub const Root = struct {
    kind: RootKind,
    /// Number of input bytes consumed by the root prefix.
    len: usize,
    /// Drive letter as written by the caller; comparisons are case-insensitive.
    drive: u8 = 0,
    server: []const u8 = "",
    share: []const u8 = "",

    pub fn isAbsolute(self: Root) bool {
        return switch (self.kind) {
            .rooted, .drive_absolute, .unc => true,
            .relative, .drive_relative => false,
        };
    }
};

/// Classifies the root prefix of `p` without allocating.
pub fn rootOf(p: []const u8) Root {
    if (p.len == 0) return .{ .kind = .relative, .len = 0 };

    if (p.len >= 2 and isSep(p[0]) and isSep(p[1])) {
        var i: usize = 0;
        while (i < p.len and isSep(p[i])) i += 1;
        const server_start = i;
        while (i < p.len and !isSep(p[i])) i += 1;
        const server = p[server_start..i];
        var j = i;
        while (j < p.len and isSep(p[j])) j += 1;
        const share_start = j;
        while (j < p.len and !isSep(p[j])) j += 1;
        const share = p[share_start..j];
        if (server.len > 0 and share.len > 0) {
            return .{
                .kind = .unc,
                .len = j,
                .server = server,
                .share = share,
            };
        }
        // Incomplete UNC (`\\server`): treat it as rooted on the current
        // drive rather than inventing a share.
        return .{ .kind = .rooted, .len = 1 };
    }

    if (isSep(p[0])) return .{ .kind = .rooted, .len = 1 };

    if (isDriveStart(p)) {
        if (p.len >= 3 and isSep(p[2])) {
            return .{
                .kind = .drive_absolute,
                .len = 3,
                .drive = p[0],
            };
        }
        return .{
            .kind = .drive_relative,
            .len = 2,
            .drive = p[0],
        };
    }

    return .{ .kind = .relative, .len = 0 };
}

/// True for drive-absolute, UNC, and rooted paths. Drive-relative paths such
/// as `C:foo` are not absolute.
pub fn isAbsolute(p: []const u8) bool {
    return rootOf(p).isAbsolute();
}

/// Lexically normalizes a Windows path, using `\` in the result.
///
/// Separators are collapsed, `.` components are removed, and `..` is resolved
/// with clamping at drive-absolute, UNC, and rooted roots. Relative paths keep
/// leading `..` components. An empty relative path becomes `.`; a bare drive
/// prefix stays `C:`.
pub fn normalize(alloc: Allocator, p: []const u8) Allocator.Error![]u8 {
    const root = rootOf(p);

    var stack = std.heap.stackFallback(1024, alloc);
    const temp = stack.get();
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(temp);

    var i = root.len;
    while (i < p.len) {
        while (i < p.len and isSep(p[i])) i += 1;
        if (i >= p.len) break;
        const start = i;
        while (i < p.len and !isSep(p[i])) i += 1;
        const comp = p[start..i];

        if (std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) {
            if (parts.items.len > 0 and
                !std.mem.eql(u8, parts.items[parts.items.len - 1], ".."))
            {
                _ = parts.pop();
            } else if (!root.isAbsolute()) {
                try parts.append(temp, comp);
            }
            continue;
        }
        try parts.append(temp, comp);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    switch (root.kind) {
        .relative => {},
        .rooted => try out.append(alloc, '\\'),
        .drive_absolute => {
            try out.append(alloc, root.drive);
            try out.append(alloc, ':');
            try out.append(alloc, '\\');
        },
        .drive_relative => {
            try out.append(alloc, root.drive);
            try out.append(alloc, ':');
        },
        .unc => {
            try out.appendSlice(alloc, "\\\\");
            try out.appendSlice(alloc, root.server);
            try out.append(alloc, '\\');
            try out.appendSlice(alloc, root.share);
        },
    }

    if (parts.items.len == 0) {
        return switch (root.kind) {
            .relative => alloc.dupe(u8, "."),
            else => out.toOwnedSlice(alloc),
        };
    }

    for (parts.items, 0..) |comp, index| {
        const needs_sep = switch (root.kind) {
            .relative => out.items.len > 0,
            .drive_relative => index > 0,
            else => true,
        };
        if (needs_sep and
            (out.items.len == 0 or !isSep(out.items[out.items.len - 1])))
        {
            try out.append(alloc, '\\');
        }
        try out.appendSlice(alloc, comp);
    }
    return out.toOwnedSlice(alloc);
}

/// Resolves `p` against `base` lexically.
///
/// Absolute `p` (drive-absolute or UNC) wins. A rooted `p` (`\x`) inherits the
/// drive letter from a drive-based `base`, matching Windows behavior. A
/// drive-relative `p` (`C:foo`) is resolved against `base` when the drives
/// match; otherwise it is normalized on its own because the current directory
/// on the other drive is unknown.
pub fn resolve(alloc: Allocator, base: []const u8, p: []const u8) Allocator.Error![]u8 {
    const target_root = rootOf(p);
    switch (target_root.kind) {
        .drive_absolute, .unc => return normalize(alloc, p),
        .rooted => {
            const base_root = rootOf(base);
            if (base_root.kind == .drive_absolute or base_root.kind == .drive_relative) {
                var prefixed: std.ArrayList(u8) = .empty;
                defer prefixed.deinit(alloc);
                try prefixed.append(alloc, base_root.drive);
                try prefixed.append(alloc, ':');
                try prefixed.appendSlice(alloc, p);
                return normalize(alloc, prefixed.items);
            }
            return normalize(alloc, p);
        },
        .drive_relative => {
            const base_root = rootOf(base);
            if ((base_root.kind == .drive_absolute or base_root.kind == .drive_relative) and
                std.ascii.toUpper(base_root.drive) == std.ascii.toUpper(target_root.drive))
            {
                return joinNormalized(alloc, base, p[2..]);
            }
            return normalize(alloc, p);
        },
        .relative => {
            if (base.len == 0) return normalize(alloc, p);
            return joinNormalized(alloc, base, p);
        },
    }
}

fn joinNormalized(alloc: Allocator, base: []const u8, p: []const u8) Allocator.Error![]u8 {
    var stack = std.heap.stackFallback(1024, alloc);
    const temp = stack.get();
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(temp);
    try joined.appendSlice(temp, base);
    if (joined.items.len > 0 and !isSep(joined.items[joined.items.len - 1])) {
        try joined.append(temp, '\\');
    }
    try joined.appendSlice(temp, p);
    return normalize(alloc, joined.items);
}

fn sameRoot(a: Root, b: Root) bool {
    if (a.kind != b.kind) return false;
    return switch (a.kind) {
        .relative, .rooted => true,
        .drive_absolute, .drive_relative => std.ascii.toUpper(a.drive) == std.ascii.toUpper(b.drive),
        .unc => std.ascii.eqlIgnoreCase(a.server, b.server) and
            std.ascii.eqlIgnoreCase(a.share, b.share),
    };
}

const Component = struct {
    start: usize,
    end: usize,
};

fn collectComponents(
    p: []const u8,
    root: Root,
    out: *[max_components]Component,
) ?usize {
    var len: usize = 0;
    var i = root.len;
    while (i < p.len) {
        while (i < p.len and isSep(p[i])) i += 1;
        if (i >= p.len) break;
        const start = i;
        while (i < p.len and !isSep(p[i])) i += 1;
        const comp = p[start..i];

        if (std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) {
            if (len > 0) {
                const last = out[len - 1];
                if (!std.mem.eql(u8, p[last.start..last.end], "..")) {
                    len -= 1;
                    continue;
                }
            }
            if (root.isAbsolute()) continue;
            if (len == max_components) return null;
            out[len] = .{ .start = start, .end = i };
            len += 1;
            continue;
        }
        if (len == max_components) return null;
        out[len] = .{ .start = start, .end = i };
        len += 1;
    }
    return len;
}

/// True when `child` is strictly inside `parent` using Windows component
/// comparison (ASCII case-insensitive).
///
/// `..` is resolved lexically before comparing, so a child that climbs above
/// its parent is rejected. Roots must match: same drive letter, same UNC
/// server/share, both rooted, or both relative. Equal paths return `false`
/// because containment is strict. Inputs with more than `max_components`
/// components report not-contained.
pub fn isSubpath(parent: []const u8, child: []const u8) bool {
    const parent_root = rootOf(parent);
    const child_root = rootOf(child);
    if (!sameRoot(parent_root, child_root)) return false;

    var parent_comps: [max_components]Component = undefined;
    var child_comps: [max_components]Component = undefined;
    const parent_len = collectComponents(parent, parent_root, &parent_comps) orelse return false;
    const child_len = collectComponents(child, child_root, &child_comps) orelse return false;

    if (child_len <= parent_len) return false;

    for (parent_comps[0..parent_len], child_comps[0..parent_len]) |pc, cc| {
        if (!std.ascii.eqlIgnoreCase(
            parent[pc.start..pc.end],
            child[cc.start..cc.end],
        )) return false;
    }
    return true;
}
