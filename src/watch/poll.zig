//! Polling watcher fallback.
//!
//! Scans a directory tree (or a single file's parent) on an interval and
//! derives created/modified/deleted/renamed events from mtime, size, kind,
//! and inode changes. Renames are paired by inode when available.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const event = @import("event.zig");
const mapping = @import("mapping.zig");
const walk = @import("../walk.zig");
const path = @import("../path.zig");

pub const Config = struct {
    recursive: bool = true,
    follow_symlinks: bool = false,
    max_queue: usize = 1024,
    coalesce: bool = true,
    poll_interval_ns: u64 = 50 * std.time.ns_per_ms,
    rescan_max_entries: usize = 65536,
    /// Only snapshot and deliver file events whose path ends with one of these
    /// suffixes. Directories are always included. The slice is borrowed.
    extensions: []const []const u8 = &.{},
};

const ScanMode = enum { normal, rescan };

const State = struct {
    kind: Io.File.Kind,
    size: u64,
    mtime: i96,
    inode: u64,
};

pub const Poll = struct {
    allocator: Allocator,
    io: Io,
    /// Absolute directory to scan. For file watches this is the parent.
    root_abs: []u8,
    /// Basename filter when watching a single file.
    file_filter: ?[]u8,
    recursive: bool,
    follow_symlinks: bool,
    extensions: []const []const u8,
    interval_ns: i96,
    queue: event.Queue,
    snapshot: std.StringHashMap(State),
    last_scan_ns: i96,
    rescan_max_entries: usize,

    pub fn init(allocator: Allocator, io: Io, path_str: []const u8, config: Config) !Poll {
        const cwd = Io.Dir.cwd();
        const abs_z = try cwd.realPathFileAlloc(io, path_str, allocator);
        defer allocator.free(abs_z);
        const st = try cwd.statFile(io, path_str, .{});

        const is_dir = st.kind == .directory;
        const setup = blk: {
            const root_abs = if (is_dir)
                try allocator.dupe(u8, abs_z)
            else
                try allocator.dupe(u8, path.dirname(abs_z));
            errdefer allocator.free(root_abs);

            const file_filter: ?[]u8 = if (is_dir)
                null
            else
                try allocator.dupe(u8, path.basename(abs_z));
            errdefer if (file_filter) |f| allocator.free(f);
            break :blk .{ .root_abs = root_abs, .file_filter = file_filter };
        };

        var self: Poll = .{
            .allocator = allocator,
            .io = io,
            .root_abs = setup.root_abs,
            .file_filter = setup.file_filter,
            .recursive = config.recursive and is_dir,
            .follow_symlinks = config.follow_symlinks,
            .extensions = config.extensions,
            .interval_ns = @intCast(@max(config.poll_interval_ns, std.time.ns_per_ms)),
            .queue = event.Queue.init(allocator, config.max_queue, config.coalesce),
            .snapshot = .init(allocator),
            .last_scan_ns = nowNs(io),
            .rescan_max_entries = @max(config.rescan_max_entries, 1),
        };
        errdefer self.deinit();

        try self.scan(.normal);
        self.last_scan_ns = nowNs(io);
        return self;
    }

    pub fn deinit(self: *Poll) void {
        self.queue.deinit();
        freeMap(self.allocator, &self.snapshot);
        self.allocator.free(self.root_abs);
        if (self.file_filter) |f| self.allocator.free(f);
        self.* = undefined;
    }

    pub fn next(self: *Poll, timeout_ns: u64) !?event.Event {
        if (self.queue.pop()) |ev| return ev;

        const start = nowNs(self.io);
        const deadline: ?i96 = if (timeout_ns == std.math.maxInt(u64))
            null
        else
            start + @as(i96, @intCast(timeout_ns));

        while (true) {
            const now = nowNs(self.io);
            if (now - self.last_scan_ns >= self.interval_ns) {
                self.scan(.normal) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => self.queue.notifyOverflow(),
                };
                self.last_scan_ns = nowNs(self.io);
                if (self.queue.pop()) |ev| return ev;
            }

            const after = nowNs(self.io);
            var wait_ns: i96 = self.interval_ns - (after - self.last_scan_ns);
            if (deadline) |d| {
                if (after >= d) return null;
                if (d - after < wait_ns) wait_ns = d - after;
            }
            if (wait_ns <= 0) continue;
            try Io.sleep(self.io, .{ .nanoseconds = wait_ns }, .awake);
        }
    }

    /// Forces an immediate snapshot diff and enqueues synthetic created and
    /// deleted events. Unlike the periodic scan, modifications and renames are
    /// not reported; a rename appears as delete + create. This is a bounded
    /// recovery aid, not a journal.
    pub fn rescan(self: *Poll) !void {
        self.scan(.rescan) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => self.queue.notifyOverflow(),
        };
        self.last_scan_ns = nowNs(self.io);
    }

    fn scan(self: *Poll, mode: ScanMode) !void {
        var it_opt: ?walk.UnsortedIterator = null;
        defer if (it_opt) |*it| it.deinit();

        if (Io.Dir.cwd().openDir(self.io, self.root_abs, .{ .iterate = true })) |dir| {
            defer dir.close(self.io);
            it_opt = try walk.iterateUnsorted(self.allocator, dir, self.io, .{
                .max_depth = if (self.recursive) null else 1,
                .follow_symlinks = self.follow_symlinks,
                .include_dirs = true,
                .include_files = true,
            });
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        var new_map: std.StringHashMap(State) = .init(self.allocator);
        var committed = false;
        defer if (!committed) new_map.deinit();

        // New paths transferred into `new_map`; tracked so an aborted scan
        // (for example a rescan over the entry limit) can free them without
        // touching keys borrowed from the previous snapshot.
        var new_keys: std.ArrayList([]const u8) = .empty;
        defer {
            if (!committed) {
                for (new_keys.items) |key| self.allocator.free(key);
            }
            new_keys.deinit(self.allocator);
        }

        var deleted: std.ArrayList([]const u8) = .empty;
        defer deleted.deinit(self.allocator);
        var created: std.ArrayList([]const u8) = .empty;
        defer created.deinit(self.allocator);
        var modified: std.ArrayList([]const u8) = .empty;
        defer modified.deinit(self.allocator);

        var entry_count: usize = 0;
        if (it_opt) |*it| {
            while (try it.nextBorrowed()) |entry| {
                entry_count += 1;
                if (mode == .rescan and entry_count > self.rescan_max_entries) {
                    self.queue.notifyOverflow();
                    return;
                }
                if (!self.accepted(entry.path, entry.kind)) continue;

                const state: State = .{
                    .kind = entry.kind,
                    .size = entry.size,
                    .mtime = entry.mtime,
                    .inode = entry.inode,
                };

                if (self.snapshot.getEntry(entry.path)) |old_entry| {
                    // Reuse the old key instead of allocating a duplicate.
                    const old_key = old_entry.key_ptr.*;
                    const old_state = old_entry.value_ptr.*;
                    const gop = new_map.getOrPut(old_key) catch |err| return err;
                    if (!gop.found_existing) gop.value_ptr.* = state;
                    if (mode == .normal and stateChanged(old_state, state)) {
                        try modified.append(self.allocator, old_key);
                    }
                } else {
                    const owned = try self.allocator.dupe(u8, entry.path);
                    const gop = new_map.getOrPut(owned) catch |err| {
                        self.allocator.free(owned);
                        return err;
                    };
                    if (gop.found_existing) {
                        self.allocator.free(owned);
                    } else {
                        gop.value_ptr.* = state;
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

        var old_it = self.snapshot.keyIterator();
        while (old_it.next()) |key| {
            if (!new_map.contains(key.*)) try deleted.append(self.allocator, key.*);
        }

        std.mem.sort([]const u8, deleted.items, {}, lessThanStr);
        std.mem.sort([]const u8, created.items, {}, lessThanStr);
        std.mem.sort([]const u8, modified.items, {}, lessThanStr);

        if (mode == .normal) {
            // Pair delete+create with the same inode as a rename.
            var by_inode: std.AutoHashMap(u64, []const u8) = .init(self.allocator);
            defer by_inode.deinit();
            for (created.items) |p| {
                const st = new_map.get(p).?;
                if (st.inode != 0) try by_inode.put(st.inode, p);
            }
            var paired: std.StringHashMap(void) = .init(self.allocator);
            defer paired.deinit();

            for (deleted.items) |old_path| {
                const old_state = self.snapshot.get(old_path).?;
                if (old_state.inode != 0) {
                    if (by_inode.get(old_state.inode)) |new_path| {
                        if (!paired.contains(new_path)) {
                            try paired.put(new_path, {});
                            const new_copy = try self.allocator.dupe(u8, new_path);
                            const old_copy = self.allocator.dupe(u8, old_path) catch |err| {
                                self.allocator.free(new_copy);
                                return err;
                            };
                            try self.queue.push(.renamed, new_copy, old_copy);
                            continue;
                        }
                    }
                }
                try self.queue.push(.deleted, try self.allocator.dupe(u8, old_path), null);
            }
            for (created.items) |p| {
                if (paired.contains(p)) continue;
                try self.queue.push(.created, try self.allocator.dupe(u8, p), null);
            }
            for (modified.items) |p| {
                try self.queue.push(.modified, try self.allocator.dupe(u8, p), null);
            }
        } else {
            for (deleted.items) |old_path| {
                try self.queue.push(.deleted, try self.allocator.dupe(u8, old_path), null);
            }
            for (created.items) |p| {
                try self.queue.push(.created, try self.allocator.dupe(u8, p), null);
            }
        }

        // Keys reused by `new_map` are now owned by it; free only the paths
        // that disappeared from the tree.
        var old_key_it = self.snapshot.keyIterator();
        while (old_key_it.next()) |key| {
            if (!new_map.contains(key.*)) self.allocator.free(key.*);
        }
        self.snapshot.deinit();
        self.snapshot = new_map;
        committed = true;
    }

    fn accepted(self: *const Poll, rel: []const u8, kind: Io.File.Kind) bool {
        if (kind == .directory) {
            if (self.file_filter) |filter| return std.mem.eql(u8, rel, filter);
            return true;
        }
        return mapping.fileMatches(self.file_filter, self.extensions, rel);
    }
};

fn freeMap(allocator: Allocator, map: *std.StringHashMap(State)) void {
    var it = map.keyIterator();
    while (it.next()) |key| allocator.free(key.*);
    map.deinit();
}

fn stateChanged(old: State, new: State) bool {
    return old.kind != new.kind or old.size != new.size or old.mtime != new.mtime;
}

fn lessThanStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn nowNs(io: Io) i96 {
    return Io.Timestamp.now(io, .awake).nanoseconds;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const watch = @import("../watch.zig");

fn expectEvent(
    w: *watch.Watcher,
    kind: event.Kind,
    path_wanted: []const u8,
    timeout_ns: u64,
) !void {
    const deadline = nowNs(testing.io) + @as(i96, @intCast(timeout_ns));
    while (nowNs(testing.io) < deadline) {
        if (try w.next(timeout_ns)) |ev| {
            var e = ev;
            defer e.deinit(testing.allocator);
            if (e.kind == kind and std.mem.eql(u8, e.path, path_wanted)) return;
        } else return error.TestUnexpectedResult;
    }
    return error.TestUnexpectedResult;
}

fn openWatcher(tmp: *testing.TmpDir) !watch.Watcher {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    return watch.Watcher.init(testing.allocator, testing.io, buf[0..n], .{
        .backend = .poll,
        .poll_interval_ns = 10 * std.time.ns_per_ms,
    });
}

fn pollInitWithAllocator(allocator: Allocator, path_str: []const u8, io: Io) !void {
    var p = try Poll.init(allocator, io, path_str, .{});
    p.deinit();
}

test "poll init survives allocation failure" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "x" });

    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    try testing.checkAllAllocationFailures(
        testing.allocator,
        pollInitWithAllocator,
        .{ buf[0..n], io },
    );
}

test "poll create modify delete" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var w = try openWatcher(&tmp);
    defer w.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    try expectEvent(&w, .created, "a.txt", 5 * std.time.ns_per_s);

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "longer-content" });
    try expectEvent(&w, .modified, "a.txt", 5 * std.time.ns_per_s);

    try tmp.dir.deleteFile(io, "a.txt");
    try expectEvent(&w, .deleted, "a.txt", 5 * std.time.ns_per_s);
}

test "poll rename by inode" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var w = try openWatcher(&tmp);
    defer w.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "old.txt", .data = "x" });
    try expectEvent(&w, .created, "old.txt", 5 * std.time.ns_per_s);

    try tmp.dir.rename("old.txt", tmp.dir, "new.txt", io);

    const deadline = nowNs(io) + 5 * std.time.ns_per_s;
    var found = false;
    while (nowNs(io) < deadline) {
        if (try w.next(5 * std.time.ns_per_s)) |ev| {
            var e = ev;
            defer e.deinit(testing.allocator);
            if (e.kind == .renamed) {
                try testing.expectEqualStrings("new.txt", e.path);
                try testing.expectEqualStrings("old.txt", e.old_path.?);
                found = true;
                break;
            }
        } else break;
    }
    try testing.expect(found);
}

test "poll recursive" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var w = try openWatcher(&tmp);
    defer w.deinit();

    try tmp.dir.createDirPath(io, "sub/deep");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/deep/a.txt", .data = "x" });
    try expectEvent(&w, .created, "sub/deep/a.txt", 5 * std.time.ns_per_s);
}
