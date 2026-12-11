//! Filesystem watching with native inotify (Linux), FSEvents (macOS),
//! kqueue (BSD) and ReadDirectoryChangesW (Windows) backends plus a portable
//! polling fallback.
//!
//! Runtime verification: the native Linux inotify backend and the macOS
//! FSEvents backend are tested on their hosts (`zig build test-watch`). The
//! kqueue and Windows backends are compile-verified only and must not be
//! described as runtime-tested.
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
const common = @import("watch/common.zig");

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
pub const kqueue = if (kqueue_supported)
    @import("watch/kqueue.zig")
else
    @import("watch/kqueue_unsupported.zig");
/// macOS CoreServices FSEvents backend. FSEvents is recursive by nature and
/// does not open one descriptor per path, so it is the default on macOS.
pub const fsevents = if (builtin.os.tag == .macos)
    @import("watch/fsevents.zig")
else
    @import("watch/fsevents_unsupported.zig");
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
    /// polling when it is unavailable. macOS prefers FSEvents over kqueue.
    auto,
    /// Require the Linux inotify backend; returns `error.Unsupported`
    /// elsewhere.
    inotify,
    /// Require the macOS CoreServices FSEvents backend; returns
    /// `error.Unsupported` elsewhere.
    fsevents,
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
    fsevents: fsevents.Fsevents,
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
        .extensions = options.extensions,
    });
}

fn initInotify(
    allocator: Allocator,
    io: Io,
    path_str: []const u8,
    options: Options,
) !inotify.Inotify {
    return inotify.Inotify.init(allocator, io, path_str, .{
        .recursive = options.recursive,
        .max_queue = options.max_queue,
        .coalesce = options.coalesce,
        .rescan_max_entries = options.rescan_max_entries,
        .extensions = options.extensions,
    });
}

fn initFsevents(
    allocator: Allocator,
    io: Io,
    path_str: []const u8,
    options: Options,
) !fsevents.Fsevents {
    return fsevents.Fsevents.init(allocator, io, path_str, .{
        .recursive = options.recursive,
        .max_queue = options.max_queue,
        .coalesce = options.coalesce,
        .rescan_max_entries = options.rescan_max_entries,
        .extensions = options.extensions,
    });
}

fn initKqueue(
    allocator: Allocator,
    io: Io,
    path_str: []const u8,
    options: Options,
) !kqueue.Kqueue {
    return kqueue.Kqueue.init(allocator, io, path_str, .{
        .recursive = options.recursive,
        .max_queue = options.max_queue,
        .coalesce = options.coalesce,
        .rescan_max_entries = options.rescan_max_entries,
        // Per-file kqueue watches are only needed for modified events, and
        // can be limited to the caller's suffix filter.
        .watch_files = options.kinds.modified,
        .extensions = options.extensions,
    });
}

fn initWindows(
    allocator: Allocator,
    io: Io,
    path_str: []const u8,
    options: Options,
) !windows.WindowsWatcher {
    return windows.WindowsWatcher.init(allocator, io, path_str, .{
        .recursive = options.recursive,
        .max_queue = options.max_queue,
        .coalesce = options.coalesce,
        .rescan_max_entries = options.rescan_max_entries,
        .extensions = options.extensions,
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
                break :blk .{ .inotify = try initInotify(allocator, io, path_str, options) };
            },
            .fsevents => blk: {
                if (comptime builtin.os.tag != .macos) return error.Unsupported;
                break :blk .{ .fsevents = try initFsevents(allocator, io, path_str, options) };
            },
            .kqueue => blk: {
                if (comptime !kqueue_supported) return error.Unsupported;
                break :blk .{ .kqueue = try initKqueue(allocator, io, path_str, options) };
            },
            .windows => blk: {
                if (comptime builtin.os.tag != .windows) return error.Unsupported;
                break :blk .{ .windows = try initWindows(allocator, io, path_str, options) };
            },
            .auto => blk: {
                if (comptime builtin.os.tag == .linux) {
                    if (initInotify(allocator, io, path_str, options)) |be| {
                        break :blk .{ .inotify = be };
                    } else |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => {},
                    }
                } else if (comptime builtin.os.tag == .macos) {
                    if (initFsevents(allocator, io, path_str, options)) |be| {
                        break :blk .{ .fsevents = be };
                    } else |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => {},
                    }
                } else if (comptime kqueue_supported) {
                    if (initKqueue(allocator, io, path_str, options)) |be| {
                        break :blk .{ .kqueue = be };
                    } else |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => {},
                    }
                } else if (comptime builtin.os.tag == .windows) {
                    if (initWindows(allocator, io, path_str, options)) |be| {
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

        const deadline = common.Deadline.init(self.io, timeout_ns);

        while (true) {
            const remaining = deadline.remainingNs(self.io) orelse std.math.maxInt(u64);
            const maybe = try self.nextRaw(remaining);
            if (maybe == null) return null;

            var ev = maybe.?;
            if (!self.filter.accepts(&ev)) {
                ev.deinit(self.allocator);
                continue;
            }
            if (!try self.debouncer.shouldEmit(ev.path, common.nowNs(self.io))) {
                ev.deinit(self.allocator);
                continue;
            }
            return ev;
        }
    }

    fn nextRaw(self: *Watcher, timeout_ns: u64) !?Event {
        return switch (self.impl) {
            .inotify => |*be| be.next(timeout_ns),
            .fsevents => |*be| be.next(timeout_ns),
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
            .fsevents => |*be| be.rescan(),
            .kqueue => |*be| be.rescan(),
            .windows => |*be| be.rescan(),
            .poll => |*be| be.rescan(),
        };
    }

    pub fn deinit(self: *Watcher) void {
        self.debouncer.deinit();
        switch (self.impl) {
            .inotify => |*be| be.deinit(),
            .fsevents => |*be| be.deinit(),
            .kqueue => |*be| be.deinit(),
            .windows => |*be| be.deinit(),
            .poll => |*be| be.deinit(),
        }
        self.* = undefined;
    }
};

test {
    // `mapping` is a public namespace rather than a runtime dependency of the
    // facade, so reference it explicitly to include its pure mapping tests.
    _ = @import("watch/mapping.zig");
    // The backend module is referenced through `fsevents` above, but Zig only
    // includes tests from files the test build analyzes; on macOS include the
    // native backend explicitly.
    if (builtin.os.tag == .macos) _ = @import("watch/fsevents.zig");
    _ = @import("watch_test.zig");
}
