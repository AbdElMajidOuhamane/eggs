const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const config = @import("../core/config.zig");
const http = @import("http.zig");

// Zero-allocation HTTP/1.1 parser, multi-app router, forward request
// builder, and response formatter: determinism, slice-containment,
// body/content-length invariants, and validation-name oracle checks.

pub const events_smoke: usize = 20_000;
pub const events_default: ?usize = null;

const Op = enum { parse_request, parse_response_head, valid_names, forward_rewrite, write_response, inject_conn_close };

const verbs = [_][]const u8{ "GET", "POST", "PUT", "DELETE", "HEAD", "OPTIONS", "PATCH", "" };
const paths = [_][]const u8{
    "/_eggs/health",
    "/_eggs/stats",
    "/_eggs/metrics",
    "/_eggs/list",
    "/_eggs/deploy?app=default&entry=examples/counter.js",
    "/_eggs/hibernate/alpha",
    "/_eggs/alarm/alpha?in_ms=5000",
    "/_eggs/migrate/alpha?to=eu",
    "/_eggs/apps/chat/migrate/room-1?to=eu",
    "/_eggs/apps/chat/hibernate/room-1",
    "/_eggs/apps/chat/alarm/room-1?in_ms=100",
    "/eggs/alpha",
    "/eggs/alpha/",
    "/eggs/alpha/inc?step=2",
    "/eggs/bad!id/x",
    "/apps/chat/eggs/room-1/ws",
    "/apps/bad..app/eggs/id",
    "/eggs/",
    "/eggs/a//__eggs/health",
    "/eggs/a/%5f%5feggs/activate",
    "/eggs/a/%5F%5Feggs/health",
    "/eggs/a/../__eggs/health",
    "/eggs/a/%2e%2e/secret",
    "/eggs/a/\x01bad",
    "http://127.0.0.1:8787/_eggs/health",
    "/",
    "/?k=v",
    "",
};
const protos = [_][]const u8{ "HTTP/1.1", "HTTP/1.0", "HTTP/2", "http/1.1", "" };
const headers_dict = [_][]const u8{
    "Host: 127.0.0.1:8787",
    "Content-Length: 0",
    "Content-Length: 5",
    "Content-Length: 4194304",
    "Content-Length: 4194305",
    "Content-Length: 999999999999999999999999",
    "Content-Length: abc",
    "Connection: keep-alive",
    "Connection: close",
    "Upgrade: websocket",
    "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
    "Accept: text/event-stream",
    "Origin: https://example.com",
    "X-Eggs-Forwarded: 1",
    "X-Eggs-Forwarded: 0",
    "Authorization: Bearer tok_123",
    "Authorization: Basic abc",
    "X-Egg-Id: alpha",
    "X-Egg-Id: bad/id",
    "X-Egg-App: chat",
    "Transfer-Encoding: chunked",
    "MalformedLineWithoutColon",
    "",
};
const line_ends = [_][]const u8{ "\r\n", "\n", "" };

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = gpa;
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 6);
    comptime assert(6 == @typeInfo(Op).@"enum".field_names.len);

    var buf: [8192]u8 = undefined;
    var out_buf: [16384]u8 = undefined;
    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;
        switch (op) {
            .parse_request => try fuzzParseRequest(rand, &buf),
            .parse_response_head => try fuzzParseResponseHead(rand, &buf),
            .valid_names => try fuzzValidNames(rand, &buf),
            .forward_rewrite => try fuzzForwardRewrite(rand, &buf, &out_buf),
            .write_response => try fuzzWriteResponse(rand, &buf, &out_buf),
            .inject_conn_close => try fuzzInjectConnClose(rand, &buf, &out_buf),
        }
    }
}

fn checkSliceInRegion(region: []const u8, s: []const u8) !void {
    if (s.len == 0) return;
    if (s.len > region.len) return error.SliceEscape;
    const r0 = @intFromPtr(region.ptr);
    const s0 = @intFromPtr(s.ptr);
    if (s0 < r0 or s0 + s.len > r0 + region.len) return error.SliceEscape;
}

fn buildRandomRequest(rand: std.Random, buf: *[8192]u8) []const u8 {
    if (rand.float(f64) < 0.15) {
        return fuzz.randomSlice(rand, buf);
    }

    var pos: usize = 0;
    pos = fuzz.appendTrunc(buf, pos, fuzz.pick(rand, []const u8, &verbs));
    pos = fuzz.appendTrunc(buf, pos, " ");
    pos = fuzz.appendTrunc(buf, pos, fuzz.pick(rand, []const u8, &paths));
    pos = fuzz.appendTrunc(buf, pos, " ");
    pos = fuzz.appendTrunc(buf, pos, fuzz.pick(rand, []const u8, &protos));
    pos = fuzz.appendTrunc(buf, pos, "\r\n");

    const nlines = rand.intRangeAtMost(usize, 0, 7);
    var i: usize = 0;
    while (i < nlines) : (i += 1) {
        pos = fuzz.appendTrunc(buf, pos, fuzz.pick(rand, []const u8, &headers_dict));
        pos = fuzz.appendTrunc(buf, pos, fuzz.pick(rand, []const u8, &line_ends));
    }

    if (rand.boolean()) pos = fuzz.appendTrunc(buf, pos, "\r\n");
    const extra = rand.intRangeAtMost(usize, 0, 32);
    var j: usize = 0;
    while (j < extra and pos < buf.len) : (j += 1) {
        const b = [_]u8{rand.int(u8)};
        pos = fuzz.appendTrunc(buf, pos, &b);
    }
    return buf[0..pos];
}

fn fuzzParseRequest(rand: std.Random, buf: *[8192]u8) !void {
    const input = buildRandomRequest(rand, buf);
    const res1 = http.parseRequest(input);
    const res2 = http.parseRequest(input);

    switch (res1) {
        .incomplete => if (res2 != .incomplete) return error.NotDeterministic,
        .invalid => if (res2 != .invalid) return error.NotDeterministic,
        .payload_too_large => if (res2 != .payload_too_large) return error.NotDeterministic,
        .ok => |p1| {
            const p2 = switch (res2) {
                .ok => |v| v,
                else => return error.NotDeterministic,
            };
            if (p1.header_end < 4 or p1.header_end > input.len) return error.BadHeaderEnd;
            if (p1.content_length > config.MAX_REQ_BODY_BYTES) return error.ContentLengthOverflow;
            if (p1.body_in_head > p1.content_length) return error.BodyInHeadOverflow;
            if (p1.body_in_head > input.len - p1.header_end) return error.BodyInHeadBounds;
            if (!std.mem.eql(u8, p1.method, p2.method) or !std.mem.eql(u8, p1.target, p2.target)) {
                return error.NotDeterministic;
            }
            const head_region = input[0..p1.header_end];
            try checkSliceInRegion(head_region, p1.method);
            try checkSliceInRegion(head_region, p1.target);
            if (p1.auth_bearer) |tok| try checkSliceInRegion(head_region, tok);
            if (p1.egg_id_header) |id| try checkSliceInRegion(head_region, id);
            if (p1.egg_app_header) |app| try checkSliceInRegion(head_region, app);
        },
    }
}

fn fuzzParseResponseHead(rand: std.Random, buf: *[8192]u8) !void {
    const samples = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: keep-alive\r\n\r\n{\"ok\":true}",
        "HTTP/1.1 204 No Content\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n",
        "HTTP/1.0 200 OK\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n",
        "HTTP/1.1 200 OK\r\n",
    };
    const raw = if (rand.boolean()) fuzz.pick(rand, []const u8, &samples) else fuzz.randomSlice(rand, buf);
    const is_head = rand.boolean();
    const r1 = http.parseResponseHead(raw, is_head);
    const r2 = http.parseResponseHead(raw, is_head);
    switch (r1) {
        .incomplete => if (r2 != .incomplete) return error.NotDeterministic,
        .invalid => if (r2 != .invalid) return error.NotDeterministic,
        .ok => |rh1| {
            const rh2 = switch (r2) {
                .ok => |v| v,
                else => return error.NotDeterministic,
            };
            if (rh1.header_end < 4 or rh1.header_end > raw.len) return error.BadHeaderEnd;
            if (rh1.status_code < 100 or rh1.status_code > 599) return error.BadStatus;
            if (rh1.chunked and rh1.content_length != null) return error.ChunkedWithContentLength;
            if (rh1.status_code != rh2.status_code or rh1.header_end != rh2.header_end) return error.NotDeterministic;
        },
    }
}

fn naiveValidName(name: []const u8, max_len: usize) bool {
    if (name.len == 0 or name.len > max_len) return false;
    for (name) |c| {
        const alnum = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9');
        if (!alnum and c != '-' and c != '_') return false;
    }
    return true;
}

fn fuzzValidNames(rand: std.Random, buf: *[8192]u8) !void {
    const raw = fuzz.randomSlice(rand, buf);
    const s = if (raw.len > 140) raw[0..140] else raw;
    if (http.isValidEggId(s) != naiveValidName(s, config.MAX_EGG_ID_LEN)) {
        return error.EggIdValidationMismatch;
    }
    if (http.isValidAppName(s) != naiveValidName(s, config.MAX_APP_NAME_LEN)) {
        return error.AppNameValidationMismatch;
    }
}

fn fuzzForwardRewrite(rand: std.Random, buf: *[8192]u8, out_buf: *[16384]u8) !void {
    const input = buildRandomRequest(rand, buf);
    const parsed = switch (http.parseRequest(input)) {
        .ok => |p| p,
        else => return,
    };

    const pn = http.buildPeerForwardRequest(out_buf, parsed, input) catch |err| switch (err) {
        error.BufferTooSmall => return,
    };
    if (pn < parsed.body_in_head or pn > out_buf.len) return error.BadPeerLen;
    if (!std.mem.startsWith(u8, out_buf[0..pn], parsed.method)) return error.BadPeerMethod;
    if (std.mem.indexOf(u8, out_buf[0..pn], "X-Eggs-Forwarded: 1\r\n") == null) {
        return error.MissingForwardHeader;
    }

    switch (parsed.route) {
        .egg => |er| {
            const en = http.buildForwardRequest(out_buf, parsed, input) catch |err| switch (err) {
                error.BufferTooSmall => return,
            };
            if (en < parsed.body_in_head or en > out_buf.len) return error.BadEggLen;
            if (!std.mem.startsWith(u8, out_buf[0..en], parsed.method)) return error.BadEggMethod;
            if (parsed.body_in_head > 0) {
                const orig_body = input[parsed.header_end .. parsed.header_end + parsed.body_in_head];
                const fwd_body = out_buf[en - parsed.body_in_head .. en];
                if (!std.mem.eql(u8, orig_body, fwd_body)) return error.ForwardedBodyMismatch;
            }
            _ = er;
        },
        else => {},
    }
}

fn fuzzWriteResponse(rand: std.Random, buf: *[8192]u8, out_buf: *[16384]u8) !void {
    const body = fuzz.randomSlice(rand, buf[0..512]);
    const cap = rand.intRangeAtMost(usize, 0, out_buf.len);
    const keep_alive = rand.boolean();
    const res = http.writeTextResponseConn(
        out_buf[0..cap],
        200,
        "OK",
        "text/plain",
        body,
        keep_alive,
    ) catch |err| switch (err) {
        error.BufferTooSmall => return,
    };
    if (res > cap) return error.WriteResponseOverflow;
    if (!std.mem.endsWith(u8, out_buf[0..res], body)) return error.WriteResponseBodyMismatch;
}

fn fuzzInjectConnClose(rand: std.Random, buf: *[8192]u8, out_buf: *[16384]u8) !void {
    const raw_len = if (rand.boolean()) blk: {
        const s = fuzz.randomSlice(rand, buf[0..512]);
        @memcpy(out_buf[0..s.len], s);
        break :blk s.len;
    } else blk: {
        const body = fuzz.randomSlice(rand, buf[0..256]);
        break :blk http.writeTextResponseConn(
            out_buf[0..2048],
            200,
            "OK",
            "text/plain",
            body,
            rand.boolean(),
        ) catch return;
    };

    const cap = rand.intRangeAtMost(usize, raw_len, @min(raw_len + 64, out_buf.len));
    const n1 = http.injectConnectionClose(out_buf[0..cap], raw_len);
    if (n1 > cap) return error.InjectConnCloseBounds;
    // Idempotent: a second pass must never modify the buffer length.
    const n2 = http.injectConnectionClose(out_buf[0..cap], n1);
    if (n2 != n1) return error.InjectConnCloseNotIdempotent;
}
