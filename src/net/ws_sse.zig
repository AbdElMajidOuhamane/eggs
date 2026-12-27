//! RFC 6455 WebSocket frame parser/encoder, SSE keepalive/detection helpers,
//! and bounded zero-allocation wake queue for hibernated WS/SSE connections.

const std = @import("std");
const assert = std.debug.assert;

pub const MAX_WAKE_QUEUE_BYTES: usize = 16384;
pub const MAX_WAKE_QUEUE_FRAMES: usize = 16;
pub const SSE_KEEPALIVE_COMMENT: []const u8 = ": keepalive\n\n";
const WS_GUID: []const u8 = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
    _,
};

pub const FrameHeader = struct {
    fin: bool,
    rsv: u3,
    opcode: Opcode,
    masked: bool,
    payload_len: u64,
    mask_key: [4]u8,
    header_len: u8,

    pub fn isControl(self: FrameHeader) bool {
        return @backingInt(self.opcode) >= 0x8;
    }
};

pub const ParseFrameResult = union(enum) {
    incomplete,
    invalid,
    ok: FrameHeader,
};

pub fn parseFrameHeader(buf: []const u8) ParseFrameResult {
    if (buf.len < 2) return .incomplete;
    const b0 = buf[0];
    const b1 = buf[1];

    const fin = (b0 & 0x80) != 0;
    const rsv: u3 = @intCast((b0 >> 4) & 0x07);
    if (rsv != 0) return .invalid;

    const opcode: Opcode = @fromBackingInt(@intCast(@as(u4, @intCast(b0 & 0x0f))));
    const masked = (b1 & 0x80) != 0;
    const len7 = b1 & 0x7f;

    var pos: usize = 2;
    var payload_len: u64 = len7;
    if (len7 == 126) {
        if (buf.len < pos + 2) return .incomplete;
        payload_len = std.mem.readInt(u16, buf[pos..][0..2], .big);
        if (payload_len < 126) return .invalid;
        pos += 2;
    } else if (len7 == 127) {
        if (buf.len < pos + 8) return .incomplete;
        payload_len = std.mem.readInt(u64, buf[pos..][0..8], .big);
        if ((payload_len >> 63) != 0 or payload_len <= 65535) return .invalid;
        pos += 8;
    }

    if (@backingInt(opcode) >= 0x8) {
        if (!fin or payload_len > 125) return .invalid;
    }

    var mask_key: [4]u8 = @splat(0);
    if (masked) {
        if (buf.len < pos + 4) return .incomplete;
        @memcpy(&mask_key, buf[pos .. pos + 4]);
        pos += 4;
    }

    assert(pos <= 14);
    return .{ .ok = .{
        .fin = fin,
        .rsv = rsv,
        .opcode = opcode,
        .masked = masked,
        .payload_len = payload_len,
        .mask_key = mask_key,
        .header_len = @intCast(pos),
    } };
}

pub fn unmaskPayload(buf: []u8, mask_key: [4]u8) void {
    for (buf, 0..) |*b, i| {
        b.* ^= mask_key[i & 3];
    }
}

pub fn encodeFrameHeader(
    out: []u8,
    fin: bool,
    opcode: Opcode,
    masked: bool,
    mask_key: [4]u8,
    payload_len: usize,
) error{BufferTooSmall}!usize {
    const ext_len: usize = if (payload_len <= 125) 0 else if (payload_len <= 65535) 2 else 8;
    const mask_len: usize = if (masked) 4 else 0;
    const total = 2 + ext_len + mask_len;
    if (out.len < total) return error.BufferTooSmall;

    out[0] = (if (fin) @as(u8, 0x80) else 0) | @as(u8, @backingInt(opcode));
    const mask_bit: u8 = if (masked) 0x80 else 0;
    var pos: usize = 2;
    if (payload_len <= 125) {
        out[1] = mask_bit | @as(u8, @intCast(payload_len));
    } else if (payload_len <= 65535) {
        out[1] = mask_bit | 126;
        std.mem.writeInt(u16, out[2..4], @intCast(payload_len), .big);
        pos = 4;
    } else {
        out[1] = mask_bit | 127;
        std.mem.writeInt(u64, out[2..10], payload_len, .big);
        pos = 10;
    }
    if (masked) {
        @memcpy(out[pos .. pos + 4], &mask_key);
        pos += 4;
    }
    assert(pos == total);
    return pos;
}

pub fn buildPongFrame(out: []u8, payload: []const u8) error{ BufferTooSmall, PayloadTooLarge }!usize {
    if (payload.len > 125) return error.PayloadTooLarge;
    const hdr_len = try encodeFrameHeader(out, true, .pong, false, .{ 0, 0, 0, 0 }, payload.len);
    if (out.len < hdr_len + payload.len) return error.BufferTooSmall;
    if (payload.len > 0) @memcpy(out[hdr_len .. hdr_len + payload.len], payload);
    return hdr_len + payload.len;
}

pub fn buildCloseFrame(out: []u8, code: u16) error{BufferTooSmall}!usize {
    const hdr_len = try encodeFrameHeader(out, true, .close, false, .{ 0, 0, 0, 0 }, 2);
    if (out.len < hdr_len + 2) return error.BufferTooSmall;
    std.mem.writeInt(u16, out[hdr_len..][0..2], code, .big);
    return hdr_len + 2;
}

pub fn computeAcceptKey(client_key: []const u8, out: *[28]u8) error{InvalidKey}![]const u8 {
    if (client_key.len == 0 or client_key.len > 64) return error.InvalidKey;
    var combined: [64 + WS_GUID.len]u8 = undefined;
    @memcpy(combined[0..client_key.len], client_key);
    @memcpy(combined[client_key.len .. client_key.len + WS_GUID.len], WS_GUID);

    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(combined[0 .. client_key.len + WS_GUID.len], &digest, .{});
    return std.base64.standard.Encoder.encode(out, &digest);
}

pub fn isSseResponseHeaders(head: []const u8) bool {
    var pos: usize = 0;
    while (pos < head.len) {
        const next_rel = std.mem.indexOf(u8, head[pos..], "\r\n");
        const line = if (next_rel) |rel| head[pos .. pos + rel] else head[pos..];
        pos += if (next_rel) |rel| rel + 2 else head.len - pos;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "content-type")) continue;
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (val.len >= "text/event-stream".len and
            std.ascii.eqlIgnoreCase(val[0.."text/event-stream".len], "text/event-stream"))
        {
            return true;
        }
    }
    return false;
}

pub const HibernatedConnQueue = struct {
    buf: [MAX_WAKE_QUEUE_BYTES]u8 = undefined,
    frame_lens: [MAX_WAKE_QUEUE_FRAMES]u16 = @splat(0),
    head: u8 = 0,
    tail: u8 = 0,
    frame_count: u8 = 0,
    byte_count: u16 = 0,
    read_off: u16 = 0,
    write_off: u16 = 0,

    pub fn reset(self: *HibernatedConnQueue) void {
        self.frame_lens = @splat(0);
        self.head = 0;
        self.tail = 0;
        self.frame_count = 0;
        self.byte_count = 0;
        self.read_off = 0;
        self.write_off = 0;
    }

    pub fn enqueue(self: *HibernatedConnQueue, data: []const u8) error{QueueFull}!void {
        if (data.len == 0) return;
        if (self.frame_count >= MAX_WAKE_QUEUE_FRAMES) return error.QueueFull;
        if (@as(usize, self.byte_count) + data.len > MAX_WAKE_QUEUE_BYTES) return error.QueueFull;

        var pos: usize = self.write_off;
        for (data) |b| {
            self.buf[pos] = b;
            pos += 1;
            if (pos == MAX_WAKE_QUEUE_BYTES) pos = 0;
        }
        self.write_off = @intCast(pos);
        self.frame_lens[self.tail] = @intCast(data.len);
        self.tail = @intCast((@as(usize, self.tail) + 1) % MAX_WAKE_QUEUE_FRAMES);
        self.frame_count += 1;
        self.byte_count += @intCast(data.len);
        self.checkInvariants();
    }

    pub fn pop(self: *HibernatedConnQueue, out: []u8) error{BufferTooSmall}!?[]const u8 {
        if (self.frame_count == 0) return null;
        const len = self.frame_lens[self.head];
        if (out.len < len) return error.BufferTooSmall;

        var pos: usize = self.read_off;
        for (0..len) |i| {
            out[i] = self.buf[pos];
            pos += 1;
            if (pos == MAX_WAKE_QUEUE_BYTES) pos = 0;
        }
        self.read_off = @intCast(pos);
        self.frame_lens[self.head] = 0;
        self.head = @intCast((@as(usize, self.head) + 1) % MAX_WAKE_QUEUE_FRAMES);
        self.frame_count -= 1;
        self.byte_count -= len;
        self.checkInvariants();
        return out[0..len];
    }

    pub fn checkInvariants(self: *const HibernatedConnQueue) void {
        assert(self.frame_count <= MAX_WAKE_QUEUE_FRAMES);
        assert(self.byte_count <= MAX_WAKE_QUEUE_BYTES);
        assert(self.head < MAX_WAKE_QUEUE_FRAMES);
        assert(self.tail < MAX_WAKE_QUEUE_FRAMES);
        assert(self.read_off < MAX_WAKE_QUEUE_BYTES);
        assert(self.write_off < MAX_WAKE_QUEUE_BYTES);

        var sum: usize = 0;
        var idx: usize = self.head;
        for (0..self.frame_count) |_| {
            assert(self.frame_lens[idx] > 0);
            sum += self.frame_lens[idx];
            idx = (idx + 1) % MAX_WAKE_QUEUE_FRAMES;
        }
        assert(sum == self.byte_count);
    }
};

test "ws_sse frame header parse, unmask, encode, pong, close, accept key" {
    // Masked client text frame: "Hi"
    var frame = [_]u8{ 0x81, 0x82, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x93 };
    const hdr = switch (parseFrameHeader(&frame)) {
        .ok => |h| h,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(hdr.fin);
    try std.testing.expectEqual(Opcode.text, hdr.opcode);
    try std.testing.expect(hdr.masked);
    try std.testing.expectEqual(@as(u64, 2), hdr.payload_len);
    try std.testing.expectEqual(@as(u8, 6), hdr.header_len);

    unmaskPayload(frame[hdr.header_len..], hdr.mask_key);
    try std.testing.expectEqualStrings("Hi", frame[hdr.header_len..]);

    // 16-bit and 64-bit length encoding + parsing
    var enc_buf: [32]u8 = undefined;
    const h16_len = try encodeFrameHeader(&enc_buf, false, .binary, true, .{ 1, 2, 3, 4 }, 300);
    try std.testing.expectEqual(@as(usize, 8), h16_len);
    const h16 = switch (parseFrameHeader(enc_buf[0..h16_len])) {
        .ok => |h| h,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(!h16.fin);
    try std.testing.expectEqual(@as(u64, 300), h16.payload_len);

    const h64_len = try encodeFrameHeader(&enc_buf, true, .binary, false, .{ 0, 0, 0, 0 }, 70000);
    try std.testing.expectEqual(@as(usize, 10), h64_len);
    const h64 = switch (parseFrameHeader(enc_buf[0..h64_len])) {
        .ok => |h| h,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(u64, 70000), h64.payload_len);

    // Invalid frames: RSV != 0, fragmented control, oversized control
    try std.testing.expectEqual(ParseFrameResult.invalid, parseFrameHeader(&[_]u8{ 0xc1, 0x00 }));
    try std.testing.expectEqual(ParseFrameResult.invalid, parseFrameHeader(&[_]u8{ 0x09, 0x00 }));
    try std.testing.expectEqual(ParseFrameResult.invalid, parseFrameHeader(&[_]u8{ 0x89, 126, 0, 126 }));
    try std.testing.expectEqual(ParseFrameResult.incomplete, parseFrameHeader(&[_]u8{0x81}));

    // Pong and Close builders
    var pong_buf: [16]u8 = undefined;
    const plen = try buildPongFrame(&pong_buf, "hey");
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x8A, 3, 'h', 'e', 'y' }, pong_buf[0..plen]);
    const too_big: [126]u8 = @splat('a');
    try std.testing.expectError(error.PayloadTooLarge, buildPongFrame(&pong_buf, &too_big));

    var close_buf: [8]u8 = undefined;
    const clen = try buildCloseFrame(&close_buf, 1013);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x88, 2, 0x03, 0xf5 }, close_buf[0..clen]);

    // RFC 6455 Section 1.3 test vector
    var accept_buf: [28]u8 = undefined;
    const accept = try computeAcceptKey("dGhlIHNhbXBsZSBub25jZQ==", &accept_buf);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", accept);
}

test "ws_sse SSE detection and HibernatedConnQueue wrap/overflow" {
    try std.testing.expect(isSseResponseHeaders("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\n\r\n"));
    try std.testing.expect(!isSseResponseHeaders("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n"));

    var q: HibernatedConnQueue = .{};
    q.checkInvariants();

    var big: [4096]u8 = @splat('x');
    try q.enqueue(&big);
    try q.enqueue(&big);
    try q.enqueue(&big);
    try q.enqueue(&big);
    try std.testing.expectError(error.QueueFull, q.enqueue("y"));

    var out: [4096]u8 = undefined;
    const first = (try q.pop(&out)).?;
    try std.testing.expectEqual(@as(usize, 4096), first.len);
    // Enqueue across ring wrap boundary.
    try q.enqueue("wrap-msg");
    for (0..3) |_| _ = try q.pop(&out);
    const wrapped = (try q.pop(&out)).?;
    try std.testing.expectEqualStrings("wrap-msg", wrapped);
    try std.testing.expectEqual(@as(?[]const u8, null), try q.pop(&out));

    // Max frame count boundary
    for (0..MAX_WAKE_QUEUE_FRAMES) |_| try q.enqueue("a");
    try std.testing.expectError(error.QueueFull, q.enqueue("b"));
}
