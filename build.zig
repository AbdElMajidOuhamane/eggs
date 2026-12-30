const std = @import("std");
const zon = @import("build.zig.zon");

fn resolveBuildFfPath(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    spec: []const u8,
) []const u8 {
    if (std.mem.eql(u8, spec, "auto")) {
        if (!target.query.isNative()) {
            std.debug.panic(
                "eggs build: -Dembed-ff=auto requires a native target; pass -Dembed-ff=/path/to/ff-<os>-<arch> when cross-compiling",
                .{},
            );
        }
        if (b.findProgram(.{ .names = &.{"ff"} })) |found| return found;
        if (b.graph.environ_map.get("HOME")) |home| {
            const home_ff = b.pathJoin(&.{ home, ".local", "bin", "ff" });
            if (std.Io.Dir.cwd().access(b.graph.io, home_ff, .{ .execute = true })) |_| {
                return home_ff;
            } else |_| {}
        }
        std.debug.panic(
            "eggs build: -Dembed-ff=auto could not find 'ff' on PATH or in ~/.local/bin/ff",
            .{},
        );
    }

    const st = std.Io.Dir.cwd().statFile(b.graph.io, spec, .{}) catch |err| {
        std.debug.panic("eggs build: -Dembed-ff path '{s}' is not readable: {s}", .{ spec, @errorName(err) });
    };
    if (st.kind != .file or st.size == 0) {
        std.debug.panic("eggs build: -Dembed-ff path '{s}' must be a non-empty regular file", .{spec});
    }
    return spec;
}

fn eggsModule(
    b: *std.Build,
    root_src: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    xev_shim: *std.Build.Module,
    eggcfg_mod: *std.Build.Module,
    egg_boot_asset: *std.Build.Module,
    egg_pool_worker_asset: *std.Build.Module,
    embedded_ff_asset: *std.Build.Module,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(root_src),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "xev", .module = xev_shim },
            .{ .name = "eggcfg", .module = eggcfg_mod },
            .{ .name = "egg_boot_js", .module = egg_boot_asset },
            .{ .name = "egg_pool_worker_js", .module = egg_pool_worker_asset },
            .{ .name = "embedded_ff_bin", .module = embedded_ff_asset },
        },
    });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const io_uring = b.option(bool, "io_uring", "Use io_uring backend on Linux (default: true; -Dio_uring=false selects epoll)") orelse true;
    const strip = b.option(bool, "strip", "Strip debug info from the executable (default: true)") orelse true;
    const embed_ff = b.option([]const u8, "embed-ff", "Embed a Fairyfly (ff) binary inside eggs (<path> or 'auto')");

    const eggcfg_opts = b.addOptions();
    eggcfg_opts.addOption(bool, "io_uring", io_uring);
    eggcfg_opts.addOption([]const u8, "version", zon.version);
    eggcfg_opts.addOption(bool, "has_embedded_ff", embed_ff != null);
    const eggcfg_mod = eggcfg_opts.createModule();

    // Shared by exe, fuzzers, and tests so the three roots never drift apart.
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

    const egg_boot_asset = b.createModule(.{
        .root_source_file = b.path("runtime/egg_boot.js"),
    });
    const egg_pool_worker_asset = b.createModule(.{
        .root_source_file = b.path("runtime/egg_pool_worker.js"),
    });
    const embedded_ff_asset = if (embed_ff) |spec| blk: {
        const resolved_ff = resolveBuildFfPath(b, target, spec);
        break :blk b.createModule(.{
            .root_source_file = b.graph.cwdRelativePath(resolved_ff),
        });
    } else blk: {
        const empty_ff_wf = b.addWriteFiles();
        const empty_ff_file = empty_ff_wf.add("empty_ff.bin", "");
        break :blk b.createModule(.{
            .root_source_file = empty_ff_file,
        });
    };

    // ── Executable ──
    const exe = b.addExecutable(.{
        .name = "eggs",
        .root_module = eggsModule(b, "src/main.zig", target, optimize, xev_shim, eggcfg_mod, egg_boot_asset, egg_pool_worker_asset, embedded_ff_asset),
    });
    exe.root_module.strip = strip;
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the eggs daemon");
    run_step.dependOn(&run_cmd.step);

    // ── Fuzzers: deterministic, seed-driven parser & state-machine fuzzers (src/fuzz_tests.zig).
    // Run: zig build fuzz -- <target|smoke> [seed] [--events-max=N]
    const fuzz_exe = b.addExecutable(.{
        .name = "fuzz",
        .root_module = eggsModule(b, "src/fuzz_tests.zig", target, optimize, xev_shim, eggcfg_mod, egg_boot_asset, egg_pool_worker_asset, embedded_ff_asset),
    });
    fuzz_exe.stack_size = 4 * 1024 * 1024;
    fuzz_exe.root_module.omit_frame_pointer = false;
    fuzz_exe.root_module.strip = false;

    const install_fuzz = b.addInstallArtifact(fuzz_exe, .{});
    const fuzz_build_step = b.step("fuzz:build", "Build fuzzers (no run)");
    fuzz_build_step.dependOn(&install_fuzz.step);

    const fuzz_run = b.addRunArtifact(fuzz_exe);
    fuzz_run.addPassthruArgs();
    const fuzz_step = b.step("fuzz", "Run fuzzers (see src/fuzz_tests.zig)");
    fuzz_step.dependOn(&fuzz_run.step);

    // ── Unit tests & kcov binary ──
    const unit_tests = b.addTest(.{
        .root_module = eggsModule(b, "src/unit_tests.zig", target, optimize, xev_shim, eggcfg_mod, egg_boot_asset, egg_pool_worker_asset, embedded_ff_asset),
    });
    unit_tests.root_module.strip = false;
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);

    const install_tests = b.addInstallArtifact(unit_tests, .{ .dest_sub_path = "eggs-test" });
    const test_build_step = b.step("test:build", "Build the test binary (no run, for kcov)");
    test_build_step.dependOn(&install_tests.step);

    // ── Native micro-benchmark binary (src/bench_native.zig) ──
    const bench_exe = b.addExecutable(.{
        .name = "eggs-bench",
        .root_module = eggsModule(b, "src/bench_native.zig", target, optimize, xev_shim, eggcfg_mod, egg_boot_asset, egg_pool_worker_asset, embedded_ff_asset),
    });
    const install_bench = b.addInstallArtifact(bench_exe, .{});
    const bench_build_step = b.step("bench:build", "Build native benchmark binary");
    bench_build_step.dependOn(&install_bench.step);

    const bench_run = b.addRunArtifact(bench_exe);
    const bench_step = b.step("bench", "Run native benchmarks");
    bench_step.dependOn(&bench_run.step);
}
