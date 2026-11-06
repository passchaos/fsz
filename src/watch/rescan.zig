//! Snapshot-diff rescan shared by the native watcher backends.
//!
//! Kernel event queues are lossy: when a queue overflows or the process is
//! descheduled for a long time, events can be missed. `rescan` walks the
//! watched tree and synthesizes created/deleted events for paths that differ
//! from the last known snapshot. It is a bounded recovery aid, not a journal;
//! modifications are not synthesized and renames appear as delete + create.
//!
//! The backend type must expose:
//!   allocator, io, root_abs, file_filter, recursive, snapshot,
//!   rescan_max_entries, queue, addWatchTree(), removeWatchTree()

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const walk = @import("../walk.zig");
const path = @import("../path.zig");

pub fn rescan(self: anytype) !void {
    var new_map: std.StringHashMap(Io.File.Kind) = .init(self.allocator);
    var keep_new = true;
    defer if (keep_new) freeMap(self.allocator, &new_map);

    var entries_opt: ?[]walk.Entry = null;
    defer if (entries_opt) |entries| walk.free(self.allocator, entries);

    const dir = Io.Dir.cwd().openDir(self.io, self.root_abs, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => {
            self.queue.notifyOverflow();
            return;
        },
    };
    if (dir) |d| {
        defer d.close(self.io);
        entries_opt = walk.collect(self.allocator, d, self.io, .{
            .max_depth = if (self.recursive) null else 1,
            .follow_symlinks = false,
            .include_dirs = true,
            .include_files = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                self.queue.notifyOverflow();
                return;
            },
        };
    }
    const entries: []const walk.Entry = if (entries_opt) |e| e else &.{};

    // `+ 1` accounts for the root entry.
    if (entries.len >= self.rescan_max_entries) {
        self.queue.notifyOverflow();
        return;
    }

    if (dir != null) {
        try putOwned(self.allocator, &new_map, "", .directory);
    }
    for (entries) |entry| {
        if (!accepted(self, entry.path)) continue;
        try putOwned(self.allocator, &new_map, entry.path, entry.kind);
    }

    var created: std.ArrayList([]const u8) = .empty;
    defer created.deinit(self.allocator);
    var deleted: std.ArrayList([]const u8) = .empty;
    defer deleted.deinit(self.allocator);

    var old_it = self.snapshot.keyIterator();
    while (old_it.next()) |key| {
        if (!new_map.contains(key.*)) try deleted.append(self.allocator, key.*);
    }
    var new_it = new_map.keyIterator();
    while (new_it.next()) |key| {
        if (!self.snapshot.contains(key.*)) try created.append(self.allocator, key.*);
    }

    std.mem.sort([]const u8, deleted.items, {}, lessThanStr);
    std.mem.sort([]const u8, created.items, {}, lessThanStr);

    for (deleted.items) |rel| {
        self.removeWatchTree(rel) catch {};
        try self.queue.push(.deleted, try self.allocator.dupe(u8, rel), null);
    }
    for (created.items) |rel| {
        try self.queue.push(.created, try self.allocator.dupe(u8, rel), null);
    }

    // Rebuild watches for the current tree. Existing watches are updated in
    // place; watches for removed directories are deleted above.
    if (dir != null) {
        self.addWatchTree(self.root_abs, "", false, 0) catch {};
    }

    self.clearSnapshot();
    self.snapshot.deinit();
    self.snapshot = new_map;
    keep_new = false;
}

fn accepted(self: anytype, rel: []const u8) bool {
    if (self.file_filter) |filter| return std.mem.eql(u8, rel, filter);
    return true;
}

fn putOwned(
    allocator: Allocator,
    map: *std.StringHashMap(Io.File.Kind),
    rel: []const u8,
    kind: Io.File.Kind,
) !void {
    const key = try allocator.dupe(u8, rel);
    errdefer allocator.free(key);
    try map.put(key, kind);
}

fn freeMap(allocator: Allocator, map: *std.StringHashMap(Io.File.Kind)) void {
    var it = map.keyIterator();
    while (it.next()) |key| allocator.free(key.*);
    map.deinit();
}

fn lessThanStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}
