//! Identity behavior and ownership tests. Filesystem runtime tests target Linux;
//! public function pointers keep the active foreign backend compile-reachable.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;
const identity = @import("identity.zig");

test "identity equality includes both device and inode" {
    const id: identity.Identity = .{ .device = 7, .inode = 23 };
    try testing.expect(id.eql(.{ .device = 7, .inode = 23 }));
    try testing.expect(!id.eql(.{ .device = 8, .inode = 23 }));
    try testing.expect(!id.eql(.{ .device = 7, .inode = 24 }));
}

test "identity public functions analyze the selected backend on every target" {
    // Taking and retaining these pointers forces code generation even when all
    // filesystem runtime tests below return SkipZigTest for a foreign target.
    const file_fn: *const fn (Io.File, Io) anyerror!identity.Identity = &identity.fromFile;
    const path_fn: *const fn (Io.Dir, Io, []const u8) anyerror!identity.Identity = &identity.fromPath;
    std.mem.doNotOptimizeAway(file_fn);
    std.mem.doNotOptimizeAway(path_fn);
}

test "identity hard links match but equal contents in distinct files do not" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "original", .data = "same contents" });
    try tmp.dir.writeFile(io, .{ .sub_path = "separate", .data = "same contents" });
    try tmp.dir.hardLink("original", tmp.dir, "hardlink", io, .{});

    const original = try identity.fromPath(tmp.dir, io, "original");
    const hardlink = try identity.fromPath(tmp.dir, io, "hardlink");
    const separate = try identity.fromPath(tmp.dir, io, "separate");
    try testing.expect(original.eql(hardlink));
    try testing.expect(!original.eql(separate));
    const file = try tmp.dir.openFile(io, "original", .{});
    defer file.close(io);
    try testing.expect(original.eql(try identity.fromFile(file, io)));
}

test "identity paths follow symlinks relative to the supplied directory" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDir(io, "nested", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "nested/target", .data = "payload" });
    try tmp.dir.symLink(io, "target", "nested/link", .{});
    const nested = try tmp.dir.openDir(io, "nested", .{});
    defer nested.close(io);

    const target = try identity.fromPath(tmp.dir, io, "nested/target");
    try testing.expect(target.eql(try identity.fromPath(nested, io, "target")));
    try testing.expect(target.eql(try identity.fromPath(nested, io, "link")));
    const absolute = try nested.realPathFileAlloc(io, "target", testing.allocator);
    defer testing.allocator.free(absolute);
    try testing.expect(target.eql(try identity.fromPath(Io.Dir.cwd(), io, absolute)));
    const linked_file = try nested.openFile(io, "link", .{});
    defer linked_file.close(io);
    try testing.expect(target.eql(try identity.fromFile(linked_file, io)));

    const nested_id = try identity.fromPath(tmp.dir, io, "nested");
    try testing.expect(nested_id.eql(try identity.fromPath(nested, io, ".")));
}

test "identity of a borrowed file survives rename unlink and path replacement" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "original", .data = "payload" });
    const file = try tmp.dir.openFile(io, "original", .{});
    defer file.close(io);
    const before = try identity.fromFile(file, io);

    try tmp.dir.rename("original", tmp.dir, "renamed", io);
    try testing.expect(before.eql(try identity.fromPath(tmp.dir, io, "renamed")));
    try testing.expect(before.eql(try identity.fromFile(file, io)));
    try tmp.dir.deleteFile(io, "renamed");
    try testing.expectError(error.FileNotFound, identity.fromPath(tmp.dir, io, "renamed"));
    try testing.expect(before.eql(try identity.fromFile(file, io)));
    try tmp.dir.writeFile(io, .{ .sub_path = "renamed", .data = "payload" });
    try testing.expect(!before.eql(try identity.fromPath(tmp.dir, io, "renamed")));
    try testing.expectEqual(@as(u64, 7), (try file.stat(io)).size);
}

test "identity fromFile preserves cursor and leaves borrowed handle open" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const linux = std.os.linux;
    try tmp.dir.writeFile(io, .{ .sub_path = "cursor", .data = "abcdef" });
    const file = try tmp.dir.openFile(io, "cursor", .{});
    defer file.close(io);
    try testing.expectEqual(@as(usize, 2), linux.lseek(file.handle, 2, linux.SEEK.SET));

    const first = try identity.fromFile(file, io);
    try testing.expect(first.eql(try identity.fromFile(file, io)));
    try testing.expectEqual(@as(usize, 2), linux.lseek(file.handle, 0, linux.SEEK.CUR));
    var byte: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), try file.readStreaming(io, &.{&byte}));
    try testing.expectEqual(@as(u8, 'c'), byte[0]);
    try testing.expectEqual(@as(usize, 3), linux.lseek(file.handle, 0, linux.SEEK.CUR));
}

test "identity path queries stat FIFO metadata without opening the pipe" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const linux = std.os.linux;
    const rc = linux.mknodat(tmp.dir.handle, "fifo", linux.S.IFIFO | 0o600, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    // No other endpoint exists. An implementation that opens for reading
    // instead of querying metadata would block here.
    const id = try identity.fromPath(tmp.dir, io, "fifo");
    try testing.expect(id.eql(try identity.fromPath(tmp.dir, io, "fifo")));
    try testing.expectEqual(Io.File.Kind.named_pipe, (try tmp.dir.statFile(io, "fifo", .{})).kind);
}

test "identity missing invalid non-directory and symlink-loop paths return errors" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try testing.expectError(error.FileNotFound, identity.fromPath(tmp.dir, io, "missing"));
    try testing.expectError(error.FileNotFound, identity.fromPath(tmp.dir, io, ""));
    try testing.expectError(error.BadPathName, identity.fromPath(tmp.dir, io, "a\x00b"));
    const too_long = [_]u8{'a'} ** Io.Dir.max_path_bytes;
    try testing.expectError(error.NameTooLong, identity.fromPath(tmp.dir, io, &too_long));
    try tmp.dir.writeFile(io, .{ .sub_path = "regular", .data = "" });
    try testing.expectError(error.NotDir, identity.fromPath(tmp.dir, io, "regular/child"));
    try tmp.dir.symLink(io, "cycle", "cycle", .{});
    try testing.expectError(error.SymLinkLoop, identity.fromPath(tmp.dir, io, "cycle"));
    const invalid: Io.File = .{ .handle = -1, .flags = .{ .nonblocking = false } };
    try testing.expectError(error.InvalidHandle, identity.fromFile(invalid, io));
}

fn alwaysCanceled(_: ?*anyopaque) Io.Cancelable!void {
    return error.Canceled;
}

test "identity honors cancellation before querying either borrowed handle" {
    // This test is also compiled for foreign backends and directly invokes both
    // functions. No borrowed handle is touched after the cancellation result.
    var vtable = testing.io.vtable.*;
    vtable.checkCancel = alwaysCanceled;
    const canceled_io: Io = .{ .vtable = &vtable, .userdata = null };
    try testing.expectError(error.Canceled, identity.fromFile(Io.File.stdin(), canceled_io));
    try testing.expectError(error.Canceled, identity.fromPath(Io.Dir.cwd(), canceled_io, "."));
}
