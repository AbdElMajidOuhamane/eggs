//! Compile-time caps, multi-app configuration, S3/R2 options, and CLI flag parsing.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

pub const MAX_EGGS: u16 = 128;
pub const MAX_CONNS: u16 = 128;
pub const MAX_APPS: u8 = 16;
pub const MAX_REGION_PEERS: usize = 16;
pub const MAX_ALLOWED_PEERS: usize = 16;
pub const MAX_WAL_SEGMENTS: u32 = 128;
pub const MAX_ALARMS: u16 = 256;
pub const MAX_EGG_ID_LEN: usize = 64;
pub const MAX_APP_NAME_LEN: usize = 32;
pub const READ_BUF_SIZE: usize = 32768;
pub const WRITE_BUF_SIZE: usize = 65536;
pub const MAX_REQ_BODY_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_SNAPSHOT_BYTES: usize = 32 * 1024 * 1024;
pub const HATCH_TIMEOUT_MS: i64 = 5000;
pub const HIBERNATE_GRACE_MS: i64 = 2000;
pub const SWEEP_INTERVAL_MS: u64 = 100;
pub const HATCH_PROBE_INTERVAL_MS: u64 = 1;
pub const MAX_PATH_BYTES: usize = 1024;
pub const MAX_ENV_VAL_BYTES: usize = 1024;
pub const MAX_ADMIN_TOKEN_LEN: usize = 256;
pub const MAX_KEEP_ALIVE_REQS: u16 = 4096;
pub const UPSTREAM_POOL_IDLE_MS: i64 = 10_000;
pub const HEADER_READ_TIMEOUT_MS: i64 = 10_000;
pub const BODY_IO_TIMEOUT_MS: i64 = 30_000;
pub const KEEP_ALIVE_IDLE_TIMEOUT_MS: i64 = 15_000;
pub const S3_IO_TIMEOUT_SEC: u32 = 10;
pub const INTERNAL_IO_TIMEOUT_SEC: u32 = 2;
pub const LEASE_TTL_MS: i64 = 60_000;
pub const LEASE_RENEW_MS: i64 = 20_000;
pub const MAX_ALARM_DELAY_MS: i64 = 365 * 24 * 3600 * 1000;
pub const WS_HIBERNATE_KEEPALIVE_MS: i64 = 15_000;

comptime {
    assert(MAX_EGGS > 0 and MAX_EGGS % 64 == 0 and MAX_EGGS < std.math.maxInt(u16));
    assert(MAX_CONNS > 0 and MAX_CONNS % 64 == 0 and MAX_CONNS < std.math.maxInt(u16));
    assert(MAX_ALARMS > 0 and MAX_ALARMS % 64 == 0 and MAX_ALARMS < std.math.maxInt(u16));
    assert(MAX_APPS > 0 and MAX_APPS <= 64);
    assert(MAX_EGG_ID_LEN > 0 and MAX_EGG_ID_LEN <= 128);
    assert(MAX_APP_NAME_LEN > 0 and MAX_APP_NAME_LEN <= 64);
    assert(READ_BUF_SIZE >= 4096);
    assert(WRITE_BUF_SIZE >= 16384);
    assert(MAX_REQ_BODY_BYTES >= READ_BUF_SIZE);
    assert(HATCH_TIMEOUT_MS > 0);
    assert(HIBERNATE_GRACE_MS > 0);
    assert(SWEEP_INTERVAL_MS > 0);
    assert(HATCH_PROBE_INTERVAL_MS > 0 and HATCH_PROBE_INTERVAL_MS <= SWEEP_INTERVAL_MS);
    assert(MAX_ADMIN_TOKEN_LEN > 0 and MAX_ADMIN_TOKEN_LEN <= 1024);
    assert(MAX_KEEP_ALIVE_REQS > 0);
    assert(UPSTREAM_POOL_IDLE_MS > 0);
    assert(HEADER_READ_TIMEOUT_MS > 0 and BODY_IO_TIMEOUT_MS > 0 and KEEP_ALIVE_IDLE_TIMEOUT_MS > 0);
    assert(S3_IO_TIMEOUT_SEC > 0 and INTERNAL_IO_TIMEOUT_SEC > 0);
    assert(LEASE_TTL_MS > LEASE_RENEW_MS and LEASE_RENEW_MS > 0);
    assert(MAX_ALARM_DELAY_MS > 0);
}

pub const LogFormat = enum { auto, pretty, json };
pub const IsolationMode = enum { process, pool };

pub const AppSpec = struct {
    name: []const u8 = "",
    entry_path: []const u8 = "",
};

pub const RegionPeer = struct {
    region: [32]u8 = @splat(0),
    region_len: u8 = 0,
    host: [128]u8 = @splat(0),
    host_len: u8 = 0,
    port: u16 = 0,

    pub fn regionSlice(self: *const RegionPeer) []const u8 {
        return self.region[0..self.region_len];
    }

    pub fn hostSlice(self: *const RegionPeer) []const u8 {
        return self.host[0..self.host_len];
    }
};

pub const Config = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8787,
    base_egg_port: u16 = 19000,
    data_dir: []const u8 = ".eggs-data",
    entry_path: []const u8 = "examples/counter.js",
    boot_js_path: []const u8 = "runtime/egg_boot.js",
    boot_js_explicit: bool = false,
    ff_bin: []const u8 = "ff",
    ff_bin_explicit: bool = false,
    idle_timeout_ms: i64 = 30_000,
    ws_hibernate_idle_ms: i64 = 0,
    backup_interval_ms: i64 = 0,
    zygote_pool_size: u16 = 0,
    max_active_eggs: u16 = MAX_EGGS,
    isolation: IsolationMode = .process,
    pool_workers: u8 = 4,
    pool_boot_js_path: []const u8 = "runtime/egg_pool_worker.js",
    pool_boot_js_explicit: bool = false,
    max_heap: []const u8 = "32MB",
    worker_heap: ?[]const u8 = null,
    max_stack: []const u8 = "1MB",
    cpu_budget_ms: u32 = 500,
    wall_timeout_ms: u32 = 0,
    max_log_bytes: []const u8 = "1MB",
    max_connections: u16 = 64,
    enable_sandbox: bool = (builtin.os.tag == .linux),
    extra_allow_net: ?[]const u8 = null,
    deny_net: ?[]const u8 = null,
    deny_private_net: bool = false,
    show_help: bool = false,
    show_version: bool = false,

    apps: [MAX_APPS]AppSpec = @splat(.{}),
    app_count: u8 = 1,

    // Optional S3/R2 bucket sync, periodic WAL backup & peer forwarding.
    s3_endpoint: ?[]const u8 = null,
    s3_bucket: ?[]const u8 = null,
    s3_region: []const u8 = "us-east-1",
    s3_access_key: ?[]const u8 = null,
    s3_secret_key: ?[]const u8 = null,
    s3_insecure_tls: bool = false,
    node_id: []const u8 = "node-1",
    node_id_explicit: bool = false,
    region: []const u8 = "default",
    region_peers: [MAX_REGION_PEERS]RegionPeer = @splat(.{}),
    region_peer_count: u8 = 0,
    allow_peers: [MAX_ALLOWED_PEERS]RegionPeer = @splat(.{}),
    allow_peer_count: u8 = 0,
    max_stored_eggs: u32 = 0,
    alarm_scan_interval_ms: i64 = 5_000,
    advertise_addr: ?[]const u8 = null,
    admin_token: ?[]const u8 = null,
    log_format: LogFormat = .auto,

    pub fn initDefaultApp(self: *Config) void {
        self.apps[0] = .{
            .name = "default",
            .entry_path = self.entry_path,
        };
        if (self.app_count == 0) self.app_count = 1;
    }

    pub fn findApp(self: *const Config, name: []const u8) ?u8 {
        var i: u8 = 0;
        while (i < self.app_count) : (i += 1) {
            if (std.mem.eql(u8, self.apps[i].name, name)) return i;
        }
        return null;
    }

    pub fn s3Enabled(self: *const Config) bool {
        return self.s3_endpoint != null and self.s3_bucket != null;
    }

    pub fn formatAdvertiseAddr(self: *const Config, out: *[128]u8) []const u8 {
        if (self.advertise_addr) |addr| return addr;
        return std.fmt.bufPrint(out, "{s}:{d}", .{ self.host, self.port }) catch "127.0.0.1:8787";
    }

    pub fn findRegionPeer(self: *const Config, region: []const u8) ?RegionPeer {
        var i: u8 = 0;
        while (i < self.region_peer_count) : (i += 1) {
            if (std.mem.eql(u8, self.region_peers[i].regionSlice(), region)) {
                return self.region_peers[i];
            }
        }
        return null;
    }

    pub fn isPeerAllowed(self: *const Config, host: []const u8, port: u16) bool {
        if (self.allow_peer_count == 0) return true;
        var i: u8 = 0;
        while (i < self.allow_peer_count) : (i += 1) {
            if (self.allow_peers[i].port == port and std.mem.eql(u8, self.allow_peers[i].hostSlice(), host)) {
                return true;
            }
        }
        i = 0;
        while (i < self.region_peer_count) : (i += 1) {
            if (self.region_peers[i].port == port and std.mem.eql(u8, self.region_peers[i].hostSlice(), host)) {
                return true;
            }
        }
        return false;
    }
};

pub const DeployConfig = struct {
    target: []const u8 = "http://127.0.0.1:8787",
    app: []const u8 = "default",
    entry: []const u8 = "",
    token: ?[]const u8 = null,
    show_help: bool = false,
};

pub const ParseError = error{
    MissingValue,
    InvalidValue,
    UnknownFlag,
    TooManyApps,
    DuplicateApp,
};

pub fn isLoopbackHost(host: []const u8) bool {
    return std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "localhost") or
        std.mem.eql(u8, host, "::1");
}

pub fn isValidName(name: []const u8, max_len: usize) bool {
    if (name.len == 0 or name.len > max_len) return false;
    for (name) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == '-' or
            ch == '_';
        if (!ok) return false;
    }
    return true;
}

pub fn parseArgs(args: []const []const u8) ParseError!Config {
    var unused: ?[]const u8 = null;
    return parseArgsDiag(args, &unused);
}

fn parseStorageOrClusterFlag(
    cfg: *Config,
    arg: []const u8,
    args: []const []const u8,
    i: *usize,
) ParseError!bool {
    if (std.mem.eql(u8, arg, "--s3-insecure-tls")) {
        cfg.s3_insecure_tls = true;
    } else if (matchValueFlag(arg, args, i, "--s3-endpoint")) |val| {
        if (val.len == 0) return ParseError.InvalidValue;
        cfg.s3_endpoint = val;
    } else if (matchValueFlag(arg, args, i, "--s3-bucket")) |val| {
        if (val.len == 0) return ParseError.InvalidValue;
        cfg.s3_bucket = val;
    } else if (matchValueFlag(arg, args, i, "--s3-region")) |val| {
        if (val.len == 0) return ParseError.InvalidValue;
        cfg.s3_region = val;
    } else if (matchValueFlag(arg, args, i, "--s3-access-key")) |val| {
        cfg.s3_access_key = val;
    } else if (matchValueFlag(arg, args, i, "--s3-secret-key")) |val| {
        cfg.s3_secret_key = val;
    } else if (matchValueFlag(arg, args, i, "--node-id")) |val| {
        if (!isValidName(val, 64)) return ParseError.InvalidValue;
        cfg.node_id = val;
        cfg.node_id_explicit = true;
    } else if (matchValueFlag(arg, args, i, "--region")) |val| {
        if (!isValidName(val, 32)) return ParseError.InvalidValue;
        cfg.region = val;
    } else if (matchValueFlag(arg, args, i, "--region-peer")) |val| {
        try parseRegionPeerFlag(cfg, val);
    } else if (matchValueFlag(arg, args, i, "--allow-peer")) |val| {
        try parseAllowPeerFlag(cfg, val);
    } else if (matchValueFlag(arg, args, i, "--max-stored-eggs")) |val| {
        cfg.max_stored_eggs = std.fmt.parseInt(u32, val, 10) catch return ParseError.InvalidValue;
    } else if (matchValueFlag(arg, args, i, "--alarm-scan-ms")) |val| {
        cfg.alarm_scan_interval_ms = std.fmt.parseInt(i64, val, 10) catch return ParseError.InvalidValue;
        if (cfg.alarm_scan_interval_ms < 0) return ParseError.InvalidValue;
    } else if (matchValueFlag(arg, args, i, "--advertise-addr")) |val| {
        if (val.len == 0) return ParseError.InvalidValue;
        cfg.advertise_addr = val;
    } else if (matchValueFlag(arg, args, i, "--admin-token")) |val| {
        if (val.len == 0 or val.len > MAX_ADMIN_TOKEN_LEN) return ParseError.InvalidValue;
        cfg.admin_token = val;
    } else if (matchValueFlag(arg, args, i, "--log-format")) |val| {
        cfg.log_format = std.meta.stringToEnum(LogFormat, val) orelse return ParseError.InvalidValue;
    } else if (matchValueFlag(arg, args, i, "--zygote-pool")) |val| {
        cfg.zygote_pool_size = std.fmt.parseInt(u16, val, 10) catch return ParseError.InvalidValue;
        if (cfg.zygote_pool_size > 32) return ParseError.InvalidValue;
    } else if (matchValueFlag(arg, args, i, "--max-active-eggs")) |val| {
        cfg.max_active_eggs = std.fmt.parseInt(u16, val, 10) catch return ParseError.InvalidValue;
        if (cfg.max_active_eggs == 0 or cfg.max_active_eggs > MAX_EGGS) return ParseError.InvalidValue;
    } else if (matchValueFlag(arg, args, i, "--isolation")) |val| {
        cfg.isolation = std.meta.stringToEnum(IsolationMode, val) orelse return ParseError.InvalidValue;
    } else if (matchValueFlag(arg, args, i, "--pool-workers")) |val| {
        cfg.pool_workers = std.fmt.parseInt(u8, val, 10) catch return ParseError.InvalidValue;
        if (cfg.pool_workers == 0 or cfg.pool_workers > 16) return ParseError.InvalidValue;
    } else if (matchValueFlag(arg, args, i, "--pool-boot-js")) |val| {
        if (val.len == 0) return ParseError.InvalidValue;
        cfg.pool_boot_js_path = val;
        cfg.pool_boot_js_explicit = true;
    } else {
        return false;
    }
    return true;
}

fn parseAllowPeerFlag(cfg: *Config, val: []const u8) ParseError!void {
    if (cfg.allow_peer_count >= MAX_ALLOWED_PEERS) return ParseError.InvalidValue;
    const colon = std.mem.lastIndexOfScalar(u8, val, ':') orelse return ParseError.InvalidValue;
    const host = val[0..colon];
    const port = std.fmt.parseInt(u16, val[colon + 1 ..], 10) catch return ParseError.InvalidValue;
    if (host.len == 0 or host.len > 128 or port == 0) return ParseError.InvalidValue;
    var entry: RegionPeer = .{ .port = port, .host_len = @intCast(host.len) };
    @memcpy(entry.host[0..host.len], host);
    cfg.allow_peers[cfg.allow_peer_count] = entry;
    cfg.allow_peer_count += 1;
}

fn parseRegionPeerFlag(cfg: *Config, val: []const u8) ParseError!void {
    const eq = std.mem.indexOfScalar(u8, val, '=') orelse return ParseError.InvalidValue;
    const reg = val[0..eq];
    const addr = val[eq + 1 ..];
    if (!isValidName(reg, 32)) return ParseError.InvalidValue;
    if (cfg.findRegionPeer(reg) != null) return ParseError.InvalidValue;
    if (cfg.region_peer_count >= MAX_REGION_PEERS) return ParseError.InvalidValue;
    const colon = std.mem.lastIndexOfScalar(u8, addr, ':') orelse return ParseError.InvalidValue;
    const host = addr[0..colon];
    const port = std.fmt.parseInt(u16, addr[colon + 1 ..], 10) catch return ParseError.InvalidValue;
    if (host.len == 0 or host.len > 128 or port == 0) return ParseError.InvalidValue;

    var rp: RegionPeer = .{
        .region_len = @intCast(reg.len),
        .host_len = @intCast(host.len),
        .port = port,
    };
    @memcpy(rp.region[0..reg.len], reg);
    @memcpy(rp.host[0..host.len], host);
    cfg.region_peers[cfg.region_peer_count] = rp;
    cfg.region_peer_count += 1;
}

fn parseLimitOrNetFlag(
    cfg: *Config,
    arg: []const u8,
    args: []const []const u8,
    i: *usize,
) ParseError!bool {
    if (matchValueFlag(arg, args, i, "--max-heap")) |val| {
        if (val.len == 0) return ParseError.InvalidValue;
        cfg.max_heap = val;
    } else if (matchValueFlag(arg, args, i, "--worker-heap")) |val| {
        if (val.len == 0) return ParseError.InvalidValue;
        cfg.worker_heap = val;
    } else if (matchValueFlag(arg, args, i, "--max-stack")) |val| {
        if (val.len == 0) return ParseError.InvalidValue;
        cfg.max_stack = val;
    } else if (matchValueFlag(arg, args, i, "--cpu-budget")) |val| {
        cfg.cpu_budget_ms = std.fmt.parseInt(u32, val, 10) catch return ParseError.InvalidValue;
    } else if (matchValueFlag(arg, args, i, "--wall-timeout")) |val| {
        cfg.wall_timeout_ms = std.fmt.parseInt(u32, val, 10) catch return ParseError.InvalidValue;
        if (cfg.wall_timeout_ms > 3_600_000) return ParseError.InvalidValue;
    } else if (matchValueFlag(arg, args, i, "--max-log-bytes")) |val| {
        if (val.len == 0) return ParseError.InvalidValue;
        cfg.max_log_bytes = val;
    } else if (matchValueFlag(arg, args, i, "--max-connections")) |val| {
        cfg.max_connections = std.fmt.parseInt(u16, val, 10) catch return ParseError.InvalidValue;
        if (cfg.max_connections == 0) return ParseError.InvalidValue;
    } else if (matchValueFlag(arg, args, i, "--allow-net")) |val| {
        if (val.len == 0) return ParseError.InvalidValue;
        cfg.extra_allow_net = val;
    } else if (matchValueFlag(arg, args, i, "--deny-net")) |val| {
        if (val.len == 0) return ParseError.InvalidValue;
        cfg.deny_net = val;
    } else {
        return false;
    }
    return true;
}

pub fn parseArgsDiag(args: []const []const u8, err_arg_out: *?[]const u8) ParseError!Config {
    var cfg: Config = .{};
    cfg.initDefaultApp();
    err_arg_out.* = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        err_arg_out.* = arg;
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            cfg.show_help = true;
            return cfg;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "-V")) {
            cfg.show_version = true;
            return cfg;
        } else if (std.mem.eql(u8, arg, "--no-sandbox")) {
            cfg.enable_sandbox = false;
        } else if (std.mem.eql(u8, arg, "--deny-private-net")) {
            cfg.deny_private_net = true;
        } else if (matchValueFlag(arg, args, &i, "--host")) |val| {
            cfg.host = val;
        } else if (matchValueFlag(arg, args, &i, "--port")) |val| {
            cfg.port = std.fmt.parseInt(u16, val, 10) catch return ParseError.InvalidValue;
            if (cfg.port == 0) return ParseError.InvalidValue;
        } else if (matchValueFlag(arg, args, &i, "--base-port")) |val| {
            cfg.base_egg_port = std.fmt.parseInt(u16, val, 10) catch return ParseError.InvalidValue;
            if (cfg.base_egg_port == 0 or @as(u32, cfg.base_egg_port) + MAX_EGGS > 65535) return ParseError.InvalidValue;
        } else if (matchValueFlag(arg, args, &i, "--data-dir")) |val| {
            if (val.len == 0) return ParseError.InvalidValue;
            cfg.data_dir = val;
        } else if (matchValueFlag(arg, args, &i, "--entry")) |val| {
            if (val.len == 0) return ParseError.InvalidValue;
            cfg.entry_path = val;
            cfg.apps[0].entry_path = val;
        } else if (matchValueFlag(arg, args, &i, "--app")) |val| {
            const eq = std.mem.indexOfScalar(u8, val, '=') orelse return ParseError.InvalidValue;
            const name = val[0..eq];
            const path = val[eq + 1 ..];
            if (!isValidName(name, MAX_APP_NAME_LEN) or path.len == 0) return ParseError.InvalidValue;
            if (cfg.findApp(name) != null) return ParseError.DuplicateApp;
            if (cfg.app_count >= MAX_APPS) return ParseError.TooManyApps;
            cfg.apps[cfg.app_count] = .{ .name = name, .entry_path = path };
            cfg.app_count += 1;
        } else if (matchValueFlag(arg, args, &i, "--boot-js")) |val| {
            if (val.len == 0) return ParseError.InvalidValue;
            cfg.boot_js_path = val;
            cfg.boot_js_explicit = true;
        } else if (matchValueFlag(arg, args, &i, "--ff-bin")) |val| {
            if (val.len == 0) return ParseError.InvalidValue;
            cfg.ff_bin = val;
            cfg.ff_bin_explicit = true;
        } else if (matchValueFlag(arg, args, &i, "--idle-ms")) |val| {
            cfg.idle_timeout_ms = std.fmt.parseInt(i64, val, 10) catch return ParseError.InvalidValue;
            if (cfg.idle_timeout_ms < 100) return ParseError.InvalidValue;
        } else if (matchValueFlag(arg, args, &i, "--ws-hibernate-ms")) |val| {
            cfg.ws_hibernate_idle_ms = std.fmt.parseInt(i64, val, 10) catch return ParseError.InvalidValue;
            if (cfg.ws_hibernate_idle_ms < 0) return ParseError.InvalidValue;
        } else if (matchValueFlag(arg, args, &i, "--backup-ms")) |val| {
            cfg.backup_interval_ms = std.fmt.parseInt(i64, val, 10) catch return ParseError.InvalidValue;
            if (cfg.backup_interval_ms < 0) return ParseError.InvalidValue;
        } else if (try parseLimitOrNetFlag(&cfg, arg, args, &i)) {
            continue;
        } else if (!(try parseStorageOrClusterFlag(&cfg, arg, args, &i))) {
            return ParseError.UnknownFlag;
        }
    }
    err_arg_out.* = null;
    return cfg;
}

pub fn parseDeployArgs(args: []const []const u8) ParseError!DeployConfig {
    var unused: ?[]const u8 = null;
    return parseDeployArgsDiag(args, &unused);
}

pub fn parseDeployArgsDiag(args: []const []const u8, err_arg_out: *?[]const u8) ParseError!DeployConfig {
    var dc: DeployConfig = .{};
    err_arg_out.* = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        err_arg_out.* = arg;
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            dc.show_help = true;
            return dc;
        } else if (matchValueFlag(arg, args, &i, "--target")) |val| {
            if (val.len == 0) return ParseError.InvalidValue;
            dc.target = val;
        } else if (matchValueFlag(arg, args, &i, "--app")) |val| {
            if (!isValidName(val, MAX_APP_NAME_LEN)) return ParseError.InvalidValue;
            dc.app = val;
        } else if (matchValueFlag(arg, args, &i, "--entry")) |val| {
            if (val.len == 0) return ParseError.InvalidValue;
            dc.entry = val;
        } else if (matchValueFlag(arg, args, &i, "--token")) |val| {
            if (val.len == 0 or val.len > MAX_ADMIN_TOKEN_LEN) return ParseError.InvalidValue;
            dc.token = val;
        } else {
            return ParseError.UnknownFlag;
        }
    }
    if (!dc.show_help and dc.entry.len == 0) {
        err_arg_out.* = "--entry";
        return ParseError.MissingValue;
    }
    err_arg_out.* = null;
    return dc;
}

fn matchValueFlag(
    arg: []const u8,
    args: []const []const u8,
    idx: *usize,
    name: []const u8,
) ?[]const u8 {
    if (std.mem.eql(u8, arg, name)) {
        if (idx.* + 1 >= args.len) return null;
        idx.* += 1;
        return args[idx.*];
    }
    if (std.mem.startsWith(u8, arg, name) and arg.len > name.len and arg[name.len] == '=') {
        return arg[name.len + 1 ..];
    }
    return null;
}

test "parseArgs backup, advertise-addr, and deploy" {
    const args = [_][]const u8{
        "eggs",
        "--backup-ms=1000",
        "--advertise-addr",
        "10.0.0.2:8787",
        "--s3-insecure-tls",
    };
    const cfg = try parseArgs(&args);
    try std.testing.expectEqual(@as(i64, 1000), cfg.backup_interval_ms);
    try std.testing.expectEqualStrings("10.0.0.2:8787", cfg.advertise_addr.?);
    try std.testing.expect(cfg.s3_insecure_tls);

    const dargs = [_][]const u8{ "--target", "http://127.0.0.1:8787", "--app", "chat", "--entry", "examples/chat.js", "--token", "sec1" };
    const dc = try parseDeployArgs(&dargs);
    try std.testing.expectEqualStrings("http://127.0.0.1:8787", dc.target);
    try std.testing.expectEqualStrings("chat", dc.app);
    try std.testing.expectEqualStrings("examples/chat.js", dc.entry);
    try std.testing.expectEqualStrings("sec1", dc.token.?);

    var too_long_buf: [MAX_ADMIN_TOKEN_LEN + 1]u8 = @splat('x');
    const bad_tok = [_][]const u8{ "eggs", "--admin-token", &too_long_buf };
    try std.testing.expectError(ParseError.InvalidValue, parseArgs(&bad_tok));
}

test "parseArgs ff 0.6.0 worker-heap, wall-timeout, and deny-net" {
    const args = [_][]const u8{
        "eggs",
        "--worker-heap",
        "16MB",
        "--wall-timeout=5000",
        "--deny-net",
        "169.254.169.254",
    };
    const cfg = try parseArgs(&args);
    try std.testing.expectEqualStrings("16MB", cfg.worker_heap.?);
    try std.testing.expectEqual(@as(u32, 5000), cfg.wall_timeout_ms);
    try std.testing.expectEqualStrings("169.254.169.254", cfg.deny_net.?);

    const bad_wall = [_][]const u8{ "eggs", "--wall-timeout", "3600001" };
    try std.testing.expectError(ParseError.InvalidValue, parseArgs(&bad_wall));

    const z_args = [_][]const u8{ "eggs", "--zygote-pool", "4", "--max-active-eggs=64", "--isolation=pool", "--pool-workers=2" };
    const zcfg = try parseArgs(&z_args);
    try std.testing.expectEqual(@as(u16, 4), zcfg.zygote_pool_size);
    try std.testing.expectEqual(@as(u16, 64), zcfg.max_active_eggs);
    try std.testing.expectEqual(IsolationMode.pool, zcfg.isolation);
    try std.testing.expectEqual(@as(u8, 2), zcfg.pool_workers);

    const rp_args = [_][]const u8{ "eggs", "--region-peer", "eu-west=10.0.0.9:8787", "--alarm-scan-ms=250" };
    const rpcfg = try parseArgs(&rp_args);
    try std.testing.expectEqual(@as(i64, 250), rpcfg.alarm_scan_interval_ms);
    const peer = rpcfg.findRegionPeer("eu-west") orelse return error.ExpectedPeer;
    try std.testing.expectEqualStrings("10.0.0.9", peer.hostSlice());
    try std.testing.expectEqual(@as(u16, 8787), peer.port);
    try std.testing.expectEqual(@as(?RegionPeer, null), rpcfg.findRegionPeer("ap-south"));

    const dup_rp = [_][]const u8{ "eggs", "--region-peer", "eu-west=10.0.0.1:8787", "--region-peer", "eu-west=10.0.0.2:8787" };
    try std.testing.expectError(ParseError.InvalidValue, parseArgs(&dup_rp));
}

test "parseArgs boot_js_explicit and pool_boot_js_explicit flags" {
    const def_args = [_][]const u8{"eggs"};
    const def_cfg = try parseArgs(&def_args);
    try std.testing.expect(!def_cfg.boot_js_explicit);
    try std.testing.expect(!def_cfg.pool_boot_js_explicit);
    try std.testing.expect(!def_cfg.ff_bin_explicit);

    const ov_args = [_][]const u8{
        "eggs",
        "--boot-js",
        "custom_boot.js",
        "--pool-boot-js=custom_pool.js",
        "--ff-bin=/opt/bin/ff",
    };
    const ov_cfg = try parseArgs(&ov_args);
    try std.testing.expect(ov_cfg.boot_js_explicit);
    try std.testing.expect(ov_cfg.pool_boot_js_explicit);
    try std.testing.expect(ov_cfg.ff_bin_explicit);
    try std.testing.expectEqualStrings("custom_boot.js", ov_cfg.boot_js_path);
    try std.testing.expectEqualStrings("custom_pool.js", ov_cfg.pool_boot_js_path);
    try std.testing.expectEqualStrings("/opt/bin/ff", ov_cfg.ff_bin);
}

test "parseArgs version flags" {
    const cases = [_][]const u8{ "--version", "-v", "-V" };
    for (cases) |flag| {
        const args = [_][]const u8{ "eggs", flag };
        const cfg = try parseArgs(&args);
        try std.testing.expect(cfg.show_version);
    }
}

test "parseArgs allow-peer and max-stored-eggs" {
    const args = [_][]const u8{
        "eggs",
        "--allow-peer",
        "10.0.0.2:8787",
        "--region-peer=eu=10.0.0.9:8787",
        "--max-stored-eggs=64",
    };
    const cfg = try parseArgs(&args);
    try std.testing.expectEqual(@as(u32, 64), cfg.max_stored_eggs);
    try std.testing.expect(cfg.isPeerAllowed("10.0.0.2", 8787));
    try std.testing.expect(cfg.isPeerAllowed("10.0.0.9", 8787));
    try std.testing.expect(!cfg.isPeerAllowed("169.254.169.254", 80));

    const def_args = [_][]const u8{"eggs"};
    const def_cfg = try parseArgs(&def_args);
    try std.testing.expectEqual(@as(u32, 0), def_cfg.max_stored_eggs);
    try std.testing.expect(def_cfg.isPeerAllowed("10.0.0.2", 8787));

    const ws_args = [_][]const u8{ "eggs", "--ws-hibernate-ms=5000" };
    const ws_cfg = try parseArgs(&ws_args);
    try std.testing.expectEqual(@as(i64, 5000), ws_cfg.ws_hibernate_idle_ms);
    const bad_ws = [_][]const u8{ "eggs", "--ws-hibernate-ms=-1" };
    try std.testing.expectError(ParseError.InvalidValue, parseArgs(&bad_ws));
}
