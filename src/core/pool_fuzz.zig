const std = @import("std");
const assert = std.debug.assert;
const xev = @import("xev");
const fuzz = @import("../testing/fuzz.zig");
const pool_mod = @import("pool.zig");
const upstream_pool = @import("../net/upstream_pool.zig");

// Stateful model-checking fuzzer for `StaticSlotPool(N)` and `PeerPool`:
// verifies acquire, release, sweepExpired, closeAll, and invariants against exact models.

pub const events_smoke: usize = 50_000;
pub const events_default: ?usize = null;

const Op = enum { acquire, release, query, reinit };

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = gpa;
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const third = if (args.events_max) |m| @max(1, m / 3) else null;
    const rem = if (args.events_max) |m| m -| (third.? * 2) else null;

    try fuzzPool(64, rand, third);
    try fuzzPool(128, rand, third);
    try fuzzPeerPool(rand, rem);
}

const PeerOp = enum { acquire, release, sweep, close_all };

fn fuzzPeerPool(rand: std.Random, events_max: ?usize) !void {
    const enabled = fuzz.swarmTake(rand, 4);
    comptime assert(4 == @typeInfo(PeerOp).@"enum".field_names.len);

    const peers = [_]std.Io.net.IpAddress{
        try std.Io.net.IpAddress.parse("10.0.0.1", 8787),
        try std.Io.net.IpAddress.parse("10.0.0.2", 8787),
        try std.Io.net.IpAddress.parse("10.0.0.1", 8788),
        try std.Io.net.IpAddress.parse("::1", 8787),
    };

    var pp: upstream_pool.PeerPool = .{};
    pp.init();

    var model_counts: [peers.len]u16 = @splat(0);
    var total_count: u16 = 0;
    var model_hits: u64 = 0;
    var model_misses: u64 = 0;
    var now_ms: i64 = 1000;

    var events: usize = 0;
    while (events_max == null or events < events_max.?) : (events += 1) {
        now_ms += rand.intRangeAtMost(i64, 0, 50);
        const op = fuzz.randomEnum(rand, PeerOp);
        if (!enabled[@backingInt(op)]) continue;

        switch (op) {
            .acquire => {
                const pi = rand.intRangeLessThan(usize, 0, peers.len);
                const got = pp.acquire(peers[pi]);
                if (model_counts[pi] == 0) {
                    if (got != null) return error.PeerAcquireExpectedNull;
                    model_misses += 1;
                } else {
                    if (got == null) return error.PeerAcquireExpectedHit;
                    model_counts[pi] -= 1;
                    total_count -= 1;
                    model_hits += 1;
                }
            },
            .release => {
                const pi = rand.intRangeLessThan(usize, 0, peers.len);
                pp.release(peers[pi], xev.TCP.initFd(-1), now_ms);
                if (total_count < upstream_pool.MAX_POOL_SOCKETS) {
                    model_counts[pi] += 1;
                    total_count += 1;
                }
            },
            .sweep => {
                pp.sweepExpired(now_ms, 500);
                var live: [peers.len]u16 = @splat(0);
                var sum: u16 = 0;
                for (0..upstream_pool.MAX_POOL_SOCKETS) |i| {
                    if (!pp.in_use[i]) continue;
                    for (peers, 0..) |pa, pi| {
                        if (upstream_pool.ipAddrEql(pp.addrs[i], pa)) {
                            live[pi] += 1;
                            sum += 1;
                            break;
                        }
                    }
                }
                model_counts = live;
                total_count = sum;
            },
            .close_all => {
                pp.closeAll();
                model_counts = @splat(0);
                total_count = 0;
            },
        }
        if (pp.count != total_count) return error.PeerCountMismatch;
        if (pp.hits_total != model_hits) return error.PeerHitsMismatch;
        if (pp.misses_total != model_misses) return error.PeerMissesMismatch;
    }

    pp.closeAll();
    if (pp.count != 0) return error.PeerLeakAfterCloseAll;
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
