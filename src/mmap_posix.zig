//! POSIX memory-mapping primitives used by `mmap.zig`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const page_size = std.heap.page_size_min;

pub const Advice = enum {
    normal,
    random,
    sequential,
    will_need,
    dont_need,
    dont_fork,
    do_fork,
    mergeable,
    unmergeable,
    hugepage,
    no_hugepage,
    dont_dump,
    do_dump,
    wipe_on_fork,
    keep_on_fork,
    cold,
    pageout,
};

pub fn mapMemory(
    len: usize,
    writable: bool,
    file: Io.File,
    offset: u64,
) ![]align(page_size) u8 {
    return std.posix.mmap(
        null,
        len,
        .{ .READ = true, .WRITE = writable },
        .{ .TYPE = .SHARED },
        file.handle,
        offset,
    );
}

pub fn unmap(memory: []align(page_size) const u8) void {
    std.posix.munmap(memory);
}

/// Resizes an existing mapping in place when the platform supports it.
/// Linux uses `mremap`; other POSIX targets fall back to unmap + mmap in the
/// caller. The file length must already be adjusted for the requested size.
pub fn remap(memory: []align(page_size) u8, new_len: usize) ![]align(page_size) u8 {
    if (comptime builtin.os.tag != .linux) {
        return error.Unsupported;
    } else {
        return std.posix.mremap(
            memory.ptr,
            memory.len,
            new_len,
            .{ .MAYMOVE = true },
            null,
        );
    }
}

pub fn sync(memory: []align(page_size) u8) !void {
    try std.posix.msync(memory, std.posix.MSF.SYNC);
}

pub fn syncRange(memory: []align(page_size) u8, offset: usize, len: usize) !void {
    if (offset >= memory.len or len == 0) return;
    if (offset % std.heap.pageSize() != 0) return error.UnalignedOffset;
    const end = @min(offset + len, memory.len);
    const ptr: [*]align(page_size) u8 = @alignCast(memory.ptr + offset);
    try std.posix.msync(ptr[0 .. end - offset], std.posix.MSF.SYNC);
}

pub fn advise(memory: []align(page_size) u8, advice: Advice) !void {
    const value = adviceValue(advice) orelse return error.Unsupported;
    try std.posix.madvise(memory.ptr, memory.len, value);
}

fn adviceValue(advice: Advice) ?u32 {
    const has_madvise = switch (builtin.os.tag) {
        .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly, .illumos => true,
        else => false,
    };
    if (comptime !has_madvise) return null;

    switch (advice) {
        .normal => return std.posix.MADV.NORMAL,
        .random => return std.posix.MADV.RANDOM,
        .sequential => return std.posix.MADV.SEQUENTIAL,
        .will_need => return std.posix.MADV.WILLNEED,
        .dont_need => return std.posix.MADV.DONTNEED,
        else => {},
    }

    if (comptime builtin.os.tag == .linux) {
        return switch (advice) {
            .dont_fork => std.posix.MADV.DONTFORK,
            .do_fork => std.posix.MADV.DOFORK,
            .mergeable => std.posix.MADV.MERGEABLE,
            .unmergeable => std.posix.MADV.UNMERGEABLE,
            .hugepage => std.posix.MADV.HUGEPAGE,
            .no_hugepage => std.posix.MADV.NOHUGEPAGE,
            .dont_dump => std.posix.MADV.DONTDUMP,
            .do_dump => std.posix.MADV.DODUMP,
            .wipe_on_fork => std.posix.MADV.WIPEONFORK,
            .keep_on_fork => std.posix.MADV.KEEPONFORK,
            .cold => std.posix.MADV.COLD,
            .pageout => std.posix.MADV.PAGEOUT,
            else => null,
        };
    }
    return null;
}
