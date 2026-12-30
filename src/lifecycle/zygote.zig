//! Bounded standby zygote process pool for instant Egg activation.
//! Uses FF_READY_FD pipe readiness notifications with /__eggs/health fallback.

const std = @import("std");
const assert = std.debug.assert;
const config = @import("../core/config.zig");
const pool_mod = @import("../core/pool.zig");
const storage = @import("../storage/s3.zig");
const egg_table = @import("egg_table.zig");

pub const MAX_ZYGOTES: u16 = 64;

pub const ZygoteState = enum(u8) {
    free = 0,
    starting = 1,
    ready = 2,
};

pub const ClaimedZygote = struct {
    port: u16,
    pid: std.posix.pid_t,
    token: [32]u8,
};

pub const ZygotePool = struct {
    states: [MAX_ZYGOTES]ZygoteState = @splat(.free),
    app_idx: [MAX_ZYGOTES]u8 = @splat(0),
    ports: [MAX_ZYGOTES]u16 = @splat(0),
    pids: [MAX_ZYGOTES]std.posix.pid_t = @splat(0),
    ready_fds: [MAX_ZYGOTES]std.posix.fd_t = @splat(-1),
    started_ms: [MAX_ZYGOTES]i64 = @splat(0),
    tokens: [MAX_ZYGOTES][32]u8 = undefined,

    pool: pool_mod.StaticSlotPool(MAX_ZYGOTES) = .{},
    spawns_total: u64 = 0,
    claims_total: u64 = 0,

    pub fn init(self: *ZygotePool) void {
        self.pool.init();
        self.states = @splat(.free);
        self.app_idx = @splat(0);
        self.ports = @splat(0);
        self.pids = @splat(0);
        self.ready_fds = @splat(-1);
        self.started_ms = @splat(0);
        self.spawns_total = 0;
        self.claims_total = 0;
    }

    pub fn countForApp(self: *const ZygotePool, app_i: u8) u16 {
        var count: u16 = 0;
        for (0..MAX_ZYGOTES) |i| {
            if (self.states[i] != .free and self.app_idx[i] == app_i) count += 1;
        }
        return count;
    }

    pub fn allocateSlot(self: *ZygotePool, app_i: u8, base_port: u16, now_ms: i64) ?u16 {
        assert(app_i < config.MAX_APPS);
        const idx = self.pool.acquire() orelse return null;
        assert(self.states[idx] == .free);

        self.states[idx] = .starting;
        self.app_idx[idx] = app_i;
        self.ports[idx] = base_port + config.MAX_EGGS + idx;
        self.pids[idx] = 0;
        self.ready_fds[idx] = -1;
        self.started_ms[idx] = now_ms;
        return idx;
    }

    pub fn clearSlot(self: *ZygotePool, idx: u16) void {
        assert(idx < MAX_ZYGOTES);
        if (self.ready_fds[idx] >= 0) {
            _ = std.c.close(self.ready_fds[idx]);
            self.ready_fds[idx] = -1;
        }
        self.states[idx] = .free;
        self.app_idx[idx] = 0;
        self.ports[idx] = 0;
        self.pids[idx] = 0;
        self.started_ms[idx] = 0;
        self.pool.release(idx);
    }

    pub fn killSlot(self: *const ZygotePool, idx: u16, sig: std.posix.SIG) void {
        assert(idx < MAX_ZYGOTES);
        const pid = self.pids[idx];
        if (pid > 0) std.posix.kill(pid, sig) catch {};
    }

    pub fn invalidateApp(self: *ZygotePool, app_i: u8) void {
        for (0..MAX_ZYGOTES) |i| {
            const idx: u16 = @intCast(i);
            if (self.states[i] != .free and self.app_idx[i] == app_i) {
                self.killSlot(idx, .TERM);
                self.clearSlot(idx);
            }
        }
    }

    pub fn claimReady(self: *ZygotePool, app_i: u8) ?ClaimedZygote {
        for (0..MAX_ZYGOTES) |i| {
            const idx: u16 = @intCast(i);
            if (self.states[i] == .ready and self.app_idx[i] == app_i) {
                const claimed: ClaimedZygote = .{
                    .port = self.ports[i],
                    .pid = self.pids[i],
                    .token = self.tokens[i],
                };
                self.claims_total += 1;
                self.clearSlot(idx);
                return claimed;
            }
        }
        return null;
    }

    pub fn pollReady(self: *ZygotePool, io: std.Io, now_ms: i64) void {
        for (0..MAX_ZYGOTES) |i| {
            const idx: u16 = @intCast(i);
            if (self.states[i] != .starting) continue;

            if (self.ready_fds[i] >= 0) {
                var buf: [32]u8 = undefined;
                const n_rc = std.c.read(self.ready_fds[i], &buf, buf.len);
                if (n_rc > 0) {
                    const n: usize = @intCast(n_rc);
                    if (std.mem.indexOf(u8, buf[0..n], "ready") != null) {
                        _ = std.c.close(self.ready_fds[i]);
                        self.ready_fds[i] = -1;
                        self.states[i] = .ready;
                        continue;
                    }
                }
            }

            if (probeZygoteHealth(io, self.ports[i], &self.tokens[i])) {
                if (self.ready_fds[i] >= 0) {
                    _ = std.c.close(self.ready_fds[i]);
                    self.ready_fds[i] = -1;
                }
                self.states[i] = .ready;
            } else if (now_ms - self.started_ms[i] > config.HATCH_TIMEOUT_MS) {
                self.killSlot(idx, .KILL);
                self.clearSlot(idx);
            }
        }
    }

    pub fn reapExited(self: *ZygotePool) void {
        for (0..MAX_ZYGOTES) |i| {
            const idx: u16 = @intCast(i);
            if (self.states[i] == .free or self.pids[i] <= 0) continue;
            var status: c_int = 0;
            const pid = std.c.waitpid(self.pids[i], &status, std.c.W.NOHANG);
            if (pid > 0) {
                self.clearSlot(idx);
            }
        }
    }

    pub fn terminateAll(self: *ZygotePool) void {
        for (0..MAX_ZYGOTES) |i| {
            const idx: u16 = @intCast(i);
            if (self.states[i] != .free) {
                self.killSlot(idx, .TERM);
                if (self.pids[i] > 0) {
                    var status: c_int = 0;
                    _ = std.c.waitpid(self.pids[i], &status, 0);
                }
                self.clearSlot(idx);
            }
        }
    }

    pub fn spawnStandby(
        self: *ZygotePool,
        idx: u16,
        io: std.Io,
        cfg: config.Config,
        allocator: std.mem.Allocator,
    ) !void {
        assert(idx < MAX_ZYGOTES);
        assert(self.states[idx] == .starting);

        var rnd: [16]u8 = undefined;
        io.random(&rnd);
        self.tokens[idx] = std.fmt.bytesToHex(rnd, .lower);

        const app_i = self.app_idx[idx];
        var entry_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        var boot_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        var app_eggs_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        var app_eggs_abs_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        const entry_abs = try egg_table.resolvePathStrict(io, cfg.apps[app_i].entry_path, &entry_buf);
        const boot_abs = try egg_table.resolvePathStrict(io, cfg.boot_js_path, &boot_buf);
        const app_eggs_rel = try egg_table.EggTable.prepareAppEggsDir(io, cfg.data_dir, cfg.apps[app_i].name, &app_eggs_buf);
        const app_eggs_abs = try egg_table.resolvePathStrict(io, app_eggs_rel, &app_eggs_abs_buf);

        var fds: [2]std.posix.fd_t = .{ -1, -1 };
        const pipe_rc = std.c.pipe(&fds);
        if (pipe_rc == 0) {
            setNonBlocking(fds[0]);
            setCloexec(fds[0]);
            self.ready_fds[idx] = fds[0];
        }
        errdefer if (fds[1] >= 0) {
            _ = std.c.close(fds[1]);
        };

        const pid = try spawnStandbyProcess(
            io,
            cfg,
            allocator,
            self.ports[idx],
            app_eggs_abs,
            entry_abs,
            boot_abs,
            &self.tokens[idx],
            fds[1],
        );
        if (fds[1] >= 0) _ = std.c.close(fds[1]);
        self.pids[idx] = pid;
        self.spawns_total += 1;
    }

    pub fn checkInvariants(self: *const ZygotePool) void {
        self.pool.checkInvariants();
        for (0..MAX_ZYGOTES) |i| {
            const idx: u16 = @intCast(i);
            const in_use = self.pool.isInUse(idx);
            if (self.states[i] == .free) {
                assert(!in_use);
                assert(self.pids[i] == 0);
                assert(self.ready_fds[i] == -1);
            } else {
                assert(in_use);
                assert(self.app_idx[i] < config.MAX_APPS);
                assert(self.ports[i] > 0);
            }
        }
    }
};

fn setNonBlocking(fd: std.posix.fd_t) void {
    const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return;
    const o_nonblock: c_int = @intCast(@as(u32, @bitCast(std.posix.O{ .NONBLOCK = true })));
    _ = std.c.fcntl(fd, std.c.F.SETFL, flags | o_nonblock);
}

fn setCloexec(fd: std.posix.fd_t) void {
    const flags = std.c.fcntl(fd, std.c.F.GETFD, @as(c_int, 0));
    if (flags < 0) return;
    _ = std.c.fcntl(fd, std.c.F.SETFD, flags | std.c.FD_CLOEXEC);
}

fn spawnStandbyProcess(
    io: std.Io,
    cfg: config.Config,
    allocator: std.mem.Allocator,
    port: u16,
    app_eggs_abs: []const u8,
    entry_abs: []const u8,
    boot_abs: []const u8,
    token: []const u8,
    ready_write_fd: std.posix.fd_t,
) !std.posix.pid_t {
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
        "--allow-env=EGG_STANDBY,EGG_PORT,EGG_ENTRY,EGG_INTERNAL_TOKEN,FF_READY_FD,FF_WATCH_PARENT",
    };
    for (fixed) |a| {
        argv_buf[argc] = a;
        argc += 1;
    }
    try egg_table.EggTable.appendFfCommonFlags(cfg, &argv_buf, &argc, &flag_bufs);
    assert(argc < argv_buf.len);
    argv_buf[argc] = boot_abs;
    argc += 1;

    var env_map: std.process.Environ.Map = .init(allocator);
    defer env_map.deinit();
    var port_buf: [16]u8 = undefined;
    var fd_buf: [16]u8 = undefined;
    var ppid_buf: [32]u8 = undefined;
    try env_map.put("EGG_STANDBY", "1");
    try env_map.put("EGG_PORT", try std.fmt.bufPrint(&port_buf, "{d}", .{port}));
    try env_map.put("EGG_ENTRY", entry_abs);
    try env_map.put("EGG_INTERNAL_TOKEN", token);
    try env_map.put("FF_WATCH_PARENT", try std.fmt.bufPrint(&ppid_buf, "{d}", .{std.c.getpid()}));
    if (ready_write_fd >= 0) {
        try env_map.put("FF_READY_FD", try std.fmt.bufPrint(&fd_buf, "{d}", .{ready_write_fd}));
    }
    if (std.c.getenv("PATH")) |p| try env_map.put("PATH", std.mem.span(p));

    const child = try std.process.spawn(io, .{
        .argv = argv_buf[0..argc],
        .environ_map = &env_map,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    return child.id.?;
}

fn probeZygoteHealth(io: std.Io, port: u16, expected_token: []const u8) bool {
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

test "zygote pool allocate, ready_fd signal, claim, invalidate" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var zp: ZygotePool = .{};
    zp.init();
    zp.checkInvariants();

    const s0 = zp.allocateSlot(0, 19000, 100).?;
    try std.testing.expectEqual(@as(u16, 1), zp.countForApp(0));

    var fds: [2]std.posix.fd_t = .{ -1, -1 };
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    setNonBlocking(fds[0]);
    zp.ready_fds[s0] = fds[0];
    zp.tokens[s0] = @splat('a');
    const written = std.c.write(fds[1], "ready\n", 6);
    try std.testing.expectEqual(@as(isize, 6), written);
    _ = std.c.close(fds[1]);

    zp.pollReady(io, 110);
    try std.testing.expectEqual(ZygoteState.ready, zp.states[s0]);

    const claimed = zp.claimReady(0).?;
    try std.testing.expectEqual(@as(u16, 19000 + config.MAX_EGGS), claimed.port);
    try std.testing.expectEqual(@as(u64, 1), zp.claims_total);
    try std.testing.expectEqual(@as(u16, 0), zp.countForApp(0));

    const s1 = zp.allocateSlot(1, 19000, 200).?;
    try std.testing.expectEqual(@as(u16, 1), zp.countForApp(1));
    zp.invalidateApp(1);
    try std.testing.expectEqual(ZygoteState.free, zp.states[s1]);
    zp.checkInvariants();
}

test "zygote probeZygoteHealth ready, timeout, and ready_fd cleanup" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const listen_fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    try std.testing.expect(listen_fd >= 0);
    defer _ = std.c.close(listen_fd);
    storage.setSocketTimeouts(listen_fd, 2);

    var sin: std.posix.sockaddr.in = .{
        .family = std.posix.AF.INET,
        .port = 0,
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
        .zero = @splat(0),
    };
    try std.testing.expectEqual(@as(c_int, 0), std.c.bind(listen_fd, @ptrCast(&sin), @sizeOf(std.posix.sockaddr.in)));
    try std.testing.expectEqual(@as(c_int, 0), std.c.listen(listen_fd, 4));
    var sin_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.in);
    try std.testing.expectEqual(@as(c_int, 0), std.c.getsockname(listen_fd, @ptrCast(&sin), &sin_len));
    const port: u16 = std.mem.bigToNative(u16, sin.port);

    const token: [32]u8 = @splat('z');
    const ServerCtx = struct {
        fd: std.posix.socket_t,
        tok: [32]u8,
        fn run(ctx: @This()) void {
            const cfd = std.c.accept(ctx.fd, null, null);
            if (cfd < 0) return;
            defer _ = std.c.close(cfd);
            storage.setSocketTimeouts(cfd, 2);
            var req_buf: [256]u8 = undefined;
            _ = std.c.read(cfd, &req_buf, req_buf.len);
            var resp_buf: [160]u8 = undefined;
            const resp = std.fmt.bufPrint(
                &resp_buf,
                "HTTP/1.1 200 OK\r\nContent-Length: 35\r\nConnection: close\r\n\r\nok:{s}",
                .{&ctx.tok},
            ) catch return;
            _ = std.c.write(cfd, resp.ptr, resp.len);
        }
    };
    const thr = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .fd = listen_fd, .tok = token }});
    defer thr.join();

    var zp: ZygotePool = .{};
    zp.init();
    const s0 = zp.allocateSlot(0, 19000, 100).?;
    zp.ports[s0] = port;
    zp.tokens[s0] = token;
    var fds0: [2]std.posix.fd_t = .{ -1, -1 };
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds0));
    defer _ = std.c.close(fds0[1]);
    setNonBlocking(fds0[0]);
    zp.ready_fds[s0] = fds0[0];

    zp.pollReady(io, 110);
    try std.testing.expectEqual(ZygoteState.ready, zp.states[s0]);
    try std.testing.expectEqual(@as(std.posix.fd_t, -1), zp.ready_fds[s0]);

    // Closed port + expired hatch timeout clears slot and closes ready_fd.
    const s1 = zp.allocateSlot(0, 19000, 0).?;
    var fds1: [2]std.posix.fd_t = .{ -1, -1 };
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds1));
    defer _ = std.c.close(fds1[1]);
    setNonBlocking(fds1[0]);
    zp.ready_fds[s1] = fds1[0];
    zp.ports[s1] = 1; // unreachable immediately on loopback
    zp.pollReady(io, config.HATCH_TIMEOUT_MS + 10);
    try std.testing.expectEqual(ZygoteState.free, zp.states[s1]);
    try std.testing.expectEqual(@as(std.posix.fd_t, -1), zp.ready_fds[s1]);
}
