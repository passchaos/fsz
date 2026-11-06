const std = @import("std");
const builtin = @import("builtin");
const fsz = @import("fsz");
const testing = std.testing;
const Io = std.Io;

fn absolute(tmp: *testing.TmpDir, io: Io, name: []const u8) ![]u8 {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    return fsz.path.join(testing.allocator, &.{ buf[0..n], name });
}

test "end-to-end primitives" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    try tmp.dir.createDirPath(io, "data/sub");
    try fsz.atomic.writeFile(tmp.dir, io, "data/a.txt", "alpha", .{});
    try fsz.atomic.writeFile(tmp.dir, io, "data/sub/b.txt", "bravo", .{ .sync_dir = true });
    try fsz.atomic.writeFile(tmp.dir, io, "data/ignored.bin", "bin", .{ .sync_data = false });

    const entries = try fsz.walk.collect(a, tmp.dir, io, .{
        .extension = ".txt",
        .include_dirs = false,
    });
    defer fsz.walk.free(a, entries);
    try testing.expectEqual(@as(usize, 2), entries.len);
    try testing.expectEqualStrings("data/a.txt", entries[0].path);
    try testing.expectEqualStrings("data/sub/b.txt", entries[1].path);
    try testing.expectEqual(@as(u64, 5), entries[0].size);

    try testing.expect(fsz.glob.matches("data/**/*.txt", entries[0].path));
    try testing.expect(fsz.glob.matches("data/**/*.txt", entries[1].path));
    try testing.expect(!fsz.glob.matches("data/*.txt", entries[1].path));

    const stats = try fsz.copy.copyTree(a, io, tmp.dir, "data", tmp.dir, "backup", .{});
    try testing.expectEqual(@as(usize, 3), stats.files);
    try testing.expectEqual(@as(usize, 2), stats.dirs);

    const copied = try tmp.dir.readFileAlloc(io, "backup/sub/b.txt", a, .limited(64));
    defer a.free(copied);
    try testing.expectEqualStrings("bravo", copied);

    const abs_file = try absolute(&tmp, io, "backup/a.txt");
    defer a.free(abs_file);
    var map = try fsz.mmap.Map.openReadOnly(io, abs_file);
    defer map.deinit();
    try testing.expectEqualStrings("alpha", map.bytes());

    try fsz.durable.syncPath(io, abs_file);

    const lock_abs = try absolute(&tmp, io, "data.lock");
    defer a.free(lock_abs);
    var lock = try fsz.lock.FileLock.acquire(io, lock_abs, .exclusive, .@"try");
    defer lock.deinit();
    try testing.expectError(
        error.WouldBlock,
        fsz.lock.FileLock.acquire(io, lock_abs, .exclusive, .@"try"),
    );

    var temp_file = try fsz.temp.createFile(a, tmp.dir, io, .{ .prefix = "it-", .suffix = ".tmp" });
    var temp_file_active = true;
    defer if (temp_file_active) temp_file.deinit(io);
    try temp_file.file.writeStreamingAll(io, "temporary");
    const temp_name = try a.dupe(u8, temp_file.path());
    defer a.free(temp_name);
    temp_file.deinit(io);
    temp_file_active = false;
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, temp_name, .{}));

    try fsz.copy.removeTree(io, tmp.dir, "backup", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "backup", .{}));
}

test "polling watcher observes copied tree changes" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    try tmp.dir.createDirPath(io, "tree");
    try fsz.atomic.writeFile(tmp.dir, io, "tree/one.txt", "1", .{});

    const abs = try absolute(&tmp, io, "tree");
    defer a.free(abs);

    var watcher = try fsz.watch.Watcher.init(a, io, abs, .{
        .backend = .poll,
        .poll_interval_ns = 10 * std.time.ns_per_ms,
    });
    defer watcher.deinit();

    try fsz.atomic.writeFile(tmp.dir, io, "tree/two.txt", "2", .{});

    const deadline = Io.Timestamp.now(io, .awake).nanoseconds + 5 * std.time.ns_per_s;
    var found = false;
    while (Io.Timestamp.now(io, .awake).nanoseconds < deadline) {
        if (try watcher.next(5 * std.time.ns_per_s)) |ev| {
            var e = ev;
            defer e.deinit(a);
            if (e.kind == .created and std.mem.eql(u8, e.path, "two.txt")) {
                found = true;
                break;
            }
        } else break;
    }
    try testing.expect(found);
}

test "path, glob, atomic, and copy additions" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    const resolved = try fsz.path.resolve(a, "/srv/data", "../logs/app.txt");
    defer a.free(resolved);
    try testing.expectEqualStrings("/srv/logs/app.txt", resolved);
    try testing.expect(fsz.path.isSubpath("/srv", resolved));
    try testing.expect(!fsz.path.isSubpath("/srv", "/srv"));

    const renamed = try fsz.path.withExtension(a, "src/main.zig", "zon");
    defer a.free(renamed);
    try testing.expectEqualStrings("src/main.zon", renamed);

    try testing.expect(fsz.glob.matchesWith("src/**/*.{zig,zon}", "src/a/main.zig", .{}));
    try testing.expect(fsz.glob.matchesWith("SRC/**/*.ZIG", "src/main.zig", .{
        .case_insensitive = true,
    }));
    try testing.expect(!fsz.glob.matchesWith("a\\*b", "axxb", .{}));

    try fsz.atomic.writeFile(tmp.dir, io, "app.txt", "v1", .{
        .mode = .fromMode(0o700),
        .sync_data = false,
    });
    try fsz.atomic.writeFile(tmp.dir, io, "app.txt", "v2", .{ .sync_data = false });
    const app_st = try tmp.dir.statFile(io, "app.txt", .{});
    if (comptime @hasDecl(Io.File.Permissions, "toMode")) {
        try testing.expectEqual(@as(std.posix.mode_t, 0o700), app_st.permissions.toMode() & 0o777);
    }

    try tmp.dir.createDirPath(io, "src/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.txt", .data = "alpha" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/b.bin", .data = "bravo" });
    {
        var f = try tmp.dir.openFile(io, "src/a.txt", .{ .mode = .read_write });
        defer f.close(io);
        try f.setTimestamps(io, .{
            .modify_timestamp = .{ .new = .{ .nanoseconds = 1_600_000_000_123_456_789 } },
        });
    }
    const src_mtime = (try tmp.dir.statFile(io, "src/a.txt", .{})).mtime;

    const stats = try fsz.copy.copyTree(a, io, tmp.dir, "src", tmp.dir, "dst", .{
        .preserve_times = true,
        .hardlinks = .link,
    });
    try testing.expectEqual(@as(usize, 2), stats.files);
    const dst_mtime = (try tmp.dir.statFile(io, "dst/a.txt", .{})).mtime;
    try testing.expectEqual(src_mtime.nanoseconds, dst_mtime.nanoseconds);
    if (stats.hardlink_fallbacks == 0) {
        const src_st = try tmp.dir.statFile(io, "src/a.txt", .{});
        const dst_st = try tmp.dir.statFile(io, "dst/a.txt", .{});
        try testing.expectEqual(src_st.inode, dst_st.inode);
    }
}

test "lock timeout, mmap window/resize, and watcher filters" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    const lock_abs = try absolute(&tmp, io, "integration.lock");
    defer a.free(lock_abs);
    var held = try fsz.lock.FileLock.acquire(io, lock_abs, .exclusive, .@"try");
    try testing.expectError(
        error.WouldBlock,
        fsz.lock.FileLock.acquireTimeout(io, lock_abs, .exclusive, 20 * std.time.ns_per_ms),
    );
    held.deinit();
    var reacquired = try fsz.lock.FileLock.acquireTimeout(io, lock_abs, .exclusive, 5 * std.time.ns_per_s);
    reacquired.deinit();

    var data: [8192]u8 = undefined;
    @memset(&data, 'z');
    try tmp.dir.writeFile(io, .{ .sub_path = "map.bin", .data = &data });
    const map_abs = try absolute(&tmp, io, "map.bin");
    defer a.free(map_abs);

    var window = try fsz.mmap.Map.openWindow(io, map_abs, .{ .offset = 4096, .len = 8 });
    defer window.deinit();
    try testing.expectEqualStrings("zzzzzzzz", window.bytes());
    if (comptime builtin.os.tag == .linux) try window.advise(.sequential);

    var whole = try fsz.mmap.Map.openReadWrite(io, map_abs);
    defer whole.deinit();
    try whole.resize(4);
    try testing.expectEqualStrings("zzzz", whole.bytes());

    try tmp.dir.createDirPath(io, "watched");
    try fsz.atomic.writeFile(tmp.dir, io, "watched/seen.txt", "1", .{ .sync_data = false });
    const watch_abs = try absolute(&tmp, io, "watched");
    defer a.free(watch_abs);

    var watcher = try fsz.watch.Watcher.init(a, io, watch_abs, .{
        .backend = .poll,
        .poll_interval_ns = 10 * std.time.ns_per_ms,
        .kinds = .{ .created = true },
        .extensions = &.{".txt"},
    });
    defer watcher.deinit();

    try fsz.atomic.writeFile(tmp.dir, io, "watched/seen.txt", "2", .{ .sync_data = false });
    try fsz.atomic.writeFile(tmp.dir, io, "watched/new.txt", "new", .{ .sync_data = false });
    try fsz.atomic.writeFile(tmp.dir, io, "watched/other.log", "log", .{ .sync_data = false });

    const deadline = Io.Timestamp.now(io, .awake).nanoseconds + 5 * std.time.ns_per_s;
    var saw_new = false;
    while (Io.Timestamp.now(io, .awake).nanoseconds < deadline) {
        if (try watcher.next(5 * std.time.ns_per_s)) |ev| {
            var e = ev;
            defer e.deinit(a);
            try testing.expectEqual(fsz.watch.EventKind.created, e.kind);
            try testing.expect(!std.mem.endsWith(u8, e.path, ".log"));
            if (std.mem.eql(u8, e.path, "new.txt")) {
                saw_new = true;
                break;
            }
        } else break;
    }
    try testing.expect(saw_new);
}

test "path and walk stay consistent" {
    const a = testing.allocator;
    const rel = try fsz.path.relative(a, "/tmp/root/a", "/tmp/root/b/c.txt");
    defer a.free(rel);
    try testing.expectEqualStrings("../b/c.txt", rel);

    const safe = try fsz.path.sanitizeRelative(a, "a/./b/../c.txt");
    defer a.free(safe);
    try testing.expectEqualStrings("a/c.txt", safe);

    try testing.expectError(error.PathEscape, fsz.path.sanitizeRelative(a, "../outside"));
}
