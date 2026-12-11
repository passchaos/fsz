# Platforms, limitations, and validation

## Support matrix

| Platform | `watch` backend | `lock` backend | Runtime status |
| --- | --- | --- | --- |
| Linux | inotify (`Backend.inotify`) | OFD `F_OFD_SETLK`/`F_OFD_SETLKW` | Runtime-tested on this host |
| macOS | FSEvents (`Backend.fsevents`) | `flock` | Runtime-tested on macOS |
| FreeBSD / NetBSD / OpenBSD / DragonFlyBSD | kqueue `EVFILT_VNODE` (`Backend.kqueue`) | `flock` | Compile-verified only |
| Windows | `ReadDirectoryChangesW` (`Backend.windows`) | `LockFileEx`/`UnlockFileEx` | Compile-verified only |
| Other | polling (`Backend.poll`) | `error.Unsupported` | Not applicable |

`mmap` is implemented for POSIX targets; Windows compiles against an explicit
`error.Unsupported` backend. `durable.syncDir` returns `error.Unsupported` on
Windows.

The BSD kqueue and Windows `ReadDirectoryChangesW` watcher backends and the
macOS/BSD `flock` and Windows `LockFileEx` lock backends are compile-verified
only on this Linux host. macOS FSEvents watch runtime behavior is covered by
`zig build test-watch` on macOS; the rest of the macOS/BSD runtime surface is
not claimed.

## Degradation rules

- `watch.Backend.auto` selects inotify on Linux, FSEvents on macOS, kqueue on
  BSD, `ReadDirectoryChangesW` on Windows, and polling everywhere else. If the
  native backend cannot be initialized, `.auto` falls back to polling.
- Requesting a foreign native backend returns `error.Unsupported`.
- `watch.Backend.poll` works on every platform.
- `lock` returns `error.Unsupported` on platforms without a backend.
- `mmap` returns `error.Unsupported` for mapping operations on Windows while
  still compiling.
- `durable.syncDir` returns `error.Unsupported` on Windows.
- Linux-only `mmap.advise` values return `error.Unsupported` on other POSIX
  platforms.

## Known limitations

### Watchers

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
- `watch` debouncing is leading-edge: the first event for a path is delivered
  and later events for the same path inside the window are dropped, including
  a different kind for the same path. Overflow markers bypass filters.
- The Windows watcher keeps its snapshot aligned with `extensions` but relies
  on the facade filter for delivery, so filtered Windows file events can
  still consume bounded-queue capacity. inotify, kqueue, and polling filter
  before queueing.
- `rescan()` is a bounded recovery aid, not a journal. It synthesizes created
  and deleted paths; modifications are not reconstructed, and renames appear
  as delete + create.

### Copy

- `copyTree` uses path-based atomic file replacement and is not crash-atomic
  for an entire tree. The destination's parent directory must already exist.
- `copy` preserves timestamps for regular files and directories; Linux also
  preserves symlink mtimes and copies symlink xattrs best-effort via the
  `l*xattr` syscalls.
- Hard-link attempts fall back to copying on any link error.
- Sparse, reflink, and xattr support depend on the host kernel and
  filesystem; unsupported cases degrade as documented in [Copy and remove](copy.md).

### Atomic writes

- `atomic.fallback_copy` is a last-resort path; because the temporary file is
  already in the target directory, a genuine `error.CrossDevice` should not
  normally occur. It exists for callers/tests that observe that error.
- `atomic.writeMany` is a best-effort process-level transaction, not a
  crash-atomic multi-file commit. Backups are deleted best-effort after a
  successful commit, and `backup_existing = false` gives up restoration of
  replaced originals.

### Walks and globs

- `walk.collect` materializes every entry, so very large trees require
  proportional memory. `walk.iterate` retains only pending names along the
  current DFS path and the directory stack, but it still reads and sorts one
  directory's names at a time.
- Glob matching is byte-oriented, not Unicode-codepoint-oriented. Brace
  alternatives are bounded to 8 nesting levels and 32 pattern segments;
  deeper braces are literal.
- `path.isSubpath` is lexical and bounded to 256 components (larger inputs
  report not-contained). It does not resolve symlinks.
- `path.windows` is lexical only: it does not consult the current directory of
  a drive, so a drive-relative `D:foo` resolved against a `C:` base is
  normalized on its own. `isSubpath` is strict (equal paths are false) and
  case-insensitive.
- `withExtension` is POSIX-first. Windows drive/UNC prefixes are handled by
  `isAbsolute`/`normalize`, but full Windows path semantics are not emulated
  on POSIX hosts; use `path.windows` for that.

### Memory maps

- `mmap` window mappings have a fixed length; only whole-file writable maps
  support `resize` (`error.InvalidResize` otherwise).
- If a remap inside `resize` fails, the old mapping has already been released
  and the map is left empty.
- `advise` is Linux-only for Linux-specific advice values.
- `mmap` does not grow files implicitly; zero-length files map as an empty
  slice.

### General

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

Watcher and lock tests should be run repeatedly to catch timing flakiness:

```sh
for i in 1 2 3 4 5; do zig build test-watch; done
for i in 1 2 3 4 5; do zig build test-lock; done
```

`zig build check-cross` compiles the library, unit tests, and integration
tests for `aarch64-macos`, `x86_64-windows-gnu`, `x86_64-linux-gnu`,
`aarch64-linux-gnu`, and `riscv64-linux-gnu` without executing them. These
checks prove compilation only; they are not runtime verification.

On this Linux host the suite currently contains 135 unit tests (134 pass; the
reflink test skips when the filesystem does not support `FICLONE`) plus 7
integration tests. The inotify and OFD lock backends are exercised at runtime here; the
kqueue, `ReadDirectoryChangesW`, `flock`, and `LockFileEx` backends are
compile-verified only.
