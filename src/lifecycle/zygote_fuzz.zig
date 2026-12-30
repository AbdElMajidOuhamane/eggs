//! Deterministic fuzzer for ZygotePool slot allocation, readiness transitions,
//! claim, timeout expiry, and app invalidation.

const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const zygote = @import("zygote.zig");
const config = @import("../core/config.zig");

pub const events_smoke: usize = 25_000;
pub const events_default: usize = 200_000;

pub fn main(allocator: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = allocator;
    const total = args.events_max orelse events_default;
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();

    var zp: zygote.ZygotePool = .{};
    zp.init();
    var now_ms: i64 = 1000;

    for (0..total) |_| {
        now_ms += rand.intRangeAtMost(i64, 0, 500);
        const app_i = rand.uintLessThan(u8, config.MAX_APPS);
        switch (rand.uintLessThan(u8, 5)) {
            0 => {
                if (zp.allocateSlot(app_i, 19000, now_ms)) |idx| {
                    assert(zp.states[idx] == .starting);
                }
            },
            1 => {
                const idx = rand.uintLessThan(u16, zygote.MAX_ZYGOTES);
                if (zp.states[idx] == .starting) {
                    zp.states[idx] = .ready;
                }
            },
            2 => {
                _ = zp.claimReady(app_i);
            },
            3 => {
                zp.invalidateApp(app_i);
                assert(zp.countForApp(app_i) == 0);
            },
            else => {
                const idx = rand.uintLessThan(u16, zygote.MAX_ZYGOTES);
                if (zp.states[idx] == .starting and now_ms - zp.started_ms[idx] > config.HATCH_TIMEOUT_MS) {
                    zp.clearSlot(idx);
                }
            },
        }
        zp.checkInvariants();
    }
}
