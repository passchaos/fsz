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
const mapping = @import("mapping.zig");
const walk = @import("../walk.zig");

pub fn rescan(self: anytype) !void {
    var it_opt: ?walk.UnsortedIterator = null;
    defer if (it_opt) |*it| it.deinit();

    if (Io.Dir.cwd().openDir(self.io, self.root_abs, .{ .iterate = true })) |dir| {
        defer dir.close(self.io);
        it_opt = walk.iterateUnsorted(self.allocator, dir, self.io, .{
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
    } else |err| switch (err) {
        error.FileNotFound, error.NotDir => {},
        else => {
            self.queue.notifyOverflow();
            return;
        },
    }

    var new_map: std.StringHashMap(Io.File.Kind) = .init(self.allocator);
    var committed = false;
    defer if (!committed) new_map.deinit();

    // New paths transferred into `new_map`; tracked so an aborted rescan can
    // free them without touching keys borrowed from the previous snapshot.
    var new_keys: std.ArrayList([]const u8) = .empty;
    defer {
        if (!committed) {
            for (new_keys.items) |key| self.allocator.free(key);
        }
        new_keys.deinit(self.allocator);
    }

    var created: std.ArrayList([]const u8) = .empty;
    defer created.deinit(self.allocator);
    var deleted: std.ArrayList([]const u8) = .empty;
    defer deleted.deinit(self.allocator);

    var entry_count: usize = 0;
    if (it_opt) |*it| {
        while (true) {
            const maybe_entry = it.nextBorrowed() catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    self.queue.notifyOverflow();
                    return;
                },
            };
            const entry = maybe_entry orelse break;

            entry_count += 1;
            // `+ 1` accounts for the root entry.
            if (entry_count >= self.rescan_max_entries) {
                self.queue.notifyOverflow();
                return;
            }
            if (!accepted(self, entry.path, entry.kind)) continue;

            if (self.snapshot.getEntry(entry.path)) |old_entry| {
                // Reuse the old key instead of allocating a duplicate.
                const old_key = old_entry.key_ptr.*;
                const gop = new_map.getOrPut(old_key) catch |err| return err;
                if (!gop.found_existing) gop.value_ptr.* = entry.kind;
            } else {
                const owned = try self.allocator.dupe(u8, entry.path);
                const gop = new_map.getOrPut(owned) catch |err| {
                    self.allocator.free(owned);
                    return err;
                };
                if (gop.found_existing) {
                    self.allocator.free(owned);
                } else {
                    gop.value_ptr.* = entry.kind;
                    new_keys.append(self.allocator, owned) catch |err| {
                        _ = new_map.remove(owned);
                        self.allocator.free(owned);
                        return err;
                    };
                    try created.append(self.allocator, owned);
                }
            }
        }
    }

    if (it_opt != null) {
        if (self.snapshot.getEntry("")) |old_root| {
            const old_key = old_root.key_ptr.*;
            const gop = try new_map.getOrPut(old_key);
            if (!gop.found_existing) gop.value_ptr.* = .directory;
        } else {
            const key = try self.allocator.dupe(u8, "");
            const gop = new_map.getOrPut(key) catch |err| {
                self.allocator.free(key);
                return err;
            };
            if (gop.found_existing) {
                self.allocator.free(key);
            } else {
                gop.value_ptr.* = .directory;
                new_keys.append(self.allocator, key) catch |err| {
                    _ = new_map.remove(key);
                    self.allocator.free(key);
                    return err;
                };
            }
        }
    }

    var old_it = self.snapshot.keyIterator();
    while (old_it.next()) |key| {
        if (!new_map.contains(key.*)) try deleted.append(self.allocator, key.*);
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

    // Keys reused by `new_map` are now owned by it; free only the paths that
    // disappeared from the tree.
    var old_key_it = self.snapshot.keyIterator();
    while (old_key_it.next()) |key| {
        if (!new_map.contains(key.*)) self.allocator.free(key.*);
    }
    self.snapshot.deinit();
    self.snapshot = new_map;
    committed = true;

    // Rebuild watches for the current tree. Existing watches are updated in
    // place; watches for removed directories are deleted above.
    if (it_opt != null) {
        self.addWatchTree(self.root_abs, "", false, 0) catch {};
    }
}

fn accepted(self: anytype, rel: []const u8, kind: Io.File.Kind) bool {
    if (kind == .directory) {
        if (self.file_filter) |filter| return std.mem.eql(u8, rel, filter);
        return true;
    }
    return mapping.fileMatches(self.file_filter, self.extensions, rel);
}

fn lessThanStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}
