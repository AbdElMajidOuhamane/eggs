//! Zero-allocation CLI UI/UX formatting.
//! All formatters write into caller-supplied fixed stack buffers so both
//! interactive TTY output and unit tests are deterministic and allocation-free.

const std = @import("std");
const builtin = @import("builtin");
const eggcfg = @import("eggcfg");
const config = @import("config.zig");
const runtime_assets = @import("../lifecycle/runtime_assets.zig");

const ansi_reset = "\x1b[0m";
const ansi_bold = "\x1b[1m";
const ansi_dim = "\x1b[2m";
const ansi_red_bold = "\x1b[1;31m";
const ansi_green = "\x1b[32m";
const ansi_yellow = "\x1b[33m";
const ansi_cyan = "\x1b[36m";

pub fn isStderrTty() bool {
    if (comptime builtin.os.tag == .windows) return false;
    return std.c.isatty(std.posix.STDERR_FILENO) != 0;
}

pub fn colorEnabled(is_tty: bool) bool {
    if (!is_tty) return false;
    if (comptime builtin.os.tag == .windows) return false;
    if (std.c.getenv("NO_COLOR") != null) return false;
    if (std.c.getenv("TERM")) |term_c| {
        if (std.mem.eql(u8, std.mem.span(term_c), "dumb")) return false;
    }
    return true;
}

pub fn resolvePretty(fmt: config.LogFormat, is_tty: bool) bool {
    return switch (fmt) {
        .pretty => true,
        .json => false,
        .auto => is_tty,
    };
}

const Writer = struct {
    buf: []u8,
    pos: usize = 0,

    fn str(self: *Writer, s: []const u8) void {
        const avail = self.buf.len - self.pos;
        const n = @min(s.len, avail);
        @memcpy(self.buf[self.pos..][0..n], s[0..n]);
        self.pos += n;
    }

    fn fmt(self: *Writer, comptime f: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(self.buf[self.pos..], f, args) catch return;
        self.pos += written.len;
    }

    fn styled(self: *Writer, color: bool, code: []const u8, text: []const u8) void {
        if (color) self.str(code);
        self.str(text);
        if (color) self.str(ansi_reset);
    }

    fn slice(self: *const Writer) []const u8 {
        return self.buf[0..self.pos];
    }
};

/// Format the compact 5-line startup card into `buf`.
pub fn formatBanner(
    buf: []u8,
    cfg: config.Config,
    backend_name: []const u8,
    color: bool,
) []const u8 {
    var w: Writer = .{ .buf = buf };

    const sandbox_str = if (builtin.os.tag == .linux)
        (if (cfg.enable_sandbox) "sandbox on" else "sandbox off")
    else
        "sandbox n/a";

    w.styled(color, ansi_bold, "eggs v0.1.0");
    w.str("  ");
    if (color) w.str(ansi_dim);
    w.fmt("({s} · {s})", .{ backend_name, sandbox_str });
    if (color) w.str(ansi_reset);
    w.str("\n");

    w.styled(color, ansi_dim, "  listen   ");
    w.styled(color, ansi_green, "http://");
    if (color) w.str(ansi_green);
    w.fmt("{s}:{d}", .{ cfg.host, cfg.port });
    if (color) w.str(ansi_reset);
    if (color) w.str(ansi_dim);
    w.fmt("  ({s})", .{cfg.node_id});
    if (color) w.str(ansi_reset);
    w.str("\n");

    w.styled(color, ansi_dim, "  apps     ");
    w.fmt("{s} → {s}", .{ cfg.apps[0].name, cfg.apps[0].entry_path });
    if (cfg.app_count > 1) {
        if (color) w.str(ansi_dim);
        w.fmt("  (+{d} more)", .{cfg.app_count - 1});
        if (color) w.str(ansi_reset);
    }
    w.str("\n");

    w.styled(color, ansi_dim, "  state    ");
    w.str(cfg.data_dir);
    if (color) w.str(ansi_dim);
    w.fmt("  (idle {d}ms · backup ", .{cfg.idle_timeout_ms});
    if (cfg.backup_interval_ms > 0) {
        w.fmt("{d}ms", .{cfg.backup_interval_ms});
    } else {
        w.str("off");
    }
    w.str(" · s3 ");
    w.str(if (cfg.s3Enabled()) "on" else "off");
    if (cfg.isolation == .pool) {
        w.fmt(" · pool {d}", .{cfg.pool_workers});
    } else if (cfg.zygote_pool_size > 0) {
        w.fmt(" · zygotes {d}", .{cfg.zygote_pool_size});
    }
    w.str(")");
    if (color) w.str(ansi_reset);
    w.str("\n");

    if (cfg.isolation == .pool or cfg.zygote_pool_size > 0) {
        w.styled(color, ansi_dim, "  scope    ");
        w.styled(color, ansi_yellow, "per-app eggs directory");
        w.str("\n");
    }

    w.styled(color, ansi_dim, "  auth     ");
    if (cfg.admin_token != null) {
        w.styled(color, ansi_green, "admin token enabled");
    } else {
        w.styled(color, ansi_yellow, "admin token disabled");
    }
    w.str("\n");

    return w.slice();
}

/// Format the 1-line shutdown summary into `buf`.
pub fn formatShutdown(buf: []u8, hatches: u64, crashes: u64, color: bool) []const u8 {
    var w: Writer = .{ .buf = buf };
    w.styled(color, ansi_bold, "eggs stopped");
    w.str("  ");
    if (color) w.str(ansi_dim);
    w.fmt("hatches={d} crashes={d}", .{ hatches, crashes });
    if (color) w.str(ansi_reset);
    w.str("\n");
    return w.slice();
}

const EventStyle = struct {
    badge: []const u8,
    code: []const u8,
};

fn classifyEvent(event: []const u8) EventStyle {
    if (std.mem.eql(u8, event, "egg_hatch")) return .{ .badge = "HATCH    ", .code = ansi_green };
    if (std.mem.eql(u8, event, "app_deploy")) return .{ .badge = "DEPLOY   ", .code = ansi_green };
    if (std.mem.eql(u8, event, "egg_hibernate")) return .{ .badge = "HIBERNATE", .code = ansi_cyan };
    if (std.mem.eql(u8, event, "s3_backup")) return .{ .badge = "BACKUP   ", .code = ansi_cyan };
    if (std.mem.eql(u8, event, "peer_forward")) return .{ .badge = "FORWARD  ", .code = ansi_yellow };
    if (std.mem.eql(u8, event, "egg_crash")) return .{ .badge = "CRASH    ", .code = ansi_red_bold };
    if (std.mem.eql(u8, event, "egg_hatch_error")) return .{ .badge = "ERROR    ", .code = ansi_red_bold };
    if (std.mem.eql(u8, event, "s3_backup_error")) return .{ .badge = "ERROR    ", .code = ansi_red_bold };
    if (std.mem.eql(u8, event, "s3_push_error")) return .{ .badge = "ERROR    ", .code = ansi_red_bold };
    if (std.mem.eql(u8, event, "daemon_start")) return .{ .badge = "START    ", .code = ansi_green };
    if (std.mem.eql(u8, event, "daemon_stop")) return .{ .badge = "STOP     ", .code = ansi_dim };
    return .{ .badge = "EVENT    ", .code = ansi_dim };
}

/// Format an aligned lifecycle event line into `buf`, converting `extra_json`
/// (`"k":v,"k2":"v2"`) into clean `k=v k2=v2` pairs.
pub fn formatEventPretty(
    buf: []u8,
    wall_ms: i64,
    event: []const u8,
    app: []const u8,
    egg_id: []const u8,
    extra_json: []const u8,
    color: bool,
) []const u8 {
    var w: Writer = .{ .buf = buf };

    const safe_ms: u64 = if (wall_ms > 0) @intCast(wall_ms) else 0;
    const total_secs = safe_ms / 1000;
    const ms = safe_ms % 1000;
    const sec = total_secs % 60;
    const min = (total_secs / 60) % 60;
    const hour = (total_secs / 3600) % 24;

    if (color) w.str(ansi_dim);
    w.fmt("{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}", .{ hour, min, sec, ms });
    if (color) w.str(ansi_reset);
    w.str("  ");

    const st = classifyEvent(event);
    w.styled(color, st.code, st.badge);
    w.str("  ");

    var target_buf: [104]u8 = undefined;
    const target = if (std.mem.eql(u8, egg_id, "-"))
        app
    else
        std.fmt.bufPrint(&target_buf, "{s}/{s}", .{ app, egg_id }) catch app;

    w.str(target);
    if (target.len < 16) {
        var pad: usize = 16 - target.len;
        while (pad > 0) : (pad -= 1) w.str(" ");
    } else {
        w.str("  ");
    }

    if (extra_json.len > 0) {
        if (color) w.str(ansi_dim);
        for (extra_json) |ch| {
            switch (ch) {
                '"' => {},
                ':' => w.str("="),
                ',' => w.str(" "),
                else => {
                    const byte = [1]u8{ch};
                    w.str(&byte);
                },
            }
        }
        if (color) w.str(ansi_reset);
    }

    w.str("\n");
    return w.slice();
}

pub fn printUsage(color: bool) void {
    const h = if (color) ansi_bold else "";
    const d = if (color) ansi_dim else "";
    const r = if (color) ansi_reset else "";
    std.debug.print(
        "{s}eggs{s} {s}- Fairyfly stateful-cell daemon (QuickJS-ng process isolation){s}\n\n" ++
            "{s}Usage:{s}\n" ++
            "  eggs [options]\n" ++
            "  eggs deploy --target <url> --app <name> --entry <path> [--token <secret>]\n" ++
            "  eggs upgrade [--check] [--require-sig] [--pubkey <64-hex>]\n" ++
            "  eggs version\n\n" ++
            "{s}Server & Apps:{s}\n" ++
            "  --host <ip>               Bind address (default: 127.0.0.1)\n" ++
            "  --port <n>                Listen port (default: 8787)\n" ++
            "  --base-port <n>           Starting loopback port for eggs (default: 19000)\n" ++
            "  --data-dir <path>         State directory for SQLite & leases (default: .eggs-data)\n" ++
            "  --entry <path>            Default app JS/TS module (default: examples/counter.js)\n" ++
            "  --app <name>=<path>       Register additional app bundle (repeatable, up to 15; 16 apps total with default)\n" ++
            "  --boot-js <path>          Fairyfly bootstrapper (default: embedded)\n" ++
            "  --ff-bin <path>           Path to Fairyfly binary (default: auto-detect ff)\n\n" ++
            "{s}Lifecycle & Limits:{s}\n" ++
            "  --idle-ms <ms>            Idle hibernation timeout in ms (default: 30000)\n" ++
            "  --ws-hibernate-ms <ms>    Hibernate idle WS/SSE eggs after ms (default: 0 = off)\n" ++
            "  --zygote-pool <n>         Pre-warmed standby ff zygotes per app (default: 0, max: 32)\n" ++
            "  --max-active-eggs <n>     Max active eggs before LRU eviction (default: 128)\n" ++
            "  --max-stored-eggs <n>     Max stored egg directories per app (default: 0 = unlimited)\n" ++
            "  --isolation <mode>        process (default) or pool (multiplexed workers)\n" ++
            "  --pool-workers <n>        Workers per app in pool mode (default: 4, max: 16)\n" ++
            "  --backup-ms <ms>          Periodic S3 WAL backup interval (default: 0 = hibernate-only)\n" ++
            "  --max-heap <size>         Per-egg QuickJS heap cap (default: 32MB)\n" ++
            "  --worker-heap <size>      Per-egg worker QuickJS heap cap (default: ff default)\n" ++
            "  --max-stack <size>        Per-egg JS stack cap (default: 1MB)\n" ++
            "  --cpu-budget <ms>         Per-egg sync CPU budget in ms (default: 500)\n" ++
            "  --wall-timeout <ms>       Per-egg request wall-clock timeout in ms (default: 0 = off)\n" ++
            "  --max-log-bytes <size>    Per-egg console.* byte cap (default: 1MB)\n" ++
            "  --max-connections <n>     Per-egg HTTP connection cap (default: 64)\n\n" ++
            "{s}Security & Isolation:{s}\n" ++
            "  --admin-token <secret>    Require Authorization: Bearer <secret> on /_eggs/*\n" ++
            "  --allow-net <scopes>      Extra outbound --allow-net scopes for eggs\n" ++
            "  --deny-net <hosts>        Pass --deny-net=<hosts> to egg processes\n" ++
            "  --deny-private-net        Pass --deny-private-net to egg processes\n" ++
            "  --no-sandbox              Disable Linux --simple-sandbox\n\n" ++
            "{s}Cluster, Storage & Logging:{s}\n" ++
            "  --node-id <id>            Node identifier for lease ownership (default: node-1)\n" ++
            "  --region <name>           Region label for affinity & migration (default: default)\n" ++
            "  --region-peer <r=h:p>     Peer address for region affinity routing (repeatable, max 16)\n" ++
            "  --allow-peer <h:p>        Allowlist peer forward destinations (repeatable, max 16)\n" ++
            "  --alarm-scan-ms <ms>      S3 remote alarm scan interval (default: 5000, 0 = off)\n" ++
            "  --advertise-addr <h:p>    Peer-reachable host:port for cross-node forwarding\n" ++
            "  --s3-endpoint <url>       S3/R2 endpoint URL (http:// or https://)\n" ++
            "  --s3-bucket <name>        S3/R2 bucket for snapshots & conditional leases\n" ++
            "  --s3-region <region>      S3/R2 region (default: us-east-1)\n" ++
            "  --s3-access-key <key>     S3/R2 access key ID\n" ++
            "  --s3-secret-key <secret>  S3/R2 secret access key\n" ++
            "  --s3-insecure-tls         Skip TLS cert verification for self-signed S3\n" ++
            "  --log-format <mode>       Output format: auto | pretty | json (default: auto)\n" ++
            "  -v, -V, --version         Show version and exit\n" ++
            "  -h, --help                Show this help\n",
        .{ h, r, d, r, h, r, h, r, h, r, h, r, h, r },
    );
}

pub fn printArgError(cmd: []const u8, err: config.ParseError, bad_arg: ?[]const u8, color: bool) void {
    const red = if (color) ansi_red_bold else "";
    const dim = if (color) ansi_dim else "";
    const rst = if (color) ansi_reset else "";
    const arg = bad_arg orelse "";

    const msg = switch (err) {
        error.UnknownFlag => "unknown flag",
        error.MissingValue => "missing required value for",
        error.InvalidValue => "invalid value for",
        error.TooManyApps => "too many --app entries (max 15; 16 apps total with default) at",
        error.DuplicateApp => "duplicate app name at",
    };

    if (arg.len > 0) {
        std.debug.print("{s}error:{s} {s} '{s}'\n", .{ red, rst, msg, arg });
    } else {
        std.debug.print("{s}error:{s} {s}\n", .{ red, rst, msg });
    }
    std.debug.print("{s}hint:{s}  run '{s} --help' to see available options\n", .{ dim, rst, cmd });
}

pub fn printDeployResult(
    app: []const u8,
    target: []const u8,
    status_ok: bool,
    status_code: ?u16,
    body: []const u8,
    color: bool,
) void {
    const green = if (color) ansi_green else "";
    const red = if (color) ansi_red_bold else "";
    const dim = if (color) ansi_dim else "";
    const rst = if (color) ansi_reset else "";

    if (status_ok) {
        std.debug.print("{s}✓{s} deployed '{s}' → {s}\n", .{ green, rst, app, target });
        return;
    }

    if (status_code) |code| {
        std.debug.print("{s}✗{s} deploy failed ({d})", .{ red, rst, code });
        if (code == 401) {
            std.debug.print(": unauthorized — pass --token <secret>\n", .{});
            return;
        }
    } else {
        std.debug.print("{s}✗{s} deploy failed", .{ red, rst });
    }

    const trimmed = std.mem.trim(u8, body, " \r\n\t");
    if (trimmed.len > 0) {
        std.debug.print("  {s}{s}{s}\n", .{ dim, trimmed, rst });
    } else {
        std.debug.print("\n", .{});
    }
}

pub fn printFfResolveError(
    err: runtime_assets.ResolveFfError,
    ff_bin: []const u8,
    explicit: bool,
    found_ver: ?runtime_assets.FfVersion,
    color: bool,
) void {
    const red = if (color) ansi_red_bold else "";
    const dim = if (color) ansi_dim else "";
    const rst = if (color) ansi_reset else "";

    switch (err) {
        error.FfNotFound => {
            if (explicit) {
                std.debug.print("{s}error:{s} Fairyfly runtime '{s}' not found or not executable\n", .{ red, rst, ff_bin });
                std.debug.print("{s}hint:{s}  pass a valid executable path with --ff-bin <path>\n", .{ dim, rst });
                return;
            }
            std.debug.print("{s}error:{s} Fairyfly runtime 'ff' not found (checked PATH, next to eggs, and ~/.local/bin/ff)\n", .{ red, rst });
            std.debug.print("{s}hint:{s}  install ff: curl -fsSL https://raw.githubusercontent.com/AbdElMajidOuhamane/ff/main/install.sh | sh\n", .{ dim, rst });
            std.debug.print("{s}hint:{s}  or pass an explicit binary with --ff-bin <path>\n", .{ dim, rst });
        },
        error.FfNotFairyfly => {
            std.debug.print("{s}error:{s} '{s}' is not a valid Fairyfly runtime (failed 'ff --version' check)\n", .{ red, rst, ff_bin });
            std.debug.print("{s}hint:{s}  pass a valid Fairyfly binary with --ff-bin <path>\n", .{ dim, rst });
        },
        error.FfVersionTooOld => {
            const v = found_ver orelse runtime_assets.FfVersion{ .major = 0, .minor = 0, .patch = 0 };
            const min = runtime_assets.MIN_FF_VERSION;
            std.debug.print(
                "{s}error:{s} Fairyfly runtime '{s}' is v{d}.{d}.{d}, but eggs requires >= v{d}.{d}.{d}\n",
                .{ red, rst, ff_bin, v.major, v.minor, v.patch, min.major, min.minor, min.patch },
            );
            std.debug.print("{s}hint:{s}  upgrade ff: ff upgrade\n", .{ dim, rst });
            std.debug.print("{s}hint:{s}  or pass a newer binary with --ff-bin <path>\n", .{ dim, rst });
        },
        error.PathTooLong => printArgError("eggs", error.InvalidValue, "--ff-bin", color),
    }
}

pub fn formatVersionWithFlags(buf: []u8, has_embedded_ff: bool) []const u8 {
    if (has_embedded_ff) {
        return std.fmt.bufPrint(buf, "eggs {s} ({s}-{s}) +embedded-ff\n", .{
            eggcfg.version,
            @tagName(builtin.os.tag),
            @tagName(builtin.cpu.arch),
        }) catch "eggs\n";
    }
    return std.fmt.bufPrint(buf, "eggs {s} ({s}-{s})\n", .{
        eggcfg.version,
        @tagName(builtin.os.tag),
        @tagName(builtin.cpu.arch),
    }) catch "eggs\n";
}

pub fn formatVersion(buf: []u8) []const u8 {
    return formatVersionWithFlags(buf, eggcfg.has_embedded_ff);
}

pub fn printVersion(io: std.Io) void {
    var buf: [128]u8 = undefined;
    const line = formatVersion(&buf);
    std.Io.File.stdout().writeStreamingAll(io, line) catch {};
}

test "ui formatVersion" {
    var buf: [128]u8 = undefined;
    const plain = formatVersionWithFlags(&buf, false);
    try std.testing.expect(std.mem.startsWith(u8, plain, "eggs " ++ eggcfg.version ++ " ("));
    try std.testing.expect(std.mem.endsWith(u8, plain, ")\n"));

    var emb_buf: [128]u8 = undefined;
    const emb = formatVersionWithFlags(&emb_buf, true);
    try std.testing.expect(std.mem.startsWith(u8, emb, "eggs " ++ eggcfg.version ++ " ("));
    try std.testing.expect(std.mem.endsWith(u8, emb, ") +embedded-ff\n"));

    var cur_buf: [128]u8 = undefined;
    var exp_buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(formatVersionWithFlags(&exp_buf, eggcfg.has_embedded_ff), formatVersion(&cur_buf));
}

test "ui resolvePretty" {
    try std.testing.expect(!resolvePretty(.auto, false));
    try std.testing.expect(resolvePretty(.auto, true));
    try std.testing.expect(resolvePretty(.pretty, false));
    try std.testing.expect(!resolvePretty(.json, true));
}

test "ui formatBanner color pool multi-app and egg_crash badge" {
    var cfg: config.Config = .{
        .isolation = .pool,
        .admin_token = "tok",
        .app_count = 2,
    };
    cfg.apps[0] = .{ .name = "default", .entry_path = "a.js" };
    cfg.apps[1] = .{ .name = "chat", .entry_path = "b.js" };

    var buf: [1024]u8 = undefined;
    const banner = formatBanner(&buf, cfg, "kqueue", true);
    try std.testing.expect(std.mem.indexOf(u8, banner, "(+1 more)") != null);
    try std.testing.expect(std.mem.indexOf(u8, banner, "per-app eggs directory") != null);
    try std.testing.expect(std.mem.indexOf(u8, banner, "admin token enabled") != null);

    var ev_buf: [512]u8 = undefined;
    const ev = formatEventPretty(&ev_buf, 1000, "egg_crash", "default", "a1", "\"pid\":123", true);
    try std.testing.expect(std.mem.indexOf(u8, ev, "CRASH") != null);
}

test "ui formatBanner and formatShutdown" {
    var cfg: config.Config = .{};
    cfg.initDefaultApp();

    var buf: [512]u8 = undefined;
    const banner = formatBanner(&buf, cfg, "kqueue", false);
    try std.testing.expect(std.mem.indexOf(u8, banner, "eggs v0.1.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, banner, "http://127.0.0.1:8787") != null);
    try std.testing.expect(std.mem.indexOf(u8, banner, "admin token disabled") != null);

    const banner_color = formatBanner(&buf, cfg, "io_uring", true);
    try std.testing.expect(std.mem.indexOf(u8, banner_color, "\x1b[") != null);

    const stop = formatShutdown(&buf, 4, 1, false);
    try std.testing.expectEqualStrings("eggs stopped  hatches=4 crashes=1\n", stop);
}

test "ui formatEventPretty converts json fields and utc time" {
    var buf: [256]u8 = undefined;
    // 16:47:01.204 UTC = (16*3600 + 47*60 + 1) * 1000 + 204 = 60421204
    const line = formatEventPretty(&buf, 60_421_204, "egg_hatch", "default", "alpha", "\"port\":19000,\"pid\":42", false);
    try std.testing.expectEqualStrings("16:47:01.204  HATCH      default/alpha   port=19000 pid=42\n", line);

    const crash_line = formatEventPretty(&buf, 0, "egg_crash", "default", "-", "\"pid\":99", true);
    try std.testing.expect(std.mem.indexOf(u8, crash_line, "CRASH") != null);
    try std.testing.expect(std.mem.indexOf(u8, crash_line, "pid=99") != null);
    try std.testing.expect(std.mem.indexOf(u8, crash_line, ansi_red_bold) != null);
}
