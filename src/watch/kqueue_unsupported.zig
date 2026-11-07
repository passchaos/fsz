//! Explicit degradation for platforms without kqueue.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const event = @import("event.zig");

pub const supported = false;

pub const Config = struct {
    recursive: bool = true,
    max_queue: usize = 1024,
    coalesce: bool = true,
    rescan_max_entries: usize = 65536,
    watch_files: bool = true,
    extensions: []const []const u8 = &.{},
};

pub const Kqueue = struct {
    pub fn init(
        allocator: Allocator,
        io: Io,
        path_str: []const u8,
        config: Config,
    ) !Kqueue {
        _ = allocator;
        _ = io;
        _ = path_str;
        _ = config;
        return error.Unsupported;
    }

    pub fn deinit(self: *Kqueue) void {
        _ = self;
    }

    pub fn next(self: *Kqueue, timeout_ns: u64) !?event.Event {
        _ = self;
        _ = timeout_ns;
        return error.Unsupported;
    }

    pub fn rescan(self: *Kqueue) !void {
        _ = self;
        return error.Unsupported;
    }
};
