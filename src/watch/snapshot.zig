//! Shared snapshot-map helpers for the native watcher backends.
//!
//! Snapshots map relative paths to `Io.File.Kind`. Keys are owned by the map;
//! these helpers centralize the ownership and prefix-removal rules so the
//! inotify, kqueue, and Windows backends stay consistent.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const path = @import("../path.zig");

pub fn put(
    map: *std.StringHashMap(Io.File.Kind),
    allocator: Allocator,
    rel: []const u8,
    kind: Io.File.Kind,
) !void {
    if (map.getPtr(rel)) |slot| {
        slot.* = kind;
        return;
    }
    const key = try allocator.dupe(u8, rel);
    errdefer allocator.free(key);
    try map.put(key, kind);
}

/// Removes `rel` and every path beneath it. An empty prefix clears the map.
pub fn removeTree(
    map: *std.StringHashMap(Io.File.Kind),
    allocator: Allocator,
    rel: []const u8,
) void {
    if (rel.len == 0) {
        clear(map, allocator);
        return;
    }

    var stale: std.ArrayList([]const u8) = .empty;
    defer stale.deinit(allocator);

    var it = map.keyIterator();
    while (it.next()) |key| {
        if (isUnder(key.*, rel)) stale.append(allocator, key.*) catch return;
    }
    for (stale.items) |key| {
        if (map.fetchRemove(key)) |kv| allocator.free(kv.key);
    }
}

/// Frees every key and keeps the map's allocation for reuse.
pub fn clear(map: *std.StringHashMap(Io.File.Kind), allocator: Allocator) void {
    var it = map.keyIterator();
    while (it.next()) |key| allocator.free(key.*);
    map.clearRetainingCapacity();
}

pub fn isUnder(rel: []const u8, prefix: []const u8) bool {
    if (prefix.len == 0) return true;
    if (std.mem.eql(u8, rel, prefix)) return true;
    return rel.len > prefix.len and
        std.mem.startsWith(u8, rel, prefix) and
        rel[prefix.len] == path.sep;
}
