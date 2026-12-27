//! SoA durable wake-up alarm table and per-egg `alarm.txt` persistence.

const std = @import("std");
const assert = std.debug.assert;
const config = @import("../core/config.zig");

pub fn nowWallMs() i64 {
    var ts: std.c.timespec = undefined;
    const rc = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    assert(rc == 0);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

pub const AlarmTable = struct {
    // Hot SoA columns scanned by the 100ms sweep timer.
    active: [config.MAX_ALARMS]bool = @splat(false),
    app_idx: [config.MAX_ALARMS]u8 = @splat(0),
    fire_at_ms: [config.MAX_ALARMS]i64 = @splat(0),

    // Cold columns.
    ids: [config.MAX_ALARMS][config.MAX_EGG_ID_LEN]u8 = undefined,
    id_lens: [config.MAX_ALARMS]u8 = @splat(0),

    active_count: u16 = 0,
    fired_total: u64 = 0,

    pub fn init(self: *AlarmTable) void {
        self.active = @splat(false);
        self.app_idx = @splat(0);
        self.fire_at_ms = @splat(0);
        self.id_lens = @splat(0);
        self.active_count = 0;
        self.fired_total = 0;
    }

    pub fn set(self: *AlarmTable, app_i: u8, id: []const u8, fire_at: i64) error{AlarmTableFull}!void {
        assert(id.len > 0 and id.len <= config.MAX_EGG_ID_LEN);

        var free_slot: ?u16 = null;
        for (0..config.MAX_ALARMS) |i| {
            if (!self.active[i]) {
                if (free_slot == null) free_slot = @intCast(i);
                continue;
            }
            if (self.app_idx[i] == app_i and self.id_lens[i] == id.len and
                std.mem.eql(u8, self.ids[i][0..id.len], id))
            {
                self.fire_at_ms[i] = fire_at;
                return;
            }
        }

        const slot = free_slot orelse return error.AlarmTableFull;
        self.active[slot] = true;
        self.app_idx[slot] = app_i;
        self.fire_at_ms[slot] = fire_at;
        @memcpy(self.ids[slot][0..id.len], id);
        self.id_lens[slot] = @intCast(id.len);
        self.active_count += 1;
    }

    pub fn contains(self: *const AlarmTable, app_i: u8, id: []const u8) bool {
        if (id.len == 0 or id.len > config.MAX_EGG_ID_LEN) return false;
        for (0..config.MAX_ALARMS) |i| {
            if (!self.active[i]) continue;
            if (self.app_idx[i] == app_i and self.id_lens[i] == id.len and
                std.mem.eql(u8, self.ids[i][0..id.len], id))
            {
                return true;
            }
        }
        return false;
    }

    pub fn cancel(self: *AlarmTable, app_i: u8, id: []const u8) bool {
        if (id.len == 0 or id.len > config.MAX_EGG_ID_LEN) return false;
        for (0..config.MAX_ALARMS) |i| {
            if (!self.active[i]) continue;
            if (self.app_idx[i] == app_i and self.id_lens[i] == id.len and
                std.mem.eql(u8, self.ids[i][0..id.len], id))
            {
                self.active[i] = false;
                self.id_lens[i] = 0;
                self.active_count -= 1;
                return true;
            }
        }
        return false;
    }

    pub fn popDue(
        self: *AlarmTable,
        now_wall: i64,
        out_app_idx: *u8,
        out_id_buf: *[config.MAX_EGG_ID_LEN]u8,
    ) ?[]const u8 {
        if (self.active_count == 0) return null;
        for (0..config.MAX_ALARMS) |i| {
            if (!self.active[i]) continue;
            if (self.fire_at_ms[i] <= now_wall) {
                const len = self.id_lens[i];
                assert(len > 0 and len <= config.MAX_EGG_ID_LEN);
                out_app_idx.* = self.app_idx[i];
                @memcpy(out_id_buf[0..len], self.ids[i][0..len]);

                self.active[i] = false;
                self.id_lens[i] = 0;
                self.active_count -= 1;
                self.fired_total += 1;
                return out_id_buf[0..len];
            }
        }
        return null;
    }

    pub fn checkInvariants(self: *const AlarmTable) void {
        assert(self.active_count <= config.MAX_ALARMS);
        var count: u16 = 0;
        for (0..config.MAX_ALARMS) |i| {
            if (self.active[i]) {
                assert(self.id_lens[i] > 0 and self.id_lens[i] <= config.MAX_EGG_ID_LEN);
                count += 1;
            } else {
                assert(self.id_lens[i] == 0);
            }
        }
        assert(count == self.active_count);
    }
};

pub fn writeAlarmFile(io: std.Io, egg_dir: []const u8, fire_at_ms: i64) !void {
    assert(egg_dir.len > 0);
    var path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    var tmp_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/alarm.txt", .{egg_dir});
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}/alarm.txt.tmp", .{egg_dir});

    var payload_buf: [64]u8 = undefined;
    const payload = try std.fmt.bufPrint(&payload_buf, "{d}\n", .{fire_at_ms});

    {
        const f = try std.Io.Dir.cwd().createFile(io, tmp, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, payload);
    }
    try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), path, io);
}

pub fn readAlarmFile(io: std.Io, egg_dir: []const u8) ?i64 {
    if (egg_dir.len == 0) return null;
    var path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/alarm.txt", .{egg_dir}) catch return null;
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);

    var buf: [64]u8 = undefined;
    var r = f.reader(io, &buf);
    const n = r.interface.readSliceShort(&buf) catch return null;
    const trimmed = std.mem.trim(u8, buf[0..n], " \r\n\t");
    return std.fmt.parseInt(i64, trimmed, 10) catch null;
}

pub fn deleteAlarmFile(io: std.Io, egg_dir: []const u8) void {
    if (egg_dir.len == 0) return;
    var path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/alarm.txt", .{egg_dir}) catch return;
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

test "AlarmTable set, upsert, cancel, popDue" {
    var t: AlarmTable = undefined;
    t.init();

    try t.set(0, "alpha", 1000);
    try t.set(0, "alpha", 2000); // upsert
    try std.testing.expectEqual(@as(u16, 1), t.active_count);

    try t.set(1, "room-1", 500);
    try std.testing.expectEqual(@as(u16, 2), t.active_count);

    var app: u8 = 0;
    var id_buf: [config.MAX_EGG_ID_LEN]u8 = undefined;
    const due = t.popDue(600, &app, &id_buf) orelse return error.ExpectedDue;
    try std.testing.expectEqual(@as(u8, 1), app);
    try std.testing.expectEqualStrings("room-1", due);
    try std.testing.expectEqual(@as(u16, 1), t.active_count);

    try std.testing.expect(t.cancel(0, "alpha"));
    try std.testing.expectEqual(@as(u16, 0), t.active_count);
}
