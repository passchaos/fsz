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
| `atomic` | Same-directory temp file + rename; `sync_data`, `sync_dir`, `mode`, `preserve_mode`, cross-device `fallback_copy`; absolute-path helper |
| `temp` | Unique file/dir names with prefix/suffix; `Guard` removal on deinit |
| `path` | `normalize`, `join`, `resolve`, `isSubpath`, `isAbsolute`, `extension`, `stem`, `withExtension`, `basename`, `dirname`, `relative`, `sanitizeRelative`; `path.windows` lexical drive/UNC helpers |
| `glob` | `matches` (`*`, `?`, `**`, `[abc]`, `[a-z]`, `[!a]`) and `matchesWith` (escapes, `{a,b}`, case-insensitive) |
| `walk` | Sorted recursive collection with depth/follow/include/extension/hidden filters and metadata |
| `durable` | `syncFile`, `syncDir`, `syncPath` |
| `mmap` | Whole-file and page-aligned window mappings; `bytes`, `bytesMut`, `flush`, `resize` (grow/shrink), `advise`, `deinit` |
| `lock` | Whole-file Linux OFD/fcntl locks, exclusive/shared, blocking/try/timeout |
| `watch` | Linux inotify recursive watches + polling fallback, bounded/coalescing queue, debounce/kind/suffix filters, overflow marker, `rescan` |
| `copy` | Recursive copy with overwrite/mode/time/symlink/hardlink policies; sparse holes; Linux xattrs; recursive remove |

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
With `preserve_mode = true` (the default) and `mode == null`, replacing an
existing regular file keeps its permission bits. An explicit `mode` always
wins.

`fallback_copy = false` by default. When true, a rename that fails with
`error.CrossDevice` is retried by writing a fresh temporary file in the target
directory, syncing it, and renaming that file. Normal same-directory renames
remain the atomic fast path. The temporary file is always created in the
target directory, so writing to a target on another mount (for example
`/dev/shm` from `/tmp`) still uses a same-directory rename; the integration
suite verifies this when the two paths are on different devices.

### Watching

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

- Events own their `path`/`old_path`; free with `Event.deinit(alloc)`.
- The queue is bounded (`max_queue`); dropped events produce one synthetic
  `kind = .overflow` event with `overflow = true` and an empty path.
- `IN_Q_OVERFLOW` from inotify and polling scan failures also emit
  `kind = .overflow`. Call `watcher.rescan()` to synthesize created/deleted
  events for changes since the last known snapshot.
- `rescan()` is a bounded recovery aid, not a journal. It reports created and
  deleted paths (renames appear as delete + create) and is limited by
  `rescan_max_entries` (default 65536); exceeding the limit emits another
  overflow event instead of updating the snapshot.
- Adjacent duplicate events are coalesced by default.
- `debounce_ns` coalesces events for the same path: the first event is
  delivered and later events for that path inside the window are dropped. The
  window restarts when a later event is delivered after expiry. `0` disables
  debouncing.
- `kinds` is a `KindFilter` bitmask. Fields default to false, so
  `.kinds = .{ .modified = true }` selects modified events only; the default is
  `.all`.
- `extensions` filters by path suffix (`std.mem.endsWith`). An empty slice
  means all paths. The slice is borrowed. Overflow markers bypass both kind and
  suffix filtering so they are not lost.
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

// Poll a non-blocking lock until a deadline.
var timed = try fsz.lock.FileLock.acquireTimeout(
    io,
    "db.lock",
    .exclusive,
    250 * std.time.ns_per_ms,
);
defer timed.deinit();
```

Linux uses open-file-description `F_OFD_SETLK`/`F_OFD_SETLKW` on a whole file.
Missing lock files are created but never truncated. `@"try"` returns
`error.WouldBlock` when the lock is held. `acquireTimeout` polls every
millisecond and returns `error.WouldBlock` at the deadline; a timeout of 0 is a
single non-blocking attempt. The `.timeout` value of `Wait` is only valid with
`acquireTimeout`; `acquire` returns `error.TimeoutNotSpecified` for it. On
non-Linux platforms both return `error.Unsupported`.

### Copy and remove

```zig
_ = try fsz.copy.copyTree(alloc, io, src_dir, "data", dst_dir, "backup", .{
    .overwrite = true,
    .preserve_mode = true,
    .preserve_times = true,
    .hardlinks = .link,
    .symlinks = .copy,
});
try fsz.copy.removeTree(io, dst_dir, "backup", .{});
```

`copyTree` copies the object at `src_path` to exactly `dst_path`; existing
destination directories are merged. Symlink policies are `.copy`, `.skip`,
and `.follow`. Followed directory cycles are cut by canonical path.
`preserve_times` copies file and directory mtimes. `hardlinks = .link` tries a
platform hard link for regular files and falls back to a byte copy when the
filesystem rejects it; `CopyStats.hardlinks` and
`CopyStats.hardlink_fallbacks` report both outcomes. Hard-linked files share
the source inode, so mode, timestamps, and xattrs are inherently shared.

`sparse = true` uses Linux `SEEK_DATA`/`SEEK_HOLE` to recreate holes instead of
writing zeroes. `CopyStats.sparse_bytes` counts source bytes represented as
holes. Filesystems without the seek extensions fall back to a normal byte copy
with `sparse_bytes == 0`.

`preserve_xattrs = true` copies Linux extended attributes via
`listxattr`/`getxattr`/`setxattr`. Unsupported filesystems, denied attributes,
and unsupported symlink xattrs increment `CopyStats.xattr_skipped` instead of
failing the copy; `CopyStats.xattrs` counts attributes written.

### Paths, globs, and mappings

- `path.resolve(base, p)` lexically joins and normalizes; absolute `p` wins.
- `path.isSubpath(parent, child)` is strict lexical containment. Equal paths
  return false, `..` is resolved first, and relative/absolute mismatches are
  rejected. It considers up to 256 components.
- `path.withExtension(path, ext)` replaces the final extension or appends one;
  `""` removes it. `"md"` and `".md"` are equivalent. This is POSIX-first:
  Windows drive/UNC prefixes are recognized by `isAbsolute`/`normalize`, but
  Windows path semantics are not fully emulated on other hosts.
- `path.windows` is a platform-independent lexical namespace for Windows
  paths. `isAbsolute`, `normalize`, `resolve`, and `isSubpath` understand
  drive letters (`C:\`), drive-relative paths (`C:foo`), UNC roots
  (`\\server\share`), both separators, and `..` clamping at absolute roots.
  These functions run identically on Linux and Windows hosts.
- `glob.matchesWith(pattern, path, .{ .case_insensitive, .brace_expansion, .escape })`
  adds `\*`/`\?`/`\[` escapes and nested `{a,b}` alternatives. Brace nesting is
  bounded to 8 levels. `glob.matches` keeps the historical unescaped,
  non-brace-expanding behavior.
- `mmap.Map.openWindow(io, path, .{ .offset, .len, .writable })` maps a
  page-aligned subrange; `len == 0` means "to end of file".
  `Map.resize(new_len)` is limited to writable maps covering the whole file
  and returns `error.InvalidResize` for window maps. Growing extends the file
  before remapping; shrinking remaps before truncating.
  `Map.advise(Advice)` maps to Linux `madvise`; other platforms return
  `error.Unsupported`.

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
- Glob matching is byte-oriented, not Unicode-codepoint-oriented. Brace
  alternatives are bounded to 8 nesting levels and 32 pattern segments;
  deeper braces are literal.
- `isSubpath` is lexical and bounded to 256 components (larger inputs report
  not-contained). It does not resolve symlinks.
- `path.windows` is lexical only: it does not consult the current directory of
  a drive, so a drive-relative `D:foo` resolved against a `C:` base is
  normalized on its own. `isSubpath` is strict (equal paths are false) and
  case-insensitive.
- `withExtension` is POSIX-first. Windows drive/UNC prefixes are handled by
  `isAbsolute`/`normalize`, but full Windows path semantics are not emulated
  on POSIX hosts; use `path.windows` for that.
- `mmap` window mappings have a fixed length; only whole-file writable maps
  support `resize` (`error.InvalidResize` otherwise). If a remap inside
  `resize` fails, the old mapping has already been released and the map is
  left empty. `advise` is Linux-only. Non-POSIX platforms return
  `error.Unsupported` for mapping operations; the module still compiles.
- `mmap` does not grow files implicitly; zero-length files map as an empty
  slice.
- `watch` debouncing is leading-edge: the first event for a path is delivered
  and later events for the same path inside the window are dropped, including
  a different kind for the same path. Overflow markers bypass filters.
- `copy` preserves timestamps for regular files and directories, not
  symlinks. Hard-link attempts fall back to copying on any link error.
- `atomic.fallback_copy` is a last-resort path; because the temporary file is
  already in the target directory, a genuine `error.CrossDevice` should not
  normally occur. It exists for callers/tests that observe that error.
- `walk.collect` sorts in memory; very large trees require proportional
  memory.
- No `io_uring` specialization; all I/O goes through `std.Io`.

## Validation

```sh
zig build test
zig build test -Doptimize=ReleaseSafe
zig build test -Doptimize=ReleaseFast
zig build test-watch          # focused watcher tests
zig build test-path           # any module: test-atomic, test-glob, ...
```

Current suite: 92 unit tests + 6 integration tests (98 total) in Debug,
ReleaseSafe, and ReleaseFast. Windows and macOS compile-check with
`zig test src/root.zig -target ... -fno-emit-bin`; runtime tests are Linux-first
and skip unsupported backends.
