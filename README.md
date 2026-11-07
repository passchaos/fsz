# fsz

`fsz` is the shared filesystem/OS-primitive library for Project-Z. It replaces
ad-hoc file handling in zkv, kron, vort, pdfz, meridian, zui/zion, and imx.

- Zig **0.16.0**
- Standard library only, no external dependencies
- Explicit `std.Io` passed by the caller (`std.Io.Dir`, `std.Io.File`)
- Native OS backends where available, portable fallbacks elsewhere
- Runtime verification is Linux-only; macOS/BSD and Windows backends are
  compile-verified and are not claimed to be runtime-tested

## Implemented scope

| Module | Scope |
| --- | --- |
| `atomic` | Same-directory temp file + rename; `sync_data`, `sync_dir`, `mode`, `preserve_mode`, cross-device `fallback_copy`; absolute-path helper; transactional multi-file `writeMany` |
| `temp` | Unique file/dir names with prefix/suffix; `Guard` removal on deinit |
| `path` | `normalize`, `join`, `resolve`, `isSubpath`, `isAbsolute`, `extension`, `stem`, `withExtension`, `basename`, `dirname`, `relative`, `sanitizeRelative`; `path.windows` lexical drive/UNC helpers |
| `glob` | `matches` (`*`, `?`, `**`, `[abc]`, `[a-z]`, `[!a]`) and `matchesWith` (escapes, `{a,b}`, case-insensitive) |
| `walk` | Deterministic DFS `collect`/`iterate` plus unsorted streaming `iterateUnsorted`, with depth/follow/include/extension/hidden filters and metadata |
| `durable` | `syncFile`, `syncDir`, `syncPath` |
| `mmap` | Whole-file and page-aligned window mappings; `bytes`, `bytesMut`, `flush`, `flushRange`, `resize` (grow/shrink), `advise`, `deinit` |
| `lock` | Whole-file Linux OFD/fcntl locks; macOS/BSD `flock`; Windows `LockFileEx`; exclusive/shared, blocking/try/timeout, `setMode` upgrade/downgrade |
| `watch` | Linux inotify, macOS/BSD kqueue, Windows `ReadDirectoryChangesW`, and portable polling; bounded/coalescing queue, debounce/kind/suffix filters, overflow marker, `rescan` |
| `copy` | Recursive copy with overwrite/mode/time/symlink/hardlink policies; sparse holes; Linux reflinks/xattrs; recursive remove |

## Backend matrix

| Platform | `watch` backend | `lock` backend | Runtime status |
| --- | --- | --- | --- |
| Linux | inotify (`Backend.inotify`) | OFD `F_OFD_SETLK`/`F_OFD_SETLKW` | Runtime-tested on this host |
| macOS | kqueue `EVFILT_VNODE` (`Backend.kqueue`) | `flock` | Compile-verified only |
| FreeBSD / NetBSD / OpenBSD / DragonFlyBSD | kqueue `EVFILT_VNODE` (`Backend.kqueue`) | `flock` | Compile-verified only |
| Windows | `ReadDirectoryChangesW` (`Backend.windows`) | `LockFileEx`/`UnlockFileEx` | Compile-verified only |
| Other | polling (`Backend.poll`) | `error.Unsupported` | Not applicable |

`Backend.auto` selects inotify on Linux, kqueue on macOS/BSD,
`ReadDirectoryChangesW` on Windows, and polling everywhere else. The polling
watcher remains available on every platform via `Backend.poll`, and `.auto`
falls back to it when the native backend cannot be initialized. The native
backends are only selected on their own targets; requesting a foreign backend
returns `error.Unsupported`.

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
writes, optionally syncs the file data (`fdatasync` on POSIX, `fsync` on
Windows), renames over the destination, and optionally fsyncs the directory.
On any failure the temp file is removed.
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

### Batch writes

`atomic.writeMany(allocator, dir, io, specs, options)` applies several file
replacements as one best-effort transaction:

```zig
const specs = [_]fsz.atomic.FileSpec{
    .{ .path = "config/app.json", .bytes = json },
    .{ .path = "config/version", .bytes = "3\n", .mode = .fromMode(0o644) },
};
const stats = try fsz.atomic.writeMany(alloc, dir, io, &specs, .{
    .sync_data = true,
    .sync_dir = true,
    .backup_existing = true,
    .preserve_mode = true,
});
// stats.files, stats.backups, stats.bytes
```

Phase 1 validates every path and target, then writes and syncs a temporary
file in each target directory. Phase 2 moves existing targets to unique
`.fsz-bak-*` names (when `backup_existing`) and renames every temporary file
into place. If phase 1 fails, no target is touched and all temporary files
are deleted. If phase 2 fails, already committed targets are restored from
backups, newly created targets are removed, temporary files are deleted, and
the original error is returned. On success, backups are deleted and
`BatchStats` is returned.

Caveats:

- This is process-level rollback, not crash-atomic across files. A power loss
  or process kill between renames can leave a partially applied batch.
- With `backup_existing = false`, rollback can only remove targets that did
  not exist before the batch; replaced originals cannot be restored.
- Backup deletion after a successful commit is best-effort. A failed delete
  leaves a `.fsz-bak-*` file behind but does not fail the batch.
- Concurrent readers can observe some targets updated before others; the
  batch does not take locks.
- Paths are relative to `dir`, must name non-directory targets (a directory
  target returns `error.IsDir`), and duplicate paths return
  `error.DuplicatePath`. Every parent directory must already exist.
- There is no cross-device copy fallback: every temporary file is created in
  its target directory.
- `sync_dir = true` uses `durable.syncDir`, which returns `error.Unsupported`
  on Windows.

### Streaming walks

`walk.iterate(allocator, dir, io, options)` returns an iterator that yields
entries depth-first. Each directory's names are sorted bytewise before it is
traversed, so the order is deterministic and identical to `walk.collect`
(which is now a materializing wrapper around the iterator).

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

- `Entry.path` is owned by the caller; free it with `Entry.deinit(alloc)` or
  `walk.free` for a collected slice.
- Filters (`max_depth`, `follow_symlinks`, `include_dirs`, `include_files`,
  `extension`, `skip_hidden`) are identical to `collect`.
- `follow_symlinks` reports target kinds and cuts canonical-path cycles on
  the current ancestry stack.
- Memory is bounded by the not-yet-consumed names along the current DFS path
  plus the directory stack, not by the whole tree. `collect` still
  materializes all entries.
- `Iterator.nextBorrowed()` returns the same entries with a path that is valid
  only until the next iterator call. It avoids per-entry path allocation for
  scanners such as `watch` polling and rescan.
- `walk.iterateUnsorted` streams entries in filesystem iteration order without
  collecting or sorting each directory's names. It is used by the polling
  watcher and `rescan`, which do not require deterministic order.
- `deinit` must be called even when iteration stops early; it closes open
  directory handles and frees pending names.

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
- `IN_Q_OVERFLOW` from inotify, lost kqueue/`ReadDirectoryChangesW` tracking,
  and polling scan failures also emit `kind = .overflow`. Call
  `watcher.rescan()` to synthesize created/deleted events for changes since
  the last known snapshot.
- `rescan()` is a bounded recovery aid, not a journal. It reports created and
  deleted paths (renames appear as delete + create) and is limited by
  `rescan_max_entries` (default 65536); exceeding the limit emits another
  overflow event instead of updating the snapshot. The snapshot is seeded from
  the existing tree at `init`, so an immediate `rescan()` does not report
  pre-existing paths as created. A directory moved or renamed into the watched
  tree has its existing subtree added to the snapshot as well.
- Adjacent duplicate events are coalesced by default.
- `debounce_ns` coalesces events for the same path: the first event is
  delivered and later events for that path inside the window are dropped. The
  window restarts when a later event is delivered after expiry. `0` disables
  debouncing.
- `kinds` is a `KindFilter` bitmask. Fields default to false, so
  `.kinds = .{ .modified = true }` selects modified events only; the default is
  `.all`.
- `extensions` filters by path suffix (`std.mem.endsWith`). An empty slice
  means all paths. The slice is borrowed. Native backends apply the suffix
  filter before queueing file events and keep snapshots aligned, so filtered
  files do not consume queue capacity or appear in `rescan` diffs; directories
  are always included. Overflow markers bypass both kind and suffix filtering
  so they are not lost.
- `.auto` uses inotify on Linux, kqueue on macOS/BSD, and
  `ReadDirectoryChangesW` on Windows. If the native backend cannot be
  initialized, `.auto` falls back to polling. `Backend.poll` forces polling on
  every platform; `Backend.inotify`, `.kqueue`, and `.windows` return
  `error.Unsupported` on other targets.
- Inotify watches directories recursively and adds watches for new
  directories. kqueue watches the root and discovered directories with
  `EVFILT_VNODE` (`NOTE_WRITE|NOTE_DELETE|NOTE_RENAME|NOTE_EXTEND|NOTE_ATTRIB`);
  directory changes trigger a one-level re-scan that adds/removes watches.
  Per-file kqueue watches are opened only when `kinds.modified` is requested,
  and `extensions` further limits them to matching files, reducing one-fd-per-
  file pressure.
  Windows opens the directory with `FILE_LIST_DIRECTORY` and uses
  `ReadDirectoryChangesW` (`FILE_NOTIFY_INFORMATION` added/removed/modified and
  renamed old+new), with `bWatchSubtree` for recursive watching. None of the
  native backends follows symlinked directories.
- kqueue has no rename cookie; renames are reported as delete + create.
  Windows pairs `RENAMED_OLD_NAME`/`RENAMED_NEW_NAME` when both records are
  delivered; if the old half is lost the new name degrades to a creation.
- The kqueue file watches require read permission on regular files (they need
  an open descriptor); unreadable files are not watched.
- A Windows watcher with a pending read must not be moved, because the
  overlapped buffer lives inside the watcher value.
- Polling compares kind/size/mtime and pairs delete+create by inode as a
  rename heuristic.
- `rescan()` works for all four backends and emits synthetic created/deleted
  events from the backend snapshot; native backends also emit an overflow
  marker when they detect lost tracking.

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

// Change the held mode without closing the descriptor.
try lock.setMode(.shared);    // downgrade
try lock.setMode(.exclusive); // upgrade; error.WouldBlock if another shared lock is held
```

Linux uses open-file-description `F_OFD_SETLK`/`F_OFD_SETLKW` on a whole file.
macOS/BSD use `flock` with `LOCK_SH`/`LOCK_EX`/`LOCK_NB`; Windows uses
`LockFileEx`/`UnlockFileEx` over the whole-file range. Missing lock files are
created but never truncated. `@"try"` returns `error.WouldBlock` when the lock
is held. `acquireTimeout` retries at a 1ms initial interval, backing off to a
32ms cap for long waits, and returns `error.WouldBlock` at the deadline; a
timeout of 0 is a single non-blocking attempt. The `.timeout` value of `Wait`
is only valid with `acquireTimeout`;
`acquire` returns `error.TimeoutNotSpecified` for it. `release` is idempotent
on every backend. Platforms without an implementation return
`error.Unsupported`.

`setMode(mode)` changes a held lock in place. Linux `F_OFD_SETLK` replaces the
lock atomically and keeps the old shared lock when an upgrade conflicts.
macOS/BSD `flock` and Windows `LockFileEx` have no in-place conversion, so the
backend re-locks and reacquires the previous mode best-effort if the new mode
is unavailable. A failed upgrade returns `error.WouldBlock`; calling
`setMode` on a released lock returns `error.NotHeld`.

The Linux backend is runtime-tested here. The macOS/BSD `flock` and Windows
`LockFileEx` backends are compile-verified only; they are not claimed to be
runtime-correct.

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
`preserve_times` copies file, directory, and (on Linux) symlink mtimes.
`hardlinks = .link` tries a platform hard link for regular files and falls back
to a byte copy when the
filesystem rejects it; `CopyStats.hardlinks` and
`CopyStats.hardlink_fallbacks` report both outcomes. Hard-linked files share
the source inode, so mode, timestamps, and xattrs are inherently shared.

`sparse = true` uses Linux `SEEK_DATA`/`SEEK_HOLE` to recreate holes instead of
writing zeroes. Data extents use `copy_file_range` when available, with
positional I/O as the fallback. `CopyStats.sparse_bytes` counts source bytes
represented as holes. Filesystems without the seek extensions fall back to a
normal byte copy with `sparse_bytes == 0`.

`reflink = true` tries a Linux `FICLONE` copy-on-write clone before sparse or
byte copying. `CopyStats.reflinks` counts successful clones; filesystems or
cross-device copies that do not support reflinks fall back to the normal path.

`preserve_xattrs = true` copies Linux extended attributes via
`listxattr`/`getxattr`/`setxattr` for regular files and directories, and
`llistxattr`/`lgetxattr`/`lsetxattr` for symlinks. Unsupported filesystems and
denied attributes increment `CopyStats.xattr_skipped` instead of failing the
copy; `CopyStats.xattrs` counts attributes written.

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
- `glob.matchesWith(pattern, path, .{ .case_insensitive, .brace_expansion, .escape, .max_steps })`
  adds `\*`/`\?`/`\[` escapes and nested `{a,b}` alternatives. Brace nesting is
  bounded to 8 levels, and `max_steps` (default 1,000,000; `0` disables) bounds
  pathological backtracking. `glob.matches` keeps the historical unescaped,
  non-brace-expanding behavior.
- `mmap.Map.openWindow(io, path, .{ .offset, .len, .writable })` maps a
  page-aligned subrange; `len == 0` means "to end of file".
  `Map.resize(new_len)` is limited to writable maps covering the whole file
  and returns `error.InvalidResize` for window maps. Growing extends the file
  before remapping; shrinking remaps before truncating.
  `Map.advise(Advice)` maps common advice (`normal`, `random`, `sequential`,
  `will_need`, `dont_need`) to POSIX `madvise` on Linux/macOS/BSD; Linux-only
  advice returns `error.Unsupported` on other platforms.

## Limitations / deferred

- `durable.syncDir` returns `error.Unsupported` on Windows; there is no
  reliable equivalent to POSIX directory fsync.
- The macOS/BSD kqueue and Windows `ReadDirectoryChangesW` watcher backends and
  the macOS/BSD `flock` and Windows `LockFileEx` lock backends are
  compile-verified only on this Linux host. Runtime correctness on those
  platforms is not claimed.
- Native watchers do not follow symlinked directories. kqueue file watches
  require read permission on regular files, and kqueue reports renames as
  delete + create because it has no rename cookie.
- Windows watcher rename pairing depends on receiving both halves in order; a
  lost old half degrades to a creation. A watcher with a pending overlapped
  read must not be moved.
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
- `copy` preserves timestamps for regular files and directories; Linux also
  preserves symlink mtimes and copies symlink xattrs best-effort via the
  `l*xattr` syscalls. Hard-link attempts fall back to copying on any link
  error.
- `atomic.fallback_copy` is a last-resort path; because the temporary file is
  already in the target directory, a genuine `error.CrossDevice` should not
  normally occur. It exists for callers/tests that observe that error.
- `walk.collect` materializes every entry, so very large trees require
  proportional memory. `walk.iterate` retains only pending names along the
  current DFS path and the directory stack, but it still reads and sorts one
  directory's names at a time.
- `atomic.writeMany` is a best-effort process-level transaction, not a
  crash-atomic multi-file commit. Backups are deleted best-effort after a
  successful commit, and `backup_existing = false` gives up restoration of
  replaced originals.
- No `io_uring` specialization; all I/O goes through `std.Io`.

## Validation

```sh
zig build test
zig build test -Doptimize=ReleaseSafe
zig build test -Doptimize=ReleaseFast
zig build test-watch          # focused watcher tests
zig build test-lock           # focused lock tests
zig build test-path           # any module: test-atomic, test-glob, ...
zig build check-cross         # compile-only macOS/Windows/Linux cross checks
zig build bench               # ReleaseFast microbenchmarks
```

Current suite: 124 unit tests + 7 integration tests (131 total) in Debug,
ReleaseSafe, and ReleaseFast, plus fuzz smoke tests for `glob` and `path`.
`zig build check-cross` compiles the library, unit tests, and integration
tests for `aarch64-macos`, `x86_64-windows-gnu`, `x86_64-linux-gnu`,
`aarch64-linux-gnu`, and `riscv64-linux-gnu` without executing them. Runtime tests are Linux-first: the inotify and OFD
lock backends are exercised here, while kqueue, `ReadDirectoryChangesW`,
`flock`, and `LockFileEx` are compile-verified only.

lock backends are exercised here, while kqueue, `ReadDirectoryChangesW`,
`flock`, and `LockFileEx` are compile-verified only.
