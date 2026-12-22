const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const pool_mod = @import("pool.zig");

// Stateful model-checking fuzzer for `StaticSlotPool(N)`: verifies acquire,
// release, isInUse, activeCount, and init idempotence against an exact model.

pub const events_smoke: usize = 50_000;
pub const events_default: ?usize = null;

const Op = enum { acquire, release, query, reinit };

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = gpa;
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const half = if (args.events_max) |m| @max(1, m / 2) else null;

    try fuzzPool(64, rand, half);
    try fuzzPool(128, rand, if (args.events_max) |m| m -| (m / 2) else null);
}

fn fuzzPool(comptime N: usize, rand: std.Random, events_max: ?usize) !void {
    const enabled = fuzz.swarmTake(rand, 4);
    comptime assert(4 == @typeInfo(Op).@"enum".field_names.len);

    var p: pool_mod.StaticSlotPool(N) = .{};
    p.init();

    var model: [N]bool = @splat(false);
    var model_count: u16 = 0;

    var events: usize = 0;
    while (events_max == null or events < events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        switch (op) {
            .acquire => {
                const res = p.acquire();
                if (model_count == N) {
                    if (res != null) return error.AcquiredWhenFull;
                } else {
                    const idx = res orelse return error.ExpectedSlot;
                    if (idx >= N or model[idx]) return error.DuplicateOrOobSlot;
                    model[idx] = true;
                    model_count += 1;
                }
            },
            .release => {
                const candidate: u16 = @intCast(rand.intRangeLessThan(usize, 0, N));
                if (model[candidate]) {
                    p.release(candidate);
                    model[candidate] = false;
                    model_count -= 1;
                }
            },
            .query => {
                const idx: u16 = @intCast(rand.intRangeLessThan(usize, 0, N));
                if (p.isInUse(idx) != model[idx]) return error.InUseMismatch;
                if (p.activeCount() != model_count) return error.ActiveCountMismatch;
            },
            .reinit => {
                p.init();
                model = @splat(false);
                model_count = 0;
                if (p.activeCount() != 0) return error.ReinitCorruptedPool;
            },
        }
    }

    // Drain remaining active slots and verify clean empty state.
    for (0..N) |i| {
        if (model[i]) {
            p.release(@intCast(i));
            model[i] = false;
            model_count -= 1;
        }
        if (p.isInUse(@intCast(i))) return error.LeakAfterDrain;
    }
    if (p.activeCount() != 0 or model_count != 0) return error.CountAfterDrain;
}
