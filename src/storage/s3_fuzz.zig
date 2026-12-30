const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const s3 = @import("s3.zig");
const s3_worker = @import("s3_worker.zig");

// S3/R2 endpoint parser, peer address parser, lease JSON scanners,
// AWS SigV4 header signer, and async worker ring queue invariants.

pub const events_smoke: usize = 20_000;
pub const events_default: ?usize = null;

const Op = enum { endpoint, host_port, lease_json, sigv4, list_alarm_xml, worker_queue, chunked_body };

const endpoints = [_][]const u8{
    "http://127.0.0.1:9000",
    "https://r2.example.com",
    "https://s3.us-east-1.amazonaws.com:8443/prefix",
    "http://localhost:0",
    "http://:9000",
    "ftp://example.com",
    "",
    "http://bad:notaport",
};

const addrs = [_][]const u8{
    "127.0.0.1:18787",
    "10.0.0.2:8787",
    "169.254.169.254:80",
    "user@10.0.0.2:8787",
    "10.0.0.2/evil:8787",
    "10.0.0.2\r\n:8787",
    ":8787",
    "host:0",
    "host:65536",
    "nocolon",
    "",
};

const lease_jsons = [_][]const u8{
    "{\"epoch\":3,\"node\":\"node-1\",\"addr\":\"127.0.0.1:18787\",\"region\":\"eu-west\",\"state\":\"active\"}",
    "{\"epoch\":99,\"node\":\"node-2\",\"addr\":\"10.0.0.5:8787\",\"state\":\"hibernated\"}",
    "{\"epoch\":   42,\"node\":\"node-3\",\"addr\":\"badaddr\",\"state\":\"active\"}",
    "{\"epoch\":abc,\"state\":\"active\"}",
    "{}",
    "",
};

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 7);
    comptime assert(7 == @typeInfo(Op).@"enum".field_names.len);

    var buf: [512]u8 = undefined;
    var sig_out1: [1024]u8 = undefined;
    var sig_out2: [1024]u8 = undefined;
    var rq: s3_worker.RingQueue(u32, 64) = .{};
    rq.init();
    var model: [64]u32 = undefined;
    var m_head: usize = 0;
    var m_tail: usize = 0;
    var m_len: usize = 0;
    var next_val: u32 = 1;

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        switch (op) {
            .endpoint => try fuzzEndpoint(rand, &buf),
            .host_port => try fuzzHostPort(rand, &buf),
            .lease_json => try fuzzLeaseJson(rand, &buf),
            .sigv4 => try fuzzSigV4(rand, &sig_out1, &sig_out2),
            .list_alarm_xml => try fuzzListAlarmXml(rand, &buf),
            .worker_queue => try fuzzWorkerQueue(rand, &rq, &model, &m_head, &m_tail, &m_len, &next_val),
            .chunked_body => try fuzzChunkedBody(gpa, rand, &buf),
        }
    }
}

fn fuzzChunkedBody(gpa: std.mem.Allocator, rand: std.Random, buf: *[512]u8) !void {
    const chunk_samples = [_][]const u8{
        "5\r\nhello\r\n0\r\n\r\n",
        "3;a=1\r\nfoo\r\n3\r\nbar\r\n0\r\n\r\n",
        "0\r\n\r\n",
        "2\r\nok\r\n0\r\nTrailer: v\r\n\r\n",
        "5\r\nshort",
        "zz\r\nbad\r\n0\r\n\r\n",
        "",
    };
    const resp_samples = [_][]const u8{
        "HTTP/1.1 404 Not Found\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\nabc",
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi",
        "",
    };

    const chunk_raw = if (rand.boolean())
        fuzz.pick(rand, []const u8, &chunk_samples)
    else
        fuzz.randomSlice(rand, buf);

    const c1 = s3.decodeChunkedBody(gpa, chunk_raw);
    const c2 = s3.decodeChunkedBody(gpa, chunk_raw);
    if (c1) |b1| {
        defer gpa.free(b1);
        const b2 = c2 catch return error.ChunkedNotDeterministic;
        defer gpa.free(b2);
        if (!std.mem.eql(u8, b1, b2)) return error.ChunkedNotDeterministic;
    } else |e1| {
        if (c2) |b2| {
            gpa.free(b2);
            return error.ChunkedNotDeterministic;
        } else |e2| {
            if (e1 != e2) return error.ChunkedNotDeterministic;
        }
    }

    const resp_raw = if (rand.boolean())
        fuzz.pick(rand, []const u8, &resp_samples)
    else
        fuzz.randomSlice(rand, buf);

    const r1 = s3.parseS3Response(gpa, resp_raw);
    const r2 = s3.parseS3Response(gpa, resp_raw);
    if (r1) |p1| {
        defer gpa.free(p1.body);
        const p2 = r2 catch return error.RespNotDeterministic;
        defer gpa.free(p2.body);
        if (p1.status != p2.status or !std.mem.eql(u8, p1.body, p2.body)) return error.RespNotDeterministic;
    } else |e1| {
        if (r2) |p2| {
            gpa.free(p2.body);
            return error.RespNotDeterministic;
        } else |e2| {
            if (e1 != e2) return error.RespNotDeterministic;
        }
    }
}

fn fuzzWorkerQueue(
    rand: std.Random,
    rq: *s3_worker.RingQueue(u32, 64),
    model: *[64]u32,
    m_head: *usize,
    m_tail: *usize,
    m_len: *usize,
    next_val: *u32,
) !void {
    if (rand.boolean()) {
        const v = next_val.*;
        next_val.* +%= 1;
        const ok = rq.push(v);
        const expect_ok = m_len.* < 64;
        if (ok != expect_ok) return error.RingPushMismatch;
        if (ok) {
            model[m_tail.*] = v;
            m_tail.* = (m_tail.* + 1) & 63;
            m_len.* += 1;
        }
    } else {
        const got = rq.pop();
        if (m_len.* == 0) {
            if (got != null) return error.RingPopExpectedNull;
        } else {
            const want = model[m_head.*];
            m_head.* = (m_head.* + 1) & 63;
            m_len.* -= 1;
            if (got == null or got.? != want) return error.RingPopMismatch;
        }
    }
    if (rq.len != m_len.*) return error.RingLenMismatch;
}

fn fuzzListAlarmXml(rand: std.Random, buf: *[512]u8) !void {
    const samples = [_][]const u8{
        "<Contents><Key>eggs/default/a1/alarm.json</Key></Contents>",
        "<Contents><Key>eggs/chat/room-1/alarm.json</Key><Key>eggs/bad..app/x/alarm.json</Key></Contents>",
        "<Key>eggs/default/a/b/alarm.json</Key>",
        "<Key>unclosed",
        "",
    };
    const xml = if (rand.boolean())
        fuzz.pick(rand, []const u8, &samples)
    else
        fuzz.randomSlice(rand, buf);
    var out: [8]s3.RemoteAlarmKey = undefined;
    const n1 = s3.parseListAlarmKeys(xml, &out);
    const n2 = s3.parseListAlarmKeys(xml, &out);
    if (n1 != n2 or n1 > out.len) return error.NotDeterministic;
    for (out[0..n1]) |k| {
        if (k.app_len == 0 or k.id_len == 0) return error.InvalidAlarmKey;
    }
}

fn fuzzEndpoint(rand: std.Random, buf: *[512]u8) !void {
    const raw = if (rand.boolean())
        fuzz.pick(rand, []const u8, &endpoints)
    else
        fuzz.randomSlice(rand, buf);

    const r1 = s3.parseEndpoint(raw);
    const r2 = s3.parseEndpoint(raw);
    if (r1) |ep| {
        const ep2 = r2 catch return error.NotDeterministic;
        if (ep.port == 0 or ep.host.len == 0) return error.InvalidEndpointAccepted;
        if (ep.use_tls != std.mem.startsWith(u8, raw, "https://")) return error.TlsMismatch;
        if (ep.port != ep2.port or !std.mem.eql(u8, ep.host, ep2.host)) return error.NotDeterministic;
    } else |e1| {
        if (r2) |_| return error.NotDeterministic else |e2| {
            if (e1 != e2) return error.NotDeterministic;
        }
    }
}

fn fuzzHostPort(rand: std.Random, buf: *[512]u8) !void {
    const raw = if (rand.boolean())
        fuzz.pick(rand, []const u8, &addrs)
    else
        fuzz.randomSlice(rand, buf);

    const r1 = s3.parseHostPort(raw);
    const r2 = s3.parseHostPort(raw);
    if (r1) |p1| {
        const p2 = r2 orelse return error.NotDeterministic;
        if (p1.port == 0 or p1.host_len == 0 or p1.host_len > 128) return error.BadPeerOwner;
        if (p1.port != p2.port or !std.mem.eql(u8, p1.hostSlice(), p2.hostSlice())) return error.NotDeterministic;
    } else if (r2 != null) {
        return error.NotDeterministic;
    }
}

fn fuzzLeaseJson(rand: std.Random, buf: *[512]u8) !void {
    const json = if (rand.float(f64) < 0.7)
        fuzz.pick(rand, []const u8, &lease_jsons)
    else
        fuzz.randomSlice(rand, buf);

    const e1 = s3.parseLeaseJsonEpoch(json);
    const e2 = s3.parseLeaseJsonEpoch(json);
    if (e1 != e2) return error.EpochNotDeterministic;

    _ = s3.parseLeaseJsonStr(json, "node");
    _ = s3.parseLeaseJsonStr(json, "state");

    const self_id = if (rand.boolean()) "node-1" else "node-2";
    const p = s3.checkPeerOwner(json, self_id, 1000);
    if (p) |peer| {
        const state = s3.parseLeaseJsonStr(json, "state") orelse return error.MissingState;
        const node = s3.parseLeaseJsonStr(json, "node") orelse return error.MissingNode;
        if (!std.mem.eql(u8, state, "active")) return error.InactivePeerReturned;
        if (std.mem.eql(u8, node, self_id)) return error.SelfPeerReturned;
        if (peer.port == 0 or peer.host_len == 0) return error.InvalidPeerReturned;
    }
}

fn fuzzSigV4(rand: std.Random, out1: *[1024]u8, out2: *[1024]u8) !void {
    const methods = [_][]const u8{ "GET", "PUT", "HEAD" };
    const uris = [_][]const u8{ "/bucket/eggs/default/alpha/egg.db", "/bucket/key", "/bucket?list-type=2&prefix=eggs%2F" };
    const hosts = [_][]const u8{ "127.0.0.1:9000", "r2.example.com" };
    const dates = [_][]const u8{ "20261219T000000Z", "20260101T123456Z" };
    const regions = [_][]const u8{ "us-east-1", "auto" };

    const m = fuzz.pick(rand, []const u8, &methods);
    const uri = fuzz.pick(rand, []const u8, &uris);
    const host = fuzz.pick(rand, []const u8, &hosts);
    const dt = fuzz.pick(rand, []const u8, &dates);
    const reg = fuzz.pick(rand, []const u8, &regions);
    const payload_hash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";

    const s1 = s3.signSigV4(out1, m, uri, host, dt, payload_hash, reg, "AKIAEXAMPLE", "secretkey123") catch return;
    const s2 = s3.signSigV4(out2, m, uri, host, dt, payload_hash, reg, "AKIAEXAMPLE", "secretkey123") catch return error.NotDeterministic;

    if (!std.mem.eql(u8, s1, s2)) return error.SigNotDeterministic;
    if (!std.mem.startsWith(u8, s1, "AWS4-HMAC-SHA256 Credential=")) return error.BadSigPrefix;
    const sig_tag = "Signature=";
    const idx = std.mem.indexOf(u8, s1, sig_tag) orelse return error.MissingSignature;
    const hex = s1[idx + sig_tag.len ..];
    if (hex.len != 64) return error.BadSignatureLen;
    for (hex) |ch| {
        if (!((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'))) return error.BadSignatureHex;
    }
}
