//! Event kind/suffix filtering and per-path debouncing for the watcher
//! facade. Both backends benefit because filtering happens after the backend
//! produces an event.

const std = @import("std");
const Allocator = std.mem.Allocator;
const event = @import("event.zig");

/// Bitmask of event kinds to deliver. All fields default to false, so
/// `.kinds = .{ .modified = true }` selects modified events only.
pub const KindFilter = packed struct(u6) {
    created: bool = false,
    modified: bool = false,
    deleted: bool = false,
    renamed: bool = false,
    overflow: bool = false,
    other: bool = false,

    pub const all: KindFilter = .{
        .created = true,
        .modified = true,
        .deleted = true,
        .renamed = true,
        .overflow = true,
        .other = true,
    };

    pub fn accepts(self: KindFilter, kind: event.Kind) bool {
        return switch (kind) {
            .created => self.created,
            .modified => self.modified,
            .deleted => self.deleted,
            .renamed => self.renamed,
            .overflow => self.overflow,
            .other => self.other,
        };
    }

    pub fn isAll(self: KindFilter) bool {
        return self.created and self.modified and self.deleted and
            self.renamed and self.overflow and self.other;
    }
};

pub const Filter = struct {
    kinds: KindFilter = .all,
    /// Suffixes matched with `std.mem.endsWith` against the event's new path.
    /// An empty slice means all suffixes. Overflow markers are never dropped.
    extensions: []const []const u8 = &.{},

    pub fn accepts(self: Filter, ev: *const event.Event) bool {
        if (ev.overflow) return true;
        if (!self.kinds.accepts(ev.kind)) return false;
        if (ev.path.len == 0) return true;
        if (self.extensions.len == 0) return true;
        for (self.extensions) |ext| {
            if (std.mem.endsWith(u8, ev.path, ext)) return true;
        }
        return false;
    }

    pub fn isPassthrough(self: Filter) bool {
        return self.kinds.isAll() and self.extensions.len == 0;
    }
};

/// Leading-edge per-path debouncer: the first event for a path is emitted;
/// further events for the same path within `window_ns` are dropped. The
/// window restarts when a suppressed event is seen.
pub const Debouncer = struct {
    allocator: Allocator,
    window_ns: u64,
    last: std.StringHashMap(i96),

    /// Number of tracked paths above which stale entries are pruned.
    pub const prune_threshold: usize = 4096;

    pub fn init(allocator: Allocator, window_ns: u64) Debouncer {
        return .{
            .allocator = allocator,
            .window_ns = window_ns,
            .last = .init(allocator),
        };
    }

    pub fn deinit(self: *Debouncer) void {
        var it = self.last.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.last.deinit();
        self.* = undefined;
    }

    /// Returns true when an event for `path` should be delivered.
    /// Empty paths (overflow markers) always pass through.
    pub fn shouldEmit(self: *Debouncer, path: []const u8, now_ns: i96) !bool {
        if (self.window_ns == 0 or path.len == 0) return true;
        const window: i96 = @intCast(self.window_ns);

        if (self.last.getPtr(path)) |last_seen| {
            if (now_ns - last_seen.* < window) return false;
            last_seen.* = now_ns;
            return true;
        }

        const key = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(key);
        try self.last.put(key, now_ns);
        self.prune(now_ns, window);
        return true;
    }

    fn prune(self: *Debouncer, now_ns: i96, window: i96) void {
        if (self.last.count() <= prune_threshold) return;

        var stale: std.ArrayList([]const u8) = .empty;
        defer stale.deinit(self.allocator);

        var it = self.last.iterator();
        while (it.next()) |kv| {
            if (now_ns - kv.value_ptr.* >= window) {
                stale.append(self.allocator, kv.key_ptr.*) catch return;
            }
        }
        for (stale.items) |key| {
            if (self.last.fetchRemove(key)) |kv| self.allocator.free(kv.key);
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "kind filter bitmask" {
    try testing.expect(KindFilter.all.accepts(.created));
    try testing.expect(KindFilter.all.accepts(.other));
    try testing.expect(KindFilter.all.accepts(.overflow));

    const modified_only: KindFilter = .{ .modified = true };
    try testing.expect(modified_only.accepts(.modified));
    try testing.expect(!modified_only.accepts(.created));
    try testing.expect(!modified_only.accepts(.deleted));
    try testing.expect(!modified_only.accepts(.renamed));
    try testing.expect(!modified_only.accepts(.overflow));
    try testing.expect(!modified_only.accepts(.other));
    try testing.expect(!modified_only.isAll());

    const none: KindFilter = .{};
    for ([_]event.Kind{ .created, .modified, .deleted, .renamed, .overflow, .other }) |kind| {
        try testing.expect(!none.accepts(kind));
    }
}

test "extension filter uses suffixes and keeps overflow" {
    var ev: event.Event = .{
        .kind = .created,
        .path = @constCast("src/main.zig"),
    };
    try testing.expect((Filter{ .extensions = &.{".zig"} }).accepts(&ev));
    try testing.expect((Filter{ .extensions = &.{ ".txt", ".zon" } }).accepts(&ev) == false);
    try testing.expect((Filter{}).accepts(&ev));

    var overflow: event.Event = .{
        .kind = .overflow,
        .path = @constCast(""),
        .overflow = true,
    };
    try testing.expect((Filter{ .extensions = &.{".zig"} }).accepts(&overflow));
    // Overflow markers bypass kind filters so recovery is never hidden.
    try testing.expect((Filter{ .kinds = .{ .modified = true } }).accepts(&overflow));
}

test "debouncer leading edge and window expiry" {
    var d = Debouncer.init(testing.allocator, 100);
    defer d.deinit();

    try testing.expect(try d.shouldEmit("a.txt", 0));
    try testing.expect(!try d.shouldEmit("a.txt", 50));
    try testing.expect(!try d.shouldEmit("a.txt", 99));
    try testing.expect(try d.shouldEmit("a.txt", 100));

    // Different paths have independent windows.
    try testing.expect(try d.shouldEmit("b.txt", 100));
    try testing.expect(!try d.shouldEmit("b.txt", 101));

    // Suppressed events do not restart the window.
    try testing.expect(try d.shouldEmit("a.txt", 200));

    // Empty paths (overflow markers) bypass debouncing.
    try testing.expect(try d.shouldEmit("", 200));
    try testing.expect(try d.shouldEmit("", 200));
}
