//! Extended-attribute copying for Linux.
//!
//! Uses file descriptors (`flistxattr`/`fgetxattr`/`fsetxattr`) so copying a
//! tree does not resolve a path per file. Copying is best-effort: unsupported
//! filesystems, permission failures, and races count as skipped attributes
//! instead of failing the whole copy.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const types = @import("../walk/types.zig");

pub const Outcome = struct {
    /// Attributes successfully set on the destination.
    copied: usize = 0,
    /// Attributes or whole-file operations that could not be copied.
    skipped: usize = 0,
};

/// Copies every extended attribute from `src_name` to `dst_name`.
///
/// Returns a skipped count of one when the platform does not support xattrs or
/// when either path cannot be opened. Individual attribute failures also
/// increment `skipped`. Only regular files and directories are supported;
/// symlink xattrs are not copied.
pub fn copy(
    allocator: Allocator,
    io: Io,
    src_dir: Io.Dir,
    src_name: []const u8,
    dst_dir: Io.Dir,
    dst_name: []const u8,
) !Outcome {
    var outcome: Outcome = .{};

    if (comptime builtin.os.tag != .linux) {
        outcome.skipped = 1;
        return outcome;
    }

    var src = src_dir.openFile(io, src_name, .{ .mode = .read_only }) catch {
        outcome.skipped = 1;
        return outcome;
    };
    defer src.close(io);

    var dst = dst_dir.openFile(io, dst_name, .{ .mode = .read_only }) catch {
        outcome.skipped = 1;
        return outcome;
    };
    defer dst.close(io);

    try copyBetween(allocator, src.handle, dst.handle, &outcome);
    return outcome;
}

/// Copies every extended attribute from a symlink to another symlink using
/// `llistxattr`/`lgetxattr`/`lsetxattr`. Best-effort like `copy`.
pub fn copySymlink(
    allocator: Allocator,
    io: Io,
    src_dir: Io.Dir,
    src_name: []const u8,
    dst_dir: Io.Dir,
    dst_name: []const u8,
) !Outcome {
    var outcome: Outcome = .{};

    if (comptime builtin.os.tag != .linux) {
        outcome.skipped = 1;
        return outcome;
    }

    const src_z = absoluteZ(allocator, io, src_dir, src_name) catch {
        outcome.skipped = 1;
        return outcome;
    };
    defer allocator.free(src_z);

    const dst_z = absoluteZ(allocator, io, dst_dir, dst_name) catch {
        outcome.skipped = 1;
        return outcome;
    };
    defer allocator.free(dst_z);

    try copySymlinkBetween(allocator, src_z.ptr, dst_z.ptr, &outcome);
    return outcome;
}

fn absoluteZ(
    allocator: Allocator,
    io: Io,
    dir: Io.Dir,
    name: []const u8,
) ![:0]u8 {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(io, &buf);
    const abs = try types.joinRel(allocator, buf[0..len], name);
    defer allocator.free(abs);
    return allocator.dupeZ(u8, abs);
}

fn copySymlinkBetween(
    allocator: Allocator,
    src: [*:0]const u8,
    dst: [*:0]const u8,
    outcome: *Outcome,
) !void {
    const list_size = llistxattr(src, null, 0);
    switch (linux.errno(list_size)) {
        .SUCCESS => {},
        else => {
            outcome.skipped += 1;
            return;
        },
    }
    if (list_size == 0) return;

    const list = try allocator.alloc(u8, list_size);
    defer allocator.free(list);

    const listed = llistxattr(src, list.ptr, list.len);
    switch (linux.errno(listed)) {
        .SUCCESS => {},
        else => {
            outcome.skipped += 1;
            return;
        },
    }

    var rest = list[0..@min(listed, list.len)];
    while (rest.len > 0) {
        const end = std.mem.indexOfScalar(u8, rest, 0) orelse break;
        const name = rest[0..end];
        rest = rest[end + 1 ..];
        if (name.len == 0) continue;
        try copySymlinkOne(allocator, src, dst, name, outcome);
    }
}

fn copySymlinkOne(
    allocator: Allocator,
    src: [*:0]const u8,
    dst: [*:0]const u8,
    name: []const u8,
    outcome: *Outcome,
) !void {
    const name_z: [*:0]const u8 = @ptrCast(name.ptr);

    const value_size = lgetxattr(src, name_z, null, 0);
    switch (linux.errno(value_size)) {
        .SUCCESS => {},
        else => {
            outcome.skipped += 1;
            return;
        },
    }

    if (value_size == 0) {
        if (lsetxattr(dst, name_z, null, 0)) {
            outcome.copied += 1;
        } else {
            outcome.skipped += 1;
        }
        return;
    }

    const value = try allocator.alloc(u8, value_size);
    defer allocator.free(value);

    const got = lgetxattr(src, name_z, value.ptr, value.len);
    switch (linux.errno(got)) {
        .SUCCESS => {},
        else => {
            outcome.skipped += 1;
            return;
        },
    }

    if (lsetxattr(dst, name_z, value.ptr, @min(got, value.len))) {
        outcome.copied += 1;
    } else {
        outcome.skipped += 1;
    }
}

fn copyBetween(
    allocator: Allocator,
    src_fd: linux.fd_t,
    dst_fd: linux.fd_t,
    outcome: *Outcome,
) !void {
    const list_size = flistxattr(src_fd, null, 0);
    switch (linux.errno(list_size)) {
        .SUCCESS => {},
        else => {
            outcome.skipped += 1;
            return;
        },
    }
    if (list_size == 0) return;

    const list = try allocator.alloc(u8, list_size);
    defer allocator.free(list);

    const listed = flistxattr(src_fd, list.ptr, list.len);
    switch (linux.errno(listed)) {
        .SUCCESS => {},
        else => {
            outcome.skipped += 1;
            return;
        },
    }

    var rest = list[0..@min(listed, list.len)];
    while (rest.len > 0) {
        const end = std.mem.indexOfScalar(u8, rest, 0) orelse break;
        const name = rest[0..end];
        rest = rest[end + 1 ..];
        if (name.len == 0) continue;
        try copyOne(allocator, src_fd, dst_fd, name, outcome);
    }
}

fn copyOne(
    allocator: Allocator,
    src_fd: linux.fd_t,
    dst_fd: linux.fd_t,
    name: []const u8,
    outcome: *Outcome,
) !void {
    const name_z: [*:0]const u8 = @ptrCast(name.ptr);

    const value_size = fgetxattr(src_fd, name_z, null, 0);
    switch (linux.errno(value_size)) {
        .SUCCESS => {},
        else => {
            outcome.skipped += 1;
            return;
        },
    }

    if (value_size == 0) {
        if (fsetxattr(dst_fd, name_z, null, 0)) {
            outcome.copied += 1;
        } else {
            outcome.skipped += 1;
        }
        return;
    }

    const value = try allocator.alloc(u8, value_size);
    defer allocator.free(value);

    const got = fgetxattr(src_fd, name_z, value.ptr, value.len);
    switch (linux.errno(got)) {
        .SUCCESS => {},
        else => {
            outcome.skipped += 1;
            return;
        },
    }

    if (fsetxattr(dst_fd, name_z, value.ptr, @min(got, value.len))) {
        outcome.copied += 1;
    } else {
        outcome.skipped += 1;
    }
}

fn flistxattr(fd: linux.fd_t, list: ?[*]u8, size: usize) usize {
    return linux.syscall3(
        .flistxattr,
        @as(usize, @bitCast(@as(isize, fd))),
        if (list) |ptr| @intFromPtr(ptr) else 0,
        size,
    );
}

fn fgetxattr(fd: linux.fd_t, name: [*:0]const u8, value: ?[*]u8, size: usize) usize {
    return linux.syscall4(
        .fgetxattr,
        @as(usize, @bitCast(@as(isize, fd))),
        @intFromPtr(name),
        if (value) |ptr| @intFromPtr(ptr) else 0,
        size,
    );
}

fn fsetxattr(
    fd: linux.fd_t,
    name: [*:0]const u8,
    value: ?[*]const u8,
    size: usize,
) bool {
    const rc = linux.syscall5(
        .fsetxattr,
        @as(usize, @bitCast(@as(isize, fd))),
        @intFromPtr(name),
        if (value) |ptr| @intFromPtr(ptr) else 0,
        size,
        0,
    );
    return linux.errno(rc) == .SUCCESS;
}

fn llistxattr(path: [*:0]const u8, list: ?[*]u8, size: usize) usize {
    return linux.syscall3(
        .llistxattr,
        @intFromPtr(path),
        if (list) |ptr| @intFromPtr(ptr) else 0,
        size,
    );
}

fn lgetxattr(path: [*:0]const u8, name: [*:0]const u8, value: ?[*]u8, size: usize) usize {
    return linux.syscall4(
        .lgetxattr,
        @intFromPtr(path),
        @intFromPtr(name),
        if (value) |ptr| @intFromPtr(ptr) else 0,
        size,
    );
}

fn lsetxattr(
    path: [*:0]const u8,
    name: [*:0]const u8,
    value: ?[*]const u8,
    size: usize,
) bool {
    const rc = linux.syscall5(
        .lsetxattr,
        @intFromPtr(path),
        @intFromPtr(name),
        if (value) |ptr| @intFromPtr(ptr) else 0,
        size,
        0,
    );
    return linux.errno(rc) == .SUCCESS;
}
