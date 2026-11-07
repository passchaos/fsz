# Memory maps, temp files, and durability

## Memory maps

`fsz.mmap` exposes `MAP_SHARED` file mappings. Writes through `bytesMut` are
visible to other mappings after `flush`/`flushRange`.

```zig
var map = try fsz.mmap.Map.openReadWrite(io, "data.bin");
defer map.deinit();

@memcpy(map.bytesMut(), payload);
try map.flush();
try map.resize(new_len);
```

| API | Behavior |
| --- | --- |
| `Map.openReadOnly(io, path)` | Maps the whole file read-only. |
| `Map.openReadWrite(io, path)` | Maps the whole file read-write. |
| `Map.openWindow(io, path, .{ .offset, .len, .writable })` | Maps a page-aligned subrange; `len == 0` means to end of file. |
| `Map.bytes()` | Const view of the mapping. |
| `Map.bytesMut()` | Mutable view; asserts the map is writable. |
| `Map.flush()` | `msync` the mapping. No-op for read-only and empty maps. |
| `Map.flushRange(offset, len)` | `msync` a page-aligned subrange; `len` is clamped to the mapping end. |
| `Map.resize(new_len)` | Resize a writable whole-file map. |
| `Map.advise(advice)` | Apply `madvise` advice. |
| `Map.deinit()` | Unmap and close the file. Does not implicitly flush. |

`WindowOptions.offset` must be a multiple of the system page size. Non-zero
lengths that extend past EOF return `error.InvalidRange`; an offset equal to
the file size yields an empty mapping; an offset past EOF returns
`error.InvalidRange`.

`resize` is limited to writable maps covering the whole file; window maps
return `error.InvalidResize`, and read-only maps return
`error.NotWritable`. Growing extends the file before remapping; shrinking
remaps before truncating. If a remap fails after the old mapping was
released, the map is left empty and the error is returned. A failed grow
leaves the file extended; a failed shrink leaves the file at its old length.

`advise` maps `normal`, `random`, `sequential`, `will_need`, and `dont_need`
to POSIX `madvise` on Linux/macOS/BSD. Linux-only advice (`dont_fork`,
`do_fork`, `mergeable`, `unmergeable`, `hugepage`, `no_hugepage`,
`dont_dump`, `do_dump`, `wipe_on_fork`, `keep_on_fork`, `cold`, `pageout`)
returns `error.Unsupported` on other platforms. An empty mapping is always a
no-op.

Limitations:

- Window mappings have a fixed length; only whole-file writable maps support
  `resize`.
- `mmap` does not grow files implicitly; zero-length files map as an empty
  slice.
- Windows returns `error.Unsupported` for mapping operations; the module still
  compiles.

## Temp files

`fsz.temp` creates unique names from `prefix + 16 hex digits + suffix` in the
caller's directory. Nothing is placed in a global temp directory implicitly.

```zig
var file = try fsz.temp.createFile(alloc, dir, io, .{
    .prefix = "fsz-",
    .suffix = ".tmp",
});
defer file.deinit(io); // closes and removes

var tree = try fsz.temp.createDir(alloc, dir, io, .{});
defer tree.deinit(io); // closes and removes recursively
```

`Options` carries `prefix` (default `"fsz-"`), `suffix` (default `""`), and
`mode` (`null` uses the platform default). Prefix and suffix must not contain
a path separator or NUL. Name collisions are retried a bounded number of
times.

`Guard` owns a path and removes it on `deinit`. `Guard.forget` stops ownership
without deleting the path; the caller then owns `sub_path`. `TempFile` and
`TempDir` combine a handle with a guard.

## Durability

`fsz.durable` provides explicit barriers:

| Call | Behavior |
| --- | --- |
| `syncFile(file, io)` | `fsync`-equivalent file sync. |
| `syncFileData(file, io)` | POSIX `fdatasync` when available; falls back to `syncFile`. |
| `syncDir(dir, io)` | Reopens the directory as a read-only descriptor and syncs it. Returns `error.Unsupported` on Windows. |
| `syncPath(io, path)` | Stats `path` and syncs a file or directory. Relative paths resolve against the current working directory. |

`syncDir` returns `error.Unsupported` on Windows because there is no reliable
directory-handle flush contract.

## Related

- [Atomic writes](atomic.md) uses `syncFileData` and `syncDir`.
- [Platforms and limitations](platforms.md)
