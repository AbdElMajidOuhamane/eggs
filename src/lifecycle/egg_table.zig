//! SoA process table and deterministic lifecycle state machine for Fairyfly Eggs.
//! Supports multi-app routing, durable alarms, S3/R2 snapshot sync, periodic WAL backups,
//! rolling reload, and peer owner discovery.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const config = @import("../core/config.zig");
const pool_mod = @import("../core/pool.zig");
const log = @import("../core/log.zig");
const lease = @import("../storage/lease.zig");
const http = @import("../net/http.zig");
const alarm_mod = @import("alarm.zig");
const storage = @import("../storage/s3.zig");
const zygote = @import("zygote.zig");

pub const EggState = enum(u8) {
    free = 0,
    hatching = 1,
    warm = 2,
    hibernating = 3,
};

pub const SpawnOutcome = union(enum) {
    spawned,
    owned_by_peer: storage.PeerOwner,
};

comptime {
    assert(@sizeOf(EggState) == 1);
    assert(@alignOf(EggState) == 1);
}

pub fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    const rc = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    assert(rc == 0);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

pub const EggTable = struct {
    // Hot SoA columns (scanned during routing and 100ms sweep).
    states: [config.MAX_EGGS]EggState = @splat(.free),
    app_idx: [config.MAX_EGGS]u8 = @splat(0),
    ports: [config.MAX_EGGS]u16 = @splat(0),
    in_flight: [config.MAX_EGGS]u16 = @splat(0),
    pids: [config.MAX_EGGS]std.posix.pid_t = @splat(0),
    last_active_ms: [config.MAX_EGGS]i64 = @splat(0),
    hatch_started_ms: [config.MAX_EGGS]i64 = @splat(0),
    hibernate_started_ms: [config.MAX_EGGS]i64 = @splat(0),
    last_backup_ms: [config.MAX_EGGS]i64 = @splat(0),
    last_lease_renew_ms: [config.MAX_EGGS]i64 = @splat(0),
    lease_expires_wall_ms: [config.MAX_EGGS]i64 = @splat(0),
    snapshot_base_epoch: [config.MAX_EGGS]u64 = @splat(0),
    wal_seq: [config.MAX_EGGS]u32 = @splat(0),
    wal_offset: [config.MAX_EGGS]usize = @splat(0),
    reload_pending: [config.MAX_EGGS]bool = @splat(false),
    epochs: [config.MAX_EGGS]u64 = @splat(0),
    slot_gen: [config.MAX_EGGS]u64 = @splat(0),
    s3_synced: [config.MAX_EGGS]bool = @splat(false),

    // Cold columns (touched only on hatch, reap, and /_eggs/list).
    ids: [config.MAX_EGGS][config.MAX_EGG_ID_LEN]u8 = undefined,
    id_lens: [config.MAX_EGGS]u8 = @splat(0),
    egg_dirs: [config.MAX_EGGS][config.MAX_PATH_BYTES]u8 = undefined,
    egg_dir_lens: [config.MAX_EGGS]u16 = @splat(0),
    etags: [config.MAX_EGGS][storage.MAX_ETAG_LEN]u8 = undefined,
    etag_lens: [config.MAX_EGGS]u8 = @splat(0),
    internal_tokens: [config.MAX_EGGS][32]u8 = undefined,

    pool: pool_mod.StaticSlotPool(config.MAX_EGGS) = .{},

    spawns_total: u64 = 0,
    hibernations_total: u64 = 0,
    crashes_total: u64 = 0,
    s3_pulls_total: u64 = 0,
    s3_pushes_total: u64 = 0,
    s3_backups_total: u64 = 0,
    evictions_total: u64 = 0,
    zygote_claims_total: u64 = 0,
    lease_fences_total: u64 = 0,

    pub fn init(self: *EggTable) void {
        self.pool.init();
        self.states = @splat(.free);
        self.app_idx = @splat(0);
        self.ports = @splat(0);
        self.in_flight = @splat(0);
        self.pids = @splat(0);
        self.last_active_ms = @splat(0);
        self.hatch_started_ms = @splat(0);
        self.hibernate_started_ms = @splat(0);
        self.last_backup_ms = @splat(0);
        self.reload_pending = @splat(false);
        self.epochs = @splat(0);
        self.slot_gen = @splat(0);
        self.s3_synced = @splat(false);
        self.id_lens = @splat(0);
        self.egg_dir_lens = @splat(0);
        self.etag_lens = @splat(0);
        self.spawns_total = 0;
        self.hibernations_total = 0;
        self.crashes_total = 0;
        self.s3_pulls_total = 0;
        self.s3_pushes_total = 0;
        self.s3_backups_total = 0;
        self.evictions_total = 0;
        self.zygote_claims_total = 0;
        self.lease_fences_total = 0;
        self.lease_expires_wall_ms = @splat(0);
        self.snapshot_base_epoch = @splat(0);
        self.wal_seq = @splat(0);
        self.wal_offset = @splat(0);
    }

    pub fn activeCount(self: *const EggTable) u16 {
        return self.pool.activeCount();
    }

    pub fn warmOrHatchingCount(self: *const EggTable) u16 {
        var count: u16 = 0;
        for (0..config.MAX_EGGS) |i| {
            if (self.states[i] == .warm or self.states[i] == .hatching) count += 1;
        }
        return count;
    }

    pub fn findLruIdleSlot(self: *const EggTable) ?u16 {
        var best_idx: ?u16 = null;
        var best_ts: i64 = std.math.maxInt(i64);
        for (0..config.MAX_EGGS) |i| {
            if (self.states[i] == .warm and self.in_flight[i] == 0) {
                if (self.last_active_ms[i] < best_ts) {
                    best_ts = self.last_active_ms[i];
                    best_idx = @intCast(i);
                }
            }
        }
        return best_idx;
    }

    pub fn getId(self: *const EggTable, idx: u16) []const u8 {
        assert(idx < config.MAX_EGGS);
        const len = self.id_lens[idx];
        assert(len <= config.MAX_EGG_ID_LEN);
        return self.ids[idx][0..len];
    }

    pub fn getEggDir(self: *const EggTable, idx: u16) []const u8 {
        assert(idx < config.MAX_EGGS);
        const len = self.egg_dir_lens[idx];
        assert(len <= config.MAX_PATH_BYTES);
        return self.egg_dirs[idx][0..len];
    }

    pub fn getEtag(self: *const EggTable, idx: u16) []const u8 {
        assert(idx < config.MAX_EGGS);
        const len = self.etag_lens[idx];
        assert(len <= storage.MAX_ETAG_LEN);
        return self.etags[idx][0..len];
    }

    pub fn getInternalToken(self: *const EggTable, idx: u16) []const u8 {
        assert(idx < config.MAX_EGGS);
        return &self.internal_tokens[idx];
    }

    pub fn checkInvariants(self: *const EggTable) void {
        self.pool.checkInvariants();
        for (0..config.MAX_EGGS) |i| {
            const idx: u16 = @intCast(i);
            const in_use = self.pool.isInUse(idx);
            if (self.states[i] == .free) {
                assert(!in_use);
                assert(self.in_flight[i] == 0);
                assert(self.pids[i] == 0);
                assert(self.id_lens[i] == 0);
            } else {
                assert(in_use);
                assert(self.id_lens[i] > 0 and self.id_lens[i] <= config.MAX_EGG_ID_LEN);
                assert(self.app_idx[i] < config.MAX_APPS);
            }
        }
    }

    pub fn findByKey(self: *const EggTable, app_i: u8, id: []const u8) ?u16 {
        if (!http.isValidEggId(id)) return null;
        for (0..config.MAX_EGGS) |i| {
            if (self.states[i] == .free) continue;
            if (self.app_idx[i] == app_i and self.id_lens[i] == id.len and
                std.mem.eql(u8, self.ids[i][0..id.len], id))
            {
                return @intCast(i);
            }
        }
        return null;
    }

    pub fn allocateSlot(
        self: *EggTable,
        app_i: u8,
        id: []const u8,
        base_port: u16,
        now_ms: i64,
    ) ?u16 {
        assert(http.isValidEggId(id));
        assert(self.findByKey(app_i, id) == null);

        const idx = self.pool.acquire() orelse return null;
        assert(self.states[idx] == .free);

        self.states[idx] = .hatching;
        self.app_idx[idx] = app_i;
        self.ports[idx] = base_port + idx;
        self.in_flight[idx] = 0;
        self.pids[idx] = 0;
        self.last_active_ms[idx] = now_ms;
        self.hatch_started_ms[idx] = now_ms;
        self.hibernate_started_ms[idx] = 0;
        self.last_backup_ms[idx] = now_ms;
        self.lease_expires_wall_ms[idx] = 0;
        self.snapshot_base_epoch[idx] = 0;
        self.wal_seq[idx] = 0;
        self.wal_offset[idx] = 0;
        self.reload_pending[idx] = false;
        self.epochs[idx] = 0;
        self.s3_synced[idx] = false;
        self.slot_gen[idx] +%= 1;
        if (self.slot_gen[idx] == 0) self.slot_gen[idx] = 1;

        @memcpy(self.ids[idx][0..id.len], id);
        self.id_lens[idx] = @intCast(id.len);
        self.egg_dir_lens[idx] = 0;
        self.etag_lens[idx] = 0;

        assert(self.states[idx] == .hatching);
        assert(self.pool.isInUse(idx));
        return idx;
    }

    pub fn spawnProcess(
        self: *EggTable,
        idx: u16,
        io: std.Io,
        cfg: config.Config,
        allocator: std.mem.Allocator,
    ) !SpawnOutcome {
        assert(idx < config.MAX_EGGS);
        assert(self.states[idx] == .hatching);
        assert(self.pids[idx] == 0);

        const app_i = self.app_idx[idx];
        assert(app_i < cfg.app_count);
        const app_spec = cfg.apps[app_i];
        const egg_id = self.getId(idx);
        const port = self.ports[idx];
        const now_ms = nowMs();

        try lease.checkStorageQuota(io, cfg.data_dir, app_spec.name, egg_id, cfg.max_stored_eggs);

        var db_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        const paths = try lease.prepareEggDir(
            io,
            cfg.data_dir,
            app_spec.name,
            egg_id,
            &self.egg_dirs[idx],
            &db_buf,
        );
        self.egg_dir_lens[idx] = @intCast(paths.egg_dir.len);

        if (cfg.s3Enabled()) {
            alarm_mod.deleteAlarmFile(io, paths.egg_dir);
            if (!self.s3_synced[idx]) {
                if (try self.syncRemoteOnHatch(idx, io, cfg, allocator, app_spec.name, egg_id, paths.db_path, now_ms)) |peer| {
                    return .{ .owned_by_peer = peer };
                }
            }
        }

        var egg_dir_abs_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        const egg_dir_abs = resolvePath(io, paths.egg_dir, &egg_dir_abs_buf);
        var db_abs_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        const db_abs = try std.fmt.bufPrint(&db_abs_buf, "{s}/egg.db", .{egg_dir_abs});
        var entry_abs_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        const entry_abs = resolvePath(io, app_spec.entry_path, &entry_abs_buf);
        var boot_abs_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        const boot_abs = resolvePath(io, cfg.boot_js_path, &boot_abs_buf);

        var tok_raw: [16]u8 = undefined;
        io.random(&tok_raw);
        self.internal_tokens[idx] = std.fmt.bytesToHex(tok_raw, .lower);

        const pid = try spawnChildProcess(io, cfg, allocator, egg_id, port, egg_dir_abs, db_abs, entry_abs, boot_abs, &self.internal_tokens[idx]);
        self.pids[idx] = pid;
        errdefer {
            _ = std.c.kill(pid, std.posix.SIG.KILL);
            self.pids[idx] = 0;
        }
        self.spawns_total += 1;
        self.last_lease_renew_ms[idx] = now_ms;

        const acquired = try lease.acquireLease(io, paths.egg_dir, pid, now_ms);
        if (!cfg.s3Enabled()) self.epochs[idx] = acquired.epoch;

        log.emit(cfg.node_id, "egg_hatch", app_spec.name, egg_id, "\"port\":{d},\"pid\":{d},\"epoch\":{d}", .{ port, pid, self.epochs[idx] });
        return .spawned;
    }

    pub fn activateFromZygote(
        self: *EggTable,
        idx: u16,
        io: std.Io,
        cfg: config.Config,
        allocator: std.mem.Allocator,
        claimed: zygote.ClaimedZygote,
    ) !SpawnOutcome {
        assert(idx < config.MAX_EGGS);
        assert(self.states[idx] == .hatching);

        const app_i = self.app_idx[idx];
        const app_spec = cfg.apps[app_i];
        const egg_id = self.getId(idx);
        const now_ms = nowMs();

        try lease.checkStorageQuota(io, cfg.data_dir, app_spec.name, egg_id, cfg.max_stored_eggs);

        var db_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        const paths = try lease.prepareEggDir(io, cfg.data_dir, app_spec.name, egg_id, &self.egg_dirs[idx], &db_buf);
        self.egg_dir_lens[idx] = @intCast(paths.egg_dir.len);

        if (cfg.s3Enabled()) {
            alarm_mod.deleteAlarmFile(io, paths.egg_dir);
            if (!self.s3_synced[idx]) {
                if (try self.syncRemoteOnHatch(idx, io, cfg, allocator, app_spec.name, egg_id, paths.db_path, now_ms)) |peer| {
                    return .{ .owned_by_peer = peer };
                }
            }
        }

        var egg_dir_abs_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        const egg_dir_abs = resolvePath(io, paths.egg_dir, &egg_dir_abs_buf);
        var db_abs_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        const db_abs = try std.fmt.bufPrint(&db_abs_buf, "{s}/egg.db", .{egg_dir_abs});

        self.ports[idx] = claimed.port;
        self.pids[idx] = claimed.pid;
        self.internal_tokens[idx] = claimed.token;
        if (!try sendZygoteActivate(io, claimed.port, &claimed.token, egg_id, db_abs, egg_dir_abs)) {
            return error.ZygoteActivateFailed;
        }
        self.last_lease_renew_ms[idx] = now_ms;
        const acquired = try lease.acquireLease(io, paths.egg_dir, claimed.pid, now_ms);
        if (!cfg.s3Enabled()) self.epochs[idx] = acquired.epoch;
        self.zygote_claims_total += 1;
        log.emit(cfg.node_id, "egg_zygote_claim", app_spec.name, egg_id, "\"port\":{d},\"pid\":{d}", .{ claimed.port, claimed.pid });
        return .spawned;
    }

    pub fn applyRemoteLeaseAndPull(
        self: *EggTable,
        idx: u16,
        rlease: storage.RemoteLease,
        pull_res: storage.PullResult,
    ) void {
        assert(idx < config.MAX_EGGS);
        assert(self.states[idx] != .free);
        assert(rlease.etag_len <= storage.MAX_ETAG_LEN);

        self.epochs[idx] = rlease.epoch;
        self.lease_expires_wall_ms[idx] = rlease.expires_ms;
        self.etag_lens[idx] = rlease.etag_len;
        if (rlease.etag_len > 0) {
            @memcpy(self.etags[idx][0..rlease.etag_len], rlease.etag[0..rlease.etag_len]);
        }
        if (pull_res.pulled) {
            self.s3_pulls_total += 1;
            self.snapshot_base_epoch[idx] = pull_res.base_epoch;
            self.wal_seq[idx] = pull_res.wal_seq;
            self.wal_offset[idx] = pull_res.wal_bytes;
        }
        self.s3_synced[idx] = true;
    }

    pub fn syncRemoteOnHatch(
        self: *EggTable,
        idx: u16,
        io: std.Io,
        cfg: config.Config,
        allocator: std.mem.Allocator,
        app_name: []const u8,
        egg_id: []const u8,
        db_path: []const u8,
        now_ms: i64,
    ) !?storage.PeerOwner {
        const lease_res = try storage.acquireRemoteLease(io, allocator, cfg, app_name, egg_id, std.c.getpid(), now_ms, alarm_mod.nowWallMs());
        switch (lease_res) {
            .owned_by_peer => |peer| return peer,
            .acquired => |rlease| {
                const egg_dir = self.getEggDir(idx);
                if (egg_dir.len > 0) alarm_mod.deleteAlarmFile(io, egg_dir);
                const pull_res = try storage.pullSnapshot(io, allocator, cfg, app_name, egg_id, db_path, rlease.epoch);
                self.applyRemoteLeaseAndPull(idx, rlease, pull_res);
                return null;
            },
        }
    }

    fn buildChildEnv(
        allocator: std.mem.Allocator,
        egg_id: []const u8,
        port: u16,
        db_abs: []const u8,
        entry_abs: []const u8,
        egg_dir_abs: []const u8,
        internal_token: []const u8,
    ) !std.process.Environ.Map {
        var env_map = std.process.Environ.Map.init(allocator);
        errdefer env_map.deinit();

        var port_str_buf: [16]u8 = undefined;
        const port_str = try std.fmt.bufPrint(&port_str_buf, "{d}", .{port});
        var parent_pid_buf: [32]u8 = undefined;
        const parent_pid_str = try std.fmt.bufPrint(&parent_pid_buf, "{d}", .{std.c.getpid()});

        try env_map.put("EGG_ID", egg_id);
        try env_map.put("EGG_PORT", port_str);
        try env_map.put("EGG_DB", db_abs);
        try env_map.put("EGG_ENTRY", entry_abs);
        try env_map.put("EGG_DIR", egg_dir_abs);
        try env_map.put("EGG_INTERNAL_TOKEN", internal_token);
        try env_map.put("FF_WATCH_PARENT", parent_pid_str);
        if (std.c.getenv("PATH")) |path_c| {
            try env_map.put("PATH", std.mem.span(path_c));
        }
        return env_map;
    }

    pub const FfFlagBufs = struct {
        max_heap: [64]u8 = undefined,
        worker_heap: [64]u8 = undefined,
        max_stack: [64]u8 = undefined,
        cpu_budget: [64]u8 = undefined,
        wall_timeout: [64]u8 = undefined,
        max_log: [64]u8 = undefined,
        max_conn: [64]u8 = undefined,
        deny_net: [512]u8 = undefined,
    };

    pub fn formatAllowNet(buf: []u8, port: u16, extra_allow_net: ?[]const u8) ![]const u8 {
        if (extra_allow_net) |extra| {
            return std.fmt.bufPrint(buf, "--allow-net=127.0.0.1:{d},{s}", .{ port, extra });
        }
        return std.fmt.bufPrint(buf, "--allow-net=127.0.0.1:{d}", .{port});
    }

    pub fn appendFfCommonFlags(
        cfg: config.Config,
        argv_buf: *[20][]const u8,
        argc: *usize,
        bufs: *FfFlagBufs,
    ) !void {
        const required = [_][]const u8{
            try std.fmt.bufPrint(&bufs.max_heap, "--max-heap={s}", .{cfg.max_heap}),
            try std.fmt.bufPrint(&bufs.max_stack, "--max-stack={s}", .{cfg.max_stack}),
            try std.fmt.bufPrint(&bufs.cpu_budget, "--cpu-budget={d}", .{cfg.cpu_budget_ms}),
            try std.fmt.bufPrint(&bufs.max_log, "--max-log-bytes={s}", .{cfg.max_log_bytes}),
            try std.fmt.bufPrint(&bufs.max_conn, "--max-connections={d}", .{cfg.max_connections}),
        };
        for (required) |a| {
            assert(argc.* < argv_buf.len);
            argv_buf[argc.*] = a;
            argc.* += 1;
        }
        if (cfg.worker_heap) |wh| {
            assert(argc.* < argv_buf.len);
            argv_buf[argc.*] = try std.fmt.bufPrint(&bufs.worker_heap, "--worker-heap={s}", .{wh});
            argc.* += 1;
        }
        if (cfg.wall_timeout_ms > 0) {
            assert(argc.* < argv_buf.len);
            argv_buf[argc.*] = try std.fmt.bufPrint(&bufs.wall_timeout, "--wall-timeout={d}", .{cfg.wall_timeout_ms});
            argc.* += 1;
        }
        if (cfg.deny_net) |dn| {
            assert(argc.* < argv_buf.len);
            argv_buf[argc.*] = try std.fmt.bufPrint(&bufs.deny_net, "--deny-net={s}", .{dn});
            argc.* += 1;
        }
        if (cfg.deny_private_net) {
            assert(argc.* < argv_buf.len);
            argv_buf[argc.*] = "--deny-private-net";
            argc.* += 1;
        }
        if (cfg.enable_sandbox and builtin.os.tag == .linux) {
            assert(argc.* < argv_buf.len);
            argv_buf[argc.*] = "--simple-sandbox";
            argc.* += 1;
        }
    }

    pub fn prepareAppEggsDir(
        io: std.Io,
        data_dir: []const u8,
        app_name: []const u8,
        out: *[config.MAX_PATH_BYTES]u8,
    ) ![]const u8 {
        assert(data_dir.len > 0);
        assert(http.isValidAppName(app_name));
        const dir_slice = if (std.mem.eql(u8, app_name, "default"))
            try std.fmt.bufPrint(out, "{s}/eggs", .{data_dir})
        else
            try std.fmt.bufPrint(out, "{s}/apps/{s}/eggs", .{ data_dir, app_name });
        try std.Io.Dir.cwd().createDirPath(io, dir_slice);
        return dir_slice;
    }

    fn spawnChildProcess(
        io: std.Io,
        cfg: config.Config,
        allocator: std.mem.Allocator,
        egg_id: []const u8,
        port: u16,
        egg_dir_abs: []const u8,
        db_abs: []const u8,
        entry_abs: []const u8,
        boot_abs: []const u8,
        internal_token: []const u8,
    ) !std.posix.pid_t {
        const entry_dir = std.fs.path.dirname(entry_abs) orelse ".";
        const boot_dir = std.fs.path.dirname(boot_abs) orelse ".";

        var allow_read_buf: [config.MAX_PATH_BYTES * 3]u8 = undefined;
        const allow_read = try std.fmt.bufPrint(&allow_read_buf, "--allow-read={s},{s},{s}", .{ egg_dir_abs, entry_dir, boot_dir });
        var allow_write_buf: [config.MAX_PATH_BYTES + 32]u8 = undefined;
        const allow_write = try std.fmt.bufPrint(&allow_write_buf, "--allow-write={s}", .{egg_dir_abs});
        var allow_net_buf: [512]u8 = undefined;
        const allow_net = try formatAllowNet(&allow_net_buf, port, cfg.extra_allow_net);

        var flag_bufs: FfFlagBufs = .{};
        var argv_buf: [20][]const u8 = undefined;
        var argc: usize = 0;
        const fixed_args = [_][]const u8{
            cfg.ff_bin,
            allow_read,
            allow_write,
            allow_net,
            "--allow-env=EGG_ID,EGG_PORT,EGG_DB,EGG_ENTRY,EGG_DIR,EGG_INTERNAL_TOKEN",
        };
        for (fixed_args) |a| {
            argv_buf[argc] = a;
            argc += 1;
        }
        try appendFfCommonFlags(cfg, &argv_buf, &argc, &flag_bufs);
        assert(argc < argv_buf.len);
        argv_buf[argc] = boot_abs;
        argc += 1;
        assert(argc <= argv_buf.len);

        var env_map = try buildChildEnv(allocator, egg_id, port, db_abs, entry_abs, egg_dir_abs, internal_token);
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

    pub fn markWarm(self: *EggTable, idx: u16, now_ms: i64) void {
        assert(idx < config.MAX_EGGS);
        assert(self.states[idx] == .hatching);
        self.states[idx] = .warm;
        self.last_active_ms[idx] = now_ms;
        self.last_backup_ms[idx] = now_ms;
    }

    pub fn beginHibernate(self: *EggTable, idx: u16, now_ms: i64) void {
        assert(idx < config.MAX_EGGS);
        assert(self.states[idx] == .warm);
        assert(self.in_flight[idx] == 0);
        self.states[idx] = .hibernating;
        self.hibernate_started_ms[idx] = now_ms;
        self.reload_pending[idx] = false;
    }

    pub fn killSlot(self: *const EggTable, idx: u16, sig: std.posix.SIG) void {
        assert(idx < config.MAX_EGGS);
        const pid = self.pids[idx];
        if (pid <= 0) return;
        std.posix.kill(pid, sig) catch {};
    }

    pub fn clearSlot(self: *EggTable, idx: u16) void {
        assert(idx < config.MAX_EGGS);
        assert(self.states[idx] != .free);

        self.states[idx] = .free;
        self.app_idx[idx] = 0;
        self.ports[idx] = 0;
        self.in_flight[idx] = 0;
        self.pids[idx] = 0;
        self.last_active_ms[idx] = 0;
        self.hatch_started_ms[idx] = 0;
        self.hibernate_started_ms[idx] = 0;
        self.last_backup_ms[idx] = 0;
        self.reload_pending[idx] = false;
        self.epochs[idx] = 0;
        self.s3_synced[idx] = false;
        self.lease_expires_wall_ms[idx] = 0;
        self.snapshot_base_epoch[idx] = 0;
        self.wal_seq[idx] = 0;
        self.wal_offset[idx] = 0;
        self.id_lens[idx] = 0;
        self.egg_dir_lens[idx] = 0;
        self.etag_lens[idx] = 0;
        self.pool.release(idx);
    }

    pub const ReapedExit = struct {
        slot_idx: u16,
        port: u16,
        pid: std.posix.pid_t,
        clean_hibernate: bool,
    };

    pub fn reapNextExited(self: *const EggTable) ?ReapedExit {
        var iter: usize = 0;
        while (iter < config.MAX_EGGS) : (iter += 1) {
            var status: c_int = 0;
            const pid = std.c.waitpid(-1, &status, std.c.W.NOHANG);
            if (pid <= 0) return null;
            const slot_idx = self.findByPid(pid) orelse continue;
            const ustatus: u32 = @bitCast(status);
            const clean_exit = std.c.W.IFEXITED(ustatus) and std.c.W.EXITSTATUS(ustatus) == 0;
            return .{
                .slot_idx = slot_idx,
                .port = self.ports[slot_idx],
                .pid = pid,
                .clean_hibernate = (self.states[slot_idx] == .hibernating and clean_exit),
            };
        }
        return null;
    }

    pub fn finishReapedSlot(
        self: *EggTable,
        reaped: ReapedExit,
        io: std.Io,
        cfg: config.Config,
        allocator: std.mem.Allocator,
        now_ms: i64,
        alarms: ?*alarm_mod.AlarmTable,
    ) void {
        const slot_idx = reaped.slot_idx;
        const egg_dir = self.getEggDir(slot_idx);
        const app_i = self.app_idx[slot_idx];
        const app_name = cfg.apps[app_i].name;
        const egg_id = self.getId(slot_idx);

        if (alarm_mod.readAlarmFile(io, egg_dir)) |fire_at| {
            if (alarms) |al| {
                al.set(app_i, egg_id, fire_at) catch {};
            }
            if (cfg.s3Enabled()) {
                storage.pushRemoteAlarm(io, allocator, cfg, app_name, egg_id, fire_at) catch {};
                alarm_mod.deleteAlarmFile(io, egg_dir);
            }
        }

        lease.releaseLease(io, egg_dir, self.epochs[slot_idx], now_ms);

        if (reaped.clean_hibernate) {
            self.hibernations_total += 1;
            log.emit(cfg.node_id, "egg_hibernate", app_name, egg_id, "\"epoch\":{d}", .{self.epochs[slot_idx]});
            if (cfg.s3Enabled()) {
                var db_buf: [config.MAX_PATH_BYTES]u8 = undefined;
                if (std.fmt.bufPrint(&db_buf, "{s}/egg.db", .{egg_dir})) |db_path| {
                    storage.pushSnapshot(io, allocator, cfg, app_name, egg_id, db_path, self.epochs[slot_idx]) catch |err| {
                        log.emit(cfg.node_id, "s3_push_error", app_name, egg_id, "\"err\":\"{s}\"", .{@errorName(err)});
                    };
                    self.s3_pushes_total += 1;
                } else |_| {}
                storage.releaseRemoteLease(
                    io,
                    allocator,
                    cfg,
                    app_name,
                    egg_id,
                    self.epochs[slot_idx],
                    self.getEtag(slot_idx),
                    now_ms,
                );
            }
        } else {
            self.crashes_total += 1;
            log.emit(cfg.node_id, "egg_crash", app_name, egg_id, "\"pid\":{d}", .{reaped.pid});
        }
        self.clearSlot(slot_idx);
    }

    pub fn reapExited(
        self: *EggTable,
        io: std.Io,
        cfg: config.Config,
        allocator: std.mem.Allocator,
        now_ms: i64,
        alarms: ?*alarm_mod.AlarmTable,
    ) void {
        var iter: usize = 0;
        while (iter < config.MAX_EGGS) : (iter += 1) {
            const reaped = self.reapNextExited() orelse break;
            self.finishReapedSlot(reaped, io, cfg, allocator, now_ms, alarms);
        }
    }

    pub fn terminateAll(self: *EggTable, io: std.Io, cfg: config.Config, allocator: std.mem.Allocator) void {
        for (0..config.MAX_EGGS) |i| {
            if (self.states[i] == .free) continue;
            self.killSlot(@intCast(i), .TERM);
        }

        const ts = std.c.timespec{ .sec = 0, .nsec = 50_000_000 };
        _ = std.c.nanosleep(&ts, null);
        self.reapExited(io, cfg, allocator, nowMs(), null);

        for (0..config.MAX_EGGS) |i| {
            if (self.states[i] == .free) continue;
            self.killSlot(@intCast(i), .KILL);
        }
        self.reapExited(io, cfg, allocator, nowMs(), null);
    }

    fn findByPid(self: *const EggTable, pid: std.posix.pid_t) ?u16 {
        assert(pid > 0);
        for (0..config.MAX_EGGS) |i| {
            if (self.states[i] != .free and self.pids[i] == pid) {
                return @intCast(i);
            }
        }
        return null;
    }
};

pub fn resolvePathStrict(io: std.Io, path: []const u8, out: *[config.MAX_PATH_BYTES]u8) ![]const u8 {
    var tmp: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.cwd().realPathFile(io, path, &tmp);
    if (n > out.len) return error.NameTooLong;
    @memcpy(out[0..n], tmp[0..n]);
    return out[0..n];
}

fn resolvePath(io: std.Io, path: []const u8, out: *[config.MAX_PATH_BYTES]u8) []const u8 {
    var tmp: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.cwd().realPathFile(io, path, &tmp)) |n| {
        if (n <= out.len) {
            @memcpy(out[0..n], tmp[0..n]);
            return out[0..n];
        }
    } else |_| {}
    const len = @min(path.len, out.len);
    @memcpy(out[0..len], path[0..len]);
    return out[0..len];
}

fn sendZygoteActivate(
    io: std.Io,
    port: u16,
    token: []const u8,
    egg_id: []const u8,
    db_abs: []const u8,
    egg_dir_abs: []const u8,
) !bool {
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    storage.setSocketTimeouts(stream.socket.handle, config.INTERNAL_IO_TIMEOUT_SEC);

    var body_buf: [config.MAX_PATH_BYTES * 2 + 256]u8 = undefined;
    const body = try std.fmt.bufPrint(
        &body_buf,
        "{{\"id\":\"{s}\",\"db\":\"{s}\",\"dir\":\"{s}\"}}",
        .{ egg_id, db_abs, egg_dir_abs },
    );
    var head_buf: [512]u8 = undefined;
    const head = try std.fmt.bufPrint(
        &head_buf,
        "POST /__eggs/activate HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Eggs-Internal-Token: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ token, body.len },
    );
    var wbuf: [512]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(head);
    try w.interface.writeAll(body);
    try w.interface.flush();

    var rbuf: [256]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var resp: [256]u8 = undefined;
    const n = r.interface.readSliceShort(&resp) catch return false;
    return std.mem.startsWith(u8, resp[0..n], "HTTP/1.1 200");
}

test "EggTable multi-app allocate, warm, hibernate, clear" {
    var table: EggTable = undefined;
    table.init();

    const idx1 = table.allocateSlot(0, "alpha", 19000, 1000) orelse unreachable;
    const idx2 = table.allocateSlot(1, "alpha", 19000, 1000) orelse unreachable;
    try std.testing.expect(idx1 != idx2);
    try std.testing.expectEqual(@as(?u16, idx1), table.findByKey(0, "alpha"));
    try std.testing.expectEqual(@as(?u16, idx2), table.findByKey(1, "alpha"));

    table.markWarm(idx1, 1010);
    try std.testing.expectEqual(EggState.warm, table.states[idx1]);

    table.beginHibernate(idx1, 5000);
    try std.testing.expectEqual(EggState.hibernating, table.states[idx1]);

    table.clearSlot(idx1);
    try std.testing.expectEqual(EggState.free, table.states[idx1]);
    try std.testing.expectEqual(@as(?u16, null), table.findByKey(0, "alpha"));
    try std.testing.expectEqual(@as(?u16, idx2), table.findByKey(1, "alpha"));

    // LRU eviction selection skips busy eggs and picks lowest last_active_ms.
    table.markWarm(idx2, 2000);
    const idx3 = table.allocateSlot(0, "beta", 19000, 1500) orelse unreachable;
    try std.testing.expectEqual(idx1, idx3);
    try std.testing.expect(table.slot_gen[idx3] > 1);
    table.markWarm(idx3, 1500);
    try std.testing.expectEqual(@as(?u16, idx3), table.findLruIdleSlot());
    table.in_flight[idx3] = 1;
    try std.testing.expectEqual(@as(?u16, idx2), table.findLruIdleSlot());

    // Hibernating slots do not count toward warmOrHatchingCount.
    table.in_flight[idx3] = 0;
    try std.testing.expectEqual(@as(u16, 2), table.warmOrHatchingCount());
    table.beginHibernate(idx3, 2100);
    try std.testing.expectEqual(@as(u16, 2), table.activeCount());
    try std.testing.expectEqual(@as(u16, 1), table.warmOrHatchingCount());

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var pbuf: [config.MAX_PATH_BYTES]u8 = undefined;
    const cwd = try resolvePathStrict(threaded.io(), ".", &pbuf);
    try std.testing.expect(cwd.len > 0);
}
