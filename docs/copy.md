# Copy and remove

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

`copyTree` copies the object at `src_path` (inside `src_dir`) to exactly
`dst_path` (inside `dst_dir`); it does not append a basename. Existing
destination directories are merged. The destination's parent directory must
already exist.

## Options

| Field | Default | Meaning |
| --- | --- | --- |
| `overwrite` | `false` | Replace existing destination files and symlinks; existing directories are merged regardless. |
| `preserve_mode` | `true` | Copy permission bits for files and directories. |
| `preserve_times` | `false` | Copy modification times for files, directories, and (on Linux) symlinks. |
| `symlinks` | `.copy` | `.copy`, `.skip`, or `.follow`. |
| `hardlinks` | `.copy` | `.copy` or `.link`. `.link` tries a platform hard link and falls back to a byte copy. |
| `sparse` | `false` | Recreate holes with Linux `SEEK_DATA`/`SEEK_HOLE`. |
| `reflink` | `false` | Try a Linux `FICLONE` copy-on-write clone first. |
| `preserve_xattrs` | `false` | Copy Linux extended attributes best-effort. |
| `max_depth` | `256` | Maximum recursion depth; exceeding it returns `error.DepthLimitExceeded`. |

`CopyStats` reports `files`, `dirs`, `symlinks`, `bytes`, `skipped`,
`hardlinks`, `hardlink_fallbacks`, `sparse_bytes`, `reflinks`, `xattrs`, and
`xattr_skipped`.

## Policies

- `symlinks = .copy` recreates the link with the same target.
- `symlinks = .skip` increments `skipped`.
- `symlinks = .follow` copies the target and cuts directory cycles by
  canonical path.
- `hardlinks = .link` tries a platform hard link for regular files and falls
  back to a byte copy when the filesystem rejects it. Both outcomes are
  counted. Hard-linked files share the source inode, so mode, timestamps, and
  xattrs are inherently shared.
- `sparse = true` uses Linux `SEEK_DATA`/`SEEK_HOLE` to recreate holes instead
  of writing zeroes. Data extents use `copy_file_range` when available, with
  positional I/O as the fallback. `CopyStats.sparse_bytes` counts source bytes
  represented as holes. Filesystems without the seek extensions fall back to a
  normal byte copy with `sparse_bytes == 0`.
- `reflink = true` tries a Linux `FICLONE` copy-on-write clone before sparse
  or byte copying. `CopyStats.reflinks` counts successful clones; filesystems
  or cross-device copies that do not support reflinks fall back to the normal
  path.
- `preserve_xattrs = true` copies Linux extended attributes via
  `listxattr`/`getxattr`/`setxattr` for regular files and directories, and
  `llistxattr`/`lgetxattr`/`lsetxattr` for symlinks. Unsupported filesystems
  and denied attributes increment `CopyStats.xattr_skipped` instead of failing
  the copy; `CopyStats.xattrs` counts attributes written.

## Removing

`removeTree(io, dir, sub_path, options)` removes a file, symlink, or directory
tree. `RemoveOptions.ignore_missing` defaults to `true`; setting it to `false`
returns `error.FileNotFound` for a missing path.

## Limitations

- `copyTree` uses path-based atomic file replacement and is not crash-atomic
  for an entire tree.
- Timestamp preservation is best-effort on platforms without the required
  syscalls. Linux additionally preserves symlink mtimes and copies symlink
  xattrs via the `l*xattr` syscalls.
- Hard-link attempts fall back to copying on any link error.
- Sparse, reflink, and xattr support depend on the host kernel and
  filesystem; unsupported cases degrade as described above.

## Related

- [Atomic writes](atomic.md)
- [Platforms and limitations](platforms.md)
