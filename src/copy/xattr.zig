//! Extended-attribute copying for Linux.
//!
//! Zig 0.16 does not expose xattr wrappers in `std`, so the raw Linux
//! `listxattr`/`getxattr`/`setxattr` syscalls are declared here. Copying is
//! best-effort: unsupported filesystems, permission failures, and races count
//! as skipped attributes instead of failing the whole copy.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;

pub const Outcome = struct {
    /// Attributes successfully set on the destination.
    copied: usize = 0,
    /// Attributes or whole-file operations that could not be copied.
    skipped: usize = 0,
};

/// Copies every extended attribute from `src_name` to `dst_name`.
///
/// Returns a skipped count of one when the platform does not support xattrs or
/// when the attribute list cannot be read. Individual attribute failures also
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

    const src_z = src_dir.realPathFileAlloc(io, src_name, allocator) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            outcome.skipped = 1;
            return outcome;
        },
    };
    defer allocator.free(src_z);

    const dst_z = dst_dir.realPathFileAlloc(io, dst_name, allocator) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            outcome.skipped = 1;
            return outcome;
        },
    };
    defer allocator.free(dst_z);

    try copyBetween(allocator, src_z, dst_z, &outcome);
    return outcome;
}

fn copyBetween(
    allocator: Allocator,
    src: [:0]const u8,
    dst: [:0]const u8,
    outcome: *Outcome,
) !void {
    const list_size = listxattr(src.ptr, null, 0);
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

    const listed = listxattr(src.ptr, list.ptr, list.len);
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
        try copyOne(allocator, src, dst, name, outcome);
    }
}

fn copyOne(
    allocator: Allocator,
    src: [:0]const u8,
    dst: [:0]const u8,
    name: []const u8,
    outcome: *Outcome,
) !void {
    const name_z: [*:0]const u8 = @ptrCast(name.ptr);

    const value_size = getxattr(src.ptr, name_z, null, 0);
    switch (linux.errno(value_size)) {
        .SUCCESS => {},
        else => {
            outcome.skipped += 1;
            return;
        },
    }

    if (value_size == 0) {
        if (setxattr(dst.ptr, name_z, null, 0)) {
            outcome.copied += 1;
        } else {
            outcome.skipped += 1;
        }
        return;
    }

    const value = try allocator.alloc(u8, value_size);
    defer allocator.free(value);

    const got = getxattr(src.ptr, name_z, value.ptr, value.len);
    switch (linux.errno(got)) {
        .SUCCESS => {},
        else => {
            outcome.skipped += 1;
            return;
        },
    }

    if (setxattr(dst.ptr, name_z, value.ptr, @min(got, value.len))) {
        outcome.copied += 1;
    } else {
        outcome.skipped += 1;
    }
}

fn listxattr(path: [*:0]const u8, list: ?[*]u8, size: usize) usize {
    return linux.syscall3(
        .listxattr,
        @intFromPtr(path),
        if (list) |ptr| @intFromPtr(ptr) else 0,
        size,
    );
}

fn getxattr(path: [*:0]const u8, name: [*:0]const u8, value: ?[*]u8, size: usize) usize {
    return linux.syscall4(
        .getxattr,
        @intFromPtr(path),
        @intFromPtr(name),
        if (value) |ptr| @intFromPtr(ptr) else 0,
        size,
    );
}

fn setxattr(
    path: [*:0]const u8,
    name: [*:0]const u8,
    value: ?[*]const u8,
    size: usize,
) bool {
    const rc = linux.syscall5(
        .setxattr,
        @intFromPtr(path),
        @intFromPtr(name),
        if (value) |ptr| @intFromPtr(ptr) else 0,
        size,
        0,
    );
    return linux.errno(rc) == .SUCCESS;
}
