//! S3/R2-compatible HTTP/1.1 & HTTPS (TLS 1.2/1.3) client with AWS SigV4 signing,
//! conditional CAS leasing (`If-None-Match` / `If-Match`), peer owner discovery,
//! and SQLite snapshot pull/push.

const std = @import("std");
const assert = std.debug.assert;
const config = @import("../core/config.zig");
const wal = @import("wal.zig");
const migration = @import("../net/migration.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const TlsClient = std.crypto.tls.Client;

pub const MAX_ETAG_LEN: usize = 128;

pub const Endpoint = struct {
    host: []const u8,
    port: u16,
    use_tls: bool,
};

pub const LeaseRenewResult = enum {
    ok,
    lost_lease,
    transient_error,
};

pub const RemoteLease = struct {
    epoch: u64,
    expires_ms: i64 = 0,
    etag: [MAX_ETAG_LEN]u8,
    etag_len: u8,

    pub fn etagSlice(self: *const RemoteLease) []const u8 {
        return self.etag[0..self.etag_len];
    }
};

pub const PeerOwner = struct {
    host: [128]u8,
    host_len: u8,
    port: u16,
    region: [32]u8 = @splat(0),
    region_len: u8 = 0,

    pub fn hostSlice(self: *const PeerOwner) []const u8 {
        return self.host[0..self.host_len];
    }

    pub fn regionSlice(self: *const PeerOwner) []const u8 {
        return self.region[0..self.region_len];
    }
};

pub const RemoteLeaseResult = union(enum) {
    acquired: RemoteLease,
    owned_by_peer: PeerOwner,
};

pub const PullResult = struct {
    pulled: bool = false,
    base_epoch: u64 = 0,
    wal_seq: u32 = 0,
    wal_bytes: usize = 0,
};

pub const RemoteAlarmKey = struct {
    app: [config.MAX_APP_NAME_LEN]u8 = @splat(0),
    app_len: u8 = 0,
    id: [config.MAX_EGG_ID_LEN]u8 = @splat(0),
    id_len: u8 = 0,

    pub fn appSlice(self: *const RemoteAlarmKey) []const u8 {
        return self.app[0..self.app_len];
    }

    pub fn idSlice(self: *const RemoteAlarmKey) []const u8 {
        return self.id[0..self.id_len];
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
    var use_tls = false;
    var rest: []const u8 = undefined;
    if (std.mem.startsWith(u8, url, "https://")) {
        use_tls = true;
        rest = url["https://".len..];
    } else if (std.mem.startsWith(u8, url, "http://")) {
        use_tls = false;
        rest = url["http://".len..];
    } else {
        return StorageError.InvalidEndpoint;
    }

    const slash = std.mem.indexOfScalar(u8, rest, '/');
    const host_port = if (slash) |s| rest[0..s] else rest;
    if (host_port.len == 0) return StorageError.InvalidEndpoint;

    if (std.mem.lastIndexOfScalar(u8, host_port, ':')) |colon| {
        const host = host_port[0..colon];
        const port = std.fmt.parseInt(u16, host_port[colon + 1 ..], 10) catch
            return StorageError.InvalidEndpoint;
        if (host.len == 0 or port == 0) return StorageError.InvalidEndpoint;
        return .{ .host = host, .port = port, .use_tls = use_tls };
    }
    return .{ .host = host_port, .port = if (use_tls) 443 else 80, .use_tls = use_tls };
}

pub fn acquireRemoteLease(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    app_name: []const u8,
    egg_id: []const u8,
    owner_pid: i32,
    now_ms: i64,
    wall_now_ms: i64,
) !RemoteLeaseResult {
    var key_buf: [256]u8 = undefined;
    const obj_path = try std.fmt.bufPrint(&key_buf, "/{s}/eggs/{s}/{s}/lease.json", .{ cfg.s3_bucket.?, app_name, egg_id });

    const get_res = try doS3Request(io, allocator, cfg, "GET", obj_path, "", null, null);
    defer allocator.free(get_res.body);

    var prev_epoch: u64 = 0;
    var prev_etag_buf: [MAX_ETAG_LEN]u8 = undefined;
    var prev_etag: ?[]const u8 = null;

    if (get_res.status == 200) {
        if (checkPeerOwner(get_res.body, cfg.node_id, wall_now_ms)) |peer| {
            return .{ .owned_by_peer = peer };
        }
        prev_epoch = parseLeaseJsonEpoch(get_res.body);
        if (get_res.etag_len > 0) {
            @memcpy(prev_etag_buf[0..get_res.etag_len], get_res.etag[0..get_res.etag_len]);
            prev_etag = prev_etag_buf[0..get_res.etag_len];
        }
    } else if (get_res.status != 404) {
        return StorageError.HttpError;
    }

    const next_epoch = prev_epoch + 1;
    var payload_buf: [384]u8 = undefined;
    const payload = try formatLeasePayload(&payload_buf, cfg, next_epoch, owner_pid, now_ms, wall_now_ms);
    const if_none_match: ?[]const u8 = if (prev_etag == null) "*" else null;
    const put_res = try doS3Request(io, allocator, cfg, "PUT", obj_path, payload, prev_etag, if_none_match);
    defer allocator.free(put_res.body);

    if (put_res.status == 412 or put_res.status == 409) {
        if (resolveLeaseConflict(io, allocator, cfg, obj_path, wall_now_ms)) |peer| {
            return .{ .owned_by_peer = peer };
        }
        return StorageError.LeaseConflict;
    }
    if (put_res.status < 200 or put_res.status >= 300) return StorageError.HttpError;

    var out: RemoteLease = .{
        .epoch = next_epoch,
        .expires_ms = wall_now_ms +| config.LEASE_TTL_MS,
        .etag = undefined,
        .etag_len = put_res.etag_len,
    };
    if (put_res.etag_len > 0) @memcpy(out.etag[0..put_res.etag_len], put_res.etag[0..put_res.etag_len]);
    return .{ .acquired = out };
}

fn formatLeasePayload(
    out: []u8,
    cfg: config.Config,
    epoch: u64,
    owner_pid: i32,
    now_ms: i64,
    wall_now_ms: i64,
) ![]const u8 {
    var adv_buf: [128]u8 = undefined;
    const adv_addr = cfg.formatAdvertiseAddr(&adv_buf);
    const expires_ms = wall_now_ms +| config.LEASE_TTL_MS;
    return std.fmt.bufPrint(
        out,
        "{{\"epoch\":{d},\"node\":\"{s}\",\"region\":\"{s}\",\"addr\":\"{s}\",\"pid\":{d},\"acquired_ms\":{d},\"expires_ms\":{d},\"state\":\"active\"}}",
        .{ epoch, cfg.node_id, cfg.region, adv_addr, owner_pid, now_ms, expires_ms },
    );
}

fn resolveLeaseConflict(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    obj_path: []const u8,
    wall_now_ms: i64,
) ?PeerOwner {
    const reget = doS3Request(io, allocator, cfg, "GET", obj_path, "", null, null) catch return null;
    defer allocator.free(reget.body);
    if (reget.status == 200) {
        return checkPeerOwner(reget.body, cfg.node_id, wall_now_ms);
    }
    return null;
}

pub fn renewRemoteLease(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    app_name: []const u8,
    egg_id: []const u8,
    owner_pid: i32,
    epoch: u64,
    etag_buf: *[MAX_ETAG_LEN]u8,
    etag_len: *u8,
    now_ms: i64,
    wall_now_ms: i64,
) LeaseRenewResult {
    var key_buf: [256]u8 = undefined;
    const obj_path = std.fmt.bufPrint(&key_buf, "/{s}/eggs/{s}/{s}/lease.json", .{ cfg.s3_bucket.?, app_name, egg_id }) catch return .transient_error;
    var payload_buf: [384]u8 = undefined;
    const payload = formatLeasePayload(&payload_buf, cfg, epoch, owner_pid, now_ms, wall_now_ms) catch return .transient_error;
    const if_match: ?[]const u8 = if (etag_len.* > 0) etag_buf[0..etag_len.*] else null;
    const res = doS3Request(io, allocator, cfg, "PUT", obj_path, payload, if_match, null) catch return .transient_error;
    defer allocator.free(res.body);
    if (res.status == 412 or res.status == 409) return .lost_lease;
    if (res.status >= 200 and res.status < 300) {
        if (res.etag_len > 0) {
            @memcpy(etag_buf[0..res.etag_len], res.etag[0..res.etag_len]);
            etag_len.* = res.etag_len;
        }
        return .ok;
    }
    return .transient_error;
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

    var adv_buf: [128]u8 = undefined;
    const adv_addr = cfg.formatAdvertiseAddr(&adv_buf);

    var payload_buf: [384]u8 = undefined;
    const payload = std.fmt.bufPrint(
        &payload_buf,
        "{{\"epoch\":{d},\"node\":\"{s}\",\"addr\":\"{s}\",\"pid\":0,\"released_ms\":{d},\"state\":\"hibernated\"}}",
        .{ epoch, cfg.node_id, adv_addr, now_ms },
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
) !PullResult {
    var key_buf: [256]u8 = undefined;
    const obj_path = try std.fmt.bufPrint(
        &key_buf,
        "/{s}/eggs/{s}/{s}/egg.db",
        .{ cfg.s3_bucket.?, app_name, egg_id },
    );

    const res = try doS3Request(io, allocator, cfg, "GET", obj_path, "", null, null);
    defer allocator.free(res.body);

    if (res.status == 404) return .{};
    if (res.status < 200 or res.status >= 300) return StorageError.HttpError;
    if (res.body.len < 100 or !std.mem.eql(u8, res.body[0..16], "SQLite format 3\x00")) {
        return StorageError.HttpError;
    }

    wal.removeLocalWalFiles(io, local_db_path);

    var tmp_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{local_db_path});

    {
        const f = try std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, res.body);
    }
    try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), local_db_path, io);
    const tail = pullWalTail(io, allocator, cfg, app_name, egg_id, local_db_path);
    return .{
        .pulled = true,
        .base_epoch = tail.base_epoch,
        .wal_seq = tail.wal_seq,
        .wal_bytes = tail.wal_bytes,
    };
}

pub fn formatWalSegmentPath(
    out: []u8,
    bucket: []const u8,
    app_name: []const u8,
    egg_id: []const u8,
    base_epoch: u64,
    seq: u32,
) error{NoSpaceLeft}![]const u8 {
    assert(base_epoch > 0);
    assert(seq > 0);
    return std.fmt.bufPrint(out, "/{s}/eggs/{s}/{s}/wal/{d}/{d}.wal", .{ bucket, app_name, egg_id, base_epoch, seq });
}

pub fn pushWalSegment(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    app_name: []const u8,
    egg_id: []const u8,
    base_epoch: u64,
    seq: u32,
    seg_bytes: []const u8,
) !void {
    assert(base_epoch > 0);
    assert(seq > 0);
    var key_buf: [256]u8 = undefined;
    const obj_path = try formatWalSegmentPath(&key_buf, cfg.s3_bucket.?, app_name, egg_id, base_epoch, seq);
    const res = try doS3Request(io, allocator, cfg, "PUT", obj_path, seg_bytes, null, "*");
    defer allocator.free(res.body);
    if (res.status == 412 or res.status == 409) return StorageError.LeaseConflict;
    if (res.status < 200 or res.status >= 300) return StorageError.HttpError;
}

pub fn pushManifest(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    app_name: []const u8,
    egg_id: []const u8,
    manifest: wal.WalManifest,
) !void {
    var key_buf: [256]u8 = undefined;
    const obj_path = try std.fmt.bufPrint(&key_buf, "/{s}/eggs/{s}/{s}/manifest.json", .{ cfg.s3_bucket.?, app_name, egg_id });
    var mbuf: [128]u8 = undefined;
    const body = try wal.formatManifest(&mbuf, manifest);
    const res = try doS3Request(io, allocator, cfg, "PUT", obj_path, body, null, null);
    defer allocator.free(res.body);
    if (res.status < 200 or res.status >= 300) return StorageError.HttpError;
}

const WalTailResult = struct {
    base_epoch: u64 = 0,
    wal_seq: u32 = 0,
    wal_bytes: usize = 0,
};

fn pullWalTail(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    app_name: []const u8,
    egg_id: []const u8,
    local_db_path: []const u8,
) WalTailResult {
    var key_buf: [256]u8 = undefined;
    const mpath = std.fmt.bufPrint(&key_buf, "/{s}/eggs/{s}/{s}/manifest.json", .{ cfg.s3_bucket.?, app_name, egg_id }) catch return .{};
    const mres = doS3Request(io, allocator, cfg, "GET", mpath, "", null, null) catch return .{};
    defer allocator.free(mres.body);
    if (mres.status != 200) return .{};

    const m = wal.parseManifest(mres.body) catch return .{};
    if (m.base_epoch == 0 or m.wal_seq == 0) return .{ .base_epoch = m.base_epoch };

    const max_seq = @min(m.wal_seq, 1024);
    var seq: u32 = 1;
    while (seq <= max_seq) : (seq += 1) {
        const wpath = formatWalSegmentPath(&key_buf, cfg.s3_bucket.?, app_name, egg_id, m.base_epoch, seq) catch {
            wal.removeLocalWalFiles(io, local_db_path);
            return .{ .base_epoch = m.base_epoch };
        };
        const wres = doS3Request(io, allocator, cfg, "GET", wpath, "", null, null) catch {
            wal.removeLocalWalFiles(io, local_db_path);
            return .{ .base_epoch = m.base_epoch };
        };
        defer allocator.free(wres.body);
        if (wres.status != 200 or wres.body.len == 0) {
            wal.removeLocalWalFiles(io, local_db_path);
            return .{ .base_epoch = m.base_epoch };
        }
        wal.writeWalSegment(io, local_db_path, wres.body, seq == 1) catch {
            wal.removeLocalWalFiles(io, local_db_path);
            return .{ .base_epoch = m.base_epoch };
        };
    }
    const valid_bytes = wal.validateLocalWal(io, allocator, local_db_path) orelse {
        wal.removeLocalWalFiles(io, local_db_path);
        return .{ .base_epoch = m.base_epoch };
    };
    return .{
        .base_epoch = m.base_epoch,
        .wal_seq = max_seq,
        .wal_bytes = valid_bytes,
    };
}

pub fn pushSnapshot(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    app_name: []const u8,
    egg_id: []const u8,
    local_db_path: []const u8,
    snapshot_epoch: u64,
) !void {
    const f = std.Io.Dir.cwd().openFile(io, local_db_path, .{}) catch return;
    defer f.close(io);

    const stat = try f.stat(io);
    if (stat.size > config.MAX_SNAPSHOT_BYTES) return StorageError.SnapshotTooLarge;

    const bytes = try allocator.alloc(u8, @intCast(stat.size));
    defer allocator.free(bytes);

    var rbuf: [4096]u8 = undefined;
    var r = f.reader(io, &rbuf);
    var total: usize = 0;
    while (total < bytes.len) {
        const n = try r.interface.readSliceShort(bytes[total..]);
        if (n == 0) return StorageError.HttpError;
        total += n;
    }

    var key_buf: [256]u8 = undefined;
    const obj_path = try std.fmt.bufPrint(
        &key_buf,
        "/{s}/eggs/{s}/{s}/egg.db",
        .{ cfg.s3_bucket.?, app_name, egg_id },
    );

    const res = try doS3Request(io, allocator, cfg, "PUT", obj_path, bytes[0..total], null, null);
    defer allocator.free(res.body);
    if (res.status < 200 or res.status >= 300) return StorageError.HttpError;

    // Reset manifest so subsequent pulls cannot replay WAL segments from an older epoch.
    if (snapshot_epoch > 0) {
        pushManifest(io, allocator, cfg, app_name, egg_id, .{
            .base_epoch = snapshot_epoch,
            .wal_seq = 0,
            .frame_count = 0,
            .page_size = 0,
        }) catch {};
    }
}

const S3Response = struct {
    status: u16,
    etag: [MAX_ETAG_LEN]u8,
    etag_len: u8,
    body: []u8,
};

fn buildS3RequestHead(
    out: []u8,
    cfg: config.Config,
    ep: Endpoint,
    method: []const u8,
    path: []const u8,
    body: []const u8,
    if_match: ?[]const u8,
    if_none_match: ?[]const u8,
) !usize {
    var payload_hash_hex: [64]u8 = undefined;
    sha256Hex(body, &payload_hash_hex);
    var amz_date: [16]u8 = undefined;
    formatAmzDate(&amz_date);

    var host_hdr_buf: [128]u8 = undefined;
    const host_hdr = if ((ep.use_tls and ep.port == 443) or (!ep.use_tls and ep.port == 80))
        try std.fmt.bufPrint(&host_hdr_buf, "{s}", .{ep.host})
    else
        try std.fmt.bufPrint(&host_hdr_buf, "{s}:{d}", .{ ep.host, ep.port });

    var auth_buf: [512]u8 = undefined;
    var auth_hdr: ?[]const u8 = null;
    if (cfg.s3_access_key) |ak| {
        if (cfg.s3_secret_key) |sk| {
            auth_hdr = try signSigV4(&auth_buf, method, path, host_hdr, &amz_date, &payload_hash_hex, cfg.s3_region, ak, sk);
        }
    }

    var pos: usize = 0;
    const l1 = try std.fmt.bufPrint(
        out[pos..],
        "{s} {s} HTTP/1.1\r\nHost: {s}\r\nContent-Length: {d}\r\nx-amz-date: {s}\r\nx-amz-content-sha256: {s}\r\nConnection: close\r\n",
        .{ method, path, host_hdr, body.len, &amz_date, &payload_hash_hex },
    );
    pos += l1.len;
    if (if_match) |em| pos += (try std.fmt.bufPrint(out[pos..], "If-Match: {s}\r\n", .{em})).len;
    if (if_none_match) |enm| pos += (try std.fmt.bufPrint(out[pos..], "If-None-Match: {s}\r\n", .{enm})).len;
    if (auth_hdr) |ah| pos += (try std.fmt.bufPrint(out[pos..], "Authorization: {s}\r\n", .{ah})).len;
    @memcpy(out[pos .. pos + 2], "\r\n");
    return pos + 2;
}

fn readS3Tls(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    ep: Endpoint,
    stream: std.Io.net.Stream,
    req_head: []const u8,
    body: []const u8,
    resp_buf: *std.ArrayList(u8),
) !void {
    const tls_in_buf = try allocator.alloc(u8, TlsClient.min_buffer_len);
    defer allocator.free(tls_in_buf);
    const tls_out_buf = try allocator.alloc(u8, TlsClient.min_buffer_len);
    defer allocator.free(tls_out_buf);
    const tls_rbuf = try allocator.alloc(u8, TlsClient.min_buffer_len);
    defer allocator.free(tls_rbuf);
    const tls_wbuf = try allocator.alloc(u8, TlsClient.min_buffer_len);
    defer allocator.free(tls_wbuf);

    var tcp_r = stream.reader(io, tls_in_buf);
    var tcp_w = stream.writer(io, tls_out_buf);
    var ca_bundle: std.crypto.Certificate.Bundle = .empty;
    defer ca_bundle.deinit(allocator);
    var ca_lock: std.Io.RwLock = .init;
    const now_ts = std.Io.Clock.real.now(io);
    if (!cfg.s3_insecure_tls) try ca_bundle.rescan(allocator, io, now_ts);

    var entropy: [TlsClient.Options.entropy_len]u8 = undefined;
    io.random(&entropy);
    var tls_client = try TlsClient.init(&tcp_r.interface, &tcp_w.interface, .{
        .host = if (cfg.s3_insecure_tls) .no_verification else .{ .explicit = ep.host },
        .ca = if (cfg.s3_insecure_tls) .no_verification else .{ .bundle = .{ .gpa = allocator, .io = io, .lock = &ca_lock, .bundle = &ca_bundle } },
        .read_buffer = tls_rbuf,
        .write_buffer = tls_wbuf,
        .entropy = &entropy,
        .realtime_now = now_ts,
        .allow_truncation_attacks = false,
    });

    try tls_client.writer.writeAll(req_head);
    if (body.len > 0) try tls_client.writer.writeAll(body);
    try tls_client.writer.flush();
    try tcp_w.interface.flush();

    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = try tls_client.reader.readSliceShort(&chunk);
        if (n == 0) break;
        if (resp_buf.items.len + n > config.MAX_SNAPSHOT_BYTES + 8192) return StorageError.ResponseTooLarge;
        try resp_buf.appendSlice(allocator, chunk[0..n]);
    }
}

fn parseS3Response(allocator: std.mem.Allocator, raw: []const u8) !S3Response {
    const sep = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return StorageError.HttpError;
    const head = raw[0..sep];
    const raw_body = raw[sep + 4 ..];

    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse head.len;
    const status_line = head[0..line_end];
    const sp1 = std.mem.indexOfScalar(u8, status_line, ' ') orelse return StorageError.HttpError;
    const after_sp1 = status_line[sp1 + 1 ..];
    const sp2 = std.mem.indexOfScalar(u8, after_sp1, ' ') orelse after_sp1.len;
    const status = std.fmt.parseInt(u16, after_sp1[0..sp2], 10) catch return StorageError.HttpError;

    var out: S3Response = .{ .status = status, .etag = undefined, .etag_len = 0, .body = &.{} };
    var expected_cl: ?usize = null;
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
        } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            expected_cl = std.fmt.parseInt(usize, value, 10) catch return StorageError.HttpError;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            return StorageError.HttpError;
        }
    }
    if (expected_cl) |cl| {
        if (raw_body.len != cl) return StorageError.HttpError;
    }
    out.body = try allocator.dupe(u8, raw_body);
    return out;
}

pub fn setSocketTimeouts(fd: std.posix.socket_t, sec: u32) void {
    const tv: std.c.timeval = .{ .sec = @intCast(sec), .usec = 0 };
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch {};
}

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
    setSocketTimeouts(stream.socket.handle, config.S3_IO_TIMEOUT_SEC);

    var req_head_buf: [2048]u8 = undefined;
    const head_len = try buildS3RequestHead(&req_head_buf, cfg, ep, method, path, body, if_match, if_none_match);

    var resp_buf: std.ArrayList(u8) = .empty;
    defer resp_buf.deinit(allocator);

    if (ep.use_tls) {
        try readS3Tls(io, allocator, cfg, ep, stream, req_head_buf[0..head_len], body, &resp_buf);
    } else {
        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        try w.interface.writeAll(req_head_buf[0..head_len]);
        if (body.len > 0) try w.interface.writeAll(body);
        try w.interface.flush();

        var rbuf: [4096]u8 = undefined;
        var r = stream.reader(io, &rbuf);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = try r.interface.readSliceShort(&chunk);
            if (n == 0) break;
            if (resp_buf.items.len + n > config.MAX_SNAPSHOT_BYTES + 8192) return StorageError.ResponseTooLarge;
            try resp_buf.appendSlice(allocator, chunk[0..n]);
        }
    }

    return parseS3Response(allocator, resp_buf.items);
}

pub fn checkPeerOwner(json: []const u8, self_node_id: []const u8, wall_now_ms: i64) ?PeerOwner {
    const state = parseLeaseJsonStr(json, "state") orelse return null;
    if (!std.mem.eql(u8, state, "active")) return null;
    const expires_ms = parseLeaseJsonInt(json, "expires_ms");
    if (expires_ms > 0 and wall_now_ms >= expires_ms) return null;
    const node = parseLeaseJsonStr(json, "node") orelse return null;
    if (std.mem.eql(u8, node, self_node_id)) return null;
    const addr = parseLeaseJsonStr(json, "addr") orelse return null;
    var peer = parseHostPort(addr) orelse return null;
    if (parseLeaseJsonStr(json, "region")) |reg| {
        const rlen = @min(reg.len, peer.region.len);
        @memcpy(peer.region[0..rlen], reg[0..rlen]);
        peer.region_len = @intCast(rlen);
    }
    return peer;
}

pub fn pushRemoteAlarm(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    app_name: []const u8,
    egg_id: []const u8,
    fire_at_ms: i64,
) !void {
    var key_buf: [256]u8 = undefined;
    const obj_path = try std.fmt.bufPrint(&key_buf, "/{s}/eggs/{s}/{s}/alarm.json", .{ cfg.s3_bucket.?, app_name, egg_id });
    var body_buf: [256]u8 = undefined;
    const body = try migration.formatAlarmJson(&body_buf, app_name, egg_id, fire_at_ms, cfg.region);
    const res = try doS3Request(io, allocator, cfg, "PUT", obj_path, body, null, null);
    defer allocator.free(res.body);
    if (res.status < 200 or res.status >= 300) return StorageError.HttpError;
}

pub fn pullRemoteAlarm(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    app_name: []const u8,
    egg_id: []const u8,
) ?i64 {
    var key_buf: [256]u8 = undefined;
    const obj_path = std.fmt.bufPrint(&key_buf, "/{s}/eggs/{s}/{s}/alarm.json", .{ cfg.s3_bucket.?, app_name, egg_id }) catch return null;
    const res = doS3Request(io, allocator, cfg, "GET", obj_path, "", null, null) catch return null;
    defer allocator.free(res.body);
    if (res.status != 200) return null;
    const parsed = migration.parseAlarmJson(res.body) orelse return null;
    return parsed.fire_at_ms;
}

pub fn lookupPeerOwner(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    app_name: []const u8,
    egg_id: []const u8,
    wall_now_ms: i64,
) ?PeerOwner {
    var key_buf: [256]u8 = undefined;
    const obj_path = std.fmt.bufPrint(&key_buf, "/{s}/eggs/{s}/{s}/lease.json", .{ cfg.s3_bucket.?, app_name, egg_id }) catch return null;
    const res = doS3Request(io, allocator, cfg, "GET", obj_path, "", null, null) catch return null;
    defer allocator.free(res.body);
    if (res.status != 200) return null;
    return checkPeerOwner(res.body, cfg.node_id, wall_now_ms);
}

pub fn parseListAlarmKeys(xml: []const u8, out: []RemoteAlarmKey) usize {
    const open_tag = "<Key>";
    const close_tag = "</Key>";
    const prefix = "eggs/";
    const suffix = "/alarm.json";
    const max_iters: usize = 1024;

    var count: usize = 0;
    var pos: usize = 0;
    var iters: usize = 0;
    while (count < out.len and pos < xml.len and iters < max_iters) : (iters += 1) {
        const open_rel = std.mem.indexOf(u8, xml[pos..], open_tag) orelse break;
        const k_start = pos + open_rel + open_tag.len;
        const close_rel = std.mem.indexOf(u8, xml[k_start..], close_tag) orelse break;
        const key = xml[k_start .. k_start + close_rel];
        pos = k_start + close_rel + close_tag.len;

        if (!std.mem.startsWith(u8, key, prefix) or !std.mem.endsWith(u8, key, suffix)) continue;
        if (key.len <= prefix.len + suffix.len) continue;
        const mid = key[prefix.len .. key.len - suffix.len];
        const slash = std.mem.indexOfScalar(u8, mid, '/') orelse continue;
        const app = mid[0..slash];
        const id = mid[slash + 1 ..];
        if (!config.isValidName(app, config.MAX_APP_NAME_LEN)) continue;
        if (!config.isValidName(id, config.MAX_EGG_ID_LEN)) continue;

        var entry: RemoteAlarmKey = .{
            .app_len = @intCast(app.len),
            .id_len = @intCast(id.len),
        };
        @memcpy(entry.app[0..app.len], app);
        @memcpy(entry.id[0..id.len], id);
        out[count] = entry;
        count += 1;
    }
    return count;
}

pub fn listRemoteAlarmKeys(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    out: []RemoteAlarmKey,
) usize {
    if (out.len == 0) return 0;
    var path_buf: [256]u8 = undefined;
    const obj_path = std.fmt.bufPrint(&path_buf, "/{s}?list-type=2&prefix=eggs%2F", .{cfg.s3_bucket.?}) catch return 0;
    const res = doS3Request(io, allocator, cfg, "GET", obj_path, "", null, null) catch return 0;
    defer allocator.free(res.body);
    if (res.status != 200) return 0;
    return parseListAlarmKeys(res.body, out);
}

pub fn deleteRemoteAlarm(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    app_name: []const u8,
    egg_id: []const u8,
) void {
    var key_buf: [256]u8 = undefined;
    const obj_path = std.fmt.bufPrint(&key_buf, "/{s}/eggs/{s}/{s}/alarm.json", .{ cfg.s3_bucket.?, app_name, egg_id }) catch return;
    const res = doS3Request(io, allocator, cfg, "DELETE", obj_path, "", null, null) catch return;
    allocator.free(res.body);
}

fn parseLeaseJsonInt(json: []const u8, field: []const u8) i64 {
    var key_buf: [64]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "\"{s}\":", .{field}) catch return 0;
    const idx = std.mem.indexOf(u8, json, key) orelse return 0;
    var pos = idx + key.len;
    while (pos < json.len and (json[pos] == ' ' or json[pos] == '\t')) : (pos += 1) {}
    const start = pos;
    while (pos < json.len and json[pos] >= '0' and json[pos] <= '9') : (pos += 1) {}
    if (pos == start) return 0;
    return std.fmt.parseInt(i64, json[start..pos], 10) catch 0;
}

pub fn parseHostPort(addr: []const u8) ?PeerOwner {
    const colon = std.mem.lastIndexOfScalar(u8, addr, ':') orelse return null;
    const host = addr[0..colon];
    const port = std.fmt.parseInt(u16, addr[colon + 1 ..], 10) catch return null;
    if (host.len == 0 or host.len > 128 or port == 0) return null;
    var out: PeerOwner = .{
        .host = undefined,
        .host_len = @intCast(host.len),
        .port = port,
    };
    @memcpy(out.host[0..host.len], host);
    return out;
}

pub fn parseLeaseJsonStr(json: []const u8, field: []const u8) ?[]const u8 {
    var key_buf: [64]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "\"{s}\":\"", .{field}) catch return null;
    const idx = std.mem.indexOf(u8, json, key) orelse return null;
    const start = idx + key.len;
    const end_rel = std.mem.indexOfScalar(u8, json[start..], '"') orelse return null;
    return json[start .. start + end_rel];
}

pub fn signSigV4(
    out: []u8,
    method: []const u8,
    request_path: []const u8,
    host_hdr: []const u8,
    amz_date: []const u8,
    payload_hash_hex: []const u8,
    region: []const u8,
    access_key: []const u8,
    secret_key: []const u8,
) ![]const u8 {
    assert(amz_date.len >= 8);
    const date_stamp = amz_date[0..8];

    const qmark = std.mem.indexOfScalar(u8, request_path, '?');
    const canonical_uri = if (qmark) |q| request_path[0..q] else request_path;
    const canonical_query = if (qmark) |q| request_path[q + 1 ..] else "";

    var canon_buf: [1024]u8 = undefined;
    const canon_req = try std.fmt.bufPrint(
        &canon_buf,
        "{s}\n{s}\n{s}\nhost:{s}\nx-amz-content-sha256:{s}\nx-amz-date:{s}\n\nhost;x-amz-content-sha256;x-amz-date\n{s}",
        .{ method, canonical_uri, canonical_query, host_hdr, payload_hash_hex, amz_date, payload_hash_hex },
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

test "parseEndpoint http and https, and checkPeerOwner" {
    const ep1 = try parseEndpoint("http://127.0.0.1:9000");
    try std.testing.expect(!ep1.use_tls);
    try std.testing.expectEqual(@as(u16, 9000), ep1.port);

    const ep2 = try parseEndpoint("https://r2.example.com");
    try std.testing.expect(ep2.use_tls);
    try std.testing.expectEqualStrings("r2.example.com", ep2.host);
    try std.testing.expectEqual(@as(u16, 443), ep2.port);

    const json = "{\"epoch\":3,\"node\":\"node-1\",\"addr\":\"127.0.0.1:18787\",\"expires_ms\":5000,\"state\":\"active\"}";
    try std.testing.expectEqual(@as(?PeerOwner, null), checkPeerOwner(json, "node-1", 1000));
    const peer = checkPeerOwner(json, "node-2", 1000) orelse return error.ExpectedPeer;
    try std.testing.expectEqualStrings("127.0.0.1", peer.hostSlice());
    try std.testing.expectEqual(@as(u16, 18787), peer.port);
    try std.testing.expectEqual(@as(?PeerOwner, null), checkPeerOwner(json, "node-2", 5000));
}

test "wal epoch key formatting, list alarm xml parser, and sigv4 query signing" {
    var kbuf: [256]u8 = undefined;
    const wk = try formatWalSegmentPath(&kbuf, "bucket", "default", "alpha", 7, 3);
    try std.testing.expectEqualStrings("/bucket/eggs/default/alpha/wal/7/3.wal", wk);

    const xml =
        "<ListBucketResult>" ++
        "<Contents><Key>eggs/default/a1/egg.db</Key></Contents>" ++
        "<Contents><Key>eggs/default/a1/alarm.json</Key></Contents>" ++
        "<Contents><Key>eggs/chat/room-9/alarm.json</Key></Contents>" ++
        "<Contents><Key>eggs/bad..app/x/alarm.json</Key></Contents>" ++
        "<Contents><Key>eggs/default/a1/extra/alarm.json</Key></Contents>" ++
        "</ListBucketResult>";
    var out: [4]RemoteAlarmKey = undefined;
    const n = parseListAlarmKeys(xml, &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("default", out[0].appSlice());
    try std.testing.expectEqualStrings("a1", out[0].idSlice());
    try std.testing.expectEqualStrings("chat", out[1].appSlice());
    try std.testing.expectEqualStrings("room-9", out[1].idSlice());

    var sig_a: [512]u8 = undefined;
    var sig_b: [512]u8 = undefined;
    const hash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
    const s1 = try signSigV4(&sig_a, "GET", "/bucket?list-type=2&prefix=eggs%2F", "127.0.0.1:9000", "20261227T000000Z", hash, "us-east-1", "ak", "sk");
    const s2 = try signSigV4(&sig_b, "GET", "/bucket", "127.0.0.1:9000", "20261227T000000Z", hash, "us-east-1", "ak", "sk");
    try std.testing.expect(!std.mem.eql(u8, s1, s2));
}
