//! macOS/BSD kqueue watcher backend.
//!
//! Each watched directory and regular file gets an `EVFILT_VNODE` kevent on
//! its own descriptor. Directory changes (`NOTE_WRITE`/`NOTE_EXTEND`/`NOTE_LINK`)
//! trigger a one-level re-scan that adds/removes watches and emits
//! created/deleted events. File changes (`NOTE_WRITE`/`NOTE_EXTEND`/`NOTE_ATTRIB`)
//! become `modified`. kqueue has no rename cookie, so a rename is reported as
//! delete + create.
//!
//! Runtime status: this host is Linux, so this backend is compile-verified for
//! macOS/BSD only. It has not been exercised at runtime here.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const event = @import("event.zig");
const mapping = @import("mapping.zig");
const path = @import("../path.zig");
const rescan_impl = @import("rescan.zig");
const snapshot_mod = @import("snapshot.zig");
const types = @import("../walk/types.zig");
const sys = @import("kqueue_sys.zig");

pub const supported = switch (builtin.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};

comptime {
    if (!supported) @compileError("src/watch/kqueue.zig is only for macOS/BSD targets");
}

pub const Config = struct {
    recursive: bool = true,
    max_queue: usize = 1024,
    coalesce: bool = true,
    rescan_max_entries: usize = 65536,
    /// Open per-file `EVFILT_VNODE` watches. Directory watches alone cannot
    /// observe file content changes, so this is required for modified events.
    /// Callers that only need created/deleted/renamed events can disable it to
    /// avoid one fd per file.
    watch_files: bool = true,
    /// Only watch files whose path ends with one of these suffixes. An empty
    /// slice watches every file. The slice is borrowed.
    extensions: []const []const u8 = &.{},
};

const max_watch_depth: usize = 256;

const WatchHandle = union(enum) {
    dir: Io.Dir,
    file: Io.File,

    fn fd(self: WatchHandle) i32 {
        return switch (self) {
            .dir => |d| d.handle,
            .file => |f| f.handle,
        };
    }

    fn close(self: WatchHandle, io: Io) void {
        switch (self) {
            .dir => |d| d.close(io),
            .file => |f| f.close(io),
        }
    }
};

const Watch = struct {
    /// Owned path relative to `root_abs`.
    rel: []u8,
    kind: Io.File.Kind,
    handle: WatchHandle,
};

pub const Kqueue = struct {
    allocator: Allocator,
    io: Io,
    kq_fd: i32,
    /// Absolute directory being watched. For file watches this is the parent.
    root_abs: []u8,
    /// Basename filter when the path passed to `init` was a file.
    file_filter: ?[]u8,
    recursive: bool,
    watch_files: bool,
    extensions: []const []const u8,
    queue: event.Queue,
    /// fd -> watch. Every watched directory and file owns one descriptor.
    watches: std.AutoHashMap(i32, Watch),
    /// Relative path -> fd, used to avoid duplicate watches during re-scans.
    by_path: std.StringHashMap(i32),
    /// Last known relative paths and kinds, used by `rescan`.
    snapshot: std.StringHashMap(Io.File.Kind),
    rescan_max_entries: usize,

    pub fn init(
        allocator: Allocator,
        io: Io,
        path_str: []const u8,
        config: Config,
    ) !Kqueue {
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

            const rc = sys.openQueue() catch |err| switch (err) {
                error.SystemFdQuotaExceeded, error.SystemResources => return err,
                else => return error.Unsupported,
            };
            break :blk .{
                .root_abs = root_abs,
                .file_filter = file_filter,
                .kq_fd = rc,
            };
        };

        var self: Kqueue = .{
            .allocator = allocator,
            .io = io,
            .kq_fd = setup.kq_fd,
            .root_abs = setup.root_abs,
            .file_filter = setup.file_filter,
            .recursive = config.recursive and is_dir,
            .watch_files = config.watch_files,
            .extensions = config.extensions,
            .queue = event.Queue.init(allocator, config.max_queue, config.coalesce),
            .watches = .init(allocator),
            .by_path = .init(allocator),
            .snapshot = .init(allocator),
            .rescan_max_entries = @max(config.rescan_max_entries, 1),
        };
        errdefer self.deinit();

        try self.putSnapshot("", .directory);
        try self.addWatchTree(self.root_abs, "", false, 0);
        return self;
    }

    pub fn deinit(self: *Kqueue) void {
        var it = self.watches.valueIterator();
        while (it.next()) |watch| watch.handle.close(self.io);
        self.watches.deinit();

        var path_it = self.by_path.keyIterator();
        while (path_it.next()) |key| self.allocator.free(key.*);
        self.by_path.deinit();

        self.clearSnapshot();
        self.snapshot.deinit();
        self.queue.deinit();
        _ = std.posix.system.close(self.kq_fd);
        self.allocator.free(self.root_abs);
        if (self.file_filter) |f| self.allocator.free(f);
        self.* = undefined;
    }

    /// Re-scans the watched tree and enqueues synthetic created/deleted events.
    /// This is a bounded recovery aid, not a journal.
    pub fn rescan(self: *Kqueue) !void {
        return rescan_impl.rescan(self);
    }

    /// Waits up to `timeout_ns` for an event. `std.math.maxInt(u64)` waits
    /// indefinitely.
    pub fn next(self: *Kqueue, timeout_ns: u64) !?event.Event {
        if (self.queue.pop()) |ev| return ev;

        const start = nowNs(self.io);
        const deadline: ?i96 = if (timeout_ns == std.math.maxInt(u64))
            null
        else
            start + @as(i96, @intCast(timeout_ns));

        while (true) {
            if (self.queue.pop()) |ev| return ev;

            const now = nowNs(self.io);
            var wait_ns: i96 = std.math.maxInt(i96);
            if (deadline) |d| {
                if (now >= d) return null;
                wait_ns = d - now;
            }

            var timeout_ts: std.posix.timespec = undefined;
            var timeout_ptr: ?*const std.posix.timespec = null;
            if (wait_ns != std.math.maxInt(i96)) {
                const sec: u64 = @intCast(@divTrunc(wait_ns, std.time.ns_per_s));
                const nsec: u64 = @intCast(@mod(wait_ns, std.time.ns_per_s));
                timeout_ts = .{
                    .sec = @intCast(sec),
                    .nsec = @intCast(nsec),
                };
                timeout_ptr = &timeout_ts;
            }

            var events: [64]std.posix.Kevent = undefined;
            const n = sys.kevent(self.kq_fd, &.{}, &events, timeout_ptr) catch |err| switch (err) {
                error.Interrupted => continue,
                else => return err,
            };
            if (n == 0) {
                if (deadline) |d| {
                    if (nowNs(self.io) >= d) return null;
                }
                continue;
            }
            for (events[0..n]) |ev| try self.processEvent(&ev);
        }
    }

    fn processEvent(self: *Kqueue, ev: *const std.posix.Kevent) !void {
        if (ev.filter != mapping.vnode.filter) return;
        const watch = self.watches.get(@intCast(ev.ident)) orelse return;
        const kind = watch.kind;
        // `removeWatchTree` frees the watch's path, so work from an owned copy.
        const rel = try self.allocator.dupe(u8, watch.rel);
        defer self.allocator.free(rel);
        const fflags: u32 = ev.fflags;

        switch (mapping.vnode.action(fflags, kind == .directory)) {
            .none => return,
            .deleted => {
                if (rel.len == 0) {
                    self.removeWatchTree("") catch {};
                    self.clearSnapshot();
                    try self.queue.push(.deleted, try self.allocator.dupe(u8, ""), null);
                    return;
                }

                if (kind != .directory) {
                    // Atomic replacement (write temp + rename over the target)
                    // makes the old descriptor report a rename/delete even
                    // though the path still exists. Re-stat before deciding.
                    const abs = try types.joinRel(self.allocator, self.root_abs, rel);
                    defer self.allocator.free(abs);
                    const still_there = blk: {
                        _ = Io.Dir.cwd().statFile(self.io, abs, .{}) catch break :blk false;
                        break :blk true;
                    };
                    if (still_there) {
                        self.removeWatchTree(rel) catch {};
                        self.addWatch(abs, rel, .file) catch |err| switch (err) {
                            error.OutOfMemory => return err,
                            else => {},
                        };
                        try self.queue.push(.modified, try self.allocator.dupe(u8, rel), null);
                        return;
                    }
                }

                self.removeWatchTree(rel) catch {};
                if (kind == .directory) {
                    try self.emitDeletedTree(rel);
                } else {
                    self.removeSnapshotTree(rel);
                    try self.queue.push(.deleted, try self.allocator.dupe(u8, rel), null);
                }
            },
            .modified => {
                try self.queue.push(.modified, try self.allocator.dupe(u8, rel), null);
            },
            .rescan_dir => {
                try self.refreshDir(rel);
            },
            .metadata => {
                if (rel.len > 0) {
                    try self.queue.push(.modified, try self.allocator.dupe(u8, rel), null);
                }
            },
        }
    }

    /// Re-scans the direct children of `rel`, updates watches and the snapshot,
    /// and enqueues created/deleted events. Renames appear as delete + create.
    fn refreshDir(self: *Kqueue, rel: []const u8) !void {
        const abs = try types.joinRel(self.allocator, self.root_abs, rel);
        defer self.allocator.free(abs);

        var current: std.StringHashMap(Io.File.Kind) = .init(self.allocator);
        defer freeKindMap(self.allocator, &current);

        const dir = Io.Dir.cwd().openDir(self.io, abs, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => return,
            else => return err,
        };
        defer dir.close(self.io);

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (!self.nameAccepted(entry.name)) continue;
            if (entry.kind != .directory and !self.fileAccepted(entry.name)) continue;
            const child_rel = try types.joinRel(self.allocator, rel, entry.name);
            if (current.contains(child_rel)) {
                self.allocator.free(child_rel);
                continue;
            }
            current.put(child_rel, entry.kind) catch |err| {
                self.allocator.free(child_rel);
                return err;
            };
        }

        var created: std.ArrayList([]const u8) = .empty;
        defer created.deinit(self.allocator);
        var deleted: std.ArrayList([]const u8) = .empty;
        defer deleted.deinit(self.allocator);

        var new_it = current.iterator();
        while (new_it.next()) |kv| {
            const child = kv.key_ptr.*;
            const kind = kv.value_ptr.*;
            if (self.snapshot.get(child)) |old_kind| {
                if (old_kind != kind) {
                    try deleted.append(self.allocator, child);
                    try created.append(self.allocator, child);
                }
            } else {
                try created.append(self.allocator, child);
            }
        }

        var old_it = self.snapshot.keyIterator();
        while (old_it.next()) |key| {
            if (!isDirectChild(key.*, rel)) continue;
            if (!current.contains(key.*)) try deleted.append(self.allocator, key.*);
        }

        std.mem.sort([]const u8, deleted.items, {}, lessThanStr);
        std.mem.sort([]const u8, created.items, {}, lessThanStr);

        for (deleted.items) |child| {
            self.removeWatchTree(child) catch {};
            try self.emitDeletedTree(child);
        }
        for (created.items) |child| {
            const kind = current.get(child) orelse continue;
            try self.putSnapshot(child, kind);

            const child_abs = try types.joinRel(self.allocator, self.root_abs, child);
            defer self.allocator.free(child_abs);
            if (kind == .directory) {
                if (self.recursive) {
                    self.addWatchTree(child_abs, child, true, 0) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => {},
                    };
                }
            } else if (kind != .sym_link) {
                self.addWatch(child_abs, child, kind) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => {},
                };
            }
            try self.queue.push(.created, try self.allocator.dupe(u8, child), null);
        }
    }

    pub fn addWatchTree(
        self: *Kqueue,
        abs_dir: []const u8,
        rel_dir: []const u8,
        emit_existing: bool,
        depth: usize,
    ) !void {
        if (depth > max_watch_depth) return;
        try self.addWatch(abs_dir, rel_dir, .directory);

        const dir = Io.Dir.cwd().openDir(self.io, abs_dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => return,
            else => return err,
        };
        defer dir.close(self.io);

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (!self.nameAccepted(entry.name)) continue;

            const child_abs = try types.joinRel(self.allocator, abs_dir, entry.name);
            defer self.allocator.free(child_abs);
            const child_rel = try types.joinRel(self.allocator, rel_dir, entry.name);
            defer self.allocator.free(child_rel);

            // Keep the snapshot aligned with the delivered event set so
            // `rescan` does not report filtered-out paths as created/deleted.
            const deliver = entry.kind == .directory or self.fileAccepted(entry.name);
            if (deliver) {
                try self.putSnapshot(child_rel, entry.kind);
                if (emit_existing) {
                    try self.queue.push(.created, try self.allocator.dupe(u8, child_rel), null);
                }
            }

            if (entry.kind == .directory) {
                if (self.recursive) try self.addWatchTree(child_abs, child_rel, emit_existing, depth + 1);
            } else {
                try self.addWatch(child_abs, child_rel, entry.kind);
            }
        }
    }

    pub fn removeWatchTree(self: *Kqueue, rel_prefix: []const u8) !void {
        var to_remove: std.ArrayList(i32) = .empty;
        defer to_remove.deinit(self.allocator);

        var it = self.watches.iterator();
        while (it.next()) |kv| {
            if (snapshot_mod.isUnder(kv.value_ptr.rel, rel_prefix)) try to_remove.append(self.allocator, kv.key_ptr.*);
        }
        for (to_remove.items) |fd| self.removeWatch(fd);
    }

    fn addWatch(self: *Kqueue, abs_path: []const u8, rel: []const u8, kind: Io.File.Kind) !void {
        if (kind != .directory and
            (!self.watch_files or !self.fileAccepted(rel))) return;
        if (self.by_path.contains(rel)) return;

        var handle: WatchHandle = undefined;
        if (kind == .directory) {
            handle = .{ .dir = Io.Dir.cwd().openDir(self.io, abs_path, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop, error.AccessDenied => return,
                else => return err,
            } };
        } else {
            handle = .{ .file = Io.Dir.cwd().openFile(self.io, abs_path, .{ .mode = .read_only }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop, error.IsDir, error.AccessDenied => return,
                else => return err,
            } };
        }
        errdefer handle.close(self.io);

        const fd = handle.fd();
        const change: std.posix.Kevent = .{
            .ident = @intCast(fd),
            .filter = mapping.vnode.filter,
            .flags = mapping.vnode.EV_ADD | mapping.vnode.EV_CLEAR,
            .fflags = mapping.vnode.watch_fflags,
            .data = 0,
            .udata = 0,
        };
        _ = try sys.kevent(self.kq_fd, &.{change}, &.{}, null);

        const rel_copy = try self.allocator.dupe(u8, rel);
        errdefer self.allocator.free(rel_copy);
        try self.by_path.put(rel_copy, fd);
        errdefer _ = self.by_path.remove(rel_copy);
        try self.watches.put(fd, .{
            .rel = rel_copy,
            .kind = kind,
            .handle = handle,
        });
    }

    fn removeWatch(self: *Kqueue, fd: i32) void {
        if (self.watches.fetchRemove(fd)) |kv| {
            const watch = kv.value;
            if (self.by_path.fetchRemove(watch.rel)) |entry| self.allocator.free(entry.key);
            watch.handle.close(self.io);
        }
    }

    pub fn nameAccepted(self: *const Kqueue, name: []const u8) bool {
        if (self.file_filter) |filter| return std.mem.eql(u8, name, filter);
        return true;
    }

    fn fileAccepted(self: *const Kqueue, name: []const u8) bool {
        return mapping.fileMatches(self.file_filter, self.extensions, name);
    }

    fn putSnapshot(self: *Kqueue, rel: []const u8, kind: Io.File.Kind) !void {
        return snapshot_mod.put(&self.snapshot, self.allocator, rel, kind);
    }

    fn removeSnapshotTree(self: *Kqueue, rel: []const u8) void {
        snapshot_mod.removeTree(&self.snapshot, self.allocator, rel);
    }

    /// Emits one deleted event per snapshot path under `rel` (including `rel`)
    /// and removes those paths from the snapshot.
    fn emitDeletedTree(self: *Kqueue, rel: []const u8) !void {
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(self.allocator);

        var it = self.snapshot.keyIterator();
        while (it.next()) |key| {
            if (snapshot_mod.isUnder(key.*, rel)) try doomed.append(self.allocator, key.*);
        }
        std.mem.sort([]const u8, doomed.items, {}, lessThanStr);

        for (doomed.items) |key| {
            if (self.snapshot.fetchRemove(key)) |entry| {
                // The snapshot owned this allocation; ownership moves to the
                // queue (or is freed by it on failure).
                try self.queue.push(.deleted, @constCast(entry.key), null);
            }
        }
    }

    pub fn clearSnapshot(self: *Kqueue) void {
        snapshot_mod.clear(&self.snapshot, self.allocator);
    }
};

fn freeKindMap(allocator: Allocator, map: *std.StringHashMap(Io.File.Kind)) void {
    var it = map.keyIterator();
    while (it.next()) |key| allocator.free(key.*);
    map.deinit();
}

fn isDirectChild(rel: []const u8, parent: []const u8) bool {
    if (parent.len == 0) {
        return rel.len > 0 and std.mem.indexOfScalar(u8, rel, path.sep) == null;
    }
    if (rel.len <= parent.len + 1) return false;
    if (!std.mem.startsWith(u8, rel, parent)) return false;
    if (rel[parent.len] != path.sep) return false;
    return std.mem.indexOfScalar(u8, rel[parent.len + 1 ..], path.sep) == null;
}

fn lessThanStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn nowNs(io: Io) i96 {
    return Io.Timestamp.now(io, .awake).nanoseconds;
}

// ---------------------------------------------------------------------------
// Tests (compile-verified only on this Linux host; run on macOS/BSD)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "kqueue path helpers" {
    try testing.expect(isDirectChild("a.txt", ""));
    try testing.expect(isDirectChild("sub/a.txt", "sub"));
    try testing.expect(!isDirectChild("sub/deep/a.txt", "sub"));
    try testing.expect(!isDirectChild("other/a.txt", "sub"));

    try testing.expect(snapshot_mod.isUnder("sub/a.txt", "sub"));
    try testing.expect(snapshot_mod.isUnder("sub", "sub"));
    try testing.expect(!snapshot_mod.isUnder("subway/a.txt", "sub"));
}
