//! Filesystem watching with native inotify (Linux), kqueue (macOS/BSD) and
//! ReadDirectoryChangesW (Windows) backends plus a portable polling fallback.
//!
//! Runtime verification: the native Linux inotify backend is tested on this
//! host. The kqueue and Windows backends are compile-verified only here and
//! must not be described as runtime-tested.
//!
//! ```zig
//! var w = try watch.Watcher.init(alloc, io, "src", .{});
//! defer w.deinit();
//! while (try w.next(1 * std.time.ns_per_s)) |ev| {
//!     var event = ev;
//!     defer event.deinit(alloc);
//!     // ...
//! }
//! ```
//!
//! Events own their path strings; call `Event.deinit` when done. The queue is
//! bounded and adjacent duplicates are coalesced by default.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const event = @import("watch/event.zig");
pub const filter = @import("watch/filter.zig");
pub const mapping = @import("watch/mapping.zig");
pub const inotify = if (builtin.os.tag == .linux)
    @import("watch/inotify.zig")
else
    @import("watch/inotify_unsupported.zig");
const kqueue_supported = switch (builtin.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};
pub const kqueue = switch (builtin.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => @import("watch/kqueue.zig"),
    else => @import("watch/kqueue_unsupported.zig"),
};
pub const windows = switch (builtin.os.tag) {
    .windows => @import("watch/windows.zig"),
    else => @import("watch/windows_unsupported.zig"),
};
pub const poll = @import("watch/poll.zig");

pub const Event = event.Event;
pub const EventKind = event.Kind;
pub const KindFilter = filter.KindFilter;

pub const Backend = enum {
    /// Use the native backend on Linux/macOS/BSD/Windows, falling back to
    /// polling when it is unavailable.
    auto,
    /// Require the Linux inotify backend; returns `error.Unsupported`
    /// elsewhere.
    inotify,
    /// Require the macOS/BSD kqueue backend; returns `error.Unsupported`
    /// elsewhere.
    kqueue,
    /// Require the Windows ReadDirectoryChangesW backend; returns
    /// `error.Unsupported` elsewhere.
    windows,
    /// Always use the polling backend.
    poll,
};

pub const Options = struct {
    /// Watch subdirectories recursively (native backends) or scan recursively
    /// (polling).
    recursive: bool = true,
    /// Follow symlinked directories when polling. Native backends do not
    /// follow symlinked directories.
    follow_symlinks: bool = false,
    /// Maximum number of events buffered before an overflow marker is
    /// emitted.
    max_queue: usize = 1024,
    /// Drop adjacent duplicate events (same kind and paths).
    coalesce: bool = true,
    /// Coalesce events for the same path within this many nanoseconds. The
    /// first event for a path is delivered; later events for that path inside
    /// the window are dropped. `0` disables debouncing.
    debounce_ns: u64 = 0,
    /// Event kinds to deliver. Defaults to all kinds.
    kinds: KindFilter = .all,
    /// Only deliver events whose path ends with one of these suffixes. An
    /// empty slice means all paths. The slice is borrowed and must outlive
    /// the watcher.
    extensions: []const []const u8 = &.{},
    /// Polling scan interval. Ignored by the native backends.
    poll_interval_ns: u64 = 50 * std.time.ns_per_ms,
    /// Maximum number of entries retained by `rescan()` snapshots. A rescan
    /// that would exceed this bound emits an overflow event instead.
    rescan_max_entries: usize = 65536,
    backend: Backend = .auto,
};

const Impl = union(enum) {
    inotify: inotify.Inotify,
    kqueue: kqueue.Kqueue,
    windows: windows.WindowsWatcher,
    poll: poll.Poll,
};

fn initPoll(
    allocator: Allocator,
    io: Io,
    path_str: []const u8,
    options: Options,
) !poll.Poll {
    return poll.Poll.init(allocator, io, path_str, .{
        .recursive = options.recursive,
        .follow_symlinks = options.follow_symlinks,
        .max_queue = options.max_queue,
        .coalesce = options.coalesce,
        .poll_interval_ns = options.poll_interval_ns,
        .rescan_max_entries = options.rescan_max_entries,
    });
}

pub const Watcher = struct {
    allocator: Allocator,
    io: Io,
    impl: Impl,
    filter: filter.Filter,
    debouncer: filter.Debouncer,

    pub fn init(
        allocator: Allocator,
        io: Io,
        path_str: []const u8,
        options: Options,
    ) !Watcher {
        const impl: Impl = switch (options.backend) {
            .poll => .{ .poll = try initPoll(allocator, io, path_str, options) },
            .inotify => blk: {
                if (comptime builtin.os.tag != .linux) return error.Unsupported;
                break :blk .{ .inotify = try inotify.Inotify.init(allocator, io, path_str, .{
                    .recursive = options.recursive,
                    .max_queue = options.max_queue,
                    .coalesce = options.coalesce,
                    .rescan_max_entries = options.rescan_max_entries,
                }) };
            },
            .kqueue => blk: {
                if (comptime !kqueue_supported) return error.Unsupported;
                break :blk .{ .kqueue = try kqueue.Kqueue.init(allocator, io, path_str, .{
                    .recursive = options.recursive,
                    .max_queue = options.max_queue,
                    .coalesce = options.coalesce,
                    .rescan_max_entries = options.rescan_max_entries,
                }) };
            },
            .windows => blk: {
                if (comptime builtin.os.tag != .windows) return error.Unsupported;
                break :blk .{ .windows = try windows.WindowsWatcher.init(allocator, io, path_str, .{
                    .recursive = options.recursive,
                    .max_queue = options.max_queue,
                    .coalesce = options.coalesce,
                    .rescan_max_entries = options.rescan_max_entries,
                }) };
            },
            .auto => blk: {
                if (comptime builtin.os.tag == .linux) {
                    if (inotify.Inotify.init(allocator, io, path_str, .{
                        .recursive = options.recursive,
                        .max_queue = options.max_queue,
                        .coalesce = options.coalesce,
                        .rescan_max_entries = options.rescan_max_entries,
                    })) |be| {
                        break :blk .{ .inotify = be };
                    } else |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => {},
                    }
                } else if (comptime kqueue_supported) {
                    if (kqueue.Kqueue.init(allocator, io, path_str, .{
                        .recursive = options.recursive,
                        .max_queue = options.max_queue,
                        .coalesce = options.coalesce,
                        .rescan_max_entries = options.rescan_max_entries,
                    })) |be| {
                        break :blk .{ .kqueue = be };
                    } else |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => {},
                    }
                } else if (comptime builtin.os.tag == .windows) {
                    if (windows.WindowsWatcher.init(allocator, io, path_str, .{
                        .recursive = options.recursive,
                        .max_queue = options.max_queue,
                        .coalesce = options.coalesce,
                        .rescan_max_entries = options.rescan_max_entries,
                    })) |be| {
                        break :blk .{ .windows = be };
                    } else |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => {},
                    }
                }
                break :blk .{ .poll = try initPoll(allocator, io, path_str, options) };
            },
        };

        return .{
            .allocator = allocator,
            .io = io,
            .impl = impl,
            .filter = .{
                .kinds = options.kinds,
                .extensions = options.extensions,
            },
            .debouncer = filter.Debouncer.init(allocator, options.debounce_ns),
        };
    }

    /// Waits up to `timeout_ns` for the next event. `std.math.maxInt(u64)`
    /// waits indefinitely. Returns `null` on timeout.
    ///
    /// Filtered events are consumed and the wait continues until an accepted
    /// event arrives or the deadline expires.
    pub fn next(self: *Watcher, timeout_ns: u64) !?Event {
        if (self.filter.isPassthrough() and self.debouncer.window_ns == 0) {
            return self.nextRaw(timeout_ns);
        }

        const start = nowNs(self.io);
        const deadline: ?i96 = if (timeout_ns == std.math.maxInt(u64))
            null
        else
            start + @as(i96, @intCast(timeout_ns));

        while (true) {
            const remaining: u64 = if (deadline) |d| blk: {
                const now = nowNs(self.io);
                break :blk if (now >= d) 0 else @intCast(d - now);
            } else std.math.maxInt(u64);

            const maybe = try self.nextRaw(remaining);
            if (maybe == null) return null;

            var ev = maybe.?;
            if (!self.filter.accepts(&ev)) {
                ev.deinit(self.allocator);
                continue;
            }
            if (!try self.debouncer.shouldEmit(ev.path, nowNs(self.io))) {
                ev.deinit(self.allocator);
                continue;
            }
            return ev;
        }
    }

    fn nextRaw(self: *Watcher, timeout_ns: u64) !?Event {
        return switch (self.impl) {
            .inotify => |*be| be.next(timeout_ns),
            .kqueue => |*be| be.next(timeout_ns),
            .windows => |*be| be.next(timeout_ns),
            .poll => |*be| be.next(timeout_ns),
        };
    }

    /// Re-scans the watched tree and enqueues synthetic created/deleted events
    /// for differences from the last known snapshot. This is a bounded
    /// recovery aid, not a journal: modifications and renames are not
    /// reconstructed. Exceeding `Options.rescan_max_entries` emits an overflow
    /// event instead.
    pub fn rescan(self: *Watcher) !void {
        return switch (self.impl) {
            .inotify => |*be| be.rescan(),
            .kqueue => |*be| be.rescan(),
            .windows => |*be| be.rescan(),
            .poll => |*be| be.rescan(),
        };
    }

    pub fn deinit(self: *Watcher) void {
        self.debouncer.deinit();
        switch (self.impl) {
            .inotify => |*be| be.deinit(),
            .kqueue => |*be| be.deinit(),
            .windows => |*be| be.deinit(),
            .poll => |*be| be.deinit(),
        }
        self.* = undefined;
    }
};

fn nowNs(io: Io) i96 {
    return Io.Timestamp.now(io, .awake).nanoseconds;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test {
    // `mapping` is a public namespace rather than a runtime dependency of the
    // facade, so reference it explicitly to include its pure mapping tests.
    _ = @import("watch/mapping.zig");
}

test "auto watcher emits events or falls back cleanly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    var w = try Watcher.init(testing.allocator, io, path_buf[0..n], .{
        .poll_interval_ns = 10 * std.time.ns_per_ms,
    });
    defer w.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "auto.txt", .data = "x" });

    const deadline = Io.Timestamp.now(io, .awake).nanoseconds + 5 * std.time.ns_per_s;
    var found = false;
    while (Io.Timestamp.now(io, .awake).nanoseconds < deadline) {
        if (try w.next(5 * std.time.ns_per_s)) |ev| {
            var e = ev;
            defer e.deinit(testing.allocator);
            if (e.kind == .created and std.mem.eql(u8, e.path, "auto.txt")) {
                found = true;
                break;
            }
        } else break;
    }
    try testing.expect(found);
}

test "explicit foreign native backend returns Unsupported" {
    const foreign: Backend = if (comptime builtin.os.tag == .windows) .kqueue else .windows;
    try testing.expectError(
        error.Unsupported,
        Watcher.init(testing.allocator, testing.io, ".", .{ .backend = foreign }),
    );
}

fn openInotifyWatcher(tmp: *testing.TmpDir, options: Options) !Watcher {
    const io = testing.io;
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    var opts = options;
    opts.backend = .inotify;
    return Watcher.init(testing.allocator, io, path_buf[0..n], opts) catch |err| switch (err) {
        error.Unsupported, error.SystemResources, error.SystemFdQuotaExceeded, error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
}

/// Consumes events until `duration_ns` has elapsed or the backend goes quiet.
fn drainFor(w: *Watcher, duration_ns: u64) !void {
    const deadline = nowNs(testing.io) + @as(i96, @intCast(duration_ns));
    while (true) {
        const now = nowNs(testing.io);
        if (now >= deadline) return;
        const remaining: u64 = @intCast(deadline - now);
        if (try w.next(remaining)) |ev| {
            var e = ev;
            e.deinit(testing.allocator);
        } else return;
    }
}

fn expectModified(w: *Watcher, path_wanted: []const u8, timeout_ns: u64) !void {
    const deadline = nowNs(testing.io) + @as(i96, @intCast(timeout_ns));
    while (true) {
        const now = nowNs(testing.io);
        if (now >= deadline) return error.TestUnexpectedResult;
        const remaining: u64 = @intCast(deadline - now);
        if (try w.next(remaining)) |ev| {
            var e = ev;
            defer e.deinit(testing.allocator);
            if (e.kind == .modified and std.mem.eql(u8, e.path, path_wanted)) return;
        } else return error.TestUnexpectedResult;
    }
}

test "inotify debounce coalesces rapid writes" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    // A generous window keeps the test deterministic on loaded hosts where a
    // handful of writes can take seconds. Window expiry is covered by the
    // Debouncer unit test.
    const window_ns: u64 = 60 * std.time.ns_per_s;

    // Create the file before starting the watcher so there are no initial
    // creation/modification events to drain.
    try tmp.dir.writeFile(io, .{ .sub_path = "rapid.txt", .data = "initial" });

    var w = try openInotifyWatcher(&tmp, .{
        .debounce_ns = window_ns,
        .coalesce = false,
        .kinds = .{ .modified = true },
    });
    defer w.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "rapid.txt", .data = "first" });
    try expectModified(&w, "rapid.txt", 5 * std.time.ns_per_s);

    // All of these happen inside the debounce window and must be dropped.
    for (0..10) |i| {
        var buf: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "rapid-{d}", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = "rapid.txt", .data = text });
    }

    var extra: usize = 0;
    const quiet_deadline = nowNs(io) + 300 * std.time.ns_per_ms;
    while (true) {
        const now = nowNs(io);
        if (now >= quiet_deadline) break;
        const remaining: u64 = @intCast(quiet_deadline - now);
        if (try w.next(remaining)) |ev| {
            var e = ev;
            defer e.deinit(testing.allocator);
            if (e.kind == .modified and std.mem.eql(u8, e.path, "rapid.txt")) extra += 1;
        } else break;
    }
    try testing.expectEqual(@as(usize, 0), extra);

    // Debouncing is per path: a different path is still delivered.
    try tmp.dir.writeFile(io, .{ .sub_path = "other.txt", .data = "x" });
    try expectModified(&w, "other.txt", 5 * std.time.ns_per_s);
}

test "inotify extension filter drops other suffixes" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var w = try openInotifyWatcher(&tmp, .{
        .kinds = .{ .created = true },
        .extensions = &.{".txt"},
    });
    defer w.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "keep.txt", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "drop.log", .data = "x" });

    var saw_txt = false;
    const deadline = nowNs(io) + 1 * std.time.ns_per_s;
    while (true) {
        const now = nowNs(io);
        if (now >= deadline) break;
        const remaining: u64 = @intCast(deadline - now);
        if (try w.next(remaining)) |ev| {
            var e = ev;
            defer e.deinit(testing.allocator);
            try testing.expectEqual(EventKind.created, e.kind);
            try testing.expect(!std.mem.endsWith(u8, e.path, ".log"));
            if (std.mem.eql(u8, e.path, "keep.txt")) saw_txt = true;
        } else break;
    }
    try testing.expect(saw_txt);
}

test "inotify kind filter selects modified only" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var w = try openInotifyWatcher(&tmp, .{
        .kinds = .{ .modified = true },
    });
    defer w.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "kind.txt", .data = "one" });
    try tmp.dir.writeFile(io, .{ .sub_path = "kind.txt", .data = "one-two" });

    var saw_modified = false;
    const deadline = nowNs(io) + 1 * std.time.ns_per_s;
    while (true) {
        const now = nowNs(io);
        if (now >= deadline) break;
        const remaining: u64 = @intCast(deadline - now);
        if (try w.next(remaining)) |ev| {
            var e = ev;
            defer e.deinit(testing.allocator);
            try testing.expectEqual(EventKind.modified, e.kind);
            if (std.mem.eql(u8, e.path, "kind.txt")) saw_modified = true;
        } else break;
    }
    try testing.expect(saw_modified);
}

test "poll backend through Watcher" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    var w = try Watcher.init(testing.allocator, io, path_buf[0..n], .{
        .backend = .poll,
        .poll_interval_ns = 5 * std.time.ns_per_ms,
    });
    defer w.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "p.txt", .data = "x" });
    const deadline = Io.Timestamp.now(io, .awake).nanoseconds + 5 * std.time.ns_per_s;
    var found = false;
    while (Io.Timestamp.now(io, .awake).nanoseconds < deadline) {
        if (try w.next(5 * std.time.ns_per_s)) |ev| {
            var e = ev;
            defer e.deinit(testing.allocator);
            if (e.kind == .created and std.mem.eql(u8, e.path, "p.txt")) {
                found = true;
                break;
            }
        } else break;
    }
    try testing.expect(found);
}

test "poll rescan synthesizes created and deleted events" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "old.txt", .data = "old" });

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    var w = try Watcher.init(testing.allocator, io, path_buf[0..n], .{
        .backend = .poll,
        // Long enough that only the explicit rescan observes the changes.
        .poll_interval_ns = 1 * std.time.ns_per_hour,
        .kinds = .{ .created = true, .deleted = true },
    });
    defer w.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "new.txt", .data = "new" });
    try tmp.dir.deleteFile(io, "old.txt");
    try w.rescan();

    var saw_created = false;
    var saw_deleted = false;
    const deadline = nowNs(io) + 5 * std.time.ns_per_s;
    while (nowNs(io) < deadline and !(saw_created and saw_deleted)) {
        if (try w.next(1 * std.time.ns_per_s)) |ev| {
            var e = ev;
            defer e.deinit(testing.allocator);
            if (e.kind == .created and std.mem.eql(u8, e.path, "new.txt")) saw_created = true;
            if (e.kind == .deleted and std.mem.eql(u8, e.path, "old.txt")) saw_deleted = true;
        } else break;
    }
    try testing.expect(saw_created);
    try testing.expect(saw_deleted);
}
