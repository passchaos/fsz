//! Integration-style tests for the Linux inotify backend.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const inotify = @import("inotify.zig");
const event = @import("event.zig");

fn nowNs(io: Io) i96 {
    return Io.Timestamp.now(io, .awake).nanoseconds;
}

fn expectEvent(
    w: *inotify.Inotify,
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

fn openInotify(tmp: *testing.TmpDir, recursive: bool) !inotify.Inotify {
    const io = testing.io;
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    return inotify.Inotify.init(testing.allocator, io, path_buf[0..n], .{
        .recursive = recursive,
    }) catch |err| switch (err) {
        error.Unsupported, error.SystemResources, error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
}

test "inotify create modify delete" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var w = try openInotify(&tmp, true);
    defer w.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    try expectEvent(&w, .created, "a.txt", 5 * std.time.ns_per_s);

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one-two" });
    try expectEvent(&w, .modified, "a.txt", 5 * std.time.ns_per_s);

    try tmp.dir.deleteFile(io, "a.txt");
    try expectEvent(&w, .deleted, "a.txt", 5 * std.time.ns_per_s);
}

test "inotify rename pairs old path" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var w = try openInotify(&tmp, true);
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

test "inotify recursive watch for new directory" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var w = try openInotify(&tmp, true);
    defer w.deinit();

    try tmp.dir.createDir(io, "sub", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/a.txt", .data = "x" });
    try expectEvent(&w, .created, "sub/a.txt", 5 * std.time.ns_per_s);
}

test "inotify queue overflow emits overflow event" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    var w = inotify.Inotify.init(testing.allocator, io, path_buf[0..n], .{
        .max_queue = 1,
        .coalesce = false,
    }) catch |err| switch (err) {
        error.Unsupported, error.SystemResources, error.SystemFdQuotaExceeded, error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    defer w.deinit();

    // Generate far more events than the one-slot queue can hold before the
    // first read.
    for (0..128) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "burst-{d}.txt", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    }

    const deadline = nowNs(io) + 5 * std.time.ns_per_s;
    var found = false;
    while (nowNs(io) < deadline) {
        if (try w.next(5 * std.time.ns_per_s)) |ev| {
            var e = ev;
            defer e.deinit(testing.allocator);
            if (e.kind == .overflow and e.overflow) {
                found = true;
                break;
            }
        } else break;
    }
    try testing.expect(found);
}

test "inotify initial snapshot covers pre-existing tree" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "existing.txt", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/nested.txt", .data = "y" });

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    var w = inotify.Inotify.init(testing.allocator, io, path_buf[0..n], .{}) catch |err| switch (err) {
        error.Unsupported, error.SystemResources, error.SystemFdQuotaExceeded, error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    defer w.deinit();

    try testing.expect(w.snapshot.contains("existing.txt"));
    try testing.expect(w.snapshot.contains("sub"));
    try testing.expect(w.snapshot.contains("sub/nested.txt"));

    try w.rescan();

    // A rescan immediately after init must not report the pre-existing tree
    // as newly created.
    const deadline = nowNs(io) + 300 * std.time.ns_per_ms;
    while (nowNs(io) < deadline) {
        const remaining: u64 = @intCast(deadline - nowNs(io));
        if (try w.next(remaining)) |ev| {
            var e = ev;
            defer e.deinit(testing.allocator);
            try testing.expect(e.kind != .created);
        } else break;
    }
}

test "inotify directory rename snapshots the moved subtree" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    try tmp.dir.createDirPath(io, "dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "dir/child.txt", .data = "x" });

    var w = try openInotify(&tmp, true);
    defer w.deinit();

    try tmp.dir.rename("dir", tmp.dir, "dir2", io);
    try expectEvent(&w, .renamed, "dir2", 5 * std.time.ns_per_s);

    try testing.expect(w.snapshot.contains("dir2/child.txt"));
    try testing.expect(!w.snapshot.contains("dir/child.txt"));
}

test "inotify rescan synthesizes missed created and deleted paths" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    try tmp.dir.writeFile(io, .{ .sub_path = "kept.txt", .data = "x" });

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    var w = inotify.Inotify.init(testing.allocator, io, path_buf[0..n], .{}) catch |err| switch (err) {
        error.Unsupported, error.SystemResources, error.SystemFdQuotaExceeded, error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    defer w.deinit();

    // Simulate a missed creation by forgetting an existing path, and a missed
    // deletion by remembering a path that no longer exists.
    if (w.snapshot.fetchRemove("kept.txt")) |kv| testing.allocator.free(kv.key);
    try w.snapshot.put(try testing.allocator.dupe(u8, "ghost.txt"), .file);

    try w.rescan();

    var saw_created = false;
    var saw_deleted = false;
    const deadline = nowNs(io) + 5 * std.time.ns_per_s;
    while (nowNs(io) < deadline and !(saw_created and saw_deleted)) {
        if (try w.next(1 * std.time.ns_per_s)) |ev| {
            var e = ev;
            defer e.deinit(testing.allocator);
            if (e.kind == .created and std.mem.eql(u8, e.path, "kept.txt")) saw_created = true;
            if (e.kind == .deleted and std.mem.eql(u8, e.path, "ghost.txt")) saw_deleted = true;
        } else break;
    }
    try testing.expect(saw_created);
    try testing.expect(saw_deleted);
}
