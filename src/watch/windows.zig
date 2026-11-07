//! Windows `ReadDirectoryChangesW` watcher backend.
//!
//! The watched directory is opened with `FILE_LIST_DIRECTORY` and an
//! asynchronous `ReadDirectoryChangesW` request. `FILE_NOTIFY_INFORMATION`
//! records are decoded into the shared `Event` shape, including
//! added/removed/modified and renamed old+new pairs. Recursive watching uses
//! `bWatchSubtree = TRUE`.
//!
//! The raw Win32 declarations live in `windows_sys.zig`. Because the read
//! buffer and `OVERLAPPED` are embedded in this struct, a watcher with a
//! pending read must not be moved.
//!
//! Runtime status: this host is Linux, so this backend is compile-verified for
//! Windows only. It has not been exercised at runtime here.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const windows = std.os.windows;
const event = @import("event.zig");
const mapping = @import("mapping.zig");
const path = @import("../path.zig");
const rescan_impl = @import("rescan.zig");
const sys = @import("windows_sys.zig");

pub const supported = builtin.os.tag == .windows;

comptime {
    if (!supported) @compileError("src/watch/windows.zig is only for Windows targets");
}

pub const Config = struct {
    recursive: bool = true,
    max_queue: usize = 1024,
    coalesce: bool = true,
    rescan_max_entries: usize = 65536,
};

/// Bound for the snapshot-only walk performed at init and after directory
/// renames. Mirrors the native watcher depth limits.
const max_snapshot_depth: usize = 256;

pub const WindowsWatcher = struct {
    allocator: Allocator,
    io: Io,
    /// Absolute directory being watched. For file watches this is the parent.
    root_abs: []u8,
    /// Basename filter when the path passed to `init` was a file.
    file_filter: ?[]u8,
    recursive: bool,
    queue: event.Queue,
    /// Last known relative paths and kinds, used by `rescan`.
    snapshot: std.StringHashMap(Io.File.Kind),
    rescan_max_entries: usize,

    dir_handle: windows.HANDLE,
    event_handle: windows.HANDLE,
    overlapped: sys.OVERLAPPED,
    pending: bool,
    /// Owned old name from a `RENAMED_OLD_NAME` record, waiting for the
    /// matching `RENAMED_NEW_NAME` record.
    pending_old: ?[]u8,
    read_buf: [16 * 1024]u8 align(@alignOf(windows.DWORD)) = undefined,

    pub fn init(
        allocator: Allocator,
        io: Io,
        path_str: []const u8,
        config: Config,
    ) !WindowsWatcher {
        const cwd = Io.Dir.cwd();
        const abs_z = try cwd.realPathFileAlloc(io, path_str, allocator);
        defer allocator.free(abs_z);
        const st = try cwd.statFile(io, path_str, .{});

        const is_dir = st.kind == .directory;
        const root_abs = if (is_dir)
            try allocator.dupe(u8, abs_z)
        else
            try allocator.dupe(u8, path.dirname(abs_z));
        errdefer allocator.free(root_abs);

        const file_filter: ?[]u8 = if (is_dir)
            null
        else
            try allocator.dupe(u8, path.basename(abs_z));
        errdefer if (file_filter) |f| allocator.free(f);

        const setup = blk: {
            const wide = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, root_abs);
            defer allocator.free(wide);

            const dir_handle = sys.CreateFileW(
                wide.ptr,
                sys.FILE_LIST_DIRECTORY,
                sys.FILE_SHARE_READ | sys.FILE_SHARE_WRITE | sys.FILE_SHARE_DELETE,
                null,
                sys.OPEN_EXISTING,
                sys.FILE_FLAG_BACKUP_SEMANTICS | sys.FILE_FLAG_OVERLAPPED,
                null,
            );
            if (dir_handle == windows.INVALID_HANDLE_VALUE) {
                return switch (windows.GetLastError()) {
                    .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
                    .ACCESS_DENIED => error.AccessDenied,
                    .NOT_ENOUGH_MEMORY => error.SystemResources,
                    else => error.Unexpected,
                };
            }
            errdefer windows.CloseHandle(dir_handle);

            const event_handle = sys.CreateEventW(
                null,
                windows.BOOL.TRUE,
                windows.BOOL.FALSE,
                null,
            ) orelse return error.SystemResources;
            errdefer windows.CloseHandle(event_handle);

            break :blk .{ .dir_handle = dir_handle, .event_handle = event_handle };
        };

        var self: WindowsWatcher = .{
            .allocator = allocator,
            .io = io,
            .root_abs = root_abs,
            .file_filter = file_filter,
            .recursive = config.recursive and is_dir,
            .queue = event.Queue.init(allocator, config.max_queue, config.coalesce),
            .snapshot = .init(allocator),
            .rescan_max_entries = @max(config.rescan_max_entries, 1),
            .dir_handle = setup.dir_handle,
            .event_handle = setup.event_handle,
            .overlapped = .{ .hEvent = setup.event_handle },
            .pending = false,
            .pending_old = null,
        };
        errdefer self.deinit();

        try self.putSnapshot("", .directory);
        // ReadDirectoryChangesW only reports future changes, so seed the
        // snapshot with the current tree. Without this, `rescan` would report
        // every pre-existing path as newly created.
        try self.snapshotTree(self.root_abs, "", 0);
        return self;
    }

    pub fn deinit(self: *WindowsWatcher) void {
        if (self.pending) {
            _ = sys.CancelIoEx(self.dir_handle, &self.overlapped);
            _ = sys.WaitForSingleObject(self.event_handle, sys.INFINITE);
            var bytes: windows.DWORD = 0;
            _ = sys.GetOverlappedResult(self.dir_handle, &self.overlapped, &bytes, windows.BOOL.FALSE);
            self.pending = false;
        }
        self.dropPendingOld();
        windows.CloseHandle(self.event_handle);
        windows.CloseHandle(self.dir_handle);

        self.clearSnapshot();
        self.snapshot.deinit();
        self.queue.deinit();
        self.allocator.free(self.root_abs);
        if (self.file_filter) |f| self.allocator.free(f);
        self.* = undefined;
    }

    /// Re-scans the watched tree and enqueues synthetic created/deleted events.
    /// This is a bounded recovery aid, not a journal.
    pub fn rescan(self: *WindowsWatcher) !void {
        return rescan_impl.rescan(self);
    }

    /// Waits up to `timeout_ns` for an event. `std.math.maxInt(u64)` waits
    /// indefinitely. A timed-out read remains pending and is resumed by the
    /// next call.
    pub fn next(self: *WindowsWatcher, timeout_ns: u64) !?event.Event {
        if (self.queue.pop()) |ev| return ev;

        const start = nowNs(self.io);
        const deadline: ?i96 = if (timeout_ns == std.math.maxInt(u64))
            null
        else
            start + @as(i96, @intCast(timeout_ns));

        while (true) {
            if (self.queue.pop()) |ev| return ev;

            if (!self.pending) try self.startRead();

            const now = nowNs(self.io);
            var wait_ms: windows.DWORD = sys.INFINITE;
            if (deadline) |d| {
                if (now >= d) return null;
                const remaining: u64 = @intCast(d - now);
                const rounded = (remaining + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
                wait_ms = @intCast(@min(rounded, @as(u64, sys.INFINITE - 1)));
            }

            switch (sys.WaitForSingleObject(self.event_handle, wait_ms)) {
                sys.WAIT_OBJECT_0 => {
                    _ = sys.ResetEvent(self.event_handle);
                    var bytes: windows.DWORD = 0;
                    if (sys.GetOverlappedResult(
                        self.dir_handle,
                        &self.overlapped,
                        &bytes,
                        windows.BOOL.FALSE,
                    ) == windows.BOOL.FALSE) {
                        self.pending = false;
                        switch (windows.GetLastError()) {
                            .OPERATION_ABORTED => return error.WatcherClosed,
                            .NOTIFY_ENUM_DIR => {
                                self.queue.notifyOverflow();
                                continue;
                            },
                            .NOT_ENOUGH_MEMORY => return error.SystemResources,
                            else => return error.Unexpected,
                        }
                    }
                    self.pending = false;
                    if (bytes == 0) {
                        // The kernel buffer overflowed; the caller must rescan.
                        self.queue.notifyOverflow();
                        continue;
                    }
                    try self.processBuffer(bytes);
                },
                sys.WAIT_TIMEOUT => return null,
                sys.WAIT_FAILED => return error.Unexpected,
                else => return error.Unexpected,
            }
        }
    }

    fn startRead(self: *WindowsWatcher) !void {
        self.overlapped = .{ .hEvent = self.event_handle };
        const ok = sys.ReadDirectoryChangesW(
            self.dir_handle,
            &self.read_buf,
            @intCast(self.read_buf.len),
            windows.BOOL.fromBool(self.recursive),
            sys.notify_filter,
            null,
            &self.overlapped,
            null,
        );
        if (ok == windows.BOOL.FALSE) {
            switch (windows.GetLastError()) {
                .IO_PENDING => {},
                .NOT_ENOUGH_MEMORY => return error.SystemResources,
                .INVALID_PARAMETER => return error.Unsupported,
                else => return error.Unexpected,
            }
        }
        self.pending = true;
    }

    fn processBuffer(self: *WindowsWatcher, bytes: usize) !void {
        var off: usize = 0;
        while (off + 12 <= bytes) {
            const next_offset = std.mem.readInt(u32, self.read_buf[off..][0..4], .little);
            const action = std.mem.readInt(u32, self.read_buf[off + 4 ..][0..4], .little);
            const name_bytes = std.mem.readInt(u32, self.read_buf[off + 8 ..][0..4], .little);
            const name_start = off + 12;
            if (name_bytes % 2 != 0) break;
            if (name_start + name_bytes > bytes) break;

            const name_u16: []const u16 = @alignCast(std.mem.bytesAsSlice(
                u16,
                self.read_buf[name_start..][0..name_bytes],
            ));
            const name = try std.unicode.wtf16LeToWtf8Alloc(self.allocator, name_u16);
            defer self.allocator.free(name);

            try self.processName(action, name);

            if (next_offset == 0) break;
            if (next_offset < 12 or off + next_offset > bytes) break;
            off += next_offset;
        }
    }

    fn processName(self: *WindowsWatcher, action: u32, name: []const u8) !void {
        if (action == mapping.windows_action.RENAMED_OLD_NAME) {
            try self.flushPendingOld();
            if (self.nameAccepted(name)) {
                self.pending_old = try self.allocator.dupe(u8, name);
            }
            return;
        }

        // A pending old name only pairs with an immediately following
        // RENAMED_NEW_NAME record. Anything else means the pair was lost.
        if (action != mapping.windows_action.RENAMED_NEW_NAME) {
            try self.flushPendingOld();
        }

        const kind = mapping.windows_action.kind(action) orelse return;
        if (!self.nameAccepted(name)) {
            if (kind == .renamed) {
                // The new name is filtered out; report the old name as deleted.
                if (self.pending_old) |old| {
                    self.pending_old = null;
                    self.removeSnapshotTree(old);
                    try self.queue.push(.deleted, old, null);
                }
            }
            return;
        }

        switch (kind) {
            .created => {
                try self.snapshotName(name, true);
                try self.queue.push(.created, try self.allocator.dupe(u8, name), null);
            },
            .deleted => {
                self.removeSnapshotTree(name);
                try self.queue.push(.deleted, try self.allocator.dupe(u8, name), null);
            },
            .modified => {
                try self.snapshotName(name, false);
                try self.queue.push(.modified, try self.allocator.dupe(u8, name), null);
            },
            .renamed => {
                if (self.pending_old) |old| {
                    self.pending_old = null;
                    self.removeSnapshotTree(old);
                    try self.snapshotName(name, true);
                    try self.queue.push(.renamed, try self.allocator.dupe(u8, name), old);
                } else {
                    // The old half was lost (for example across a buffer
                    // boundary); degrade to a creation.
                    try self.snapshotName(name, true);
                    try self.queue.push(.created, try self.allocator.dupe(u8, name), null);
                }
            },
            else => {
                try self.queue.push(.other, try self.allocator.dupe(u8, name), null);
            },
        }
    }

    fn flushPendingOld(self: *WindowsWatcher) !void {
        if (self.pending_old) |old| {
            self.pending_old = null;
            self.removeSnapshotTree(old);
            try self.queue.push(.deleted, old, null);
        }
    }

    fn dropPendingOld(self: *WindowsWatcher) void {
        if (self.pending_old) |old| {
            self.allocator.free(old);
            self.pending_old = null;
        }
    }

    pub fn nameAccepted(self: *const WindowsWatcher, name: []const u8) bool {
        if (self.file_filter) |filter| return std.mem.eql(u8, path.basename(name), filter);
        return true;
    }

    /// No-op: `ReadDirectoryChangesW` with `bWatchSubtree` already covers the
    /// whole tree, so there are no per-directory handles to add or remove.
    pub fn addWatchTree(
        self: *WindowsWatcher,
        abs_dir: []const u8,
        rel_dir: []const u8,
        emit_existing: bool,
        depth: usize,
    ) !void {
        _ = self;
        _ = abs_dir;
        _ = rel_dir;
        _ = emit_existing;
        _ = depth;
    }

    /// No-op: see `addWatchTree`.
    pub fn removeWatchTree(self: *WindowsWatcher, rel_prefix: []const u8) !void {
        _ = self;
        _ = rel_prefix;
    }

    /// Walks `abs_dir` and records every accepted descendant in the snapshot
    /// without emitting events. Used at init and after a directory rename so
    /// `rescan` does not report pre-existing paths as newly created.
    fn snapshotTree(
        self: *WindowsWatcher,
        abs_dir: []const u8,
        rel_dir: []const u8,
        depth: usize,
    ) !void {
        if (depth > max_snapshot_depth) return;

        var dir = Io.Dir.cwd().openDir(self.io, abs_dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.AccessDenied => return,
            else => return err,
        };
        defer dir.close(self.io);

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (!self.nameAccepted(entry.name)) continue;

            const child_rel = try path.join(self.allocator, &.{ rel_dir, entry.name });
            defer self.allocator.free(child_rel);
            try self.putSnapshot(child_rel, entry.kind);

            if (entry.kind != .directory or !self.recursive) continue;
            const child_abs = try path.join(self.allocator, &.{ abs_dir, entry.name });
            defer self.allocator.free(child_abs);
            try self.snapshotTree(child_abs, child_rel, depth + 1);
        }
    }

    /// Updates the snapshot for `name` after a create/modify/rename. Directory
    /// entries are recorded with their real kind; when `recurse` is true the
    /// whole subtree is snapshotted so a moved-in directory is not reported as
    /// a set of new files by a later `rescan`.
    fn snapshotName(self: *WindowsWatcher, name: []const u8, recurse: bool) !void {
        const abs = try path.join(self.allocator, &.{ self.root_abs, name });
        defer self.allocator.free(abs);

        const st = Io.Dir.cwd().statFile(self.io, abs, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                self.removeSnapshotTree(name);
                return;
            },
            else => {
                try self.putSnapshot(name, .file);
                return;
            },
        };

        try self.putSnapshot(name, st.kind);
        if (recurse and st.kind == .directory and self.recursive) {
            try self.snapshotTree(abs, name, 0);
        }
    }

    fn putSnapshot(self: *WindowsWatcher, rel: []const u8, kind: Io.File.Kind) !void {
        if (self.snapshot.getPtr(rel)) |slot| {
            slot.* = kind;
            return;
        }
        const key = try self.allocator.dupe(u8, rel);
        errdefer self.allocator.free(key);
        try self.snapshot.put(key, kind);
    }

    fn removeSnapshotTree(self: *WindowsWatcher, rel: []const u8) void {
        if (rel.len == 0) {
            self.clearSnapshot();
            return;
        }
        var stale: std.ArrayList([]const u8) = .empty;
        defer stale.deinit(self.allocator);

        var it = self.snapshot.keyIterator();
        while (it.next()) |key| {
            if (isUnder(key.*, rel)) stale.append(self.allocator, key.*) catch return;
        }
        for (stale.items) |key| {
            if (self.snapshot.fetchRemove(key)) |kv| self.allocator.free(kv.key);
        }
    }

    pub fn clearSnapshot(self: *WindowsWatcher) void {
        var it = self.snapshot.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.snapshot.clearRetainingCapacity();
    }
};

fn isUnder(rel: []const u8, prefix: []const u8) bool {
    if (prefix.len == 0) return true;
    if (std.mem.eql(u8, rel, prefix)) return true;
    return rel.len > prefix.len and std.mem.startsWith(u8, rel, prefix) and rel[prefix.len] == path.sep;
}

fn nowNs(io: Io) i96 {
    return Io.Timestamp.now(io, .awake).nanoseconds;
}

// ---------------------------------------------------------------------------
// Tests (compile-verified only on this Linux host; run on Windows)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "windows path filtering" {
    // The filter is a basename comparison; nested separators are native.
    const name = "sub\\file.txt";
    try testing.expect(std.mem.eql(u8, path.basename(name), "file.txt"));
}
