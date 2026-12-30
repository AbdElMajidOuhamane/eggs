//! Deterministic fuzzer for WorkerPool routing and state invariants.

const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const worker_pool = @import("worker_pool.zig");
const config = @import("../core/config.zig");

pub const events_smoke: usize = 20_000;
pub const events_default: usize = 200_000;

pub fn main(allocator: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = allocator;
    const total = args.events_max orelse events_default;
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();

    var wp: worker_pool.WorkerPool = .{};
    wp.init();
    var id_buf: [16]u8 = undefined;

    for (0..total) |_| {
        const app_i = rand.uintLessThan(u8, config.MAX_APPS);
        const wcount = 1 + rand.uintLessThan(u8, worker_pool.MAX_POOL_WORKERS);
        const id_len = 1 + rand.uintLessThan(usize, id_buf.len);
        for (id_buf[0..id_len]) |*c| c.* = 'a' + rand.uintLessThan(u8, 26);

        const sel = worker_pool.selectWorker(app_i, id_buf[0..id_len], wcount);
        assert(sel < wcount);
        assert(sel == worker_pool.selectWorker(app_i, id_buf[0..id_len], wcount));

        switch (rand.uintLessThan(u8, 3)) {
            0 => {
                const slot = rand.uintLessThan(u8, worker_pool.MAX_POOL_WORKERS);
                if (wp.states[slot] == .free) {
                    wp.states[slot] = .starting;
                    wp.app_idx[slot] = app_i;
                    wp.worker_slot[slot] = sel;
                    wp.ports[slot] = 19200 + @as(u16, slot);
                }
            },
            1 => wp.invalidateApp(app_i),
            else => {
                const slot = rand.uintLessThan(u8, worker_pool.MAX_POOL_WORKERS);
                if (wp.states[slot] != .free) wp.clearSlot(slot);
            },
        }
        wp.checkInvariants();
    }
}
