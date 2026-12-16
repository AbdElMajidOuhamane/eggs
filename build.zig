const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const io_uring = b.option(bool, "io_uring", "Use io_uring backend on Linux (default: true; -Dio_uring=false selects epoll)") orelse true;

    const eggcfg_opts = b.addOptions();
    eggcfg_opts.addOption(bool, "io_uring", io_uring);
    const eggcfg_mod = eggcfg_opts.createModule();

    const xev_shim = b.addModule("xev-shim", .{
        .root_source_file = b.path("src/core/xev.zig"),
        .imports = &.{
            .{
                .name = "xev-inner",
                .module = b.dependency("libxev", .{}).module("xev"),
            },
            .{ .name = "eggcfg", .module = eggcfg_mod },
        },
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "xev", .module = xev_shim },
            .{ .name = "eggcfg", .module = eggcfg_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "eggs",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the eggs daemon");
    run_step.dependOn(&run_cmd.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/unit_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "xev", .module = xev_shim },
            .{ .name = "eggcfg", .module = eggcfg_mod },
        },
    });

    const unit_tests = b.addTest(.{ .root_module = test_mod });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);
}
