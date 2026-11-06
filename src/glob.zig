//! Case-sensitive glob matching for `/`-separated relative paths.
//!
//! Supported syntax:
//!   *   any run of characters except `/`
//!   ?   exactly one character except `/`
//!   **  any run of characters including `/` (recursive)
//!   [abc], [a-z], [!a] character classes; classes never match `/`
//!
//! `**` matches zero or more path segments, so `a/**/b` matches `a/b`.
//! An unterminated `[` is treated as a literal `[`. There is no escape
//! character; use a character class for literal metacharacters.

const std = @import("std");

pub fn matches(pattern: []const u8, path: []const u8) bool {
    return matchAt(pattern, 0, path, 0);
}

fn matchAt(pat: []const u8, pi: usize, s: []const u8, si: usize) bool {
    var p = pi;
    var i = si;
    while (p < pat.len) {
        switch (pat[p]) {
            '*' => {
                if (p + 1 < pat.len and pat[p + 1] == '*') {
                    const rest = p + 2;
                    // `**/` may consume zero segments, including the slash.
                    if (rest < pat.len and pat[rest] == '/') {
                        if (matchAt(pat, rest + 1, s, i)) return true;
                    }
                    var k = i;
                    while (true) {
                        if (matchAt(pat, rest, s, k)) return true;
                        if (k == s.len) break;
                        k += 1;
                    }
                    return false;
                }

                var k = i;
                while (true) {
                    if (matchAt(pat, p + 1, s, k)) return true;
                    if (k == s.len or s[k] == '/') break;
                    k += 1;
                }
                return false;
            },
            '?' => {
                if (i == s.len or s[i] == '/') return false;
                p += 1;
                i += 1;
            },
            '[' => {
                if (parseClass(pat, p)) |cls| {
                    if (i == s.len or s[i] == '/') return false;
                    const hit = classMatches(pat, cls, s[i]);
                    if (hit == cls.negated) return false;
                    p = cls.end;
                    i += 1;
                } else {
                    if (i == s.len or s[i] != '[') return false;
                    p += 1;
                    i += 1;
                }
            },
            else => {
                if (i == s.len or s[i] != pat[p]) return false;
                p += 1;
                i += 1;
            },
        }
    }
    return i == s.len;
}

const Class = struct {
    /// Index just past the closing `]`.
    end: usize,
    content_start: usize,
    content_end: usize,
    negated: bool,
};

fn parseClass(pat: []const u8, start: usize) ?Class {
    var i = start + 1;
    if (i >= pat.len) return null;
    var negated = false;
    if (pat[i] == '!' or pat[i] == '^') {
        negated = true;
        i += 1;
    }
    const content_start = i;
    while (i < pat.len and pat[i] != ']') i += 1;
    if (i >= pat.len) return null;
    return .{
        .end = i + 1,
        .content_start = content_start,
        .content_end = i,
        .negated = negated,
    };
}

fn classMatches(pat: []const u8, cls: Class, c: u8) bool {
    var i = cls.content_start;
    while (i < cls.content_end) {
        if (i + 2 < cls.content_end and pat[i + 1] == '-') {
            if (c >= pat[i] and c <= pat[i + 2]) return true;
            i += 3;
        } else {
            if (c == pat[i]) return true;
            i += 1;
        }
    }
    return false;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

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

test "case sensitive" {
    try expectMatch("*.ZIG", "main.zig", false);
    try expectMatch("Main.zig", "main.zig", false);
}

test "mixed" {
    try expectMatch("src/**/[a-m]*.zig", "src/a/b/main.zig", true);
    try expectMatch("src/**/[a-m]*.zig", "src/a/b/main.txt", false);
    try expectMatch("src/**/[!a-m]*.zig", "src/a/b/other.zig", true);
    try expectMatch("src/**/[!a-m]*.zig", "src/a/b/alpha.zig", false);
}
