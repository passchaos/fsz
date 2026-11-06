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
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Filter for test names");

    const fsz = b.addModule("fsz", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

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
            }),
            .filters = if (test_filter) |f| &.{f} else &.{},
        });
        const run_mod_test = b.addRunArtifact(mod_test);
        run_mod_test.has_side_effects = true;
        const step = b.step("test-" ++ name, "Run " ++ name ++ " tests");
        step.dependOn(&run_mod_test.step);
    }

    const integration_module = b.createModule(.{
        .root_source_file = b.path("test/integration.zig"),
        .target = target,
        .optimize = optimize,
    });
    integration_module.addImport("fsz", fsz);
    const integration_tests = b.addTest(.{
        .name = "fsz-integration-tests",
        .root_module = integration_module,
        .filters = if (test_filter) |f| &.{f} else &.{},
    });
    const run_integration_tests = b.addRunArtifact(integration_tests);
    run_integration_tests.has_side_effects = true;
    const integration_step = b.step("test-integration", "Run package integration tests");
    integration_step.dependOn(&run_integration_tests.step);
    test_step.dependOn(&run_integration_tests.step);
}
