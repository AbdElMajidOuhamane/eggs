//! Deterministic worker pool for optional `--isolation=pool` mode.
//! Maps `(app_idx, egg_id)` to a bounded pool of shared `ff` worker processes.

const std = @import("std");
const assert = std.debug.assert;
const config = @import("../core/config.zig");
const storage = @import("../storage/s3.zig");
const egg_table = @import("egg_table.zig");

pub const MAX_POOL_WORKERS: u8 = 16;

pub const WorkerState = enum(u8) {
    free = 0,
    starting = 1,
    ready = 2,
};

pub fn selectWorker(app_i: u8, egg_id: []const u8, worker_count: u8) u8 {
    assert(worker_count > 0 and worker_count <= MAX_POOL_WORKERS);
    assert(egg_id.len > 0);
    var h: u64 = 14695981039346656037;
    h ^= app_i;
    h *%= 1099511628211;
    for (egg_id) |b| {
        h ^= b;
        h *%= 1099511628211;
    }
    return @intCast(h % worker_count);
}

pub const WorkerPool = struct {
    states: [MAX_POOL_WORKERS]WorkerState = @splat(.free),
    app_idx: [MAX_POOL_WORKERS]u8 = @splat(0),
    worker_slot: [MAX_POOL_WORKERS]u8 = @splat(0),
    ports: [MAX_POOL_WORKERS]u16 = @splat(0),
    pids: [MAX_POOL_WORKERS]std.posix.pid_t = @splat(0),
    started_ms: [MAX_POOL_WORKERS]i64 = @splat(0),
    tokens: [MAX_POOL_WORKERS][32]u8 = undefined,
    spawns_total: u64 = 0,

    pub fn init(self: *WorkerPool) void {
        self.states = @splat(.free);
        self.app_idx = @splat(0);
        self.worker_slot = @splat(0);
        self.ports = @splat(0);
        self.pids = @splat(0);
        self.started_ms = @splat(0);
        self.spawns_total = 0;
    }

    pub fn findWorker(self: *const WorkerPool, app_i: u8, w_slot: u8) ?u8 {
        for (0..MAX_POOL_WORKERS) |i| {
            if (self.states[i] != .free and self.app_idx[i] == app_i and self.worker_slot[i] == w_slot) {
                return @intCast(i);
            }
        }
        return null;
    }

    pub fn clearSlot(self: *WorkerPool, idx: u8) void {
        assert(idx < MAX_POOL_WORKERS);
        self.states[idx] = .free;
        self.app_idx[idx] = 0;
        self.worker_slot[idx] = 0;
        self.ports[idx] = 0;
        self.pids[idx] = 0;
        self.started_ms[idx] = 0;
    }

    pub fn invalidateApp(self: *WorkerPool, app_i: u8) void {
        for (0..MAX_POOL_WORKERS) |i| {
            const idx: u8 = @intCast(i);
            if (self.states[i] != .free and self.app_idx[i] == app_i) {
                if (self.pids[i] > 0) std.posix.kill(self.pids[i], .TERM) catch {};
                self.clearSlot(idx);
            }
        }
    }

    pub fn getOrSpawnWorker(
        self: *WorkerPool,
        io: std.Io,
        cfg: config.Config,
        allocator: std.mem.Allocator,
        app_i: u8,
        egg_id: []const u8,
        now_ms: i64,
    ) !u8 {
        const w_slot = selectWorker(app_i, egg_id, cfg.pool_workers);
        if (self.findWorker(app_i, w_slot)) |existing| return existing;

        const idx: u8 = for (0..MAX_POOL_WORKERS) |i| {
            if (self.states[i] == .free) break @intCast(i);
        } else return error.WorkerPoolFull;

        var rnd: [16]u8 = undefined;
        io.random(&rnd);
        self.tokens[idx] = std.fmt.bytesToHex(rnd, .lower);
        self.states[idx] = .starting;
        self.app_idx[idx] = app_i;
        self.worker_slot[idx] = w_slot;
        self.ports[idx] = cfg.base_egg_port + config.MAX_EGGS + 64 + idx;
        self.started_ms[idx] = now_ms;

        const pid = try spawnPoolWorker(io, cfg, allocator, app_i, self.ports[idx], &self.tokens[idx]);
        self.pids[idx] = pid;
        self.spawns_total += 1;
        return idx;
    }

    pub fn pollReady(self: *WorkerPool, io: std.Io, now_ms: i64) void {
        for (0..MAX_POOL_WORKERS) |i| {
            const idx: u8 = @intCast(i);
            if (self.states[i] != .starting) continue;
            if (probeWorkerHealth(io, self.ports[i], &self.tokens[i])) {
                self.states[i] = .ready;
            } else if (now_ms - self.started_ms[i] > config.HATCH_TIMEOUT_MS) {
                if (self.pids[i] > 0) std.posix.kill(self.pids[i], .KILL) catch {};
                self.clearSlot(idx);
            }
        }
    }

    pub fn reapExited(self: *WorkerPool) ?std.posix.pid_t {
        for (0..MAX_POOL_WORKERS) |i| {
            const idx: u8 = @intCast(i);
            if (self.states[i] == .free or self.pids[i] <= 0) continue;
            var status: c_int = 0;
            const pid = std.c.waitpid(self.pids[i], &status, std.c.W.NOHANG);
            if (pid > 0) {
                self.clearSlot(idx);
                return pid;
            }
        }
        return null;
    }

    pub fn terminateAll(self: *WorkerPool) void {
        for (0..MAX_POOL_WORKERS) |i| {
            const idx: u8 = @intCast(i);
            if (self.states[i] != .free) {
                if (self.pids[i] > 0) {
                    std.posix.kill(self.pids[i], .TERM) catch {};
                    var status: c_int = 0;
                    _ = std.c.waitpid(self.pids[i], &status, 0);
                }
                self.clearSlot(idx);
            }
        }
    }

    pub fn checkInvariants(self: *const WorkerPool) void {
        for (0..MAX_POOL_WORKERS) |i| {
            if (self.states[i] == .free) {
                assert(self.pids[i] == 0);
                assert(self.ports[i] == 0);
            } else {
                assert(self.app_idx[i] < config.MAX_APPS);
                assert(self.ports[i] > 0);
            }
        }
    }
};

fn spawnPoolWorker(
    io: std.Io,
    cfg: config.Config,
    allocator: std.mem.Allocator,
    app_i: u8,
    port: u16,
    token: []const u8,
) !std.posix.pid_t {
    var entry_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    var boot_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    var app_eggs_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    var app_eggs_abs_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const entry_abs = try egg_table.resolvePathStrict(io, cfg.apps[app_i].entry_path, &entry_buf);
    const boot_abs = try egg_table.resolvePathStrict(io, cfg.pool_boot_js_path, &boot_buf);
    const app_eggs_rel = try egg_table.EggTable.prepareAppEggsDir(io, cfg.data_dir, cfg.apps[app_i].name, &app_eggs_buf);
    const app_eggs_abs = try egg_table.resolvePathStrict(io, app_eggs_rel, &app_eggs_abs_buf);

    const entry_dir = std.fs.path.dirname(entry_abs) orelse ".";
    const boot_dir = std.fs.path.dirname(boot_abs) orelse ".";

    var allow_read_buf: [config.MAX_PATH_BYTES * 3]u8 = undefined;
    const allow_read = try std.fmt.bufPrint(&allow_read_buf, "--allow-read={s},{s},{s}", .{ app_eggs_abs, entry_dir, boot_dir });
    var allow_write_buf: [config.MAX_PATH_BYTES + 32]u8 = undefined;
    const allow_write = try std.fmt.bufPrint(&allow_write_buf, "--allow-write={s}", .{app_eggs_abs});
    var allow_net_buf: [512]u8 = undefined;
    const allow_net = try egg_table.EggTable.formatAllowNet(&allow_net_buf, port, cfg.extra_allow_net);

    var flag_bufs: egg_table.EggTable.FfFlagBufs = .{};
    var argv_buf: [20][]const u8 = undefined;
    var argc: usize = 0;
    const fixed = [_][]const u8{
        cfg.ff_bin,
        allow_read,
        allow_write,
        allow_net,
        "--allow-env=EGG_PORT,EGG_ENTRY,EGG_DIR,EGG_INTERNAL_TOKEN,FF_WATCH_PARENT",
    };
    for (fixed) |a| {
        argv_buf[argc] = a;
        argc += 1;
    }
    try egg_table.EggTable.appendFfCommonFlags(cfg, &argv_buf, &argc, &flag_bufs);
    assert(argc < argv_buf.len);
    argv_buf[argc] = boot_abs;
    argc += 1;

    var env_map = try buildPoolWorkerEnv(allocator, port, entry_abs, app_eggs_abs, token);
    defer env_map.deinit();

    const child = try std.process.spawn(io, .{
        .argv = argv_buf[0..argc],
        .environ_map = &env_map,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    return child.id.?;
}

fn buildPoolWorkerEnv(
    allocator: std.mem.Allocator,
    port: u16,
    entry_abs: []const u8,
    data_abs: []const u8,
    token: []const u8,
) !std.process.Environ.Map {
    var env_map: std.process.Environ.Map = .init(allocator);
    errdefer env_map.deinit();
    var port_buf: [16]u8 = undefined;
    var ppid_buf: [32]u8 = undefined;
    try env_map.put("EGG_PORT", try std.fmt.bufPrint(&port_buf, "{d}", .{port}));
    try env_map.put("EGG_ENTRY", entry_abs);
    try env_map.put("EGG_DIR", data_abs);
    try env_map.put("EGG_INTERNAL_TOKEN", token);
    try env_map.put("FF_WATCH_PARENT", try std.fmt.bufPrint(&ppid_buf, "{d}", .{std.c.getpid()}));
    if (std.c.getenv("PATH")) |p| try env_map.put("PATH", std.mem.span(p));
    return env_map;
}

fn probeWorkerHealth(io: std.Io, port: u16, expected_token: []const u8) bool {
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
    var expect_buf: [64]u8 = undefined;
    const expect_body = std.fmt.bufPrint(&expect_buf, "ok:{s}", .{expected_token}) catch return false;
    return std.mem.startsWith(u8, resp[0..total], "HTTP/1.1 200") and
        std.mem.indexOf(u8, resp[0..total], expect_body) != null;
}

test "worker_pool deterministic routing and invariants" {
    const w1 = selectWorker(0, "alpha", 4);
    const w2 = selectWorker(0, "alpha", 4);
    try std.testing.expectEqual(w1, w2);
    try std.testing.expect(w1 < 4);

    var wp: WorkerPool = .{};
    wp.init();
    wp.checkInvariants();

    wp.states[0] = .ready;
    wp.app_idx[0] = 0;
    wp.worker_slot[0] = 1;
    wp.ports[0] = 19200;
    try std.testing.expectEqual(@as(?u8, 0), wp.findWorker(0, 1));
    wp.invalidateApp(0);
    try std.testing.expectEqual(@as(?u8, null), wp.findWorker(0, 1));
    wp.checkInvariants();
}
