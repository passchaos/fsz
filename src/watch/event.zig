//! Watch event types and the bounded, coalescing event queue shared by the
//! inotify and polling backends.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum {
    created,
    modified,
    deleted,
    renamed,
    /// Synthetic marker: the backend lost track of changes and the caller
    /// should rescan. Also has `Event.overflow = true`.
    overflow,
    other,
};

pub const Event = struct {
    kind: Kind,
    /// Owned relative path. Empty only for overflow events.
    path: []u8,
    /// Owned previous path, present for `renamed` when the backend could
    /// pair the move.
    old_path: ?[]u8 = null,
    /// True for the synthetic overflow marker emitted after the bounded
    /// queue dropped events or the backend reported a loss of tracking.
    overflow: bool = false,

    pub fn deinit(self: *Event, allocator: Allocator) void {
        if (self.path.len > 0) allocator.free(self.path);
        if (self.old_path) |old| {
            if (old.len > 0) allocator.free(old);
        }
        self.* = undefined;
    }
};

pub const Queue = struct {
    allocator: Allocator,
    max: usize,
    coalesce: bool,
    items: std.ArrayList(Event) = .empty,
    head: usize = 0,
    overflow_pending: bool = false,

    pub fn init(allocator: Allocator, max: usize, coalesce: bool) Queue {
        return .{
            .allocator = allocator,
            .max = @max(max, 1),
            .coalesce = coalesce,
        };
    }

    pub fn deinit(self: *Queue) void {
        var i = self.head;
        while (i < self.items.items.len) : (i += 1) self.items.items[i].deinit(self.allocator);
        self.items.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Queue) usize {
        return self.items.items.len - self.head;
    }

    /// Takes ownership of `path` and `old_path`, freeing them on coalescing,
    /// overflow, or allocation failure.
    pub fn push(self: *Queue, kind: Kind, path: []u8, old_path: ?[]u8) !void {
        if (self.coalesce and self.items.items.len > self.head) {
            const last = &self.items.items[self.items.items.len - 1];
            if (last.kind == kind and std.mem.eql(u8, last.path, path) and
                optionalEql(last.old_path, old_path))
            {
                self.allocator.free(path);
                if (old_path) |old| self.allocator.free(old);
                return;
            }
        }

        if (self.items.items.len >= self.max) {
            // `items` includes entries before `head` that the caller already
            // popped. Reclaim those slots before declaring overflow; otherwise
            // the queue shrinks permanently as events are consumed.
            self.compact();
            if (self.items.items.len >= self.max) {
                self.allocator.free(path);
                if (old_path) |old| self.allocator.free(old);
                self.overflow_pending = true;
                return;
            }
        }

        self.items.append(self.allocator, .{
            .kind = kind,
            .path = path,
            .old_path = old_path,
        }) catch |err| {
            self.allocator.free(path);
            if (old_path) |old| self.allocator.free(old);
            return err;
        };
    }

    /// Moves live entries to the front and resets `head`. Called only when the
    /// backing list is at capacity and consumed slots may be reclaimed.
    fn compact(self: *Queue) void {
        if (self.head == 0) return;
        const remaining = self.items.items.len - self.head;
        if (remaining > 0) {
            std.mem.copyForwards(
                Event,
                self.items.items[0..remaining],
                self.items.items[self.head..],
            );
        }
        self.items.shrinkRetainingCapacity(remaining);
        self.head = 0;
    }

    /// Returns the next owned event. The caller must call `Event.deinit`.
    pub fn pop(self: *Queue) ?Event {
        if (self.head < self.items.items.len) {
            const ev = self.items.items[self.head];
            self.head += 1;
            if (self.head == self.items.items.len) {
                self.items.clearRetainingCapacity();
                self.head = 0;
            }
            return ev;
        }
        if (self.overflow_pending) {
            self.overflow_pending = false;
            return .{
                .kind = .overflow,
                .path = @constCast(&[_]u8{}),
                .overflow = true,
            };
        }
        return null;
    }

    pub fn notifyOverflow(self: *Queue) void {
        self.overflow_pending = true;
    }
};

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "queue coalesces adjacent identical events" {
    var q = Queue.init(testing.allocator, 8, true);
    defer q.deinit();

    try q.push(.modified, try testing.allocator.dupe(u8, "a"), null);
    try q.push(.modified, try testing.allocator.dupe(u8, "a"), null);
    try q.push(.created, try testing.allocator.dupe(u8, "b"), null);
    try testing.expectEqual(@as(usize, 2), q.count());

    var first = q.pop().?;
    defer first.deinit(testing.allocator);
    try testing.expectEqual(Kind.modified, first.kind);
    try testing.expectEqualStrings("a", first.path);

    var second = q.pop().?;
    defer second.deinit(testing.allocator);
    try testing.expectEqual(Kind.created, second.kind);
    try testing.expectEqualStrings("b", second.path);

    try testing.expect(q.pop() == null);
}

test "queue overflow marker" {
    var q = Queue.init(testing.allocator, 2, false);
    defer q.deinit();

    try q.push(.created, try testing.allocator.dupe(u8, "a"), null);
    try q.push(.created, try testing.allocator.dupe(u8, "b"), null);
    try q.push(.created, try testing.allocator.dupe(u8, "c"), null);

    var a = q.pop().?;
    defer a.deinit(testing.allocator);
    var b = q.pop().?;
    defer b.deinit(testing.allocator);
    var overflow = q.pop().?;
    defer overflow.deinit(testing.allocator);
    try testing.expect(overflow.overflow);
    try testing.expectEqual(Kind.overflow, overflow.kind);
    try testing.expectEqualStrings("", overflow.path);
    try testing.expect(q.pop() == null);
}

test "rename event keeps old path" {
    var q = Queue.init(testing.allocator, 4, true);
    defer q.deinit();
    try q.push(.renamed, try testing.allocator.dupe(u8, "new"), try testing.allocator.dupe(u8, "old"));
    var ev = q.pop().?;
    defer ev.deinit(testing.allocator);
    try testing.expectEqual(Kind.renamed, ev.kind);
    try testing.expectEqualStrings("new", ev.path);
    try testing.expectEqualStrings("old", ev.old_path.?);
}

test "queue reclaims consumed slots before overflowing" {
    var q = Queue.init(testing.allocator, 2, false);
    defer q.deinit();

    try q.push(.created, try testing.allocator.dupe(u8, "a"), null);
    try q.push(.created, try testing.allocator.dupe(u8, "b"), null);

    var a = q.pop().?;
    a.deinit(testing.allocator);

    // Only "b" is live, so "c" must fit without an overflow marker.
    try q.push(.created, try testing.allocator.dupe(u8, "c"), null);
    try testing.expectEqual(@as(usize, 2), q.count());
    try testing.expect(!q.overflow_pending);

    var b = q.pop().?;
    defer b.deinit(testing.allocator);
    try testing.expectEqualStrings("b", b.path);

    var c = q.pop().?;
    defer c.deinit(testing.allocator);
    try testing.expectEqualStrings("c", c.path);

    try testing.expect(q.pop() == null);
}

test "queue reuses a single consumed slot" {
    var q = Queue.init(testing.allocator, 1, false);
    defer q.deinit();

    try q.push(.created, try testing.allocator.dupe(u8, "a"), null);
    var a = q.pop().?;
    a.deinit(testing.allocator);

    try q.push(.created, try testing.allocator.dupe(u8, "b"), null);
    try testing.expect(!q.overflow_pending);

    var b = q.pop().?;
    defer b.deinit(testing.allocator);
    try testing.expectEqualStrings("b", b.path);
}

fn queueWithAllocator(allocator: Allocator) !void {
    var q = Queue.init(allocator, 4, true);
    defer q.deinit();

    try q.push(.created, try allocator.dupe(u8, "a"), null);
    try q.push(.modified, try allocator.dupe(u8, "b"), null);
    try q.push(.created, try allocator.dupe(u8, "c"), null);

    while (q.pop()) |ev| {
        var e = ev;
        e.deinit(allocator);
    }
}

test "queue survives allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, queueWithAllocator, .{});
}
