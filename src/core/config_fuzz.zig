const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const config = @import("config.zig");

// CLI flag parsers (`parseArgs`, `parseDeployArgs`) and `isValidName`:
// bounds invariants on all accepted configs, deterministic rejection of
// invalid values/unknown flags, and multi-app cap enforcement.

pub const events_smoke: usize = 15_000;
pub const events_default: ?usize = null;

const Op = enum { parse_args, parse_deploy_args, valid_name };

const token_dict = [_][]const u8{
    "--help",
    "-h",
    "--no-sandbox",
    "--deny-private-net",
    "--s3-insecure-tls",
    "--host",
    "127.0.0.1",
    "--port",
    "8787",
    "0",
    "65536",
    "abc",
    "--base-port",
    "19000",
    "65500",
    "--data-dir",
    ".eggs-data",
    "",
    "--entry",
    "examples/counter.js",
    "--app",
    "chat=examples/chat.js",
    "a1=x.js",
    "bad..name=x.js",
    "noequals",
    "--boot-js",
    "runtime/egg_boot.js",
    "--ff-bin",
    "ff",
    "--idle-ms",
    "5000",
    "99",
    "--ws-hibernate-ms",
    "5000",
    "-1",
    "--backup-ms",
    "1000",
    "-1",
    "--max-heap",
    "32MB",
    "--max-stack",
    "1MB",
    "--cpu-budget",
    "500",
    "--max-log-bytes",
    "1MB",
    "--max-connections",
    "64",
    "--allow-net",
    "127.0.0.1:8080",
    "--s3-endpoint",
    "http://127.0.0.1:9000",
    "--s3-bucket",
    "eggs-bucket",
    "--s3-region",
    "us-east-1",
    "--s3-access-key",
    "ak",
    "--s3-secret-key",
    "sk",
    "--node-id",
    "node-1",
    "--region",
    "us-east",
    "--region-peer",
    "eu-west=10.0.0.9:8787",
    "bad=noport",
    "--allow-peer",
    "10.0.0.2:8787",
    "--max-stored-eggs",
    "64",
    "--alarm-scan-ms",
    "500",
    "--advertise-addr",
    "10.0.0.2:8787",
    "--admin-token",
    "sec_123",
    "--log-format",
    "auto",
    "pretty",
    "json",
    "--port=9090",
    "--idle-ms=1500",
    "--target",
    "--token",
    "--unknown-flag",
    "positional",
};

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = gpa;
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 3);
    comptime assert(3 == @typeInfo(Op).@"enum".field_names.len);

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;
        switch (op) {
            .parse_args => try fuzzParseArgs(rand),
            .parse_deploy_args => try fuzzParseDeployArgs(rand),
            .valid_name => try fuzzValidName(rand),
        }
    }
}

fn fuzzParseArgs(rand: std.Random) !void {
    var argv: [32][]const u8 = undefined;
    argv[0] = "eggs";
    const argc = rand.intRangeAtMost(usize, 1, 24);
    var app_bufs: [20][24]u8 = undefined;
    var i: usize = 1;
    while (i < argc) : (i += 1) {
        if (i < 20 and rand.float(f64) < 0.15) {
            const name_n = rand.intRangeAtMost(usize, 1, 20);
            const tok = std.fmt.bufPrint(&app_bufs[i], "app{d}=x.js", .{name_n}) catch unreachable;
            argv[i] = tok;
        } else {
            argv[i] = fuzz.pick(rand, []const u8, &token_dict);
        }
    }

    const r1 = config.parseArgs(argv[0..argc]);
    const r2 = config.parseArgs(argv[0..argc]);

    if (r1) |cfg1| {
        const cfg2 = r2 catch return error.NotDeterministic;
        if (cfg1.port == 0) return error.ZeroPort;
        if (cfg1.base_egg_port == 0) return error.ZeroBasePort;
        if (@as(u32, cfg1.base_egg_port) + config.MAX_EGGS > 65535) return error.BasePortOverflow;
        if (cfg1.idle_timeout_ms < 100) return error.IdleTooSmall;
        if (cfg1.backup_interval_ms < 0) return error.NegativeBackup;
        if (cfg1.max_connections == 0) return error.ZeroMaxConns;
        if (cfg1.app_count == 0 or cfg1.app_count > config.MAX_APPS) return error.BadAppCount;
        if (cfg1.port != cfg2.port or cfg1.app_count != cfg2.app_count) return error.NotDeterministic;
    } else |e1| {
        if (r2) |_| return error.NotDeterministic else |e2| {
            if (e1 != e2) return error.NotDeterministic;
        }
    }
}

fn fuzzParseDeployArgs(rand: std.Random) !void {
    var argv: [16][]const u8 = undefined;
    const argc = rand.intRangeAtMost(usize, 0, 12);
    var i: usize = 0;
    while (i < argc) : (i += 1) {
        argv[i] = fuzz.pick(rand, []const u8, &token_dict);
    }

    const r1 = config.parseDeployArgs(argv[0..argc]);
    const r2 = config.parseDeployArgs(argv[0..argc]);
    if (r1) |dc| {
        const dc2 = r2 catch return error.NotDeterministic;
        if (!dc.show_help and dc.entry.len == 0) return error.MissingEntryAccepted;
        if (!config.isValidName(dc.app, config.MAX_APP_NAME_LEN)) return error.InvalidAppAccepted;
        if (!std.mem.eql(u8, dc.app, dc2.app)) return error.NotDeterministic;
    } else |e1| {
        if (r2) |_| return error.NotDeterministic else |e2| {
            if (e1 != e2) return error.NotDeterministic;
        }
    }
}

fn fuzzValidName(rand: std.Random) !void {
    var buf: [96]u8 = undefined;
    const raw = fuzz.randomSlice(rand, &buf);
    const max_len = rand.intRangeAtMost(usize, 1, 80);
    const got = config.isValidName(raw, max_len);

    var want = raw.len > 0 and raw.len <= max_len;
    if (want) {
        for (raw) |c| {
            const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_';
            if (!ok) {
                want = false;
                break;
            }
        }
    }
    if (got != want) return error.ValidNameOracleMismatch;
}
