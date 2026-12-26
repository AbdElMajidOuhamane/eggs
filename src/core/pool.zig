//! Fixed-capacity O(1) slot pool with bitset ownership assertions.
//! Zero dynamic allocation; all state lives in static `.bss` or caller-owned structs.

const std = @import("std");
const assert = std.debug.assert;

pub fn StaticSlotPool(comptime N: usize) type {
    comptime {
        assert(N > 0);
        assert(N % 64 == 0);
        assert(N < std.math.maxInt(u16));
    }

    const WORDS: usize = N / 64;

    return struct {
        const Self = @This();

        free: [N]u16 = undefined,
        free_len: u16 = 0,
        in_use_count: u16 = 0,
        inited: bool = false,
        in_use: [WORDS]u64 = @splat(0),

        pub fn init(self: *Self) void {
            for (0..N) |i| {
                // Push in reverse order so slot 0 is acquired first.
                self.free[i] = @intCast(N - 1 - i);
            }
            self.free_len = @intCast(N);
            self.in_use_count = 0;
            self.in_use = @splat(0);
            self.inited = true;

            assert(self.free_len == N);
            assert(self.in_use_count == 0);
        }

        pub fn acquire(self: *Self) ?u16 {
            assert(self.inited);
            assert(self.free_len + self.in_use_count == N);

            if (self.free_len == 0) return null;

            self.free_len -= 1;
            const idx = self.free[self.free_len];
            assert(idx < N);

            const word = idx >> 6;
            const bit: u6 = @intCast(idx & 63);
            const mask: u64 = @as(u64, 1) << bit;
            // Must not already be in use.
            assert((self.in_use[word] & mask) == 0);

            self.in_use[word] |= mask;
            self.in_use_count += 1;

            assert(self.free_len + self.in_use_count == N);
            return idx;
        }

        pub fn release(self: *Self, idx: u16) void {
            assert(self.inited);
            assert(idx < N);
            assert(self.free_len < N);
            assert(self.in_use_count > 0);

            const word = idx >> 6;
            const bit: u6 = @intCast(idx & 63);
            const mask: u64 = @as(u64, 1) << bit;
            // Prevent double-free.
            assert((self.in_use[word] & mask) != 0);

            self.in_use[word] &= ~mask;
            self.free[self.free_len] = idx;
            self.free_len += 1;
            self.in_use_count -= 1;

            assert(self.free_len + self.in_use_count == N);
        }

        pub fn isInUse(self: *const Self, idx: u16) bool {
            assert(self.inited);
            assert(idx < N);

            const word = idx >> 6;
            const bit: u6 = @intCast(idx & 63);
            const mask: u64 = @as(u64, 1) << bit;
            return (self.in_use[word] & mask) != 0;
        }

        pub fn activeCount(self: *const Self) u16 {
            assert(self.inited);
            return self.in_use_count;
        }

        pub fn checkInvariants(self: *const Self) void {
            assert(self.inited);
            assert(self.free_len + self.in_use_count == N);

            var bits_set: usize = 0;
            for (self.in_use) |w| {
                bits_set += @popCount(w);
            }
            assert(bits_set == self.in_use_count);

            var seen: [WORDS]u64 = @splat(0);
            for (self.free[0..self.free_len]) |idx| {
                assert(idx < N);
                const word = idx >> 6;
                const bit: u6 = @intCast(idx & 63);
                const mask: u64 = @as(u64, 1) << bit;
                assert((self.in_use[word] & mask) == 0);
                assert((seen[word] & mask) == 0);
                seen[word] |= mask;
            }
        }
    };
}

test "StaticSlotPool acquire/release LIFO and exhaustion" {
    var pool: StaticSlotPool(64) = .{};
    pool.init();

    try std.testing.expectEqual(@as(u16, 0), pool.activeCount());

    var acquired: [64]u16 = undefined;
    for (0..64) |i| {
        const idx = pool.acquire() orelse unreachable;
        try std.testing.expectEqual(@as(u16, @intCast(i)), idx);
        try std.testing.expect(pool.isInUse(idx));
        acquired[i] = idx;
    }

    try std.testing.expectEqual(@as(u16, 64), pool.activeCount());
    try std.testing.expectEqual(@as(?u16, null), pool.acquire());

    pool.release(acquired[5]);
    try std.testing.expect(!pool.isInUse(acquired[5]));
    try std.testing.expectEqual(@as(u16, 63), pool.activeCount());

    const re = pool.acquire() orelse unreachable;
    try std.testing.expectEqual(acquired[5], re);
    try std.testing.expect(pool.isInUse(re));
}
