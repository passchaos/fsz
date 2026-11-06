//! Filesystem watching with a Linux inotify backend and a portable polling
//! fallback.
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
pub const inotify = @import("watch/inotify.zig");
pub const poll = @import("watch/poll.zig");

pub const Event = event.Event;
pub const EventKind = event.Kind;

pub const Backend = enum {
    /// Use inotify on Linux, falling back to polling when it is unavailable.
    auto,
    /// Require the Linux inotify backend; returns `error.Unsupported`
    /// elsewhere.
    inotify,
    /// Always use the polling backend.
    poll,
};

pub const Options = struct {
    /// Watch subdirectories recursively (inotify) or scan recursively
    /// (polling).
    recursive: bool = true,
    /// Follow symlinked directories when polling. The inotify backend does
    /// not follow symlinks.
    follow_symlinks: bool = false,
    /// Maximum number of events buffered before an overflow marker is
    /// emitted.
    max_queue: usize = 1024,
    /// Drop adjacent duplicate events (same kind and paths).
    coalesce: bool = true,
    /// Polling scan interval. Ignored by inotify.
    poll_interval_ns: u64 = 50 * std.time.ns_per_ms,
    backend: Backend = .auto,
};

pub const Watcher = struct {
    allocator: Allocator,
    io: Io,
    impl: union(enum) {
        inotify: inotify.Inotify,
        poll: poll.Poll,
    },

    pub fn init(
        allocator: Allocator,
        io: Io,
        path_str: []const u8,
        options: Options,
    ) !Watcher {
        switch (options.backend) {
            .poll => return .{
                .allocator = allocator,
                .io = io,
                .impl = .{ .poll = try poll.Poll.init(allocator, io, path_str, .{
                    .recursive = options.recursive,
                    .follow_symlinks = options.follow_symlinks,
                    .max_queue = options.max_queue,
                    .coalesce = options.coalesce,
                    .poll_interval_ns = options.poll_interval_ns,
                }) },
            },
            .inotify => {
                if (comptime builtin.os.tag != .linux) return error.Unsupported;
                return .{
                    .allocator = allocator,
                    .io = io,
                    .impl = .{ .inotify = try inotify.Inotify.init(allocator, io, path_str, .{
                        .recursive = options.recursive,
                        .max_queue = options.max_queue,
                        .coalesce = options.coalesce,
                    }) },
                };
            },
            .auto => {
                if (comptime builtin.os.tag == .linux) {
                    if (inotify.Inotify.init(allocator, io, path_str, .{
                        .recursive = options.recursive,
                        .max_queue = options.max_queue,
                        .coalesce = options.coalesce,
                    })) |be| {
                        return .{
                            .allocator = allocator,
                            .io = io,
                            .impl = .{ .inotify = be },
                        };
                    } else |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => {},
                    }
                }
                return .{
                    .allocator = allocator,
                    .io = io,
                    .impl = .{ .poll = try poll.Poll.init(allocator, io, path_str, .{
                        .recursive = options.recursive,
                        .follow_symlinks = options.follow_symlinks,
                        .max_queue = options.max_queue,
                        .coalesce = options.coalesce,
                        .poll_interval_ns = options.poll_interval_ns,
                    }) },
                };
            },
        }
    }

    /// Waits up to `timeout_ns` for the next event. `std.math.maxInt(u64)`
    /// waits indefinitely. Returns `null` on timeout.
    pub fn next(self: *Watcher, timeout_ns: u64) !?Event {
        return switch (self.impl) {
            .inotify => |*be| be.next(timeout_ns),
            .poll => |*be| be.next(timeout_ns),
        };
    }

    pub fn deinit(self: *Watcher) void {
        switch (self.impl) {
            .inotify => |*be| be.deinit(),
            .poll => |*be| be.deinit(),
        }
        self.* = undefined;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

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
