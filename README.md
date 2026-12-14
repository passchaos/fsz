# fsz

`fsz` is the shared filesystem/OS-primitive library for Project-Z. It replaces
ad-hoc file handling in zkv, kron, vort, pdfz, meridian, zui/zion, and imx.

- Zig **0.16.0**, standard library only, no external dependencies
- Explicit `std.Io` passed by the caller (`std.Io.Dir`, `std.Io.File`)
- Native OS backends where available, portable fallbacks elsewhere
- Runtime verification covers Linux (inotify) and macOS (FSEvents); BSD and
  Windows backends are compile-verified only.

## Modules

| Module | Scope | Reference |
| --- | --- | --- |
| `atomic` | Same-directory temp file + rename; `sync_data`, `sync_dir`, `mode`, `preserve_mode`, cross-device `fallback_copy`; transactional multi-file `writeMany` | [Atomic writes](docs/atomic.md) |
| `temp` | Unique file/dir names with prefix/suffix; `Guard` removal on deinit | [Temp and durability](docs/mmap-durable-temp.md#temp-files) |
| `path` | `normalize`, `join`, `resolve`, `isSubpath`, `isAbsolute`, `extension`, `stem`, `withExtension`, `basename`, `dirname`, `relative`, `sanitizeRelative`; `path.windows` lexical drive/UNC helpers | [Paths and globs](docs/path-glob.md#paths) |
| `glob` | `matches` (`*`, `?`, `**`, `[abc]`, `[a-z]`, `[!a]`) and `matchesWith` (escapes, `{a,b}`, case-insensitive, step budget) | [Paths and globs](docs/path-glob.md#globs) |
| `walk` | Deterministic DFS `collect`/`iterate` plus unsorted streaming `iterateUnsorted`, with depth/follow/include/extension/hidden filters and metadata | [Walking](docs/walk.md) |
| `durable` | `syncFile`, `syncFileData`, `syncDir`, `syncPath` | [Temp and durability](docs/mmap-durable-temp.md#durability) |
| `mmap` | Whole-file and page-aligned window mappings; `bytes`, `bytesMut`, `flush`, `flushRange`, `resize`, `advise` | [Memory maps](docs/mmap-durable-temp.md#memory-maps) |
| `lock` | Linux OFD/fcntl locks; macOS/BSD `flock`; Windows `LockFileEx`; exclusive/shared, blocking/try/timeout, `setMode` | [Locking](docs/lock.md) |
| `watch` | Linux inotify, macOS FSEvents, BSD kqueue, Windows `ReadDirectoryChangesW`, portable polling; bounded queue, filters, overflow marker, `rescan` | [Watching](docs/watch.md) |
| `copy` | Recursive copy with overwrite/mode/time/symlink/hardlink policies; sparse holes; Linux reflinks/xattrs; recursive remove | [Copy and remove](docs/copy.md) |
| `identity` | Device and inode identity from a borrowed file or a directory-relative path; follows symlinks without reading contents | [File identity](docs/identity.md) |

## Quick start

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

    // Deterministic recursive walk.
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

## Backend matrix

| Platform | `watch` backend | `lock` backend | Runtime status |
| --- | --- | --- | --- |
| Linux | inotify (`Backend.inotify`) | OFD `F_OFD_SETLK`/`F_OFD_SETLKW` | Runtime-tested on this host |
| macOS | FSEvents (`Backend.fsevents`) | `flock` | Runtime-tested on macOS |
| FreeBSD / NetBSD / OpenBSD / DragonFlyBSD | kqueue `EVFILT_VNODE` (`Backend.kqueue`) | `flock` | Compile-verified only |
| Windows | `ReadDirectoryChangesW` (`Backend.windows`) | `LockFileEx`/`UnlockFileEx` | Compile-verified only |
| Other | polling (`Backend.poll`) | `error.Unsupported` | Not applicable |

`Backend.auto` selects inotify on Linux, FSEvents on macOS, kqueue on BSD, and
`ReadDirectoryChangesW` on Windows, and falls back to polling when it cannot be
initialized. Requesting a foreign backend returns `error.Unsupported`. See
[Platforms and limitations](docs/platforms.md) for the full support matrix,
degradation rules, and known constraints.

## Documentation

- [Atomic writes and batch transactions](docs/atomic.md)
- [Walking directories](docs/walk.md)
- [Watching filesystems](docs/watch.md)
- [Advisory locking](docs/lock.md)
- [Copy and remove](docs/copy.md)
- [File identity](docs/identity.md)
- [Paths and globs](docs/path-glob.md)
- [Memory maps, temp files, and durability](docs/mmap-durable-temp.md)
- [Platforms, limitations, and validation](docs/platforms.md)

## Validation

```sh
zig build test
zig build test -Doptimize=ReleaseSafe
zig build test -Doptimize=ReleaseFast
zig build test-watch          # focused watcher tests
zig build test-lock           # focused lock tests
zig build test-path           # any module: test-atomic, test-glob, ...
zig build test-identity       # focused file identity tests
zig build check-cross         # compile-only macOS/Windows/Linux cross checks
zig build bench               # ReleaseFast microbenchmarks
```

On this Linux host the current suite is 135 general unit tests plus 12 focused
identity tests (146 pass in total; the reflink
test skips when the filesystem does not support `FICLONE`) plus 7 integration
tests in
Debug, ReleaseSafe, and ReleaseFast. `zig build check-cross` compiles the
library, unit tests, and integration tests for `aarch64-macos`,
`x86_64-windows-gnu`, `x86_64-linux-gnu`, `aarch64-linux-gnu`, and
`riscv64-linux-gnu` without executing them. Runtime tests are Linux-first: the
inotify and OFD lock backends are exercised here, while kqueue,
`ReadDirectoryChangesW`, `flock`, and `LockFileEx` are compile-verified only.
