//! Entry point for the `eggs` daemon.

const std = @import("std");
const builtin = @import("builtin");
const config = @import("core/config.zig");
const server_mod = @import("net/server.zig");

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

    // Ignore SIGPIPE so closed client/egg sockets never kill the daemon.
    const ign: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &ign, null);
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(allocator);
    defer allocator.free(args);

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

    std.debug.print(
        "eggs: listening on http://{s}:{d} (entry={s}, data_dir={s}, idle_ms={d})\n",
        .{ cfg.host, cfg.port, cfg.entry_path, cfg.data_dir, cfg.idle_timeout_ms },
    );

    try srv.run();
    std.debug.print("eggs: shutting down cleanly\n", .{});
}
