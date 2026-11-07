# Atomic writes and batch transactions

`fsz.atomic` replaces files with a same-directory temporary file followed by a
rename. On POSIX filesystems and NTFS, a rename within one directory is
atomic, so readers observe either the old file or the new file, never a
partially written one.

## Single-file writes

```zig
try fsz.atomic.writeFile(cwd, io, "config/app.json", json, .{
    .sync_data = true,
    .sync_dir = true,
    .mode = .fromMode(0o644),
});
```

`writeFile` creates `.<basename>.fsz-tmp-<hex>` in the target directory, writes
the bytes, optionally syncs them (`fdatasync` on POSIX, `fsync` on Windows),
renames over the destination, and optionally fsyncs the directory. The
temporary file is removed if any step fails.

Defaults (`WriteOptions`):

| Field | Default | Meaning |
| --- | --- | --- |
| `sync_data` | `true` | Flush file contents before the rename. |
| `sync_dir` | `false` | Flush the directory entry after the rename. |
| `mode` | `null` | Use the platform default, or the preserved mode below. |
| `preserve_mode` | `true` | When replacing a regular file and `mode == null`, reuse its permission bits. |
| `fallback_copy` | `false` | Retry an `error.CrossDevice` rename by writing a fresh temporary file in the target directory. |

An explicit `mode` always wins. `mode` is a `std.Io.File.Permissions`; on
POSIX use `.fromMode(0o600)`.

`writeFileAbsolute(io, absolute_path, bytes, options)` is a convenience
wrapper that requires an absolute path. The parent directory must already
exist.

`fallback_copy` is a last-resort path. Because the temporary file is already
created in the target directory, a genuine `error.CrossDevice` should not
normally occur; the option exists for callers and tests that observe that
error.

## Batch writes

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

Defaults (`BatchOptions`):

| Field | Default | Meaning |
| --- | --- | --- |
| `sync_data` | `true` | Flush every temporary file before commit. |
| `sync_dir` | `false` | Flush every affected parent directory after commit. |
| `backup_existing` | `true` | Move existing targets to unique `.fsz-bak-*` names before replacing them. |
| `preserve_mode` | `true` | Reuse existing target permissions when `FileSpec.mode` is null. |

Phase 1 validates every path and target, then writes a temporary file in each
target directory (syncing it when `sync_data`). Phase 2 moves existing targets
aside (when `backup_existing`) and renames every temporary file into place.

- If phase 1 fails, no target is touched and all temporary files are deleted.
- If phase 2 fails, already committed targets are restored from backups,
  newly created targets are removed, temporary files are deleted, and the
  original error is returned.
- On success, backups are deleted and `BatchStats` is returned.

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

## Related

- [Temp and durability](mmap-durable-temp.md)
- [Copy and remove](copy.md)
