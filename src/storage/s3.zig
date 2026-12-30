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
const MAX_DNS_HOST_LEN: usize = 253;
const MAX_DNS_RESULTS: u32 = 32;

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
    current_lease_epoch: u64,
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

    const snap_epoch = pullSnapshotEpoch(io, allocator, cfg, app_name, egg_id);
    const tail = pullWalTail(io, allocator, cfg, app_name, egg_id, local_db_path, snap_epoch, current_lease_epoch);
    return .{
        .pulled = true,
        .base_epoch = tail.base_epoch,
        .wal_seq = tail.wal_seq,
        .wal_bytes = tail.wal_bytes,
    };
}

fn pullSnapshotEpoch(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    app_name: []const u8,
    egg_id: []const u8,
) u64 {
    var key_buf: [256]u8 = undefined;
    const spath = std.fmt.bufPrint(&key_buf, "/{s}/eggs/{s}/{s}/snapshot.json", .{ cfg.s3_bucket.?, app_name, egg_id }) catch return 0;
    const sres = doS3Request(io, allocator, cfg, "GET", spath, "", null, null) catch return 0;
    defer allocator.free(sres.body);
    if (sres.status != 200) return 0;
    const ep = parseLeaseJsonInt(sres.body, "epoch");
    return if (ep > 0) @intCast(ep) else 0;
}

fn pushSnapshotEpoch(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: config.Config,
    app_name: []const u8,
    egg_id: []const u8,
    snapshot_epoch: u64,
) void {
    var key_buf: [256]u8 = undefined;
    const spath = std.fmt.bufPrint(&key_buf, "/{s}/eggs/{s}/{s}/snapshot.json", .{ cfg.s3_bucket.?, app_name, egg_id }) catch return;
    var body_buf: [64]u8 = undefined;
    const body = std.fmt.bufPrint(&body_buf, "{{\"epoch\":{d}}}", .{snapshot_epoch}) catch return;
    const sres = doS3Request(io, allocator, cfg, "PUT", spath, body, null, null) catch return;
    allocator.free(sres.body);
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
    snap_epoch: u64,
    current_lease_epoch: u64,
) WalTailResult {
    var key_buf: [256]u8 = undefined;
    const mpath = std.fmt.bufPrint(&key_buf, "/{s}/eggs/{s}/{s}/manifest.json", .{ cfg.s3_bucket.?, app_name, egg_id }) catch return .{};
    const mres = doS3Request(io, allocator, cfg, "GET", mpath, "", null, null) catch return .{};
    defer allocator.free(mres.body);
    if (mres.status != 200) return .{};

    const m = wal.parseManifest(mres.body) catch return .{};
    if (m.base_epoch == 0) return .{};
    if (snap_epoch > 0 and m.base_epoch < snap_epoch) return .{ .base_epoch = snap_epoch };
    if (current_lease_epoch > 0 and m.base_epoch >= current_lease_epoch) return .{ .base_epoch = snap_epoch };
    if (m.wal_seq == 0) return .{ .base_epoch = m.base_epoch };

    const max_seq = @min(m.wal_seq, config.MAX_WAL_SEGMENTS);
    var accumulated_bytes: usize = 0;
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
        if (accumulated_bytes > config.MAX_SNAPSHOT_BYTES or wres.body.len > config.MAX_SNAPSHOT_BYTES - accumulated_bytes) {
            wal.removeLocalWalFiles(io, local_db_path);
            return .{ .base_epoch = m.base_epoch };
        }
        accumulated_bytes += wres.body.len;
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

    // Reset manifest and record snapshot epoch so subsequent pulls cannot replay older WAL segments.
    if (snapshot_epoch > 0) {
        pushSnapshotEpoch(io, allocator, cfg, app_name, egg_id, snapshot_epoch);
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
    const include_cl = body.len > 0 or std.mem.eql(u8, method, "PUT");
    const l1 = if (include_cl)
        try std.fmt.bufPrint(
            out[pos..],
            "{s} {s} HTTP/1.1\r\nHost: {s}\r\nContent-Length: {d}\r\nx-amz-date: {s}\r\nx-amz-content-sha256: {s}\r\nConnection: close\r\n",
            .{ method, path, host_hdr, body.len, &amz_date, &payload_hash_hex },
        )
    else
        try std.fmt.bufPrint(
            out[pos..],
            "{s} {s} HTTP/1.1\r\nHost: {s}\r\nx-amz-date: {s}\r\nx-amz-content-sha256: {s}\r\nConnection: close\r\n",
            .{ method, path, host_hdr, &amz_date, &payload_hash_hex },
        );
    pos += l1.len;
    if (if_match) |em| {
        if (!isValidEtag(em)) return StorageError.HttpError;
        pos += (try std.fmt.bufPrint(out[pos..], "If-Match: {s}\r\n", .{em})).len;
    }
    if (if_none_match) |enm| {
        if (!isValidEtag(enm)) return StorageError.HttpError;
        pos += (try std.fmt.bufPrint(out[pos..], "If-None-Match: {s}\r\n", .{enm})).len;
    }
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

pub fn decodeChunkedBody(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const MAX_CHUNKS: usize = 65_536;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var chunks: usize = 0;
    var pos: usize = 0;
    while (chunks < MAX_CHUNKS) : (chunks += 1) {
        assert(pos <= raw.len);
        const crlf = std.mem.indexOf(u8, raw[pos..], "\r\n") orelse return StorageError.HttpError;
        const size_line = raw[pos .. pos + crlf];
        const semi = std.mem.indexOfScalar(u8, size_line, ';');
        const size_raw = if (semi) |s| size_line[0..s] else size_line;
        const size_str = std.mem.trim(u8, size_raw, " \t");
        if (size_str.len == 0 or size_str.len > 16) return StorageError.HttpError;
        for (size_str) |c| {
            if (!std.ascii.isHex(c)) return StorageError.HttpError;
        }
        const chunk_size = std.fmt.parseInt(usize, size_str, 16) catch return StorageError.HttpError;
        pos += crlf + 2;

        if (chunk_size == 0) {
            if (pos + 2 <= raw.len and std.mem.eql(u8, raw[pos .. pos + 2], "\r\n")) {
                if (pos + 2 != raw.len) return StorageError.HttpError;
                assert(chunks < MAX_CHUNKS);
                assert(out.items.len <= config.MAX_SNAPSHOT_BYTES);
                return out.toOwnedSlice(allocator);
            }
            const trailer_end = std.mem.indexOf(u8, raw[pos..], "\r\n\r\n") orelse return StorageError.HttpError;
            if (pos + trailer_end + 4 != raw.len) return StorageError.HttpError;
            assert(chunks < MAX_CHUNKS);
            assert(out.items.len <= config.MAX_SNAPSHOT_BYTES);
            return out.toOwnedSlice(allocator);
        }

        if (chunk_size > config.MAX_SNAPSHOT_BYTES or out.items.len > config.MAX_SNAPSHOT_BYTES - chunk_size) {
            return StorageError.ResponseTooLarge;
        }
        if (raw.len - pos < chunk_size + 2) return StorageError.HttpError;
        if (!std.mem.eql(u8, raw[pos + chunk_size .. pos + chunk_size + 2], "\r\n")) {
            return StorageError.HttpError;
        }
        try out.appendSlice(allocator, raw[pos .. pos + chunk_size]);
        pos += chunk_size + 2;
    }
    return StorageError.HttpError;
}

pub fn parseS3Response(allocator: std.mem.Allocator, raw: []const u8) !S3Response {
    const MAX_S3_HEADERS: usize = 128;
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
    var is_chunked: bool = false;
    var hpos: usize = if (line_end < head.len) line_end + 2 else head.len;
    var hdr_count: usize = 0;
    while (hpos < head.len and hdr_count < MAX_S3_HEADERS) : (hdr_count += 1) {
        const next_rel = std.mem.indexOf(u8, head[hpos..], "\r\n");
        const line = if (next_rel) |rel| head[hpos .. hpos + rel] else head[hpos..];
        hpos += if (next_rel) |rel| rel + 2 else head.len - hpos;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "etag")) {
            if (isValidEtag(value)) {
                @memcpy(out.etag[0..value.len], value);
                out.etag_len = @intCast(value.len);
            }
        } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            expected_cl = std.fmt.parseInt(usize, value, 10) catch return StorageError.HttpError;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (std.ascii.eqlIgnoreCase(value, "chunked")) {
                is_chunked = true;
            } else {
                return StorageError.HttpError;
            }
        }
    }
    if (hpos < head.len) return StorageError.HttpError;
    assert(hdr_count <= MAX_S3_HEADERS);
    if (is_chunked and expected_cl != null) return StorageError.HttpError;
    if (is_chunked) {
        out.body = try decodeChunkedBody(allocator, raw_body);
    } else {
        if (expected_cl) |cl| {
            if (raw_body.len != cl) return StorageError.HttpError;
        }
        out.body = try allocator.dupe(u8, raw_body);
    }
    assert(out.etag_len <= MAX_ETAG_LEN);
    assert(out.body.len <= config.MAX_SNAPSHOT_BYTES or !is_chunked);
    return out;
}

pub fn isValidEtag(val: []const u8) bool {
    if (val.len == 0 or val.len > MAX_ETAG_LEN) return false;
    for (val) |c| {
        if (c < 0x21 or c > 0x7e) return false;
    }
    return true;
}

pub fn isForbiddenPeerIp(addr: std.Io.net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |v4| {
            const b = v4.bytes;
            if (b[0] == 0) return true;
            if (b[0] == 169 and b[1] == 254) return true;
            if (b[0] >= 224) return true;
            return false;
        },
        .ip6 => |v6| {
            const b = v6.bytes;
            const all_zero = std.mem.allEqual(u8, &b, 0);
            if (all_zero) return true;
            if (b[0] == 0xfe and (b[1] & 0xc0) == 0x80) return true;
            if (b[0] == 0xff) return true;
            const v4_mapped_prefix = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
            if (std.mem.eql(u8, b[0..12], &v4_mapped_prefix)) {
                return isForbiddenPeerIp(.{ .ip4 = .{ .bytes = b[12..16].*, .port = v6.port } });
            }
            return false;
        },
    };
}

fn isValidPeerHost(host: []const u8) bool {
    if (host.len == 0 or host.len > 128) return false;
    for (host) |c| {
        if (c <= 0x20 or c >= 0x7f) return false;
        switch (c) {
            '/', '@', '?', '#', '\\' => return false,
            else => {},
        }
    }
    return true;
}

fn setFdNonBlocking(fd: std.posix.socket_t, nonblock: bool) void {
    const cur = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
    if (cur < 0) return;
    const o_nonblock: c_int = @intCast(@as(u32, @bitCast(std.posix.O{ .NONBLOCK = true })));
    const next = if (nonblock) (cur | o_nonblock) else (cur & ~o_nonblock);
    _ = std.c.fcntl(fd, std.c.F.SETFL, next);
}

fn connectWithTimeout(addr: std.Io.net.IpAddress, timeout_sec: u32) !std.Io.net.Stream {
    const family: c_uint = switch (addr) {
        .ip4 => std.posix.AF.INET,
        .ip6 => std.posix.AF.INET6,
    };
    const fd = std.c.socket(family, std.posix.SOCK.STREAM, 0);
    if (fd < 0) return StorageError.HttpError;
    errdefer _ = std.c.close(fd);

    setFdNonBlocking(fd, true);

    var sin: std.posix.sockaddr.in = undefined;
    var sin6: std.posix.sockaddr.in6 = undefined;
    var sa_ptr: *const std.posix.sockaddr = undefined;
    var sa_len: std.posix.socklen_t = 0;

    switch (addr) {
        .ip4 => |v4| {
            sin = .{
                .family = std.posix.AF.INET,
                .port = std.mem.nativeToBig(u16, v4.port),
                .addr = @bitCast(v4.bytes),
                .zero = @splat(0),
            };
            sa_ptr = @ptrCast(&sin);
            sa_len = @sizeOf(std.posix.sockaddr.in);
        },
        .ip6 => |v6| {
            sin6 = .{
                .family = std.posix.AF.INET6,
                .port = std.mem.nativeToBig(u16, v6.port),
                .flowinfo = 0,
                .addr = v6.bytes,
                .scope_id = 0,
            };
            sa_ptr = @ptrCast(&sin6);
            sa_len = @sizeOf(std.posix.sockaddr.in6);
        },
    }

    const rc = std.c.connect(fd, sa_ptr, sa_len);
    if (rc != 0) {
        const err = std.posix.errno(rc);
        if (err != .INPROGRESS) return StorageError.HttpError;

        var pfd = [_]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.OUT,
            .revents = 0,
        }};
        const timeout_ms: i32 = @intCast(@min(@as(u64, timeout_sec) * 1000, 60_000));
        const prc = std.posix.poll(&pfd, timeout_ms) catch return StorageError.HttpError;
        if (prc <= 0) return StorageError.HttpError;

        var so_err: c_int = 0;
        var so_len: std.posix.socklen_t = @sizeOf(c_int);
        if (std.c.getsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.ERROR, @ptrCast(&so_err), &so_len) != 0) {
            return StorageError.HttpError;
        }
        if (so_err != 0) return StorageError.HttpError;
    }

    setFdNonBlocking(fd, false);
    setTcpNoDelay(fd);
    setSocketTimeouts(fd, timeout_sec);
    return .{ .socket = .{ .handle = fd, .address = addr } };
}

pub fn setSocketTimeouts(fd: std.posix.socket_t, sec: u32) void {
    const tv: std.c.timeval = .{ .sec = @intCast(sec), .usec = 0 };
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch {};
}

pub fn setTcpNoDelay(fd: std.posix.socket_t) void {
    assert(fd >= 0);
    const one: c_int = 1;
    std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&one)) catch {};
}

pub fn resolveHostPort(host: []const u8, port: u16) !std.Io.net.IpAddress {
    if (port == 0 or host.len == 0 or host.len > MAX_DNS_HOST_LEN) return error.InvalidEndpoint;
    if (std.mem.indexOfScalar(u8, host, 0) != null) return error.InvalidEndpoint;

    if (std.Io.net.IpAddress.parse(host, port)) |addr| return addr else |_| {}

    var host_z: [256]u8 = undefined;
    assert(host.len < host_z.len);
    @memcpy(host_z[0..host.len], host);
    host_z[host.len] = 0;

    var port_z: [8]u8 = undefined;
    const port_s = std.fmt.bufPrint(port_z[0..7], "{d}", .{port}) catch return error.InvalidEndpoint;
    assert(port_s.len < port_z.len);
    port_z[port_s.len] = 0;

    var hints: std.c.addrinfo = std.mem.zeroes(std.c.addrinfo);
    hints.family = @intCast(std.posix.AF.UNSPEC);
    hints.socktype = @intCast(std.posix.SOCK.STREAM);

    var res: ?*std.c.addrinfo = null;
    const rc = std.c.getaddrinfo(@ptrCast(&host_z), @ptrCast(&port_z), &hints, &res);
    if (@backingInt(rc) != 0) return error.ResolveFailed;
    defer if (res) |r| std.c.freeaddrinfo(r);

    var cur = res;
    var steps: u32 = 0;
    while (cur != null and steps < MAX_DNS_RESULTS) : (steps += 1) {
        const ai = cur.?;
        cur = ai.next;
        const sa = ai.addr orelse continue;
        if (ai.family == @as(i32, @intCast(std.posix.AF.INET))) {
            const sin: *const std.posix.sockaddr.in = @ptrCast(@alignCast(sa));
            return .{ .ip4 = .{ .bytes = @bitCast(sin.addr), .port = port } };
        }
        if (ai.family == @as(i32, @intCast(std.posix.AF.INET6))) {
            const sin6: *const std.posix.sockaddr.in6 = @ptrCast(@alignCast(sa));
            return .{ .ip6 = .{ .bytes = sin6.addr, .port = port, .interface = .none } };
        }
    }
    assert(steps <= MAX_DNS_RESULTS);
    return error.ResolveFailed;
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
    const addr = try resolveHostPort(ep.host, ep.port);
    const stream = try connectWithTimeout(addr, config.S3_IO_TIMEOUT_SEC);
    defer stream.close(io);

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
    if (!isValidPeerHost(host) or port == 0) return null;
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

test "s3 SSRF ip filter, host validation, and etag sanitization" {
    try std.testing.expect(isForbiddenPeerIp(.{ .ip4 = .{ .bytes = .{ 169, 254, 169, 254 }, .port = 80 } }));
    try std.testing.expect(isForbiddenPeerIp(.{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 80 } }));
    try std.testing.expect(isForbiddenPeerIp(.{ .ip4 = .{ .bytes = .{ 224, 0, 0, 1 }, .port = 80 } }));
    try std.testing.expect(!isForbiddenPeerIp(.{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 8787 } }));
    try std.testing.expect(!isForbiddenPeerIp(.{ .ip4 = .{ .bytes = .{ 10, 0, 0, 2 }, .port = 8787 } }));
    try std.testing.expect(isForbiddenPeerIp(.{ .ip6 = .{ .bytes = .{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, .port = 80 } }));
    try std.testing.expect(isForbiddenPeerIp(.{ .ip6 = .{ .bytes = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 169, 254, 169, 254 }, .port = 80 } }));

    try std.testing.expect(parseHostPort("10.0.0.1/evil:80") == null);
    try std.testing.expect(parseHostPort("user@10.0.0.1:80") == null);
    try std.testing.expect(parseHostPort("10.0.0.1\r\n:80") == null);

    try std.testing.expect(isValidEtag("\"abc123\""));
    try std.testing.expect(!isValidEtag("\"abc\"\r\nX-Injected: 1"));
    try std.testing.expect(!isValidEtag(""));

    var head_buf: [1024]u8 = undefined;
    const cfg: config.Config = .{ .s3_endpoint = "http://127.0.0.1:9000", .s3_bucket = "b" };
    const ep = try parseEndpoint(cfg.s3_endpoint.?);
    try std.testing.expectError(
        StorageError.HttpError,
        buildS3RequestHead(&head_buf, cfg, ep, "PUT", "/b/k", "", "bad\r\netag", null),
    );

    const reg_json = "{\"epoch\":2,\"node\":\"node-1\",\"addr\":\"10.0.0.5:8787\",\"region\":\"eu-west\",\"state\":\"active\",\"expires_ms\":99999}";
    const reg_peer = checkPeerOwner(reg_json, "node-2", 1000) orelse return error.ExpectedPeer;
    try std.testing.expectEqualStrings("eu-west", reg_peer.regionSlice());

    const sock_fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    try std.testing.expect(sock_fd >= 0);
    defer _ = std.c.close(sock_fd);
    setSocketTimeouts(sock_fd, 2);
    setTcpNoDelay(sock_fd);
    var nodelay: c_int = 0;
    var opt_len: std.posix.socklen_t = @sizeOf(c_int);
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.getsockopt(sock_fd, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, @ptrCast(&nodelay), &opt_len),
    );
    try std.testing.expect(nodelay != 0);
}

test "s3 resolveHostPort parses IPs and resolves hostnames" {
    const v4 = try resolveHostPort("127.0.0.1", 8787);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &v4.ip4.bytes);
    try std.testing.expectEqual(@as(u16, 8787), v4.ip4.port);

    const v6 = try resolveHostPort("::1", 9000);
    try std.testing.expectEqual(@as(u16, 9000), v6.ip6.port);
    try std.testing.expectEqual(@as(u8, 1), v6.ip6.bytes[15]);

    const local = try resolveHostPort("localhost", 8080);
    switch (local) {
        .ip4 => |a| try std.testing.expectEqual(@as(u16, 8080), a.port),
        .ip6 => |a| try std.testing.expectEqual(@as(u16, 8080), a.port),
    }

    try std.testing.expectError(error.InvalidEndpoint, resolveHostPort("", 80));
    try std.testing.expectError(error.InvalidEndpoint, resolveHostPort("bad\x00host", 80));
    try std.testing.expectError(error.InvalidEndpoint, resolveHostPort("localhost", 0));
    const overlong_host: [MAX_DNS_HOST_LEN + 1]u8 = @splat('a');
    try std.testing.expectError(error.InvalidEndpoint, resolveHostPort(&overlong_host, 80));
}

test "decodeChunkedBody and parseS3Response chunked transfer encoding" {
    const alloc = std.testing.allocator;

    const single = try decodeChunkedBody(alloc, "5\r\nhello\r\n0\r\n\r\n");
    defer alloc.free(single);
    try std.testing.expectEqualStrings("hello", single);

    const multi = try decodeChunkedBody(alloc, "5;ext=1\r\nhello\r\n6\r\n world\r\n0\r\n\r\n");
    defer alloc.free(multi);
    try std.testing.expectEqualStrings("hello world", multi);

    const empty = try decodeChunkedBody(alloc, "0\r\n\r\n");
    defer alloc.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    const trailers = try decodeChunkedBody(alloc, "3\r\nabc\r\n0\r\nX-Checksum: abc\r\n\r\n");
    defer alloc.free(trailers);
    try std.testing.expectEqualStrings("abc", trailers);

    try std.testing.expectError(StorageError.HttpError, decodeChunkedBody(alloc, ""));
    try std.testing.expectError(StorageError.HttpError, decodeChunkedBody(alloc, "zz\r\nhi\r\n0\r\n\r\n"));
    try std.testing.expectError(StorageError.HttpError, decodeChunkedBody(alloc, "5\r\nhello"));
    try std.testing.expectError(StorageError.HttpError, decodeChunkedBody(alloc, "5\r\nhellox\r\n0\r\n\r\n"));
    try std.testing.expectError(StorageError.HttpError, decodeChunkedBody(alloc, "2\r\nhi\r\n0\r\n\r\nextra"));

    const resp404_xml =
        "HTTP/1.1 404 Not Found\r\n" ++
        "Transfer-Encoding: chunked\r\n" ++
        "Content-Type: application/xml\r\n\r\n" ++
        "1d\r\n<Error><Code>NoSuchKey</Code>\r\n" ++
        "8\r\n</Error>\r\n0\r\n\r\n";
    const r404 = try parseS3Response(alloc, resp404_xml);
    defer alloc.free(r404.body);
    try std.testing.expectEqual(@as(u16, 404), r404.status);
    try std.testing.expectEqualStrings("<Error><Code>NoSuchKey</Code></Error>", r404.body);

    const list_body = "<ListBucketResult><Contents><Key>eggs/default/a/alarm.json</Key></Contents></ListBucketResult>";
    var list_resp_buf: [512]u8 = undefined;
    const list_resp = try std.fmt.bufPrint(
        &list_resp_buf,
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n",
        .{ list_body.len, list_body },
    );
    const rlist = try parseS3Response(alloc, list_resp);
    defer alloc.free(rlist.body);
    try std.testing.expectEqual(@as(u16, 200), rlist.status);
    try std.testing.expectEqualStrings(list_body, rlist.body);

    try std.testing.expectError(
        StorageError.HttpError,
        parseS3Response(alloc, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"),
    );
    try std.testing.expectError(
        StorageError.HttpError,
        parseS3Response(alloc, "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\nhello"),
    );

    var head_buf: [1024]u8 = undefined;
    const cfg: config.Config = .{ .s3_endpoint = "http://127.0.0.1:9000", .s3_bucket = "b" };
    const ep = try parseEndpoint(cfg.s3_endpoint.?);
    const get_len = try buildS3RequestHead(&head_buf, cfg, ep, "GET", "/b/k", "", null, null);
    try std.testing.expect(std.mem.indexOf(u8, head_buf[0..get_len], "Content-Length:") == null);
    const put_len = try buildS3RequestHead(&head_buf, cfg, ep, "PUT", "/b/k", "", null, null);
    try std.testing.expect(std.mem.indexOf(u8, head_buf[0..put_len], "Content-Length: 0\r\n") != null);

    var many_hdrs: std.ArrayList(u8) = .empty;
    defer many_hdrs.deinit(alloc);
    try many_hdrs.appendSlice(alloc, "HTTP/1.1 200 OK\r\n");
    for (0..129) |i| {
        var line_buf: [32]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buf, "X-H{d}: v\r\n", .{i});
        try many_hdrs.appendSlice(alloc, line);
    }
    try many_hdrs.appendSlice(alloc, "\r\n");
    try std.testing.expectError(StorageError.HttpError, parseS3Response(alloc, many_hdrs.items));
}
