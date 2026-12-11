//! macOS FSEvents watcher backend.
//!
//! FSEvents is asynchronous: a CoreServices stream delivers batched absolute
//! paths on a private dispatch queue. The callback pushes relative events into
//! a bounded queue under a mutex and wakes a futex; `next` waits on that futex
//! with the caller's timeout. No per-file or per-directory descriptors are
//! opened, so large trees do not exhaust the process fd limit, and the stream
//! lifecycle has no run-loop start/stop race.
//!
//! Runtime status: exercised by `zig build test-watch` on macOS.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const common = @import("common.zig");
const event = @import("event.zig");
const mapping = @import("mapping.zig");
const rescan_impl = @import("rescan.zig");
const snapshot_mod = @import("snapshot.zig");
const types = @import("../walk/types.zig");
const path = @import("../path.zig");

pub const supported = builtin.os.tag == .macos;

comptime {
    if (!supported) @compileError("src/watch/fsevents.zig is only for macOS targets");
}

// CoreServices FSEvents ABI. The umbrella header pulls in the AE framework,
// which the Command Line Tools SDK does not expose to a Zig C import, so the
// small surface needed here is declared directly.
const CoreServices = struct {
    const CFIndex = isize;
    const CFTimeInterval = f64;
    const CFStringEncoding = u32;
    const FSEventStreamEventId = u64;
    const FSEventStreamEventFlags = u32;
    const FSEventStreamCreateFlags = u32;
    const CFArrayCallBacks = extern struct {
        version: CFIndex,
        retain: ?*const fn (?*const anyopaque, ?*const anyopaque) callconv(.c) ?*const anyopaque,
        release: ?*const fn (?*const anyopaque, ?*const anyopaque) callconv(.c) void,
        copyDescription: ?*const fn (?*const anyopaque) callconv(.c) ?*const anyopaque,
        equal: ?*const fn (?*const anyopaque, ?*const anyopaque) callconv(.c) u8,
    };
    const FSEventStreamContext = extern struct {
        version: CFIndex = 0,
        info: ?*anyopaque = null,
        retain: ?*const fn (?*const anyopaque) callconv(.c) ?*const anyopaque = null,
        release: ?*const fn (?*const anyopaque) callconv(.c) void = null,
        copyDescription: ?*const fn (?*const anyopaque) callconv(.c) ?*const anyopaque = null,
    };
    extern fn CFArrayCreateMutable(?*const anyopaque, CFIndex, ?*const CFArrayCallBacks) ?*anyopaque;
    extern fn CFArrayAppendValue(?*anyopaque, ?*const anyopaque) void;
    extern fn CFStringCreateWithBytes(?*const anyopaque, [*]const u8, CFIndex, CFStringEncoding, u8) ?*const anyopaque;
    extern fn CFRelease(?*const anyopaque) void;
    extern fn FSEventStreamCreate(
        ?*const anyopaque,
        *const fn (?*const anyopaque, ?*anyopaque, usize, ?*anyopaque, ?*const FSEventStreamEventFlags, ?*const FSEventStreamEventId) callconv(.c) void,
        *const FSEventStreamContext,
        ?*const anyopaque,
        FSEventStreamEventId,
        CFTimeInterval,
        FSEventStreamCreateFlags,
    ) ?*anyopaque;
    extern fn FSEventStreamSetDispatchQueue(?*anyopaque, ?*anyopaque) void;
    extern fn FSEventStreamStart(?*anyopaque) u8;
    extern fn FSEventStreamStop(?*anyopaque) void;
    extern fn FSEventStreamInvalidate(?*anyopaque) void;
    extern fn FSEventStreamRelease(?*anyopaque) void;
    extern fn dispatch_queue_create(label: [*:0]const u8, attr: ?*const anyopaque) ?*anyopaque;
    extern fn dispatch_release(object: ?*anyopaque) void;
    extern const kCFTypeArrayCallBacks: CFArrayCallBacks;

    const kCFStringEncodingUTF8: CFStringEncoding = 0x08000100;
    const kFSEventStreamEventIdSinceNow: FSEventStreamEventId = 0xFFFF_FFFF_FFFF_FFFF;
    const create_no_defer: FSEventStreamCreateFlags = 0x2;
    const create_file_events: FSEventStreamCreateFlags = 0x10;

    const must_scan_sub_dirs: FSEventStreamEventFlags = 0x1;
    const user_dropped: FSEventStreamEventFlags = 0x2;
    const kernel_dropped: FSEventStreamEventFlags = 0x4;
    const root_changed: FSEventStreamEventFlags = 0x20;
    const item_created: FSEventStreamEventFlags = 0x100;
    const item_removed: FSEventStreamEventFlags = 0x200;
    const item_inode_meta_mod: FSEventStreamEventFlags = 0x400;
    const item_renamed: FSEventStreamEventFlags = 0x800;
    const item_modified: FSEventStreamEventFlags = 0x1000;
    const item_finder_info_mod: FSEventStreamEventFlags = 0x2000;
    const item_change_owner: FSEventStreamEventFlags = 0x4000;
    const item_xattr_mod: FSEventStreamEventFlags = 0x8000;
    const item_is_file: FSEventStreamEventFlags = 0x10000;
    const item_is_dir: FSEventStreamEventFlags = 0x20000;
    const item_is_symlink: FSEventStreamEventFlags = 0x40000;

    const modify_flags = item_modified | item_inode_meta_mod | item_finder_info_mod |
        item_change_owner | item_xattr_mod;
};

pub const Config = struct {
    recursive: bool = true,
    max_queue: usize = 1024,
    coalesce: bool = true,
    rescan_max_entries: usize = 65536,
    extensions: []const []const u8 = &.{},
};

const max_watch_depth: usize = 256;

/// Stable handle for the heap-owned watcher state. FSEvents callbacks capture
/// `*State`, so the state must not move when the facade copies the handle.
pub const Fsevents = struct {
    state: *State,

    pub fn init(
        allocator: Allocator,
        io: Io,
        path_str: []const u8,
        config: Config,
    ) !Fsevents {
        return State.init(allocator, io, path_str, config);
    }

    pub fn deinit(self: *Fsevents) void {
        self.state.destroy();
        self.* = undefined;
    }

    pub fn next(self: *Fsevents, timeout_ns: u64) !?event.Event {
        return self.state.next(timeout_ns);
    }

    pub fn rescan(self: *Fsevents) !void {
        return self.state.rescan();
    }
};

const State = struct {
    allocator: Allocator,
    io: Io,
    /// Canonical absolute directory. A file watch uses its parent.
    root_abs: []u8,
    /// Basename filter when `init` was given a file.
    file_filter: ?[]u8,
    recursive: bool,
    extensions: []const []const u8,
    queue: event.Queue,
    /// Last known relative paths and kinds, used by `rescan`.
    snapshot: std.StringHashMap(Io.File.Kind),
    rescan_max_entries: usize,
    /// Guards `queue` between the FSEvents callback and `next`/`rescan`.
    mutex: Io.Mutex = .init,
    /// Incremented on every callback that produced work; wakes `next`.
    epoch: std.atomic.Value(u32) = .init(0),
    /// CoreServices stream and the private serial queue that delivers its
    /// callbacks. Both are released in `deinit` after `Invalidate` guarantees
    /// that no callback is still running.
    stream: ?*anyopaque = null,
    dispatch_queue: ?*anyopaque = null,

    fn init(
        allocator: Allocator,
        io: Io,
        path_str: []const u8,
        config: Config,
    ) !Fsevents {
        const state = try allocator.create(State);
        errdefer allocator.destroy(state);
        var root = try common.resolveRoot(allocator, io, path_str);
        errdefer root.deinit(allocator);

        state.* = .{
            .allocator = allocator,
            .io = io,
            .root_abs = root.abs,
            .file_filter = root.file_filter,
            .recursive = config.recursive and root.isDir(),
            .extensions = config.extensions,
            .queue = event.Queue.init(allocator, config.max_queue, config.coalesce),
            .snapshot = .init(allocator),
            .rescan_max_entries = @max(config.rescan_max_entries, 1),
        };
        root.abs = &.{};
        root.file_filter = null;
        errdefer state.deinit();

        try state.putSnapshot("", .directory);
        try state.addWatchTree(state.root_abs, "", false, 0);
        try state.startStream();
        return .{ .state = state };
    }

    fn destroy(self: *State) void {
        self.deinit();
        self.allocator.destroy(self);
    }

    fn deinit(self: *State) void {
        if (self.stream) |stream| {
            CoreServices.FSEventStreamStop(stream);
            CoreServices.FSEventStreamInvalidate(stream);
            CoreServices.FSEventStreamRelease(stream);
            self.stream = null;
        }
        if (self.dispatch_queue) |queue| {
            CoreServices.dispatch_release(queue);
            self.dispatch_queue = null;
        }
        self.queue.deinit();
        var key_it = self.snapshot.keyIterator();
        while (key_it.next()) |key| self.allocator.free(key.*);
        self.snapshot.deinit();
        if (self.root_abs.len > 0) self.allocator.free(self.root_abs);
        if (self.file_filter) |filter| self.allocator.free(filter);
    }

    /// Re-scans the watched tree and enqueues synthetic created/deleted events.
    /// This is a bounded recovery aid, not a journal.
    fn rescan(self: *State) !void {
        return rescan_impl.rescan(self);
    }

    /// Waits up to `timeout_ns` for an event. `std.math.maxInt(u64)` waits
    /// indefinitely.
    pub fn next(self: *State, timeout_ns: u64) !?event.Event {
        const deadline = common.Deadline.init(self.io, timeout_ns);
        while (true) {
            if (self.pop()) |ev| return ev;
            const remaining = deadline.remainingNs(self.io) orelse std.math.maxInt(u64);
            if (remaining == 0) return null;

            // Load the epoch before the final queue check so a callback that
            // runs in between cannot lose its wakeup.
            const epoch = self.epoch.load(.acquire);
            if (self.pop()) |ev| return ev;

            const timeout: Io.Timeout = if (remaining == std.math.maxInt(u64))
                .none
            else
                .{ .duration = .{ .raw = Io.Duration.fromNanoseconds(@intCast(remaining)), .clock = .awake } };
            self.io.futexWaitTimeout(u32, &self.epoch.raw, epoch, timeout) catch |err| switch (err) {
                error.Canceled => return error.WatcherClosed,
            };
        }
    }

    fn pop(self: *State) ?event.Event {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.queue.pop();
    }

    fn startStream(self: *State) !void {
        const queue = CoreServices.dispatch_queue_create("fsz.watch.fsevents", null) orelse
            return error.WatcherClosed;
        errdefer CoreServices.dispatch_release(queue);

        const paths = CoreServices.CFArrayCreateMutable(null, 0, &CoreServices.kCFTypeArrayCallBacks) orelse
            return error.OutOfMemory;
        defer CoreServices.CFRelease(paths);
        const string = CoreServices.CFStringCreateWithBytes(
            null,
            self.root_abs.ptr,
            @intCast(self.root_abs.len),
            CoreServices.kCFStringEncodingUTF8,
            0,
        ) orelse return error.OutOfMemory;
        CoreServices.CFArrayAppendValue(paths, string);
        CoreServices.CFRelease(string);

        var context = CoreServices.FSEventStreamContext{ .info = self };
        const stream = CoreServices.FSEventStreamCreate(
            null,
            callback,
            &context,
            paths,
            CoreServices.kFSEventStreamEventIdSinceNow,
            0.1,
            CoreServices.create_no_defer | CoreServices.create_file_events,
        ) orelse return error.WatcherClosed;
        errdefer {
            CoreServices.FSEventStreamInvalidate(stream);
            CoreServices.FSEventStreamRelease(stream);
        }
        CoreServices.FSEventStreamSetDispatchQueue(stream, queue);
        if (CoreServices.FSEventStreamStart(stream) == 0) return error.WatcherClosed;
        self.dispatch_queue = queue;
        self.stream = stream;
    }

    fn callback(
        _: ?*const anyopaque,
        info: ?*anyopaque,
        count: usize,
        event_paths: ?*anyopaque,
        event_flags: ?*const u32,
        _: ?*const u64,
    ) callconv(.c) void {
        const self: *State = @ptrCast(@alignCast(info orelse return));
        if (count == 0) return;
        const paths: [*]?[*:0]const u8 = @ptrCast(@alignCast(event_paths orelse return));
        const flags: [*]const u32 = @ptrCast(@alignCast(event_flags orelse return));

        var produced = false;
        for (0..count) |index| {
            const raw = paths[index] orelse continue;
            const absolute = std.mem.span(raw);
            const flag = flags[index];
            if (flag & (CoreServices.must_scan_sub_dirs | CoreServices.user_dropped | CoreServices.kernel_dropped) != 0) {
                self.notifyOverflow();
                produced = true;
                continue;
            }
            const rel = self.relative(absolute) orelse continue;
            if (rel.len == 0) continue;
            if (!self.recursive and !common.isDirectChild(rel, "")) continue;
            const is_dir = flag & CoreServices.item_is_dir != 0;
            const is_file = flag & CoreServices.item_is_file != 0;
            if (!is_dir and !is_file) continue;
            if (!is_dir and !mapping.fileMatches(self.file_filter, self.extensions, path.basename(rel))) continue;

            const kind: event.Kind = if (flag & CoreServices.item_removed != 0)
                .deleted
            else if (flag & CoreServices.item_created != 0)
                .created
            else if (flag & CoreServices.item_renamed != 0)
                self.renameKind(absolute)
            else if (flag & CoreServices.modify_flags != 0)
                .modified
            else if (flag & CoreServices.root_changed != 0)
                .other
            else
                continue;

            const owned = self.allocator.dupe(u8, rel) catch {
                self.notifyOverflow();
                produced = true;
                continue;
            };
            self.mutex.lockUncancelable(self.io);
            self.queue.push(kind, owned, null) catch self.queue.notifyOverflow();
            self.mutex.unlock(self.io);
            produced = true;
        }
        if (produced) {
            _ = self.epoch.fetchAdd(1, .release);
            self.io.futexWake(u32, &self.epoch.raw, 1);
        }
    }

    fn notifyOverflow(self: *State) void {
        self.mutex.lockUncancelable(self.io);
        self.queue.notifyOverflow();
        self.mutex.unlock(self.io);
    }

    fn relative(self: *const State, absolute: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, absolute, self.root_abs)) return "";
        if (absolute.len > self.root_abs.len and
            std.mem.startsWith(u8, absolute, self.root_abs) and
            absolute[self.root_abs.len] == path.sep)
        {
            return absolute[self.root_abs.len + 1 ..];
        }
        return null;
    }

    /// FSEvents has no rename cookie. A reported path that still exists is the
    /// new half (created); otherwise it is the old half (deleted).
    fn renameKind(self: *State, absolute: []const u8) event.Kind {
        const stat = Io.Dir.cwd().statFile(self.io, absolute, .{ .follow_symlinks = false }) catch return .deleted;
        return if (stat.kind == .file or stat.kind == .directory) .created else .other;
    }

    pub fn addWatchTree(
        self: *State,
        abs_dir: []const u8,
        rel_dir: []const u8,
        emit_existing: bool,
        depth: usize,
    ) !void {
        _ = emit_existing;
        if (depth > max_watch_depth) return;
        var dir = Io.Dir.cwd().openDir(self.io, abs_dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => return,
            else => return err,
        };
        defer dir.close(self.io);

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            const child_abs = try types.joinRel(self.allocator, abs_dir, entry.name);
            defer self.allocator.free(child_abs);
            const child_rel = try types.joinRel(self.allocator, rel_dir, entry.name);
            defer self.allocator.free(child_rel);
            const deliver = entry.kind == .directory or mapping.fileMatches(self.file_filter, self.extensions, entry.name);
            if (deliver) try self.putSnapshot(child_rel, entry.kind);
            if (entry.kind == .directory and self.recursive) {
                try self.addWatchTree(child_abs, child_rel, false, depth + 1);
            }
        }
    }

    pub fn removeWatchTree(self: *State, rel: []const u8) !void {
        // FSEvents watches the root recursively; `rescan` replaces the
        // snapshot wholesale, so no per-path watch exists to remove.
        _ = self;
        _ = rel;
    }

    fn putSnapshot(self: *State, rel: []const u8, kind: Io.File.Kind) !void {
        return snapshot_mod.put(&self.snapshot, self.allocator, rel, kind);
    }
};

// ---------------------------------------------------------------------------
// Tests (run on macOS)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "fsevents emits write and delete events" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    var watcher = try Fsevents.init(testing.allocator, io, path_buf[0..n], .{});
    defer watcher.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "one.txt", .data = "one" });
    var saw_write = false;
    var deleted = false;
    var removed = false;
    const deadline = Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    while (Io.Timestamp.now(io, .awake).nanoseconds < deadline and !deleted) {
        const maybe = try watcher.next(2 * std.time.ns_per_s);
        if (maybe == null) continue;
        var ev = maybe.?;
        defer ev.deinit(testing.allocator);
        if (ev.overflow or !std.mem.eql(u8, ev.path, "one.txt")) continue;
        switch (ev.kind) {
            .created, .modified => saw_write = true,
            .deleted => deleted = true,
            else => {},
        }
        if (saw_write and !removed) {
            removed = true;
            tmp.dir.deleteFile(io, "one.txt") catch {};
        }
    }
    try testing.expect(saw_write);
    try testing.expect(deleted);
}
