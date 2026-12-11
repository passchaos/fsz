# Watching filesystems

```zig
var watcher = try fsz.watch.Watcher.init(alloc, io, "src", .{
    .recursive = true,
    .poll_interval_ns = 50 * std.time.ns_per_ms,
    .debounce_ns = 100 * std.time.ns_per_ms,
    .kinds = .{ .created = true, .modified = true, .deleted = true },
    .extensions = &.{ ".zig", ".zon" },
});
defer watcher.deinit();

while (try watcher.next(1 * std.time.ns_per_s)) |ev| {
    var event = ev;
    defer event.deinit(alloc);
    if (event.kind == .renamed) {
        // event.path is the new path, event.old_path the old one.
    }
}
```

`Watcher.next(timeout_ns)` waits up to `timeout_ns` and returns `null` on
timeout. `std.math.maxInt(u64)` waits indefinitely.

## Options

| Field | Default | Meaning |
| --- | --- | --- |
| `recursive` | `true` | Watch subdirectories (native) or scan recursively (polling). |
| `follow_symlinks` | `false` | Follow symlinked directories when polling. Native backends do not follow them. |
| `max_queue` | `1024` | Buffered events before an overflow marker is emitted. |
| `coalesce` | `true` | Drop adjacent duplicate events (same kind and paths). |
| `debounce_ns` | `0` | Leading-edge per-path debounce window. `0` disables it. |
| `kinds` | `.all` | `KindFilter` bitmask; fields default to false. |
| `extensions` | `&.{}` | Borrowed suffix filter for file events; empty means all paths. |
| `poll_interval_ns` | `50 ms` | Polling scan interval; ignored by native backends. |
| `rescan_max_entries` | `65536` | Snapshot bound for `rescan()`. |
| `backend` | `.auto` | `.auto`, `.inotify`, `.kqueue`, `.windows`, or `.poll`. |

## Events and ownership

```zig
pub const Kind = enum {
    created,
    modified,
    deleted,
    renamed,
    overflow, // synthetic recovery marker
    other,
};

pub const Event = struct {
    kind: Kind,
    path: []u8,          // owned relative path
    old_path: ?[]u8,     // owned previous path for renamed
    overflow: bool,
};
```

- Events own `path`/`old_path`; free them with `Event.deinit(alloc)`.
- The queue is bounded (`max_queue`). Dropped events produce one synthetic
  `kind = .overflow` event with `overflow = true` and an empty path.
- `IN_Q_OVERFLOW` from inotify, lost kqueue/`ReadDirectoryChangesW` tracking,
  and polling scan failures also emit `kind = .overflow`. Call
  `watcher.rescan()` to synthesize created/deleted events for changes since
  the last known snapshot.
- Adjacent duplicate events are coalesced by default.
- `debounce_ns` coalesces events for the same path: the first event is
  delivered and later events for that path inside the window are dropped. The
  window restarts when a later event is delivered after expiry. Debouncing is
  leading-edge and applies to all kinds for a path.
- `kinds` is a `KindFilter` bitmask. Fields default to false, so
  `.kinds = .{ .modified = true }` selects modified events only; the default
  is `.all`.
- `extensions` filters by path suffix (`std.mem.endsWith`). The slice is
  borrowed. inotify, kqueue, and polling apply the suffix filter before
  queueing file events, so filtered files do not consume queue capacity;
  directories always pass. The Windows backend keeps its snapshot aligned but
  relies on the facade filter, so filtered Windows file events can still
  consume queue capacity. Overflow markers bypass both kind and suffix
  filters.

## Recovery with `rescan()`

`rescan()` walks the watched tree and enqueues synthetic created/deleted
events for differences from the last known snapshot. It is a bounded recovery
aid, not a journal:

- Modifications are not synthesized; renames appear as delete + create.
- The snapshot is seeded from the existing tree at `init`, so an immediate
  `rescan()` does not report pre-existing paths as created.
- A directory moved or renamed into the watched tree has its existing subtree
  added to the snapshot as well.
- Exceeding `rescan_max_entries` emits another overflow event instead of
  updating the snapshot.

## Backend selection

`Backend.auto` selects inotify on Linux, FSEvents on macOS, kqueue on BSD,
`ReadDirectoryChangesW` on Windows, and polling everywhere else. If the
native backend cannot be initialized, `.auto` falls back to polling.
`Backend.poll` forces polling on every platform; requesting a foreign native
backend returns `error.Unsupported`.

| Backend | Mechanism | Notes |
| --- | --- | --- |
| inotify | Recursive directory watches | Adds watches for new directories; pairs rename cookies; 20 ms rename grace period. |
| fsevents | CoreServices `FSEventStream` on a private dispatch queue | Recursive by nature and opens no per-path descriptors, so large trees do not exhaust the fd limit. File events report created/removed/modified flags; renames degrade to delete + create. 100 ms stream latency. |
| kqueue | `EVFILT_VNODE` on directories and files | Directory changes trigger a one-level re-scan that adds/removes watches. Per-file watches are opened only when `kinds.modified` is requested and the path matches `extensions`. Renames are delete + create. |
| Windows | `ReadDirectoryChangesW` | Uses `bWatchSubtree` for recursion. Pairs `RENAMED_OLD_NAME`/`RENAMED_NEW_NAME` when both arrive; a lost old half degrades to a creation. A watcher with a pending overlapped read must not be moved. |
| polling | Periodic snapshot diff | Compares kind/size/mtime and pairs delete+create by inode as a rename heuristic. |

Native backends do not follow symlinked directories. kqueue file watches
require read permission on regular files (they need an open descriptor);
unreadable files are not watched.

## Limitations

- `watch` canonicalizes the watched path with `realpath`; events are reported
  relative to that canonical root. It reports changes after the fact and is
  not a transactional journal.
- Rename pairing in the polling backend is an inode heuristic; filesystems
  that report inode 0 or reuse inodes can misclassify.
- kqueue has no rename cookie; renames are reported as delete + create.
- Windows rename pairing depends on receiving both halves in order; a lost
  old half degrades to a creation. A watcher with a pending overlapped read
  must not be moved.
- Debouncing is leading-edge: the first event for a path is delivered and
  later events for the same path inside the window are dropped, including a
  different kind for the same path. Overflow markers bypass filters.

## Related

- [Platforms and limitations](platforms.md)
- [Walking](walk.md) for the unsorted scanner used by polling and rescan.
