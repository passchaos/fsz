const std = @import("std");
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
