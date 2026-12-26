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
const egg_table = @import("../lifecycle/egg_table.zig");
const alarm_mod = @import("../lifecycle/alarm.zig");
const storage = @import("../storage/s3.zig");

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
    egg_idx: u16 = NO_EGG,
    egg_counted: bool = false,
    parsed: http.ParsedRequest = undefined,
    read_len: usize = 0,
    req_body_remaining: usize = 0,
    write_len: usize = 0,
    write_off: usize = 0,
    resp_len: usize = 0,
    resp_off: usize = 0,
    upstream_eof: bool = false,
    sent_any_resp: bool = false,
    is_direct_response: bool = false,
    keep_alive_count: u16 = 0,
    comp: xev.Completion = .{},
    up_comp: xev.Completion = .{},
    close_client_comp: xev.Completion = .{},
    close_upstream_comp: xev.Completion = .{},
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
    alarms: alarm_mod.AlarmTable = undefined,
    pending_alarm: [config.MAX_EGGS]bool = @splat(false),
    conn_pool: pool_mod.StaticSlotPool(config.MAX_CONNS) = .{},
    conn_states: [config.MAX_CONNS]ConnState = @splat(.free),
    conn_last_io_ms: [config.MAX_CONNS]i64 = @splat(0),
    conns: [config.MAX_CONNS]Conn = undefined,
    generated_node_id: [13]u8 = undefined,

    // Fixed storage for dynamically deployed app names & entry paths (zero leaks).
    deployed_names: [config.MAX_APPS][config.MAX_APP_NAME_LEN]u8 = undefined,
    deployed_entries: [config.MAX_APPS][config.MAX_PATH_BYTES]u8 = undefined,

    requests_total: u64 = 0,
    peer_forwards_total: u64 = 0,
    deploys_total: u64 = 0,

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
        self.stop_flag = stop_flag;
        self.requests_total = 0;
        self.peer_forwards_total = 0;
        self.deploys_total = 0;

        self.eggs.init();
        self.alarms.init();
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
        try self.listen_tcp.bind(bind_addr);
        try self.listen_tcp.listen(128);

        self.sweep_timer = try xev.Timer.init();
        errdefer self.sweep_timer.deinit();
        self.hatch_timer = try xev.Timer.init();
        self.hatch_timer_active = false;
        return self;
    }

    pub fn destroy(self: *Server) void {
        self.eggs.terminateAll(self.io, self.cfg, self.allocator);
        self.hatch_timer.deinit();
        self.sweep_timer.deinit();
        self.loop.deinit();
        self.allocator.destroy(self);
    }

    pub fn run(self: *Server) !void {
        self.listen_tcp.accept(&self.loop, &self.accept_comp, Server, self, onAccept);
        self.sweep_timer.run(&self.loop, &self.sweep_comp, config.SWEEP_INTERVAL_MS, Server, self, onSweepTimer);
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
        conn.client_open = true;
        conn.upstream_open = false;
        conn.egg_idx = NO_EGG;
        conn.egg_counted = false;
        conn.read_len = 0;
        conn.req_body_remaining = 0;
        conn.write_len = 0;
        conn.write_off = 0;
        conn.resp_len = 0;
        conn.resp_off = 0;
        conn.upstream_eof = false;
        conn.sent_any_resp = false;
        conn.is_direct_response = false;
        conn.keep_alive_count = 0;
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
        assert(self.conn_states[conn.idx] == .reading_client);

        const n = r catch {
            self.closeConn(conn);
            return .disarm;
        };
        if (n == 0) {
            self.closeConn(conn);
            return .disarm;
        }

        conn.read_len += n;
        self.conn_last_io_ms[conn.idx] = egg_table.nowMs();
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
                conn.req_body_remaining = parsed.content_length - parsed.body_in_head;
                self.requests_total += 1;
                self.dispatchRequest(conn);
                return .disarm;
            },
        }
    }

    fn routeRequiresAuth(route: http.Route) bool {
        return switch (route) {
            .stats, .metrics, .list, .deploy, .hibernate, .alarm_set, .alarm_cancel => true,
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

    fn isMutatingControlRoute(route: http.Route) bool {
        return switch (route) {
            .deploy, .hibernate, .alarm_set, .alarm_cancel => true,
            else => false,
        };
    }

    fn dispatchRequest(self: *Server, conn: *Conn) void {
        if (routeRequiresAuth(conn.parsed.route)) {
            if (!self.isAuthorized(conn.parsed)) {
                self.sendErrorResponse(conn, 401, "Unauthorized", "unauthorized");
                return;
            }
            if (self.cfg.admin_token == null and isMutatingControlRoute(conn.parsed.route)) {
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

        // Rolling reload: hibernate idle eggs immediately, mark busy eggs for reload on drain.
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
                        self.eggs.beginHibernate(egg_idx, now_ms);
                        if (!sendInternalPost(self.io, self.eggs.ports[egg_idx], "/__eggs/hibernate", self.eggs.getInternalToken(egg_idx))) {
                            self.eggs.killSlot(egg_idx, .TERM);
                        }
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
                self.eggs.beginHibernate(idx, now_ms);
                if (!sendInternalPost(self.io, self.eggs.ports[idx], "/__eggs/hibernate", self.eggs.getInternalToken(idx))) {
                    self.eggs.killSlot(idx, .TERM);
                }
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

        if (self.eggs.findByKey(app_i, id)) |egg_idx| {
            const egg_dir = self.eggs.getEggDir(egg_idx);
            if (egg_dir.len > 0) alarm_mod.writeAlarmFile(self.io, egg_dir, fire_at) catch {};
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
        var body_buf: [128]u8 = undefined;
        const body = std.fmt.bufPrint(&body_buf, "{{\"ok\":true,\"canceled\":{}}}", .{canceled}) catch "{\"ok\":true}";
        self.sendJson(conn, 200, "OK", body);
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
                    self.conn_states[conn.idx] = .waiting_hatch;
                },
                .warm => {
                    conn.egg_idx = idx;
                    self.startEggForward(conn);
                },
            }
            return;
        }

        const idx = self.eggs.allocateSlot(app_i, id, self.cfg.base_egg_port, now_ms) orelse {
            self.sendErrorResponse(conn, 503, "Service Unavailable", "max eggs capacity reached");
            return;
        };

        const outcome = self.eggs.spawnProcess(idx, self.io, self.cfg, self.allocator) catch |err| {
            log.emit(self.cfg.node_id, "egg_hatch_error", app_name, id, "\"err\":\"{s}\"", .{@errorName(err)});
            self.eggs.clearSlot(idx);
            if (err == storage.StorageError.LeaseConflict) {
                self.sendErrorResponse(conn, 409, "Conflict", "remote lease conflict");
            } else {
                self.sendErrorResponse(conn, 500, "Internal Server Error", "failed to hatch egg");
            }
            return;
        };

        switch (outcome) {
            .spawned => {
                conn.egg_idx = idx;
                self.conn_states[conn.idx] = .waiting_hatch;
                self.scheduleHatchProbe();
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
        const req_len = http.buildPeerForwardRequest(
            &conn.write_buf,
            conn.parsed,
            conn.read_buf[0..conn.read_len],
        ) catch {
            self.sendErrorResponse(conn, 413, "Payload Too Large", "request head exceeds forward buffer");
            return;
        };

        const addr = std.Io.net.IpAddress.resolve(self.io, peer.hostSlice(), peer.port) catch {
            self.sendErrorResponse(conn, 502, "Bad Gateway", "peer resolve failed");
            return;
        };
        const upstream = xev.TCP.init(addr) catch {
            self.sendErrorResponse(conn, 502, "Bad Gateway", "peer socket init failed");
            return;
        };

        self.peer_forwards_total += 1;
        log.emit(self.cfg.node_id, "peer_forward", app_name, egg_id, "\"peer\":\"{s}:{d}\"", .{ peer.hostSlice(), peer.port });

        conn.egg_idx = NO_EGG;
        conn.egg_counted = false;
        conn.upstream_tcp = upstream;
        conn.upstream_open = true;
        conn.write_len = req_len;
        conn.write_off = 0;
        conn.resp_len = 0;
        conn.resp_off = 0;
        conn.upstream_eof = false;
        conn.sent_any_resp = false;
        conn.is_direct_response = false;
        self.conn_states[conn.idx] = .connecting_upstream;

        conn.upstream_tcp.connect(&self.loop, &conn.comp, addr, Conn, conn, onUpstreamConnect);
    }

    fn startEggForward(self: *Server, conn: *Conn) void {
        const egg_idx = conn.egg_idx;
        assert(egg_idx < config.MAX_EGGS);
        assert(self.eggs.states[egg_idx] == .warm);

        const req_len = http.buildForwardRequest(
            &conn.write_buf,
            conn.parsed,
            conn.read_buf[0..conn.read_len],
        ) catch {
            self.sendErrorResponse(conn, 413, "Payload Too Large", "request head exceeds forward buffer");
            return;
        };

        const port = self.eggs.ports[egg_idx];
        const addr = std.Io.net.IpAddress.parse("127.0.0.1", port) catch {
            self.sendErrorResponse(conn, 500, "Internal Server Error", "invalid loopback address");
            return;
        };
        const upstream = xev.TCP.init(addr) catch {
            self.sendErrorResponse(conn, 502, "Bad Gateway", "upstream socket init failed");
            return;
        };

        self.eggs.in_flight[egg_idx] += 1;
        self.eggs.last_active_ms[egg_idx] = egg_table.nowMs();
        conn.egg_counted = true;
        conn.upstream_tcp = upstream;
        conn.upstream_open = true;
        conn.write_len = req_len;
        conn.write_off = 0;
        conn.resp_len = 0;
        conn.resp_off = 0;
        conn.upstream_eof = false;
        conn.sent_any_resp = false;
        conn.is_direct_response = false;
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
        assert(self.conn_states[conn.idx] == .writing_upstream);

        const n = r catch {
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
        conn.resp_len = 0;
        const read_slice = if (!conn.sent_any_resp)
            conn.write_buf[0 .. conn.write_buf.len - http.CONNECTION_CLOSE_HDR.len]
        else
            conn.write_buf[0..];
        conn.upstream_tcp.read(
            &self.loop,
            &conn.comp,
            .{ .slice = read_slice },
            Conn,
            conn,
            onUpstreamRead,
        );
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
        assert(self.conn_states[conn.idx] == .reading_upstream);

        const n = r catch |err| switch (err) {
            error.EOF => 0,
            else => {
                if (!conn.sent_any_resp) {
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
                self.sendErrorResponse(conn, 502, "Bad Gateway", "empty response from egg");
            } else {
                self.closeConn(conn);
            }
            return .disarm;
        }

        conn.resp_len = if (!conn.sent_any_resp)
            http.injectConnectionClose(&conn.write_buf, n)
        else
            n;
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
        if (conn.is_direct_response or conn.upstream_eof) {
            if (conn.parsed.keep_alive and
                conn.is_direct_response and
                conn.client_open and
                conn.keep_alive_count < config.MAX_KEEP_ALIVE_REQS)
            {
                self.reuseKeepAliveConn(conn);
            } else {
                self.closeConn(conn);
            }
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

    fn sendJson(self: *Server, conn: *Conn, status: u16, reason: []const u8, body: []const u8) void {
        self.sendText(conn, status, reason, "application/json", body);
    }

    fn sendText(
        self: *Server,
        conn: *Conn,
        status: u16,
        reason: []const u8,
        content_type: []const u8,
        body: []const u8,
    ) void {
        const allow_ka = conn.parsed.keep_alive and conn.keep_alive_count < config.MAX_KEEP_ALIVE_REQS;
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
            if (self.eggs.in_flight[egg_idx] > 0) {
                self.eggs.in_flight[egg_idx] -= 1;
            }
            const now_ms = egg_table.nowMs();
            if (self.eggs.states[egg_idx] == .warm) {
                self.eggs.last_active_ms[egg_idx] = now_ms;
                if (self.eggs.reload_pending[egg_idx] and self.eggs.in_flight[egg_idx] == 0) {
                    self.eggs.beginHibernate(egg_idx, now_ms);
                    if (!sendInternalPost(self.io, self.eggs.ports[egg_idx], "/__eggs/hibernate", self.eggs.getInternalToken(egg_idx))) {
                        self.eggs.killSlot(egg_idx, .TERM);
                    }
                }
            }
            conn.egg_counted = false;
        }
        conn.egg_idx = NO_EGG;
    }

    fn reuseKeepAliveConn(self: *Server, conn: *Conn) void {
        assert(conn.client_open);
        assert(!conn.upstream_open);
        assert(!conn.egg_counted);
        assert(conn.keep_alive_count < config.MAX_KEEP_ALIVE_REQS);

        conn.keep_alive_count += 1;
        conn.egg_idx = NO_EGG;
        conn.read_len = 0;
        conn.req_body_remaining = 0;
        conn.write_len = 0;
        conn.write_off = 0;
        conn.resp_len = 0;
        conn.resp_off = 0;
        conn.upstream_eof = false;
        conn.sent_any_resp = false;
        conn.is_direct_response = false;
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

        if (conn.upstream_open) {
            _ = std.c.shutdown(conn.upstream_tcp.fd, std.c.SHUT.RDWR);
            conn.upstream_tcp.close(&self.loop, &conn.close_upstream_comp, Conn, conn, onCloseUpstream);
        }
        if (conn.client_open) {
            _ = std.c.shutdown(conn.client_tcp.fd, std.c.SHUT.RDWR);
            conn.client_tcp.close(&self.loop, &conn.close_client_comp, Conn, conn, onCloseClient);
        }
        if (!conn.upstream_open and !conn.client_open) {
            self.finishCloseConn(conn);
        }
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
        if (!conn.client_open) conn.server.finishCloseConn(conn);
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
        if (!conn.upstream_open) conn.server.finishCloseConn(conn);
        return .disarm;
    }

    fn finishCloseConn(self: *Server, conn: *Conn) void {
        assert(self.conn_states[conn.idx] == .closing);
        assert(!conn.client_open and !conn.upstream_open);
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

    fn pollHatchingEggs(self: *Server, now_ms: i64) bool {
        self.eggs.reapExited(self.io, self.cfg, self.allocator, now_ms, &self.alarms);

        // Fail any connections waiting on an egg that crashed during hatch and was just reaped.
        for (0..config.MAX_EGGS) |i| {
            if (self.eggs.states[i] == .free) {
                self.pending_alarm[i] = false;
            }
        }
        for (0..config.MAX_CONNS) |i| {
            if (self.conn_states[i] != .waiting_hatch) continue;
            const egg_idx = self.conns[i].egg_idx;
            if (egg_idx >= config.MAX_EGGS or self.eggs.states[egg_idx] != .hatching) {
                self.conns[i].egg_idx = NO_EGG;
                self.sendErrorResponse(&self.conns[i], 502, "Bad Gateway", "egg crashed during hatch");
            }
        }

        var any_hatching = false;
        for (0..config.MAX_EGGS) |i| {
            const egg_idx: u16 = @intCast(i);
            if (self.eggs.states[egg_idx] != .hatching) continue;
            if (probeEggHealth(self.io, self.eggs.ports[egg_idx], self.eggs.getInternalToken(egg_idx))) {
                self.eggs.markWarm(egg_idx, now_ms);
                self.wakeWaitingConns(egg_idx, true);
                if (self.pending_alarm[egg_idx]) {
                    self.pending_alarm[egg_idx] = false;
                    alarm_mod.deleteAlarmFile(self.io, self.eggs.getEggDir(egg_idx));
                    _ = sendInternalPost(self.io, self.eggs.ports[egg_idx], "/__eggs/alarm", self.eggs.getInternalToken(egg_idx));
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
        self.sweepDueAlarms(now_ms);
        self.sweepStalledConns(now_ms);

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

    fn sweepStalledConns(self: *Server, now_ms: i64) void {
        for (0..config.MAX_CONNS) |i| {
            const st = self.conn_states[i];
            const limit_ms: i64 = switch (st) {
                .reading_client => if (self.conns[i].keep_alive_count > 0 and self.conns[i].read_len == 0)
                    config.KEEP_ALIVE_IDLE_TIMEOUT_MS
                else
                    config.HEADER_READ_TIMEOUT_MS,
                .waiting_hatch, .connecting_upstream, .writing_upstream, .streaming_req_body, .writing_req_body, .reading_upstream, .writing_client => config.BODY_IO_TIMEOUT_MS,
                .free, .tunneling, .closing => continue,
            };
            if (now_ms - self.conn_last_io_ms[i] < limit_ms) continue;
            if (self.conns[i].client_open) {
                _ = std.c.shutdown(self.conns[i].client_tcp.fd, std.c.SHUT.RDWR);
            }
            if (self.conns[i].upstream_open) {
                _ = std.c.shutdown(self.conns[i].upstream_tcp.fd, std.c.SHUT.RDWR);
            }
            self.conn_last_io_ms[i] = now_ms;
        }
    }

    fn renewEggLeaseIfNeeded(self: *Server, egg_idx: u16, now_ms: i64) void {
        if (!self.cfg.s3Enabled()) return;
        if (now_ms - self.eggs.last_lease_renew_ms[egg_idx] < config.LEASE_RENEW_MS) return;
        self.eggs.last_lease_renew_ms[egg_idx] = now_ms;
        const app_name = self.cfg.apps[self.eggs.app_idx[egg_idx]].name;
        storage.renewRemoteLease(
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
            alarm_mod.nowWallMs(),
        );
    }

    fn sweepActiveEggs(self: *Server, now_ms: i64) void {
        for (0..config.MAX_EGGS) |i| {
            const egg_idx: u16 = @intCast(i);
            switch (self.eggs.states[egg_idx]) {
                .free, .hatching => {},
                .warm => {
                    if (alarm_mod.readAlarmFile(self.io, self.eggs.getEggDir(egg_idx))) |fire_at| {
                        self.alarms.set(self.eggs.app_idx[egg_idx], self.eggs.getId(egg_idx), fire_at) catch {};
                    }
                    if (self.eggs.in_flight[egg_idx] == 0 and
                        (self.eggs.reload_pending[egg_idx] or
                            now_ms - self.eggs.last_active_ms[egg_idx] >= self.cfg.idle_timeout_ms))
                    {
                        self.eggs.beginHibernate(egg_idx, now_ms);
                        if (!sendInternalPost(self.io, self.eggs.ports[egg_idx], "/__eggs/hibernate", self.eggs.getInternalToken(egg_idx))) {
                            self.eggs.killSlot(egg_idx, .TERM);
                        }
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
                    if (now_ms - self.eggs.hibernate_started_ms[egg_idx] > config.HIBERNATE_GRACE_MS) {
                        self.eggs.killSlot(egg_idx, .KILL);
                    }
                },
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
                        self.eggs.last_active_ms[egg_idx] = now_ms;
                        _ = sendInternalPost(self.io, self.eggs.ports[egg_idx], "/__eggs/alarm", self.eggs.getInternalToken(egg_idx));
                    },
                    .hatching => self.pending_alarm[egg_idx] = true,
                    .hibernating, .free => {},
                }
            } else if (self.eggs.allocateSlot(alarm_app, alarm_id, self.cfg.base_egg_port, now_ms)) |egg_idx| {
                const outcome = self.eggs.spawnProcess(egg_idx, self.io, self.cfg, self.allocator) catch {
                    self.eggs.clearSlot(egg_idx);
                    continue;
                };
                switch (outcome) {
                    .spawned => {
                        self.pending_alarm[egg_idx] = true;
                        self.scheduleHatchProbe();
                    },
                    .owned_by_peer => self.eggs.clearSlot(egg_idx),
                }
            }
        }
    }

    fn backupEgg(self: *Server, egg_idx: u16) void {
        const app_i = self.eggs.app_idx[egg_idx];
        const app_name = self.cfg.apps[app_i].name;
        const egg_id = self.eggs.getId(egg_idx);
        const egg_dir = self.eggs.getEggDir(egg_idx);

        _ = sendInternalPost(self.io, self.eggs.ports[egg_idx], "/__eggs/checkpoint", self.eggs.getInternalToken(egg_idx));
        var db_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        const db_path = std.fmt.bufPrint(&db_buf, "{s}/egg.db", .{egg_dir}) catch return;
        storage.pushSnapshot(self.io, self.allocator, self.cfg, app_name, egg_id, db_path) catch |err| {
            log.emit(self.cfg.node_id, "s3_backup_error", app_name, egg_id, "\"err\":\"{s}\"", .{@errorName(err)});
            return;
        };
        self.eggs.s3_backups_total += 1;
        log.emit(self.cfg.node_id, "s3_backup", app_name, egg_id, "\"epoch\":{d}", .{self.eggs.epochs[egg_idx]});
    }

    fn wakeWaitingConns(self: *Server, egg_idx: u16, ready: bool) void {
        for (0..config.MAX_CONNS) |i| {
            if (self.conn_states[i] != .waiting_hatch) continue;
            if (self.conns[i].egg_idx != egg_idx) continue;

            const conn = &self.conns[i];
            if (ready) {
                self.startEggForward(conn);
            } else {
                conn.egg_idx = NO_EGG;
                self.sendErrorResponse(conn, 504, "Gateway Timeout", "egg failed to hatch in time");
            }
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
    return true;
}
