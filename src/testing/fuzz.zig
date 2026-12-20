const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

// ── Deterministic fuzzing helpers (TigerStyle) ──
// Fuzzers are seed-driven: the same seed always replays the same input
// stream, so a failure is reproducible from the printed seed alone.
// PRNG streams + swarm testing + oracles/assertions.

pub const FuzzArgs = struct {
    seed: u64,
    events_max: ?usize,
};

/// Exponentially-distributed integer with mean ~`avg` (`avg` must be >= 1):
/// small values dominate, long tail reaches structural limits.
pub fn randomIntExponential(rand: std.Random, comptime T: type, avg: T) T {
    comptime {
        const info = @typeInfo(T);
        assert(info == .int and info.int.signedness == .unsigned);
    }
    assert(avg >= 1);
    const u: f64 = 1.0 - rand.float(f64); // (0, 1]
    const sample = -@log(u) * @as(f64, @floatFromInt(avg));
    const cap_int = std.math.maxInt(T);
    const cap: f64 = @floatFromInt(cap_int);
    const v = @min(sample, cap);
    if (v >= cap) return cap_int;
    return @intFromFloat(v);
}

/// Uniform random enum variant.
pub fn randomEnum(rand: std.Random, comptime E: type) E {
    const n = @typeInfo(E).@"enum".field_names.len;
    return std.enums.fromInt(E, rand.intRangeLessThan(usize, 0, n)) orelse unreachable;
}

/// Swarm testing: each run enables a random subset of operations so rare
/// interactions surface across seeds.
pub fn swarmTake(rand: std.Random, comptime n: usize) [n]bool {
    const k = rand.intRangeAtMost(usize, 1, n);
    var enabled: [n]bool = @splat(false);
    var taken: usize = 0;
    while (taken < k) {
        const i = rand.intRangeLessThan(usize, 0, n);
        if (!enabled[i]) {
            enabled[i] = true;
            taken += 1;
        }
    }
    return enabled;
}

/// Fill `buf` with random bytes, returning a random-length prefix.
pub fn randomSlice(rand: std.Random, buf: []u8) []u8 {
    rand.bytes(buf);
    const avg = buf.len / 4 + 1;
    return buf[0..@min(randomIntExponential(rand, usize, avg), buf.len)];
}

/// Pick a dictionary entry.
pub fn pick(rand: std.Random, comptime T: type, dict: []const T) T {
    return dict[rand.intRangeLessThan(usize, 0, dict.len)];
}

/// Append `s` into `buf[0..buf.len]` starting at `len`, saturating at capacity.
pub fn appendTrunc(buf: []u8, len: usize, s: []const u8) usize {
    assert(len <= buf.len);
    const n = @min(s.len, buf.len - len);
    @memcpy(buf[len..][0..n], s[0..n]);
    return len + n;
}

/// Parse a seed: decimal u64, or a 40-char hex commit hash.
pub fn parseSeed(s: []const u8) !u64 {
    if (s.len == 40) {
        var hex = true;
        for (s) |ch| {
            hex = hex and ((ch >= '0' and ch <= '9') or
                (ch >= 'a' and ch <= 'f') or (ch >= 'A' and ch <= 'F'));
        }
        if (hex) return std.fmt.parseInt(u64, s[24..], 16);
    }
    return std.fmt.parseInt(u64, s, 10);
}

/// Cap address space on Linux so an unbounded growth bug fails fast.
pub fn limitRam() void {
    if (comptime builtin.os.tag != .linux) return;
    const gib: usize = 1024 * 1024 * 1024;
    std.posix.setrlimit(std.posix.rlimit_resource.AS, .{ .cur = 20 * gib, .max = 20 * gib }) catch {};
}
