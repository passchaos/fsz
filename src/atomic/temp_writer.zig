//! Shared temporary-file creation for atomic writes.
//!
//! The temporary name is written into a caller-provided buffer so callers that
//! only need it for the duration of a rename avoid an extra allocation.

const std = @import("std");
const Io = std.Io;
const durable = @import("../durable.zig");

/// Creates `.<base>.fsz-tmp-<hex>` in `parent`, writes `bytes`, optionally
/// syncs it, and returns the name as a slice into `name_buf`.
///
/// The file is removed if writing or syncing fails. Name collisions are
/// retried a bounded number of times.
pub fn create(
    parent: Io.Dir,
    io: Io,
    base: []const u8,
    bytes: []const u8,
    sync_data: bool,
    permissions: Io.File.Permissions,
    name_buf: []u8,
) ![]const u8 {
    var attempt: usize = 0;
    while (attempt < 32) : (attempt += 1) {
        var random_bytes: [8]u8 = undefined;
        io.random(&random_bytes);
        const random_value = std.mem.readInt(u64, &random_bytes, .little);
        const temp_name = std.fmt.bufPrint(name_buf, ".{s}.fsz-tmp-{x}", .{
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
        if (sync_data) try durable.syncFileData(file, io);
        complete = true;
        return temp_name;
    }
    return error.PathAlreadyExists;
}
