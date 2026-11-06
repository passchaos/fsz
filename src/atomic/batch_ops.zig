//! Filesystem phases for `atomic.writeMany`.
//!
//! Phase A prepares one target: validate, inspect the existing entry, and
//! write a synced temporary file in the target directory. Phase B renames the
//! temporary files into place, moving existing targets to backups first when
//! requested. Rollback restores backups and removes temporary files.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const path = @import("../path.zig");
const durable = @import("../durable.zig");
const types = @import("batch_types.zig");

pub const Prepared = struct {
    spec: types.FileSpec,
    /// Owned directory portion of `spec.path` (`"."` for the root).
    parent: []u8,
    /// Borrowed basename within `spec.path`.
    base: []const u8,
    /// Owned temporary file name inside `parent`.
    temp_name: []u8,
    /// Owned backup name when a pre-existing target was moved aside.
    backup_name: ?[]u8 = null,
    had_original: bool,
    committed: bool = false,
};

pub fn validatePath(p: []const u8) !void {
    if (p.len == 0 or p[p.len - 1] == '/') return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, p, 0) != null) return error.InvalidPath;
    if (path.basename(p).len == 0) return error.InvalidPath;
}

pub fn prepareOne(
    allocator: Allocator,
    dir: Io.Dir,
    io: Io,
    spec: types.FileSpec,
    options: types.BatchOptions,
) !Prepared {
    try validatePath(spec.path);

    const base = path.basename(spec.path);
    const parent_path = path.dirname(spec.path);
    const parent_owned = try allocator.dupe(u8, parent_path);
    errdefer allocator.free(parent_owned);

    var parent = dir;
    var close_parent = false;
    if (!std.mem.eql(u8, parent_path, ".")) {
        parent = try dir.openDir(io, parent_path, .{});
        close_parent = true;
    }
    defer if (close_parent) parent.close(io);

    var had_original = false;
    var permissions: Io.File.Permissions = spec.mode orelse .default_file;
    if (parent.statFile(io, base, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .directory) return error.IsDir;
        had_original = true;
        if (spec.mode == null and options.preserve_mode and st.kind == .file) {
            permissions = st.permissions;
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    const temp_name = try createTemp(
        allocator,
        parent,
        io,
        base,
        spec.bytes,
        options.sync_data,
        permissions,
    );
    errdefer allocator.free(temp_name);
    errdefer parent.deleteFile(io, temp_name) catch {};

    return .{
        .spec = spec,
        .parent = parent_owned,
        .base = base,
        .temp_name = temp_name,
        .had_original = had_original,
    };
}

pub fn createTemp(
    allocator: Allocator,
    parent: Io.Dir,
    io: Io,
    base: []const u8,
    bytes: []const u8,
    sync_data: bool,
    permissions: Io.File.Permissions,
) ![]u8 {
    var attempt: usize = 0;
    while (attempt < 32) : (attempt += 1) {
        var random_bytes: [8]u8 = undefined;
        io.random(&random_bytes);
        const random_value = std.mem.readInt(u64, &random_bytes, .little);
        var name_buf: [Io.Dir.max_name_bytes + 64]u8 = undefined;
        const temp_name = std.fmt.bufPrint(&name_buf, ".{s}.fsz-tmp-{x}", .{
            base,
            random_value,
        }) catch return error.NameTooLong;

        const file = parent.createFile(io, temp_name, .{
            .read = true,
            .truncate = true,
            .exclusive = true,
            .permissions = permissions,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };

        var complete = false;
        defer {
            file.close(io);
            if (!complete) parent.deleteFile(io, temp_name) catch {};
        }
        try file.writeStreamingAll(io, bytes);
        if (sync_data) try file.sync(io);

        const owned = try allocator.dupe(u8, temp_name);
        complete = true;
        return owned;
    }
    return error.PathAlreadyExists;
}

pub fn commitOne(
    allocator: Allocator,
    dir: Io.Dir,
    io: Io,
    prepared: *Prepared,
    options: types.BatchOptions,
) !void {
    var parent = dir;
    var close_parent = false;
    if (!std.mem.eql(u8, prepared.parent, ".")) {
        parent = try dir.openDir(io, prepared.parent, .{});
        close_parent = true;
    }
    defer if (close_parent) parent.close(io);

    if (prepared.had_original and options.backup_existing) {
        const backup = try makeBackupName(allocator, io, prepared.base);
        parent.rename(prepared.base, parent, backup, io) catch |err| {
            allocator.free(backup);
            return err;
        };
        prepared.backup_name = backup;
    }

    parent.rename(prepared.temp_name, parent, prepared.base, io) catch |err| {
        // Put the original back immediately when possible. The backup name is
        // retained so `rollback` can retry if this best-effort restore fails.
        if (prepared.backup_name) |backup| {
            parent.rename(backup, parent, prepared.base, io) catch {};
        }
        return err;
    };
    prepared.committed = true;
}

pub fn rollback(dir: Io.Dir, io: Io, prepared: []Prepared) void {
    var index = prepared.len;
    while (index > 0) {
        index -= 1;
        const p = &prepared[index];

        var parent = dir;
        var close_parent = false;
        if (!std.mem.eql(u8, p.parent, ".")) {
            parent = dir.openDir(io, p.parent, .{}) catch continue;
            close_parent = true;
        }
        defer if (close_parent) parent.close(io);

        if (p.committed) {
            if (p.backup_name) |backup| {
                parent.rename(backup, parent, p.base, io) catch {
                    parent.deleteFile(io, p.base) catch {};
                    parent.rename(backup, parent, p.base, io) catch {};
                };
            } else {
                parent.deleteFile(io, p.base) catch {};
            }
        } else if (p.backup_name) |backup| {
            parent.rename(backup, parent, p.base, io) catch {};
        }
        parent.deleteFile(io, p.temp_name) catch {};
    }
}

pub fn deleteTemps(dir: Io.Dir, io: Io, prepared: []const Prepared) void {
    for (prepared) |p| {
        var parent = dir;
        var close_parent = false;
        if (!std.mem.eql(u8, p.parent, ".")) {
            parent = dir.openDir(io, p.parent, .{}) catch continue;
            close_parent = true;
        }
        defer if (close_parent) parent.close(io);
        parent.deleteFile(io, p.temp_name) catch {};
    }
}

/// Backup cleanup after a successful commit. Best-effort: a failed delete
/// does not turn a committed batch into an error.
pub fn deleteBackups(dir: Io.Dir, io: Io, prepared: []const Prepared) void {
    for (prepared) |p| {
        const backup = p.backup_name orelse continue;
        var parent = dir;
        var close_parent = false;
        if (!std.mem.eql(u8, p.parent, ".")) {
            parent = dir.openDir(io, p.parent, .{}) catch continue;
            close_parent = true;
        }
        defer if (close_parent) parent.close(io);
        parent.deleteFile(io, backup) catch {};
    }
}

pub fn syncParents(dir: Io.Dir, io: Io, prepared: []const Prepared) !void {
    for (prepared, 0..) |p, index| {
        var seen = false;
        for (prepared[0..index]) |previous| {
            if (std.mem.eql(u8, previous.parent, p.parent)) {
                seen = true;
                break;
            }
        }
        if (seen) continue;

        var parent = dir;
        var close_parent = false;
        if (!std.mem.eql(u8, p.parent, ".")) {
            parent = try dir.openDir(io, p.parent, .{});
            close_parent = true;
        }
        defer if (close_parent) parent.close(io);
        try durable.syncDir(parent, io);
    }
}

fn makeBackupName(allocator: Allocator, io: Io, base: []const u8) ![]u8 {
    var random_bytes: [8]u8 = undefined;
    io.random(&random_bytes);
    const value = std.mem.readInt(u64, &random_bytes, .little);
    var buf: [Io.Dir.max_name_bytes + 64]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, ".{s}.fsz-bak-{x}", .{ base, value }) catch return error.NameTooLong;
    return allocator.dupe(u8, name);
}
