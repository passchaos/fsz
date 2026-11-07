//! Explicit degradation for platforms without memory mapping support.

const std = @import("std");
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
    _ = len;
    _ = writable;
    _ = file;
    _ = offset;
    return error.Unsupported;
}

pub fn unmap(memory: []align(page_size) const u8) void {
    _ = memory;
}

pub fn remap(memory: []align(page_size) u8, new_len: usize) ![]align(page_size) u8 {
    _ = memory;
    _ = new_len;
    return error.Unsupported;
}

pub fn sync(memory: []align(page_size) u8) !void {
    _ = memory;
    return error.Unsupported;
}

pub fn syncRange(memory: []align(page_size) u8, offset: usize, len: usize) !void {
    _ = memory;
    _ = offset;
    _ = len;
    return error.Unsupported;
}

pub fn advise(memory: []align(page_size) u8, advice: Advice) !void {
    _ = memory;
    _ = advice;
    return error.Unsupported;
}
