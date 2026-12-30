//! Deterministic fuzzer for MigrationTable, query/region-hint parsing, and remote alarm JSON.

const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const migration = @import("migration.zig");
const config = @import("../core/config.zig");

pub const events_smoke: usize = 20_000;
pub const events_default: usize = 200_000;

pub fn main(allocator: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = allocator;
    const total = args.events_max orelse events_default;
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();

    var mt: migration.MigrationTable = .{};
    mt.init();
    var buf: [256]u8 = undefined;

    for (0..total) |_| {
        switch (rand.uintLessThan(u8, 4)) {
            0 => {
                if (mt.begin(rand.uintLessThan(u8, config.MAX_APPS), "egg-1", 100)) |idx| {
                    mt.advance(idx, .flushing);
                    mt.advance(idx, .completed);
                } else |_| {}
            },
            1 => {
                const idx = rand.uintLessThan(u16, migration.MAX_MIGRATIONS);
                if (mt.states[idx] != .free) mt.clear(idx);
            },
            2 => {
                const len = rand.uintLessThan(usize, buf.len);
                rand.bytes(buf[0..len]);
                _ = migration.parseMigrateQuery(buf[0..len]);
                _ = migration.parseRegionHint(null, buf[0..len]);
                _ = migration.parseAlarmJson(buf[0..len]);
            },
            else => {
                const ts = rand.intRangeAtMost(i64, 0, 2_000_000_000_000);
                const json = migration.formatAlarmJson(&buf, "app1", "id1", ts, "us-east") catch unreachable;
                const parsed = migration.parseAlarmJson(json) orelse unreachable;
                assert(parsed.fire_at_ms == ts);
            },
        }
        mt.checkInvariants();
    }
}
