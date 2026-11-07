//! Shared plumbing for watcher backends.
//!
//! Every backend resolves its watch target the same way, uses the same
//! monotonic clock, and orders snapshot diffs bytewise. Keeping those pieces
//! here avoids subtle divergence between the inotify, kqueue, polling, and
//! Windows implementations.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const path = @import("../path.zig");

/// A resolved watch target.
///
/// For a directory watch, `abs` is the canonical directory and `file_filter`
/// is null. For a single-file watch, `abs` is the canonical parent directory,
/// `file_filter` is the file's basename, and `kind` is the kind reported for
/// the watched path itself.
pub const Root = struct {
    abs: []u8,
    file_filter: ?[]u8,
    kind: Io.File.Kind,

    pub fn isDir(self: Root) bool {
        return self.kind == .directory;
    }

    pub fn deinit(self: *Root, allocator: Allocator) void {
        allocator.free(self.abs);
        if (self.file_filter) |filter| allocator.free(filter);
        self.* = undefined;
    }
};

/// Canonicalizes `path_str` and splits it into the directory to watch plus an
/// optional basename filter.
pub fn resolveRoot(allocator: Allocator, io: Io, path_str: []const u8) !Root {
    const cwd = Io.Dir.cwd();
    const abs = try cwd.realPathFileAlloc(io, path_str, allocator);
    defer allocator.free(abs);
    const st = try cwd.statFile(io, path_str, .{});

    const root_abs = if (st.kind == .directory)
        try allocator.dupe(u8, abs)
    else
        try allocator.dupe(u8, path.dirname(abs));
    errdefer allocator.free(root_abs);

    const file_filter: ?[]u8 = if (st.kind == .directory)
        null
    else
        try allocator.dupe(u8, path.basename(abs));

    return .{ .abs = root_abs, .file_filter = file_filter, .kind = st.kind };
}

/// Monotonic wall-clock nanoseconds used for debouncing, rename grace
/// periods, polling intervals, and wait deadlines.
pub fn nowNs(io: Io) i96 {
    return Io.Timestamp.now(io, .awake).nanoseconds;
}

/// A timeout relative to construction time.
///
/// `remainingNs` returns `null` when no deadline is set (wait forever), `0`
/// when the deadline has passed, and the remaining nanoseconds otherwise.
pub const Deadline = struct {
    end_ns: ?i96,

    pub fn init(io: Io, timeout_ns: u64) Deadline {
        return .{
            .end_ns = if (timeout_ns == std.math.maxInt(u64))
                null
            else
                nowNs(io) + @as(i96, @intCast(timeout_ns)),
        };
    }

    pub fn remainingNs(self: Deadline, io: Io) ?u64 {
        const end = self.end_ns orelse return null;
        const now = nowNs(io);
        if (now >= end) return 0;
        return @intCast(end - now);
    }

    pub fn expired(self: Deadline, io: Io) bool {
        const remaining = self.remainingNs(io) orelse return false;
        return remaining == 0;
    }
};

/// Bytewise path ordering for deterministic snapshot diffs.
pub fn lessThanPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// True when `rel` is a direct child of `parent` rather than a deeper
/// descendant. An empty `parent` means the watch root.
pub fn isDirectChild(rel: []const u8, parent: []const u8) bool {
    if (parent.len == 0) {
        return rel.len > 0 and std.mem.indexOfScalar(u8, rel, path.sep) == null;
    }
    if (rel.len <= parent.len + 1) return false;
    if (!std.mem.startsWith(u8, rel, parent)) return false;
    if (rel[parent.len] != path.sep) return false;
    return std.mem.indexOfScalar(u8, rel[parent.len + 1 ..], path.sep) == null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "resolveRoot splits directory and file targets" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/file.txt", .data = "x" });

    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];

    var dir_root = try resolveRoot(testing.allocator, io, dir_path);
    defer dir_root.deinit(testing.allocator);
    try testing.expect(dir_root.isDir());
    try testing.expectEqualStrings(dir_path, dir_root.abs);
    try testing.expect(dir_root.file_filter == null);

    const file_path = try path.join(testing.allocator, &.{ dir_path, "sub", "file.txt" });
    defer testing.allocator.free(file_path);

    var file_root = try resolveRoot(testing.allocator, io, file_path);
    defer file_root.deinit(testing.allocator);
    try testing.expect(!file_root.isDir());
    try testing.expectEqual(Io.File.Kind.file, file_root.kind);
    try testing.expectEqualStrings("file.txt", file_root.file_filter.?);

    const parent_path = try path.join(testing.allocator, &.{ dir_path, "sub" });
    defer testing.allocator.free(parent_path);
    try testing.expectEqualStrings(parent_path, file_root.abs);
}

test "isDirectChild handles roots and nesting" {
    try testing.expect(isDirectChild("a.txt", ""));
    try testing.expect(isDirectChild("sub/a.txt", "sub"));
    try testing.expect(!isDirectChild("sub/deep/a.txt", "sub"));
    try testing.expect(!isDirectChild("other/a.txt", "sub"));
    try testing.expect(!isDirectChild("sub", "sub"));
}

test "deadline reports infinite, remaining, and expired" {
    const io = testing.io;
    const infinite = Deadline.init(io, std.math.maxInt(u64));
    try testing.expectEqual(@as(?u64, null), infinite.remainingNs(io));
    try testing.expect(!infinite.expired(io));

    const future = Deadline.init(io, 60 * std.time.ns_per_s);
    try testing.expect(future.remainingNs(io).? > 0);
    try testing.expect(!future.expired(io));

    const expired = Deadline{ .end_ns = nowNs(io) - 1 };
    try testing.expectEqual(@as(?u64, 0), expired.remainingNs(io));
    try testing.expect(expired.expired(io));
}

test "lessThanPath is bytewise" {
    try testing.expect(lessThanPath({}, "a", "b"));
    try testing.expect(!lessThanPath({}, "b", "a"));
    try testing.expect(!lessThanPath({}, "a", "a"));
}
