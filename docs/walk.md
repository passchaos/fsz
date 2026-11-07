# Walking directories

`fsz.walk` provides three traversal styles:

| API | Order | Memory | Path ownership |
| --- | --- | --- | --- |
| `walk.collect` | Deterministic DFS | Whole result | Owned `[]Entry` |
| `walk.iterate` | Deterministic DFS | Pending names along the current DFS path | Owned `Entry` from `next`, borrowed from `nextBorrowed` |
| `walk.iterateUnsorted` | Filesystem iteration order | Directory stack and scratch path | Borrowed `BorrowedEntry` |

All three share `walk.Options` and report `kind`, `size`, `mtime`, and `inode`
metadata.

## Options

```zig
pub const Options = struct {
    /// Maximum depth relative to `dir`. Direct children have depth 1.
    /// `null` means unlimited; `0` yields no entries.
    max_depth: ?usize = null,
    /// Follow symlinks to directories and report target kinds.
    follow_symlinks: bool = false,
    include_dirs: bool = true,
    /// Includes regular files and all non-directory entries.
    include_files: bool = true,
    /// Only non-directory entries whose extension equals this string.
    extension: ?[]const u8 = null,
    /// Skip entries whose basename starts with `.` and do not descend.
    skip_hidden: bool = false,
};
```

## Collect

```zig
const entries = try fsz.walk.collect(alloc, dir, io, .{
    .extension = ".zig",
    .skip_hidden = true,
});
defer fsz.walk.free(alloc, entries);
```

`collect` is a materializing wrapper around `iterate`: each directory's names
are sorted bytewise before it is traversed, so the result is deterministic and
identical to streaming order. Free the slice with `walk.free`, or each
`Entry.deinit` plus the slice.

`walk.collect` materializes every entry, so very large trees require
proportional memory.

## Streaming

```zig
var it = try fsz.walk.iterate(alloc, dir, io, .{
    .extension = ".zig",
    .skip_hidden = true,
});
defer it.deinit();

while (try it.next()) |entry| {
    var owned = entry;
    defer owned.deinit(alloc);
    std.debug.print("{s}\n", .{owned.path});
}
```

- `Iterator.next` returns an owned path; free it with `Entry.deinit(alloc)`.
- `Iterator.nextBorrowed` returns the same entries with a path valid only
  until the next iterator call. It avoids per-entry path allocation for
  scanners such as the polling watcher and `rescan`.
- Memory is bounded by the not-yet-consumed names along the current DFS path
  plus the directory stack, not by the whole tree.
- `follow_symlinks` reports target kinds and cuts canonical-path cycles on the
  current ancestry stack.
- `deinit` must be called even when iteration stops early; it closes open
  directory handles and frees pending names.

`walk.iterate` still reads and sorts one directory's names at a time. For
scanners that do not need deterministic order, `walk.iterateUnsorted` skips
the per-directory name collection and sorting entirely:

```zig
var it = try fsz.walk.iterateUnsorted(alloc, dir, io, .{});
defer it.deinit();

while (try it.nextBorrowed()) |entry| {
    // entry.path is valid until the next call.
}
```

The unsorted iterator is used by the polling watcher and snapshot rescans.

## Entry types

```zig
pub const Entry = struct {
    path: []u8,       // owned relative path
    kind: std.Io.File.Kind,
    size: u64,
    mtime: i96,       // nanoseconds since the Unix epoch
    inode: u64,       // 0 when the platform does not expose one
};

pub const BorrowedEntry = struct {
    path: []const u8, // valid until the next iterator call or deinit
    kind: std.Io.File.Kind,
    size: u64,
    mtime: i96,
    inode: u64,
};
```

Paths are relative to the directory passed to `collect`/`iterate` and use the
platform separator.

## Related

- [Watching](watch.md) uses `iterateUnsorted` for polling scans.
- [Paths and globs](path-glob.md) for filtering collected paths.
