const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const config = @import("../core/config.zig");
const alarm = @import("alarm.zig");

// Stateful model-checking fuzzer for `AlarmTable`: set/upsert, cancel, and
// popDue checked against a parallel reference table.

pub const events_smoke: usize = 30_000;
pub const events_default: ?usize = null;

const Op = enum { set_alarm, cancel_alarm, pop_due };

const ModelEntry = struct {
    active: bool = false,
    app_idx: u8 = 0,
    id_buf: [config.MAX_EGG_ID_LEN]u8 = undefined,
    id_len: u8 = 0,
    fire_at_ms: i64 = 0,
};

const key_ids = [_][]const u8{
    "alpha",
    "beta",
    "room-1",
    "tenant_a",
    "worker-99",
    "a",
    "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
};

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = gpa;
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 3);
    comptime assert(3 == @typeInfo(Op).@"enum".field_names.len);

    var table: alarm.AlarmTable = undefined;
    table.init();

    var model: [config.MAX_ALARMS]ModelEntry = @splat(.{});
    var model_count: u16 = 0;
    var model_fired: u64 = 0;
    var gen_buf: [config.MAX_EGG_ID_LEN]u8 = undefined;

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        const app_i: u8 = @intCast(rand.intRangeLessThan(usize, 0, config.MAX_APPS));
        const id = pickEggId(rand, &gen_buf);

        switch (op) {
            .set_alarm => {
                const fire_at: i64 = rand.intRangeAtMost(i64, -1000, 10_000);
                var existing: ?usize = null;
                var free_slot: ?usize = null;
                for (0..config.MAX_ALARMS) |i| {
                    if (!model[i].active) {
                        if (free_slot == null) free_slot = i;
                        continue;
                    }
                    if (model[i].app_idx == app_i and model[i].id_len == id.len and
                        std.mem.eql(u8, model[i].id_buf[0..id.len], id))
                    {
                        existing = i;
                        break;
                    }
                }

                if (table.set(app_i, id, fire_at)) {
                    if (existing) |ei| {
                        model[ei].fire_at_ms = fire_at;
                    } else {
                        const slot = free_slot orelse return error.ModelMissedFull;
                        model[slot].active = true;
                        model[slot].app_idx = app_i;
                        @memcpy(model[slot].id_buf[0..id.len], id);
                        model[slot].id_len = @intCast(id.len);
                        model[slot].fire_at_ms = fire_at;
                        model_count += 1;
                    }
                } else |err| switch (err) {
                    error.AlarmTableFull => {
                        if (existing != null or free_slot != null) return error.SpuriousAlarmTableFull;
                    },
                }
            },
            .cancel_alarm => {
                const got = table.cancel(app_i, id);
                var want = false;
                for (0..config.MAX_ALARMS) |i| {
                    if (!model[i].active) continue;
                    if (model[i].app_idx == app_i and model[i].id_len == id.len and
                        std.mem.eql(u8, model[i].id_buf[0..id.len], id))
                    {
                        model[i].active = false;
                        model[i].id_len = 0;
                        model_count -= 1;
                        want = true;
                        break;
                    }
                }
                if (got != want) return error.CancelMismatch;
            },
            .pop_due => {
                const now_wall: i64 = rand.intRangeAtMost(i64, -1000, 10_000);
                var out_app: u8 = 0;
                var out_id: [config.MAX_EGG_ID_LEN]u8 = undefined;
                if (table.popDue(now_wall, &out_app, &out_id)) |popped_id| {
                    var matched: ?usize = null;
                    for (0..config.MAX_ALARMS) |i| {
                        if (!model[i].active) continue;
                        if (model[i].app_idx == out_app and model[i].id_len == popped_id.len and
                            std.mem.eql(u8, model[i].id_buf[0..popped_id.len], popped_id))
                        {
                            matched = i;
                            break;
                        }
                    }
                    const mi = matched orelse return error.PoppedUnknownAlarm;
                    if (model[mi].fire_at_ms > now_wall) return error.PoppedFutureAlarm;
                    model[mi].active = false;
                    model[mi].id_len = 0;
                    model_count -= 1;
                    model_fired += 1;
                } else {
                    for (0..config.MAX_ALARMS) |i| {
                        if (model[i].active and model[i].fire_at_ms <= now_wall) {
                            return error.MissedDueAlarm;
                        }
                    }
                }
            },
        }

        if (table.active_count != model_count) return error.ActiveCountMismatch;
        if (table.fired_total != model_fired) return error.FiredTotalMismatch;
    }
}

fn pickEggId(rand: std.Random, buf: *[config.MAX_EGG_ID_LEN]u8) []const u8 {
    if (rand.boolean()) return fuzz.pick(rand, []const u8, &key_ids);
    const n = rand.intRangeAtMost(usize, 1, 16);
    const alpha = "abc012-_";
    for (0..n) |i| {
        buf[i] = alpha[rand.intRangeLessThan(usize, 0, alpha.len)];
    }
    return buf[0..n];
}
