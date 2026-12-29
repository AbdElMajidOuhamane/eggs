//! Fixed-capacity asynchronous S3 worker pool.
//! Offloads blocking S3/R2 HTTP/TLS calls off the main libxev event loop onto
//! bounded worker threads communicating via zero-allocation ring queues.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const config = @import("../core/config.zig");
const storage = @import("s3.zig");
const wal = @import("wal.zig");

pub const MAX_S3_JOBS: usize = 64;
pub const MAX_S3_DONE: usize = MAX_S3_JOBS * 2;
pub const S3_WORKER_THREADS: usize = 4;
pub const MAX_SCANNED_ALARMS: usize = 32;
const WORKER_STACK_BYTES: usize = 512 * 1024;

comptime {
    assert(MAX_S3_JOBS > 0);
    assert(std.math.isPowerOfTwo(MAX_S3_JOBS));
    assert(std.math.isPowerOfTwo(MAX_S3_DONE));
    assert(MAX_S3_DONE >= MAX_S3_JOBS);
    assert(S3_WORKER_THREADS > 0);
    assert(MAX_SCANNED_ALARMS > 0);
}

pub fn RingQueue(comptime T: type, comptime CAP: usize) type {
    comptime {
        assert(CAP > 0);
        assert(std.math.isPowerOfTwo(CAP));
    }
    return struct {
        const Self = @This();

        items: [CAP]T = undefined,
        head: u32 = 0,
        tail: u32 = 0,
        len: u32 = 0,

        pub fn init(self: *Self) void {
            self.head = 0;
            self.tail = 0;
            self.len = 0;
            self.checkInvariants();
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.len == 0;
        }

        pub fn isFull(self: *const Self) bool {
            return self.len == CAP;
        }

        pub fn push(self: *Self, item: T) bool {
            self.checkInvariants();
            if (self.len == CAP) return false;
            self.items[self.tail] = item;
            self.tail = @intCast((@as(usize, self.tail) + 1) & (CAP - 1));
            self.len += 1;
            self.checkInvariants();
            return true;
        }

        pub fn pop(self: *Self) ?T {
            self.checkInvariants();
            if (self.len == 0) return null;
            const item = self.items[self.head];
            self.head = @intCast((@as(usize, self.head) + 1) & (CAP - 1));
            self.len -= 1;
            self.checkInvariants();
            return item;
        }

        pub fn checkInvariants(self: *const Self) void {
            assert(self.len <= CAP);
            assert(self.head < CAP);
            assert(self.tail < CAP);
            assert(((@as(usize, self.head) + @as(usize, self.len)) & (CAP - 1)) == self.tail);
        }
    };
}

pub const S3JobKind = enum(u8) {
    hatch_sync = 0,
    lease_renew = 1,
    backup = 2,
    hibernate_push = 3,
    alarm_scan = 4,
    push_alarm = 5,
    delete_alarm = 6,
};

pub const S3Job = struct {
    kind: S3JobKind,
    egg_idx: u16 = 0,
    slot_gen: u64 = 0,
    app_idx: u8 = 0,
    pid: std.posix.pid_t = 0,
    epoch: u64 = 0,
    snapshot_base_epoch: u64 = 0,
    wal_seq: u32 = 0,
    wal_offset: usize = 0,
    now_ms: i64 = 0,
    wall_now_ms: i64 = 0,
    fire_at_ms: i64 = 0,

    app_name: [config.MAX_APP_NAME_LEN]u8 = @splat(0),
    app_name_len: u8 = 0,
    egg_id: [config.MAX_EGG_ID_LEN]u8 = @splat(0),
    egg_id_len: u8 = 0,
    db_path: [config.MAX_PATH_BYTES]u8 = @splat(0),
    db_path_len: u16 = 0,
    etag: [storage.MAX_ETAG_LEN]u8 = @splat(0),
    etag_len: u8 = 0,

    pub fn appSlice(self: *const S3Job) []const u8 {
        assert(self.app_name_len <= self.app_name.len);
        return self.app_name[0..self.app_name_len];
    }

    pub fn idSlice(self: *const S3Job) []const u8 {
        assert(self.egg_id_len <= self.egg_id.len);
        return self.egg_id[0..self.egg_id_len];
    }

    pub fn dbPathSlice(self: *const S3Job) []const u8 {
        assert(self.db_path_len <= self.db_path.len);
        return self.db_path[0..self.db_path_len];
    }

    pub fn etagSlice(self: *const S3Job) []const u8 {
        assert(self.etag_len <= self.etag.len);
        return self.etag[0..self.etag_len];
    }

    pub fn setApp(self: *S3Job, app: []const u8) void {
        assert(app.len <= self.app_name.len);
        @memcpy(self.app_name[0..app.len], app);
        self.app_name_len = @intCast(app.len);
    }

    pub fn setId(self: *S3Job, id: []const u8) void {
        assert(id.len <= self.egg_id.len);
        @memcpy(self.egg_id[0..id.len], id);
        self.egg_id_len = @intCast(id.len);
    }

    pub fn setDbPath(self: *S3Job, path: []const u8) void {
        assert(path.len <= self.db_path.len);
        @memcpy(self.db_path[0..path.len], path);
        self.db_path_len = @intCast(path.len);
    }

    pub fn setEtag(self: *S3Job, etag: []const u8) void {
        assert(etag.len <= self.etag.len);
        @memcpy(self.etag[0..etag.len], etag);
        self.etag_len = @intCast(etag.len);
    }
};

pub const HatchSyncResult = struct {
    lease: storage.RemoteLease,
    pull: storage.PullResult,
};

pub const HatchOutcome = union(enum) {
    acquired: HatchSyncResult,
    owned_by_peer: storage.PeerOwner,
    lease_conflict,
    failed,
};

pub const LeaseRenewOutcome = struct {
    status: storage.LeaseRenewResult,
    etag: [storage.MAX_ETAG_LEN]u8 = @splat(0),
    etag_len: u8 = 0,
    expires_wall_ms: i64 = 0,
};

pub const BackupOutcome = struct {
    ok: bool = false,
    is_wal: bool = false,
    base_epoch: u64 = 0,
    wal_seq: u32 = 0,
    wal_offset: usize = 0,
};

pub const S3ResultPayload = union(enum) {
    hatch_sync: HatchOutcome,
    lease_renew: LeaseRenewOutcome,
    backup: BackupOutcome,
    hibernate_push: struct { pushed: bool },
    alarm_scan: struct { count: u8 },
};

pub const S3Result = struct {
    egg_idx: u16,
    slot_gen: u64,
    payload: S3ResultPayload,
};

pub const ScannedAlarm = struct {
    app: [config.MAX_APP_NAME_LEN]u8 = @splat(0),
    app_len: u8 = 0,
    id: [config.MAX_EGG_ID_LEN]u8 = @splat(0),
    id_len: u8 = 0,
    fire_at_ms: i64 = 0,

    pub fn appSlice(self: *const ScannedAlarm) []const u8 {
        assert(self.app_len <= self.app.len);
        return self.app[0..self.app_len];
    }

    pub fn idSlice(self: *const ScannedAlarm) []const u8 {
        assert(self.id_len <= self.id.len);
        return self.id[0..self.id_len];
    }
};

pub const S3WorkerPool = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    submit_q: RingQueue(S3Job, MAX_S3_JOBS) = .{},
    done_q: RingQueue(S3Result, MAX_S3_DONE) = .{},
    in_flight: u32 = 0,
    alarm_scan_items: [MAX_SCANNED_ALARMS]ScannedAlarm = undefined,
    alarm_scan_count: u8 = 0,

    threads: [S3_WORKER_THREADS]?std.Thread = @splat(null),
    thread_count: u8 = 0,
    active: bool = false,
    stopping: bool = false,

    io: std.Io = undefined,
    allocator: std.mem.Allocator = undefined,
    cfg: config.Config = undefined,
    wake_fn: ?*const fn (?*anyopaque) void = null,
    wake_ctx: ?*anyopaque = null,

    pub fn init(self: *S3WorkerPool) void {
        self.mutex = .init;
        self.cond = .init;
        self.submit_q.init();
        self.done_q.init();
        self.in_flight = 0;
        self.alarm_scan_count = 0;
        self.threads = @splat(null);
        self.thread_count = 0;
        self.active = false;
        self.stopping = false;
        self.wake_fn = null;
        self.wake_ctx = null;
    }

    pub fn start(
        self: *S3WorkerPool,
        io: std.Io,
        allocator: std.mem.Allocator,
        cfg: config.Config,
        wake_fn: ?*const fn (?*anyopaque) void,
        wake_ctx: ?*anyopaque,
    ) !void {
        assert(!self.active);
        assert(cfg.s3Enabled());

        self.io = io;
        self.allocator = allocator;
        self.cfg = cfg;
        self.wake_fn = wake_fn;
        self.wake_ctx = wake_ctx;
        self.submit_q.init();
        self.done_q.init();
        self.in_flight = 0;
        self.alarm_scan_count = 0;
        self.stopping = false;
        self.thread_count = 0;
        self.active = true;

        var spawned: u8 = 0;
        errdefer self.stop();
        while (spawned < S3_WORKER_THREADS) : (spawned += 1) {
            const th = try std.Thread.spawn(.{ .stack_size = WORKER_STACK_BYTES }, workerLoop, .{self});
            self.threads[spawned] = th;
            self.thread_count = spawned + 1;
        }
        assert(self.thread_count == S3_WORKER_THREADS);
    }

    pub fn stop(self: *S3WorkerPool) void {
        if (!self.active and self.thread_count == 0) return;

        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);

        var i: u8 = 0;
        while (i < self.thread_count) : (i += 1) {
            if (self.threads[i]) |th| {
                th.join();
                self.threads[i] = null;
            }
        }
        self.thread_count = 0;
        self.active = false;
        self.stopping = false;
    }

    pub fn submit(self: *S3WorkerPool, job: S3Job) bool {
        if (!self.active) return false;
        self.mutex.lockUncancelable(self.io);
        const ok = if (!self.stopping and self.in_flight < MAX_S3_JOBS) blk: {
            const pushed = self.submit_q.push(job);
            assert(pushed);
            self.in_flight += 1;
            assert(self.in_flight <= MAX_S3_JOBS);
            break :blk true;
        } else false;
        if (ok) self.cond.signal(self.io);
        self.mutex.unlock(self.io);
        return ok;
    }

    pub fn pollResult(self: *S3WorkerPool) ?S3Result {
        if (!self.active and self.done_q.isEmpty()) return null;
        self.mutex.lockUncancelable(self.io);
        const res = self.done_q.pop();
        if (res != null) {
            assert(self.in_flight > 0);
            self.in_flight -= 1;
        }
        self.mutex.unlock(self.io);
        return res;
    }

    pub fn copyAlarmScan(self: *S3WorkerPool, out: *[MAX_SCANNED_ALARMS]ScannedAlarm) u8 {
        self.mutex.lockUncancelable(self.io);
        const count = self.alarm_scan_count;
        assert(count <= MAX_SCANNED_ALARMS);
        var i: u8 = 0;
        while (i < count) : (i += 1) {
            out[i] = self.alarm_scan_items[i];
        }
        self.alarm_scan_count = 0;
        self.mutex.unlock(self.io);
        return count;
    }

    fn pushResult(self: *S3WorkerPool, res: S3Result) void {
        self.mutex.lockUncancelable(self.io);
        const pushed = self.done_q.push(res);
        assert(pushed);
        self.mutex.unlock(self.io);
        if (self.wake_fn) |wfn| wfn(self.wake_ctx);
    }

    fn workerLoop(self: *S3WorkerPool) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.submit_q.isEmpty() and !self.stopping) {
                self.cond.waitUncancelable(self.io, &self.mutex);
            }
            if (self.stopping and self.submit_q.isEmpty()) {
                self.mutex.unlock(self.io);
                return;
            }
            const job = self.submit_q.pop().?;
            self.mutex.unlock(self.io);

            self.executeJob(job);
        }
    }

    fn finishFireAndForget(self: *S3WorkerPool) void {
        self.mutex.lockUncancelable(self.io);
        assert(self.in_flight > 0);
        self.in_flight -= 1;
        self.mutex.unlock(self.io);
    }

    fn executeJob(self: *S3WorkerPool, job: S3Job) void {
        switch (job.kind) {
            .hatch_sync => self.pushResult(.{
                .egg_idx = job.egg_idx,
                .slot_gen = job.slot_gen,
                .payload = .{ .hatch_sync = self.execHatchSync(job) },
            }),
            .lease_renew => self.pushResult(.{
                .egg_idx = job.egg_idx,
                .slot_gen = job.slot_gen,
                .payload = .{ .lease_renew = self.execLeaseRenew(job) },
            }),
            .backup => self.pushResult(.{
                .egg_idx = job.egg_idx,
                .slot_gen = job.slot_gen,
                .payload = .{ .backup = self.execBackup(job) },
            }),
            .hibernate_push => self.pushResult(.{
                .egg_idx = job.egg_idx,
                .slot_gen = job.slot_gen,
                .payload = .{ .hibernate_push = .{ .pushed = self.execHibernatePush(job) } },
            }),
            .alarm_scan => self.pushResult(.{
                .egg_idx = 0,
                .slot_gen = 0,
                .payload = .{ .alarm_scan = .{ .count = self.execAlarmScan() } },
            }),
            .push_alarm => {
                storage.pushRemoteAlarm(
                    self.io,
                    self.allocator,
                    self.cfg,
                    job.appSlice(),
                    job.idSlice(),
                    job.fire_at_ms,
                ) catch {};
                self.finishFireAndForget();
            },
            .delete_alarm => {
                storage.deleteRemoteAlarm(
                    self.io,
                    self.allocator,
                    self.cfg,
                    job.appSlice(),
                    job.idSlice(),
                );
                self.finishFireAndForget();
            },
        }
    }

    fn execHatchSync(self: *S3WorkerPool, job: S3Job) HatchOutcome {
        const lease_res = storage.acquireRemoteLease(
            self.io,
            self.allocator,
            self.cfg,
            job.appSlice(),
            job.idSlice(),
            job.pid,
            job.now_ms,
            job.wall_now_ms,
        ) catch |err| {
            if (err == storage.StorageError.LeaseConflict) return .lease_conflict;
            return .failed;
        };

        return switch (lease_res) {
            .owned_by_peer => |peer| .{ .owned_by_peer = peer },
            .acquired => |rlease| blk: {
                const pull_res = storage.pullSnapshot(
                    self.io,
                    self.allocator,
                    self.cfg,
                    job.appSlice(),
                    job.idSlice(),
                    job.dbPathSlice(),
                    rlease.epoch,
                ) catch break :blk .failed;
                break :blk .{ .acquired = .{ .lease = rlease, .pull = pull_res } };
            },
        };
    }

    fn execLeaseRenew(self: *S3WorkerPool, job: S3Job) LeaseRenewOutcome {
        var etag_buf: [storage.MAX_ETAG_LEN]u8 = @splat(0);
        var etag_len: u8 = job.etag_len;
        if (etag_len > 0) @memcpy(etag_buf[0..etag_len], job.etag[0..etag_len]);

        const status = storage.renewRemoteLease(
            self.io,
            self.allocator,
            self.cfg,
            job.appSlice(),
            job.idSlice(),
            job.pid,
            job.epoch,
            &etag_buf,
            &etag_len,
            job.now_ms,
            job.wall_now_ms,
        );
        return .{
            .status = status,
            .etag = etag_buf,
            .etag_len = etag_len,
            .expires_wall_ms = job.wall_now_ms +| config.LEASE_TTL_MS,
        };
    }

    fn tryWalDeltaUpload(self: *S3WorkerPool, job: S3Job) ?BackupOutcome {
        if (job.snapshot_base_epoch == 0) return null;
        const db_path = job.dbPathSlice();
        var wal_path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        const wal_path = std.fmt.bufPrint(&wal_path_buf, "{s}-wal", .{db_path}) catch return null;
        const f = std.Io.Dir.cwd().openFile(self.io, wal_path, .{}) catch return null;
        defer f.close(self.io);
        const stat = f.stat(self.io) catch return null;
        if (stat.size == 0 or stat.size > config.MAX_SNAPSHOT_BYTES) return null;

        const bytes = self.allocator.alloc(u8, @intCast(stat.size)) catch return null;
        defer self.allocator.free(bytes);
        var rbuf: [4096]u8 = undefined;
        var r = f.reader(self.io, &rbuf);
        var total: usize = 0;
        while (total < bytes.len) {
            const n = r.interface.readSliceShort(bytes[total..]) catch return null;
            if (n == 0) break;
            total += n;
        }
        const summary = wal.inspectWal(bytes[0..total]) catch return null;
        const delta = wal.extractWalDelta(bytes[0..total], job.wal_offset) orelse return null;
        const next_seq = job.wal_seq + 1;
        storage.pushWalSegment(
            self.io,
            self.allocator,
            self.cfg,
            job.appSlice(),
            job.idSlice(),
            job.snapshot_base_epoch,
            next_seq,
            delta,
        ) catch return null;
        storage.pushManifest(self.io, self.allocator, self.cfg, job.appSlice(), job.idSlice(), .{
            .base_epoch = job.snapshot_base_epoch,
            .wal_seq = next_seq,
            .frame_count = summary.valid_frames,
            .page_size = summary.header.page_size,
        }) catch return null;
        return .{
            .ok = true,
            .is_wal = true,
            .base_epoch = job.snapshot_base_epoch,
            .wal_seq = next_seq,
            .wal_offset = summary.valid_bytes,
        };
    }

    fn execBackup(self: *S3WorkerPool, job: S3Job) BackupOutcome {
        if (self.tryWalDeltaUpload(job)) |wal_out| return wal_out;
        storage.pushSnapshot(
            self.io,
            self.allocator,
            self.cfg,
            job.appSlice(),
            job.idSlice(),
            job.dbPathSlice(),
            job.epoch,
        ) catch return .{ .ok = false };
        return .{
            .ok = true,
            .is_wal = false,
            .base_epoch = job.epoch,
            .wal_seq = 0,
            .wal_offset = 0,
        };
    }

    fn execHibernatePush(self: *S3WorkerPool, job: S3Job) bool {
        var pushed = false;
        if (job.db_path_len > 0) {
            storage.pushSnapshot(
                self.io,
                self.allocator,
                self.cfg,
                job.appSlice(),
                job.idSlice(),
                job.dbPathSlice(),
                job.epoch,
            ) catch {};
            pushed = true;
        }
        storage.releaseRemoteLease(
            self.io,
            self.allocator,
            self.cfg,
            job.appSlice(),
            job.idSlice(),
            job.epoch,
            job.etagSlice(),
            job.now_ms,
        );
        return pushed;
    }

    fn execAlarmScan(self: *S3WorkerPool) u8 {
        var keys: [MAX_SCANNED_ALARMS]storage.RemoteAlarmKey = undefined;
        const count = storage.listRemoteAlarmKeys(self.io, self.allocator, self.cfg, &keys);
        var out: [MAX_SCANNED_ALARMS]ScannedAlarm = undefined;
        var out_len: u8 = 0;
        var i: usize = 0;
        while (i < count and out_len < MAX_SCANNED_ALARMS) : (i += 1) {
            const app = keys[i].appSlice();
            const id = keys[i].idSlice();
            const fire_at = storage.pullRemoteAlarm(self.io, self.allocator, self.cfg, app, id) orelse continue;
            var item: ScannedAlarm = .{ .fire_at_ms = fire_at };
            @memcpy(item.app[0..app.len], app);
            item.app_len = @intCast(app.len);
            @memcpy(item.id[0..id.len], id);
            item.id_len = @intCast(id.len);
            out[out_len] = item;
            out_len += 1;
        }
        self.mutex.lockUncancelable(self.io);
        var j: u8 = 0;
        while (j < out_len) : (j += 1) {
            self.alarm_scan_items[j] = out[j];
        }
        self.alarm_scan_count = out_len;
        self.mutex.unlock(self.io);
        return out_len;
    }
};

test "RingQueue wrap-around, capacity bounds, and empty behavior" {
    var q: RingQueue(u32, 4) = .{};
    q.init();
    try std.testing.expect(q.isEmpty());
    try std.testing.expect(!q.isFull());
    try std.testing.expectEqual(@as(?u32, null), q.pop());

    try std.testing.expect(q.push(1));
    try std.testing.expect(q.push(2));
    try std.testing.expect(q.push(3));
    try std.testing.expect(q.push(4));
    try std.testing.expect(q.isFull());
    try std.testing.expect(!q.push(5));

    try std.testing.expectEqual(@as(?u32, 1), q.pop());
    try std.testing.expectEqual(@as(?u32, 2), q.pop());
    try std.testing.expect(q.push(5));
    try std.testing.expect(q.push(6));
    try std.testing.expect(q.isFull());
    try std.testing.expectEqual(@as(?u32, 3), q.pop());
    try std.testing.expectEqual(@as(?u32, 4), q.pop());
    try std.testing.expectEqual(@as(?u32, 5), q.pop());
    try std.testing.expectEqual(@as(?u32, 6), q.pop());
    try std.testing.expect(q.isEmpty());
}

const MockS3Ctx = struct {
    listen_fd: std.posix.socket_t,
    stop: std.atomic.Value(bool) = .{ .raw = false },
    conflict_next: std.atomic.Value(bool) = .{ .raw = false },
    peer_lease: std.atomic.Value(bool) = .{ .raw = false },
    last_alarm: [64]u8 = @splat(0),
    last_alarm_len: usize = 0,
    mu: std.atomic.Value(bool) = .{ .raw = false },

    fn serve(self: *MockS3Ctx) void {
        while (!self.stop.load(.acquire)) {
            var pfd = [_]std.posix.pollfd{.{
                .fd = self.listen_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const prc = std.posix.poll(&pfd, 25) catch break;
            if (prc <= 0) continue;
            const cfd = std.c.accept(self.listen_fd, null, null);
            if (cfd < 0) continue;
            defer _ = std.c.close(cfd);
            self.handleClient(cfd);
        }
    }

    fn handleClient(self: *MockS3Ctx, cfd: std.posix.socket_t) void {
        var buf: [8192]u8 = undefined;
        var total: usize = 0;
        while (total < buf.len) {
            const n = std.c.read(cfd, buf[total..].ptr, buf.len - total);
            if (n <= 0) break;
            total += @intCast(n);
            if (std.mem.indexOf(u8, buf[0..total], "\r\n\r\n")) |he| {
                const head = buf[0..he];
                const cl = parseContentLen(head);
                if (total >= he + 4 + cl) break;
            }
        }
        const req = buf[0..total];
        const line_end = std.mem.indexOf(u8, req, "\r\n") orelse return;
        const line = req[0..line_end];
        var it = std.mem.splitScalar(u8, line, ' ');
        const method = it.next() orelse return;
        const path = it.next() orelse return;
        const body_start = (std.mem.indexOf(u8, req, "\r\n\r\n") orelse return) + 4;
        const body = req[body_start..];

        if (std.mem.eql(u8, method, "GET") and std.mem.indexOf(u8, path, "list-type=2") != null) {
            const xml = "<ListBucketResult><Contents><Key>eggs/default/a1/alarm.json</Key></Contents></ListBucketResult>";
            writeHttp(cfd, "200 OK", xml, "\"xml1\"");
            return;
        }
        if (std.mem.eql(u8, method, "GET") and std.mem.endsWith(u8, path, "/lease.json")) {
            if (self.peer_lease.load(.acquire)) {
                const peer_json = "{\"epoch\":2,\"node\":\"node-2\",\"addr\":\"10.0.0.9:8787\",\"state\":\"active\",\"expires_ms\":9999999999999}";
                writeHttp(cfd, "200 OK", peer_json, "\"p1\"");
            } else {
                writeHttp(cfd, "404 Not Found", "", null);
            }
            return;
        }
        if (std.mem.eql(u8, method, "PUT") and std.mem.endsWith(u8, path, "/lease.json")) {
            if (self.conflict_next.swap(false, .acq_rel)) {
                writeHttp(cfd, "412 Precondition Failed", "", null);
            } else {
                writeHttp(cfd, "200 OK", "", "\"et-new\"");
            }
            return;
        }
        if (std.mem.eql(u8, method, "PUT") and std.mem.endsWith(u8, path, "/alarm.json")) {
            while (self.mu.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {}
            const n = @min(body.len, self.last_alarm.len);
            @memcpy(self.last_alarm[0..n], body[0..n]);
            self.last_alarm_len = n;
            self.mu.store(false, .release);
            writeHttp(cfd, "200 OK", "", "\"a1\"");
            return;
        }
        if (std.mem.eql(u8, method, "GET") and std.mem.endsWith(u8, path, "/alarm.json")) {
            while (self.mu.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {}
            var tmp: [64]u8 = undefined;
            const n = self.last_alarm_len;
            @memcpy(tmp[0..n], self.last_alarm[0..n]);
            self.mu.store(false, .release);
            if (n > 0) {
                writeHttp(cfd, "200 OK", tmp[0..n], "\"a1\"");
            } else {
                writeHttp(cfd, "404 Not Found", "", null);
            }
            return;
        }
        if (std.mem.eql(u8, method, "DELETE")) {
            while (self.mu.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {}
            self.last_alarm_len = 0;
            self.mu.store(false, .release);
            writeHttp(cfd, "204 No Content", "", null);
            return;
        }
        if (std.mem.eql(u8, method, "PUT")) {
            writeHttp(cfd, "200 OK", "", "\"ok1\"");
            return;
        }
        writeHttp(cfd, "404 Not Found", "", null);
    }

    fn parseContentLen(head: []const u8) usize {
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        while (lines.next()) |line| {
            if (line.len > 15 and std.ascii.eqlIgnoreCase(line[0..15], "content-length:")) {
                return std.fmt.parseInt(usize, std.mem.trim(u8, line[15..], " \t"), 10) catch 0;
            }
        }
        return 0;
    }

    fn writeHttp(cfd: std.posix.socket_t, status: []const u8, body: []const u8, etag: ?[]const u8) void {
        var hdr_buf: [512]u8 = undefined;
        const hdr = if (etag) |et|
            std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 {s}\r\nETag: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, et, body.len }) catch return
        else
            std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, body.len }) catch return;
        _ = std.c.write(cfd, hdr.ptr, hdr.len);
        if (body.len > 0) _ = std.c.write(cfd, body.ptr, body.len);
    }
};

fn wakeCounter(ctx: ?*anyopaque) void {
    const cnt: *std.atomic.Value(u32) = @ptrCast(@alignCast(ctx.?));
    _ = cnt.fetchAdd(1, .release);
}

fn waitNextResult(pool: *S3WorkerPool, io: std.Io) !S3Result {
    var spins: u32 = 0;
    while (spins < 400) : (spins += 1) {
        if (pool.pollResult()) |res| return res;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TimedOut;
}

test "S3WorkerPool executes hatch, renew, backup, hibernate, and alarm jobs" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const listen_fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    try std.testing.expect(listen_fd >= 0);
    defer _ = std.c.close(listen_fd);
    var sa: std.posix.sockaddr.in = .{
        .family = std.posix.AF.INET,
        .port = 0,
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
    };
    if (builtin.os.tag == .macos) sa.len = @sizeOf(std.posix.sockaddr.in);
    try std.testing.expectEqual(@as(c_int, 0), std.c.bind(listen_fd, @ptrCast(&sa), @sizeOf(std.posix.sockaddr.in)));
    try std.testing.expectEqual(@as(c_int, 0), std.c.listen(listen_fd, 16));
    var bound: std.posix.sockaddr.in = undefined;
    var blen: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.in);
    try std.testing.expectEqual(@as(c_int, 0), std.c.getsockname(listen_fd, @ptrCast(&bound), &blen));
    const port = std.mem.bigToNative(u16, bound.port);

    var mock: MockS3Ctx = .{ .listen_fd = listen_fd };
    const srv_thr = try std.Thread.spawn(.{}, MockS3Ctx.serve, .{&mock});
    defer {
        mock.stop.store(true, .release);
        srv_thr.join();
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_file = try tmp.dir.createFile(io, "egg.db", .{});
    try db_file.writeStreamingAll(io, "SQLite test bytes");
    db_file.close(io);
    var db_path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const db_len = try tmp.dir.realPathFile(io, "egg.db", &db_path_buf);
    const db_path = db_path_buf[0..db_len];

    var ep_buf: [64]u8 = undefined;
    const ep = try std.fmt.bufPrint(&ep_buf, "http://127.0.0.1:{d}", .{port});
    const cfg: config.Config = .{
        .node_id = "node-1",
        .s3_endpoint = ep,
        .s3_bucket = "bucket",
    };

    var wakes: std.atomic.Value(u32) = .{ .raw = 0 };
    var pool: S3WorkerPool = .{};
    pool.init();
    try std.testing.expect(!pool.submit(.{ .kind = .alarm_scan }));
    try pool.start(io, std.testing.allocator, cfg, wakeCounter, &wakes);
    defer pool.stop();

    // 1. Hatch sync acquired
    var hj: S3Job = .{ .kind = .hatch_sync, .egg_idx = 3, .slot_gen = 7, .pid = 42, .now_ms = 100, .wall_now_ms = 1000 };
    hj.setApp("default");
    hj.setId("a1");
    hj.setDbPath(db_path);
    try std.testing.expect(pool.submit(hj));
    const hr1 = try waitNextResult(&pool, io);
    try std.testing.expectEqual(@as(u16, 3), hr1.egg_idx);
    try std.testing.expectEqual(@as(u64, 7), hr1.slot_gen);
    try std.testing.expect(hr1.payload.hatch_sync == .acquired);

    // 2. Hatch sync 412 lease conflict
    mock.conflict_next.store(true, .release);
    try std.testing.expect(pool.submit(hj));
    const hr2 = try waitNextResult(&pool, io);
    try std.testing.expect(hr2.payload.hatch_sync == .lease_conflict);

    // 3. Hatch sync owned_by_peer
    mock.peer_lease.store(true, .release);
    try std.testing.expect(pool.submit(hj));
    const hr3 = try waitNextResult(&pool, io);
    try std.testing.expect(hr3.payload.hatch_sync == .owned_by_peer);
    try std.testing.expectEqualStrings("10.0.0.9", hr3.payload.hatch_sync.owned_by_peer.hostSlice());
    mock.peer_lease.store(false, .release);

    // 4. Lease renew ok + lost_lease
    var rj: S3Job = .{ .kind = .lease_renew, .egg_idx = 3, .slot_gen = 7, .pid = 42, .epoch = 1, .now_ms = 200, .wall_now_ms = 2000 };
    rj.setApp("default");
    rj.setId("a1");
    rj.setEtag("\"et-old\"");
    try std.testing.expect(pool.submit(rj));
    const rr1 = try waitNextResult(&pool, io);
    try std.testing.expectEqual(storage.LeaseRenewResult.ok, rr1.payload.lease_renew.status);
    try std.testing.expectEqualStrings("\"et-new\"", rr1.payload.lease_renew.etag[0..rr1.payload.lease_renew.etag_len]);

    mock.conflict_next.store(true, .release);
    try std.testing.expect(pool.submit(rj));
    const rr2 = try waitNextResult(&pool, io);
    try std.testing.expectEqual(storage.LeaseRenewResult.lost_lease, rr2.payload.lease_renew.status);

    // 5. Backup snapshot
    var bj: S3Job = .{ .kind = .backup, .egg_idx = 3, .slot_gen = 7, .epoch = 1 };
    bj.setApp("default");
    bj.setId("a1");
    bj.setDbPath(db_path);
    try std.testing.expect(pool.submit(bj));
    const br = try waitNextResult(&pool, io);
    try std.testing.expect(br.payload.backup.ok);
    try std.testing.expect(!br.payload.backup.is_wal);

    // 6. Backup WAL delta
    const page_size: u32 = 512;
    const frame_sz: usize = wal.WAL_FRAME_HEADER_SIZE + page_size;
    var wal_bytes: [wal.WAL_HEADER_SIZE + frame_sz]u8 = @splat(0);
    std.mem.writeInt(u32, wal_bytes[0..4], wal.WAL_MAGIC_LE, .big);
    std.mem.writeInt(u32, wal_bytes[4..8], wal.WAL_FORMAT_VERSION, .big);
    std.mem.writeInt(u32, wal_bytes[8..12], page_size, .big);
    std.mem.writeInt(u32, wal_bytes[12..16], 1, .big);
    std.mem.writeInt(u32, wal_bytes[16..20], 0x11223344, .big);
    std.mem.writeInt(u32, wal_bytes[20..24], 0x55667788, .big);
    const hdr_sum = wal.walChecksum(wal_bytes[0..24], false, 0, 0);
    std.mem.writeInt(u32, wal_bytes[24..28], hdr_sum[0], .big);
    std.mem.writeInt(u32, wal_bytes[28..32], hdr_sum[1], .big);
    const fr = wal_bytes[wal.WAL_HEADER_SIZE..];
    std.mem.writeInt(u32, fr[0..4], 1, .big);
    std.mem.writeInt(u32, fr[4..8], 1, .big);
    std.mem.writeInt(u32, fr[8..12], 0x11223344, .big);
    std.mem.writeInt(u32, fr[12..16], 0x55667788, .big);
    @memset(fr[wal.WAL_FRAME_HEADER_SIZE .. wal.WAL_FRAME_HEADER_SIZE + page_size], 0xAA);
    const f_sum = wal.walChecksum(fr[0..8], false, hdr_sum[0], hdr_sum[1]);
    const d_sum = wal.walChecksum(fr[wal.WAL_FRAME_HEADER_SIZE .. wal.WAL_FRAME_HEADER_SIZE + page_size], false, f_sum[0], f_sum[1]);
    std.mem.writeInt(u32, fr[16..20], d_sum[0], .big);
    std.mem.writeInt(u32, fr[20..24], d_sum[1], .big);
    const wf = try tmp.dir.createFile(io, "egg.db-wal", .{});
    try wf.writeStreamingAll(io, &wal_bytes);
    wf.close(io);

    bj.snapshot_base_epoch = 1;
    bj.wal_seq = 0;
    bj.wal_offset = 0;
    try std.testing.expect(pool.submit(bj));
    const br_wal = try waitNextResult(&pool, io);
    try std.testing.expect(br_wal.payload.backup.ok);
    try std.testing.expect(br_wal.payload.backup.is_wal);
    try std.testing.expectEqual(@as(u32, 1), br_wal.payload.backup.wal_seq);

    // 7. Hibernate push
    var hpush: S3Job = .{ .kind = .hibernate_push, .egg_idx = 3, .slot_gen = 7, .epoch = 1, .now_ms = 300 };
    hpush.setApp("default");
    hpush.setId("a1");
    hpush.setDbPath(db_path);
    hpush.setEtag("\"et-new\"");
    try std.testing.expect(pool.submit(hpush));
    const hpr = try waitNextResult(&pool, io);
    try std.testing.expect(hpr.payload.hibernate_push.pushed);

    // 8. Push alarm + scan + delete
    var pa: S3Job = .{ .kind = .push_alarm, .fire_at_ms = 99999 };
    pa.setApp("default");
    pa.setId("a1");
    try std.testing.expect(pool.submit(pa));
    try io.sleep(.fromMilliseconds(40), .awake);

    try std.testing.expect(pool.submit(.{ .kind = .alarm_scan }));
    const asr = try waitNextResult(&pool, io);
    try std.testing.expectEqual(@as(u8, 1), asr.payload.alarm_scan.count);
    var scanned: [MAX_SCANNED_ALARMS]ScannedAlarm = undefined;
    const sc = pool.copyAlarmScan(&scanned);
    try std.testing.expectEqual(@as(u8, 1), sc);
    try std.testing.expectEqualStrings("default", scanned[0].appSlice());
    try std.testing.expectEqualStrings("a1", scanned[0].idSlice());
    try std.testing.expectEqual(@as(i64, 99999), scanned[0].fire_at_ms);

    var da: S3Job = .{ .kind = .delete_alarm };
    da.setApp("default");
    da.setId("a1");
    try std.testing.expect(pool.submit(da));
    var wait_spins: u32 = 0;
    while (wait_spins < 100) : (wait_spins += 1) {
        pool.mutex.lockUncancelable(io);
        const infl = pool.in_flight;
        pool.mutex.unlock(io);
        if (infl == 0) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expectEqual(@as(u32, 0), pool.in_flight);
    try std.testing.expect(wakes.load(.acquire) >= 8);
}
