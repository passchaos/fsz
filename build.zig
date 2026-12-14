const std = @import("std");

const module_names = [_][]const u8{
    "atomic",
    "temp",
    "path",
    "glob",
    "walk",
    "durable",
    "mmap",
    "lock",
    "watch",
    "copy",
    "identity",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Filter for test names");

    // Consumers that only need metadata identity do not need watcher frameworks.
    const identity = b.addModule("identity", .{
        .root_source_file = b.path("src/identity.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = platformLibC(target),
    });

    const fsz = b.addModule("fsz", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = platformLibC(target),
    });
    fsz.addImport("fsz_identity", identity);

    const lib = b.addLibrary(.{
        .name = "fsz",
        .root_module = fsz,
        .linkage = .static,
    });
    b.installArtifact(lib);

    const unit_tests = b.addTest(.{
        .name = "fsz-tests",
        .root_module = fsz,
        .filters = if (test_filter) |f| &.{f} else &.{},
    });
    linkMacFrameworks(unit_tests, target);
    const run_unit_tests = b.addRunArtifact(unit_tests);
    run_unit_tests.has_side_effects = true;

    const test_step = b.step("test", "Run unit and integration tests");
    test_step.dependOn(&run_unit_tests.step);

    // Focused per-module steps: `zig build test-path`, `zig build test-watch`, ...
    inline for (module_names) |name| {
        const mod_test = b.addTest(.{
            .name = "fsz-test-" ++ name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/" ++ name ++ ".zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = platformLibC(target),
            }),
            .filters = if (test_filter) |f| &.{f} else &.{},
        });
        linkMacFrameworks(mod_test, target);
        const run_mod_test = b.addRunArtifact(mod_test);
        run_mod_test.has_side_effects = true;
        const step = b.step("test-" ++ name, "Run " ++ name ++ " tests");
        step.dependOn(&run_mod_test.step);
        if (comptime std.mem.eql(u8, name, "identity")) test_step.dependOn(&run_mod_test.step);
    }

    // Benchmarks are always built in ReleaseFast so the numbers reflect the
    // optimized library rather than Debug safety checks.
    const bench_fsz = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = platformLibC(target),
    });
    bench_fsz.addImport("fsz_identity", b.createModule(.{
        .root_source_file = b.path("src/identity.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = platformLibC(target),
    }));
    const bench_module = b.createModule(.{
        .root_source_file = b.path("bench/bench.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = platformLibC(target),
    });
    bench_module.addImport("fsz", bench_fsz);
    const bench_tests = b.addTest(.{
        .name = "fsz-bench",
        .root_module = bench_module,
    });
    linkMacFrameworks(bench_tests, target);
    const run_bench = b.addRunArtifact(bench_tests);
    run_bench.has_side_effects = true;
    const bench_step = b.step("bench", "Run ReleaseFast microbenchmarks");
    bench_step.dependOn(&run_bench.step);

    const integration_module = b.createModule(.{
        .root_source_file = b.path("test/integration.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = platformLibC(target),
    });
    integration_module.addImport("fsz", fsz);
    const integration_tests = b.addTest(.{
        .name = "fsz-integration-tests",
        .root_module = integration_module,
        .filters = if (test_filter) |f| &.{f} else &.{},
    });
    linkMacFrameworks(integration_tests, target);
    const run_integration_tests = b.addRunArtifact(integration_tests);
    run_integration_tests.has_side_effects = true;
    const integration_step = b.step("test-integration", "Run package integration tests");
    integration_step.dependOn(&run_integration_tests.step);
    test_step.dependOn(&run_integration_tests.step);

    // Compile-only cross checks. `emit_object` performs semantic analysis and
    // code generation for the target without linking or executing anything,
    // matching the intent of `zig test ... -fno-emit-bin`.
    const check_cross = b.step(
        "check-cross",
        "Compile library and integration tests for cross targets without running",
    );
    const cross_triples = [_][]const u8{
        "aarch64-macos",
        "x86_64-windows-gnu",
        "x86_64-linux-gnu",
        "aarch64-linux-gnu",
        "riscv64-linux-gnu",
    };
    inline for (cross_triples) |triple| {
        const query = std.Target.Query.parse(.{ .arch_os_abi = triple }) catch @panic("invalid cross target");
        const cross_target = b.resolveTargetQuery(query);

        const cross_fsz = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = cross_target,
            .optimize = optimize,
            .link_libc = platformLibC(cross_target),
        });
        const cross_identity = b.createModule(.{
            .root_source_file = b.path("src/identity.zig"),
            .target = cross_target,
            .optimize = optimize,
            .link_libc = platformLibC(cross_target),
        });
        cross_fsz.addImport("fsz_identity", cross_identity);
        const cross_identity_tests = b.addTest(.{
            .name = "fsz-cross-identity-" ++ triple,
            .root_module = cross_identity,
            .emit_object = true,
        });
        check_cross.dependOn(&cross_identity_tests.step);
        const cross_lib = b.addLibrary(.{
            .name = "fsz-cross-" ++ triple,
            .root_module = cross_fsz,
            .linkage = .static,
        });
        check_cross.dependOn(&cross_lib.step);

        const cross_unit_tests = b.addTest(.{
            .name = "fsz-cross-unit-" ++ triple,
            .root_module = cross_fsz,
            .emit_object = true,
        });
        check_cross.dependOn(&cross_unit_tests.step);

        const cross_integration = b.createModule(.{
            .root_source_file = b.path("test/integration.zig"),
            .target = cross_target,
            .optimize = optimize,
            .link_libc = platformLibC(cross_target),
        });
        cross_integration.addImport("fsz", cross_fsz);
        const cross_integration_tests = b.addTest(.{
            .name = "fsz-cross-integration-" ++ triple,
            .root_module = cross_integration,
            .emit_object = true,
        });
        check_cross.dependOn(&cross_integration_tests.step);
    }
}

/// std.Io handles and the POSIX identity backend use the platform C interfaces.
/// Keep the normal default on targets that do not require these interfaces.
fn platformLibC(target: std.Build.ResolvedTarget) ?bool {
    return switch (target.result.os.tag) {
        .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
        else => null,
    };
}

/// The macOS FSEvents watcher backend links the CoreServices run-loop API.
fn linkMacFrameworks(compile: *std.Build.Step.Compile, target: std.Build.ResolvedTarget) void {
    if (target.result.os.tag == .macos) {
        compile.root_module.linkFramework("CoreServices", .{});
        compile.root_module.linkFramework("CoreFoundation", .{});
    }
}
