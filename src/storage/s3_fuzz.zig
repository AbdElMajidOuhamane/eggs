const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const s3 = @import("s3.zig");

// S3/R2 endpoint parser, peer address parser, lease JSON scanners, and
// AWS SigV4 header signer: determinism, TLS port defaults, and output checks.

pub const events_smoke: usize = 20_000;
pub const events_default: ?usize = null;

const Op = enum { endpoint, host_port, lease_json, sigv4, list_alarm_xml };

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
    _ = gpa;
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 5);
    comptime assert(5 == @typeInfo(Op).@"enum".field_names.len);

    var buf: [512]u8 = undefined;
    var sig_out1: [1024]u8 = undefined;
    var sig_out2: [1024]u8 = undefined;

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
        }
    }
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
