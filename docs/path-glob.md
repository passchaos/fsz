# Paths and globs

## Paths

`fsz.path` is lexical: it never touches the filesystem. Separators follow the
host platform (`/` on POSIX, `\` on Windows); on Windows both `/` and `\` are
accepted as input separators.

| Helper | Behavior |
| --- | --- |
| `normalize(alloc, p)` | Collapses separators, removes `.`, resolves `..` where possible, removes trailing separators. Absolute paths never climb above their root; a fully collapsed relative path becomes `.`. |
| `join(alloc, parts)` | Joins parts with the platform separator and normalizes. Empty parts are ignored; absolute parts are not special-cased (use `resolve` for base-relative joining). |
| `resolve(alloc, base, p)` | Lexically joins `base` and `p`; an absolute `p` wins. |
| `relative(alloc, from, to)` | Normalizes both and returns a path reaching `to` from `from`. Different roots return `error.DifferentRoots`. |
| `basename(p)` / `dirname(p)` | Final component / directory portion without trailing separators. `dirname` returns `.` when there is no directory component. |
| `extension(p)` / `stem(p)` | Extension including the leading dot / basename without it. A leading dot is not an extension separator. |
| `withExtension(alloc, p, ext)` | Replaces the final extension or appends one; `""` removes it. `"md"` and `".md"` are equivalent. |
| `isAbsolute(p)` | POSIX absolute, Windows drive path, or UNC path. |
| `isSubpath(parent, child)` | Strict lexical containment. Equal paths return false; `..` is resolved first; relative/absolute mismatches are rejected. Bounded to 256 components. |
| `sanitizeRelative(alloc, p)` | Validates and normalizes a path that must stay relative to a directory; rejects NUL, absolute paths, empty input, and `..` escapes. |

`isSubpath` is lexical, not filesystem-based: it does not resolve symlinks.

`withExtension` is POSIX-first. Windows drive/UNC prefixes are handled by
`isAbsolute`/`normalize`, but full Windows path semantics are not emulated on
POSIX hosts; use `path.windows` for that.

### `path.windows`

`fsz.path.windows` is a platform-independent lexical namespace for Windows
paths. `isAbsolute`, `normalize`, `resolve`, and `isSubpath` understand drive
letters (`C:\`), drive-relative paths (`C:foo`), UNC roots
(`\\server\share`), both separators, and `..` clamping at absolute roots.
These functions run identically on Linux and Windows hosts.

`path.windows.isSubpath` is strict (equal paths are false) and
case-insensitive. It does not consult the current directory of a drive, so a
drive-relative `D:foo` resolved against a `C:` base is normalized on its own.

## Globs

`fsz.glob` matches `/`-separated relative paths.

Base syntax (used by `matches`, unchanged):

| Pattern | Matches |
| --- | --- |
| `*` | Any run of characters except `/` |
| `?` | Exactly one character except `/` |
| `**` | Any run of characters including `/` (recursive) |
| `[abc]`, `[a-z]`, `[!a]` | Character classes; classes never match `/` |

`**` matches zero or more path segments, so `a/**/b` matches `a/b`. An
unterminated `[` is treated as a literal `[`.

`matchesWith(pattern, path, options)` adds opt-in behavior:

| Option | Default | Meaning |
| --- | --- | --- |
| `case_insensitive` | `false` | Fold ASCII letters when comparing literals and classes. |
| `brace_expansion` | `true` | Expand `{a,b}` alternatives. When false, braces are literal. |
| `escape` | `'\\'` | Escape byte before `*`, `?`, `[`, `{`, `}`, `,`, and `\`. `0` disables escape processing. |
| `max_steps` | `1_000_000` | Bound on recursive match steps; `0` disables the limit. |

```zig
try fsz.glob.matchesWith("src/**/*.{zig,zon}", "src/watch/inotify.zig", .{});
```

Brace alternatives may be nested. Nesting deeper than `max_brace_depth` (8) is
treated literally, and brace expansion produces at most 32 pattern segments.
Patterns are byte-oriented, not Unicode-codepoint-oriented. `glob.matches`
keeps the historical unescaped, non-brace-expanding behavior.

## Related

- [Walking](walk.md) for collecting paths to match.
- [Platforms and limitations](platforms.md)
