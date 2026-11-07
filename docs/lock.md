# Advisory locking

`fsz.lock` provides whole-file advisory locks with a uniform API across Linux,
macOS/BSD, and Windows.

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

## API

| Call | Behavior |
| --- | --- |
| `acquire(io, path, mode, .blocking)` | Waits until the lock can be acquired. |
| `acquire(io, path, mode, .@"try")` | Returns `error.WouldBlock` when the lock is held. |
| `acquire(io, path, mode, .timeout)` | Returns `error.TimeoutNotSpecified`; use `acquireTimeout`. |
| `acquireTimeout(io, path, mode, timeout_ns)` | Polls non-blocking attempts until the deadline; `0` is one attempt. |
| `setMode(mode)` | Changes a held lock in place. Returns `error.NotHeld` after release. |
| `release()` | Releases the lock and closes the descriptor. Idempotent. |
| `deinit()` | Calls `release()`. |

`Mode` is `.exclusive` or `.shared`. `Wait` is `.blocking`, `.@"try"`, or
`.timeout`; `@"try"` is quoted because `try` is a Zig keyword.

Relative paths are resolved against the current working directory. Missing
lock files are created but never truncated. `acquireTimeout` retries at a
1 ms initial interval, backing off to a 32 ms cap for long waits, and returns
`error.WouldBlock` at the deadline. `std.math.maxInt(u64)` polls indefinitely.

## Backends

| Platform | Backend | Runtime status |
| --- | --- | --- |
| Linux | OFD `F_OFD_SETLK`/`F_OFD_SETLKW` fcntl locks | Runtime-tested on this host |
| macOS/BSD | `flock` with `LOCK_SH`/`LOCK_EX`/`LOCK_NB` | Compile-verified only |
| Windows | `LockFileEx`/`UnlockFileEx` over the whole file | Compile-verified only |
| Other | `error.Unsupported` | Not applicable |

Linux `F_OFD_SETLK` replaces the lock atomically. A failed upgrade keeps the
old shared lock held. macOS/BSD `flock` and Windows `LockFileEx` have no
in-place conversion, so the backend re-locks and reacquires the previous mode
best-effort if the new mode is unavailable. A failed upgrade returns
`error.WouldBlock`.

`release` is idempotent on every backend; closing the descriptor also
releases the lock at the kernel level.

The Linux backend is runtime-tested here. The macOS/BSD `flock` and Windows
`LockFileEx` backends are compile-verified only and are not claimed to be
runtime-correct.

## Related

- [Platforms and limitations](platforms.md)
