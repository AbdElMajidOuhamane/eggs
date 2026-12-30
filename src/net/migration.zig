//! Bounded live-migration state machine, region-hint parser, and remote alarm JSON codec.

const std = @import("std");
const assert = std.debug.assert;
const config = @import("../core/config.zig");

pub const MAX_MIGRATIONS: u16 = 32;

pub const MigrationState = enum(u8) {
    free = 0,
    draining = 1,
    flushing = 2,
    releasing = 3,
    completed = 4,
    failed = 5,
};

pub const MigrateQuery = struct {
    target_addr: ?[]const u8 = null,
    target_region: ?[]const u8 = null,
};

pub const RemoteAlarm = struct {
    app: [config.MAX_APP_NAME_LEN]u8 = undefined,
    app_len: u8 = 0,
    id: [config.MAX_EGG_ID_LEN]u8 = undefined,
    id_len: u8 = 0,
    fire_at_ms: i64 = 0,
    region: [32]u8 = undefined,
    region_len: u8 = 0,
};

pub const MigrationTable = struct {
    states: [MAX_MIGRATIONS]MigrationState = @splat(.free),
    app_idx: [MAX_MIGRATIONS]u8 = @splat(0),
    ids: [MAX_MIGRATIONS][config.MAX_EGG_ID_LEN]u8 = undefined,
    id_lens: [MAX_MIGRATIONS]u8 = @splat(0),
    started_ms: [MAX_MIGRATIONS]i64 = @splat(0),
    active_count: u16 = 0,
    completed_total: u64 = 0,
    failed_total: u64 = 0,

    pub fn init(self: *MigrationTable) void {
        self.states = @splat(.free);
        self.app_idx = @splat(0);
        self.id_lens = @splat(0);
        self.started_ms = @splat(0);
        self.active_count = 0;
        self.completed_total = 0;
        self.failed_total = 0;
    }

    pub fn begin(self: *MigrationTable, app_i: u8, id: []const u8, now_ms: i64) error{MigrationTableFull}!u16 {
        assert(app_i < config.MAX_APPS);
        assert(id.len > 0 and id.len <= config.MAX_EGG_ID_LEN);

        for (0..MAX_MIGRATIONS) |i| {
            if (self.states[i] == .free) {
                const idx: u16 = @intCast(i);
                self.states[i] = .draining;
                self.app_idx[i] = app_i;
                @memcpy(self.ids[i][0..id.len], id);
                self.id_lens[i] = @intCast(id.len);
                self.started_ms[i] = now_ms;
                self.active_count += 1;
                self.checkInvariants();
                return idx;
            }
        }
        return error.MigrationTableFull;
    }

    pub fn advance(self: *MigrationTable, idx: u16, next: MigrationState) void {
        assert(idx < MAX_MIGRATIONS);
        assert(self.states[idx] != .free);
        if (next == .completed) self.completed_total += 1;
        if (next == .failed) self.failed_total += 1;
        self.states[idx] = next;
        self.checkInvariants();
    }

    pub fn clear(self: *MigrationTable, idx: u16) void {
        assert(idx < MAX_MIGRATIONS);
        if (self.states[idx] == .free) return;
        self.states[idx] = .free;
        self.app_idx[idx] = 0;
        self.id_lens[idx] = 0;
        self.started_ms[idx] = 0;
        self.active_count -= 1;
        self.checkInvariants();
    }

    pub fn checkInvariants(self: *const MigrationTable) void {
        assert(self.active_count <= MAX_MIGRATIONS);
        var count: u16 = 0;
        for (0..MAX_MIGRATIONS) |i| {
            if (self.states[i] == .free) {
                assert(self.id_lens[i] == 0);
            } else {
                assert(self.id_lens[i] > 0 and self.id_lens[i] <= config.MAX_EGG_ID_LEN);
                assert(self.app_idx[i] < config.MAX_APPS);
                count += 1;
            }
        }
        assert(count == self.active_count);
    }
};

pub fn parseMigrateQuery(query: []const u8) MigrateQuery {
    var out: MigrateQuery = .{};
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        if (std.mem.startsWith(u8, kv, "to=")) {
            const val = kv["to=".len..];
            if (val.len > 0 and val.len <= 128) out.target_addr = val;
        } else if (std.mem.startsWith(u8, kv, "region=")) {
            const val = kv["region=".len..];
            if (config.isValidName(val, 32)) out.target_region = val;
        }
    }
    return out;
}

pub fn parseRegionHint(header: ?[]const u8, target: []const u8) ?[]const u8 {
    if (header) |h| {
        if (config.isValidName(h, 32)) return h;
    }
    const qmark = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    const mq = parseMigrateQuery(target[qmark + 1 ..]);
    return mq.target_region;
}

pub fn formatAlarmJson(
    out: []u8,
    app: []const u8,
    id: []const u8,
    fire_at_ms: i64,
    region: []const u8,
) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(
        out,
        "{{\"app\":\"{s}\",\"id\":\"{s}\",\"fire_at_ms\":{d},\"region\":\"{s}\"}}",
        .{ app, id, fire_at_ms, region },
    );
}

pub fn parseAlarmJson(json: []const u8) ?RemoteAlarm {
    const app = parseJsonStr(json, "app") orelse return null;
    const id = parseJsonStr(json, "id") orelse return null;
    const region = parseJsonStr(json, "region") orelse "default";
    const fire_at_ms = parseJsonInt(json, "fire_at_ms") orelse return null;
    if (!config.isValidName(app, config.MAX_APP_NAME_LEN)) return null;
    if (!config.isValidName(id, config.MAX_EGG_ID_LEN)) return null;
    if (!config.isValidName(region, 32)) return null;

    var out: RemoteAlarm = .{ .fire_at_ms = fire_at_ms };
    @memcpy(out.app[0..app.len], app);
    out.app_len = @intCast(app.len);
    @memcpy(out.id[0..id.len], id);
    out.id_len = @intCast(id.len);
    @memcpy(out.region[0..region.len], region);
    out.region_len = @intCast(region.len);
    return out;
}

fn parseJsonStr(json: []const u8, field: []const u8) ?[]const u8 {
    var key_buf: [48]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "\"{s}\":\"", .{field}) catch return null;
    const idx = std.mem.indexOf(u8, json, key) orelse return null;
    const start = idx + key.len;
    const end_rel = std.mem.indexOfScalar(u8, json[start..], '"') orelse return null;
    return json[start .. start + end_rel];
}

fn parseJsonInt(json: []const u8, field: []const u8) ?i64 {
    var key_buf: [48]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "\"{s}\":", .{field}) catch return null;
    const idx = std.mem.indexOf(u8, json, key) orelse return null;
    var pos = idx + key.len;
    while (pos < json.len and (json[pos] == ' ' or json[pos] == '\t')) : (pos += 1) {}
    const start = pos;
    if (pos < json.len and json[pos] == '-') pos += 1;
    while (pos < json.len and json[pos] >= '0' and json[pos] <= '9') : (pos += 1) {}
    if (pos == start) return null;
    return std.fmt.parseInt(i64, json[start..pos], 10) catch null;
}

test "migration table lifecycle, query/hint parsing, alarm JSON round-trip" {
    var mt: MigrationTable = .{};
    mt.init();
    mt.checkInvariants();

    const idx = try mt.begin(0, "m1", 100);
    try std.testing.expectEqual(@as(u16, 1), mt.active_count);
    mt.advance(idx, .flushing);
    mt.advance(idx, .releasing);
    mt.advance(idx, .completed);
    try std.testing.expectEqual(@as(u64, 1), mt.completed_total);
    mt.clear(idx);
    try std.testing.expectEqual(@as(u16, 0), mt.active_count);

    const mq = parseMigrateQuery("to=10.0.0.2:8787&region=eu-west");
    try std.testing.expectEqualStrings("10.0.0.2:8787", mq.target_addr.?);
    try std.testing.expectEqualStrings("eu-west", mq.target_region.?);
    try std.testing.expectEqualStrings("us-east", parseRegionHint("us-east", "/eggs/a?region=eu").?);
    try std.testing.expectEqualStrings("eu", parseRegionHint(null, "/eggs/a?region=eu").?);

    var jbuf: [256]u8 = undefined;
    const json = try formatAlarmJson(&jbuf, "chat", "room1", 1700000000000, "eu-west");
    const parsed = parseAlarmJson(json).?;
    try std.testing.expectEqualStrings("chat", parsed.app[0..parsed.app_len]);
    try std.testing.expectEqualStrings("room1", parsed.id[0..parsed.id_len]);
    try std.testing.expectEqual(@as(i64, 1700000000000), parsed.fire_at_ms);
    try std.testing.expectEqualStrings("eu-west", parsed.region[0..parsed.region_len]);
}
