//! Compile-time caps, multi-app configuration, S3/R2 options, and CLI flag parsing.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

pub const MAX_EGGS: u16 = 128;
pub const MAX_CONNS: u16 = 128;
pub const MAX_APPS: u8 = 16;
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
pub const MAX_KEEP_ALIVE_REQS: u16 = 128;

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
}

pub const LogFormat = enum { auto, pretty, json };

pub const AppSpec = struct {
    name: []const u8 = "",
    entry_path: []const u8 = "",
};

pub const Config = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8787,
    base_egg_port: u16 = 19000,
    data_dir: []const u8 = ".eggs-data",
    entry_path: []const u8 = "examples/counter.js",
    boot_js_path: []const u8 = "runtime/egg_boot.js",
    ff_bin: []const u8 = "ff",
    idle_timeout_ms: i64 = 30_000,
    backup_interval_ms: i64 = 0,
    max_heap: []const u8 = "32MB",
    max_stack: []const u8 = "1MB",
    cpu_budget_ms: u32 = 500,
    max_log_bytes: []const u8 = "1MB",
    max_connections: u16 = 64,
    enable_sandbox: bool = (builtin.os.tag == .linux),
    extra_allow_net: ?[]const u8 = null,
    deny_private_net: bool = false,
    show_help: bool = false,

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
        } else if (std.mem.eql(u8, arg, "--no-sandbox")) {
            cfg.enable_sandbox = false;
        } else if (std.mem.eql(u8, arg, "--deny-private-net")) {
            cfg.deny_private_net = true;
        } else if (std.mem.eql(u8, arg, "--s3-insecure-tls")) {
            cfg.s3_insecure_tls = true;
        } else if (matchValueFlag(arg, args, &i, "--host")) |val| {
            cfg.host = val;
        } else if (matchValueFlag(arg, args, &i, "--port")) |val| {
            cfg.port = std.fmt.parseInt(u16, val, 10) catch return ParseError.InvalidValue;
            if (cfg.port == 0) return ParseError.InvalidValue;
        } else if (matchValueFlag(arg, args, &i, "--base-port")) |val| {
            cfg.base_egg_port = std.fmt.parseInt(u16, val, 10) catch return ParseError.InvalidValue;
            if (cfg.base_egg_port == 0) return ParseError.InvalidValue;
            if (@as(u32, cfg.base_egg_port) + MAX_EGGS > 65535) return ParseError.InvalidValue;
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
        } else if (matchValueFlag(arg, args, &i, "--ff-bin")) |val| {
            if (val.len == 0) return ParseError.InvalidValue;
            cfg.ff_bin = val;
        } else if (matchValueFlag(arg, args, &i, "--idle-ms")) |val| {
            cfg.idle_timeout_ms = std.fmt.parseInt(i64, val, 10) catch return ParseError.InvalidValue;
            if (cfg.idle_timeout_ms < 100) return ParseError.InvalidValue;
        } else if (matchValueFlag(arg, args, &i, "--backup-ms")) |val| {
            cfg.backup_interval_ms = std.fmt.parseInt(i64, val, 10) catch return ParseError.InvalidValue;
            if (cfg.backup_interval_ms < 0) return ParseError.InvalidValue;
        } else if (matchValueFlag(arg, args, &i, "--max-heap")) |val| {
            if (val.len == 0) return ParseError.InvalidValue;
            cfg.max_heap = val;
        } else if (matchValueFlag(arg, args, &i, "--max-stack")) |val| {
            if (val.len == 0) return ParseError.InvalidValue;
            cfg.max_stack = val;
        } else if (matchValueFlag(arg, args, &i, "--cpu-budget")) |val| {
            cfg.cpu_budget_ms = std.fmt.parseInt(u32, val, 10) catch return ParseError.InvalidValue;
        } else if (matchValueFlag(arg, args, &i, "--max-log-bytes")) |val| {
            if (val.len == 0) return ParseError.InvalidValue;
            cfg.max_log_bytes = val;
        } else if (matchValueFlag(arg, args, &i, "--max-connections")) |val| {
            cfg.max_connections = std.fmt.parseInt(u16, val, 10) catch return ParseError.InvalidValue;
            if (cfg.max_connections == 0) return ParseError.InvalidValue;
        } else if (matchValueFlag(arg, args, &i, "--allow-net")) |val| {
            if (val.len == 0) return ParseError.InvalidValue;
            cfg.extra_allow_net = val;
        } else if (matchValueFlag(arg, args, &i, "--s3-endpoint")) |val| {
            if (val.len == 0) return ParseError.InvalidValue;
            cfg.s3_endpoint = val;
        } else if (matchValueFlag(arg, args, &i, "--s3-bucket")) |val| {
            if (val.len == 0) return ParseError.InvalidValue;
            cfg.s3_bucket = val;
        } else if (matchValueFlag(arg, args, &i, "--s3-region")) |val| {
            if (val.len == 0) return ParseError.InvalidValue;
            cfg.s3_region = val;
        } else if (matchValueFlag(arg, args, &i, "--s3-access-key")) |val| {
            cfg.s3_access_key = val;
        } else if (matchValueFlag(arg, args, &i, "--s3-secret-key")) |val| {
            cfg.s3_secret_key = val;
        } else if (matchValueFlag(arg, args, &i, "--node-id")) |val| {
            if (!isValidName(val, 64)) return ParseError.InvalidValue;
            cfg.node_id = val;
        } else if (matchValueFlag(arg, args, &i, "--advertise-addr")) |val| {
            if (val.len == 0) return ParseError.InvalidValue;
            cfg.advertise_addr = val;
        } else if (matchValueFlag(arg, args, &i, "--admin-token")) |val| {
            if (val.len == 0 or val.len > MAX_ADMIN_TOKEN_LEN) return ParseError.InvalidValue;
            cfg.admin_token = val;
        } else if (matchValueFlag(arg, args, &i, "--log-format")) |val| {
            cfg.log_format = std.meta.stringToEnum(LogFormat, val) orelse return ParseError.InvalidValue;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return ParseError.UnknownFlag;
        } else {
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

pub fn printUsage() void {
    const text =
        \\eggs - Fairyfly stateful-cell daemon (celld architecture, QuickJS-ng process isolation)
        \\
        \\Usage:
        \\  eggs [options]
        \\  eggs deploy --target <url> --app <name> --entry <path> [--token <secret>]
        \\
        \\Options:
        \\  --host <ip>               Bind address (default: 127.0.0.1)
        \\  --port <n>                Listen port (default: 8787)
        \\  --base-port <n>           Starting loopback port for egg processes (default: 19000)
        \\  --data-dir <path>         State directory for per-egg SQLite & leases (default: .eggs-data)
        \\  --entry <path>            Default app JS/TS module path (default: examples/counter.js)
        \\  --app <name>=<path>       Register additional app bundle (repeatable, up to 16)
        \\  --boot-js <path>          Fairyfly bootstrapper script (default: runtime/egg_boot.js)
        \\  --ff-bin <path>           Path to Fairyfly binary (default: ff)
        \\  --idle-ms <ms>            Idle hibernation timeout in ms (default: 30000)
        \\  --backup-ms <ms>          Periodic S3 WAL backup interval in ms (default: 0 = hibernate-only)
        \\  --max-heap <size>         Per-egg QuickJS heap cap (default: 32MB)
        \\  --max-stack <size>        Per-egg JS stack cap (default: 1MB)
        \\  --cpu-budget <ms>         Per-egg sync CPU budget in ms (default: 500)
        \\  --max-log-bytes <size>    Per-egg console.* byte cap (default: 1MB)
        \\  --max-connections <n>     Per-egg HTTP connection cap (default: 64)
        \\  --allow-net <scopes>      Extra outbound --allow-net scopes for eggs
        \\  --deny-private-net        Pass --deny-private-net to egg processes
        \\  --no-sandbox              Disable Linux --simple-sandbox
        \\  --s3-endpoint <url>       S3/R2 endpoint URL (http:// or https://)
        \\  --s3-bucket <name>        S3/R2 bucket for snapshots & conditional leases
        \\  --s3-region <region>      S3/R2 region (default: us-east-1)
        \\  --s3-access-key <key>     S3/R2 access key ID
        \\  --s3-secret-key <secret>  S3/R2 secret access key
        \\  --s3-insecure-tls         Skip TLS cert verification for self-signed S3 endpoints
        \\  --node-id <id>            Node identifier for lease ownership (default: node-1)
        \\  --advertise-addr <h:p>    Peer-reachable host:port for cross-node forwarding
        \\  --admin-token <secret>    Require Authorization: Bearer <secret> on /_eggs/* routes
        \\  -h, --help                Show this help
        \\
    ;
    std.debug.print("{s}", .{text});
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
