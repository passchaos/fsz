//! ReleaseFast microbenchmarks for fsz hot paths.
//!
//! Run with `zig build bench`. The build step forces ReleaseFast so the
//! numbers are not dominated by Debug safety checks.

const std = @import("std");
const fsz = @import("fsz");
const testing = std.testing;
const Io = std.Io;

fn nsPerOp(total_ns: u64, iterations: usize) u64 {
    return @divTrunc(total_ns, @as(u64, @intCast(iterations)));
}

fn nowNs(io: Io) i96 {
    return Io.Timestamp.now(io, .awake).nanoseconds;
}

fn buildTree(dir: Io.Dir, io: Io) !void {
    try dir.createDirPath(io, "bench-src/sub");
    for (0..16) |i| {
        var buf: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "bench-src/f{d}.txt", .{i});
        try dir.writeFile(io, .{ .sub_path = path, .data = "benchmark-payload" });
    }
    for (0..4) |i| {
        var buf: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "bench-src/sub/n{d}.zig", .{i});
        try dir.writeFile(io, .{ .sub_path = path, .data = "const x = 1;\n" });
    }
}

test "microbenchmarks" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const a = testing.allocator;
    try buildTree(tmp.dir, io);

    {
        const iterations: usize = 200_000;
        const start = nowNs(io);
        for (0..iterations) |_| {
            const normalized = try fsz.path.normalize(a, "a/b/../c/./d/e.txt");
            defer a.free(normalized);
            std.mem.doNotOptimizeAway(normalized.len);
        }
        const total: u64 = @intCast(nowNs(io) - start);
        std.debug.print("path.normalize: {d} ns/op\n", .{nsPerOp(total, iterations)});
    }

    {
        const iterations: usize = 1_000_000;
        const start = nowNs(io);
        var hits: usize = 0;
        for (0..iterations) |_| {
            if (fsz.glob.matches("bench-src/**/*.zig", "bench-src/sub/n0.zig")) hits += 1;
        }
        std.mem.doNotOptimizeAway(hits);
        const total: u64 = @intCast(nowNs(io) - start);
        std.debug.print("glob.matches: {d} ns/op\n", .{nsPerOp(total, iterations)});
    }

    {
        const iterations: usize = 200;
        const start = nowNs(io);
        for (0..iterations) |_| {
            const entries = try fsz.walk.collect(a, tmp.dir, io, .{});
            defer fsz.walk.free(a, entries);
            std.mem.doNotOptimizeAway(entries.len);
        }
        const total: u64 = @intCast(nowNs(io) - start);
        std.debug.print("walk.collect (20 entries): {d} ns/op\n", .{nsPerOp(total, iterations)});
    }

    {
        const iterations: usize = 2_000;
        const start = nowNs(io);
        for (0..iterations) |_| {
            try fsz.atomic.writeFile(tmp.dir, io, "bench-atomic.txt", "payload", .{
                .sync_data = false,
            });
        }
        const total: u64 = @intCast(nowNs(io) - start);
        std.debug.print("atomic.writeFile: {d} ns/op\n", .{nsPerOp(total, iterations)});
    }

    {
        const iterations: usize = 200;
        const start = nowNs(io);
        for (0..iterations) |_| {
            const stats = try fsz.copy.copyTree(
                a,
                io,
                tmp.dir,
                "bench-src",
                tmp.dir,
                "bench-dst",
                .{ .overwrite = true },
            );
            std.mem.doNotOptimizeAway(stats.files);
        }
        const total: u64 = @intCast(nowNs(io) - start);
        std.debug.print("copy.copyTree (20 files): {d} ns/op\n", .{nsPerOp(total, iterations)});
    }
}
