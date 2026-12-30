//! Deterministic fuzzer for SQLite WAL parser and manifest JSON codec.

const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const wal = @import("wal.zig");

pub const events_smoke: usize = 20_000;
pub const events_default: usize = 200_000;

pub fn main(allocator: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = allocator;
    const total = args.events_max orelse events_default;
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();

    var buf: [2048]u8 = undefined;
    var mbuf: [128]u8 = undefined;

    for (0..total) |_| {
        if (rand.boolean()) {
            const len = rand.uintLessThan(usize, buf.len);
            rand.bytes(buf[0..len]);
            if (wal.inspectWal(buf[0..len])) |summary| {
                assert(summary.valid_bytes <= len);
                assert(summary.valid_frames <= wal.MAX_WAL_FRAMES);
            } else |_| {}
        } else if (rand.boolean()) {
            const m: wal.WalManifest = .{
                .base_epoch = rand.int(u64),
                .wal_seq = rand.int(u32),
                .frame_count = rand.int(u32),
                .page_size = 4096,
            };
            const json = wal.formatManifest(&mbuf, m) catch unreachable;
            const parsed = wal.parseManifest(json) catch unreachable;
            assert(parsed.base_epoch == m.base_epoch);
            assert(parsed.wal_seq == m.wal_seq);
            assert(parsed.frame_count == m.frame_count);
            assert(parsed.page_size == m.page_size);
        } else {
            const len = rand.uintLessThan(usize, mbuf.len);
            rand.bytes(mbuf[0..len]);
            _ = wal.parseManifest(mbuf[0..len]) catch {};
        }
    }
}
