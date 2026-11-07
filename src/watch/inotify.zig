//! Linux inotify backend.
//!
//! Watches are added recursively for directories. A watch is added when a
//! directory is created or moved into the tree, and removed when a directory
//! is moved out. Rename pairs are reported as a single `renamed` event when
//! the kernel delivers both halves; otherwise the move-out is reported as a
//! deletion after a short grace period.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const common = @import("common.zig");
const event = @import("event.zig");
const mapping = @import("mapping.zig");
const rescan_impl = @import("rescan.zig");
const snapshot_mod = @import("snapshot.zig");
const types = @import("../walk/types.zig");

pub const Config = struct {
    recursive: bool = true,
    max_queue: usize = 1024,
    coalesce: bool = true,
    rescan_max_entries: usize = 65536,
    /// Only queue file events whose path ends with one of these suffixes.
    /// Directories are always delivered. The slice is borrowed.
    extensions: []const []const u8 = &.{},
};

const rename_grace_ns: i96 = 20 * std.time.ns_per_ms;
const max_watch_depth: usize = 256;

const Pending = struct {
    old_path: []u8,
    at_ns: i96,
};

pub const Inotify = struct {
    allocator: Allocator,
    io: Io,
    fd: i32,
    /// Absolute directory being watched. For file watches this is the parent.
    root_abs: []u8,
    /// Basename filter when `path` passed to `init` was a file.
    file_filter: ?[]u8,
    recursive: bool,
    extensions: []const []const u8,
    queue: event.Queue,
    watches: std.AutoHashMap(i32, []u8),
    pending: std.AutoHashMap(u32, Pending),
    /// Last known paths (relative to `root_abs`) and their kinds. Used by
    /// `rescan` to synthesize created/deleted events.
    snapshot: std.StringHashMap(Io.File.Kind),
    rescan_max_entries: usize,
    read_buf: [64 * 1024]u8 = undefined,

    pub fn init(allocator: Allocator, io: Io, path_str: []const u8, config: Config) !Inotify {
        if (comptime builtin.os.tag != .linux) return error.Unsupported;

        const setup = blk: {
            var root = try common.resolveRoot(allocator, io, path_str);
            errdefer root.deinit(allocator);

            const rc = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .MFILE, .NFILE => return error.SystemFdQuotaExceeded,
                .NOMEM => return error.SystemResources,
                else => return error.Unsupported,
            }
            break :blk .{ .root = root, .fd = @as(i32, @intCast(rc)) };
        };

        var self: Inotify = .{
            .allocator = allocator,
            .io = io,
            .fd = setup.fd,
            .root_abs = setup.root.abs,
            .file_filter = setup.root.file_filter,
            .recursive = config.recursive and setup.root.isDir(),
            .extensions = config.extensions,
            .queue = event.Queue.init(allocator, config.max_queue, config.coalesce),
            .watches = .init(allocator),
            .pending = .init(allocator),
            .snapshot = .init(allocator),
            .rescan_max_entries = @max(config.rescan_max_entries, 1),
        };
        errdefer self.deinit();

        try self.putSnapshot("", .directory);
        try self.addWatchTree(self.root_abs, "", false, 0);
        if (self.file_filter) |filter| {
            // File watches return before walking the parent directory, so the
            // watched file itself must be added to the initial snapshot.
            if (self.deliverEntry(filter, setup.root.kind)) {
                try self.putSnapshot(filter, setup.root.kind);
            }
        }
        return self;
    }

    pub fn deinit(self: *Inotify) void {
        var pending_it = self.pending.iterator();
        while (pending_it.next()) |kv| self.allocator.free(kv.value_ptr.old_path);
        self.pending.deinit();

        var watch_it = self.watches.iterator();
        while (watch_it.next()) |kv| self.allocator.free(kv.value_ptr.*);
        self.watches.deinit();

        self.clearSnapshot();
        self.snapshot.deinit();

        self.queue.deinit();
        _ = linux.close(self.fd);
        self.allocator.free(self.root_abs);
        if (self.file_filter) |f| self.allocator.free(f);
        self.* = undefined;
    }

    /// Re-scans the watched tree and enqueues synthetic created/deleted events
    /// for paths that appeared or disappeared since the last known snapshot.
    /// This is a bounded recovery aid, not a journal; the snapshot is limited
    /// by `Config.rescan_max_entries`. Exceeding the limit emits an overflow
    /// event and leaves the snapshot unchanged.
    pub fn rescan(self: *Inotify) !void {
        return rescan_impl.rescan(self);
    }

    /// Waits up to `timeout_ns` for an event. `std.math.maxInt(u64)` waits
    /// indefinitely.
    pub fn next(self: *Inotify, timeout_ns: u64) !?event.Event {
        const deadline = common.Deadline.init(self.io, timeout_ns);

        while (true) {
            try self.drain();
            try self.expirePending();
            if (self.queue.pop()) |ev| return ev;

            const now = common.nowNs(self.io);
            var wait_ns: i96 = std.math.maxInt(i96);
            if (deadline.remainingNs(self.io)) |remaining| {
                if (remaining == 0) return null;
                wait_ns = @intCast(remaining);
            }
            if (self.nextPendingExpiry()) |expiry| {
                const delta = expiry - now;
                if (delta <= 0) continue;
                if (delta < wait_ns) wait_ns = delta;
            }

            var timeout_ms: i32 = std.math.maxInt(i32);
            if (wait_ns != std.math.maxInt(i96)) {
                const ms = @divTrunc(wait_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
                timeout_ms = @intCast(@min(ms, std.math.maxInt(i32)));
            }

            var fds = [_]std.posix.pollfd{.{
                .fd = self.fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = try std.posix.poll(&fds, timeout_ms);
            if (ready == 0) {
                if (deadline.expired(self.io)) return null;
                continue;
            }
            if (fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL) != 0) {
                return error.WatcherClosed;
            }
        }
    }

    fn drain(self: *Inotify) !void {
        while (true) {
            const n = std.posix.read(self.fd, &self.read_buf) catch |err| switch (err) {
                error.WouldBlock => return,
                else => return err,
            };
            if (n == 0) return;
            try self.processBuffer(self.read_buf[0..n]);
        }
    }

    fn processBuffer(self: *Inotify, buf: []const u8) !void {
        var off: usize = 0;
        const header = @sizeOf(linux.inotify_event);
        while (off + header <= buf.len) {
            var ev: linux.inotify_event = undefined;
            @memcpy(std.mem.asBytes(&ev), buf[off .. off + header]);
            const record_len = header + ev.len;
            if (off + record_len > buf.len) break;
            const raw_name = buf[off + header .. off + record_len];
            const name_len = std.mem.indexOfScalar(u8, raw_name, 0) orelse raw_name.len;
            try self.processEvent(&ev, raw_name[0..name_len]);
            off += record_len;
        }
    }

    fn processEvent(
        self: *Inotify,
        ev: *const linux.inotify_event,
        name: []const u8,
    ) !void {
        if (ev.mask & linux.IN.Q_OVERFLOW != 0) {
            self.queue.notifyOverflow();
            return;
        }
        if (ev.mask & linux.IN.IGNORED != 0) {
            if (self.watches.fetchRemove(ev.wd)) |kv| self.allocator.free(kv.value);
            return;
        }

        const rel_dir = self.watches.get(ev.wd) orelse return;
        if (name.len == 0) {
            // Self events on a watched directory (root delete/move/unmount).
            if (ev.mask & (linux.IN.DELETE_SELF | linux.IN.MOVE_SELF | linux.IN.UNMOUNT) != 0) {
                self.clearSnapshot();
                if (ev.mask & linux.IN.UNMOUNT != 0) {
                    try self.queue.push(.other, try self.allocator.dupe(u8, ""), null);
                } else {
                    try self.queue.push(.deleted, try self.allocator.dupe(u8, ""), null);
                }
            }
            return;
        }

        if (ev.mask & linux.IN.MOVED_FROM != 0) {
            return self.handleMoveFrom(rel_dir, name, ev);
        }
        if (ev.mask & linux.IN.MOVED_TO != 0) {
            return self.handleMoveTo(rel_dir, name, ev);
        }
        if (ev.mask & linux.IN.CREATE != 0) {
            return self.handleCreate(rel_dir, name, ev);
        }
        if (ev.mask & linux.IN.DELETE != 0) {
            return self.handleDelete(rel_dir, name, ev);
        }
        if (ev.mask & (linux.IN.MODIFY | linux.IN.ATTRIB | linux.IN.CLOSE_WRITE) != 0) {
            return self.handleModify(rel_dir, name, ev);
        }
        if (ev.mask & (linux.IN.DELETE_SELF | linux.IN.MOVE_SELF) != 0) {
            return self.queue.push(.deleted, try self.allocator.dupe(u8, ""), null);
        }

        if (self.nameAccepted(name) and self.deliverEvent(name, ev.mask)) {
            try self.queue.push(.other, try types.joinRel(self.allocator, rel_dir, name), null);
        }
    }

    /// Handles `IN_MOVED_FROM`. The move-out is held for the rename grace
    /// period so a matching `IN_MOVED_TO` can turn it into one `renamed`
    /// event; otherwise `expirePending` reports it as deleted.
    fn handleMoveFrom(
        self: *Inotify,
        rel_dir: []const u8,
        name: []const u8,
        ev: *const linux.inotify_event,
    ) !void {
        if (!self.nameAccepted(name)) return;

        const old_rel = try types.joinRel(self.allocator, rel_dir, name);
        var owned = true;
        defer if (owned) self.allocator.free(old_rel);

        if (ev.mask & linux.IN.ISDIR != 0) self.removeWatchTree(old_rel) catch {};
        self.removeSnapshotTree(old_rel);

        if (self.pending.fetchRemove(ev.cookie)) |old| self.allocator.free(old.value.old_path);
        if (!self.deliverEvent(name, ev.mask)) return;
        try self.pending.put(ev.cookie, .{
            .old_path = old_rel,
            .at_ns = common.nowNs(self.io),
        });
        owned = false;
    }

    /// Handles `IN_MOVED_TO`, pairing it with a pending move-out when the
    /// kernel delivered both halves of a rename.
    fn handleMoveTo(
        self: *Inotify,
        rel_dir: []const u8,
        name: []const u8,
        ev: *const linux.inotify_event,
    ) !void {
        const new_rel = try types.joinRel(self.allocator, rel_dir, name);
        var new_owned = true;
        defer if (new_owned) self.allocator.free(new_rel);

        const deliver = self.nameAccepted(name) and self.deliverEvent(name, ev.mask);

        if (self.pending.fetchRemove(ev.cookie)) |kv| {
            const old_path = kv.value.old_path;
            var old_owned = true;
            defer if (old_owned) self.allocator.free(old_path);

            if (!deliver) {
                old_owned = false;
                try self.queue.push(.deleted, old_path, null);
                return;
            }
            try self.putSnapshot(new_rel, kindFromMask(ev.mask));
            new_owned = false;
            old_owned = false;
            try self.queue.push(.renamed, new_rel, old_path);
            if (ev.mask & linux.IN.ISDIR != 0) {
                const abs = try types.joinRel(self.allocator, self.root_abs, new_rel);
                defer self.allocator.free(abs);
                self.addWatchTree(abs, new_rel, false, 0) catch {};
            }
            return;
        }

        if (!deliver) return;
        try self.putSnapshot(new_rel, kindFromMask(ev.mask));
        if (ev.mask & linux.IN.ISDIR != 0) {
            const abs = try types.joinRel(self.allocator, self.root_abs, new_rel);
            defer self.allocator.free(abs);
            // A directory moved in from outside the watched tree is new to
            // this watcher, so report its existing children as created.
            self.addWatchTree(abs, new_rel, true, 0) catch {};
        }
        new_owned = false;
        try self.queue.push(.created, new_rel, null);
    }

    fn handleCreate(
        self: *Inotify,
        rel_dir: []const u8,
        name: []const u8,
        ev: *const linux.inotify_event,
    ) !void {
        if (!self.nameAccepted(name)) return;

        const rel = try types.joinRel(self.allocator, rel_dir, name);
        var owned = true;
        defer if (owned) self.allocator.free(rel);

        if (!self.deliverEvent(name, ev.mask)) return;
        try self.putSnapshot(rel, kindFromMask(ev.mask));
        if (ev.mask & linux.IN.ISDIR != 0) {
            const abs = try types.joinRel(self.allocator, self.root_abs, rel);
            defer self.allocator.free(abs);
            self.addWatchTree(abs, rel, true, 0) catch {};
        }
        owned = false;
        try self.queue.push(.created, rel, null);
    }

    fn handleDelete(
        self: *Inotify,
        rel_dir: []const u8,
        name: []const u8,
        ev: *const linux.inotify_event,
    ) !void {
        if (!self.nameAccepted(name)) return;

        const rel = try types.joinRel(self.allocator, rel_dir, name);
        var owned = true;
        defer if (owned) self.allocator.free(rel);

        self.removeSnapshotTree(rel);
        if (!self.deliverEvent(name, ev.mask)) return;
        owned = false;
        try self.queue.push(.deleted, rel, null);
    }

    fn handleModify(
        self: *Inotify,
        rel_dir: []const u8,
        name: []const u8,
        ev: *const linux.inotify_event,
    ) !void {
        if (!self.nameAccepted(name)) return;
        if (!self.deliverEvent(name, ev.mask)) return;
        try self.queue.push(.modified, try types.joinRel(self.allocator, rel_dir, name), null);
    }

    pub fn nameAccepted(self: *const Inotify, name: []const u8) bool {
        if (self.file_filter) |filter| return std.mem.eql(u8, name, filter);
        return true;
    }

    fn deliverEntry(self: *const Inotify, name: []const u8, kind: Io.File.Kind) bool {
        if (kind == .directory) return true;
        return mapping.fileMatches(self.file_filter, self.extensions, name);
    }

    fn deliverEvent(self: *const Inotify, name: []const u8, mask: u32) bool {
        if (mask & linux.IN.ISDIR != 0) return true;
        return mapping.fileMatches(self.file_filter, self.extensions, name);
    }

    pub fn addWatchTree(
        self: *Inotify,
        abs_dir: []const u8,
        rel_dir: []const u8,
        emit_existing: bool,
        depth: usize,
    ) !void {
        if (depth > max_watch_depth) return;
        try self.addWatch(abs_dir, rel_dir);
        // File watches only need the parent watch; `init` records the watched
        // file itself in the snapshot without scanning its siblings.
        if (!self.recursive and self.file_filter != null) return;

        var dir = Io.Dir.cwd().openDir(self.io, abs_dir, .{ .iterate = true }) catch |err| switch (err) {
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
            if (self.deliverEntry(entry.name, entry.kind)) {
                try self.putSnapshot(child_rel, entry.kind);
                if (emit_existing) {
                    try self.queue.push(.created, try self.allocator.dupe(u8, child_rel), null);
                }
            }
            if (entry.kind != .directory or !self.recursive) continue;
            try self.addWatchTree(child_abs, child_rel, emit_existing, depth + 1);
        }
    }

    fn addWatch(self: *Inotify, abs_dir: []const u8, rel_dir: []const u8) !void {
        const mask = linux.IN.CREATE | linux.IN.DELETE | linux.IN.MODIFY | linux.IN.ATTRIB |
            linux.IN.CLOSE_WRITE | linux.IN.MOVED_FROM | linux.IN.MOVED_TO |
            linux.IN.DELETE_SELF | linux.IN.MOVE_SELF | linux.IN.ONLYDIR;
        const abs_z = try self.allocator.dupeZ(u8, abs_dir);
        defer self.allocator.free(abs_z);
        const rc = linux.inotify_add_watch(self.fd, abs_z.ptr, mask);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .NOENT, .NOTDIR => return,
            .ACCES => return error.AccessDenied,
            .NOSPC, .NOMEM => return error.SystemResources,
            else => return error.Unsupported,
        }
        const wd: i32 = @intCast(rc);
        const rel_copy = try self.allocator.dupe(u8, rel_dir);
        if (self.watches.getPtr(wd)) |slot| {
            self.allocator.free(slot.*);
            slot.* = rel_copy;
        } else {
            try self.watches.put(wd, rel_copy);
        }
    }

    pub fn removeWatchTree(self: *Inotify, rel_prefix: []const u8) !void {
        var to_remove: std.ArrayList(i32) = .empty;
        defer to_remove.deinit(self.allocator);

        var it = self.watches.iterator();
        while (it.next()) |kv| {
            if (snapshot_mod.isUnder(kv.value_ptr.*, rel_prefix)) try to_remove.append(self.allocator, kv.key_ptr.*);
        }
        for (to_remove.items) |wd| {
            _ = linux.inotify_rm_watch(self.fd, wd);
            if (self.watches.fetchRemove(wd)) |kv| self.allocator.free(kv.value);
        }
    }

    fn expirePending(self: *Inotify) !void {
        if (self.pending.count() == 0) return;
        const now = common.nowNs(self.io);
        var expired: std.ArrayList(u32) = .empty;
        defer expired.deinit(self.allocator);

        var it = self.pending.iterator();
        while (it.next()) |kv| {
            if (now - kv.value_ptr.at_ns >= rename_grace_ns) {
                try expired.append(self.allocator, kv.key_ptr.*);
            }
        }
        for (expired.items) |cookie| {
            if (self.pending.fetchRemove(cookie)) |kv| {
                try self.queue.push(.deleted, kv.value.old_path, null);
            }
        }
    }

    fn nextPendingExpiry(self: *const Inotify) ?i96 {
        var min: ?i96 = null;
        var it = self.pending.iterator();
        while (it.next()) |kv| {
            const expiry = kv.value_ptr.at_ns + rename_grace_ns;
            if (min == null or expiry < min.?) min = expiry;
        }
        return min;
    }

    fn putSnapshot(self: *Inotify, rel: []const u8, kind: Io.File.Kind) !void {
        return snapshot_mod.put(&self.snapshot, self.allocator, rel, kind);
    }

    fn removeSnapshotTree(self: *Inotify, rel: []const u8) void {
        snapshot_mod.removeTree(&self.snapshot, self.allocator, rel);
    }

    pub fn clearSnapshot(self: *Inotify) void {
        snapshot_mod.clear(&self.snapshot, self.allocator);
    }
};

fn kindFromMask(mask: u32) Io.File.Kind {
    return if (mask & linux.IN.ISDIR != 0) .directory else .file;
}

test {
    _ = @import("inotify_test.zig");
}
