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
- Linux is the reference platform for `lock` and the inotify watcher. Other
  platforms must degrade explicitly (`error.Unsupported`) or use the polling
  watcher; never pretend an unsupported durability/locking guarantee.
- Public APIs take explicit allocators and/or `std.Io`; no hidden globals.
- Event paths returned by `watch` are owned; document and preserve that.

## Layout

```
src/
  atomic.zig      atomic replace
  temp.zig        unique temp files/dirs + Guard
  path.zig        lexical path helpers
  glob.zig        glob matcher
  walk.zig        deterministic sorted walk
  durable.zig     fsync barriers
  mmap.zig        memory mappings
  lock.zig        Linux OFD locks
  watch.zig       public watcher facade
  watch/event.zig shared event queue
  watch/inotify.zig Linux backend
  watch/poll.zig  portable polling backend
  copy.zig        recursive copy/remove
  root.zig        public exports
test/integration.zig package-level tests
```

Keep files under roughly 500 lines. Split by stable responsibility; put
backend-specific code in `src/watch/`. Tests live beside implementation
(or in an adjacent `*_test.zig` imported from it). Prefer focused module
steps over one giant file.

## API conventions

- Errors are Zig error sets; do not swallow I/O errors except explicitly
  documented best-effort cleanup and race handling.
- `atomic.writeFile` defaults: `sync_data = true`, `sync_dir = false`.
- `walk.collect` returns a sorted `[]Entry`; free with `walk.free`.
- `watch` coalesces adjacent duplicates and emits an overflow marker when the
  bounded queue drops events.
- `lock.Wait` uses `@"try"` because `try` is a Zig keyword.
- `copy.copyTree` copies to exactly `dst_path`; it does not append a basename.

## Validation rules

1. Before building on a std API, compile a tiny probe (Zig 0.16 std is new:
   `std.Io.Dir`, `std.testing.io`, `std.os.linux.inotify_*`, OFD fcntl).
2. Run the narrowest test first:
   `zig build test-atomic`, `zig build test-watch`, etc.
3. Then the package gate:
   - `zig build test`
   - `zig build test -Doptimize=ReleaseSafe`
4. Watcher tests must use generous timeouts and skip cleanly when the
   backend/filesystem is unavailable (`error.SkipZigTest`).
5. Do not commit with failing tests or claims of unimplemented features.
6. Keep `.zig-cache/` and `zig-out/` out of git.

## Commit

`fsz: filesystem primitives` is the initial commit message. Commit only after
both Debug and ReleaseSafe gates pass.
