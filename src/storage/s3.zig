//! S3/R2-compatible HTTP/1.1 client with AWS SigV4 signing, conditional CAS
//! leasing (`If-None-Match` / `If-Match`), and SQLite snapshot pull/push.

const std = @import("std");
const assert = std.debug.assert;
const config = @import("../core/config.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

pub const MAX_ETAG_LEN: usize = 128;

pub const Endpoint = struct {
    host: []const u8,
    port: u16,
};

pub const RemoteLease = struct {
    epoch: u64,
    etag: [MAX_ETAG_LEN]u8,
    etag_len: u8,

    pub fn etagSlice(self: *const RemoteLease) []const u8 {
        return self.etag[0..self.etag_len];
    }
};

pub const StorageError = error{
    InvalidEndpoint,
    LeaseConflict,
    HttpError,
    SnapshotTooLarge,
    ResponseTooLarge,
};

pub fn parseEndpoint(url: []const u8) StorageError!Endpoint {
    const prefix = "http://";
    if (!std.mem.startsWith(u8, url, prefix)) return StorageError.InvalidEndpoint;
    const rest = url[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/');
    const host_port = if (slash) |s| rest[0..s] else rest;
    if (host_port.len == 0) return StorageError.InvalidEndpoint;

    if (std.mem.lastIndexOfScalar(u8, host_port, ':')) |colon| {
        const host = host_port[0..colon];
        const port = std.fmt.parseInt(u16, host_port[colon + 1 ..], 10) catch
            return StorageError.InvalidEndpoint;
        if (host.len == 0 or port == 0) return StorageError.InvalidEndpoint;
        return .{ .host = host, .port = port };
    }
    return .{ .host = host_port, .port = 80 };
}

pub fn acquireRemoteLease(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    app_name: []const u8,
    egg_id: []const u8,
    owner_pid: i32,
    now_ms: i64,
) !RemoteLease {
    var key_buf: [256]u8 = undefined;
    const obj_path = try std.fmt.bufPrint(
        &key_buf,
        "/{s}/eggs/{s}/{s}/lease.json",
        .{ cfg.s3_bucket.?, app_name, egg_id },
    );

    const get_res = try doS3Request(io, allocator, cfg, "GET", obj_path, "", null, null);
    defer allocator.free(get_res.body);

    var prev_epoch: u64 = 0;
    var prev_etag_buf: [MAX_ETAG_LEN]u8 = undefined;
    var prev_etag: ?[]const u8 = null;

    if (get_res.status == 200) {
        prev_epoch = parseLeaseJsonEpoch(get_res.body);
        if (get_res.etag_len > 0) {
            @memcpy(prev_etag_buf[0..get_res.etag_len], get_res.etag[0..get_res.etag_len]);
            prev_etag = prev_etag_buf[0..get_res.etag_len];
        }
    } else if (get_res.status != 404) {
        return StorageError.HttpError;
    }

    const next_epoch = prev_epoch + 1;
    var payload_buf: [256]u8 = undefined;
    const payload = try std.fmt.bufPrint(
        &payload_buf,
        "{{\"epoch\":{d},\"node\":\"{s}\",\"pid\":{d},\"acquired_ms\":{d},\"state\":\"active\"}}",
        .{ next_epoch, cfg.node_id, owner_pid, now_ms },
    );

    const if_none_match: ?[]const u8 = if (prev_etag == null) "*" else null;
    const put_res = try doS3Request(io, allocator, cfg, "PUT", obj_path, payload, prev_etag, if_none_match);
    defer allocator.free(put_res.body);

    if (put_res.status == 412 or put_res.status == 409) {
        return StorageError.LeaseConflict;
    }
    if (put_res.status < 200 or put_res.status >= 300) {
        return StorageError.HttpError;
    }

    var out: RemoteLease = .{
        .epoch = next_epoch,
        .etag = undefined,
        .etag_len = put_res.etag_len,
    };
    if (put_res.etag_len > 0) {
        @memcpy(out.etag[0..put_res.etag_len], put_res.etag[0..put_res.etag_len]);
    }
    return out;
}

pub fn releaseRemoteLease(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    app_name: []const u8,
    egg_id: []const u8,
    epoch: u64,
    etag: []const u8,
    now_ms: i64,
) void {
    if (epoch == 0) return;
    var key_buf: [256]u8 = undefined;
    const obj_path = std.fmt.bufPrint(
        &key_buf,
        "/{s}/eggs/{s}/{s}/lease.json",
        .{ cfg.s3_bucket.?, app_name, egg_id },
    ) catch return;

    var payload_buf: [256]u8 = undefined;
    const payload = std.fmt.bufPrint(
        &payload_buf,
        "{{\"epoch\":{d},\"node\":\"{s}\",\"pid\":0,\"released_ms\":{d},\"state\":\"hibernated\"}}",
        .{ epoch, cfg.node_id, now_ms },
    ) catch return;

    const if_match: ?[]const u8 = if (etag.len > 0) etag else null;
    const res = doS3Request(io, allocator, cfg, "PUT", obj_path, payload, if_match, null) catch return;
    allocator.free(res.body);
}

pub fn pullSnapshot(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    app_name: []const u8,
    egg_id: []const u8,
    local_db_path: []const u8,
) !bool {
    var key_buf: [256]u8 = undefined;
    const obj_path = try std.fmt.bufPrint(
        &key_buf,
        "/{s}/eggs/{s}/{s}/egg.db",
        .{ cfg.s3_bucket.?, app_name, egg_id },
    );

    const res = try doS3Request(io, allocator, cfg, "GET", obj_path, "", null, null);
    defer allocator.free(res.body);

    if (res.status == 404) return false;
    if (res.status < 200 or res.status >= 300) return StorageError.HttpError;

    var tmp_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{local_db_path});

    {
        const f = try std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, res.body);
    }
    try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), local_db_path, io);
    return true;
}

pub fn pushSnapshot(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    app_name: []const u8,
    egg_id: []const u8,
    local_db_path: []const u8,
) !void {
    const f = std.Io.Dir.cwd().openFile(io, local_db_path, .{}) catch return;
    defer f.close(io);

    const stat = try f.stat(io);
    if (stat.size > config.MAX_SNAPSHOT_BYTES) return StorageError.SnapshotTooLarge;

    const bytes = try allocator.alloc(u8, @intCast(stat.size));
    defer allocator.free(bytes);

    var rbuf: [4096]u8 = undefined;
    var r = f.reader(io, &rbuf);
    const n = try r.interface.readSliceShort(bytes);

    var key_buf: [256]u8 = undefined;
    const obj_path = try std.fmt.bufPrint(
        &key_buf,
        "/{s}/eggs/{s}/{s}/egg.db",
        .{ cfg.s3_bucket.?, app_name, egg_id },
    );

    const res = try doS3Request(io, allocator, cfg, "PUT", obj_path, bytes[0..n], null, null);
    defer allocator.free(res.body);
    if (res.status < 200 or res.status >= 300) return StorageError.HttpError;
}

const S3Response = struct {
    status: u16,
    etag: [MAX_ETAG_LEN]u8,
    etag_len: u8,
    body: []u8,
};

fn doS3Request(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    method: []const u8,
    path: []const u8,
    body: []const u8,
    if_match: ?[]const u8,
    if_none_match: ?[]const u8,
) !S3Response {
    const ep = try parseEndpoint(cfg.s3_endpoint.?);
    const addr = try std.Io.net.IpAddress.resolve(io, ep.host, ep.port);
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var payload_hash_hex: [64]u8 = undefined;
    sha256Hex(body, &payload_hash_hex);

    var amz_date: [16]u8 = undefined;
    formatAmzDate(&amz_date);

    var host_hdr_buf: [128]u8 = undefined;
    const host_hdr = try std.fmt.bufPrint(&host_hdr_buf, "{s}:{d}", .{ ep.host, ep.port });

    var auth_buf: [512]u8 = undefined;
    var auth_hdr: ?[]const u8 = null;
    if (cfg.s3_access_key) |ak| {
        if (cfg.s3_secret_key) |sk| {
            auth_hdr = try signSigV4(
                &auth_buf,
                method,
                path,
                host_hdr,
                &amz_date,
                &payload_hash_hex,
                cfg.s3_region,
                ak,
                sk,
            );
        }
    }

    var req_head_buf: [2048]u8 = undefined;
    var pos: usize = 0;
    const l1 = try std.fmt.bufPrint(
        req_head_buf[pos..],
        "{s} {s} HTTP/1.1\r\nHost: {s}\r\nContent-Length: {d}\r\nx-amz-date: {s}\r\nx-amz-content-sha256: {s}\r\nConnection: close\r\n",
        .{ method, path, host_hdr, body.len, &amz_date, &payload_hash_hex },
    );
    pos += l1.len;

    if (if_match) |em| {
        const l = try std.fmt.bufPrint(req_head_buf[pos..], "If-Match: {s}\r\n", .{em});
        pos += l.len;
    }
    if (if_none_match) |enm| {
        const l = try std.fmt.bufPrint(req_head_buf[pos..], "If-None-Match: {s}\r\n", .{enm});
        pos += l.len;
    }
    if (auth_hdr) |ah| {
        const l = try std.fmt.bufPrint(req_head_buf[pos..], "Authorization: {s}\r\n", .{ah});
        pos += l.len;
    }
    @memcpy(req_head_buf[pos .. pos + 2], "\r\n");
    pos += 2;

    var wbuf: [4096]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(req_head_buf[0..pos]);
    if (body.len > 0) try w.interface.writeAll(body);
    try w.interface.flush();

    var resp_buf: std.ArrayList(u8) = .empty;
    defer resp_buf.deinit(allocator);

    var rbuf: [4096]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = r.interface.readSliceShort(&chunk) catch break;
        if (n == 0) break;
        if (resp_buf.items.len + n > config.MAX_SNAPSHOT_BYTES + 8192) {
            return StorageError.ResponseTooLarge;
        }
        try resp_buf.appendSlice(allocator, chunk[0..n]);
    }

    const raw = resp_buf.items;
    const sep = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return StorageError.HttpError;
    const head = raw[0..sep];
    const resp_body = try allocator.dupe(u8, raw[sep + 4 ..]);

    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse head.len;
    const status_line = head[0..line_end];
    const sp1 = std.mem.indexOfScalar(u8, status_line, ' ') orelse return StorageError.HttpError;
    const after_sp1 = status_line[sp1 + 1 ..];
    const sp2 = std.mem.indexOfScalar(u8, after_sp1, ' ') orelse after_sp1.len;
    const status = std.fmt.parseInt(u16, after_sp1[0..sp2], 10) catch return StorageError.HttpError;

    var out: S3Response = .{
        .status = status,
        .etag = undefined,
        .etag_len = 0,
        .body = resp_body,
    };

    var hpos: usize = if (line_end < head.len) line_end + 2 else head.len;
    while (hpos < head.len) {
        const next_rel = std.mem.indexOf(u8, head[hpos..], "\r\n");
        const line = if (next_rel) |rel| head[hpos .. hpos + rel] else head[hpos..];
        hpos += if (next_rel) |rel| rel + 2 else head.len - hpos;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "etag")) {
            const len = @min(value.len, MAX_ETAG_LEN);
            @memcpy(out.etag[0..len], value[0..len]);
            out.etag_len = @intCast(len);
        }
    }

    return out;
}

pub fn signSigV4(
    out: []u8,
    method: []const u8,
    canonical_uri: []const u8,
    host_hdr: []const u8,
    amz_date: []const u8,
    payload_hash_hex: []const u8,
    region: []const u8,
    access_key: []const u8,
    secret_key: []const u8,
) ![]const u8 {
    assert(amz_date.len >= 8);
    const date_stamp = amz_date[0..8];

    var canon_buf: [1024]u8 = undefined;
    const canon_req = try std.fmt.bufPrint(
        &canon_buf,
        "{s}\n{s}\n\nhost:{s}\nx-amz-content-sha256:{s}\nx-amz-date:{s}\n\nhost;x-amz-content-sha256;x-amz-date\n{s}",
        .{ method, canonical_uri, host_hdr, payload_hash_hex, amz_date, payload_hash_hex },
    );

    var canon_hash_hex: [64]u8 = undefined;
    sha256Hex(canon_req, &canon_hash_hex);

    var sts_buf: [512]u8 = undefined;
    const string_to_sign = try std.fmt.bufPrint(
        &sts_buf,
        "AWS4-HMAC-SHA256\n{s}\n{s}/{s}/s3/aws4_request\n{s}",
        .{ amz_date, date_stamp, region, &canon_hash_hex },
    );

    var k_secret_buf: [128]u8 = undefined;
    const k_secret = try std.fmt.bufPrint(&k_secret_buf, "AWS4{s}", .{secret_key});

    var k_date: [32]u8 = undefined;
    HmacSha256.create(&k_date, date_stamp, k_secret);

    var k_region: [32]u8 = undefined;
    HmacSha256.create(&k_region, region, &k_date);

    var k_service: [32]u8 = undefined;
    HmacSha256.create(&k_service, "s3", &k_region);

    var k_signing: [32]u8 = undefined;
    HmacSha256.create(&k_signing, "aws4_request", &k_service);

    var sig_bytes: [32]u8 = undefined;
    HmacSha256.create(&sig_bytes, string_to_sign, &k_signing);

    var sig_hex: [64]u8 = undefined;
    hexLower(&sig_bytes, &sig_hex);

    return std.fmt.bufPrint(
        out,
        "AWS4-HMAC-SHA256 Credential={s}/{s}/{s}/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature={s}",
        .{ access_key, date_stamp, region, &sig_hex },
    );
}

fn sha256Hex(data: []const u8, out_hex: *[64]u8) void {
    var digest: [32]u8 = undefined;
    Sha256.hash(data, &digest, .{});
    hexLower(&digest, out_hex);
}

fn hexLower(bytes: []const u8, out_hex: []u8) void {
    const alphabet = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out_hex[i * 2] = alphabet[b >> 4];
        out_hex[i * 2 + 1] = alphabet[b & 0x0f];
    }
}

fn formatAmzDate(out: *[16]u8) void {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    const secs: u64 = @intCast(@max(0, ts.sec));
    const epoch_secs = std.time.epoch.EpochSeconds{ .secs = secs };
    const day_secs = epoch_secs.getDaySeconds();
    const epoch_day = epoch_secs.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    _ = std.fmt.bufPrint(
        out,
        "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z",
        .{
            year_day.year,
            month_day.month.numeric(),
            month_day.day_index + 1,
            day_secs.getHoursIntoDay(),
            day_secs.getMinutesIntoHour(),
            day_secs.getSecondsIntoMinute(),
        },
    ) catch unreachable;
}

pub fn parseLeaseJsonEpoch(json: []const u8) u64 {
    const key = "\"epoch\":";
    const idx = std.mem.indexOf(u8, json, key) orelse return 0;
    var pos = idx + key.len;
    while (pos < json.len and (json[pos] == ' ' or json[pos] == '\t')) : (pos += 1) {}
    const start = pos;
    while (pos < json.len and json[pos] >= '0' and json[pos] <= '9') : (pos += 1) {}
    if (pos == start) return 0;
    return std.fmt.parseInt(u64, json[start..pos], 10) catch 0;
}

test "parseEndpoint and parseLeaseJsonEpoch" {
    const ep = try parseEndpoint("http://127.0.0.1:9000");
    try std.testing.expectEqualStrings("127.0.0.1", ep.host);
    try std.testing.expectEqual(@as(u16, 9000), ep.port);

    try std.testing.expectEqual(@as(u64, 42), parseLeaseJsonEpoch("{\"epoch\": 42, \"state\": \"active\"}"));
}

test "signSigV4 deterministic output" {
    var empty_hash: [64]u8 = undefined;
    sha256Hex("", &empty_hash);
    var out: [512]u8 = undefined;
    const auth = try signSigV4(
        &out,
        "GET",
        "/eggs-bucket/test",
        "127.0.0.1:9000",
        "20261216T000000Z",
        &empty_hash,
        "us-east-1",
        "testkey",
        "testsecret",
    );
    try std.testing.expect(std.mem.startsWith(u8, auth, "AWS4-HMAC-SHA256 Credential=testkey/20261216/us-east-1/s3/aws4_request"));
    try std.testing.expect(std.mem.indexOf(u8, auth, "Signature=") != null);
}
