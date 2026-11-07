//! Tests for the `watch` facade and backend selection.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;
const watch = @import("watch.zig");
const Watcher = watch.Watcher;
const Options = watch.Options;
const Backend = watch.Backend;
const EventKind = watch.EventKind;

fn nowNs(io: Io) i96 {
    return Io.Timestamp.now(io, .awake).nanoseconds;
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
