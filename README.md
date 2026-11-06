# fsz

`fsz` is the shared filesystem/OS-primitive library for Project-Z. It replaces
ad-hoc file handling in zkv, kron, vort, pdfz, meridian, zui/zion, and imx.

- Zig **0.16.0**
- Standard library only, no external dependencies
- Explicit `std.Io` passed by the caller (`std.Io.Dir`, `std.Io.File`)
- Linux-first for OS features; portable fallbacks where practical

## Implemented scope

| Module | Scope |
| --- | --- |
| `atomic` | Same-directory temp file + rename; `sync_data`, `sync_dir`, `mode`; absolute-path helper |
| `temp` | Unique file/dir names with prefix/suffix; `Guard` removal on deinit |
| `path` | `normalize`, `join`, `isAbsolute`, `extension`, `stem`, `basename`, `dirname`, `relative`, `sanitizeRelative` |
| `glob` | `*`, `?`, `**`, `[abc]`, `[a-z]`, `[!a]`, case-sensitive |
| `walk` | Sorted recursive collection with depth/follow/include/extension/hidden filters and metadata |
| `durable` | `syncFile`, `syncDir`, `syncPath` |
| `mmap` | Read-only and shared read-write mappings; `bytes`, `bytesMut`, `flush`, `deinit` |
| `lock` | Whole-file Linux OFD/fcntl locks, exclusive/shared, blocking/try |
| `watch` | Linux inotify recursive watches + polling fallback, bounded/coalescing queue |
| `copy` | Recursive copy with overwrite/mode/symlink policies; recursive remove |

## Usage

```zig
const std = @import("std");
const fsz = @import("fsz");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    // Atomic replace with durable data and directory entry.
    try fsz.atomic.writeFile(cwd, io, "config.json", "{}\n", .{
        .sync_data = true,
        .sync_dir = true,
        .mode = .fromMode(0o644),
    });

    // Sorted recursive walk.
    const entries = try fsz.walk.collect(init.gpa, cwd, io, .{
        .extension = ".json",
        .skip_hidden = true,
    });
    defer fsz.walk.free(init.gpa, entries);

    for (entries) |entry| {
        if (fsz.glob.matches("**/*.json", entry.path)) {
            std.debug.print("{s} ({d} bytes)\n", .{ entry.path, entry.size });
        }
    }
}
```

### Atomic writes

`writeFile` creates `.<basename>.fsz-tmp-<hex>` in the target directory,
writes, optionally fsyncs the file, renames over the destination, and
optionally fsyncs the directory. On any failure the temp file is removed.
`writeFileAbsolute` is a convenience wrapper for absolute paths.

`mode` is a `std.Io.File.Permissions`; on POSIX use `.fromMode(0o600)`.
Replacing a file also replaces its permissions.

### Watching

```zig
var watcher = try fsz.watch.Watcher.init(alloc, io, "src", .{
    .recursive = true,
    .poll_interval_ns = 50 * std.time.ns_per_ms,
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

- Events own their `path`/`old_path`; free with `Event.deinit(alloc)`.
- The queue is bounded (`max_queue`); dropped events produce one synthetic
  `kind = .other` event with `overflow = true` and an empty path.
- Adjacent duplicate events are coalesced by default.
- On Linux `.auto` uses inotify. Other platforms, or when inotify setup fails,
  fall back to polling.
- Inotify watches directories recursively and adds watches for new
  directories. It does not follow symlinked directories.
- Polling compares kind/size/mtime and pairs delete+create by inode as a
  rename heuristic.

### Locking

```zig
var lock = try fsz.lock.FileLock.acquire(io, "db.lock", .exclusive, .@"try");
defer lock.deinit();
```

Linux uses open-file-description `F_OFD_SETLK`/`F_OFD_SETLKW` on a whole file.
Missing lock files are created but never truncated. `@"try"` returns
`error.WouldBlock` when the lock is held. On non-Linux platforms `acquire`
returns `error.Unsupported`.

### Copy and remove

```zig
_ = try fsz.copy.copyTree(alloc, io, src_dir, "data", dst_dir, "backup", .{
    .overwrite = true,
    .preserve_mode = true,
    .symlinks = .copy,
});
try fsz.copy.removeTree(io, dst_dir, "backup", .{});
```

`copyTree` copies the object at `src_path` to exactly `dst_path`; existing
destination directories are merged. Symlink policies are `.copy`, `.skip`,
and `.follow`. Followed directory cycles are cut by canonical path.

## Limitations / deferred

- `durable.syncDir` returns `error.Unsupported` on Windows; there is no
  reliable equivalent to POSIX directory fsync.
- Inotify does not follow symlinked directories and has no cross-platform
  kqueue/Windows backend yet.
- Rename pairing in the polling backend is an inode heuristic; filesystems
  that report inode 0 or reuse inodes can misclassify.
- `watch` canonicalizes the watched path with `realpath`; events are reported
  relative to that canonical root. It reports changes after the fact and is
  not a transactional journal.
- `copyTree` uses path-based atomic file replacement and is not crash-atomic
  for an entire tree. The destination's parent directory must already exist.
- Glob matching is byte-oriented, not Unicode-codepoint-oriented.
- `mmap` fixes the mapping length at open time; growing the file later
  requires a new mapping.
- `walk.collect` sorts in memory; very large trees require proportional
  memory.
- `mmap` does not grow files; zero-length files map as an empty slice.
- No `io_uring` specialization; all I/O goes through `std.Io`.

## Validation

```sh
zig build test
zig build test -Doptimize=ReleaseSafe
zig build test-watch          # focused watcher tests
zig build test-path           # any module: test-atomic, test-glob, ...
```

Current suite: 53 unit tests + 3 integration tests (56 total) in both Debug
and ReleaseSafe.
