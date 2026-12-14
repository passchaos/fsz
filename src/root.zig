//! fsz: shared filesystem and OS primitives for Project-Z.
//!
//! All APIs take an explicit `std.Io` and use only the Zig standard library.

pub const atomic = @import("atomic.zig");
pub const temp = @import("temp.zig");
pub const path = @import("path.zig");
pub const glob = @import("glob.zig");
pub const walk = @import("walk.zig");
pub const durable = @import("durable.zig");
pub const mmap = @import("mmap.zig");
pub const lock = @import("lock.zig");
pub const watch = @import("watch.zig");
pub const copy = @import("copy.zig");
pub const identity = @import("fsz_identity");

test {
    @import("std").testing.refAllDecls(@This());
}
