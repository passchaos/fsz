# AGENTS.md — fsz

## Mission

`fsz` is the single shared filesystem/OS-primitive library for Project-Z
(zkv, kron, vort, pdfz, meridian, zui/zion, imx). Keep it dependency-free
(std only), Zig 0.16.0 compatible, and explicit about `std.Io`.

## Boundaries

- Own only this repository. Do not modify sibling repositories.
- No external packages. `build.zig.zon` keeps `.dependencies = .{}`.
- Use `std.Io.Dir` / `std.Io.File` with an explicit `io: std.Io`. Do not add
  new `std.fs` usage.
- Linux is the reference platform and the only runtime-tested platform for
  `lock` and `watch`. macOS/BSD use kqueue/`flock` and Windows uses
  `ReadDirectoryChangesW`/`LockFileEx`; those backends are compile-verified
  only here. Never claim runtime correctness for them. Other platforms must
  degrade explicitly (`error.Unsupported`) or use the polling watcher.
- Public APIs take explicit allocators and/or `std.Io`; no hidden globals.
- Event paths returned by `watch` are owned; document and preserve that.

## Layout

```
src/
  atomic.zig      atomic replace + batch facade
  atomic/batch.zig       transactional multi-file writeMany
  atomic/batch_types.zig public FileSpec/BatchOptions/BatchStats
  atomic/batch_ops.zig   prepare/commit/rollback phases
  atomic/temp_writer.zig shared temp-file creation for atomic writes
  temp.zig        unique temp files/dirs + Guard
  path.zig        lexical path helpers
  path_test.zig   path tests (imported by path.zig)
  path_windows.zig      platform-independent Windows lexical helpers
  path_windows_test.zig tests for path.windows
  glob.zig        glob matcher
  walk.zig        deterministic DFS collect + streaming facade
  walk/types.zig  Entry/Options/join helpers
  walk/iterator.zig streaming sorted DFS iterator
  walk/iterator_test.zig tests for the sorted iterator
  walk/unsorted.zig streaming unsorted scanner iterator
  durable.zig     fsync barriers
  mmap.zig        memory mappings
  mmap_posix.zig  POSIX mmap/madvise primitives
  mmap_unsupported.zig explicit Windows degradation
  mmap_test.zig   mmap tests (imported by mmap.zig)
  lock.zig        public lock facade + shared retry/deadline logic
  lock/linux.zig  Linux OFD fcntl backend
  lock/flock.zig  macOS/BSD flock backend (compile-verified only)
  lock/windows.zig Windows LockFileEx backend (compile-verified only)
  lock/unsupported.zig explicit degradation
  watch.zig       public watcher facade + backend selection
  watch_test.zig  facade/backend-selection tests (imported by watch.zig)
  watch/common.zig shared root resolution, clock, deadlines, path helpers
  watch/event.zig shared event queue
  watch/filter.zig kind/suffix filters + per-path debouncer
  watch/mapping.zig pure kqueue/Windows event mappings (tested on Linux)
  watch/rescan.zig shared snapshot-diff rescan
  watch/snapshot.zig shared snapshot map helpers
  watch/inotify.zig Linux backend
  watch/inotify_test.zig Linux backend tests
  watch/inotify_unsupported.zig explicit non-Linux degradation
  watch/kqueue.zig macOS/BSD backend (compile-verified only)
  watch/kqueue_sys.zig raw kqueue/kevent interfaces
  watch/kqueue_unsupported.zig explicit non-kqueue degradation
  watch/windows.zig Windows backend (compile-verified only)
  watch/windows_sys.zig raw ReadDirectoryChangesW interfaces
  watch/windows_unsupported.zig explicit non-Windows degradation
  watch/poll.zig  portable polling backend
  copy.zig        recursive copy/remove
  copy/options.zig public copy options/stats
  copy/remove.zig recursive remove
  copy/reflink.zig Linux FICLONE reflink copy
  copy/sparse.zig Linux SEEK_DATA/SEEK_HOLE sparse copy
  copy/xattr.zig  Linux xattr copy via raw syscalls
  copy_test.zig   copy/sparse/xattr tests (imported by copy.zig)
  root.zig        public exports
test/integration.zig package-level tests
bench/bench.zig  ReleaseFast microbenchmarks
docs/            user-facing module reference (linked from README.md)
.github/workflows/ci.yml  format, test, repeat, and cross-check gates
```

Keep files under roughly 500 lines. Split by stable responsibility; put
backend-specific code in `src/watch/`. Tests live beside implementation
(or in an adjacent `*_test.zig` imported from it). Prefer focused module
steps over one giant file. Shared watcher plumbing belongs in
`watch/common.zig`, not copied into each backend.

## Documentation

- `README.md` is the entry point: overview, module table, quick start,
  backend matrix, and validation commands.
- `docs/` holds the detailed reference, one page per stable area. When a
  public behavior, default, or limitation changes, update the matching page
  and any README summary in the same commit.
- Source files keep module-level `//!` docs and document public fields,
  ownership rules, and platform degradation.
- Do not duplicate long reference material in both README and `docs/`; link
  instead.

## API conventions

- Errors are Zig error sets; do not swallow I/O errors except explicitly
  documented best-effort cleanup and race handling.
- `atomic.writeFile` defaults: `sync_data = true`, `sync_dir = false`,
  `preserve_mode = true`, `fallback_copy = false`.
- `atomic.writeMany` defaults: `sync_data = true`, `sync_dir = false`,
  `backup_existing = true`, `preserve_mode = true`. Phase 1 writes synced
  temps; phase 2 renames. On an observed failure it restores backed-up
  targets, removes new targets and temps, and returns the original error.
  This is best-effort process-level transactionality, not crash-atomic across
  files. Backup deletion after success is best-effort. With
  `backup_existing = false`, replaced originals cannot be restored.
- `walk.collect` returns a `[]Entry` in deterministic DFS order (per-directory
  names sorted before descending); free with `walk.free` or each
  `Entry.deinit`. `walk.iterate` streams the same order with memory bounded by
  pending names along the current DFS path; always call `Iterator.deinit`,
  even after stopping early. `Iterator.nextBorrowed` yields a path valid only
  until the next call and is intended for zero-allocation scanners.
  `walk.iterateUnsorted` skips per-directory name collection/sorting for
  scanners that do not need deterministic order.
- `watch` coalesces adjacent duplicates and emits a `kind = .overflow` marker
  when the bounded queue drops events or a backend loses tracking. `rescan()`
  synthesizes created/deleted events from a bounded snapshot; it is not a
  journal. `debounce_ns` is leading-edge per path; `kinds` is a false-by-default
  bitmask with `.all` as the default; `extensions` is a borrowed suffix slice.
  inotify, kqueue, and polling apply the suffix filter before queueing file
  events and keep snapshots aligned; directories always pass. Windows keeps
  snapshots aligned but relies on the facade filter, so filtered Windows file
  events can still consume queue capacity. Overflow markers bypass both kind
  and suffix filters. Native watcher
  snapshots are seeded from the existing tree at `init` and refreshed for
  moved/renamed directories, so `rescan()` does not report pre-existing paths
  as created. `Backend.auto` selects inotify/kqueue/ReadDirectoryChangesW/
  polling by target; explicit foreign backends return `error.Unsupported`.
  kqueue reports renames as delete + create; its per-file watches are opened
  only when modified events are requested and the path matches `extensions`.
  Windows pairs `RENAMED_OLD_NAME`/`RENAMED_NEW_NAME` when both arrive.
- `lock.Wait` uses `@"try"` because `try` is a Zig keyword. `.timeout` is only
  valid with `acquireTimeout`; `acquire` returns `error.TimeoutNotSpecified`.
  Linux uses OFD fcntl locks, macOS/BSD use `flock`, and Windows uses
  `LockFileEx`; the retry/timeout loop is shared in `lock.zig`. `release` is
  idempotent on every backend. `setMode` upgrades/downgrades in place and
  returns `error.WouldBlock` when an upgrade conflicts; Linux keeps the old
  shared lock on failure, while flock/Windows reacquire the old mode
  best-effort.
- `copy.copyTree` copies to exactly `dst_path`; it does not append a basename.
  `hardlinks = .link` falls back to a byte copy and reports both counters.
  `sparse` uses Linux `copy_file_range` when available; `preserve_xattrs`
  includes symlink `l*xattr`; `preserve_times` includes Linux symlink mtimes.
  These are best-effort and counted in
  `CopyStats.sparse_bytes`/`xattrs`/`xattr_skipped`.
- `path.isSubpath` is strict (equal paths are false) and bounded to 256
  components; `glob.matches` keeps its historical unescaped behavior while
  `glob.matchesWith` adds options. `path.windows` is pure lexical and must stay
  testable on Linux.
- `mmap.Map.resize` grows by extending the file before remapping and shrinks by
  remapping before truncating; window maps return `error.InvalidResize`.

## Validation rules

1. Before building on a std API, compile a tiny probe (Zig 0.16 std is new:
   `std.Io.Dir`, `std.testing.io`, `std.os.linux.inotify_*`, OFD fcntl).
2. Run the narrowest test first:
   `zig build test-atomic`, `zig build test-watch`, etc.
3. Then the package gate:
   - `zig build test`
   - `zig build test -Doptimize=ReleaseSafe`
   - `zig build test -Doptimize=ReleaseFast`
4. Watcher tests must use generous timeouts and skip cleanly when the
   backend/filesystem is unavailable (`error.SkipZigTest`).
5. Run watcher and lock tests repeatedly (at least 5x) to catch timing
   flakiness: `zig build test-watch` and `zig build test-lock`.
6. Cross-compile checks must pass without executing:
   `zig build check-cross` (aarch64-macos, x86_64-windows-gnu,
   x86_64-linux-gnu, aarch64-linux-gnu, riscv64-linux-gnu), plus
   `zig test -target TARGET --dep fsz_identity -Mroot=src/root.zig
   -target TARGET -Mfsz_identity=src/identity.zig -fno-emit-bin`
   (add `-lc` for macOS/BSD). The internal identity module is shared with the
   separately exposed `dependency.module("identity")` so both public entry
   points use one identity type without linking watcher frameworks.
   These prove compilation only; do not describe them as runtime verification.
7. Do not commit with failing tests or claims of unimplemented features.
8. Keep `.zig-cache/` and `zig-out/` out of git.

## Commit

`fsz: filesystem primitives` was the initial commit message. Use a descriptive
message for follow-up commits. Commit only after the Debug, ReleaseSafe, and
ReleaseFast gates pass.
