//! Unique temporary file and directory creation.
//!
//! Names are generated from `prefix + 16 hex digits + suffix` in the caller's
//! directory. Nothing is placed in a global temp directory implicitly.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Options = struct {
    /// Prepended to the generated name. Must not contain a path separator.
    prefix: []const u8 = "fsz-",
    /// Appended to the generated name. Must not contain a path separator.
    suffix: []const u8 = "",
    /// Permissions for the new file or directory. `null` uses the platform
    /// default (`0o666` for files, `0o777` for directories on POSIX).
    mode: ?Io.File.Permissions = null,
};

pub const GuardKind = enum { file, directory };

/// Owns a temporary path and removes it on `deinit`.
pub const Guard = struct {
    allocator: Allocator,
    dir: Io.Dir,
    /// Owned, relative to `dir`.
    sub_path: []u8,
    kind: GuardKind,
    active: bool = true,

    /// Removes the file or directory tree and frees `sub_path`. Idempotent.
    pub fn deinit(self: *Guard, io: Io) void {
        if (!self.active) return;
        switch (self.kind) {
            .file => self.dir.deleteFile(io, self.sub_path) catch {},
            .directory => self.dir.deleteTree(io, self.sub_path) catch {},
        }
        self.allocator.free(self.sub_path);
        self.active = false;
    }

    /// Stops owning the path without deleting it. The caller must free
    /// `sub_path` with `allocator`.
    pub fn forget(self: *Guard) void {
        self.active = false;
    }

    pub fn path(self: *const Guard) []const u8 {
        return self.sub_path;
    }
};

pub const TempFile = struct {
    file: Io.File,
    guard: Guard,

    /// Closes the file and removes it (unless `forget` was called).
    pub fn deinit(self: *TempFile, io: Io) void {
        self.file.close(io);
        self.guard.deinit(io);
    }

    pub fn path(self: *const TempFile) []const u8 {
        return self.guard.sub_path;
    }
};

pub const TempDir = struct {
    dir: Io.Dir,
    guard: Guard,

    /// Closes the directory handle and removes the tree (unless `forget` was
    /// called).
    pub fn deinit(self: *TempDir, io: Io) void {
        self.dir.close(io);
        self.guard.deinit(io);
    }

    pub fn path(self: *const TempDir) []const u8 {
        return self.guard.sub_path;
    }
};

fn validatePart(part: []const u8) error{InvalidName}!void {
    for (part) |c| {
        if (c == 0 or c == '/') return error.InvalidName;
        if (builtin.os.tag == .windows and c == '\\') return error.InvalidName;
    }
}

fn buildName(
    allocator: Allocator,
    options: Options,
    random_value: u64,
) Allocator.Error![]u8 {
    const hex = std.fmt.hex(random_value);
    const out = try allocator.alloc(u8, options.prefix.len + hex.len + options.suffix.len);
    @memcpy(out[0..options.prefix.len], options.prefix);
    @memcpy(out[options.prefix.len .. options.prefix.len + hex.len], &hex);
    @memcpy(out[options.prefix.len + hex.len ..], options.suffix);
    return out;
}

fn nextRandom(io: Io) u64 {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    return std.mem.readInt(u64, &bytes, .little);
}

pub const CreateError = Allocator.Error || error{
    InvalidName,
    PathAlreadyExists,
} || Io.Dir.CreateDirError || Io.File.OpenError;

/// Creates a new uniquely named file with `options.prefix`/`suffix`.
/// Retries a bounded number of times if a name collides.
pub fn createFile(
    allocator: Allocator,
    dir: Io.Dir,
    io: Io,
    options: Options,
) CreateError!TempFile {
    try validatePart(options.prefix);
    try validatePart(options.suffix);

    var attempt: usize = 0;
    while (attempt < 32) : (attempt += 1) {
        const name = try buildName(allocator, options, nextRandom(io));
        const file = dir.createFile(io, name, .{
            .read = true,
            .truncate = true,
            .exclusive = true,
            .permissions = options.mode orelse .default_file,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(name);
                continue;
            },
            else => {
                allocator.free(name);
                return err;
            },
        };
        return .{
            .file = file,
            .guard = .{
                .allocator = allocator,
                .dir = dir,
                .sub_path = name,
                .kind = .file,
            },
        };
    }
    return error.PathAlreadyExists;
}

/// Creates a new uniquely named directory, opened with `iterate = true`.
pub fn createDir(
    allocator: Allocator,
    dir: Io.Dir,
    io: Io,
    options: Options,
) CreateError!TempDir {
    try validatePart(options.prefix);
    try validatePart(options.suffix);

    var attempt: usize = 0;
    while (attempt < 32) : (attempt += 1) {
        const name = try buildName(allocator, options, nextRandom(io));
        dir.createDir(io, name, options.mode orelse .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(name);
                continue;
            },
            else => {
                allocator.free(name);
                return err;
            },
        };
        const opened = dir.openDir(io, name, .{ .iterate = true }) catch |err| {
            dir.deleteTree(io, name) catch {};
            allocator.free(name);
            return err;
        };
        return .{
            .dir = opened,
            .guard = .{
                .allocator = allocator,
                .dir = dir,
                .sub_path = name,
                .kind = .directory,
            },
        };
    }
    return error.PathAlreadyExists;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "createFile unique and removes on deinit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    var first = try createFile(a, tmp.dir, io, .{ .prefix = "pre-", .suffix = ".tmp" });
    var second = try createFile(a, tmp.dir, io, .{ .prefix = "pre-", .suffix = ".tmp" });
    try testing.expect(!std.mem.eql(u8, first.path(), second.path()));
    try testing.expect(std.mem.startsWith(u8, first.path(), "pre-"));
    try testing.expect(std.mem.endsWith(u8, first.path(), ".tmp"));

    try first.file.writeStreamingAll(io, "abc");
    const st = try tmp.dir.statFile(io, first.path(), .{});
    try testing.expectEqual(@as(u64, 3), st.size);

    const first_name = try a.dupe(u8, first.path());
    defer a.free(first_name);

    first.deinit(io);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, first_name, .{}));

    second.deinit(io);
}

test "createDir and recursive cleanup" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    var td = try createDir(a, tmp.dir, io, .{ .prefix = "d-", .suffix = "-x" });
    const name = try a.dupe(u8, td.path());
    defer a.free(name);

    try td.dir.writeFile(io, .{ .sub_path = "nested.txt", .data = "hi" });
    try td.dir.createDir(io, "sub", .default_dir);
    td.dir.close(io);

    try tmp.dir.deleteTree(io, name);
    try testing.expectError(error.FileNotFound, tmp.dir.openDir(io, name, .{}));
    // The guard must tolerate the tree already being gone.
    td.guard.deinit(io);
}

test "invalid name parts rejected" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;
    try testing.expectError(error.InvalidName, createFile(a, tmp.dir, io, .{ .prefix = "a/b" }));
    try testing.expectError(error.InvalidName, createFile(a, tmp.dir, io, .{ .suffix = "x\x00y" }));
    try testing.expectError(error.InvalidName, createDir(a, tmp.dir, io, .{ .prefix = ".." ++ "/" }));
}

test "forget keeps the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;

    var tf = try createFile(a, tmp.dir, io, .{});
    const name = try a.dupe(u8, tf.path());
    defer a.free(name);
    tf.file.close(io);
    tf.guard.forget();
    defer a.free(tf.guard.sub_path);
    const st = try tmp.dir.statFile(io, name, .{});
    try testing.expectEqual(@as(u64, 0), st.size);
}
