//! Deterministic fuzzer for WebSocket frame parsing/encoding, SSE header detection,
//! and HibernatedConnQueue state machine.

const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const ws_sse = @import("ws_sse.zig");

pub const events_smoke: usize = 20_000;
pub const events_default: usize = 200_000;

pub fn main(allocator: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = allocator;
    const total = args.events_max orelse events_default;
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();

    var q: ws_sse.HibernatedConnQueue = .{};
    var frame_buf: [256]u8 = undefined;
    var out_buf: [ws_sse.MAX_WAKE_QUEUE_BYTES]u8 = undefined;

    for (0..total) |_| {
        switch (rand.uintLessThan(u8, 4)) {
            0 => {
                const len = rand.uintLessThan(usize, frame_buf.len);
                rand.bytes(frame_buf[0..len]);
                switch (ws_sse.parseFrameHeader(frame_buf[0..len])) {
                    .ok => |h| {
                        assert(h.header_len <= len);
                        assert(h.rsv == 0);
                        if (h.masked and len > h.header_len) {
                            const end = @min(len, h.header_len + @as(usize, @intCast(@min(h.payload_len, 256))));
                            ws_sse.unmaskPayload(frame_buf[h.header_len..end], h.mask_key);
                        }
                    },
                    .incomplete, .invalid => {},
                }
            },
            1 => {
                const plen = rand.uintLessThan(usize, 200);
                var enc: [220]u8 = undefined;
                const masked = rand.boolean();
                var key: [4]u8 = undefined;
                rand.bytes(&key);
                const hlen = ws_sse.encodeFrameHeader(&enc, rand.boolean(), .binary, masked, key, plen) catch unreachable;
                const parsed = ws_sse.parseFrameHeader(enc[0..hlen]);
                assert(parsed == .ok);
                assert(parsed.ok.payload_len == plen);
                assert(parsed.ok.masked == masked);
            },
            2 => {
                const dlen = 1 + rand.uintLessThan(usize, 2048);
                rand.bytes(out_buf[0..dlen]);
                const prev_bytes = q.byte_count;
                if (q.enqueue(out_buf[0..dlen])) {
                    assert(q.byte_count == prev_bytes + dlen);
                } else |err| {
                    assert(err == error.QueueFull);
                    assert(q.byte_count == prev_bytes);
                }
            },
            else => {
                _ = q.pop(&out_buf) catch unreachable;
            },
        }
        q.checkInvariants();
    }
}
