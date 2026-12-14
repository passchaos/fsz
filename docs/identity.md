# File identity

`fsz.identity` obtains a file's filesystem identity from metadata. It is useful
for matching a path to an already-open file, recognizing hard links, or avoiding
writing search output back into an input file.

The package also exposes `dependency.module("identity")` with the same public
API as the standalone module root. Consumers that need only file identity can
import that module directly; it does not link the macOS watcher frameworks.

```zig
const original = try fsz.identity.fromFile(file, io);
const candidate = try fsz.identity.fromPath(dir, io, "candidate.txt");
if (original.eql(candidate)) {
    // Both observations identify the same filesystem object.
}
```

`Identity` contains `device: u64` and `inode: u64`. `eql` compares both fields.
Its fields are opaque filesystem identifiers; callers should compare them as a
pair rather than interpret `device` as a mount ID.

## Ownership and behavior

`fromFile(file: std.Io.File, io: std.Io) !Identity` borrows `file`. It does not
close the handle, read file contents, or change the file cursor. On Linux, an
open file retains its identity after a rename or after its last path is deleted.

`fromPath(dir: std.Io.Dir, io: std.Io, path: []const u8) !Identity` borrows `dir`
and `path`, follows symbolic links, and reads metadata without reading file
contents. Relative paths resolve against `dir`; absolute paths follow the
platform's usual directory-relative syscall rules. Linux and macOS/BSD query
metadata directly without opening the target, so a FIFO does not need a reader
or writer. Windows uses a temporary file handle and always closes it before
returning.

No allocation or identity resource is returned. Both functions honor
`io.checkCancel()` before starting a metadata query, after a successful result,
and when retrying an interrupted query. A Windows native cancellation also
returns `error.Canceled`, even if `std.Io` has no outstanding cancellation.
Cancellation is cooperative: a raw metadata syscall that is
already waiting in the kernel is not interrupted by this module's `std.Io` hook.

Hard links and a symbolic link's target compare equal. Distinct files with
identical contents compare different. A rename does not itself change identity;
replacing a path with another file does. Filesystems can reuse inode numbers
after deletion, so these values are observations rather than permanent IDs.
Path queries are subject to filesystem races, and identity equality does not
freeze contents or reserve a pathname. Filesystem implementations and cloned
volumes may impose further identity limitations.

## Platforms

| Platform | Device value | Metadata query | Validation status |
| --- | --- | --- | --- |
| Linux | `(dev_major << 32) \| dev_minor` from `statx` | `statx`, with `AT_EMPTY_PATH` for an open file | Runtime validation on Linux |
| Windows | Volume serial number | `File.stat` inode and `NtQueryVolumeInformationFile`; temporary handle for paths | Compilation only; no runtime claim |
| macOS / FreeBSD / NetBSD / OpenBSD / DragonFlyBSD | Native `st_dev` bits widened to `u64` | `fstat` / `fstatat` | Compilation only; no runtime claim |
| Other | None | `error.Unsupported` | Explicit degradation |

Linux requires `statx` and an inode reported in the returned mask. A kernel or
filesystem that cannot provide these returns `error.Unsupported`. There is no
fallback to an inode alone or to a canonical path. The device/inode pair does
not distinguish bind mounts of the same underlying object.

macOS/BSD builds use the platform C interfaces supplied by Zig's standard
library; final applications must link the platform C runtime where required.

## Errors and validation

Missing paths return `error.FileNotFound`, a non-directory path component
returns `error.NotDir`, and a symbolic-link cycle returns `error.SymLinkLoop`.
NUL-containing or overlong paths return `error.BadPathName` or
`error.NameTooLong`. Permission failures, invalid borrowed handles, kernel
resource shortages, I/O errors, unsupported metadata and unexpected OS errors
are returned explicitly. The caller must keep a borrowed handle valid throughout
the query. Windows also propagates standard file-open and file-stat errors.

Run `zig build test-identity` for the focused tests. They cover hard links,
distinct files, symlinks, directory-relative queries, rename/unlink behavior,
cursor and handle ownership, FIFO metadata, path errors, and cancellation on
Linux. A separate test references both public functions through function
pointers on every target, so compile-only cross gates analyze the active backend
even when Linux runtime tests skip.

The Linux acceptance run passed all 12 focused identity tests and the complete
package gates in Debug, ReleaseSafe and ReleaseFast: 134 general unit tests and
12 identity tests passed, one
reflink test skipped for filesystem support, and all seven integration tests
passed. Watcher and lock suites each ran five times across these package and
focused gates. `check-cross` passed the five configured targets; direct root
test compilation also passed the four BSD targets. These foreign checks prove
compilation only, including the selected identity backend.
