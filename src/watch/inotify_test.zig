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
