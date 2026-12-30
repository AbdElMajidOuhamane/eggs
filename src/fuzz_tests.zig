const std = @import("std");
const counting = @import("core/counting_allocator.zig");
const fuzz = @import("testing/fuzz.zig");

// ── Deterministic parser & state-machine fuzzers ──
// Each target exposes `main(gpa, FuzzArgs)` plus `events_smoke` (fast CI cap)
// and `events_default` (null = unbounded, for long runs).
// Usage: zig build fuzz -- <target|smoke> [seed] [--events-max=N]
// Always run in ReleaseSafe so OOB/overflow checks fire.

const Fuzzers = .{
    .http = @import("net/http_fuzz.zig"),
    .ws_sse = @import("net/ws_sse_fuzz.zig"),
    .migration = @import("net/migration_fuzz.zig"),
    .config = @import("core/config_fuzz.zig"),
    .pool = @import("core/pool_fuzz.zig"),
    .alarm = @import("lifecycle/alarm_fuzz.zig"),
    .egg_table = @import("lifecycle/egg_table_fuzz.zig"),
    .zygote = @import("lifecycle/zygote_fuzz.zig"),
    .worker_pool = @import("lifecycle/worker_pool_fuzz.zig"),
    .s3 = @import("storage/s3_fuzz.zig"),
    .wal = @import("storage/wal_fuzz.zig"),
    // Canary intentionally fails to verify fuzzer error propagation.
    .canary = {},
    // Run all targets as a quick smoke test.
    .smoke = {},
};

const FuzzersEnum = std.meta.FieldEnum(@TypeOf(Fuzzers));

pub fn main(init: std.process.Init) !void {
    fuzz.limitRam();

    var gpa_state = std.heap.DebugAllocator(.{}).init;
    defer {
        if (gpa_state.deinit() == .leak) {
            std.debug.print("fuzz: allocator leak detected\n", .{});
            std.process.exit(1);
        }
    }
    const gpa = gpa_state.allocator();

    var it = init.minimal.args.iterate();
    _ = it.next(); // exe path
    const name = it.next() orelse return usage();
    if (std.mem.eql(u8, name, "smoke")) return mainSmoke(gpa);

    const target = std.meta.stringToEnum(FuzzersEnum, name) orelse return usage();
    if (target == .smoke) return mainSmoke(gpa);

    var seed: ?u64 = null;
    var events_max: ?usize = null;
    while (it.next()) |a| {
        if (std.mem.startsWith(u8, a, "--events-max=")) {
            events_max = std.fmt.parseInt(usize, a["--events-max=".len..], 10) catch
                return usage();
        } else if (seed == null) {
            seed = fuzz.parseSeed(a) catch return usage();
        } else return usage();
    }
    try mainSingle(gpa, target, seed orelse 123, events_max);
}

fn mainSmoke(gpa: std.mem.Allocator) !void {
    inline for (comptime std.meta.tags(FuzzersEnum).*) |f| {
        switch (f) {
            .smoke, .canary => continue,
            inline else => |t| try mainSingle(gpa, t, 123, @field(Fuzzers, @tagName(t)).events_smoke),
        }
    }
    std.debug.print("fuzz smoke ok\n", .{});
}

fn mainSingle(gpa: std.mem.Allocator, target: FuzzersEnum, seed: u64, events_max: ?usize) !void {
    std.debug.print("fuzz target={s} seed={d} events_max={?d}\n", .{ @tagName(target), seed, events_max });
    var ca: counting.CountingAllocator = .{ .base = gpa };
    switch (target) {
        .smoke => unreachable,
        .canary => return error.CanaryFailed,
        inline else => |f| try @field(Fuzzers, @tagName(f)).main(ca.allocator(), .{
            .seed = seed,
            .events_max = events_max orelse @field(Fuzzers, @tagName(f)).events_default,
        }),
    }
    if (!ca.balanced()) {
        std.debug.print(
            "fuzz: unbalanced allocations target={s} allocs={d} frees={d} bytes_alloc={d} bytes_freed={d}\n",
            .{ @tagName(target), ca.alloc_count, ca.free_count, ca.bytes_allocated, ca.bytes_freed },
        );
        return error.AllocatorLeak;
    }
    std.debug.print("fuzz done target={s} seed={d}\n", .{ @tagName(target), seed });
}

fn usage() noreturn {
    std.debug.print("usage: fuzz <target|smoke> [seed] [--events-max=N]\n", .{});
    std.debug.print("targets:", .{});
    inline for (comptime std.meta.tags(FuzzersEnum).*) |f| {
        std.debug.print(" {s}", .{@tagName(f)});
    }
    std.debug.print("\n", .{});
    std.process.exit(2);
}
