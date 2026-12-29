//! Single-threaded libxev event loop, zero-allocation streaming HTTP/1.1 proxy,
//! WebSocket bidirectional tunneling, durable alarms, periodic S3 WAL backup,
//! cross-node forwarding, Prometheus metrics, and rolling deploy.

const std = @import("std");
const xev = @import("xev");
const assert = std.debug.assert;
const config = @import("../core/config.zig");
const pool_mod = @import("../core/pool.zig");
const log = @import("../core/log.zig");
const http = @import("http.zig");
const upstream_pool_mod = @import("upstream_pool.zig");
const egg_table = @import("../lifecycle/egg_table.zig");
const runtime_assets = @import("../lifecycle/runtime_assets.zig");
const zygote_mod = @import("../lifecycle/zygote.zig");
const worker_pool_mod = @import("../lifecycle/worker_pool.zig");
const lease = @import("../storage/lease.zig");
const alarm_mod = @import("../lifecycle/alarm.zig");
const storage = @import("../storage/s3.zig");
const s3_worker_mod = @import("../storage/s3_worker.zig");
const wal = @import("../storage/wal.zig");
const ws_sse = @import("ws_sse.zig");
const migration = @import("migration.zig");

const NO_EGG: u16 = std.math.maxInt(u16);

pub const ConnState = enum(u8) {
    free = 0,
    reading_client = 1,
    waiting_hatch = 2,
    connecting_upstream = 3,
    writing_upstream = 4,
    streaming_req_body = 5,
    writing_req_body = 6,
    reading_upstream = 7,
    writing_client = 8,
    tunneling = 9,
    closing = 10,
    parked_ws_sse = 11,
    waking_ws_sse = 12,
    reconnecting_ws_sse = 13,
    draining_ws_sse_wake = 14,
    parking_ws_sse = 15,
};

comptime {
    assert(@sizeOf(ConnState) == 1);
    assert(config.MAX_CONNS < NO_EGG);
    assert(config.WRITE_BUF_SIZE > http.CONNECTION_CLOSE_HDR.len);
}

pub const Conn = struct {
    idx: u16 = 0,
    server: *Server = undefined,
    client_tcp: xev.TCP = undefined,
    upstream_tcp: xev.TCP = undefined,
    client_open: bool = false,
    upstream_open: bool = false,
    upstream_reused: bool = false,
    is_peer_forward: bool = false,
    peer_addr: std.Io.net.IpAddress = undefined,
    egg_idx: u16 = NO_EGG,
    egg_gen: u64 = 0,
    egg_counted: bool = false,
    has_parsed: bool = false,
    direct_keep_alive: bool = false,
    header_start_ms: i64 = 0,
    parsed: http.ParsedRequest = undefined,
    read_len: usize = 0,
    req_body_remaining: usize = 0,
    write_len: usize = 0,
    write_off: usize = 0,
    resp_len: usize = 0,
    resp_off: usize = 0,
    resp_head_parsed: bool = false,
    resp_framed: bool = false,
    resp_body_remaining: usize = 0,
    upstream_keep_alive: bool = false,
    client_keep_alive: bool = false,
    upstream_eof: bool = false,
    sent_any_resp: bool = false,
    is_direct_response: bool = false,
    keep_alive_count: u16 = 0,
    is_sse: bool = false,
    ws_hibernated: bool = false,
    park_closing_upstream: bool = false,
    park_wake_pending: bool = false,
    pong_in_flight: bool = false,
    parked_app_idx: u8 = 0,
    parked_egg_id: [config.MAX_EGG_ID_LEN]u8 = undefined,
    parked_egg_id_len: u8 = 0,
    parked_path: [256]u8 = undefined,
    parked_path_len: u16 = 0,
    wake_queue: ws_sse.HibernatedConnQueue = .{},
    last_keepalive_ms: i64 = 0,
    comp: xev.Completion = .{},
    up_comp: xev.Completion = .{},
    close_client_comp: xev.Completion = .{},
    close_upstream_comp: xev.Completion = .{},
    pong_comp: xev.Completion = .{},
    pong_buf: [132]u8 = undefined,
    read_buf: [config.READ_BUF_SIZE]u8 = undefined,
    write_buf: [config.WRITE_BUF_SIZE]u8 = undefined,
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    stop_flag: *std.atomic.Value(bool),

    loop: xev.Loop,
    listen_tcp: xev.TCP,
    accept_comp: xev.Completion = .{},
    sweep_timer: xev.Timer,
    sweep_comp: xev.Completion = .{},
    hatch_timer: xev.Timer,
    hatch_comp: xev.Completion = .{},
    hatch_timer_active: bool = false,

    eggs: egg_table.EggTable = undefined,
    upstream_pool: upstream_pool_mod.UpstreamPool = .{},
    peer_pool: upstream_pool_mod.PeerPool = .{},
    s3_worker: s3_worker_mod.S3WorkerPool = .{},
    s3_wake: xev.Async = undefined,
    s3_wake_comp: xev.Completion = .{},
    s3_wake_armed: bool = false,
    s3_hatch_in_flight: [config.MAX_EGGS]bool = @splat(false),
    s3_renew_in_flight: [config.MAX_EGGS]bool = @splat(false),
    s3_backup_in_flight: [config.MAX_EGGS]bool = @splat(false),
    s3_hibernate_in_flight: [config.MAX_EGGS]bool = @splat(false),
    s3_alarm_scan_in_flight: bool = false,
    zygotes: zygote_mod.ZygotePool = .{},
    workers: worker_pool_mod.WorkerPool = .{},
    alarms: alarm_mod.AlarmTable = undefined,
    migrations: migration.MigrationTable = .{},
    pending_alarm: [config.MAX_EGGS]bool = @splat(false),
    conn_pool: pool_mod.StaticSlotPool(config.MAX_CONNS) = .{},
    conn_states: [config.MAX_CONNS]ConnState = @splat(.free),
    conn_last_io_ms: [config.MAX_CONNS]i64 = @splat(0),
    conns: [config.MAX_CONNS]Conn = undefined,
    generated_node_id: [13]u8 = undefined,
    embedded_boot_path: [config.MAX_PATH_BYTES]u8 = undefined,
    embedded_pool_boot_path: [config.MAX_PATH_BYTES]u8 = undefined,

    // Fixed storage for dynamically deployed app names & entry paths (zero leaks).
    deployed_names: [config.MAX_APPS][config.MAX_APP_NAME_LEN]u8 = undefined,
    deployed_entries: [config.MAX_APPS][config.MAX_PATH_BYTES]u8 = undefined,

    requests_total: u64 = 0,
    peer_forwards_total: u64 = 0,
    deploys_total: u64 = 0,
    last_remote_alarm_scan_ms: i64 = 0,

    pub fn create(
        allocator: std.mem.Allocator,
        io: std.Io,
        cfg: config.Config,
        stop_flag: *std.atomic.Value(bool),
    ) !*Server {
        const self = try allocator.create(Server);
        errdefer allocator.destroy(self);

        self.allocator = allocator;
        self.io = io;
        self.cfg = cfg;
        if (cfg.s3Enabled() and !cfg.node_id_explicit) {
            var rnd: [4]u8 = undefined;
            io.random(&rnd);
            const hex = std.fmt.bytesToHex(rnd, .lower);
            _ = std.fmt.bufPrint(&self.generated_node_id, "node-{s}", .{&hex}) catch unreachable;
            self.cfg.node_id = &self.generated_node_id;
        }
        if (!self.cfg.boot_js_explicit or !self.cfg.pool_boot_js_explicit) {
            const paths = try runtime_assets.materialize(
                io,
                self.cfg.data_dir,
                &self.embedded_boot_path,
                &self.embedded_pool_boot_path,
            );
            if (!self.cfg.boot_js_explicit) {
                self.cfg.boot_js_path = paths.boot_path;
            }
            if (!self.cfg.pool_boot_js_explicit) {
                self.cfg.pool_boot_js_path = paths.pool_boot_path;
            }
        }
        self.stop_flag = stop_flag;
        self.requests_total = 0;
        self.peer_forwards_total = 0;
        self.deploys_total = 0;
        self.last_remote_alarm_scan_ms = 0;

        self.eggs.init();
        self.upstream_pool.init();
        self.peer_pool.init();
        self.s3_worker.init();
        self.s3_wake_armed = false;
        self.s3_hatch_in_flight = @splat(false);
        self.s3_renew_in_flight = @splat(false);
        self.s3_backup_in_flight = @splat(false);
        self.s3_hibernate_in_flight = @splat(false);
        self.s3_alarm_scan_in_flight = false;
        self.zygotes.init();
        self.workers.init();
        self.alarms.init();
        self.migrations.init();
        self.pending_alarm = @splat(false);
        self.conn_pool.init();
        self.conn_states = @splat(.free);
        for (0..config.MAX_CONNS) |i| {
            self.conns[i].idx = @intCast(i);
            self.conns[i].server = self;
            self.conns[i].client_open = false;
            self.conns[i].upstream_open = false;
            self.conns[i].egg_idx = NO_EGG;
            self.conns[i].egg_counted = false;
        }

        if (xev.is_io_uring and !xev.available()) {
            std.debug.print("eggs: io_uring unavailable; rebuild with -Dio_uring=false for epoll\n", .{});
            return error.IoBackendUnavailable;
        }

        self.loop = try xev.Loop.init(.{});
        errdefer self.loop.deinit();

        const bind_addr = try std.Io.net.IpAddress.parse(cfg.host, cfg.port);
        self.listen_tcp = try xev.TCP.init(bind_addr);
        storage.setTcpNoDelay(self.listen_tcp.fd);
        try self.listen_tcp.bind(bind_addr);
        try self.listen_tcp.listen(128);

        self.sweep_timer = try xev.Timer.init();
        errdefer self.sweep_timer.deinit();
        self.hatch_timer = try xev.Timer.init();
        self.hatch_timer_active = false;
        errdefer self.hatch_timer.deinit();

        self.s3_wake = try xev.Async.init();
        errdefer self.s3_wake.deinit();

        if (self.cfg.s3Enabled()) {
            try self.s3_worker.start(self.io, self.allocator, self.cfg, notifyS3Wake, self);
        }
        return self;
    }

    fn notifyS3Wake(ctx: ?*anyopaque) void {
        const self: *Server = @ptrCast(@alignCast(ctx.?));
        self.s3_wake.notify() catch {};
    }

    fn onS3Wake(
        ud: ?*Server,
        loop: *xev.Loop,
        c: *xev.Completion,
        r: xev.Async.WaitError!void,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        r catch {};
        const self = ud.?;
        if (self.stop_flag.load(.acquire)) {
            self.s3_wake_armed = false;
            return .disarm;
        }
        self.drainS3Completions();
        return .rearm;
    }

    const SHUTDOWN_DRAIN_MAX_POLLS: u32 = 80;
    const SHUTDOWN_DRAIN_POLL_NS: i64 = 25_000_000;

    fn hibernateWarmEggsForShutdown(self: *Server) bool {
        const now_ms = egg_table.nowMs();
        var any_hibernating = false;
        for (0..config.MAX_EGGS) |i| {
            const idx: u16 = @intCast(i);
            if (self.eggs.states[idx] == .warm) {
                self.hibernateEggSlot(idx, now_ms);
                any_hibernating = true;
            }
        }
        return any_hibernating;
    }

    fn hasPendingShutdownWork(self: *const Server) bool {
        for (0..config.MAX_EGGS) |i| {
            if (self.eggs.states[i] == .hibernating or self.s3_hibernate_in_flight[i]) {
                return true;
            }
        }
        return false;
    }

    fn drainHibernatingOnShutdown(self: *Server) void {
        var polls: u32 = 0;
        while (polls < SHUTDOWN_DRAIN_MAX_POLLS) : (polls += 1) {
            if (self.cfg.isolation != .pool) {
                self.reapPoolOrProcess(egg_table.nowMs());
            }
            self.drainS3Completions();
            if (!self.hasPendingShutdownWork()) break;
            const ts = std.c.timespec{ .sec = 0, .nsec = @intCast(SHUTDOWN_DRAIN_POLL_NS) };
            _ = std.c.nanosleep(&ts, null);
        }
        assert(polls <= SHUTDOWN_DRAIN_MAX_POLLS);
    }

    pub fn destroy(self: *Server) void {
        self.upstream_pool.closeAll();
        self.peer_pool.closeAll();
        self.zygotes.terminateAll();
        const any_hibernating = self.hibernateWarmEggsForShutdown();
        if (any_hibernating or self.hasPendingShutdownWork()) {
            self.drainHibernatingOnShutdown();
        }
        self.workers.terminateAll();
        if (self.cfg.isolation != .pool) {
            self.eggs.terminateAll(self.io, self.cfg, self.allocator);
        }
        self.s3_worker.stop();
        self.s3_wake.deinit();
        self.hatch_timer.deinit();
        self.sweep_timer.deinit();
        self.loop.deinit();
        self.allocator.destroy(self);
    }

    pub fn run(self: *Server) !void {
        self.listen_tcp.accept(&self.loop, &self.accept_comp, Server, self, onAccept);
        self.sweep_timer.run(&self.loop, &self.sweep_comp, config.SWEEP_INTERVAL_MS, Server, self, onSweepTimer);
        if (self.s3_worker.active) {
            self.s3_wake_armed = true;
            self.s3_wake.wait(&self.loop, &self.s3_wake_comp, Server, self, onS3Wake);
        }
        try self.loop.run(.until_done);
    }

    fn onAccept(
        ud: ?*Server,
        loop: *xev.Loop,
        c: *xev.Completion,
        r: xev.AcceptError!xev.TCP,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        const self = ud.?;
        if (self.stop_flag.load(.acquire)) return .disarm;

        const client_tcp = r catch return .rearm;

        const idx = self.conn_pool.acquire() orelse {
            _ = std.c.close(client_tcp.fd);
            return .rearm;
        };

        assert(self.conn_states[idx] == .free);
        const conn = &self.conns[idx];
        conn.client_tcp = client_tcp;
        storage.setTcpNoDelay(client_tcp.fd);
        conn.client_open = true;
        conn.upstream_open = false;
        conn.upstream_reused = false;
        conn.is_peer_forward = false;
        conn.egg_idx = NO_EGG;
        conn.egg_gen = 0;
        conn.egg_counted = false;
        conn.has_parsed = false;
        conn.direct_keep_alive = false;
        conn.header_start_ms = egg_table.nowMs();
        conn.read_len = 0;
        conn.req_body_remaining = 0;
        conn.write_len = 0;
        conn.write_off = 0;
        conn.resp_len = 0;
        conn.resp_off = 0;
        conn.resp_head_parsed = false;
        conn.resp_framed = false;
        conn.resp_body_remaining = 0;
        conn.upstream_keep_alive = false;
        conn.client_keep_alive = false;
        conn.upstream_eof = false;
        conn.sent_any_resp = false;
        conn.is_direct_response = false;
        conn.keep_alive_count = 0;
        conn.is_sse = false;
        conn.ws_hibernated = false;
        conn.park_closing_upstream = false;
        conn.park_wake_pending = false;
        conn.pong_in_flight = false;
        conn.parked_egg_id_len = 0;
        conn.parked_path_len = 0;
        conn.wake_queue.reset();
        conn.last_keepalive_ms = 0;
        self.conn_last_io_ms[idx] = egg_table.nowMs();
        self.conn_states[idx] = .reading_client;

        conn.client_tcp.read(
            &self.loop,
            &conn.comp,
            .{ .slice = &conn.read_buf },
            Conn,
            conn,
            onClientRead,
        );
        return .rearm;
    }

    fn onClientRead(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        buf: xev.ReadBuffer,
        r: xev.ReadError!usize,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        _ = buf;
        const conn = ud.?;
        const self = conn.server;
        if (self.conn_states[conn.idx] == .closing) {
            self.tryFinishClosing(conn);
            return .disarm;
        }
        assert(self.conn_states[conn.idx] == .reading_client);

        const n = r catch {
            self.closeConn(conn);
            return .disarm;
        };
        if (n == 0) {
            self.closeConn(conn);
            return .disarm;
        }

        const now_ms = egg_table.nowMs();
        if (conn.read_len == 0) {
            conn.header_start_ms = now_ms;
        }
        conn.read_len += n;
        self.conn_last_io_ms[conn.idx] = now_ms;
        switch (http.parseRequest(conn.read_buf[0..conn.read_len])) {
            .incomplete => {
                if (conn.read_len >= conn.read_buf.len) {
                    self.sendErrorResponse(conn, 431, "Request Header Fields Too Large", "headers too large");
                    return .disarm;
                }
                conn.client_tcp.read(
                    &self.loop,
                    &conn.comp,
                    .{ .slice = conn.read_buf[conn.read_len..] },
                    Conn,
                    conn,
                    onClientRead,
                );
                return .disarm;
            },
            .invalid => {
                self.sendErrorResponse(conn, 400, "Bad Request", "invalid http request");
                return .disarm;
            },
            .payload_too_large => {
                self.sendErrorResponse(conn, 413, "Payload Too Large", "request body exceeds max limit");
                return .disarm;
            },
            .ok => |parsed| {
                conn.parsed = parsed;
                conn.has_parsed = true;
                conn.req_body_remaining = parsed.content_length - parsed.body_in_head;
                self.requests_total += 1;
                self.dispatchRequest(conn);
                return .disarm;
            },
        }
    }

    fn routeRequiresAuth(route: http.Route) bool {
        return switch (route) {
            .stats, .metrics, .list, .deploy, .hibernate, .alarm_set, .alarm_cancel, .migrate => true,
            .health, .egg, .not_found => false,
        };
    }

    fn isAuthorized(self: *const Server, req: http.ParsedRequest) bool {
        const expected = self.cfg.admin_token orelse return true;
        assert(expected.len > 0 and expected.len <= config.MAX_ADMIN_TOKEN_LEN);
        const provided = req.auth_bearer orelse return false;
        if (provided.len != expected.len) return false;
        var diff: u8 = 0;
        for (provided, expected) |a, b| diff |= a ^ b;
        return diff == 0;
    }

    fn dispatchRequest(self: *Server, conn: *Conn) void {
        if (routeRequiresAuth(conn.parsed.route)) {
            if (!self.isAuthorized(conn.parsed)) {
                self.sendErrorResponse(conn, 401, "Unauthorized", "unauthorized");
                return;
            }
            if (self.cfg.admin_token == null) {
                if (!config.isLoopbackHost(self.cfg.host)) {
                    self.sendErrorResponse(conn, 403, "Forbidden", "admin token required on non-loopback host");
                    return;
                }
                if (conn.parsed.has_origin or conn.parsed.cross_site_fetch) {
                    self.sendErrorResponse(conn, 403, "Forbidden", "cross-origin control request blocked");
                    return;
                }
            }
        }
        switch (conn.parsed.route) {
            .health => self.sendJson(conn, 200, "OK", "{\"ok\":true}"),
            .stats => {
                var body_buf: [768]u8 = undefined;
                const body = std.fmt.bufPrint(
                    &body_buf,
                    "{{\"active_eggs\":{d},\"max_eggs\":{d},\"active_conns\":{d},\"active_alarms\":{d},\"requests_total\":{d},\"spawns_total\":{d},\"hibernations_total\":{d},\"crashes_total\":{d},\"alarms_fired_total\":{d},\"s3_pulls_total\":{d},\"s3_pushes_total\":{d},\"s3_backups_total\":{d},\"peer_forwards_total\":{d},\"deploys_total\":{d}}}",
                    .{
                        self.eggs.pool.activeCount(),
                        config.MAX_EGGS,
                        self.conn_pool.activeCount(),
                        self.alarms.active_count,
                        self.requests_total,
                        self.eggs.spawns_total,
                        self.eggs.hibernations_total,
                        self.eggs.crashes_total,
                        self.alarms.fired_total,
                        self.eggs.s3_pulls_total,
                        self.eggs.s3_pushes_total,
                        self.eggs.s3_backups_total,
                        self.peer_forwards_total,
                        self.deploys_total,
                    },
                ) catch {
                    self.sendErrorResponse(conn, 500, "Internal Server Error", "format overflow");
                    return;
                };
                self.sendJson(conn, 200, "OK", body);
            },
            .metrics => self.handleMetrics(conn),
            .deploy => |query| self.handleDeploy(conn, query),
            .list => self.handleList(conn),
            .hibernate => |h| self.handleHibernate(conn, h.app_name, h.id),
            .alarm_set => |a| self.handleAlarmSet(conn, a.app_name, a.id, a.query),
            .alarm_cancel => |a| self.handleAlarmCancel(conn, a.app_name, a.id),
            .migrate => |m| self.handleMigrate(conn, m.app_name, m.id, m.query),
            .egg => |e| self.handleEggRoute(conn, e.app_name, e.id),
            .not_found => self.sendErrorResponse(conn, 404, "Not Found", "route not found"),
        }
    }

    fn handleMetrics(self: *Server, conn: *Conn) void {
        var body_buf: [2048]u8 = undefined;
        const body = std.fmt.bufPrint(
            &body_buf,
            \\# TYPE eggs_active_eggs gauge
            \\eggs_active_eggs {d}
            \\# TYPE eggs_active_conns gauge
            \\eggs_active_conns {d}
            \\# TYPE eggs_active_alarms gauge
            \\eggs_active_alarms {d}
            \\# TYPE eggs_requests_total counter
            \\eggs_requests_total {d}
            \\# TYPE eggs_spawns_total counter
            \\eggs_spawns_total {d}
            \\# TYPE eggs_hibernations_total counter
            \\eggs_hibernations_total {d}
            \\# TYPE eggs_crashes_total counter
            \\eggs_crashes_total {d}
            \\# TYPE eggs_alarms_fired_total counter
            \\eggs_alarms_fired_total {d}
            \\# TYPE eggs_s3_pulls_total counter
            \\eggs_s3_pulls_total {d}
            \\# TYPE eggs_s3_pushes_total counter
            \\eggs_s3_pushes_total {d}
            \\# TYPE eggs_s3_backups_total counter
            \\eggs_s3_backups_total {d}
            \\# TYPE eggs_peer_forwards_total counter
            \\eggs_peer_forwards_total {d}
            \\# TYPE eggs_deploys_total counter
            \\eggs_deploys_total {d}
            \\# TYPE eggs_evictions_total counter
            \\eggs_evictions_total {d}
            \\# TYPE eggs_zygote_claims_total counter
            \\eggs_zygote_claims_total {d}
            \\# TYPE eggs_lease_fences_total counter
            \\eggs_lease_fences_total {d}
            \\# TYPE eggs_upstream_pool_hits_total counter
            \\eggs_upstream_pool_hits_total {d}
            \\# TYPE eggs_upstream_pool_misses_total counter
            \\eggs_upstream_pool_misses_total {d}
            \\
        ,
            .{
                self.eggs.pool.activeCount(),
                self.conn_pool.activeCount(),
                self.alarms.active_count,
                self.requests_total,
                self.eggs.spawns_total,
                self.eggs.hibernations_total,
                self.eggs.crashes_total,
                self.alarms.fired_total,
                self.eggs.s3_pulls_total,
                self.eggs.s3_pushes_total,
                self.eggs.s3_backups_total,
                self.peer_forwards_total,
                self.deploys_total,
                self.eggs.evictions_total,
                self.eggs.zygote_claims_total,
                self.eggs.lease_fences_total,
                self.upstream_pool.hits_total,
                self.upstream_pool.misses_total,
            },
        ) catch {
            self.sendErrorResponse(conn, 500, "Internal Server Error", "metrics format overflow");
            return;
        };
        self.sendText(conn, 200, "OK", "text/plain; version=0.0.4; charset=utf-8", body);
    }

    fn handleDeploy(self: *Server, conn: *Conn, query: []const u8) void {
        const app_name = parseQueryParam(query, "app") orelse "default";
        const entry_path = parseQueryParam(query, "entry") orelse {
            self.sendErrorResponse(conn, 400, "Bad Request", "missing entry query param");
            return;
        };
        if (!http.isValidAppName(app_name) or entry_path.len == 0 or entry_path.len >= config.MAX_PATH_BYTES) {
            self.sendErrorResponse(conn, 400, "Bad Request", "invalid app name or entry path");
            return;
        }
        std.Io.Dir.cwd().access(self.io, entry_path, .{}) catch {
            self.sendErrorResponse(conn, 404, "Not Found", "entry file not found");
            return;
        };

        const app_i: u8 = if (self.cfg.findApp(app_name)) |existing|
            existing
        else blk: {
            if (self.cfg.app_count >= config.MAX_APPS) {
                self.sendErrorResponse(conn, 503, "Service Unavailable", "max apps reached");
                return;
            }
            const next_i = self.cfg.app_count;
            @memcpy(self.deployed_names[next_i][0..app_name.len], app_name);
            self.cfg.apps[next_i].name = self.deployed_names[next_i][0..app_name.len];
            self.cfg.app_count += 1;
            break :blk next_i;
        };

        @memcpy(self.deployed_entries[app_i][0..entry_path.len], entry_path);
        const stored_entry = self.deployed_entries[app_i][0..entry_path.len];
        self.cfg.apps[app_i].entry_path = stored_entry;
        if (app_i == 0) self.cfg.entry_path = stored_entry;

        // Rolling reload: invalidate standby zygotes/workers, hibernate idle eggs, mark busy eggs for reload.
        self.zygotes.invalidateApp(app_i);
        if (self.cfg.isolation == .pool) self.workers.invalidateApp(app_i);
        const reloading = self.triggerAppReload(app_i, egg_table.nowMs());

        self.deploys_total += 1;
        log.emit(self.cfg.node_id, "app_deploy", app_name, "-", "\"reloading\":{d}", .{reloading});

        var body_buf: [512]u8 = undefined;
        const body = std.fmt.bufPrint(
            &body_buf,
            "{{\"ok\":true,\"app\":\"{s}\",\"entry\":\"{s}\",\"reloading\":{d}}}",
            .{ app_name, stored_entry, reloading },
        ) catch "{\"ok\":true}";
        self.sendJson(conn, 200, "OK", body);
    }

    fn triggerAppReload(self: *Server, app_i: u8, now_ms: i64) u16 {
        var reloading: u16 = 0;
        for (0..config.MAX_EGGS) |i| {
            const egg_idx: u16 = @intCast(i);
            if (self.eggs.app_idx[egg_idx] != app_i) continue;
            switch (self.eggs.states[egg_idx]) {
                .warm => {
                    reloading += 1;
                    if (self.eggs.in_flight[egg_idx] == 0) {
                        self.hibernateEggSlot(egg_idx, now_ms);
                    } else {
                        self.eggs.reload_pending[egg_idx] = true;
                    }
                },
                .hatching => {
                    reloading += 1;
                    self.eggs.reload_pending[egg_idx] = true;
                },
                .free, .hibernating => {},
            }
        }
        return reloading;
    }

    fn handleList(self: *Server, conn: *Conn) void {
        var body_buf: [32768]u8 = undefined;
        var pos: usize = 0;
        const prefix = "{\"eggs\":[";
        const suffix = "]}";
        @memcpy(body_buf[pos .. pos + prefix.len], prefix);
        pos += prefix.len;

        var first = true;
        var entry_buf: [256]u8 = undefined;
        for (0..config.MAX_EGGS) |i| {
            const st = self.eggs.states[i];
            if (st == .free) continue;
            const app_name = self.cfg.apps[self.eggs.app_idx[i]].name;
            const entry = std.fmt.bufPrint(
                &entry_buf,
                "{{\"app\":\"{s}\",\"id\":\"{s}\",\"state\":\"{s}\",\"port\":{d},\"pid\":{d},\"epoch\":{d},\"in_flight\":{d}}}",
                .{
                    app_name,
                    self.eggs.getId(@intCast(i)),
                    @tagName(st),
                    self.eggs.ports[i],
                    self.eggs.pids[i],
                    self.eggs.epochs[i],
                    self.eggs.in_flight[i],
                },
            ) catch continue;
            const comma_len: usize = if (first) 0 else 1;
            if (pos + comma_len + entry.len + suffix.len > body_buf.len) break;
            if (!first) {
                body_buf[pos] = ',';
                pos += 1;
            }
            first = false;
            @memcpy(body_buf[pos .. pos + entry.len], entry);
            pos += entry.len;
        }

        @memcpy(body_buf[pos .. pos + suffix.len], suffix);
        pos += suffix.len;
        self.sendJson(conn, 200, "OK", body_buf[0..pos]);
    }

    fn handleHibernate(self: *Server, conn: *Conn, app_name: []const u8, id: []const u8) void {
        const app_i = self.cfg.findApp(app_name) orelse {
            self.sendErrorResponse(conn, 404, "Not Found", "unknown app");
            return;
        };
        const idx = self.eggs.findByKey(app_i, id) orelse {
            self.sendErrorResponse(conn, 404, "Not Found", "egg not found");
            return;
        };
        switch (self.eggs.states[idx]) {
            .free => self.sendErrorResponse(conn, 404, "Not Found", "egg not found"),
            .hatching, .hibernating => self.sendErrorResponse(conn, 409, "Conflict", "egg is transitioning"),
            .warm => {
                if (self.eggs.in_flight[idx] > 0) {
                    self.sendErrorResponse(conn, 409, "Conflict", "egg has in-flight requests");
                    return;
                }
                const now_ms = egg_table.nowMs();
                self.hibernateEggSlot(idx, now_ms);
                var body_buf: [256]u8 = undefined;
                const body = std.fmt.bufPrint(
                    &body_buf,
                    "{{\"ok\":true,\"app\":\"{s}\",\"id\":\"{s}\",\"state\":\"hibernating\"}}",
                    .{ app_name, id },
                ) catch "{\"ok\":true}";
                self.sendJson(conn, 200, "OK", body);
            },
        }
    }

    fn handleAlarmSet(
        self: *Server,
        conn: *Conn,
        app_name: []const u8,
        id: []const u8,
        query: []const u8,
    ) void {
        const app_i = self.cfg.findApp(app_name) orelse {
            self.sendErrorResponse(conn, 404, "Not Found", "unknown app");
            return;
        };
        const in_ms = parseInMs(query) orelse 0;
        const fire_at = alarm_mod.nowWallMs() +| in_ms;

        self.alarms.set(app_i, id, fire_at) catch {
            self.sendErrorResponse(conn, 503, "Service Unavailable", "alarm table full");
            return;
        };

        if (!self.cfg.s3Enabled()) {
            if (self.eggs.findByKey(app_i, id)) |egg_idx| {
                const egg_dir = self.eggs.getEggDir(egg_idx);
                if (egg_dir.len > 0) alarm_mod.writeAlarmFile(self.io, egg_dir, fire_at) catch {};
            }
        } else {
            self.submitPushAlarm(app_name, id, fire_at);
        }

        var body_buf: [256]u8 = undefined;
        const body = std.fmt.bufPrint(
            &body_buf,
            "{{\"ok\":true,\"app\":\"{s}\",\"id\":\"{s}\",\"fire_at_ms\":{d}}}",
            .{ app_name, id, fire_at },
        ) catch "{\"ok\":true}";
        self.sendJson(conn, 200, "OK", body);
    }

    fn handleAlarmCancel(self: *Server, conn: *Conn, app_name: []const u8, id: []const u8) void {
        const app_i = self.cfg.findApp(app_name) orelse {
            self.sendErrorResponse(conn, 404, "Not Found", "unknown app");
            return;
        };
        const canceled = self.alarms.cancel(app_i, id);
        if (self.eggs.findByKey(app_i, id)) |egg_idx| {
            alarm_mod.deleteAlarmFile(self.io, self.eggs.getEggDir(egg_idx));
        }
        if (self.cfg.s3Enabled()) {
            self.submitDeleteAlarm(app_name, id);
        }
        var body_buf: [128]u8 = undefined;
        const body = std.fmt.bufPrint(&body_buf, "{{\"ok\":true,\"canceled\":{}}}", .{canceled}) catch "{\"ok\":true}";
        self.sendJson(conn, 200, "OK", body);
    }

    fn handleMigrate(self: *Server, conn: *Conn, app_name: []const u8, id: []const u8, query: []const u8) void {
        const app_i = self.cfg.findApp(app_name) orelse {
            self.sendErrorResponse(conn, 404, "Not Found", "unknown app");
            return;
        };
        const idx = self.eggs.findByKey(app_i, id) orelse {
            self.sendErrorResponse(conn, 404, "Not Found", "egg not found");
            return;
        };
        if (self.eggs.states[idx] != .warm) {
            self.sendErrorResponse(conn, 409, "Conflict", "egg is not warm");
            return;
        }
        if (self.eggs.in_flight[idx] > 0) {
            self.sendErrorResponse(conn, 409, "Conflict", "egg has in-flight requests");
            return;
        }

        const mq = migration.parseMigrateQuery(query);
        const now_ms = egg_table.nowMs();
        const midx = self.migrations.begin(app_i, id, now_ms) catch {
            self.sendErrorResponse(conn, 503, "Service Unavailable", "migration table full");
            return;
        };
        defer self.migrations.clear(midx);

        self.migrations.advance(midx, .flushing);
        self.flushAndReleaseForMigration(idx, app_name, id, now_ms);
        self.migrations.advance(midx, .completed);

        var body_buf: [256]u8 = undefined;
        const to_reg = mq.target_region orelse self.cfg.region;
        const body = std.fmt.bufPrint(
            &body_buf,
            "{{\"ok\":true,\"migrated\":true,\"app\":\"{s}\",\"id\":\"{s}\",\"from_region\":\"{s}\",\"to_region\":\"{s}\"}}",
            .{ app_name, id, self.cfg.region, to_reg },
        ) catch "{\"ok\":true,\"migrated\":true}";
        self.sendJson(conn, 200, "OK", body);
    }

    fn syncAndClearLocalAlarmOnMigrate(self: *Server, egg_dir: []const u8, app_name: []const u8, id: []const u8) void {
        assert(self.cfg.s3Enabled());
        assert(id.len > 0);
        if (alarm_mod.readAlarmFile(self.io, egg_dir)) |fire_at| {
            storage.pushRemoteAlarm(self.io, self.allocator, self.cfg, app_name, id, fire_at) catch {};
            alarm_mod.deleteAlarmFile(self.io, egg_dir);
        }
    }

    fn flushAndReleaseForMigration(self: *Server, idx: u16, app_name: []const u8, id: []const u8, now_ms: i64) void {
        assert(idx < config.MAX_EGGS);
        assert(self.eggs.states[idx] != .free);
        const app_i = self.eggs.app_idx[idx];
        if (self.cfg.isolation == .pool) {
            if (self.cfg.s3Enabled()) {
                self.syncAndClearLocalAlarmOnMigrate(self.eggs.getEggDir(idx), app_name, id);
            }
            self.hibernateEggSlot(idx, now_ms);
            if (self.s3_hibernate_in_flight[idx]) {
                var polls: u32 = 0;
                while (polls < SHUTDOWN_DRAIN_MAX_POLLS and self.s3_hibernate_in_flight[idx]) : (polls += 1) {
                    self.drainS3Completions();
                    const ts = std.c.timespec{ .sec = 0, .nsec = @intCast(SHUTDOWN_DRAIN_POLL_NS) };
                    _ = std.c.nanosleep(&ts, null);
                }
            }
            if (self.cfg.s3Enabled()) {
                _ = self.alarms.cancel(app_i, id);
            }
            return;
        }
        const pid = self.eggs.pids[idx];
        const egg_dir = self.eggs.getEggDir(idx);
        const epoch = self.eggs.epochs[idx];
        var etag_buf: [storage.MAX_ETAG_LEN]u8 = undefined;
        const etag_slice = self.eggs.getEtag(idx);
        @memcpy(etag_buf[0..etag_slice.len], etag_slice);

        self.upstream_pool.closeForPort(self.eggs.ports[idx]);
        self.eggs.beginHibernate(idx, now_ms);
        if (!sendInternalPost(self.io, self.eggs.ports[idx], "/__eggs/hibernate", self.eggs.getInternalToken(idx))) {
            self.eggs.killSlot(idx, .TERM);
        }
        if (pid > 0) {
            var status: c_int = 0;
            var spins: usize = 0;
            while (spins < 100) : (spins += 1) {
                if (std.c.waitpid(pid, &status, std.c.W.NOHANG) > 0) break;
                var ts: std.c.timespec = .{ .sec = 0, .nsec = 10_000_000 };
                _ = std.c.nanosleep(&ts, null);
            }
        }
        if (self.cfg.s3Enabled()) {
            self.syncAndClearLocalAlarmOnMigrate(egg_dir, app_name, id);
            _ = self.alarms.cancel(app_i, id);
            var db_buf: [config.MAX_PATH_BYTES]u8 = undefined;
            if (std.fmt.bufPrint(&db_buf, "{s}/egg.db", .{egg_dir})) |db_path| {
                storage.pushSnapshot(self.io, self.allocator, self.cfg, app_name, id, db_path, epoch) catch {};
                self.eggs.s3_pushes_total += 1;
            } else |_| {}
            storage.releaseRemoteLease(self.io, self.allocator, self.cfg, app_name, id, epoch, etag_buf[0..etag_slice.len], now_ms);
        }
        self.eggs.hibernations_total += 1;
        self.eggs.clearSlot(idx);
    }

    fn handleEggRoute(self: *Server, conn: *Conn, app_name: []const u8, id: []const u8) void {
        const app_i = self.cfg.findApp(app_name) orelse {
            self.sendErrorResponse(conn, 404, "Not Found", "unknown app");
            return;
        };

        const now_ms = egg_table.nowMs();
        if (self.eggs.findByKey(app_i, id)) |idx| {
            switch (self.eggs.states[idx]) {
                .free => unreachable,
                .hibernating => {
                    self.sendErrorResponse(conn, 503, "Service Unavailable", "egg is hibernating, retry shortly");
                },
                .hatching => {
                    conn.egg_idx = idx;
                    conn.egg_gen = self.eggs.slot_gen[idx];
                    self.conn_states[conn.idx] = .waiting_hatch;
                },
                .warm => {
                    conn.egg_idx = idx;
                    conn.egg_gen = self.eggs.slot_gen[idx];
                    self.startEggForward(conn);
                },
            }
            return;
        }

        if (!conn.parsed.forwarded) {
            if (migration.parseRegionHint(conn.parsed.region_hint, conn.parsed.target)) |hint| {
                if (!std.mem.eql(u8, hint, self.cfg.region)) {
                    if (self.cfg.findRegionPeer(hint)) |rp| {
                        const target_peer = if (self.cfg.s3Enabled()) blk: {
                            if (storage.lookupPeerOwner(self.io, self.allocator, self.cfg, app_name, id, alarm_mod.nowWallMs())) |found| {
                                if (self.cfg.isPeerAllowed(found.hostSlice(), found.port)) break :blk found;
                            }
                            break :blk regionPeerToOwner(rp);
                        } else regionPeerToOwner(rp);
                        self.startPeerForward(conn, app_name, id, target_peer);
                        return;
                    }
                }
            }
        }

        self.evictLruIfFull(now_ms);
        const idx = self.eggs.allocateSlot(app_i, id, self.cfg.base_egg_port, now_ms) orelse {
            self.sendErrorResponse(conn, 503, "Service Unavailable", "max eggs capacity reached");
            return;
        };

        if (self.s3_worker.active) {
            self.beginAsyncS3Hatch(idx, now_ms) catch |err| {
                log.emit(self.cfg.node_id, "egg_hatch_error", app_name, id, "\"err\":\"{s}\"", .{@errorName(err)});
                self.eggs.clearSlot(idx);
                if (err == error.StorageQuotaExceeded) {
                    self.sendErrorResponse(conn, 507, "Insufficient Storage", "max stored eggs quota exceeded");
                } else {
                    self.sendErrorResponse(conn, 500, "Internal Server Error", "failed to hatch egg");
                }
                return;
            };
            conn.egg_idx = idx;
            conn.egg_gen = self.eggs.slot_gen[idx];
            self.conn_states[conn.idx] = .waiting_hatch;
            self.scheduleHatchProbe();
            return;
        }

        const outcome = self.hatchOrClaimEgg(idx, now_ms) catch |err| {
            log.emit(self.cfg.node_id, "egg_hatch_error", app_name, id, "\"err\":\"{s}\"", .{@errorName(err)});
            self.eggs.clearSlot(idx);
            if (err == storage.StorageError.LeaseConflict) {
                self.sendErrorResponse(conn, 409, "Conflict", "remote lease conflict");
            } else if (err == error.StorageQuotaExceeded) {
                self.sendErrorResponse(conn, 507, "Insufficient Storage", "max stored eggs quota exceeded");
            } else {
                self.sendErrorResponse(conn, 500, "Internal Server Error", "failed to hatch egg");
            }
            return;
        };

        switch (outcome) {
            .spawned => {
                conn.egg_idx = idx;
                conn.egg_gen = self.eggs.slot_gen[idx];
                if (self.eggs.states[idx] == .warm) {
                    self.wakeParkedSseForEgg(idx);
                    self.startEggForward(conn);
                } else {
                    self.conn_states[conn.idx] = .waiting_hatch;
                    self.scheduleHatchProbe();
                }
            },
            .owned_by_peer => |peer| {
                self.eggs.clearSlot(idx);
                if (conn.parsed.forwarded) {
                    self.sendErrorResponse(conn, 508, "Loop Detected", "cross-node forwarding loop");
                    return;
                }
                self.startPeerForward(conn, app_name, id, peer);
            },
        }
    }

    fn startPeerForward(
        self: *Server,
        conn: *Conn,
        app_name: []const u8,
        egg_id: []const u8,
        peer: storage.PeerOwner,
    ) void {
        const want_peer_ka = !conn.parsed.is_websocket and !conn.parsed.wants_sse;
        const req_len = http.buildPeerForwardRequestMode(
            &conn.write_buf,
            conn.parsed,
            conn.read_buf[0..conn.read_len],
            want_peer_ka,
        ) catch {
            self.sendErrorResponse(conn, 413, "Payload Too Large", "request head exceeds forward buffer");
            return;
        };

        if (!self.cfg.isPeerAllowed(peer.hostSlice(), peer.port)) {
            self.sendErrorResponse(conn, 502, "Bad Gateway", "peer not allowed");
            return;
        }
        const addr = storage.resolveHostPort(peer.hostSlice(), peer.port) catch {
            self.sendErrorResponse(conn, 502, "Bad Gateway", "peer resolve failed");
            return;
        };
        if (storage.isForbiddenPeerIp(addr)) {
            self.sendErrorResponse(conn, 502, "Bad Gateway", "peer address forbidden");
            return;
        }
        var reused = false;
        const upstream = blk: {
            if (want_peer_ka) {
                if (self.peer_pool.acquire(addr)) |pooled| {
                    reused = true;
                    break :blk pooled;
                }
            }
            break :blk xev.TCP.init(addr) catch {
                self.sendErrorResponse(conn, 502, "Bad Gateway", "peer socket init failed");
                return;
            };
        };
        if (!reused) storage.setTcpNoDelay(upstream.fd);

        self.peer_forwards_total += 1;
        log.emit(self.cfg.node_id, "peer_forward", app_name, egg_id, "\"peer\":\"{s}:{d}\"", .{ peer.hostSlice(), peer.port });

        conn.egg_idx = NO_EGG;
        conn.egg_gen = 0;
        conn.egg_counted = false;
        conn.is_peer_forward = true;
        conn.peer_addr = addr;
        conn.upstream_tcp = upstream;
        conn.upstream_open = true;
        conn.upstream_reused = reused;
        conn.write_len = req_len;
        conn.write_off = 0;
        conn.resp_len = 0;
        conn.resp_off = 0;
        conn.resp_head_parsed = false;
        conn.resp_framed = false;
        conn.resp_body_remaining = 0;
        conn.upstream_keep_alive = false;
        conn.client_keep_alive = false;
        conn.upstream_eof = false;
        conn.sent_any_resp = false;
        conn.is_direct_response = false;

        if (reused) {
            self.conn_states[conn.idx] = .writing_upstream;
            conn.upstream_tcp.write(
                &self.loop,
                &conn.comp,
                .{ .slice = conn.write_buf[0..conn.write_len] },
                Conn,
                conn,
                onUpstreamWrite,
            );
            return;
        }
        self.conn_states[conn.idx] = .connecting_upstream;
        conn.upstream_tcp.connect(&self.loop, &conn.comp, addr, Conn, conn, onUpstreamConnect);
    }

    fn buildEggForwardReq(self: *Server, conn: *Conn, egg_idx: u16, want_up_ka: bool) error{BufferTooSmall}!usize {
        if (self.cfg.isolation == .pool) {
            return http.buildPoolForwardRequestMode(&conn.write_buf, conn.parsed, conn.read_buf[0..conn.read_len], self.eggs.getEggDir(egg_idx), want_up_ka);
        }
        return http.buildForwardRequestMode(&conn.write_buf, conn.parsed, conn.read_buf[0..conn.read_len], want_up_ka);
    }

    fn retryStalePooledUpstream(self: *Server, conn: *Conn) bool {
        if (!conn.upstream_reused or conn.sent_any_resp or conn.req_body_remaining > 0) return false;
        if (conn.is_peer_forward) {
            const addr = conn.peer_addr;
            const fresh = xev.TCP.init(addr) catch return false;
            storage.setTcpNoDelay(fresh.fd);
            const req_len = http.buildPeerForwardRequestMode(&conn.write_buf, conn.parsed, conn.read_buf[0..conn.read_len], true) catch {
                _ = std.c.close(fresh.fd);
                return false;
            };
            _ = std.c.close(conn.upstream_tcp.fd);
            conn.upstream_tcp = fresh;
            conn.upstream_open = true;
            conn.upstream_reused = false;
            conn.write_len = req_len;
            conn.write_off = 0;
            conn.resp_len = 0;
            conn.resp_off = 0;
            conn.resp_head_parsed = false;
            conn.resp_framed = false;
            conn.resp_body_remaining = 0;
            conn.upstream_keep_alive = false;
            conn.client_keep_alive = false;
            self.conn_states[conn.idx] = .connecting_upstream;
            conn.upstream_tcp.connect(&self.loop, &conn.comp, addr, Conn, conn, onUpstreamConnect);
            return true;
        }
        const egg_idx = conn.egg_idx;
        if (egg_idx >= config.MAX_EGGS or self.eggs.states[egg_idx] != .warm) return false;

        const port = self.eggs.ports[egg_idx];
        const addr = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return false;
        const fresh = xev.TCP.init(addr) catch return false;
        storage.setTcpNoDelay(fresh.fd);
        const req_len = self.buildEggForwardReq(conn, egg_idx, true) catch {
            _ = std.c.close(fresh.fd);
            return false;
        };

        _ = std.c.close(conn.upstream_tcp.fd);
        conn.upstream_tcp = fresh;
        conn.upstream_open = true;
        conn.upstream_reused = false;
        conn.write_len = req_len;
        conn.write_off = 0;
        conn.resp_len = 0;
        conn.resp_off = 0;
        conn.resp_head_parsed = false;
        conn.resp_framed = false;
        conn.resp_body_remaining = 0;
        conn.upstream_keep_alive = false;
        conn.client_keep_alive = false;
        self.conn_states[conn.idx] = .connecting_upstream;
        conn.upstream_tcp.connect(&self.loop, &conn.comp, addr, Conn, conn, onUpstreamConnect);
        return true;
    }

    fn startEggForward(self: *Server, conn: *Conn) void {
        const egg_idx = conn.egg_idx;
        assert(egg_idx < config.MAX_EGGS);
        assert(self.eggs.states[egg_idx] == .warm);
        assert(!conn.upstream_open and !conn.park_closing_upstream);
        assert(conn.comp.state() != .active);

        const want_up_ka = !conn.parsed.is_websocket and !conn.parsed.wants_sse;
        const req_len = self.buildEggForwardReq(conn, egg_idx, want_up_ka) catch {
            self.sendErrorResponse(conn, 413, "Payload Too Large", "request head exceeds forward buffer");
            return;
        };

        const port = self.eggs.ports[egg_idx];
        const addr = std.Io.net.IpAddress.parse("127.0.0.1", port) catch {
            self.sendErrorResponse(conn, 500, "Internal Server Error", "invalid loopback address");
            return;
        };

        var reused = false;
        const upstream = blk: {
            if (want_up_ka) {
                if (self.upstream_pool.acquire(port, self.eggs.epochs[egg_idx])) |pooled| {
                    reused = true;
                    break :blk pooled;
                }
            }
            break :blk xev.TCP.init(addr) catch {
                self.sendErrorResponse(conn, 502, "Bad Gateway", "upstream socket init failed");
                return;
            };
        };
        if (!reused) storage.setTcpNoDelay(upstream.fd);

        self.eggs.in_flight[egg_idx] += 1;
        self.eggs.last_active_ms[egg_idx] = egg_table.nowMs();
        conn.egg_counted = true;
        conn.is_sse = conn.parsed.wants_sse;
        conn.ws_hibernated = false;
        conn.parked_app_idx = self.eggs.app_idx[egg_idx];
        const eid = self.eggs.getId(egg_idx);
        @memcpy(conn.parked_egg_id[0..eid.len], eid);
        conn.parked_egg_id_len = @intCast(eid.len);
        const fpath = switch (conn.parsed.route) {
            .egg => |e| e.forward_path,
            else => "/",
        };
        const plen = @min(fpath.len, conn.parked_path.len);
        @memcpy(conn.parked_path[0..plen], fpath[0..plen]);
        conn.parked_path_len = @intCast(plen);
        conn.upstream_tcp = upstream;
        conn.upstream_open = true;
        conn.upstream_reused = reused;
        conn.is_peer_forward = false;
        conn.write_len = req_len;
        conn.write_off = 0;
        conn.resp_len = 0;
        conn.resp_off = 0;
        conn.resp_head_parsed = false;
        conn.resp_framed = false;
        conn.resp_body_remaining = 0;
        conn.upstream_keep_alive = false;
        conn.client_keep_alive = false;
        conn.upstream_eof = false;
        conn.sent_any_resp = false;
        conn.is_direct_response = false;

        if (reused) {
            self.conn_states[conn.idx] = .writing_upstream;
            conn.upstream_tcp.write(
                &self.loop,
                &conn.comp,
                .{ .slice = conn.write_buf[0..conn.write_len] },
                Conn,
                conn,
                onUpstreamWrite,
            );
            return;
        }
        self.conn_states[conn.idx] = .connecting_upstream;
        conn.upstream_tcp.connect(&self.loop, &conn.comp, addr, Conn, conn, onUpstreamConnect);
    }

    fn onUpstreamConnect(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        r: xev.ConnectError!void,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        const conn = ud.?;
        const self = conn.server;
        if (self.conn_states[conn.idx] == .closing) {
            self.tryFinishClosing(conn);
            return .disarm;
        }
        assert(self.conn_states[conn.idx] == .connecting_upstream);

        r catch {
            self.sendErrorResponse(conn, 502, "Bad Gateway", "upstream connect failed");
            return .disarm;
        };

        self.conn_states[conn.idx] = .writing_upstream;
        conn.upstream_tcp.write(
            &self.loop,
            &conn.comp,
            .{ .slice = conn.write_buf[0..conn.write_len] },
            Conn,
            conn,
            onUpstreamWrite,
        );
        return .disarm;
    }

    fn onUpstreamWrite(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        buf: xev.WriteBuffer,
        r: xev.WriteError!usize,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        _ = buf;
        const conn = ud.?;
        const self = conn.server;
        if (self.conn_states[conn.idx] == .closing) {
            self.tryFinishClosing(conn);
            return .disarm;
        }
        assert(self.conn_states[conn.idx] == .writing_upstream);

        const n = r catch {
            if (self.retryStalePooledUpstream(conn)) return .disarm;
            self.sendErrorResponse(conn, 502, "Bad Gateway", "upstream write failed");
            return .disarm;
        };
        conn.write_off += n;
        if (conn.write_off < conn.write_len) {
            conn.upstream_tcp.write(
                &self.loop,
                &conn.comp,
                .{ .slice = conn.write_buf[conn.write_off..conn.write_len] },
                Conn,
                conn,
                onUpstreamWrite,
            );
            return .disarm;
        }

        if (conn.parsed.is_websocket) {
            self.enterTunnel(conn);
            return .disarm;
        }

        if (conn.req_body_remaining > 0) {
            self.armStreamReqRead(conn);
            return .disarm;
        }

        self.armUpstreamRead(conn);
        return .disarm;
    }

    fn armStreamReqRead(self: *Server, conn: *Conn) void {
        assert(conn.req_body_remaining > 0);
        self.conn_states[conn.idx] = .streaming_req_body;
        const to_read = @min(conn.req_body_remaining, conn.read_buf.len);
        conn.client_tcp.read(
            &self.loop,
            &conn.comp,
            .{ .slice = conn.read_buf[0..to_read] },
            Conn,
            conn,
            onStreamReqRead,
        );
    }

    fn onStreamReqRead(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        buf: xev.ReadBuffer,
        r: xev.ReadError!usize,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        _ = buf;
        const conn = ud.?;
        const self = conn.server;
        if (self.conn_states[conn.idx] == .closing) {
            self.tryFinishClosing(conn);
            return .disarm;
        }
        assert(self.conn_states[conn.idx] == .streaming_req_body);

        const n = r catch {
            self.closeConn(conn);
            return .disarm;
        };
        if (n == 0) {
            self.sendErrorResponse(conn, 400, "Bad Request", "unexpected EOF in request body");
            return .disarm;
        }

        conn.req_body_remaining -= n;
        conn.write_off = 0;
        conn.write_len = n;
        self.conn_states[conn.idx] = .writing_req_body;
        conn.upstream_tcp.write(
            &self.loop,
            &conn.comp,
            .{ .slice = conn.read_buf[0..n] },
            Conn,
            conn,
            onStreamReqWrite,
        );
        return .disarm;
    }

    fn onStreamReqWrite(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        buf: xev.WriteBuffer,
        r: xev.WriteError!usize,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        _ = buf;
        const conn = ud.?;
        const self = conn.server;
        if (self.conn_states[conn.idx] == .closing) {
            self.tryFinishClosing(conn);
            return .disarm;
        }
        assert(self.conn_states[conn.idx] == .writing_req_body);

        const n = r catch {
            self.sendErrorResponse(conn, 502, "Bad Gateway", "upstream body write failed");
            return .disarm;
        };
        conn.write_off += n;
        if (conn.write_off < conn.write_len) {
            conn.upstream_tcp.write(
                &self.loop,
                &conn.comp,
                .{ .slice = conn.read_buf[conn.write_off..conn.write_len] },
                Conn,
                conn,
                onStreamReqWrite,
            );
            return .disarm;
        }

        if (conn.req_body_remaining > 0) {
            self.armStreamReqRead(conn);
            return .disarm;
        }

        self.armUpstreamRead(conn);
        return .disarm;
    }

    fn armUpstreamRead(self: *Server, conn: *Conn) void {
        self.conn_states[conn.idx] = .reading_upstream;
        const read_slice = if (!conn.resp_head_parsed)
            conn.write_buf[conn.resp_len .. conn.write_buf.len - http.CONNECTION_CLOSE_HDR.len]
        else if (conn.resp_framed) blk: {
            assert(conn.resp_body_remaining > 0);
            conn.resp_len = 0;
            break :blk conn.write_buf[0..@min(conn.write_buf.len, conn.resp_body_remaining)];
        } else blk: {
            conn.resp_len = 0;
            break :blk conn.write_buf[0..];
        };
        conn.upstream_tcp.read(
            &self.loop,
            &conn.comp,
            .{ .slice = read_slice },
            Conn,
            conn,
            onUpstreamRead,
        );
    }

    fn finishResponseHeadParse(self: *Server, conn: *Conn, rh: http.ParsedResponseHead) void {
        conn.resp_head_parsed = true;
        if (rh.is_sse) conn.is_sse = true;
        if (!rh.chunked and !conn.is_sse and rh.status_code != 101 and rh.content_length != null) {
            const cl = rh.content_length.?;
            const body_in_head = conn.resp_len - rh.header_end;
            if (body_in_head <= cl) {
                conn.resp_framed = true;
                conn.resp_body_remaining = cl - body_in_head;
                const is_local_warm = conn.egg_idx < config.MAX_EGGS and self.eggs.states[conn.egg_idx] == .warm;
                const is_peer_ka = conn.is_peer_forward and !conn.parsed.is_websocket and !conn.is_sse;
                const can_pool = !rh.connection_close and (is_local_warm or is_peer_ka);
                conn.upstream_keep_alive = can_pool;
                conn.client_keep_alive = conn.parsed.keep_alive and !rh.connection_close and conn.keep_alive_count < config.MAX_KEEP_ALIVE_REQS;
                if (!conn.client_keep_alive) {
                    conn.resp_len = http.injectConnectionClose(&conn.write_buf, conn.resp_len);
                }
                return;
            }
        }
        conn.resp_framed = false;
        conn.upstream_keep_alive = false;
        conn.client_keep_alive = false;
        conn.resp_len = http.injectConnectionClose(&conn.write_buf, conn.resp_len);
    }

    fn onUpstreamRead(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        buf: xev.ReadBuffer,
        r: xev.ReadError!usize,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        _ = buf;
        const conn = ud.?;
        const self = conn.server;
        if (self.conn_states[conn.idx] == .closing) {
            self.tryFinishClosing(conn);
            return .disarm;
        }
        if (self.conn_states[conn.idx] == .parking_ws_sse) {
            self.tryFinishParking(conn);
            return .disarm;
        }
        if (self.conn_states[conn.idx] != .reading_upstream) return .disarm;

        const n = r catch |err| switch (err) {
            error.EOF => 0,
            else => {
                if (!conn.sent_any_resp) {
                    if (self.retryStalePooledUpstream(conn)) return .disarm;
                    self.sendErrorResponse(conn, 502, "Bad Gateway", "upstream read failed");
                    return .disarm;
                }
                self.closeConn(conn);
                return .disarm;
            },
        };

        if (n == 0) {
            conn.upstream_eof = true;
            if (!conn.sent_any_resp) {
                if (self.retryStalePooledUpstream(conn)) return .disarm;
                self.sendErrorResponse(conn, 502, "Bad Gateway", "empty response from egg");
            } else {
                self.closeConn(conn);
            }
            return .disarm;
        }

        if (!conn.resp_head_parsed) {
            conn.resp_len += n;
            const is_head = std.mem.eql(u8, conn.parsed.method, "HEAD");
            switch (http.parseResponseHead(conn.write_buf[0..conn.resp_len], is_head)) {
                .incomplete => {
                    if (conn.resp_len < conn.write_buf.len - http.CONNECTION_CLOSE_HDR.len) {
                        self.armUpstreamRead(conn);
                        return .disarm;
                    }
                    conn.resp_head_parsed = true;
                    conn.resp_framed = false;
                    conn.upstream_keep_alive = false;
                    conn.client_keep_alive = false;
                    conn.resp_len = http.injectConnectionClose(&conn.write_buf, conn.resp_len);
                },
                .invalid => {
                    if (self.retryStalePooledUpstream(conn)) return .disarm;
                    self.sendErrorResponse(conn, 502, "Bad Gateway", "invalid response from egg");
                    return .disarm;
                },
                .ok => |rh| self.finishResponseHeadParse(conn, rh),
            }
        } else {
            conn.resp_len = n;
            if (conn.resp_framed) {
                assert(n <= conn.resp_body_remaining);
                conn.resp_body_remaining -= n;
            }
        }

        assert(conn.resp_len <= conn.write_buf.len);
        conn.resp_off = 0;
        self.conn_states[conn.idx] = .writing_client;
        conn.client_tcp.write(
            &self.loop,
            &conn.comp,
            .{ .slice = conn.write_buf[0..conn.resp_len] },
            Conn,
            conn,
            onClientWrite,
        );
        return .disarm;
    }

    fn completeFramedProxiedResponse(self: *Server, conn: *Conn) void {
        assert(conn.resp_framed and conn.resp_body_remaining == 0);
        if (conn.upstream_open) {
            if (conn.is_peer_forward) {
                if (conn.upstream_keep_alive) {
                    self.peer_pool.release(conn.peer_addr, conn.upstream_tcp, egg_table.nowMs());
                } else {
                    _ = std.c.close(conn.upstream_tcp.fd);
                }
                conn.is_peer_forward = false;
            } else {
                const gen_ok = conn.egg_idx < config.MAX_EGGS and
                    conn.egg_gen == self.eggs.slot_gen[conn.egg_idx] and
                    self.eggs.states[conn.egg_idx] == .warm;
                if (conn.upstream_keep_alive and gen_ok) {
                    self.upstream_pool.release(self.eggs.ports[conn.egg_idx], self.eggs.epochs[conn.egg_idx], conn.upstream_tcp, egg_table.nowMs());
                } else {
                    _ = std.c.close(conn.upstream_tcp.fd);
                }
            }
            conn.upstream_open = false;
            conn.upstream_reused = false;
        }
        const can_ka = conn.client_keep_alive and
            conn.client_open and
            conn.req_body_remaining == 0 and
            conn.has_parsed and
            conn.read_len == conn.parsed.header_end + conn.parsed.body_in_head;
        self.releaseEggRef(conn);
        if (can_ka) {
            self.reuseKeepAliveConn(conn);
        } else {
            self.closeConn(conn);
        }
    }

    fn onClientWrite(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        buf: xev.WriteBuffer,
        r: xev.WriteError!usize,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        _ = buf;
        const conn = ud.?;
        const self = conn.server;
        if (self.conn_states[conn.idx] == .closing) {
            self.tryFinishClosing(conn);
            return .disarm;
        }
        assert(self.conn_states[conn.idx] == .writing_client);

        const n = r catch {
            self.closeConn(conn);
            return .disarm;
        };
        conn.resp_off += n;
        if (conn.resp_off < conn.resp_len) {
            conn.client_tcp.write(
                &self.loop,
                &conn.comp,
                .{ .slice = conn.write_buf[conn.resp_off..conn.resp_len] },
                Conn,
                conn,
                onClientWrite,
            );
            return .disarm;
        }

        conn.sent_any_resp = true;
        if (conn.is_direct_response) {
            if (conn.direct_keep_alive and conn.client_open) {
                self.reuseKeepAliveConn(conn);
            } else {
                self.closeConn(conn);
            }
            return .disarm;
        }

        if (conn.resp_framed and conn.resp_body_remaining == 0) {
            self.completeFramedProxiedResponse(conn);
            return .disarm;
        }

        if (conn.upstream_eof) {
            self.closeConn(conn);
            return .disarm;
        }

        self.armUpstreamRead(conn);
        return .disarm;
    }

    // ── WebSocket bidirectional passthrough ───────────────────────────

    fn enterTunnel(self: *Server, conn: *Conn) void {
        self.conn_states[conn.idx] = .tunneling;
        conn.client_tcp.read(
            &self.loop,
            &conn.comp,
            .{ .slice = &conn.read_buf },
            Conn,
            conn,
            onTunnelClientRead,
        );
        conn.upstream_tcp.read(
            &self.loop,
            &conn.up_comp,
            .{ .slice = &conn.write_buf },
            Conn,
            conn,
            onTunnelUpstreamRead,
        );
    }

    fn onTunnelClientRead(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        buf: xev.ReadBuffer,
        r: xev.ReadError!usize,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        _ = buf;
        const conn = ud.?;
        const self = conn.server;
        if (self.conn_states[conn.idx] == .parked_ws_sse or self.conn_states[conn.idx] == .parking_ws_sse) {
            return self.handleParkedWsRead(conn, r);
        }
        if (self.conn_states[conn.idx] != .tunneling) return .disarm;

        const n = r catch {
            self.closeConn(conn);
            return .disarm;
        };
        if (n == 0) {
            self.closeConn(conn);
            return .disarm;
        }

        self.conn_last_io_ms[conn.idx] = egg_table.nowMs();
        if (conn.egg_idx < config.MAX_EGGS) {
            self.eggs.last_active_ms[conn.egg_idx] = self.conn_last_io_ms[conn.idx];
        }
        conn.write_off = 0;
        conn.write_len = n;
        conn.upstream_tcp.write(
            &self.loop,
            &conn.comp,
            .{ .slice = conn.read_buf[0..n] },
            Conn,
            conn,
            onTunnelUpstreamWrite,
        );
        return .disarm;
    }

    fn onTunnelUpstreamWrite(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        buf: xev.WriteBuffer,
        r: xev.WriteError!usize,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        _ = buf;
        const conn = ud.?;
        const self = conn.server;
        if (self.conn_states[conn.idx] != .tunneling) return .disarm;

        const n = r catch {
            self.closeConn(conn);
            return .disarm;
        };
        conn.write_off += n;
        if (conn.write_off < conn.write_len) {
            conn.upstream_tcp.write(
                &self.loop,
                &conn.comp,
                .{ .slice = conn.read_buf[conn.write_off..conn.write_len] },
                Conn,
                conn,
                onTunnelUpstreamWrite,
            );
            return .disarm;
        }
        self.conn_last_io_ms[conn.idx] = egg_table.nowMs();
        if (conn.egg_idx < config.MAX_EGGS) {
            self.eggs.last_active_ms[conn.egg_idx] = self.conn_last_io_ms[conn.idx];
        }

        conn.client_tcp.read(
            &self.loop,
            &conn.comp,
            .{ .slice = &conn.read_buf },
            Conn,
            conn,
            onTunnelClientRead,
        );
        return .disarm;
    }

    fn onTunnelUpstreamRead(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        buf: xev.ReadBuffer,
        r: xev.ReadError!usize,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        _ = buf;
        const conn = ud.?;
        const self = conn.server;
        if (self.conn_states[conn.idx] == .closing) {
            self.tryFinishClosing(conn);
            return .disarm;
        }
        if (self.conn_states[conn.idx] == .parking_ws_sse) {
            self.tryFinishParking(conn);
            return .disarm;
        }
        if (self.conn_states[conn.idx] != .tunneling) return .disarm;

        const n = r catch {
            self.closeConn(conn);
            return .disarm;
        };
        if (n == 0) {
            self.closeConn(conn);
            return .disarm;
        }

        if (conn.egg_idx < config.MAX_EGGS) {
            self.eggs.last_active_ms[conn.egg_idx] = egg_table.nowMs();
        }
        self.conn_last_io_ms[conn.idx] = egg_table.nowMs();
        conn.resp_off = 0;
        conn.resp_len = n;
        conn.client_tcp.write(
            &self.loop,
            &conn.up_comp,
            .{ .slice = conn.write_buf[0..n] },
            Conn,
            conn,
            onTunnelClientWrite,
        );
        return .disarm;
    }

    fn onTunnelClientWrite(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        buf: xev.WriteBuffer,
        r: xev.WriteError!usize,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        _ = buf;
        const conn = ud.?;
        const self = conn.server;
        if (self.conn_states[conn.idx] != .tunneling) return .disarm;

        const n = r catch {
            self.closeConn(conn);
            return .disarm;
        };
        conn.resp_off += n;
        if (conn.resp_off < conn.resp_len) {
            conn.client_tcp.write(
                &self.loop,
                &conn.up_comp,
                .{ .slice = conn.write_buf[conn.resp_off..conn.resp_len] },
                Conn,
                conn,
                onTunnelClientWrite,
            );
            return .disarm;
        }

        conn.upstream_tcp.read(
            &self.loop,
            &conn.up_comp,
            .{ .slice = &conn.write_buf },
            Conn,
            conn,
            onTunnelUpstreamRead,
        );
        return .disarm;
    }

    fn sweepWsSseHibernation(self: *Server, now_ms: i64) void {
        if (self.cfg.ws_hibernate_idle_ms <= 0) return;
        for (0..config.MAX_CONNS) |i| {
            const st = self.conn_states[i];
            const conn = &self.conns[i];
            if (st == .tunneling or (st == .reading_upstream and conn.is_sse and conn.sent_any_resp)) {
                if (conn.egg_idx < config.MAX_EGGS and
                    now_ms - self.conn_last_io_ms[i] >= self.cfg.ws_hibernate_idle_ms)
                {
                    self.parkWsSseConn(conn, now_ms);
                }
            } else if (st == .parked_ws_sse and conn.is_sse and !conn.parsed.is_websocket) {
                if (!conn.pong_in_flight and conn.pong_comp.state() != .active and
                    now_ms - conn.last_keepalive_ms >= config.WS_HIBERNATE_KEEPALIVE_MS)
                {
                    conn.last_keepalive_ms = now_ms;
                    conn.pong_in_flight = true;
                    conn.client_tcp.write(
                        &self.loop,
                        &conn.pong_comp,
                        .{ .slice = ws_sse.SSE_KEEPALIVE_COMMENT },
                        Conn,
                        conn,
                        onParkedPongWrite,
                    );
                }
            } else if (st == .waking_ws_sse and conn.egg_idx == NO_EGG) {
                self.wakeParkedWsSse(conn);
            }
        }
    }

    fn parkWsSseConn(self: *Server, conn: *Conn, now_ms: i64) void {
        assert(conn.client_open and conn.upstream_open);
        assert(conn.parked_egg_id_len > 0);
        self.conn_states[conn.idx] = .parking_ws_sse;
        conn.ws_hibernated = true;
        conn.park_closing_upstream = true;
        conn.park_wake_pending = false;
        conn.read_len = 0;
        conn.wake_queue.reset();
        conn.last_keepalive_ms = now_ms;

        _ = std.c.shutdown(conn.upstream_tcp.fd, std.c.SHUT.RDWR);
        conn.upstream_tcp.close(&self.loop, &conn.close_upstream_comp, Conn, conn, onParkCloseUpstream);
        self.releaseEggRef(conn);
        self.tryFinishParking(conn);
    }

    fn tryFinishParking(self: *Server, conn: *Conn) void {
        if (self.conn_states[conn.idx] != .parking_ws_sse) return;
        if (conn.park_closing_upstream or conn.upstream_open) return;
        if (conn.up_comp.state() == .active) return;
        if (conn.close_upstream_comp.state() == .active) return;
        if (!conn.parsed.is_websocket and conn.comp.state() == .active) return;

        self.conn_states[conn.idx] = .parked_ws_sse;
        if (conn.park_wake_pending) {
            conn.park_wake_pending = false;
            self.wakeParkedWsSse(conn);
        }
    }

    fn onParkCloseUpstream(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        r: xev.CloseError!void,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        r catch {};
        const conn = ud.?;
        conn.upstream_open = false;
        conn.park_closing_upstream = false;
        if (conn.server.conn_states[conn.idx] == .closing) {
            conn.server.tryFinishClosing(conn);
        } else if (conn.server.conn_states[conn.idx] == .parking_ws_sse) {
            conn.server.tryFinishParking(conn);
        }
        return .disarm;
    }

    fn onParkedPongWrite(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        buf: xev.WriteBuffer,
        r: xev.WriteError!usize,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        _ = buf;
        const conn = ud.?;
        conn.pong_in_flight = false;
        if (conn.server.conn_states[conn.idx] == .closing) {
            conn.server.tryFinishClosing(conn);
            return .disarm;
        }
        _ = r catch {
            conn.server.closeConn(conn);
            return .disarm;
        };
        return .disarm;
    }

    fn consumeReadPrefix(conn: *Conn, count: usize) void {
        const rem = conn.read_len - count;
        if (rem > 0) {
            std.mem.copyForwards(u8, conn.read_buf[0..rem], conn.read_buf[count..conn.read_len]);
        }
        conn.read_len = rem;
    }

    fn sendParkedPong(self: *Server, conn: *Conn, hdr: ws_sse.FrameHeader, flen: usize) void {
        if (conn.pong_in_flight or conn.pong_comp.state() == .active) return;
        var tmp: [125]u8 = undefined;
        const plen: usize = @intCast(hdr.payload_len);
        if (plen > 0) {
            @memcpy(tmp[0..plen], conn.read_buf[hdr.header_len..flen]);
            if (hdr.masked) ws_sse.unmaskPayload(tmp[0..plen], hdr.mask_key);
        }
        const pong_len = ws_sse.buildPongFrame(&conn.pong_buf, tmp[0..plen]) catch return;
        conn.pong_in_flight = true;
        conn.client_tcp.write(
            &self.loop,
            &conn.pong_comp,
            .{ .slice = conn.pong_buf[0..pong_len] },
            Conn,
            conn,
            onParkedPongWrite,
        );
    }

    fn handleParkedWsRead(self: *Server, conn: *Conn, r: xev.ReadError!usize) xev.CallbackAction {
        const n = r catch {
            self.closeConn(conn);
            return .disarm;
        };
        if (n == 0) {
            self.closeConn(conn);
            return .disarm;
        }
        self.conn_last_io_ms[conn.idx] = egg_table.nowMs();
        if (conn.is_sse and !conn.parsed.is_websocket) {
            conn.client_tcp.read(&self.loop, &conn.comp, .{ .slice = &conn.read_buf }, Conn, conn, onTunnelClientRead);
            return .disarm;
        }

        conn.read_len += n;
        var woke = false;
        while (conn.read_len >= 2) {
            const hdr = switch (ws_sse.parseFrameHeader(conn.read_buf[0..conn.read_len])) {
                .incomplete => break,
                .invalid => {
                    self.closeConn(conn);
                    return .disarm;
                },
                .ok => |h| h,
            };
            if (hdr.payload_len > conn.read_buf.len - hdr.header_len) {
                self.closeConn(conn);
                return .disarm;
            }
            const flen: usize = hdr.header_len + @as(usize, @intCast(hdr.payload_len));
            if (conn.read_len < flen) break;

            switch (hdr.opcode) {
                .close => {
                    self.closeConn(conn);
                    return .disarm;
                },
                .ping => self.sendParkedPong(conn, hdr, flen),
                .pong => {},
                else => {
                    conn.wake_queue.enqueue(conn.read_buf[0..flen]) catch {
                        if (!conn.pong_in_flight and conn.pong_comp.state() != .active) {
                            const cl = ws_sse.buildCloseFrame(&conn.pong_buf, 1013) catch 0;
                            if (cl > 0) {
                                conn.pong_in_flight = true;
                                conn.client_tcp.write(&self.loop, &conn.pong_comp, .{ .slice = conn.pong_buf[0..cl] }, Conn, conn, onParkedPongWrite);
                            }
                        }
                        self.closeConn(conn);
                        return .disarm;
                    };
                    woke = true;
                },
            }
            consumeReadPrefix(conn, flen);
        }

        if (woke) {
            if (self.conn_states[conn.idx] == .parking_ws_sse) {
                conn.park_wake_pending = true;
                return .disarm;
            }
            self.wakeParkedWsSse(conn);
            return .disarm;
        }
        conn.client_tcp.read(
            &self.loop,
            &conn.comp,
            .{ .slice = conn.read_buf[conn.read_len..] },
            Conn,
            conn,
            onTunnelClientRead,
        );
        return .disarm;
    }

    fn wakeParkedWsSse(self: *Server, conn: *Conn) void {
        self.conn_states[conn.idx] = .waking_ws_sse;
        const id = conn.parked_egg_id[0..conn.parked_egg_id_len];
        const now_ms = egg_table.nowMs();
        if (self.eggs.findByKey(conn.parked_app_idx, id)) |idx| {
            switch (self.eggs.states[idx]) {
                .free => unreachable,
                .hibernating => conn.egg_idx = NO_EGG,
                .hatching => {
                    conn.egg_idx = idx;
                    conn.egg_gen = self.eggs.slot_gen[idx];
                },
                .warm => {
                    conn.egg_idx = idx;
                    conn.egg_gen = self.eggs.slot_gen[idx];
                    self.reconnectParkedUpstream(conn);
                },
            }
            return;
        }

        self.evictLruIfFull(now_ms);
        const idx = self.eggs.allocateSlot(conn.parked_app_idx, id, self.cfg.base_egg_port, now_ms) orelse {
            self.closeConn(conn);
            return;
        };
        if (self.s3_worker.active) {
            self.beginAsyncS3Hatch(idx, now_ms) catch {
                self.eggs.clearSlot(idx);
                self.closeConn(conn);
                return;
            };
            conn.egg_idx = idx;
            conn.egg_gen = self.eggs.slot_gen[idx];
            self.scheduleHatchProbe();
            return;
        }
        const outcome = self.hatchOrClaimEgg(idx, now_ms) catch {
            self.eggs.clearSlot(idx);
            self.closeConn(conn);
            return;
        };
        switch (outcome) {
            .spawned => {
                conn.egg_idx = idx;
                if (self.eggs.states[idx] == .warm) {
                    self.wakeParkedSseForEgg(idx);
                    self.reconnectParkedUpstream(conn);
                } else {
                    self.scheduleHatchProbe();
                }
            },
            .owned_by_peer => {
                self.eggs.clearSlot(idx);
                self.closeConn(conn);
            },
        }
    }

    fn wakeParkedSseForEgg(self: *Server, egg_idx: u16) void {
        assert(egg_idx < config.MAX_EGGS);
        assert(self.eggs.states[egg_idx] == .warm);
        const app_i = self.eggs.app_idx[egg_idx];
        const egg_id = self.eggs.getId(egg_idx);
        for (0..config.MAX_CONNS) |i| {
            const st = self.conn_states[i];
            if (st != .parked_ws_sse and st != .parking_ws_sse) continue;
            const conn = &self.conns[i];
            if (!conn.is_sse or conn.parsed.is_websocket) continue;
            if (conn.parked_app_idx != app_i) continue;
            const cid = conn.parked_egg_id[0..conn.parked_egg_id_len];
            if (!std.mem.eql(u8, cid, egg_id)) continue;
            if (st == .parking_ws_sse) {
                conn.park_wake_pending = true;
                continue;
            }
            if (conn.comp.state() == .active or conn.upstream_open) {
                conn.park_wake_pending = true;
                continue;
            }
            conn.egg_idx = egg_idx;
            conn.egg_gen = self.eggs.slot_gen[egg_idx];
            self.reconnectParkedUpstream(conn);
        }
    }

    fn reconnectParkedUpstream(self: *Server, conn: *Conn) void {
        const egg_idx = conn.egg_idx;
        assert(egg_idx < config.MAX_EGGS);
        assert(self.eggs.states[egg_idx] == .warm);
        assert(!conn.upstream_open and !conn.park_closing_upstream);
        assert(conn.comp.state() != .active);

        const id = self.eggs.getId(egg_idx);
        const fpath = conn.parked_path[0..conn.parked_path_len];
        const req = if (conn.parsed.is_websocket)
            (if (self.cfg.isolation == .pool)
                std.fmt.bufPrint(
                    &conn.write_buf,
                    "GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Egg-Id: {s}\r\nX-Egg-Dir: {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
                    .{ fpath, id, self.eggs.getEggDir(egg_idx) },
                )
            else
                std.fmt.bufPrint(
                    &conn.write_buf,
                    "GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Egg-Id: {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
                    .{ fpath, id },
                ))
        else if (self.cfg.isolation == .pool)
            std.fmt.bufPrint(
                &conn.write_buf,
                "GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\nX-Egg-Id: {s}\r\nX-Egg-Dir: {s}\r\nConnection: close\r\n\r\n",
                .{ fpath, id, self.eggs.getEggDir(egg_idx) },
            )
        else
            std.fmt.bufPrint(
                &conn.write_buf,
                "GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\nX-Egg-Id: {s}\r\nConnection: close\r\n\r\n",
                .{ fpath, id },
            );
        const req_slice = req catch {
            self.closeConn(conn);
            return;
        };

        const addr = std.Io.net.IpAddress.parse("127.0.0.1", self.eggs.ports[egg_idx]) catch {
            self.closeConn(conn);
            return;
        };
        const upstream = xev.TCP.init(addr) catch {
            self.closeConn(conn);
            return;
        };
        storage.setTcpNoDelay(upstream.fd);

        self.eggs.in_flight[egg_idx] += 1;
        self.eggs.last_active_ms[egg_idx] = egg_table.nowMs();
        conn.egg_counted = true;
        conn.upstream_tcp = upstream;
        conn.upstream_open = true;
        conn.write_len = req_slice.len;
        conn.write_off = 0;
        conn.resp_len = 0;
        self.conn_states[conn.idx] = .reconnecting_ws_sse;
        conn.upstream_tcp.connect(&self.loop, &conn.comp, addr, Conn, conn, onReconnectUpstreamConnect);
    }

    fn onReconnectUpstreamConnect(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        r: xev.ConnectError!void,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        const conn = ud.?;
        const self = conn.server;
        if (self.conn_states[conn.idx] != .reconnecting_ws_sse) return .disarm;
        r catch {
            self.closeConn(conn);
            return .disarm;
        };
        conn.upstream_tcp.write(
            &self.loop,
            &conn.comp,
            .{ .slice = conn.write_buf[0..conn.write_len] },
            Conn,
            conn,
            onReconnectUpstreamWrite,
        );
        return .disarm;
    }

    fn onReconnectUpstreamWrite(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        buf: xev.WriteBuffer,
        r: xev.WriteError!usize,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        _ = buf;
        const conn = ud.?;
        const self = conn.server;
        if (self.conn_states[conn.idx] != .reconnecting_ws_sse) return .disarm;
        const n = r catch {
            self.closeConn(conn);
            return .disarm;
        };
        conn.write_off += n;
        if (conn.write_off < conn.write_len) {
            conn.upstream_tcp.write(&self.loop, &conn.comp, .{ .slice = conn.write_buf[conn.write_off..conn.write_len] }, Conn, conn, onReconnectUpstreamWrite);
            return .disarm;
        }
        conn.resp_len = 0;
        conn.upstream_tcp.read(&self.loop, &conn.comp, .{ .slice = &conn.write_buf }, Conn, conn, onReconnectUpstreamRead);
        return .disarm;
    }

    fn onReconnectUpstreamRead(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        buf: xev.ReadBuffer,
        r: xev.ReadError!usize,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        _ = buf;
        const conn = ud.?;
        const self = conn.server;
        if (self.conn_states[conn.idx] != .reconnecting_ws_sse) return .disarm;
        const n = r catch {
            self.closeConn(conn);
            return .disarm;
        };
        if (n == 0) {
            self.closeConn(conn);
            return .disarm;
        }
        conn.resp_len += n;
        const sep = std.mem.indexOf(u8, conn.write_buf[0..conn.resp_len], "\r\n\r\n") orelse {
            if (conn.resp_len >= conn.write_buf.len) {
                self.closeConn(conn);
                return .disarm;
            }
            conn.upstream_tcp.read(&self.loop, &conn.comp, .{ .slice = conn.write_buf[conn.resp_len..] }, Conn, conn, onReconnectUpstreamRead);
            return .disarm;
        };
        if (!conn.parsed.is_websocket and conn.is_sse) {
            if (!std.mem.startsWith(u8, conn.write_buf[0..conn.resp_len], "HTTP/1.1 200")) {
                self.closeConn(conn);
                return .disarm;
            }
            conn.ws_hibernated = false;
            conn.sent_any_resp = true;
            conn.is_direct_response = false;
            self.conn_last_io_ms[conn.idx] = egg_table.nowMs();
            const body_start = sep + 4;
            if (conn.resp_len > body_start) {
                const body_len = conn.resp_len - body_start;
                std.mem.copyForwards(u8, conn.write_buf[0..body_len], conn.write_buf[body_start..conn.resp_len]);
                conn.resp_len = body_len;
                conn.resp_off = 0;
                self.conn_states[conn.idx] = .writing_client;
                conn.client_tcp.write(
                    &self.loop,
                    &conn.comp,
                    .{ .slice = conn.write_buf[0..body_len] },
                    Conn,
                    conn,
                    onClientWrite,
                );
            } else {
                self.conn_states[conn.idx] = .reading_upstream;
                conn.upstream_tcp.read(
                    &self.loop,
                    &conn.comp,
                    .{ .slice = &conn.write_buf },
                    Conn,
                    conn,
                    onUpstreamRead,
                );
            }
            return .disarm;
        }
        if (!std.mem.startsWith(u8, conn.write_buf[0..conn.resp_len], "HTTP/1.1 101")) {
            self.closeConn(conn);
            return .disarm;
        }
        self.drainNextWakeFrame(conn);
        return .disarm;
    }

    fn drainNextWakeFrame(self: *Server, conn: *Conn) void {
        const frame = conn.wake_queue.pop(&conn.write_buf) catch {
            self.closeConn(conn);
            return;
        };
        if (frame) |f| {
            self.conn_states[conn.idx] = .draining_ws_sse_wake;
            conn.write_len = f.len;
            conn.write_off = 0;
            conn.upstream_tcp.write(&self.loop, &conn.comp, .{ .slice = conn.write_buf[0..f.len] }, Conn, conn, onDrainWakeWrite);
            return;
        }
        conn.ws_hibernated = false;
        self.conn_last_io_ms[conn.idx] = egg_table.nowMs();
        self.enterTunnel(conn);
    }

    fn onDrainWakeWrite(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        buf: xev.WriteBuffer,
        r: xev.WriteError!usize,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        _ = buf;
        const conn = ud.?;
        const self = conn.server;
        if (self.conn_states[conn.idx] != .draining_ws_sse_wake) return .disarm;
        const n = r catch {
            self.closeConn(conn);
            return .disarm;
        };
        conn.write_off += n;
        if (conn.write_off < conn.write_len) {
            conn.upstream_tcp.write(&self.loop, &conn.comp, .{ .slice = conn.write_buf[conn.write_off..conn.write_len] }, Conn, conn, onDrainWakeWrite);
            return .disarm;
        }
        self.drainNextWakeFrame(conn);
        return .disarm;
    }

    fn sendJson(self: *Server, conn: *Conn, status: u16, reason: []const u8, body: []const u8) void {
        self.sendText(conn, status, reason, "application/json", body);
    }

    fn canReuseAfterDirectResponse(conn: *const Conn) bool {
        if (!conn.has_parsed) return false;
        if (conn.upstream_open) return false;
        if (!conn.parsed.keep_alive) return false;
        if (conn.keep_alive_count >= config.MAX_KEEP_ALIVE_REQS) return false;
        if (conn.req_body_remaining != 0) return false;
        return conn.read_len == conn.parsed.header_end + conn.parsed.content_length;
    }

    fn sendText(
        self: *Server,
        conn: *Conn,
        status: u16,
        reason: []const u8,
        content_type: []const u8,
        body: []const u8,
    ) void {
        const allow_ka = canReuseAfterDirectResponse(conn);
        conn.direct_keep_alive = allow_ka;
        const len = http.writeTextResponseConn(&conn.write_buf, status, reason, content_type, body, allow_ka) catch {
            self.closeConn(conn);
            return;
        };
        conn.resp_len = len;
        conn.resp_off = 0;
        conn.is_direct_response = true;
        self.conn_states[conn.idx] = .writing_client;
        conn.client_tcp.write(
            &self.loop,
            &conn.comp,
            .{ .slice = conn.write_buf[0..conn.resp_len] },
            Conn,
            conn,
            onClientWrite,
        );
    }

    fn sendErrorResponse(self: *Server, conn: *Conn, status: u16, reason: []const u8, msg: []const u8) void {
        var body_buf: [256]u8 = undefined;
        const body = std.fmt.bufPrint(&body_buf, "{{\"error\":\"{s}\"}}", .{msg}) catch "{\"error\":\"internal\"}";
        self.sendJson(conn, status, reason, body);
    }

    fn releaseEggRef(self: *Server, conn: *Conn) void {
        if (conn.egg_counted and conn.egg_idx < config.MAX_EGGS) {
            const egg_idx = conn.egg_idx;
            if (conn.egg_gen == self.eggs.slot_gen[egg_idx]) {
                if (self.eggs.in_flight[egg_idx] > 0) {
                    self.eggs.in_flight[egg_idx] -= 1;
                }
                const now_ms = egg_table.nowMs();
                if (self.eggs.states[egg_idx] == .warm) {
                    self.eggs.last_active_ms[egg_idx] = now_ms;
                    if (self.eggs.reload_pending[egg_idx] and self.eggs.in_flight[egg_idx] == 0) {
                        self.hibernateEggSlot(egg_idx, now_ms);
                    }
                }
            }
            conn.egg_counted = false;
        }
        conn.egg_idx = NO_EGG;
        conn.egg_gen = 0;
    }

    fn reuseKeepAliveConn(self: *Server, conn: *Conn) void {
        assert(conn.client_open);
        assert(!conn.upstream_open);
        assert(!conn.egg_counted);
        assert(conn.keep_alive_count < config.MAX_KEEP_ALIVE_REQS);

        conn.keep_alive_count += 1;
        conn.egg_idx = NO_EGG;
        conn.egg_gen = 0;
        conn.has_parsed = false;
        conn.direct_keep_alive = false;
        conn.header_start_ms = 0;
        conn.read_len = 0;
        conn.req_body_remaining = 0;
        conn.write_len = 0;
        conn.write_off = 0;
        conn.resp_len = 0;
        conn.resp_off = 0;
        conn.upstream_eof = false;
        conn.sent_any_resp = false;
        conn.is_direct_response = false;
        conn.upstream_reused = false;
        conn.is_peer_forward = false;
        conn.resp_head_parsed = false;
        conn.resp_framed = false;
        conn.resp_body_remaining = 0;
        conn.upstream_keep_alive = false;
        conn.client_keep_alive = false;
        conn.is_sse = false;
        conn.ws_hibernated = false;
        conn.park_closing_upstream = false;
        conn.park_wake_pending = false;
        conn.parked_egg_id_len = 0;
        conn.parked_path_len = 0;
        conn.wake_queue.reset();
        self.conn_last_io_ms[conn.idx] = egg_table.nowMs();
        self.conn_states[conn.idx] = .reading_client;
        conn.client_tcp.read(
            &self.loop,
            &conn.comp,
            .{ .slice = &conn.read_buf },
            Conn,
            conn,
            onClientRead,
        );
    }

    fn closeConn(self: *Server, conn: *Conn) void {
        if (self.conn_states[conn.idx] == .closing or self.conn_states[conn.idx] == .free) return;
        self.conn_states[conn.idx] = .closing;

        self.releaseEggRef(conn);

        if (conn.upstream_open and conn.close_upstream_comp.state() != .active) {
            _ = std.c.shutdown(conn.upstream_tcp.fd, std.c.SHUT.RDWR);
            conn.upstream_tcp.close(&self.loop, &conn.close_upstream_comp, Conn, conn, onCloseUpstream);
        }
        if (conn.client_open and conn.close_client_comp.state() != .active) {
            _ = std.c.shutdown(conn.client_tcp.fd, std.c.SHUT.RDWR);
            conn.client_tcp.close(&self.loop, &conn.close_client_comp, Conn, conn, onCloseClient);
        }
        if (!conn.upstream_open and !conn.client_open) {
            self.tryFinishClosing(conn);
        }
    }

    fn tryFinishClosing(self: *Server, conn: *Conn) void {
        if (self.conn_states[conn.idx] != .closing) return;
        if (conn.client_open or conn.upstream_open) return;
        if (conn.comp.state() == .active or conn.up_comp.state() == .active) return;
        if (conn.pong_comp.state() == .active) return;
        if (conn.close_client_comp.state() == .active or conn.close_upstream_comp.state() == .active) return;
        self.finishCloseConn(conn);
    }

    fn onCloseUpstream(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        r: xev.CloseError!void,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        r catch {};
        const conn = ud.?;
        conn.upstream_open = false;
        conn.upstream_reused = false;
        conn.server.tryFinishClosing(conn);
        return .disarm;
    }

    fn onCloseClient(
        ud: ?*Conn,
        loop: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        r: xev.CloseError!void,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = s;
        r catch {};
        const conn = ud.?;
        conn.client_open = false;
        conn.server.tryFinishClosing(conn);
        return .disarm;
    }

    fn finishCloseConn(self: *Server, conn: *Conn) void {
        assert(self.conn_states[conn.idx] == .closing);
        assert(!conn.client_open and !conn.upstream_open);
        assert(conn.comp.state() != .active and conn.up_comp.state() != .active);
        assert(conn.pong_comp.state() != .active);
        self.conn_states[conn.idx] = .free;
        self.conn_pool.release(conn.idx);
    }

    fn scheduleHatchProbe(self: *Server) void {
        if (self.hatch_timer_active or self.stop_flag.load(.acquire)) return;
        self.hatch_timer_active = true;
        self.hatch_timer.run(
            &self.loop,
            &self.hatch_comp,
            config.HATCH_PROBE_INTERVAL_MS,
            Server,
            self,
            onHatchTimer,
        );
    }

    fn reapPoolOrProcess(self: *Server, now_ms: i64) void {
        if (self.cfg.isolation == .pool) {
            self.workers.pollReady(self.io, now_ms);
            while (self.workers.reapExited()) |dead_pid| {
                for (0..config.MAX_EGGS) |i| {
                    const slot_idx: u16 = @intCast(i);
                    if (self.eggs.states[i] != .free and self.eggs.pids[i] == dead_pid) {
                        self.upstream_pool.closeForPort(self.eggs.ports[slot_idx]);
                        self.failConnsForEgg(slot_idx, 502, "Bad Gateway", "pool worker exited");
                        self.eggs.crashes_total += 1;
                        self.eggs.clearSlot(slot_idx);
                    }
                }
            }
            return;
        }
        var iter: usize = 0;
        while (iter < config.MAX_EGGS) : (iter += 1) {
            const reaped = self.eggs.reapNextExited() orelse break;
            self.upstream_pool.closeForPort(reaped.port);
            if (!reaped.clean_hibernate or self.eggs.in_flight[reaped.slot_idx] > 0) {
                self.failConnsForEgg(reaped.slot_idx, 502, "Bad Gateway", "egg process exited");
            }
            if (reaped.clean_hibernate and self.s3_worker.active) {
                self.finishReapedAsyncS3(reaped, now_ms);
            } else {
                self.eggs.finishReapedSlot(reaped, self.io, self.cfg, self.allocator, now_ms, &self.alarms);
            }
        }
    }

    fn isEggSlotReady(self: *Server, egg_idx: u16) bool {
        if (self.cfg.isolation == .pool) {
            const app_i = self.eggs.app_idx[egg_idx];
            const w_slot = worker_pool_mod.selectWorker(app_i, self.eggs.getId(egg_idx), self.cfg.pool_workers);
            const w_idx = self.workers.findWorker(app_i, w_slot) orelse return false;
            return self.workers.states[w_idx] == .ready;
        }
        return probeEggHealth(self.io, self.eggs.ports[egg_idx], self.eggs.getInternalToken(egg_idx));
    }

    fn pollHatchingEggs(self: *Server, now_ms: i64) bool {
        self.reapPoolOrProcess(now_ms);

        // Fail any connections waiting on an egg that crashed during hatch and was just reaped.
        for (0..config.MAX_EGGS) |i| {
            if (self.eggs.states[i] == .free) {
                self.pending_alarm[i] = false;
            }
        }
        for (0..config.MAX_CONNS) |i| {
            if (self.conn_states[i] == .waiting_hatch) {
                const egg_idx = self.conns[i].egg_idx;
                if (egg_idx >= config.MAX_EGGS or self.eggs.states[egg_idx] != .hatching) {
                    self.conns[i].egg_idx = NO_EGG;
                    self.sendErrorResponse(&self.conns[i], 502, "Bad Gateway", "egg crashed during hatch");
                }
            } else if (self.conn_states[i] == .waking_ws_sse and self.conns[i].egg_idx < config.MAX_EGGS) {
                const egg_idx = self.conns[i].egg_idx;
                if (self.eggs.states[egg_idx] != .hatching) {
                    self.conns[i].egg_idx = NO_EGG;
                    self.closeConn(&self.conns[i]);
                }
            }
        }

        var any_hatching = false;
        for (0..config.MAX_EGGS) |i| {
            const egg_idx: u16 = @intCast(i);
            if (self.eggs.states[egg_idx] != .hatching) continue;
            if (self.s3_hatch_in_flight[egg_idx]) {
                if (now_ms - self.eggs.hatch_started_ms[egg_idx] > config.HATCH_TIMEOUT_MS) {
                    self.pending_alarm[egg_idx] = false;
                    self.s3_hatch_in_flight[egg_idx] = false;
                    self.wakeWaitingConns(egg_idx, false);
                    self.eggs.clearSlot(egg_idx);
                } else {
                    any_hatching = true;
                }
                continue;
            }
            if (self.isEggSlotReady(egg_idx)) {
                self.eggs.markWarm(egg_idx, now_ms);
                self.wakeWaitingConns(egg_idx, true);
                self.wakeParkedSseForEgg(egg_idx);
                if (self.pending_alarm[egg_idx]) {
                    self.pending_alarm[egg_idx] = false;
                    alarm_mod.deleteAlarmFile(self.io, self.eggs.getEggDir(egg_idx));
                    if (self.cfg.s3Enabled()) {
                        self.submitDeleteAlarm(self.cfg.apps[self.eggs.app_idx[egg_idx]].name, self.eggs.getId(egg_idx));
                    }
                    _ = self.sendEggInternalPost(egg_idx, "/__eggs/alarm");
                } else if (self.cfg.s3Enabled() and !self.s3_worker.active) {
                    const app_i = self.eggs.app_idx[egg_idx];
                    if (storage.pullRemoteAlarm(self.io, self.allocator, self.cfg, self.cfg.apps[app_i].name, self.eggs.getId(egg_idx))) |fire_at| {
                        self.alarms.set(app_i, self.eggs.getId(egg_idx), fire_at) catch {};
                    }
                }
            } else if (now_ms - self.eggs.hatch_started_ms[egg_idx] > config.HATCH_TIMEOUT_MS) {
                self.pending_alarm[egg_idx] = false;
                self.eggs.killSlot(egg_idx, .KILL);
                self.wakeWaitingConns(egg_idx, false);
                self.eggs.clearSlot(egg_idx);
            } else {
                any_hatching = true;
            }
        }
        return any_hatching;
    }

    fn onHatchTimer(
        ud: ?*Server,
        loop: *xev.Loop,
        c: *xev.Completion,
        r: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        _ = loop;
        _ = c;
        _ = r catch {};
        const self = ud.?;
        assert(self.hatch_timer_active);
        self.hatch_timer_active = false;
        if (self.stop_flag.load(.acquire)) return .disarm;
        if (self.pollHatchingEggs(egg_table.nowMs())) {
            self.scheduleHatchProbe();
        }
        return .disarm;
    }

    fn onSweepTimer(
        ud: ?*Server,
        loop: *xev.Loop,
        c: *xev.Completion,
        r: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        _ = c;
        r catch {};
        const self = ud.?;
        if (self.stop_flag.load(.acquire)) {
            loop.stop();
            return .disarm;
        }

        const now_ms = egg_table.nowMs();
        if (self.pollHatchingEggs(now_ms)) {
            self.scheduleHatchProbe();
        }

        self.sweepActiveEggs(now_ms);
        self.upstream_pool.sweepExpired(now_ms, config.UPSTREAM_POOL_IDLE_MS);
        self.peer_pool.sweepExpired(now_ms, config.UPSTREAM_POOL_IDLE_MS);
        self.drainS3Completions();
        self.sweepZygotes(now_ms);
        self.sweepWsSseHibernation(now_ms);
        self.sweepRemoteAlarms(now_ms);
        self.sweepDueAlarms(now_ms);
        self.sweepStalledConns(now_ms);
        for (0..config.MAX_CONNS) |i| {
            if (self.conn_states[i] == .closing) self.tryFinishClosing(&self.conns[i]);
        }

        self.sweep_timer.run(
            loop,
            &self.sweep_comp,
            config.SWEEP_INTERVAL_MS,
            Server,
            self,
            onSweepTimer,
        );
        return .disarm;
    }

    fn failConnsForEgg(self: *Server, egg_idx: u16, status: u16, reason: []const u8, msg: []const u8) void {
        assert(egg_idx < config.MAX_EGGS);
        for (0..config.MAX_CONNS) |i| {
            const st = self.conn_states[i];
            if (st == .free or st == .closing) continue;
            const conn = &self.conns[i];
            if (conn.egg_idx != egg_idx) continue;
            if (st == .waiting_hatch) {
                conn.egg_idx = NO_EGG;
                conn.egg_counted = false;
                self.sendErrorResponse(conn, status, reason, msg);
            } else {
                self.closeConn(conn);
            }
        }
        assert(self.eggs.in_flight[egg_idx] == 0);
    }

    fn sendEggInternalPost(self: *Server, egg_idx: u16, base_path: []const u8) bool {
        assert(egg_idx < config.MAX_EGGS);
        const port = self.eggs.ports[egg_idx];
        const token = self.eggs.getInternalToken(egg_idx);
        if (self.cfg.isolation == .pool) {
            var path_buf: [192]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, "{s}?id={s}", .{ base_path, self.eggs.getId(egg_idx) }) catch return false;
            return sendInternalPostWithDir(self.io, port, path, token, self.eggs.getEggDir(egg_idx));
        }
        return sendInternalPost(self.io, port, base_path, token);
    }

    fn hibernateEggSlot(self: *Server, egg_idx: u16, now_ms: i64) void {
        self.upstream_pool.closeForPort(self.eggs.ports[egg_idx]);
        if (self.cfg.isolation == .pool) {
            const app_i = self.eggs.app_idx[egg_idx];
            const app_name = self.cfg.apps[app_i].name;
            const egg_id = self.eggs.getId(egg_idx);
            const egg_dir = self.eggs.getEggDir(egg_idx);
            const epoch = self.eggs.epochs[egg_idx];
            var etag_buf: [storage.MAX_ETAG_LEN]u8 = undefined;
            const etag_slice = self.eggs.getEtag(egg_idx);
            @memcpy(etag_buf[0..etag_slice.len], etag_slice);

            _ = self.sendEggInternalPost(egg_idx, "/__eggs/hibernate");
            lease.releaseLease(self.io, egg_dir, epoch, now_ms);
            if (self.cfg.s3Enabled()) {
                if (alarm_mod.readAlarmFile(self.io, egg_dir)) |fire_at| {
                    self.alarms.set(app_i, egg_id, fire_at) catch {};
                    self.submitPushAlarm(app_name, egg_id, fire_at);
                    alarm_mod.deleteAlarmFile(self.io, egg_dir);
                }
                var db_buf: [config.MAX_PATH_BYTES]u8 = undefined;
                if (self.s3_worker.active) {
                    var job: s3_worker_mod.S3Job = .{
                        .kind = .hibernate_push,
                        .egg_idx = egg_idx,
                        .slot_gen = self.eggs.slot_gen[egg_idx],
                        .epoch = epoch,
                        .now_ms = now_ms,
                    };
                    job.setApp(app_name);
                    job.setId(egg_id);
                    if (std.fmt.bufPrint(&db_buf, "{s}/egg.db", .{egg_dir})) |db_path| {
                        job.setDbPath(db_path);
                    } else |_| {}
                    job.setEtag(etag_buf[0..etag_slice.len]);
                    if (self.s3_worker.submit(job)) {
                        self.eggs.beginHibernate(egg_idx, now_ms);
                        self.s3_hibernate_in_flight[egg_idx] = true;
                        return;
                    }
                }
                if (std.fmt.bufPrint(&db_buf, "{s}/egg.db", .{egg_dir})) |db_path| {
                    storage.pushSnapshot(self.io, self.allocator, self.cfg, app_name, egg_id, db_path, epoch) catch |err| {
                        log.emit(self.cfg.node_id, "s3_push_error", app_name, egg_id, "\"err\":\"{s}\"", .{@errorName(err)});
                    };
                    self.eggs.s3_pushes_total += 1;
                } else |_| {}
                storage.releaseRemoteLease(self.io, self.allocator, self.cfg, app_name, egg_id, epoch, etag_buf[0..etag_slice.len], now_ms);
            }
            self.eggs.hibernations_total += 1;
            self.eggs.clearSlot(egg_idx);
            return;
        }
        self.eggs.beginHibernate(egg_idx, now_ms);
        if (!self.sendEggInternalPost(egg_idx, "/__eggs/hibernate")) {
            self.eggs.killSlot(egg_idx, .TERM);
        }
    }

    fn evictLruIfFull(self: *Server, now_ms: i64) void {
        if (self.eggs.warmOrHatchingCount() < self.cfg.max_active_eggs) return;
        const lru_idx = self.eggs.findLruIdleSlot() orelse return;
        self.hibernateEggSlot(lru_idx, now_ms);
        self.eggs.evictions_total += 1;
    }

    fn hatchInPool(self: *Server, idx: u16, now_ms: i64) !egg_table.SpawnOutcome {
        const app_i = self.eggs.app_idx[idx];
        const app_name = self.cfg.apps[app_i].name;
        const egg_id = self.eggs.getId(idx);
        try lease.checkStorageQuota(self.io, self.cfg.data_dir, app_name, egg_id, self.cfg.max_stored_eggs);
        var db_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        const paths = try lease.prepareEggDir(self.io, self.cfg.data_dir, app_name, egg_id, &self.eggs.egg_dirs[idx], &db_buf);
        var abs_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        const egg_dir_abs = try egg_table.resolvePathStrict(self.io, paths.egg_dir, &abs_buf);
        @memcpy(self.eggs.egg_dirs[idx][0..egg_dir_abs.len], egg_dir_abs);
        self.eggs.egg_dir_lens[idx] = @intCast(egg_dir_abs.len);

        if (self.cfg.s3Enabled()) {
            alarm_mod.deleteAlarmFile(self.io, egg_dir_abs);
            if (!self.eggs.s3_synced[idx]) {
                var db_abs_buf: [config.MAX_PATH_BYTES]u8 = undefined;
                const db_abs = try std.fmt.bufPrint(&db_abs_buf, "{s}/egg.db", .{egg_dir_abs});
                if (try self.eggs.syncRemoteOnHatch(idx, self.io, self.cfg, self.allocator, app_name, egg_id, db_abs, now_ms)) |peer| {
                    return .{ .owned_by_peer = peer };
                }
            }
        }

        const w_idx = try self.workers.getOrSpawnWorker(self.io, self.cfg, self.allocator, app_i, egg_id, now_ms);
        self.eggs.ports[idx] = self.workers.ports[w_idx];
        self.eggs.pids[idx] = self.workers.pids[w_idx];
        self.eggs.internal_tokens[idx] = self.workers.tokens[w_idx];
        self.eggs.last_lease_renew_ms[idx] = now_ms;

        const acquired = try lease.acquireLease(self.io, egg_dir_abs, self.workers.pids[w_idx], now_ms);
        if (!self.cfg.s3Enabled()) self.eggs.epochs[idx] = acquired.epoch;

        if (self.workers.states[w_idx] == .ready) {
            self.eggs.markWarm(idx, now_ms);
        }
        return .spawned;
    }

    fn hatchOrClaimEgg(self: *Server, idx: u16, now_ms: i64) !egg_table.SpawnOutcome {
        if (self.cfg.isolation == .pool) {
            return self.hatchInPool(idx, now_ms);
        }
        const app_i = self.eggs.app_idx[idx];
        if (self.zygotes.claimReady(app_i)) |claimed| {
            const outcome = self.eggs.activateFromZygote(idx, self.io, self.cfg, self.allocator, claimed) catch |err| {
                std.posix.kill(claimed.pid, .KILL) catch {};
                return err;
            };
            switch (outcome) {
                .spawned => {
                    self.eggs.markWarm(idx, now_ms);
                    return .spawned;
                },
                .owned_by_peer => |peer| {
                    std.posix.kill(claimed.pid, .TERM) catch {};
                    return .{ .owned_by_peer = peer };
                },
            }
        }
        return self.eggs.spawnProcess(idx, self.io, self.cfg, self.allocator);
    }

    fn sweepZygotes(self: *Server, now_ms: i64) void {
        if (self.cfg.zygote_pool_size == 0) return;
        self.zygotes.reapExited();
        self.zygotes.pollReady(self.io, now_ms);

        for (0..self.cfg.app_count) |a| {
            const app_i: u8 = @intCast(a);
            if (self.zygotes.countForApp(app_i) >= self.cfg.zygote_pool_size) continue;
            const z_idx = self.zygotes.allocateSlot(app_i, self.cfg.base_egg_port, now_ms) orelse break;
            self.zygotes.spawnStandby(z_idx, self.io, self.cfg, self.allocator) catch {
                self.zygotes.clearSlot(z_idx);
            };
        }
    }

    fn sweepStalledConns(self: *Server, now_ms: i64) void {
        for (0..config.MAX_CONNS) |i| {
            const st = self.conn_states[i];
            const timed_out = switch (st) {
                .reading_client => blk: {
                    const conn = &self.conns[i];
                    if (conn.keep_alive_count > 0 and conn.read_len == 0) {
                        break :blk now_ms - self.conn_last_io_ms[i] >= config.KEEP_ALIVE_IDLE_TIMEOUT_MS;
                    }
                    const idle_hit = now_ms - self.conn_last_io_ms[i] >= config.HEADER_READ_TIMEOUT_MS;
                    const total_hit = conn.header_start_ms > 0 and now_ms - conn.header_start_ms >= config.HEADER_READ_TIMEOUT_MS;
                    break :blk idle_hit or total_hit;
                },
                .waiting_hatch,
                .connecting_upstream,
                .writing_upstream,
                .streaming_req_body,
                .writing_req_body,
                .reading_upstream,
                .writing_client,
                .parking_ws_sse,
                .waking_ws_sse,
                .reconnecting_ws_sse,
                .draining_ws_sse_wake,
                => now_ms - self.conn_last_io_ms[i] >= config.BODY_IO_TIMEOUT_MS,
                .free, .tunneling, .closing, .parked_ws_sse => continue,
            };
            if (!timed_out) continue;
            if (self.conns[i].client_open) {
                _ = std.c.shutdown(self.conns[i].client_tcp.fd, std.c.SHUT.RDWR);
            }
            if (self.conns[i].upstream_open) {
                _ = std.c.shutdown(self.conns[i].upstream_tcp.fd, std.c.SHUT.RDWR);
            }
            self.conn_last_io_ms[i] = now_ms;
        }
    }

    fn fenceEgg(self: *Server, egg_idx: u16, reason: []const u8) void {
        const app_name = self.cfg.apps[self.eggs.app_idx[egg_idx]].name;
        const egg_id = self.eggs.getId(egg_idx);
        log.emit(self.cfg.node_id, "egg_lease_fenced", app_name, egg_id, "\"reason\":\"{s}\"", .{reason});
        self.failConnsForEgg(egg_idx, 503, "Service Unavailable", "egg lease fenced");
        self.upstream_pool.closeForPort(self.eggs.ports[egg_idx]);
        if (self.cfg.isolation == .pool) {
            _ = self.sendEggInternalPost(egg_idx, "/__eggs/hibernate");
        } else {
            self.eggs.killSlot(egg_idx, .KILL);
        }
        self.eggs.clearSlot(egg_idx);
        self.eggs.lease_fences_total += 1;
    }

    fn renewEggLeaseIfNeeded(self: *Server, egg_idx: u16, now_ms: i64) void {
        if (!self.cfg.s3Enabled()) return;
        const wall_now = alarm_mod.nowWallMs();
        const exp = self.eggs.lease_expires_wall_ms[egg_idx];
        if (exp > 0 and wall_now >= exp) {
            self.fenceEgg(egg_idx, "ttl_expired");
            return;
        }
        if (now_ms - self.eggs.last_lease_renew_ms[egg_idx] < config.LEASE_RENEW_MS) return;
        self.eggs.last_lease_renew_ms[egg_idx] = now_ms;
        const app_name = self.cfg.apps[self.eggs.app_idx[egg_idx]].name;
        if (self.s3_worker.active) {
            if (self.s3_renew_in_flight[egg_idx]) return;
            var job: s3_worker_mod.S3Job = .{
                .kind = .lease_renew,
                .egg_idx = egg_idx,
                .slot_gen = self.eggs.slot_gen[egg_idx],
                .pid = self.eggs.pids[egg_idx],
                .epoch = self.eggs.epochs[egg_idx],
                .now_ms = now_ms,
                .wall_now_ms = wall_now,
            };
            job.setApp(app_name);
            job.setId(self.eggs.getId(egg_idx));
            job.setEtag(self.eggs.getEtag(egg_idx));
            if (self.s3_worker.submit(job)) {
                self.s3_renew_in_flight[egg_idx] = true;
            }
            return;
        }
        const res = storage.renewRemoteLease(
            self.io,
            self.allocator,
            self.cfg,
            app_name,
            self.eggs.getId(egg_idx),
            self.eggs.pids[egg_idx],
            self.eggs.epochs[egg_idx],
            &self.eggs.etags[egg_idx],
            &self.eggs.etag_lens[egg_idx],
            now_ms,
            wall_now,
        );
        switch (res) {
            .ok => self.eggs.lease_expires_wall_ms[egg_idx] = wall_now +| config.LEASE_TTL_MS,
            .lost_lease => self.fenceEgg(egg_idx, "cas_conflict"),
            .transient_error => {},
        }
    }

    fn sweepActiveEggs(self: *Server, now_ms: i64) void {
        for (0..config.MAX_EGGS) |i| {
            const egg_idx: u16 = @intCast(i);
            switch (self.eggs.states[egg_idx]) {
                .free, .hatching => {},
                .warm => {
                    const egg_dir = self.eggs.getEggDir(egg_idx);
                    if (alarm_mod.readAlarmFile(self.io, egg_dir)) |fire_at| {
                        const app_i = self.eggs.app_idx[egg_idx];
                        const egg_id = self.eggs.getId(egg_idx);
                        self.alarms.set(app_i, egg_id, fire_at) catch {};
                        if (self.cfg.s3Enabled()) {
                            self.submitPushAlarm(self.cfg.apps[app_i].name, egg_id, fire_at);
                            alarm_mod.deleteAlarmFile(self.io, egg_dir);
                        }
                    }
                    if (self.eggs.in_flight[egg_idx] == 0 and
                        (self.eggs.reload_pending[egg_idx] or
                            now_ms - self.eggs.last_active_ms[egg_idx] >= self.cfg.idle_timeout_ms))
                    {
                        self.hibernateEggSlot(egg_idx, now_ms);
                    } else {
                        self.renewEggLeaseIfNeeded(egg_idx, now_ms);
                        if (self.cfg.s3Enabled() and self.cfg.backup_interval_ms > 0 and
                            now_ms - self.eggs.last_backup_ms[egg_idx] >= self.cfg.backup_interval_ms)
                        {
                            self.eggs.last_backup_ms[egg_idx] = now_ms;
                            self.backupEgg(egg_idx);
                        }
                    }
                },
                .hibernating => {
                    if (!self.s3_hibernate_in_flight[egg_idx] and
                        now_ms - self.eggs.hibernate_started_ms[egg_idx] > config.HIBERNATE_GRACE_MS)
                    {
                        self.eggs.killSlot(egg_idx, .KILL);
                    }
                },
            }
        }
    }

    fn sweepRemoteAlarms(self: *Server, now_ms: i64) void {
        if (!self.cfg.s3Enabled() or self.cfg.alarm_scan_interval_ms <= 0) return;
        if (now_ms - self.last_remote_alarm_scan_ms < self.cfg.alarm_scan_interval_ms) return;
        self.last_remote_alarm_scan_ms = now_ms;

        if (self.s3_worker.active) {
            if (self.s3_alarm_scan_in_flight) return;
            if (self.s3_worker.submit(.{ .kind = .alarm_scan })) {
                self.s3_alarm_scan_in_flight = true;
            }
            return;
        }

        var keys: [32]storage.RemoteAlarmKey = undefined;
        const count = storage.listRemoteAlarmKeys(self.io, self.allocator, self.cfg, &keys);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const app_name = keys[i].appSlice();
            const egg_id = keys[i].idSlice();
            const app_i = self.cfg.findApp(app_name) orelse continue;
            if (self.eggs.findByKey(app_i, egg_id) != null) continue;
            if (self.alarms.contains(app_i, egg_id)) continue;
            if (storage.pullRemoteAlarm(self.io, self.allocator, self.cfg, app_name, egg_id)) |fire_at| {
                self.alarms.set(app_i, egg_id, fire_at) catch {};
            }
        }
    }

    fn sweepDueAlarms(self: *Server, now_ms: i64) void {
        const wall_now = alarm_mod.nowWallMs();
        var alarm_app: u8 = 0;
        var alarm_id_buf: [config.MAX_EGG_ID_LEN]u8 = undefined;
        var fired: usize = 0;
        while (fired < 16) : (fired += 1) {
            const alarm_id = self.alarms.popDue(wall_now, &alarm_app, &alarm_id_buf) orelse break;
            if (self.eggs.findByKey(alarm_app, alarm_id)) |egg_idx| {
                switch (self.eggs.states[egg_idx]) {
                    .warm => {
                        alarm_mod.deleteAlarmFile(self.io, self.eggs.getEggDir(egg_idx));
                        if (self.cfg.s3Enabled()) {
                            self.submitDeleteAlarm(self.cfg.apps[alarm_app].name, alarm_id);
                        }
                        self.eggs.last_active_ms[egg_idx] = now_ms;
                        _ = self.sendEggInternalPost(egg_idx, "/__eggs/alarm");
                    },
                    .hatching => self.pending_alarm[egg_idx] = true,
                    .hibernating, .free => {},
                }
            } else {
                self.evictLruIfFull(now_ms);
                const egg_idx = self.eggs.allocateSlot(alarm_app, alarm_id, self.cfg.base_egg_port, now_ms) orelse continue;
                if (self.s3_worker.active) {
                    self.pending_alarm[egg_idx] = true;
                    self.beginAsyncS3Hatch(egg_idx, now_ms) catch {
                        self.pending_alarm[egg_idx] = false;
                        self.eggs.clearSlot(egg_idx);
                        continue;
                    };
                    self.scheduleHatchProbe();
                    continue;
                }
                const outcome = self.hatchOrClaimEgg(egg_idx, now_ms) catch {
                    self.eggs.clearSlot(egg_idx);
                    continue;
                };
                switch (outcome) {
                    .spawned => {
                        if (self.eggs.states[egg_idx] == .warm) {
                            alarm_mod.deleteAlarmFile(self.io, self.eggs.getEggDir(egg_idx));
                            if (self.cfg.s3Enabled()) {
                                self.submitDeleteAlarm(self.cfg.apps[alarm_app].name, alarm_id);
                            }
                            self.eggs.last_active_ms[egg_idx] = now_ms;
                            _ = self.sendEggInternalPost(egg_idx, "/__eggs/alarm");
                            self.wakeParkedSseForEgg(egg_idx);
                        } else {
                            self.pending_alarm[egg_idx] = true;
                            self.scheduleHatchProbe();
                        }
                    },
                    .owned_by_peer => self.eggs.clearSlot(egg_idx),
                }
            }
        }
    }

    fn shipWalDelta(
        self: *Server,
        egg_idx: u16,
        app_name: []const u8,
        egg_id: []const u8,
        db_path: []const u8,
    ) bool {
        const base_epoch = self.eggs.snapshot_base_epoch[egg_idx];
        if (base_epoch == 0) return false;

        var wal_path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        const wal_path = std.fmt.bufPrint(&wal_path_buf, "{s}-wal", .{db_path}) catch return false;
        const f = std.Io.Dir.cwd().openFile(self.io, wal_path, .{}) catch return false;
        defer f.close(self.io);
        const stat = f.stat(self.io) catch return false;
        if (stat.size == 0 or stat.size > config.MAX_SNAPSHOT_BYTES) return false;

        const bytes = self.allocator.alloc(u8, @intCast(stat.size)) catch return false;
        defer self.allocator.free(bytes);
        var rbuf: [4096]u8 = undefined;
        var r = f.reader(self.io, &rbuf);
        var total: usize = 0;
        while (total < bytes.len) {
            const n = r.interface.readSliceShort(bytes[total..]) catch return false;
            if (n == 0) break;
            total += n;
        }
        const summary = wal.inspectWal(bytes[0..total]) catch return false;
        const delta = wal.extractWalDelta(bytes[0..total], self.eggs.wal_offset[egg_idx]) orelse return false;
        const next_seq = self.eggs.wal_seq[egg_idx] + 1;
        storage.pushWalSegment(self.io, self.allocator, self.cfg, app_name, egg_id, base_epoch, next_seq, delta) catch return false;
        storage.pushManifest(self.io, self.allocator, self.cfg, app_name, egg_id, .{
            .base_epoch = base_epoch,
            .wal_seq = next_seq,
            .frame_count = summary.valid_frames,
            .page_size = summary.header.page_size,
        }) catch return false;
        self.eggs.wal_seq[egg_idx] = next_seq;
        self.eggs.wal_offset[egg_idx] = summary.valid_bytes;
        return true;
    }

    fn backupEgg(self: *Server, egg_idx: u16) void {
        const app_i = self.eggs.app_idx[egg_idx];
        const app_name = self.cfg.apps[app_i].name;
        const egg_id = self.eggs.getId(egg_idx);
        const egg_dir = self.eggs.getEggDir(egg_idx);

        var db_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        const db_path = std.fmt.bufPrint(&db_buf, "{s}/egg.db", .{egg_dir}) catch return;
        if (self.s3_worker.active) {
            if (self.s3_backup_in_flight[egg_idx]) return;
            if (self.eggs.snapshot_base_epoch[egg_idx] == 0) {
                _ = self.sendEggInternalPost(egg_idx, "/__eggs/checkpoint");
            }
            var job: s3_worker_mod.S3Job = .{
                .kind = .backup,
                .egg_idx = egg_idx,
                .slot_gen = self.eggs.slot_gen[egg_idx],
                .epoch = self.eggs.epochs[egg_idx],
                .snapshot_base_epoch = self.eggs.snapshot_base_epoch[egg_idx],
                .wal_seq = self.eggs.wal_seq[egg_idx],
                .wal_offset = self.eggs.wal_offset[egg_idx],
            };
            job.setApp(app_name);
            job.setId(egg_id);
            job.setDbPath(db_path);
            if (self.s3_worker.submit(job)) {
                self.s3_backup_in_flight[egg_idx] = true;
            }
            return;
        }
        if (self.eggs.snapshot_base_epoch[egg_idx] != 0 and
            self.shipWalDelta(egg_idx, app_name, egg_id, db_path))
        {
            self.eggs.s3_backups_total += 1;
            log.emit(self.cfg.node_id, "s3_wal_backup", app_name, egg_id, "\"seq\":{d}", .{self.eggs.wal_seq[egg_idx]});
            return;
        }

        _ = self.sendEggInternalPost(egg_idx, "/__eggs/checkpoint");
        const snap_epoch = self.eggs.epochs[egg_idx];
        storage.pushSnapshot(self.io, self.allocator, self.cfg, app_name, egg_id, db_path, snap_epoch) catch |err| {
            log.emit(self.cfg.node_id, "s3_backup_error", app_name, egg_id, "\"err\":\"{s}\"", .{@errorName(err)});
            return;
        };
        self.eggs.snapshot_base_epoch[egg_idx] = snap_epoch;
        self.eggs.wal_seq[egg_idx] = 0;
        self.eggs.wal_offset[egg_idx] = 0;
        self.eggs.s3_backups_total += 1;
        log.emit(self.cfg.node_id, "s3_backup", app_name, egg_id, "\"epoch\":{d}", .{snap_epoch});
    }

    fn wakeWaitingConns(self: *Server, egg_idx: u16, ready: bool) void {
        for (0..config.MAX_CONNS) |i| {
            const st = self.conn_states[i];
            if (st != .waiting_hatch and st != .waking_ws_sse) continue;
            if (self.conns[i].egg_idx != egg_idx) continue;

            const conn = &self.conns[i];
            if (st == .waking_ws_sse) {
                if (ready) {
                    self.reconnectParkedUpstream(conn);
                } else {
                    conn.egg_idx = NO_EGG;
                    self.closeConn(conn);
                }
                continue;
            }
            if (ready) {
                self.startEggForward(conn);
            } else {
                conn.egg_idx = NO_EGG;
                self.sendErrorResponse(conn, 504, "Gateway Timeout", "egg failed to hatch in time");
            }
        }
    }

    fn submitPushAlarm(self: *Server, app_name: []const u8, id: []const u8, fire_at_ms: i64) void {
        if (self.s3_worker.active) {
            var job: s3_worker_mod.S3Job = .{ .kind = .push_alarm, .fire_at_ms = fire_at_ms };
            job.setApp(app_name);
            job.setId(id);
            if (self.s3_worker.submit(job)) return;
        }
        storage.pushRemoteAlarm(self.io, self.allocator, self.cfg, app_name, id, fire_at_ms) catch {};
    }

    fn submitDeleteAlarm(self: *Server, app_name: []const u8, id: []const u8) void {
        if (self.s3_worker.active) {
            var job: s3_worker_mod.S3Job = .{ .kind = .delete_alarm };
            job.setApp(app_name);
            job.setId(id);
            if (self.s3_worker.submit(job)) return;
        }
        storage.deleteRemoteAlarm(self.io, self.allocator, self.cfg, app_name, id);
    }

    fn beginAsyncS3Hatch(self: *Server, idx: u16, now_ms: i64) !void {
        assert(idx < config.MAX_EGGS);
        assert(self.s3_worker.active);
        const app_i = self.eggs.app_idx[idx];
        const app_name = self.cfg.apps[app_i].name;
        const egg_id = self.eggs.getId(idx);

        try lease.checkStorageQuota(self.io, self.cfg.data_dir, app_name, egg_id, self.cfg.max_stored_eggs);
        var db_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        const paths = try lease.prepareEggDir(self.io, self.cfg.data_dir, app_name, egg_id, &self.eggs.egg_dirs[idx], &db_buf);
        self.eggs.egg_dir_lens[idx] = @intCast(paths.egg_dir.len);

        var job: s3_worker_mod.S3Job = .{
            .kind = .hatch_sync,
            .egg_idx = idx,
            .slot_gen = self.eggs.slot_gen[idx],
            .app_idx = app_i,
            .pid = std.c.getpid(),
            .now_ms = now_ms,
            .wall_now_ms = alarm_mod.nowWallMs(),
        };
        job.setApp(app_name);
        job.setId(egg_id);
        job.setDbPath(paths.db_path);
        if (!self.s3_worker.submit(job)) return error.S3QueueFull;
        self.s3_hatch_in_flight[idx] = true;
    }

    fn finishReapedAsyncS3(self: *Server, reaped: egg_table.EggTable.ReapedExit, now_ms: i64) void {
        const slot_idx = reaped.slot_idx;
        const egg_dir = self.eggs.getEggDir(slot_idx);
        const app_i = self.eggs.app_idx[slot_idx];
        const app_name = self.cfg.apps[app_i].name;
        const egg_id = self.eggs.getId(slot_idx);

        if (alarm_mod.readAlarmFile(self.io, egg_dir)) |fire_at| {
            self.alarms.set(app_i, egg_id, fire_at) catch {};
            if (self.cfg.s3Enabled()) {
                self.submitPushAlarm(app_name, egg_id, fire_at);
                alarm_mod.deleteAlarmFile(self.io, egg_dir);
            }
        }
        lease.releaseLease(self.io, egg_dir, self.eggs.epochs[slot_idx], now_ms);
        self.eggs.hibernations_total += 1;
        log.emit(self.cfg.node_id, "egg_hibernate", app_name, egg_id, "\"epoch\":{d}", .{self.eggs.epochs[slot_idx]});

        var job: s3_worker_mod.S3Job = .{
            .kind = .hibernate_push,
            .egg_idx = slot_idx,
            .slot_gen = self.eggs.slot_gen[slot_idx],
            .epoch = self.eggs.epochs[slot_idx],
            .now_ms = now_ms,
        };
        job.setApp(app_name);
        job.setId(egg_id);
        var db_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        if (std.fmt.bufPrint(&db_buf, "{s}/egg.db", .{egg_dir})) |db_path| {
            job.setDbPath(db_path);
        } else |_| {}
        job.setEtag(self.eggs.getEtag(slot_idx));
        if (self.s3_worker.submit(job)) {
            self.s3_hibernate_in_flight[slot_idx] = true;
        } else {
            self.eggs.clearSlot(slot_idx);
        }
    }

    fn drainS3Completions(self: *Server) void {
        var processed: u32 = 0;
        while (processed < s3_worker_mod.MAX_S3_JOBS) : (processed += 1) {
            const res = self.s3_worker.pollResult() orelse break;
            switch (res.payload) {
                .hatch_sync => |out| self.handleS3HatchResult(res.egg_idx, res.slot_gen, out),
                .lease_renew => |out| self.handleS3RenewResult(res.egg_idx, res.slot_gen, out),
                .backup => |out| self.handleS3BackupResult(res.egg_idx, res.slot_gen, out),
                .hibernate_push => |out| self.handleS3HibernateResult(res.egg_idx, res.slot_gen, out.pushed),
                .alarm_scan => self.handleS3AlarmScanResult(),
            }
        }
    }

    fn failWaitingForS3Hatch(self: *Server, idx: u16, slot_gen: u64, status: u16, reason: []const u8, msg: []const u8) void {
        for (0..config.MAX_CONNS) |i| {
            const st = self.conn_states[i];
            if (st != .waiting_hatch and st != .waking_ws_sse) continue;
            const conn = &self.conns[i];
            if (conn.egg_idx != idx or conn.egg_gen != slot_gen) continue;
            conn.egg_idx = NO_EGG;
            conn.egg_gen = 0;
            if (st == .waiting_hatch) {
                self.sendErrorResponse(conn, status, reason, msg);
            } else {
                self.closeConn(conn);
            }
        }
    }

    fn forwardWaitingToPeer(self: *Server, idx: u16, slot_gen: u64, app_name: []const u8, egg_id: []const u8, peer: storage.PeerOwner) void {
        for (0..config.MAX_CONNS) |i| {
            const st = self.conn_states[i];
            if (st != .waiting_hatch and st != .waking_ws_sse) continue;
            const conn = &self.conns[i];
            if (conn.egg_idx != idx or conn.egg_gen != slot_gen) continue;
            conn.egg_idx = NO_EGG;
            conn.egg_gen = 0;
            if (st == .waiting_hatch) {
                if (conn.parsed.forwarded) {
                    self.sendErrorResponse(conn, 508, "Loop Detected", "cross-node forwarding loop");
                } else {
                    self.startPeerForward(conn, app_name, egg_id, peer);
                }
            } else {
                self.closeConn(conn);
            }
        }
    }

    fn handleS3HatchResult(self: *Server, idx: u16, slot_gen: u64, out: s3_worker_mod.HatchOutcome) void {
        if (idx >= config.MAX_EGGS or self.eggs.slot_gen[idx] != slot_gen) return;
        self.s3_hatch_in_flight[idx] = false;
        if (self.eggs.states[idx] != .hatching) return;

        const app_i = self.eggs.app_idx[idx];
        const app_name = self.cfg.apps[app_i].name;
        const egg_id = self.eggs.getId(idx);

        switch (out) {
            .acquired => |acq| {
                self.eggs.applyRemoteLeaseAndPull(idx, acq.lease, acq.pull);
                const egg_dir = self.eggs.getEggDir(idx);
                if (egg_dir.len > 0) alarm_mod.deleteAlarmFile(self.io, egg_dir);
                const now_ms = egg_table.nowMs();
                const spawn_out = self.hatchOrClaimEgg(idx, now_ms) catch |err| {
                    log.emit(self.cfg.node_id, "egg_hatch_error", app_name, egg_id, "\"err\":\"{s}\"", .{@errorName(err)});
                    self.pending_alarm[idx] = false;
                    self.failWaitingForS3Hatch(idx, slot_gen, 500, "Internal Server Error", "failed to hatch egg");
                    self.eggs.clearSlot(idx);
                    return;
                };
                switch (spawn_out) {
                    .spawned => {
                        if (self.eggs.states[idx] == .warm) {
                            self.wakeWaitingConns(idx, true);
                            self.wakeParkedSseForEgg(idx);
                            if (self.pending_alarm[idx]) {
                                self.pending_alarm[idx] = false;
                                alarm_mod.deleteAlarmFile(self.io, self.eggs.getEggDir(idx));
                                self.submitDeleteAlarm(app_name, egg_id);
                                _ = self.sendEggInternalPost(idx, "/__eggs/alarm");
                            }
                        } else {
                            self.scheduleHatchProbe();
                        }
                    },
                    .owned_by_peer => |peer| {
                        self.pending_alarm[idx] = false;
                        _ = self.alarms.cancel(app_i, egg_id);
                        const pdir = self.eggs.getEggDir(idx);
                        if (pdir.len > 0) alarm_mod.deleteAlarmFile(self.io, pdir);
                        self.forwardWaitingToPeer(idx, slot_gen, app_name, egg_id, peer);
                        self.eggs.clearSlot(idx);
                    },
                }
            },
            .owned_by_peer => |peer| {
                self.pending_alarm[idx] = false;
                _ = self.alarms.cancel(app_i, egg_id);
                const pdir = self.eggs.getEggDir(idx);
                if (pdir.len > 0) alarm_mod.deleteAlarmFile(self.io, pdir);
                self.forwardWaitingToPeer(idx, slot_gen, app_name, egg_id, peer);
                self.eggs.clearSlot(idx);
            },
            .lease_conflict => {
                self.pending_alarm[idx] = false;
                self.failWaitingForS3Hatch(idx, slot_gen, 409, "Conflict", "remote lease conflict");
                self.eggs.clearSlot(idx);
            },
            .failed => {
                self.pending_alarm[idx] = false;
                self.failWaitingForS3Hatch(idx, slot_gen, 500, "Internal Server Error", "failed to hatch egg");
                self.eggs.clearSlot(idx);
            },
        }
    }

    fn handleS3RenewResult(self: *Server, idx: u16, slot_gen: u64, out: s3_worker_mod.LeaseRenewOutcome) void {
        if (idx >= config.MAX_EGGS or self.eggs.slot_gen[idx] != slot_gen) return;
        self.s3_renew_in_flight[idx] = false;
        if (self.eggs.states[idx] != .warm) return;
        switch (out.status) {
            .ok => {
                self.eggs.etag_lens[idx] = out.etag_len;
                if (out.etag_len > 0) @memcpy(self.eggs.etags[idx][0..out.etag_len], out.etag[0..out.etag_len]);
                self.eggs.lease_expires_wall_ms[idx] = out.expires_wall_ms;
            },
            .lost_lease => self.fenceEgg(idx, "cas_conflict"),
            .transient_error => {},
        }
    }

    fn handleS3BackupResult(self: *Server, idx: u16, slot_gen: u64, out: s3_worker_mod.BackupOutcome) void {
        if (idx >= config.MAX_EGGS or self.eggs.slot_gen[idx] != slot_gen) return;
        self.s3_backup_in_flight[idx] = false;
        if (!out.ok) return;
        if (self.eggs.states[idx] == .free) return;
        const app_name = self.cfg.apps[self.eggs.app_idx[idx]].name;
        const egg_id = self.eggs.getId(idx);
        self.eggs.snapshot_base_epoch[idx] = out.base_epoch;
        self.eggs.wal_seq[idx] = out.wal_seq;
        self.eggs.wal_offset[idx] = out.wal_offset;
        self.eggs.s3_backups_total += 1;
        if (out.is_wal) {
            log.emit(self.cfg.node_id, "s3_wal_backup", app_name, egg_id, "\"seq\":{d}", .{out.wal_seq});
        } else {
            log.emit(self.cfg.node_id, "s3_backup", app_name, egg_id, "\"epoch\":{d}", .{out.base_epoch});
        }
    }

    fn handleS3HibernateResult(self: *Server, idx: u16, slot_gen: u64, pushed: bool) void {
        if (idx >= config.MAX_EGGS or self.eggs.slot_gen[idx] != slot_gen) return;
        self.s3_hibernate_in_flight[idx] = false;
        if (pushed) self.eggs.s3_pushes_total += 1;
        if (self.eggs.states[idx] == .hibernating) {
            self.eggs.clearSlot(idx);
        }
    }

    fn handleS3AlarmScanResult(self: *Server) void {
        self.s3_alarm_scan_in_flight = false;
        var items: [s3_worker_mod.MAX_SCANNED_ALARMS]s3_worker_mod.ScannedAlarm = undefined;
        const count = self.s3_worker.copyAlarmScan(&items);
        var i: u8 = 0;
        while (i < count) : (i += 1) {
            const app_name = items[i].appSlice();
            const egg_id = items[i].idSlice();
            const app_i = self.cfg.findApp(app_name) orelse continue;
            if (self.eggs.findByKey(app_i, egg_id) != null) continue;
            if (self.alarms.contains(app_i, egg_id)) continue;
            self.alarms.set(app_i, egg_id, items[i].fire_at_ms) catch {};
        }
    }
};

fn parseQueryParam(query: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        if (std.mem.startsWith(u8, kv, key) and kv.len > key.len and kv[key.len] == '=') {
            return kv[key.len + 1 ..];
        }
    }
    return null;
}

fn parseInMs(query: []const u8) ?i64 {
    const val = parseQueryParam(query, "in_ms") orelse return null;
    const v = std.fmt.parseInt(i64, val, 10) catch return null;
    return @min(config.MAX_ALARM_DELAY_MS, @max(0, v));
}

fn probeEggHealth(io: std.Io, port: u16, expected_token: []const u8) bool {
    const addr = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return false;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return false;
    defer stream.close(io);
    storage.setSocketTimeouts(stream.socket.handle, config.INTERNAL_IO_TIMEOUT_SEC);

    var req_buf: [256]u8 = undefined;
    const req = std.fmt.bufPrint(
        &req_buf,
        "GET /__eggs/health HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Eggs-Internal-Token: {s}\r\nConnection: close\r\n\r\n",
        .{expected_token},
    ) catch return false;
    var wbuf: [256]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.writeAll(req) catch return false;
    w.interface.flush() catch return false;

    var rbuf: [256]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var resp: [256]u8 = undefined;
    var total: usize = 0;
    while (total < resp.len) {
        const n = r.interface.readSliceShort(resp[total..]) catch break;
        if (n == 0) break;
        total += n;
    }
    const slice = resp[0..total];
    if (!std.mem.startsWith(u8, slice, "HTTP/1.1 200")) return false;
    var expect_buf: [64]u8 = undefined;
    const expect_body = std.fmt.bufPrint(&expect_buf, "ok:{s}", .{expected_token}) catch return false;
    return std.mem.indexOf(u8, slice, expect_body) != null;
}

fn regionPeerToOwner(rp: config.RegionPeer) storage.PeerOwner {
    var peer: storage.PeerOwner = .{
        .host = undefined,
        .host_len = rp.host_len,
        .port = rp.port,
        .region_len = rp.region_len,
    };
    @memcpy(peer.host[0..rp.host_len], rp.host[0..rp.host_len]);
    @memcpy(peer.region[0..rp.region_len], rp.region[0..rp.region_len]);
    return peer;
}

fn sendInternalPost(io: std.Io, port: u16, path: []const u8, token: []const u8) bool {
    const addr = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return false;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return false;
    defer stream.close(io);
    storage.setSocketTimeouts(stream.socket.handle, config.INTERNAL_IO_TIMEOUT_SEC);

    var req_buf: [320]u8 = undefined;
    const req = std.fmt.bufPrint(
        &req_buf,
        "POST {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Eggs-Internal-Token: {s}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n",
        .{ path, token },
    ) catch return false;

    var wbuf: [320]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.writeAll(req) catch return false;
    w.interface.flush() catch return false;
    return readInternalOkResponse(io, stream);
}

fn sendInternalPostWithDir(io: std.Io, port: u16, path: []const u8, token: []const u8, egg_dir: []const u8) bool {
    const addr = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return false;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return false;
    defer stream.close(io);
    storage.setSocketTimeouts(stream.socket.handle, config.INTERNAL_IO_TIMEOUT_SEC);

    var req_buf: [config.MAX_PATH_BYTES + 384]u8 = undefined;
    const req = std.fmt.bufPrint(
        &req_buf,
        "POST {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Eggs-Internal-Token: {s}\r\nX-Egg-Dir: {s}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n",
        .{ path, token, egg_dir },
    ) catch return false;

    var wbuf: [config.MAX_PATH_BYTES + 384]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.writeAll(req) catch return false;
    w.interface.flush() catch return false;
    return readInternalOkResponse(io, stream);
}

fn readInternalOkResponse(io: std.Io, stream: std.Io.net.Stream) bool {
    var rbuf: [256]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var resp: [256]u8 = undefined;
    var total: usize = 0;
    while (total < resp.len) {
        const n = r.interface.readSliceShort(resp[total..]) catch break;
        if (n == 0) break;
        total += n;
        if (std.mem.indexOf(u8, resp[0..total], "\r\n") != null) break;
    }
    return std.mem.startsWith(u8, resp[0..total], "HTTP/1.1 200");
}
