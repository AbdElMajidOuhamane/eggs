//! Entry point for the `eggs` daemon and `eggs deploy` CLI command.

const std = @import("std");
const builtin = @import("builtin");
const config = @import("core/config.zig");
const log = @import("core/log.zig");
const server_mod = @import("net/server.zig");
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

fn runDeploy(io: std.Io, args: []const []const u8) !void {
    const dc = config.parseDeployArgs(args) catch |err| {
        std.debug.print("eggs deploy: argument error ({s})\n", .{@errorName(err)});
        config.printUsage();
        std.process.exit(1);
    };
    if (dc.show_help) {
        config.printUsage();
        return;
    }

    const ep = storage.parseEndpoint(dc.target) catch {
        std.debug.print("eggs deploy: invalid --target URL '{s}'\n", .{dc.target});
        std.process.exit(1);
    };
    if (ep.use_tls) {
        std.debug.print("eggs deploy: use http:// target (or local tunnel)\n", .{});
        std.process.exit(1);
    }

    const addr = try std.Io.net.IpAddress.resolve(io, ep.host, ep.port);
    const stream = try addr.connect(io, .{ .mode = .stream });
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
    if (std.mem.indexOf(u8, raw, "\r\n\r\n")) |sep| {
        std.debug.print("{s}\n", .{raw[sep + 4 ..]});
    } else {
        std.debug.print("{s}\n", .{raw});
    }
    if (std.mem.indexOf(u8, raw, " 200 ") == null) {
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

    const cfg = config.parseArgs(args) catch |err| {
        std.debug.print("eggs: argument error ({s})\n", .{@errorName(err)});
        config.printUsage();
        std.process.exit(1);
    };
    if (cfg.show_help) {
        config.printUsage();
        return;
    }

    installSignals();

    const srv = try server_mod.Server.create(allocator, init.io, cfg, &g_stop);
    defer srv.destroy();

    log.emit(
        cfg.node_id,
        "daemon_start",
        "default",
        "-",
        "\"listen\":\"{s}:{d}\",\"idle_ms\":{d},\"backup_ms\":{d}",
        .{ cfg.host, cfg.port, cfg.idle_timeout_ms, cfg.backup_interval_ms },
    );

    try srv.run();
    log.emit(cfg.node_id, "daemon_stop", "default", "-", "", .{});
}
