const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const config = @import("../core/config.zig");
const egg_table = @import("egg_table.zig");

// Stateful model-checking fuzzer for `EggTable`: allocateSlot, findByKey,
// markWarm, beginHibernate, clearSlot, and pool ownership invariants.

pub const events_smoke: usize = 30_000;
pub const events_default: ?usize = null;

const Op = enum { allocate, warm, inc_inflight, dec_inflight, begin_hibernate, clear, lookup };

const ModelSlot = struct {
    state: egg_table.EggState = .free,
    app_idx: u8 = 0,
    port: u16 = 0,
    in_flight: u16 = 0,
    id_buf: [config.MAX_EGG_ID_LEN]u8 = undefined,
    id_len: u8 = 0,
};

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = gpa;
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 7);
    comptime assert(7 == @typeInfo(Op).@"enum".field_names.len);

    var table: egg_table.EggTable = undefined;
    table.init();

    var model: [config.MAX_EGGS]ModelSlot = @splat(.{});
    var model_active: u16 = 0;
    const base_port: u16 = 19000;
    var id_buf: [config.MAX_EGG_ID_LEN]u8 = undefined;

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        const now_ms: i64 = @intCast(events + 1);
        switch (op) {
            .allocate => {
                const app_i: u8 = @intCast(rand.intRangeLessThan(usize, 0, config.MAX_APPS));
                const n = rand.intRangeAtMost(usize, 1, 8);
                const alpha = "ab01_-";
                for (0..n) |i| id_buf[i] = alpha[rand.intRangeLessThan(usize, 0, alpha.len)];
                const id = id_buf[0..n];

                const existing = findModel(&model, app_i, id);
                if (existing != null) {
                    if (table.findByKey(app_i, id) != existing) return error.FindByKeyMismatch;
                    continue;
                }
                if (table.allocateSlot(app_i, id, base_port, now_ms)) |idx| {
                    if (model_active == config.MAX_EGGS) return error.AllocatedWhenFull;
                    if (model[idx].state != .free) return error.ReusedActiveSlot;
                    model[idx].state = .hatching;
                    model[idx].app_idx = app_i;
                    model[idx].port = base_port + idx;
                    model[idx].in_flight = 0;
                    @memcpy(model[idx].id_buf[0..id.len], id);
                    model[idx].id_len = @intCast(id.len);
                    model_active += 1;
                } else {
                    if (model_active < config.MAX_EGGS) return error.SpuriousAllocFail;
                }
            },
            .warm => {
                const idx: u16 = @intCast(rand.intRangeLessThan(usize, 0, config.MAX_EGGS));
                if (model[idx].state == .hatching) {
                    table.markWarm(idx, now_ms);
                    model[idx].state = .warm;
                }
            },
            .inc_inflight => {
                const idx: u16 = @intCast(rand.intRangeLessThan(usize, 0, config.MAX_EGGS));
                if (model[idx].state == .warm and model[idx].in_flight < 1000) {
                    table.in_flight[idx] += 1;
                    model[idx].in_flight += 1;
                }
            },
            .dec_inflight => {
                const idx: u16 = @intCast(rand.intRangeLessThan(usize, 0, config.MAX_EGGS));
                if (model[idx].in_flight > 0) {
                    table.in_flight[idx] -= 1;
                    model[idx].in_flight -= 1;
                }
            },
            .begin_hibernate => {
                const idx: u16 = @intCast(rand.intRangeLessThan(usize, 0, config.MAX_EGGS));
                if (model[idx].state == .warm and model[idx].in_flight == 0) {
                    table.beginHibernate(idx, now_ms);
                    model[idx].state = .hibernating;
                }
            },
            .clear => {
                const idx: u16 = @intCast(rand.intRangeLessThan(usize, 0, config.MAX_EGGS));
                if (model[idx].state != .free) {
                    table.clearSlot(idx);
                    model[idx] = .{};
                    model_active -= 1;
                }
            },
            .lookup => {
                const idx: u16 = @intCast(rand.intRangeLessThan(usize, 0, config.MAX_EGGS));
                if (table.states[idx] != model[idx].state) return error.StateMismatch;
                if (model[idx].state != .free) {
                    const id = model[idx].id_buf[0..model[idx].id_len];
                    if (table.findByKey(model[idx].app_idx, id) != idx) return error.LookupMismatch;
                    if (!std.mem.eql(u8, table.getId(idx), id)) return error.IdMismatch;
                    if (table.ports[idx] != model[idx].port) return error.PortMismatch;
                }
            },
        }

        if (table.pool.activeCount() != model_active) return error.PoolCountMismatch;
    }
}

fn findModel(model: *const [config.MAX_EGGS]ModelSlot, app_i: u8, id: []const u8) ?u16 {
    for (0..config.MAX_EGGS) |i| {
        if (model[i].state == .free) continue;
        if (model[i].app_idx == app_i and model[i].id_len == id.len and
            std.mem.eql(u8, model[i].id_buf[0..id.len], id))
        {
            return @intCast(i);
        }
    }
    return null;
}
