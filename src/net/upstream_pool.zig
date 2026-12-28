//! Fixed-capacity, zero-allocation SoA pool of idle keep-alive upstream TCP sockets.

const std = @import("std");
const xev = @import("xev");
const assert = std.debug.assert;
const config = @import("../core/config.zig");

pub const MAX_POOL_SOCKETS: usize = config.MAX_CONNS;

pub const UpstreamPool = struct {
    in_use: [MAX_POOL_SOCKETS]bool = @splat(false),
    ports: [MAX_POOL_SOCKETS]u16 = @splat(0),
    epochs: [MAX_POOL_SOCKETS]u64 = @splat(0),
    fds: [MAX_POOL_SOCKETS]xev.TCP = undefined,
    idle_since_ms: [MAX_POOL_SOCKETS]i64 = @splat(0),

    count: u16 = 0,
    hits_total: u64 = 0,
    misses_total: u64 = 0,

    pub fn init(self: *UpstreamPool) void {
        self.in_use = @splat(false);
        self.ports = @splat(0);
        self.epochs = @splat(0);
        self.idle_since_ms = @splat(0);
        self.count = 0;
        self.hits_total = 0;
        self.misses_total = 0;
        self.checkInvariants();
    }

    pub fn acquire(self: *UpstreamPool, port: u16, epoch: u64) ?xev.TCP {
        assert(port > 0);
        if (self.count == 0) {
            self.misses_total += 1;
            return null;
        }
        var i: usize = 0;
        while (i < MAX_POOL_SOCKETS) : (i += 1) {
            if (!self.in_use[i]) continue;
            if (self.ports[i] == port and self.epochs[i] == epoch) {
                const tcp = self.fds[i];
                self.in_use[i] = false;
                self.ports[i] = 0;
                self.epochs[i] = 0;
                self.idle_since_ms[i] = 0;
                self.count -= 1;
                self.hits_total += 1;
                self.checkInvariants();
                return tcp;
            }
        }
        self.misses_total += 1;
        return null;
    }

    pub fn release(self: *UpstreamPool, port: u16, epoch: u64, tcp: xev.TCP, now_ms: i64) void {
        assert(port > 0);
        if (self.count >= MAX_POOL_SOCKETS) {
            _ = std.c.close(tcp.fd);
            return;
        }
        var i: usize = 0;
        while (i < MAX_POOL_SOCKETS) : (i += 1) {
            if (!self.in_use[i]) {
                self.in_use[i] = true;
                self.ports[i] = port;
                self.epochs[i] = epoch;
                self.fds[i] = tcp;
                self.idle_since_ms[i] = now_ms;
                self.count += 1;
                self.checkInvariants();
                return;
            }
        }
        _ = std.c.close(tcp.fd);
    }

    pub fn closeForPort(self: *UpstreamPool, port: u16) void {
        if (self.count == 0 or port == 0) return;
        var i: usize = 0;
        while (i < MAX_POOL_SOCKETS) : (i += 1) {
            if (self.in_use[i] and self.ports[i] == port) {
                _ = std.c.close(self.fds[i].fd);
                self.in_use[i] = false;
                self.ports[i] = 0;
                self.epochs[i] = 0;
                self.idle_since_ms[i] = 0;
                self.count -= 1;
            }
        }
        self.checkInvariants();
    }

    pub fn sweepExpired(self: *UpstreamPool, now_ms: i64, max_idle_ms: i64) void {
        if (self.count == 0) return;
        assert(max_idle_ms > 0);
        var i: usize = 0;
        while (i < MAX_POOL_SOCKETS) : (i += 1) {
            if (self.in_use[i] and now_ms - self.idle_since_ms[i] >= max_idle_ms) {
                _ = std.c.close(self.fds[i].fd);
                self.in_use[i] = false;
                self.ports[i] = 0;
                self.epochs[i] = 0;
                self.idle_since_ms[i] = 0;
                self.count -= 1;
            }
        }
        self.checkInvariants();
    }

    pub fn closeAll(self: *UpstreamPool) void {
        var i: usize = 0;
        while (i < MAX_POOL_SOCKETS) : (i += 1) {
            if (self.in_use[i]) {
                _ = std.c.close(self.fds[i].fd);
                self.in_use[i] = false;
                self.ports[i] = 0;
                self.epochs[i] = 0;
                self.idle_since_ms[i] = 0;
                self.count -= 1;
            }
        }
        assert(self.count == 0);
    }

    pub fn checkInvariants(self: *const UpstreamPool) void {
        assert(self.count <= MAX_POOL_SOCKETS);
        var live: u16 = 0;
        var i: usize = 0;
        while (i < MAX_POOL_SOCKETS) : (i += 1) {
            if (self.in_use[i]) {
                assert(self.ports[i] > 0);
                live += 1;
            } else {
                assert(self.ports[i] == 0);
                assert(self.epochs[i] == 0);
            }
        }
        assert(live == self.count);
    }
};

test "UpstreamPool acquire, release, epoch mismatch, closeForPort, and sweepExpired" {
    var pool: UpstreamPool = .{};
    pool.init();
    defer pool.closeAll();

    try std.testing.expectEqual(@as(?xev.TCP, null), pool.acquire(19000, 1));
    try std.testing.expectEqual(@as(u64, 1), pool.misses_total);

    var p1: [2]std.posix.fd_t = .{ -1, -1 };
    var p2: [2]std.posix.fd_t = .{ -1, -1 };
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&p1));
    defer _ = std.c.close(p1[1]);
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&p2));
    defer _ = std.c.close(p2[1]);

    pool.release(19000, 1, xev.TCP.initFd(p1[0]), 100);
    pool.release(19001, 2, xev.TCP.initFd(p2[0]), 500);
    try std.testing.expectEqual(@as(u16, 2), pool.count);

    // Wrong epoch misses.
    try std.testing.expectEqual(@as(?xev.TCP, null), pool.acquire(19000, 2));
    try std.testing.expectEqual(@as(u64, 2), pool.misses_total);

    // Matching (port, epoch) hits.
    const got = pool.acquire(19000, 1).?;
    try std.testing.expectEqual(p1[0], got.fd);
    try std.testing.expectEqual(@as(u64, 1), pool.hits_total);
    pool.release(19000, 1, got, 100);

    // Expire only the older socket.
    pool.sweepExpired(1200, 1000);
    try std.testing.expectEqual(@as(u16, 1), pool.count);

    // closeForPort drops remaining socket.
    pool.closeForPort(19001);
    try std.testing.expectEqual(@as(u16, 0), pool.count);

    // closeAll releases any remaining open sockets.
    var p3: [2]std.posix.fd_t = .{ -1, -1 };
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&p3));
    defer _ = std.c.close(p3[1]);
    pool.release(19002, 3, xev.TCP.initFd(p3[0]), 600);
    try std.testing.expectEqual(@as(u16, 1), pool.count);
    pool.closeAll();
    try std.testing.expectEqual(@as(u16, 0), pool.count);
}
