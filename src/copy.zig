//! Recursive copy and removal.
//!
//! `copyTree` copies the object at `src_path` to exactly `dst_path` (no
//! basename magic). Existing destination directories are merged. Symlinks
//! are copied, skipped, or followed according to `options.symlinks`.
//!
//! Optional Linux features: `sparse` recreates holes with
//! `SEEK_DATA`/`SEEK_HOLE`, and `preserve_xattrs` copies extended attributes
//! best-effort. Both degrade explicitly when the platform or filesystem does
//! not support them.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const types = @import("walk/types.zig");
const sparse_copy = @import("copy/sparse.zig");
const reflink_copy = @import("copy/reflink.zig");
const xattr_copy = @import("copy/xattr.zig");

const options_mod = @import("copy/options.zig");

pub const SymlinkPolicy = options_mod.SymlinkPolicy;
pub const HardlinkPolicy = options_mod.HardlinkPolicy;
pub const CopyOptions = options_mod.CopyOptions;
pub const CopyStats = options_mod.CopyStats;
pub const RemoveOptions = @import("copy/remove.zig").RemoveOptions;
pub const removeTree = @import("copy/remove.zig").removeTree;

const Context = struct {
    allocator: Allocator,
    io: Io,
    options: CopyOptions,
    stats: CopyStats = .{},
    visited: *std.StringHashMap(void),
};

/// Recursively copies `src_path` (inside `src_dir`) to `dst_path` (inside
/// `dst_dir`). The source may be a file, directory, or symlink.
pub fn copyTree(
    allocator: Allocator,
    io: Io,
    src_dir: Io.Dir,
    src_path: []const u8,
    dst_dir: Io.Dir,
    dst_path: []const u8,
    options: CopyOptions,
) !CopyStats {
    var visited: std.StringHashMap(void) = .init(allocator);
    defer {
        var it = visited.keyIterator();
        while (it.next()) |key| allocator.free(key.*);
        visited.deinit();
    }

    var ctx: Context = .{
        .allocator = allocator,
        .io = io,
        .options = options,
        .visited = &visited,
    };

    const st = try src_dir.statFile(io, src_path, .{ .follow_symlinks = false });
    switch (st.kind) {
        .directory => try copyDir(&ctx, src_dir, src_path, dst_dir, dst_path, st, 0),
        .file => try copyFile(&ctx, src_dir, src_path, dst_dir, dst_path, st),
        .sym_link => try copySymlink(&ctx, src_dir, src_path, dst_dir, dst_path, st, 0),
        else => ctx.stats.skipped += 1,
    }
    return ctx.stats;
}

fn copyDir(
    ctx: *Context,
    src_parent: Io.Dir,
    src_name: []const u8,
    dst_parent: Io.Dir,
    dst_name: []const u8,
    src_stat: Io.File.Stat,
    depth: usize,
) anyerror!void {
    if (depth > ctx.options.max_depth) return error.DepthLimitExceeded;

    var src_child = try src_parent.openDir(ctx.io, src_name, .{
        .iterate = true,
        .follow_symlinks = true,
    });
    defer src_child.close(ctx.io);

    // Cycles are only possible when following symlinks. Avoid the realpath
    // syscall and the visited-map allocation for the common `.copy`/`.skip`
    // policies, and detect a cycle before creating an empty destination.
    var stack_key: ?[]u8 = null;
    if (ctx.options.symlinks == .follow) {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        if (src_child.realPath(ctx.io, &buf)) |len| {
            if (ctx.visited.contains(buf[0..len])) {
                ctx.stats.skipped += 1;
                return;
            }
            const key = try ctx.allocator.dupe(u8, buf[0..len]);
            errdefer ctx.allocator.free(key);
            try ctx.visited.put(key, {});
            stack_key = key;
        } else |_| {}
    }
    defer if (stack_key) |key| {
        _ = ctx.visited.remove(key);
        ctx.allocator.free(key);
    };

    dst_parent.createDir(ctx.io, dst_name, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {
            const dst_stat = try dst_parent.statFile(ctx.io, dst_name, .{ .follow_symlinks = false });
            if (dst_stat.kind != .directory) {
                if (!ctx.options.overwrite) return error.PathAlreadyExists;
                try dst_parent.deleteFile(ctx.io, dst_name);
                try dst_parent.createDir(ctx.io, dst_name, .default_dir);
            }
        },
        else => return err,
    };
    ctx.stats.dirs += 1;

    var dst_child = try dst_parent.openDir(ctx.io, dst_name, .{});
    defer dst_child.close(ctx.io);

    var it = src_child.iterate();
    while (try it.next(ctx.io)) |entry| {
        const st = src_child.statFile(ctx.io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        switch (entry.kind) {
            .directory => try copyDir(ctx, src_child, entry.name, dst_child, entry.name, st, depth + 1),
            .file => try copyFile(ctx, src_child, entry.name, dst_child, entry.name, st),
            .sym_link => try copySymlink(ctx, src_child, entry.name, dst_child, entry.name, st, depth + 1),
            else => ctx.stats.skipped += 1,
        }
    }

    if (ctx.options.preserve_xattrs) {
        const outcome = try xattr_copy.copy(
            ctx.allocator,
            ctx.io,
            src_parent,
            src_name,
            dst_parent,
            dst_name,
        );
        ctx.stats.xattrs += outcome.copied;
        ctx.stats.xattr_skipped += outcome.skipped;
    }
    if (ctx.options.preserve_mode) {
        try dst_parent.setFilePermissions(ctx.io, dst_name, src_stat.permissions, .{});
    }
    if (ctx.options.preserve_times) {
        try setFileTimes(ctx, dst_parent, dst_name, src_stat.mtime);
    }
}

fn copyFile(
    ctx: *Context,
    src_parent: Io.Dir,
    src_name: []const u8,
    dst_parent: Io.Dir,
    dst_name: []const u8,
    src_stat: Io.File.Stat,
) !void {
    if (ctx.options.hardlinks == .link) {
        try prepareHardlinkDestination(ctx, dst_parent, dst_name);
        if (src_parent.hardLink(src_name, dst_parent, dst_name, ctx.io, .{
            .follow_symlinks = true,
        })) {
            ctx.stats.files += 1;
            ctx.stats.hardlinks += 1;
            ctx.stats.bytes += src_stat.size;
            return;
        } else |_| {
            ctx.stats.hardlink_fallbacks += 1;
        }
    }

    const permissions = if (ctx.options.preserve_mode)
        src_stat.permissions
    else
        Io.File.Permissions.default_file;

    var copied_reflink = false;
    if (ctx.options.reflink) {
        if (reflink_copy.copy(
            ctx.io,
            src_parent,
            src_name,
            dst_parent,
            dst_name,
            permissions,
            ctx.options.overwrite,
        )) |ok| {
            if (ok) {
                ctx.stats.reflinks += 1;
                copied_reflink = true;
            }
        } else |err| {
            if (err != error.ReflinkUnsupported) return err;
        }
    }

    var copied_sparse = false;
    if (!copied_reflink and ctx.options.sparse) {
        if (sparse_copy.copy(
            ctx.io,
            src_parent,
            src_name,
            dst_parent,
            dst_name,
            permissions,
            ctx.options.overwrite,
        )) |sparse_bytes| {
            ctx.stats.sparse_bytes += sparse_bytes;
            copied_sparse = true;
        } else |err| switch (err) {
            error.SparseUnsupported => {},
            else => return err,
        }
    }

    if (!copied_reflink and !copied_sparse) {
        try src_parent.copyFile(src_name, dst_parent, dst_name, ctx.io, .{
            .permissions = if (ctx.options.preserve_mode) null else .default_file,
            .replace = ctx.options.overwrite,
        });
    }
    if (ctx.options.preserve_xattrs) {
        const outcome = try xattr_copy.copy(
            ctx.allocator,
            ctx.io,
            src_parent,
            src_name,
            dst_parent,
            dst_name,
        );
        ctx.stats.xattrs += outcome.copied;
        ctx.stats.xattr_skipped += outcome.skipped;
    }
    if (ctx.options.preserve_times) {
        try setFileTimes(ctx, dst_parent, dst_name, src_stat.mtime);
    }
    ctx.stats.files += 1;
    ctx.stats.bytes += src_stat.size;
}

/// Hard links do not replace existing paths. Mirror `copyFile`'s overwrite
/// policy before attempting the link so a fallback copy has the same result.
fn prepareHardlinkDestination(
    ctx: *Context,
    dst_parent: Io.Dir,
    dst_name: []const u8,
) !void {
    const existing = dst_parent.statFile(ctx.io, dst_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (existing.kind == .directory) return error.PathAlreadyExists;
    if (!ctx.options.overwrite) return error.PathAlreadyExists;
    try dst_parent.deleteFile(ctx.io, dst_name);
}

/// Sets the modification time through an open handle. A read-only handle is
/// sufficient for `futimens` when the caller owns the file, and it also works
/// for copied files whose source mode has no write bits.
fn setFileTimes(ctx: *Context, parent: Io.Dir, name: []const u8, mtime: Io.Timestamp) !void {
    var file = try parent.openFile(ctx.io, name, .{
        .mode = .read_only,
        .allow_directory = true,
    });
    defer file.close(ctx.io);
    try file.setTimestamps(ctx.io, .{
        .modify_timestamp = .{ .new = mtime },
    });
}

fn setSymlinkTimes(ctx: *Context, parent: Io.Dir, name: []const u8, mtime: Io.Timestamp) !void {
    if (comptime builtin.os.tag != .linux) return;

    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = try parent.realPath(ctx.io, &buf);
    const abs = try types.joinRel(ctx.allocator, buf[0..len], name);
    defer ctx.allocator.free(abs);
    const abs_z = try ctx.allocator.dupeZ(u8, abs);
    defer ctx.allocator.free(abs_z);

    const ns: i96 = mtime.nanoseconds;
    const sec: isize = @intCast(@divFloor(ns, std.time.ns_per_s));
    const nsec: isize = @intCast(@mod(ns, std.time.ns_per_s));
    const utime_omit: isize = (1 << 30) - 2;
    const times = [2]linux.timespec{
        .{ .sec = 0, .nsec = utime_omit },
        .{ .sec = sec, .nsec = nsec },
    };
    const rc = linux.utimensat(linux.AT.FDCWD, abs_z.ptr, &times, linux.AT.SYMLINK_NOFOLLOW);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .OPNOTSUPP, .NOSYS => return error.Unsupported,
        .ACCES, .PERM => return error.AccessDenied,
        .NOENT => return error.FileNotFound,
        else => return error.Unexpected,
    }
}

fn copySymlink(
    ctx: *Context,
    src_parent: Io.Dir,
    src_name: []const u8,
    dst_parent: Io.Dir,
    dst_name: []const u8,
    src_stat: Io.File.Stat,
    depth: usize,
) anyerror!void {
    switch (ctx.options.symlinks) {
        .skip => {
            ctx.stats.skipped += 1;
            return;
        },
        .follow => {
            const st = src_parent.statFile(ctx.io, src_name, .{ .follow_symlinks = true }) catch |err| switch (err) {
                error.FileNotFound => {
                    ctx.stats.skipped += 1;
                    return;
                },
                else => return err,
            };
            switch (st.kind) {
                .directory => try copyDir(ctx, src_parent, src_name, dst_parent, dst_name, st, depth),
                .file => try copyFile(ctx, src_parent, src_name, dst_parent, dst_name, st),
                else => ctx.stats.skipped += 1,
            }
            return;
        },
        .copy => {},
    }

    var target_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const target_len = try src_parent.readLink(ctx.io, src_name, &target_buf);
    const target = target_buf[0..target_len];

    const existing = dst_parent.statFile(ctx.io, dst_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (existing) |st| {
        if (st.kind == .directory) return error.PathAlreadyExists;
        if (!ctx.options.overwrite) return error.PathAlreadyExists;
        try dst_parent.deleteFile(ctx.io, dst_name);
    }

    const target_is_dir = if (src_parent.statFile(ctx.io, src_name, .{ .follow_symlinks = true })) |st|
        st.kind == .directory
    else |_|
        false;

    try dst_parent.symLink(ctx.io, target, dst_name, .{ .is_directory = target_is_dir });
    ctx.stats.symlinks += 1;
    if (ctx.options.preserve_xattrs) {
        const outcome = try xattr_copy.copySymlink(
            ctx.allocator,
            ctx.io,
            src_parent,
            src_name,
            dst_parent,
            dst_name,
        );
        ctx.stats.xattrs += outcome.copied;
        ctx.stats.xattr_skipped += outcome.skipped;
    }
    if (ctx.options.preserve_times) {
        try setSymlinkTimes(ctx, dst_parent, dst_name, src_stat.mtime);
    }
}

test {
    _ = @import("copy_test.zig");
}
