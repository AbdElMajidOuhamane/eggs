//! Zero-allocation hot-path regression tests, deterministic slot-pool and
//! alarm-table conservation stress tests, and negative-space boundary tests.

const std = @import("std");
const CountingAllocator = @import("core/counting_allocator.zig").CountingAllocator;
const config = @import("core/config.zig");
const pool_mod = @import("core/pool.zig");
const ui = @import("core/ui.zig");
const http = @import("net/http.zig");
const upstream_pool_mod = @import("net/upstream_pool.zig");
const alarm_mod = @import("lifecycle/alarm.zig");
const egg_table = @import("lifecycle/egg_table.zig");
const s3 = @import("storage/s3.zig");
const s3_worker = @import("storage/s3_worker.zig");

test "zero-alloc hot paths: http, pool, alarm, ui" {
    var ca: CountingAllocator = .{ .base = std.testing.allocator };
    _ = ca.allocator();

    // 1. HTTP parseRequest + buildForwardRequest + injectConnectionClose + ID validation
    try std.testing.expect(http.isValidEggId("alice-1"));
    try std.testing.expect(http.isValidAppName("workspace"));

    const raw_req = "POST /apps/router/eggs/default/route HTTP/1.1\r\nHost: 127.0.0.1:8787\r\nContent-Length: 2\r\n\r\n{}";
    const parsed = switch (http.parseRequest(raw_req)) {
        .ok => |r| r,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("router", parsed.route.egg.app_name);
    try std.testing.expectEqualStrings("default", parsed.route.egg.id);
    try std.testing.expectEqualStrings("/route", parsed.route.egg.forward_path);

    var fwd_buf: [512]u8 = undefined;
    const fwd_len = try http.buildForwardRequest(&fwd_buf, parsed, raw_req);
    try std.testing.expect(fwd_len > 0);

    var resp_buf: [128]u8 = undefined;
    const resp_src = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    @memcpy(resp_buf[0..resp_src.len], resp_src);
    const closed_len = http.injectConnectionClose(&resp_buf, resp_src.len);
    try std.testing.expect(closed_len > resp_src.len);

    // 2. StaticSlotPool acquire/release/checkInvariants
    var pool: pool_mod.StaticSlotPool(64) = .{};
    pool.init();
    pool.checkInvariants();
    const slot = pool.acquire().?;
    pool.checkInvariants();
    pool.release(slot);
    pool.checkInvariants();

    // 3. AlarmTable set/popDue/cancel/checkInvariants
    var alarms: alarm_mod.AlarmTable = .{};
    alarms.init();
    alarms.checkInvariants();
    try alarms.set(0, "alice", 1000);
    try alarms.set(1, "bob", 2000);
    alarms.checkInvariants();
    var out_app: u8 = 0;
    var out_id: [config.MAX_EGG_ID_LEN]u8 = undefined;
    const due = alarms.popDue(1500, &out_app, &out_id).?;
    try std.testing.expectEqualStrings("alice", due);
    try std.testing.expect(alarms.cancel(1, "bob"));
    alarms.checkInvariants();

    // 4. UI log formatter
    var line_buf: [512]u8 = undefined;
    const shutdown_line = ui.formatShutdown(&line_buf, 3, 0, false);
    try std.testing.expect(shutdown_line.len > 0);

    // 5. Response head parser, upstream/peer pool & S3 ring queue invariants
    const raw_resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok";
    try std.testing.expect(http.parseResponseHead(raw_resp, false) == .ok);
    const peer_fwd_len = try http.buildPeerForwardRequestMode(&fwd_buf, parsed, raw_req, true);
    try std.testing.expect(peer_fwd_len > 0);
    var up: upstream_pool_mod.UpstreamPool = .{};
    up.init();
    try std.testing.expect(up.acquire(19000, 1) == null);
    up.checkInvariants();

    var pp: upstream_pool_mod.PeerPool = .{};
    pp.init();
    const peer_addr = try std.Io.net.IpAddress.parse("10.0.0.2", 8787);
    try std.testing.expect(pp.acquire(peer_addr) == null);
    pp.checkInvariants();

    var rq: s3_worker.RingQueue(u32, 64) = .{};
    rq.init();
    try std.testing.expect(rq.push(42));
    try std.testing.expectEqual(@as(?u32, 42), rq.pop());
    rq.checkInvariants();

    try std.testing.expectEqual(@as(usize, 0), ca.alloc_count);
    try std.testing.expectEqual(@as(usize, 0), ca.bytes_allocated);
}

test "pool and table invariants across StaticSlotPool, AlarmTable, and EggTable" {
    var pool: pool_mod.StaticSlotPool(config.MAX_EGGS) = .{};
    pool.init();
    pool.checkInvariants();

    var alarms: alarm_mod.AlarmTable = .{};
    alarms.init();
    alarms.checkInvariants();

    const tbl = try std.testing.allocator.create(egg_table.EggTable);
    defer std.testing.allocator.destroy(tbl);
    tbl.init();
    tbl.checkInvariants();

    const idx = tbl.allocateSlot(0, "alice", 19000, 100).?;
    try std.testing.expectEqual(@as(u16, 0), idx);
    tbl.checkInvariants();
}

test "deterministic slot-pool conservation stress (2000 ops)" {
    var pool: pool_mod.StaticSlotPool(config.MAX_EGGS) = .{};
    pool.init();

    var prng = std.Random.DefaultPrng.init(42);
    const rand = prng.random();

    var live: [config.MAX_EGGS]u16 = undefined;
    var live_len: usize = 0;

    for (0..2000) |_| {
        if (live_len == 0 or (live_len < config.MAX_EGGS and rand.boolean())) {
            if (pool.acquire()) |s| {
                live[live_len] = s;
                live_len += 1;
            }
        } else {
            const idx = rand.intRangeLessThan(usize, 0, live_len);
            const s = live[idx];
            live[idx] = live[live_len - 1];
            live_len -= 1;
            pool.release(s);
        }
        pool.checkInvariants();
    }

    while (live_len > 0) {
        live_len -= 1;
        pool.release(live[live_len]);
        pool.checkInvariants();
    }
    try std.testing.expectEqual(@as(u16, 0), pool.activeCount());
}

test "deterministic alarm-table conservation stress (2000 ops)" {
    var alarms: alarm_mod.AlarmTable = .{};
    alarms.init();

    var prng = std.Random.DefaultPrng.init(99);
    const rand = prng.random();

    for (0..2000) |step| {
        const op = rand.intRangeLessThan(u8, 0, 3);
        const app_i: u8 = rand.intRangeLessThan(u8, 0, 4);
        const egg_num = rand.intRangeLessThan(u16, 0, 64);
        var id_buf: [16]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buf, "egg-{d}", .{egg_num}) catch unreachable;

        switch (op) {
            0 => {
                alarms.set(app_i, id, @intCast(step + rand.intRangeLessThan(usize, 1, 50))) catch |err| {
                    try std.testing.expectEqual(error.AlarmTableFull, err);
                };
            },
            1 => {
                _ = alarms.cancel(app_i, id);
            },
            else => {
                var out_app: u8 = 0;
                var out_id: [config.MAX_EGG_ID_LEN]u8 = undefined;
                _ = alarms.popDue(@intCast(step + 25), &out_app, &out_id);
            },
        }
        alarms.checkInvariants();
    }

    var out_app: u8 = 0;
    var out_id: [config.MAX_EGG_ID_LEN]u8 = undefined;
    while (alarms.popDue(std.math.maxInt(i64), &out_app, &out_id) != null) {
        alarms.checkInvariants();
    }
    try std.testing.expectEqual(@as(u16, 0), alarms.active_count);
}

test "negative-space boundaries: http limits, invalid ids, pool and alarm saturation, config errors" {
    // HTTP request boundaries
    try std.testing.expect(http.parseRequest("GET / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n") == .invalid);
    try std.testing.expect(http.parseRequest("GET / HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n") == .payload_too_large);
    try std.testing.expect(http.parseRequest("BADLINE\r\n\r\n") == .invalid);
    try std.testing.expect(http.parseRequest("GET / HTTP/1.1\r\nContent-Length: abc\r\n\r\n") == .invalid);

    // Invalid IDs and app names
    try std.testing.expect(!http.isValidEggId(""));
    try std.testing.expect(!http.isValidEggId("../escape"));
    try std.testing.expect(!http.isValidEggId("a/b"));
    try std.testing.expect(!http.isValidEggId("bad id"));
    try std.testing.expect(!http.isValidAppName(""));
    try std.testing.expect(!http.isValidAppName("bad/app"));

    // Pool saturation
    var pool: pool_mod.StaticSlotPool(64) = .{};
    pool.init();
    for (0..64) |_| {
        try std.testing.expect(pool.acquire() != null);
    }
    try std.testing.expectEqual(@as(?u16, null), pool.acquire());

    // Alarm table saturation
    var alarms: alarm_mod.AlarmTable = .{};
    alarms.init();
    for (0..config.MAX_ALARMS) |i| {
        var id_buf: [16]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buf, "a-{d}", .{i}) catch unreachable;
        try alarms.set(0, id, @intCast(i + 1));
    }
    try std.testing.expectError(error.AlarmTableFull, alarms.set(0, "overflow", 999));

    // Config parse negative space
    try std.testing.expectError(error.UnknownFlag, config.parseArgs(&.{ "eggs", "--not-a-flag" }));
    try std.testing.expectError(error.InvalidValue, config.parseArgs(&.{ "eggs", "--idle-ms", "-1" }));
    try std.testing.expectError(error.InvalidValue, config.parseArgs(&.{ "eggs", "--port", "notanumber" }));
}

test "security regressions: internal route blocking, strict HTTP framing, header sanitization, and lease TTL" {
    // 1. /__eggs/* must be blocked across /eggs/, /apps/, and X-Egg-Id routes
    const int_p1 = switch (http.parseRequest("POST /eggs/alpha/__eggs/hibernate HTTP/1.1\r\nHost: localhost\r\n\r\n")) {
        .ok => |r| r,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(int_p1.route == .not_found);

    const int_p2 = switch (http.parseRequest("POST /apps/chat/eggs/alpha/__eggs/alarm HTTP/1.1\r\nHost: localhost\r\n\r\n")) {
        .ok => |r| r,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(int_p2.route == .not_found);

    const int_p3 = switch (http.parseRequest("POST /__eggs/checkpoint HTTP/1.1\r\nHost: localhost\r\nX-Egg-Id: alpha\r\n\r\n")) {
        .ok => |r| r,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(int_p3.route == .not_found);

    // 2. Strict HTTP framing: reject duplicate Content-Length, any Transfer-Encoding, whitespace before :, and CTL bytes
    try std.testing.expect(http.parseRequest("POST / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n") == .invalid);
    try std.testing.expect(http.parseRequest("POST / HTTP/1.1\r\nTransfer-Encoding: gzip, chunked\r\n\r\n") == .invalid);
    try std.testing.expect(http.parseRequest("GET / HTTP/1.1\r\nHost : localhost\r\n\r\n") == .invalid);
    try std.testing.expect(http.parseRequest("GET / HTTP/1.1\r\nX-Test: bad\x01val\r\n\r\n") == .invalid);

    // 3. Query without trailing slash forwards /?x=1, overwrites X-Egg-Id, and strips X-Eggs-Forwarded / X-Eggs-Internal-Token
    const raw_q = "GET /eggs/alpha?x=1 HTTP/1.1\r\nHost: localhost\r\nX-Egg-Id: spoof\r\nX-Eggs-Forwarded: 1\r\nX-Eggs-Internal-Token: leak\r\n\r\n";
    const parsed_q = switch (http.parseRequest(raw_q)) {
        .ok => |r| r,
        else => return error.TestUnexpectedResult,
    };
    var out_buf: [512]u8 = undefined;
    const out_len = try http.buildForwardRequest(&out_buf, parsed_q, raw_q);
    const forwarded = out_buf[0..out_len];
    try std.testing.expect(std.mem.startsWith(u8, forwarded, "GET /?x=1 HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, forwarded, "X-Egg-Id: spoof") == null);
    try std.testing.expect(std.mem.indexOf(u8, forwarded, "X-Egg-Id: alpha\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, forwarded, "X-Eggs-Forwarded") == null);
    try std.testing.expect(std.mem.indexOf(u8, forwarded, "X-Eggs-Internal-Token") == null);

    // 4. S3 lease TTL expiry
    const active_lease = "{\"epoch\":1,\"node\":\"node-a\",\"addr\":\"10.0.0.2:8787\",\"expires_ms\":2000,\"state\":\"active\"}";
    try std.testing.expect(s3.checkPeerOwner(active_lease, "node-b", 1500) != null);
    try std.testing.expect(s3.checkPeerOwner(active_lease, "node-b", 2000) == null);
}
