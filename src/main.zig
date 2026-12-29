//! Entry point for the `eggs` daemon and `eggs deploy` CLI command.

const std = @import("std");
const builtin = @import("builtin");
const eggcfg = @import("eggcfg");
const config = @import("core/config.zig");
const log = @import("core/log.zig");
const ui = @import("core/ui.zig");
const upgrade = @import("core/upgrade.zig");
const xev = @import("xev");
const server_mod = @import("net/server.zig");
const runtime_assets = @import("lifecycle/runtime_assets.zig");
const storage = @import("storage/s3.zig");

var g_stop: std.atomic.Value(bool) = .{ .raw = false };

fn handleSignal(_: std.posix.SIG) callconv(.c) void {
    g_stop.store(true, .release);
}

fn installSignals() void {
    if (builtin.os.tag == .windows) return;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = handleSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);

    const ign: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &ign, null);
}

fn parseStatusCode(raw: []const u8) ?u16 {
    const line_end = std.mem.indexOf(u8, raw, "\r\n") orelse raw.len;
    const line = raw[0..line_end];
    const sp1 = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
    const rest = line[sp1 + 1 ..];
    const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    return std.fmt.parseInt(u16, rest[0..sp2], 10) catch null;
}

fn runDeploy(io: std.Io, args: []const []const u8) !void {
    const color = ui.colorEnabled(ui.isStderrTty());
    var bad_arg: ?[]const u8 = null;
    const dc = config.parseDeployArgsDiag(args, &bad_arg) catch |err| {
        ui.printArgError("eggs deploy", err, bad_arg, color);
        std.process.exit(1);
    };
    if (dc.show_help) {
        ui.printUsage(color);
        return;
    }

    const ep = storage.parseEndpoint(dc.target) catch {
        ui.printDeployResult(dc.app, dc.target, false, null, "invalid --target URL", color);
        std.process.exit(1);
    };
    if (ep.use_tls) {
        ui.printDeployResult(dc.app, dc.target, false, null, "use http:// target (or local tunnel)", color);
        std.process.exit(1);
    }

    const addr = storage.resolveHostPort(ep.host, ep.port) catch {
        ui.printDeployResult(dc.app, dc.target, false, null, "could not resolve target host", color);
        std.process.exit(1);
    };
    const stream = addr.connect(io, .{ .mode = .stream }) catch {
        ui.printDeployResult(dc.app, dc.target, false, null, "could not connect to target", color);
        std.process.exit(1);
    };
    defer stream.close(io);

    var req_buf: [2048]u8 = undefined;
    const req = if (dc.token) |tok|
        try std.fmt.bufPrint(
            &req_buf,
            "POST /_eggs/deploy?app={s}&entry={s} HTTP/1.1\r\nHost: {s}:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            .{ dc.app, dc.entry, ep.host, ep.port, tok },
        )
    else
        try std.fmt.bufPrint(
            &req_buf,
            "POST /_eggs/deploy?app={s}&entry={s} HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            .{ dc.app, dc.entry, ep.host, ep.port },
        );

    var wbuf: [2048]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(req);
    try w.interface.flush();

    var rbuf: [2048]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var resp_buf: [4096]u8 = undefined;
    var total: usize = 0;
    while (total < resp_buf.len) {
        const n = r.interface.readSliceShort(resp_buf[total..]) catch break;
        if (n == 0) break;
        total += n;
    }

    const raw = resp_buf[0..total];
    const body = if (std.mem.indexOf(u8, raw, "\r\n\r\n")) |sep| raw[sep + 4 ..] else raw;
    const status_code = parseStatusCode(raw);
    const ok = status_code != null and status_code.? == 200;
    ui.printDeployResult(dc.app, dc.target, ok, status_code, body, color);
    if (!ok) {
        std.process.exit(1);
    }
}

fn failUpgrade(color: bool, comptime fmt: []const u8, args: anytype) noreturn {
    const red = if (color) "\x1b[1;31m" else "";
    const rst = if (color) "\x1b[0m" else "";
    std.debug.print("{s}error:{s} " ++ fmt ++ "\n", .{ red, rst } ++ args);
    std.process.exit(1);
}

fn downloadFile(io: std.Io, url: []const u8, dst_path: []const u8) !bool {
    var child = std.process.spawn(io, .{
        .argv = &.{ "curl", "-fSL", "--connect-timeout", "10", "--max-time", "120", "-o", dst_path, url },
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch return error.CurlSpawnFailed;
    var reaped = false;
    defer if (!reaped) child.kill(io);
    const term = try child.wait(io);
    reaped = true;
    return term == .exited and term.exited == 0;
}

fn runUpgrade(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    const color = ui.colorEnabled(ui.isStderrTty());
    const green = if (color) "\x1b[32m" else "";
    const dim = if (color) "\x1b[2m" else "";
    const rst = if (color) "\x1b[0m" else "";

    const env_pk: ?[]const u8 = if (std.c.getenv("EGGS_RELEASE_PUBKEY")) |p| std.mem.span(p) else null;
    var bad_arg: ?[]const u8 = null;
    const ua = upgrade.parseUpgradeArgs(args, env_pk, &bad_arg) catch |err| {
        const msg = switch (err) {
            error.UnknownFlag => "unknown flag",
            error.MissingValue => "missing value for",
            error.MissingPubkey => "--require-sig requires --pubkey <64-hex> or EGGS_RELEASE_PUBKEY",
            error.TooManyArgs => "too many arguments",
        };
        if (bad_arg) |arg| {
            std.debug.print("{s}error:{s} {s} '{s}'\n", .{ if (color) "\x1b[1;31m" else "", rst, msg, arg });
        } else {
            std.debug.print("{s}error:{s} {s}\n", .{ if (color) "\x1b[1;31m" else "", rst, msg });
        }
        std.debug.print("{s}hint:{s}  run 'eggs upgrade --help' to see available options\n", .{ dim, rst });
        std.process.exit(1);
    };
    if (ua.show_help) {
        std.debug.print(
            "Usage: eggs upgrade [--check] [--require-sig] [--pubkey <64-hex>]\n\n" ++
                "Options:\n" ++
                "  --check               Check for updates without installing\n" ++
                "  --require-sig         Require Ed25519 signature (sha256sums.txt.sig)\n" ++
                "  --pubkey <64-hex>     Ed25519 public key (or set EGGS_RELEASE_PUBKEY)\n" ++
                "  -h, --help            Show this help\n",
            .{},
        );
        return;
    }

    const repo: []const u8 = if (std.c.getenv("EGGS_REPO")) |r| std.mem.span(r) else upgrade.DEFAULT_REPO;
    if (!upgrade.isValidRepo(repo)) failUpgrade(color, "invalid EGGS_REPO value '{s}'", .{repo});

    var api_buf: [upgrade.MAX_URL_BYTES]u8 = undefined;
    const api_url = upgrade.formatApiUrl(repo, &api_buf) catch failUpgrade(color, "release API URL too long", .{});

    const out = std.process.run(allocator, io, .{
        .argv = &.{ "curl", "-fsSL", "--connect-timeout", "10", "--max-time", "30", api_url },
    }) catch failUpgrade(color, "curl failed (is curl installed?)", .{});
    defer allocator.free(out.stdout);
    defer allocator.free(out.stderr);

    if (out.term != .exited or out.term.exited != 0) {
        if (std.mem.indexOf(u8, out.stderr, "404") != null) {
            failUpgrade(color, "no releases published for {s}", .{repo});
        }
        const err_txt = std.mem.trim(u8, out.stderr, " \r\n\t");
        if (err_txt.len > 0) failUpgrade(color, "{s}", .{err_txt});
        failUpgrade(color, "failed to query latest release for {s}", .{repo});
    }

    const latest = upgrade.parseTagName(out.stdout) orelse failUpgrade(color, "no valid release tag found for {s}", .{repo});
    const cur_v = upgrade.parseSemver(eggcfg.version) orelse failUpgrade(color, "current version '{s}' is not semver", .{eggcfg.version});
    const lat_v = upgrade.parseSemver(latest) orelse failUpgrade(color, "latest version '{s}' is not semver", .{latest});

    if (upgrade.compareSemver(cur_v, lat_v) != .lt) {
        std.debug.print("{s}✓{s} eggs {s} is up to date\n", .{ green, rst, eggcfg.version });
        return;
    }

    std.debug.print("update available: {s} → {s}\n", .{ eggcfg.version, latest });
    if (ua.check_only) return;

    var asset_buf: [64]u8 = undefined;
    const asset = upgrade.formatAssetName(builtin.os.tag, builtin.cpu.arch, eggcfg.io_uring, &asset_buf) catch
        failUpgrade(color, "unsupported platform: {s}-{s}", .{ @tagName(builtin.os.tag), @tagName(builtin.cpu.arch) });

    var bin_url_buf: [upgrade.MAX_URL_BYTES]u8 = undefined;
    var sums_url_buf: [upgrade.MAX_URL_BYTES]u8 = undefined;
    var sig_url_buf: [upgrade.MAX_URL_BYTES]u8 = undefined;
    const urls = upgrade.formatDownloadUrls(repo, latest, asset, &bin_url_buf, &sums_url_buf, &sig_url_buf) catch
        failUpgrade(color, "download URL too long", .{});

    var self_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const self_path: ?[]const u8 = if (std.process.executablePath(io, &self_buf)) |n| self_buf[0..n] else |_| null;
    const home_env: ?[]const u8 = if (std.c.getenv("HOME")) |h| std.mem.span(h) else null;

    var dst_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const dst_path = upgrade.resolveInstallPath(self_path, home_env, &dst_buf) catch
        failUpgrade(color, "could not determine install path (set HOME)", .{});

    if (std.fs.path.dirname(dst_path)) |dir_path| {
        if (dir_path.len > 0) {
            std.Io.Dir.cwd().createDirPath(io, dir_path) catch |err|
                failUpgrade(color, "could not create '{s}': {s}", .{ dir_path, @errorName(err) });
        }
    }

    const pid = std.c.getpid();
    var dl_path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    var sums_path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    var sig_path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const dl_path = std.fmt.bufPrint(&dl_path_buf, "{s}.dl.{d}", .{ dst_path, pid }) catch failUpgrade(color, "install path too long", .{});
    const sums_path = std.fmt.bufPrint(&sums_path_buf, "{s}.sums.{d}", .{ dst_path, pid }) catch failUpgrade(color, "install path too long", .{});
    const sig_path = std.fmt.bufPrint(&sig_path_buf, "{s}.sig.{d}", .{ dst_path, pid }) catch failUpgrade(color, "install path too long", .{});
    defer std.Io.Dir.cwd().deleteFile(io, dl_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, sums_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, sig_path) catch {};

    const bin_ok = downloadFile(io, urls.binary, dl_path) catch failUpgrade(color, "cannot run curl", .{});
    if (!bin_ok) failUpgrade(color, "download failed ({s})", .{urls.binary});

    const sums_ok = downloadFile(io, urls.sums, sums_path) catch failUpgrade(color, "cannot run curl", .{});
    if (!sums_ok) failUpgrade(color, "checksum manifest download failed ({s}) — refusing to install unverified", .{urls.sums});

    const sums_bytes = std.Io.Dir.cwd().readFileAlloc(io, sums_path, allocator, .limited(upgrade.MAX_MANIFEST_BYTES)) catch
        failUpgrade(color, "cannot read checksum manifest", .{});
    defer allocator.free(sums_bytes);

    var sig_bytes: ?[]u8 = null;
    defer if (sig_bytes) |sb| allocator.free(sb);
    if (ua.pubkey_hex != null) {
        const sig_ok = downloadFile(io, urls.sig, sig_path) catch failUpgrade(color, "cannot run curl", .{});
        if (!sig_ok) failUpgrade(color, "signature download failed ({s}) — refusing to install unverified", .{urls.sig});
        sig_bytes = std.Io.Dir.cwd().readFileAlloc(io, sig_path, allocator, .limited(upgrade.MAX_SIG_BYTES)) catch
            failUpgrade(color, "cannot read manifest signature", .{});
    }

    const bin_bytes = std.Io.Dir.cwd().readFileAlloc(io, dl_path, allocator, .limited(upgrade.MAX_BINARY_BYTES)) catch
        failUpgrade(color, "cannot read downloaded binary", .{});
    defer allocator.free(bin_bytes);

    var got_hex: [64]u8 = undefined;
    upgrade.installVerifiedBinary(io, dst_path, bin_bytes, sums_bytes, asset, sig_bytes, ua.pubkey_hex, &got_hex) catch |err| {
        failUpgrade(color, "upgrade verification failed: {s}", .{@errorName(err)});
    };

    if (ua.pubkey_hex != null) {
        std.debug.print("{s}✓{s} verified Ed25519 manifest signature\n", .{ green, rst });
    }
    std.debug.print("{s}✓{s} verified sha256 {s}\n", .{ green, rst, &got_hex });
    std.debug.print("{s}✓{s} upgraded to {s} ({s}) at {s}\n", .{ green, rst, latest, asset, dst_path });
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(allocator);
    defer allocator.free(args);

    if (args.len > 1 and std.mem.eql(u8, args[1], "deploy")) {
        try runDeploy(init.io, args[2..]);
        return;
    }
    if (args.len > 1 and std.mem.eql(u8, args[1], "upgrade")) {
        try runUpgrade(allocator, init.io, args[2..]);
        return;
    }
    if (args.len > 1 and std.mem.eql(u8, args[1], "version")) {
        ui.printVersion(init.io);
        return;
    }

    const tty_color = ui.colorEnabled(ui.isStderrTty());
    var bad_arg: ?[]const u8 = null;
    var cfg = config.parseArgsDiag(args, &bad_arg) catch |err| {
        ui.printArgError("eggs", err, bad_arg, tty_color);
        std.process.exit(1);
    };
    if (cfg.show_help) {
        ui.printUsage(tty_color);
        return;
    }
    if (cfg.show_version) {
        ui.printVersion(init.io);
        return;
    }

    var ff_bin_buf: [config.MAX_PATH_BYTES]u8 = @splat(0);
    var old_ff_ver: runtime_assets.FfVersion = .{ .major = 0, .minor = 0, .patch = 0 };
    const resolved_ff = runtime_assets.resolveFfBin(init.io, cfg.ff_bin, cfg.ff_bin_explicit, cfg.data_dir, &ff_bin_buf, &old_ff_ver) catch |err| {
        const display_path = if (err == error.FfVersionTooOld) blk: {
            const len = std.mem.indexOfScalar(u8, &ff_bin_buf, 0) orelse ff_bin_buf.len;
            break :blk if (len > 0) ff_bin_buf[0..len] else cfg.ff_bin;
        } else cfg.ff_bin;
        const ver_opt: ?runtime_assets.FfVersion = if (err == error.FfVersionTooOld) old_ff_ver else null;
        ui.printFfResolveError(err, display_path, cfg.ff_bin_explicit, ver_opt, tty_color);
        std.process.exit(1);
    };
    cfg.ff_bin = resolved_ff.path;

    log.configure(cfg.log_format);
    installSignals();

    const srv = try server_mod.Server.create(allocator, init.io, cfg, &g_stop);
    defer srv.destroy();

    if (log.isPretty()) {
        var banner_buf: [512]u8 = undefined;
        const banner = ui.formatBanner(&banner_buf, cfg, @tagName(xev.backend), log.isColor());
        std.debug.print("{s}", .{banner});
    } else {
        log.emit(
            cfg.node_id,
            "daemon_start",
            "default",
            "-",
            "\"listen\":\"{s}:{d}\",\"idle_ms\":{d},\"backup_ms\":{d}",
            .{ cfg.host, cfg.port, cfg.idle_timeout_ms, cfg.backup_interval_ms },
        );
    }

    try srv.run();
    if (log.isPretty()) {
        var stop_buf: [256]u8 = undefined;
        const stop_line = ui.formatShutdown(&stop_buf, srv.eggs.spawns_total, srv.eggs.crashes_total, log.isColor());
        std.debug.print("{s}", .{stop_line});
    } else {
        log.emit(cfg.node_id, "daemon_stop", "default", "-", "", .{});
    }
}
