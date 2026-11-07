//! Best-effort transactional batch writes.
//!
//! `writeMany` has two phases:
//!  1. Validate every spec, inspect existing targets, and write a synced
//!     temporary file in each target directory.
//!  2. Move existing targets aside (when `backup_existing`) and rename every
//!     temporary file into place.
//!
//! If phase 1 fails, temporary files are removed and no target is touched.
//! If phase 2 fails, already committed targets are restored from backups,
//! new targets are removed, and the original error is returned.
//!
//! This is *not* crash-atomic across files: a power loss between two renames
//! can leave a partially applied batch. It only guarantees process-level
//! rollback for errors observed during the call.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const types = @import("batch_types.zig");
const ops = @import("batch_ops.zig");

pub const FileSpec = types.FileSpec;
pub const BatchOptions = types.BatchOptions;
pub const BatchStats = types.BatchStats;

/// Internal test hook: when set, the commit step at this spec index fails
/// with `test_commit_error`. Not part of the public API.
var test_fail_commit_index: ?usize = null;
var test_commit_error: anyerror = error.Unexpected;

/// Writes all `specs` transactionally (best effort) beneath `dir`.
///
/// Paths are relative to `dir` and may contain subdirectories; every parent
/// directory must already exist. Duplicate paths return
/// `error.DuplicatePath`. Existing directories at a target path return
/// `error.IsDir`.
pub fn writeMany(
    allocator: Allocator,
    dir: Io.Dir,
    io: Io,
    specs: []const FileSpec,
    options: BatchOptions,
) !BatchStats {
    if (specs.len == 0) return .{ .files = 0, .backups = 0, .bytes = 0 };

    // Validate everything and reject duplicate targets before touching disk.
    var seen: std.StringHashMap(void) = .init(allocator);
    defer seen.deinit();
    for (specs) |spec| {
        try ops.validatePath(spec.path);
        const gop = try seen.getOrPut(spec.path);
        if (gop.found_existing) return error.DuplicatePath;
    }

    const prepared = try allocator.alloc(ops.Prepared, specs.len);
    defer allocator.free(prepared);

    var parents = ops.ParentCache.init(allocator, dir, io);
    defer parents.deinit();

    var initialized: usize = 0;
    defer {
        for (prepared[0..initialized]) |*p| {
            allocator.free(p.parent);
            allocator.free(p.temp_name);
            if (p.backup_name) |backup| allocator.free(backup);
        }
    }

    var stats: BatchStats = .{ .files = specs.len, .backups = 0, .bytes = 0 };

    // Phase A cleanup: remove any temporary files written before the failure.
    errdefer ops.deleteTemps(&parents, prepared[0..initialized]);

    for (specs, 0..) |spec, index| {
        prepared[index] = try ops.prepareOne(allocator, &parents, io, spec, options);
        initialized = index + 1;
        stats.bytes += @as(u64, @intCast(spec.bytes.len));
    }

    // Phase B cleanup: restore backups and remove new targets. Runs before
    // the phase A cleanup because it is registered later.
    errdefer ops.rollback(&parents, prepared[0..initialized]);

    for (prepared[0..initialized], 0..) |*p, index| {
        if (test_fail_commit_index) |fail_index| {
            if (fail_index == index) {
                test_fail_commit_index = null;
                return test_commit_error;
            }
        }
        try ops.commitOne(allocator, &parents, p, options);
        if (p.backup_name != null) stats.backups += 1;
    }

    if (options.sync_dir) try ops.syncParents(allocator, &parents, prepared[0..initialized]);

    ops.deleteBackups(&parents, prepared[0..initialized]);
    return stats;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testPermissions(bits: u32) Io.File.Permissions {
    if (comptime @hasDecl(Io.File.Permissions, "fromMode")) {
        return .fromMode(@intCast(bits));
    }
    return .default_file;
}

fn expectNoArtifacts(dir: Io.Dir, io: Io) !void {
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        try testing.expect(std.mem.indexOf(u8, entry.name, ".fsz-tmp-") == null);
        try testing.expect(std.mem.indexOf(u8, entry.name, ".fsz-bak-") == null);
    }
}

fn readAll(dir: Io.Dir, io: Io, sub_path: []const u8) ![]u8 {
    return dir.readFileAlloc(io, sub_path, testing.allocator, .limited(1024));
}

test "writeMany replaces all files and cleans up" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    try tmp.dir.createDirPath(io, "sub");
    {
        var file = try tmp.dir.createFile(io, "one.txt", .{
            .truncate = true,
            .permissions = testPermissions(0o700),
        });
        defer file.close(io);
        try file.writeStreamingAll(io, "one-old");
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/two.txt", .data = "two-old" });

    const specs = [_]FileSpec{
        .{ .path = "one.txt", .bytes = "one-new" },
        .{ .path = "sub/two.txt", .bytes = "two-new-longer" },
        .{ .path = "sub/three.txt", .bytes = "three-new", .mode = testPermissions(0o640) },
    };

    const stats = try writeMany(a, tmp.dir, io, &specs, .{});
    try testing.expectEqual(@as(usize, 3), stats.files);
    try testing.expectEqual(@as(usize, 2), stats.backups);
    try testing.expectEqual(@as(u64, 30), stats.bytes);

    const one = try readAll(tmp.dir, io, "one.txt");
    defer a.free(one);
    try testing.expectEqualStrings("one-new", one);

    const two = try readAll(tmp.dir, io, "sub/two.txt");
    defer a.free(two);
    try testing.expectEqualStrings("two-new-longer", two);

    const three = try readAll(tmp.dir, io, "sub/three.txt");
    defer a.free(three);
    try testing.expectEqualStrings("three-new", three);

    if (comptime @hasDecl(Io.File.Permissions, "toMode")) {
        const one_st = try tmp.dir.statFile(io, "one.txt", .{});
        try testing.expectEqual(@as(std.posix.mode_t, 0o700), one_st.permissions.toMode() & 0o777);
        const three_st = try tmp.dir.statFile(io, "sub/three.txt", .{});
        try testing.expectEqual(@as(std.posix.mode_t, 0o640), three_st.permissions.toMode() & 0o777);
    }

    try expectNoArtifacts(tmp.dir, io);
    var sub = try tmp.dir.openDir(io, "sub", .{ .iterate = true });
    defer sub.close(io);
    try expectNoArtifacts(sub, io);
}

test "phase A failure removes temps and leaves originals" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    try tmp.dir.writeFile(io, .{ .sub_path = "keep.txt", .data = "original" });

    const specs = [_]FileSpec{
        .{ .path = "keep.txt", .bytes = "replacement" },
        .{ .path = "missing/child.txt", .bytes = "x" },
    };
    try testing.expectError(error.FileNotFound, writeMany(a, tmp.dir, io, &specs, .{}));

    const data = try readAll(tmp.dir, io, "keep.txt");
    defer a.free(data);
    try testing.expectEqualStrings("original", data);
    try expectNoArtifacts(tmp.dir, io);
}

test "commit failure rolls back committed files" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    try tmp.dir.writeFile(io, .{ .sub_path = "one.txt", .data = "one-old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "two.txt", .data = "two-old" });

    const specs = [_]FileSpec{
        .{ .path = "one.txt", .bytes = "one-new" },
        .{ .path = "new.txt", .bytes = "new-file" },
        .{ .path = "two.txt", .bytes = "two-new" },
    };

    test_fail_commit_index = 2;
    test_commit_error = error.TestForcedCommitFailure;
    defer {
        test_fail_commit_index = null;
        test_commit_error = error.Unexpected;
    }

    try testing.expectError(
        error.TestForcedCommitFailure,
        writeMany(a, tmp.dir, io, &specs, .{}),
    );

    const one = try readAll(tmp.dir, io, "one.txt");
    defer a.free(one);
    try testing.expectEqualStrings("one-old", one);

    const two = try readAll(tmp.dir, io, "two.txt");
    defer a.free(two);
    try testing.expectEqualStrings("two-old", two);

    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "new.txt", .{}));
    try expectNoArtifacts(tmp.dir, io);
}

fn writeManyWithAllocator(
    allocator: Allocator,
    dir: Io.Dir,
    io: Io,
    specs: []const FileSpec,
) !void {
    _ = writeMany(allocator, dir, io, specs, .{}) catch |err| {
        try expectNoArtifacts(dir, io);
        return err;
    };
    try expectNoArtifacts(dir, io);
}

test "writeMany survives allocation failure" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    try tmp.dir.writeFile(io, .{ .sub_path = "one.txt", .data = "one-old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "two.txt", .data = "two-old" });

    const specs = [_]FileSpec{
        .{ .path = "one.txt", .bytes = "one-new" },
        .{ .path = "two.txt", .bytes = "two-new" },
    };
    try testing.checkAllAllocationFailures(
        a,
        writeManyWithAllocator,
        .{ tmp.dir, io, &specs },
    );
}

test "empty batch, duplicate paths, and directory targets" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    const empty = try writeMany(a, tmp.dir, io, &.{}, .{});
    try testing.expectEqual(@as(usize, 0), empty.files);
    try testing.expectEqual(@as(u64, 0), empty.bytes);

    const duplicates = [_]FileSpec{
        .{ .path = "same.txt", .bytes = "a" },
        .{ .path = "same.txt", .bytes = "b" },
    };
    try testing.expectError(
        error.DuplicatePath,
        writeMany(a, tmp.dir, io, &duplicates, .{}),
    );

    try tmp.dir.createDirPath(io, "dir-target");
    const dir_target = [_]FileSpec{
        .{ .path = "dir-target", .bytes = "x" },
    };
    try testing.expectError(
        error.IsDir,
        writeMany(a, tmp.dir, io, &dir_target, .{}),
    );

    const absolute_target = [_]FileSpec{
        .{ .path = "/fsz-absolute-target", .bytes = "x" },
    };
    try testing.expectError(
        error.InvalidPath,
        writeMany(a, tmp.dir, io, &absolute_target, .{}),
    );
    try expectNoArtifacts(tmp.dir, io);
}
