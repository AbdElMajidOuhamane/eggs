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

pub fn ipAddrEql(a: std.Io.net.IpAddress, b: std.Io.net.IpAddress) bool {
    return switch (a) {
        .ip4 => |av4| switch (b) {
            .ip4 => |bv4| av4.port == bv4.port and std.mem.eql(u8, &av4.bytes, &bv4.bytes),
            .ip6 => false,
        },
        .ip6 => |av6| switch (b) {
            .ip6 => |bv6| av6.port == bv6.port and
                av6.flow == bv6.flow and
                av6.interface.index == bv6.interface.index and
                std.mem.eql(u8, &av6.bytes, &bv6.bytes),
            .ip4 => false,
        },
    };
}

fn ipAddrPort(addr: std.Io.net.IpAddress) u16 {
    return switch (addr) {
        .ip4 => |v4| v4.port,
        .ip6 => |v6| v6.port,
    };
}

pub const PeerPool = struct {
    in_use: [MAX_POOL_SOCKETS]bool = @splat(false),
    addrs: [MAX_POOL_SOCKETS]std.Io.net.IpAddress = undefined,
    fds: [MAX_POOL_SOCKETS]xev.TCP = undefined,
    idle_since_ms: [MAX_POOL_SOCKETS]i64 = @splat(0),

    count: u16 = 0,
    hits_total: u64 = 0,
    misses_total: u64 = 0,

    pub fn init(self: *PeerPool) void {
        self.in_use = @splat(false);
        self.idle_since_ms = @splat(0);
        self.count = 0;
        self.hits_total = 0;
        self.misses_total = 0;
        self.checkInvariants();
    }

    pub fn acquire(self: *PeerPool, addr: std.Io.net.IpAddress) ?xev.TCP {
        assert(ipAddrPort(addr) > 0);
        if (self.count == 0) {
            self.misses_total += 1;
            return null;
        }
        var i: usize = 0;
        while (i < MAX_POOL_SOCKETS) : (i += 1) {
            if (!self.in_use[i]) continue;
            if (ipAddrEql(self.addrs[i], addr)) {
                const tcp = self.fds[i];
                self.in_use[i] = false;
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

    pub fn release(self: *PeerPool, addr: std.Io.net.IpAddress, tcp: xev.TCP, now_ms: i64) void {
        assert(ipAddrPort(addr) > 0);
        if (self.count >= MAX_POOL_SOCKETS) {
            if (tcp.fd >= 0) _ = std.c.close(tcp.fd);
            return;
        }
        var i: usize = 0;
        while (i < MAX_POOL_SOCKETS) : (i += 1) {
            if (!self.in_use[i]) {
                self.in_use[i] = true;
                self.addrs[i] = addr;
                self.fds[i] = tcp;
                self.idle_since_ms[i] = now_ms;
                self.count += 1;
                self.checkInvariants();
                return;
            }
        }
        if (tcp.fd >= 0) _ = std.c.close(tcp.fd);
    }

    pub fn sweepExpired(self: *PeerPool, now_ms: i64, max_idle_ms: i64) void {
        if (self.count == 0) return;
        assert(max_idle_ms > 0);
        var i: usize = 0;
        while (i < MAX_POOL_SOCKETS) : (i += 1) {
            if (self.in_use[i] and now_ms - self.idle_since_ms[i] >= max_idle_ms) {
                if (self.fds[i].fd >= 0) _ = std.c.close(self.fds[i].fd);
                self.in_use[i] = false;
                self.idle_since_ms[i] = 0;
                self.count -= 1;
            }
        }
        self.checkInvariants();
    }

    pub fn closeAll(self: *PeerPool) void {
        var i: usize = 0;
        while (i < MAX_POOL_SOCKETS) : (i += 1) {
            if (self.in_use[i]) {
                if (self.fds[i].fd >= 0) _ = std.c.close(self.fds[i].fd);
                self.in_use[i] = false;
                self.idle_since_ms[i] = 0;
                self.count -= 1;
            }
        }
        assert(self.count == 0);
    }

    pub fn checkInvariants(self: *const PeerPool) void {
        assert(self.count <= MAX_POOL_SOCKETS);
        var live: u16 = 0;
        var i: usize = 0;
        while (i < MAX_POOL_SOCKETS) : (i += 1) {
            if (self.in_use[i]) {
                assert(ipAddrPort(self.addrs[i]) > 0);
                live += 1;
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

test "PeerPool acquire, release, ipv4/ipv6 mismatch, overflow, and sweepExpired" {
    var pool: PeerPool = .{};
    pool.init();
    defer pool.closeAll();

    const a4_1 = try std.Io.net.IpAddress.parse("10.0.0.1", 8787);
    const a4_2 = try std.Io.net.IpAddress.parse("10.0.0.2", 8787);
    const a4_p = try std.Io.net.IpAddress.parse("10.0.0.1", 8788);
    const a6_1 = try std.Io.net.IpAddress.parse("::1", 8787);
    const a6_2 = try std.Io.net.IpAddress.parse("::1", 8788);

    try std.testing.expect(ipAddrEql(a4_1, a4_1));
    try std.testing.expect(!ipAddrEql(a4_1, a4_2));
    try std.testing.expect(!ipAddrEql(a4_1, a4_p));
    try std.testing.expect(!ipAddrEql(a4_1, a6_1));
    try std.testing.expect(!ipAddrEql(a6_1, a4_1));
    try std.testing.expect(ipAddrEql(a6_1, a6_1));
    try std.testing.expect(!ipAddrEql(a6_1, a6_2));

    try std.testing.expectEqual(@as(?xev.TCP, null), pool.acquire(a4_1));
    try std.testing.expectEqual(@as(u64, 1), pool.misses_total);

    var p1: [2]std.posix.fd_t = .{ -1, -1 };
    var p2: [2]std.posix.fd_t = .{ -1, -1 };
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&p1));
    defer _ = std.c.close(p1[1]);
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&p2));
    defer _ = std.c.close(p2[1]);

    pool.release(a4_1, xev.TCP.initFd(p1[0]), 100);
    pool.release(a6_1, xev.TCP.initFd(p2[0]), 500);
    try std.testing.expectEqual(@as(u16, 2), pool.count);

    try std.testing.expectEqual(@as(?xev.TCP, null), pool.acquire(a4_2));
    try std.testing.expectEqual(@as(u64, 2), pool.misses_total);

    const got4 = pool.acquire(a4_1).?;
    try std.testing.expectEqual(p1[0], got4.fd);
    try std.testing.expectEqual(@as(u64, 1), pool.hits_total);
    pool.release(a4_1, got4, 100);

    const got6 = pool.acquire(a6_1).?;
    try std.testing.expectEqual(p2[0], got6.fd);
    try std.testing.expectEqual(@as(u64, 2), pool.hits_total);
    pool.release(a6_1, got6, 500);

    pool.sweepExpired(1200, 1000);
    try std.testing.expectEqual(@as(u16, 1), pool.count);

    // Fill pool to capacity and verify overflow closes the extra fd cleanly.
    var extra_writers: [MAX_POOL_SOCKETS]std.posix.fd_t = @splat(-1);
    defer {
        for (extra_writers) |wfd| {
            if (wfd >= 0) _ = std.c.close(wfd);
        }
    }
    var filled: usize = 0;
    while (pool.count < MAX_POOL_SOCKETS) : (filled += 1) {
        var pp: [2]std.posix.fd_t = .{ -1, -1 };
        try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&pp));
        extra_writers[filled] = pp[1];
        pool.release(a4_2, xev.TCP.initFd(pp[0]), 600);
    }
    var overflow: [2]std.posix.fd_t = .{ -1, -1 };
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&overflow));
    defer _ = std.c.close(overflow[1]);
    pool.release(a4_1, xev.TCP.initFd(overflow[0]), 600);
    try std.testing.expectEqual(@as(u16, MAX_POOL_SOCKETS), pool.count);

    pool.closeAll();
    try std.testing.expectEqual(@as(u16, 0), pool.count);
}
