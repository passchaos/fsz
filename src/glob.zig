//! Glob matching for `/`-separated relative paths.
//!
//! Base syntax (used by `matches`, unchanged):
//!   *   any run of characters except `/`
//!   ?   exactly one character except `/`
//!   **  any run of characters including `/` (recursive)
//!   [abc], [a-z], [!a] character classes; classes never match `/`
//!
//! `matchesWith` adds opt-in escapes, brace alternatives, and ASCII
//! case-insensitive matching:
//!   \*  \?  \[  match the escaped character literally
//!   {a,b}       alternatives, nested up to `max_brace_depth` levels
//!
//! `**` matches zero or more path segments, so `a/**/b` matches `a/b`.
//! An unterminated `[` is treated as a literal `[`. Brace expansion is
//! bounded: nesting deeper than `max_brace_depth` is treated literally.
//! Patterns are byte-oriented, not Unicode-codepoint-oriented.

const std = @import("std");

pub const MatchOptions = struct {
    /// Fold ASCII letters when comparing literals and character classes.
    case_insensitive: bool = false,
    /// Expand `{a,b}` alternatives. When false, braces are literal.
    brace_expansion: bool = true,
    /// Escape byte used before `*`, `?`, `[`, `{`, `}`, `,`, and `\`.
    /// Set to 0 to disable escape processing.
    escape: u8 = '\\',
    /// Maximum recursive match steps before the match fails. This bounds
    /// pathological backtracking; `0` disables the limit.
    max_steps: usize = 1_000_000,
};

/// Maximum nesting depth of brace alternatives. Deeper `{` is literal.
pub const max_brace_depth: usize = 8;

/// Maximum number of pattern segments produced by brace expansion.
const max_segments: usize = 32;

/// Matches with the historical behavior: no escapes and no brace expansion.
pub fn matches(pattern: []const u8, path: []const u8) bool {
    return matchesWith(pattern, path, .{
        .case_insensitive = false,
        .brace_expansion = false,
        .escape = 0,
    });
}

/// Matches `path` against `pattern` using `options`.
///
/// Escapes apply only to the following byte; a trailing escape is a literal
/// escape byte. Brace alternatives may be nested; alternatives are matched in
/// order with ordinary backtracking.
pub fn matchesWith(pattern: []const u8, path: []const u8, options: MatchOptions) bool {
    const initial = [_]Segment{.{ .pat = pattern, .pos = 0 }};
    var steps = options.max_steps;
    return matchSegments(&initial, path, 0, options, 0, &steps);
}

const Segment = struct {
    pat: []const u8,
    pos: usize,
};

fn matchSegments(
    segments: []const Segment,
    s: []const u8,
    si: usize,
    opts: MatchOptions,
    depth: usize,
    steps: *usize,
) bool {
    if (opts.max_steps != 0) {
        if (steps.* == 0) return false;
        steps.* -= 1;
    }

    var first: usize = 0;
    while (first < segments.len and segments[first].pos >= segments[first].pat.len) {
        first += 1;
    }
    if (first == segments.len) return si == s.len;

    const count = segments.len - first;
    if (count > max_segments) return false;

    var local: [max_segments]Segment = undefined;
    @memcpy(local[0..count], segments[first..]);

    const p = local[0].pat;
    const ppos = local[0].pos;
    const c = p[ppos];

    if (c == '*') {
        if (ppos + 1 < p.len and p[ppos + 1] == '*') {
            const rest = ppos + 2;
            // `**/` may consume zero segments, including the slash.
            if (rest < p.len and p[rest] == '/') {
                local[0].pos = rest + 1;
                if (matchSegments(local[0..count], s, si, opts, depth, steps)) return true;
            }
            local[0].pos = rest;
            var k = si;
            while (true) {
                if (matchSegments(local[0..count], s, k, opts, depth, steps)) return true;
                if (k == s.len) break;
                k += 1;
            }
            return false;
        }

        local[0].pos = ppos + 1;
        var k = si;
        while (true) {
            if (matchSegments(local[0..count], s, k, opts, depth, steps)) return true;
            if (k == s.len or s[k] == '/') break;
            k += 1;
        }
        return false;
    }

    if (c == '?') {
        if (si == s.len or s[si] == '/') return false;
        local[0].pos = ppos + 1;
        return matchSegments(local[0..count], s, si + 1, opts, depth, steps);
    }

    if (c == '[') {
        if (parseClass(p, ppos, opts)) |cls| {
            if (si == s.len or s[si] == '/') return false;
            const hit = classMatches(p, cls, s[si], opts);
            if (hit == cls.negated) return false;
            local[0].pos = cls.end;
            return matchSegments(local[0..count], s, si + 1, opts, depth, steps);
        }
        if (si == s.len or s[si] != '[') return false;
        local[0].pos = ppos + 1;
        return matchSegments(local[0..count], s, si + 1, opts, depth, steps);
    }

    if (c == '{' and opts.brace_expansion and depth < max_brace_depth) {
        if (findBraceEnd(p, ppos, opts)) |end| {
            var alt_start = ppos + 1;
            while (true) {
                var j = alt_start;
                var nested: usize = 0;
                while (j < end) : (j += 1) {
                    const cj = p[j];
                    if (opts.escape != 0 and cj == opts.escape and j + 1 < end) {
                        j += 1;
                        continue;
                    }
                    if (cj == '{') {
                        nested += 1;
                    } else if (cj == '}') {
                        if (nested > 0) nested -= 1;
                    } else if (cj == ',' and nested == 0) {
                        break;
                    }
                }

                if (count + 1 > max_segments) return false;
                var next: [max_segments]Segment = undefined;
                var n: usize = 0;
                next[n] = .{ .pat = p[alt_start..j], .pos = 0 };
                n += 1;
                next[n] = .{ .pat = p, .pos = end + 1 };
                n += 1;
                for (local[1..count]) |seg| {
                    next[n] = seg;
                    n += 1;
                }
                if (matchSegments(next[0..n], s, si, opts, depth + 1, steps)) return true;

                if (j >= end) break;
                alt_start = j + 1;
            }
            return false;
        }
    }

    if (opts.escape != 0 and c == opts.escape) {
        var literal = opts.escape;
        var advance: usize = 1;
        if (ppos + 1 < p.len) {
            literal = p[ppos + 1];
            advance = 2;
        }
        if (si == s.len or !charEql(s[si], literal, opts)) return false;
        local[0].pos = ppos + advance;
        return matchSegments(local[0..count], s, si + 1, opts, depth, steps);
    }

    if (si == s.len or !charEql(s[si], c, opts)) return false;
    local[0].pos = ppos + 1;
    return matchSegments(local[0..count], s, si + 1, opts, depth, steps);
}

/// Returns the index of the `}` matching the `{` at `start`, or null when the
/// group is unterminated or nests deeper than `max_brace_depth`.
fn findBraceEnd(p: []const u8, start: usize, opts: MatchOptions) ?usize {
    var depth: usize = 0;
    var i = start;
    while (i < p.len) {
        const c = p[i];
        if (opts.escape != 0 and c == opts.escape and i + 1 < p.len) {
            i += 2;
            continue;
        }
        if (c == '{') {
            depth += 1;
            if (depth > max_brace_depth) return null;
        } else if (c == '}') {
            depth -= 1;
            if (depth == 0) return i;
        }
        i += 1;
    }
    return null;
}

fn charEql(a: u8, b: u8, opts: MatchOptions) bool {
    if (opts.case_insensitive) {
        return std.ascii.toLower(a) == std.ascii.toLower(b);
    }
    return a == b;
}

const Class = struct {
    /// Index just past the closing `]`.
    end: usize,
    content_start: usize,
    content_end: usize,
    negated: bool,
};

fn parseClass(pat: []const u8, start: usize, opts: MatchOptions) ?Class {
    var i = start + 1;
    if (i >= pat.len) return null;
    var negated = false;
    if (pat[i] == '!' or pat[i] == '^') {
        negated = true;
        i += 1;
    }
    const content_start = i;
    while (i < pat.len) {
        if (opts.escape != 0 and pat[i] == opts.escape and i + 1 < pat.len) {
            i += 2;
            continue;
        }
        if (pat[i] == ']') break;
        i += 1;
    }
    if (i >= pat.len) return null;
    return .{
        .end = i + 1,
        .content_start = content_start,
        .content_end = i,
        .negated = negated,
    };
}

fn classMatches(pat: []const u8, cls: Class, c: u8, opts: MatchOptions) bool {
    var i = cls.content_start;
    while (i < cls.content_end) {
        if (opts.escape != 0 and pat[i] == opts.escape and i + 1 < cls.content_end) {
            if (charEql(c, pat[i + 1], opts)) return true;
            i += 2;
            continue;
        }
        if (i + 2 < cls.content_end and pat[i + 1] == '-') {
            const lo = if (opts.case_insensitive) std.ascii.toLower(pat[i]) else pat[i];
            const hi = if (opts.case_insensitive) std.ascii.toLower(pat[i + 2]) else pat[i + 2];
            const cc = if (opts.case_insensitive) std.ascii.toLower(c) else c;
            if (cc >= lo and cc <= hi) return true;
            i += 3;
        } else {
            if (charEql(c, pat[i], opts)) return true;
            i += 1;
        }
    }
    return false;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn globFuzz(_: void, smith: *std.testing.Smith) !void {
    var pattern_buf: [128]u8 = undefined;
    const pattern_len: usize = @intCast(smith.slice(&pattern_buf));
    var path_buf: [128]u8 = undefined;
    const path_len: usize = @intCast(smith.slice(&path_buf));
    _ = matchesWith(pattern_buf[0..pattern_len], path_buf[0..path_len], .{});
}

test "glob matching never panics" {
    try testing.fuzz({}, globFuzz, .{});
}

fn expectMatch(pattern: []const u8, path: []const u8, expected: bool) !void {
    try testing.expectEqual(expected, matches(pattern, path));
}

test "literal and star" {
    try expectMatch("abc", "abc", true);
    try expectMatch("abc", "abd", false);
    try expectMatch("*.zig", "main.zig", true);
    try expectMatch("*.zig", "src/main.zig", false);
    try expectMatch("src/*.zig", "src/main.zig", true);
    try expectMatch("src/*.zig", "src/a/main.zig", false);
    try expectMatch("*", "", true);
    try expectMatch("a*", "a", true);
    try expectMatch("*a", "a", true);
    try expectMatch("a*b*c", "axxbyyc", true);
}

test "question mark" {
    try expectMatch("?.txt", "a.txt", true);
    try expectMatch("?.txt", "ab.txt", false);
    try expectMatch("a?c", "abc", true);
    try expectMatch("a?c", "a/c", false);
    try expectMatch("?", "", false);
}

test "character classes" {
    try expectMatch("[abc].txt", "a.txt", true);
    try expectMatch("[abc].txt", "d.txt", false);
    try expectMatch("[a-z].txt", "q.txt", true);
    try expectMatch("[a-z].txt", "Q.txt", false);
    try expectMatch("[!a].txt", "b.txt", true);
    try expectMatch("[!a].txt", "a.txt", false);
    try expectMatch("[^a].txt", "b.txt", true);
    try expectMatch("[a-cx-z].txt", "y.txt", true);
    try expectMatch("[a-cx-z].txt", "d.txt", false);
    try expectMatch("[abc]", "/", false);
    try expectMatch("[!a]", "/", false);
    try expectMatch("[]", "", false);
}

test "unterminated class is literal" {
    try expectMatch("[abc", "[abc", true);
    try expectMatch("a[b", "a[b", true);
    try expectMatch("a[b", "ab", false);
}

test "recursive double star" {
    try expectMatch("**", "", true);
    try expectMatch("**", "a/b/c", true);
    try expectMatch("**/*.zig", "main.zig", true);
    try expectMatch("**/*.zig", "src/a/main.zig", true);
    try expectMatch("a/**/b", "a/b", true);
    try expectMatch("a/**/b", "a/x/b", true);
    try expectMatch("a/**/b", "a/x/y/b", true);
    try expectMatch("a/**/b", "a/x/c", false);
    try expectMatch("a/**", "a/b/c", true);
    try expectMatch("a/**", "a", false);
    try expectMatch("src/**/*", "src/a/b/c", true);
    try expectMatch("src/**/*", "src", false);
}

test "case sensitive by default" {
    try expectMatch("*.ZIG", "main.zig", false);
    try expectMatch("Main.zig", "main.zig", false);
}

test "mixed" {
    try expectMatch("src/**/[a-m]*.zig", "src/a/b/main.zig", true);
    try expectMatch("src/**/[a-m]*.zig", "src/a/b/main.txt", false);
    try expectMatch("src/**/[!a-m]*.zig", "src/a/b/other.zig", true);
    try expectMatch("src/**/[!a-m]*.zig", "src/a/b/alpha.zig", false);
}

// ---------------------------------------------------------------------------
// matchesWith tests
// ---------------------------------------------------------------------------

fn expectMatchWith(
    pattern: []const u8,
    path: []const u8,
    options: MatchOptions,
    expected: bool,
) !void {
    try testing.expectEqual(expected, matchesWith(pattern, path, options));
}

test "escaped metacharacters" {
    const opts: MatchOptions = .{};
    try expectMatchWith("a\\*b", "a*b", opts, true);
    try expectMatchWith("a\\*b", "axxb", opts, false);
    try expectMatchWith("a\\?b", "a?b", opts, true);
    try expectMatchWith("a\\?b", "axb", opts, false);
    try expectMatchWith("a\\[b", "a[b", opts, true);
    try expectMatchWith("a\\[b", "ab", opts, false);
    try expectMatchWith("a\\\\b", "a\\b", opts, true);
    // A trailing escape is a literal escape byte.
    try expectMatchWith("a\\", "a\\", opts, true);
    // Escapes inside character classes.
    try expectMatchWith("[\\]]", "]", opts, true);
    try expectMatchWith("[a\\-c]", "-", opts, true);
    // Disabling escapes restores literal backslash handling.
    try expectMatchWith("a\\*b", "a\\zzb", .{ .escape = 0 }, true);
    try expectMatchWith("a\\*b", "a*b", .{ .escape = 0 }, false);
}

test "brace alternatives" {
    const opts: MatchOptions = .{};
    try expectMatchWith("*.{zig,zon}", "main.zig", opts, true);
    try expectMatchWith("*.{zig,zon}", "build.zon", opts, true);
    try expectMatchWith("*.{zig,zon}", "notes.md", opts, false);
    try expectMatchWith("{src,lib}/**/*.zig", "src/a/main.zig", opts, true);
    try expectMatchWith("{src,lib}/**/*.zig", "lib/main.zig", opts, true);
    try expectMatchWith("{src,lib}/**/*.zig", "bin/main.zig", opts, false);
    try expectMatchWith("a{b,{c,d}}e", "abe", opts, true);
    try expectMatchWith("a{b,{c,d}}e", "ace", opts, true);
    try expectMatchWith("a{b,{c,d}}e", "ade", opts, true);
    try expectMatchWith("a{b,{c,d}}e", "aee", opts, false);
    try expectMatchWith("a{,b}c", "ac", opts, true);
    try expectMatchWith("a{,b}c", "abc", opts, true);
    // Escaped comma stays inside one alternative.
    try expectMatchWith("{a\\,b,c}", "a,b", opts, true);
    try expectMatchWith("{a\\,b,c}", "c", opts, true);
    // Unbalanced braces are literal.
    try expectMatchWith("a{b", "a{b", opts, true);
    try expectMatchWith("a{b", "ab", opts, false);
    // Disabled brace expansion.
    try expectMatchWith("*.{zig,zon}", "main.zig", .{ .brace_expansion = false }, false);
    try expectMatchWith("a{b,c}", "a{b,c}", .{ .brace_expansion = false }, true);
}

test "case insensitive option" {
    const insensitive: MatchOptions = .{ .case_insensitive = true };
    try expectMatchWith("*.ZIG", "main.zig", insensitive, true);
    try expectMatchWith("*.zig", "MAIN.ZIG", insensitive, true);
    try expectMatchWith("Main.zig", "main.zig", insensitive, true);
    try expectMatchWith("[a-z].TXT", "Q.txt", insensitive, true);
    try expectMatchWith("[!a-z].TXT", "Q.txt", insensitive, false);
    try expectMatchWith("{Zig,ZON}", "zon", insensitive, true);
    try expectMatchWith("*.ZIG", "main.zig", .{ .case_insensitive = false }, false);
}

test "step budget bounds pathological backtracking" {
    const pattern = "*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*b";
    const path = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try testing.expect(!matchesWith(pattern, path, .{ .max_steps = 100 }));
    try testing.expect(matchesWith("*a", "a", .{ .max_steps = 100 }));
}

test "brace depth is bounded" {
    // Eight nested groups expand to the single alternative `a`.
    try testing.expect(matchesWith("{{{{{{{{a}}}}}}}}", "a", .{}));
    // Nine exceed max_brace_depth (8), so the outer `{` is literal and the
    // pattern cannot match a flat path.
    try testing.expect(!matchesWith("{{{{{{{{{a}}}}}}}}}", "a", .{}));
}
