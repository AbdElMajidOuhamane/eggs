//! Entry point for the `eggs` daemon and `eggs deploy` CLI command.

const std = @import("std");
const builtin = @import("builtin");
const config = @import("core/config.zig");
const log = @import("core/log.zig");
const ui = @import("core/ui.zig");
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

    const addr = try std.Io.net.IpAddress.resolve(io, ep.host, ep.port);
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

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(allocator);
    defer allocator.free(args);

    if (args.len > 1 and std.mem.eql(u8, args[1], "deploy")) {
        try runDeploy(init.io, args[2..]);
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
    const resolved_ff = runtime_assets.resolveFfBin(init.io, cfg.ff_bin, cfg.ff_bin_explicit, &ff_bin_buf, &old_ff_ver) catch |err| {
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
