//! Pure event mappings shared by the native watcher backends.
//!
//! The native backends (`kqueue`, `ReadDirectoryChangesW`) can only be
//! compiled on their own targets, so their kernel-to-`EventKind` translation
//! lives here as ordinary pure functions. That keeps the mapping testable on
//! Linux without touching an OS-specific API.
//!
//! These constants mirror the public C ABI values and are declared locally
//! because Zig 0.16 does not wrap them for the targets we build.

const std = @import("std");
const event = @import("event.zig");

// ---------------------------------------------------------------------------
// kqueue / EVFILT_VNODE
// ---------------------------------------------------------------------------

pub const vnode = struct {
    /// EVFILT_VNODE filter id (same on macOS, FreeBSD, NetBSD, OpenBSD and
    /// DragonFlyBSD).
    pub const filter: i32 = -4;

    pub const EV_ADD: u16 = 0x0001;
    pub const EV_DELETE: u16 = 0x0002;
    pub const EV_ENABLE: u16 = 0x0004;
    pub const EV_CLEAR: u16 = 0x0020;

    pub const NOTE_DELETE: u32 = 0x0001;
    pub const NOTE_WRITE: u32 = 0x0002;
    pub const NOTE_EXTEND: u32 = 0x0004;
    pub const NOTE_ATTRIB: u32 = 0x0008;
    pub const NOTE_LINK: u32 = 0x0010;
    pub const NOTE_RENAME: u32 = 0x0020;
    pub const NOTE_REVOKE: u32 = 0x0040;

    /// Flags requested when registering a vnode watch. `NOTE_ATTRIB` catches
    /// metadata-only changes; `NOTE_EXTEND` is useful for files that grow in
    /// place.
    pub const watch_fflags: u32 =
        NOTE_DELETE | NOTE_WRITE | NOTE_EXTEND | NOTE_ATTRIB | NOTE_RENAME;

    /// What the backend should do after receiving a vnode event.
    pub const Action = enum {
        none,
        /// The watched object was deleted, renamed away, or revoked.
        deleted,
        /// A regular file's contents or metadata changed.
        modified,
        /// A directory's contents changed; the backend must re-scan it.
        rescan_dir,
        /// Directory metadata changed (for example chmod).
        metadata,
    };

    pub fn action(fflags: u32, is_dir: bool) Action {
        if (fflags & (NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE) != 0) return .deleted;
        if (is_dir) {
            if (fflags & (NOTE_WRITE | NOTE_EXTEND | NOTE_LINK) != 0) return .rescan_dir;
            if (fflags & NOTE_ATTRIB != 0) return .metadata;
            return .none;
        }
        if (fflags & (NOTE_WRITE | NOTE_EXTEND | NOTE_ATTRIB) != 0) return .modified;
        return .none;
    }
};

// ---------------------------------------------------------------------------
// Windows FILE_NOTIFY_INFORMATION
// ---------------------------------------------------------------------------

pub const windows_action = struct {
    pub const ADDED: u32 = 1;
    pub const REMOVED: u32 = 2;
    pub const MODIFIED: u32 = 3;
    pub const RENAMED_OLD_NAME: u32 = 4;
    pub const RENAMED_NEW_NAME: u32 = 5;

    /// Maps a `FILE_NOTIFY_INFORMATION.Action` to an event kind.
    ///
    /// `RENAMED_OLD_NAME` has no standalone event: the backend holds it until
    /// the matching `RENAMED_NEW_NAME` record arrives. Unknown actions become
    /// `.other` so they are still observable.
    pub fn kind(action_value: u32) ?event.Kind {
        return switch (action_value) {
            ADDED => .created,
            REMOVED => .deleted,
            MODIFIED => .modified,
            RENAMED_OLD_NAME => null,
            RENAMED_NEW_NAME => .renamed,
            else => .other,
        };
    }
};

/// Returns whether a file should receive a per-file kqueue watch.
///
/// `file_filter` is the basename of a single-file watch; `extensions` is the
/// optional suffix filter. Directories are always watched by the backend and
/// do not go through this helper.
pub fn fileMatches(
    file_filter: ?[]const u8,
    extensions: []const []const u8,
    name: []const u8,
) bool {
    if (file_filter) |filter| {
        if (!std.mem.eql(u8, name, filter)) return false;
    }
    if (extensions.len == 0) return true;
    for (extensions) |ext| {
        if (std.mem.endsWith(u8, name, ext)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Tests (run on every host, including Linux)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "file filter and extension matching" {
    try testing.expect(fileMatches(null, &.{}, "a.txt"));
    try testing.expect(fileMatches(null, &.{".zig"}, "a.zig"));
    try testing.expect(!fileMatches(null, &.{".zig"}, "a.txt"));
    try testing.expect(fileMatches("a.txt", &.{}, "a.txt"));
    try testing.expect(!fileMatches("a.txt", &.{}, "b.txt"));
    try testing.expect(fileMatches("a.zig", &.{".zig"}, "a.zig"));
    try testing.expect(!fileMatches("a.txt", &.{".zig"}, "a.txt"));
}

test "vnode action mapping" {
    const v = vnode;
    try testing.expectEqual(v.Action.deleted, v.action(v.NOTE_DELETE, false));
    try testing.expectEqual(v.Action.deleted, v.action(v.NOTE_RENAME, true));
    try testing.expectEqual(v.Action.deleted, v.action(v.NOTE_REVOKE, false));

    try testing.expectEqual(v.Action.modified, v.action(v.NOTE_WRITE, false));
    try testing.expectEqual(v.Action.modified, v.action(v.NOTE_EXTEND, false));
    try testing.expectEqual(v.Action.modified, v.action(v.NOTE_ATTRIB, false));

    try testing.expectEqual(v.Action.rescan_dir, v.action(v.NOTE_WRITE, true));
    try testing.expectEqual(v.Action.rescan_dir, v.action(v.NOTE_LINK, true));
    try testing.expectEqual(v.Action.metadata, v.action(v.NOTE_ATTRIB, true));
    try testing.expectEqual(v.Action.none, v.action(0, true));
    try testing.expectEqual(v.Action.none, v.action(0, false));

    // Deletion always wins even when other bits are present.
    try testing.expectEqual(v.Action.deleted, v.action(v.NOTE_WRITE | v.NOTE_DELETE, false));
    try testing.expectEqual(v.Action.deleted, v.action(v.NOTE_ATTRIB | v.NOTE_RENAME, true));
}

test "windows FILE_NOTIFY_INFORMATION action mapping" {
    const a = windows_action;
    try testing.expectEqual(event.Kind.created, a.kind(a.ADDED).?);
    try testing.expectEqual(event.Kind.deleted, a.kind(a.REMOVED).?);
    try testing.expectEqual(event.Kind.modified, a.kind(a.MODIFIED).?);
    try testing.expectEqual(event.Kind.renamed, a.kind(a.RENAMED_NEW_NAME).?);
    try testing.expect(a.kind(a.RENAMED_OLD_NAME) == null);
    try testing.expectEqual(event.Kind.other, a.kind(99).?);
}

test "mapped actions flow through the shared queue" {
    var q = event.Queue.init(testing.allocator, 4, true);
    defer q.deinit();

    // Two mapped Windows modifications coalesce in the shared queue.
    const modified = windows_action.kind(windows_action.MODIFIED).?;
    try q.push(modified, try testing.allocator.dupe(u8, "a.txt"), null);
    try q.push(modified, try testing.allocator.dupe(u8, "a.txt"), null);
    try testing.expectEqual(@as(usize, 1), q.count());

    // A kqueue delete maps to the same event kind the queue stores.
    const deleted = vnode.action(vnode.NOTE_DELETE, false);
    try testing.expectEqual(vnode.Action.deleted, deleted);
    try q.push(.deleted, try testing.allocator.dupe(u8, "gone.txt"), null);
    try testing.expectEqual(@as(usize, 2), q.count());

    var first = q.pop().?;
    defer first.deinit(testing.allocator);
    try testing.expectEqual(event.Kind.modified, first.kind);
    try testing.expectEqualStrings("a.txt", first.path);

    var second = q.pop().?;
    defer second.deinit(testing.allocator);
    try testing.expectEqual(event.Kind.deleted, second.kind);
    try testing.expectEqualStrings("gone.txt", second.path);
}

test "vnode watch flags include the required notes" {
    const v = vnode;
    try testing.expect(v.watch_fflags & v.NOTE_WRITE != 0);
    try testing.expect(v.watch_fflags & v.NOTE_DELETE != 0);
    try testing.expect(v.watch_fflags & v.NOTE_RENAME != 0);
    try testing.expect(v.watch_fflags & v.NOTE_EXTEND != 0);
    try testing.expect(v.watch_fflags & v.NOTE_ATTRIB != 0);
}
