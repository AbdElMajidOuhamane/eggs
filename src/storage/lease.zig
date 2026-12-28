//! Per-egg directory layout and monotonic epoch-fenced lease persistence.
//! Default app: `<data_dir>/eggs/<egg_id>/`
//! Named app:   `<data_dir>/apps/<app_name>/eggs/<egg_id>/`

const std = @import("std");
const assert = std.debug.assert;
const config = @import("../core/config.zig");
const http = @import("../net/http.zig");

pub const Paths = struct {
    egg_dir: []const u8,
    db_path: []const u8,
};

pub const Lease = struct {
    epoch: u64,
    owner_pid: i32,
};

pub fn checkStorageQuota(
    io: std.Io,
    data_dir: []const u8,
    app_name: []const u8,
    egg_id: []const u8,
    max_stored_eggs: u32,
) !void {
    if (max_stored_eggs == 0) return;
    assert(data_dir.len > 0);
    assert(http.isValidAppName(app_name));
    assert(http.isValidEggId(egg_id));

    var app_dir_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const app_dir = if (std.mem.eql(u8, app_name, "default"))
        try std.fmt.bufPrint(&app_dir_buf, "{s}/eggs", .{data_dir})
    else
        try std.fmt.bufPrint(&app_dir_buf, "{s}/apps/{s}/eggs", .{ data_dir, app_name });

    var existing_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const existing_path = try std.fmt.bufPrint(&existing_buf, "{s}/{s}", .{ app_dir, egg_id });
    if (std.Io.Dir.cwd().statFile(io, existing_path, .{})) |_| {
        return;
    } else |_| {}

    var dir = std.Io.Dir.cwd().openDir(io, app_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    var count: u32 = 0;
    while (count < max_stored_eggs) {
        const entry = (it.next(io) catch break) orelse break;
        if (entry.kind == .directory) {
            count += 1;
        }
    }
    if (count >= max_stored_eggs) return error.StorageQuotaExceeded;
}

pub fn prepareEggDir(
    io: std.Io,
    data_dir: []const u8,
    app_name: []const u8,
    egg_id: []const u8,
    out_dir: *[config.MAX_PATH_BYTES]u8,
    out_db: *[config.MAX_PATH_BYTES]u8,
) !Paths {
    assert(data_dir.len > 0);
    assert(http.isValidAppName(app_name));
    assert(http.isValidEggId(egg_id));

    const dir_slice = if (std.mem.eql(u8, app_name, "default"))
        try std.fmt.bufPrint(out_dir, "{s}/eggs/{s}", .{ data_dir, egg_id })
    else
        try std.fmt.bufPrint(out_dir, "{s}/apps/{s}/eggs/{s}", .{ data_dir, app_name, egg_id });

    try std.Io.Dir.cwd().createDirPath(io, dir_slice);

    const db_slice = try std.fmt.bufPrint(out_db, "{s}/egg.db", .{dir_slice});
    return .{
        .egg_dir = dir_slice,
        .db_path = db_slice,
    };
}

pub fn acquireLease(
    io: std.Io,
    egg_dir: []const u8,
    owner_pid: i32,
    now_ms: i64,
) !Lease {
    assert(egg_dir.len > 0);
    assert(owner_pid > 0);

    var lease_path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    var tmp_path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const lease_path = try std.fmt.bufPrint(&lease_path_buf, "{s}/lease.txt", .{egg_dir});
    const tmp_path = try std.fmt.bufPrint(&tmp_path_buf, "{s}/lease.txt.tmp", .{egg_dir});

    var prev_epoch: u64 = 0;
    if (std.Io.Dir.cwd().openFile(io, lease_path, .{})) |file| {
        defer file.close(io);
        var buf: [256]u8 = undefined;
        var r = file.reader(io, &buf);
        const n = r.interface.readSliceShort(&buf) catch 0;
        prev_epoch = parseEpoch(buf[0..n]);
    } else |_| {}

    const next_epoch = prev_epoch + 1;
    var payload_buf: [256]u8 = undefined;
    const payload = try std.fmt.bufPrint(
        &payload_buf,
        "epoch={d}\npid={d}\nacquired_ms={d}\nstate=active\n",
        .{ next_epoch, owner_pid, now_ms },
    );

    {
        const tmp_file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true });
        defer tmp_file.close(io);
        try tmp_file.writeStreamingAll(io, payload);
    }

    try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), lease_path, io);

    assert(next_epoch > prev_epoch);
    return .{
        .epoch = next_epoch,
        .owner_pid = owner_pid,
    };
}

pub fn releaseLease(io: std.Io, egg_dir: []const u8, epoch: u64, now_ms: i64) void {
    if (egg_dir.len == 0 or epoch == 0) return;

    var lease_path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    var tmp_path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const lease_path = std.fmt.bufPrint(&lease_path_buf, "{s}/lease.txt", .{egg_dir}) catch return;
    const tmp_path = std.fmt.bufPrint(&tmp_path_buf, "{s}/lease.txt.tmp", .{egg_dir}) catch return;

    var payload_buf: [256]u8 = undefined;
    const payload = std.fmt.bufPrint(
        &payload_buf,
        "epoch={d}\npid=0\nreleased_ms={d}\nstate=hibernated\n",
        .{ epoch, now_ms },
    ) catch return;

    const tmp_file = std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true }) catch return;
    tmp_file.writeStreamingAll(io, payload) catch {
        tmp_file.close(io);
        return;
    };
    tmp_file.close(io);
    std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), lease_path, io) catch {};
}

fn parseEpoch(text: []const u8) u64 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "epoch=")) {
            return std.fmt.parseInt(u64, std.mem.trim(u8, line["epoch=".len..], " \r\t"), 10) catch 0;
        }
    }
    return 0;
}

test "lease monotonic epoch acquire and release" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tmp_root = "/tmp/eggs-lease-test";
    std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};

    var dir_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    var db_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const paths = try prepareEggDir(io, tmp_root, "default", "alpha", &dir_buf, &db_buf);
    try std.testing.expectEqualStrings("/tmp/eggs-lease-test/eggs/alpha", paths.egg_dir);
    try std.testing.expectEqualStrings("/tmp/eggs-lease-test/eggs/alpha/egg.db", paths.db_path);

    const app_paths = try prepareEggDir(io, tmp_root, "chat", "room1", &dir_buf, &db_buf);
    try std.testing.expectEqualStrings("/tmp/eggs-lease-test/apps/chat/eggs/room1", app_paths.egg_dir);

    const l1 = try acquireLease(io, paths.egg_dir, 1234, 100);
    try std.testing.expectEqual(@as(u64, 1), l1.epoch);

    releaseLease(io, paths.egg_dir, l1.epoch, 200);

    const l2 = try acquireLease(io, paths.egg_dir, 5678, 300);
    try std.testing.expectEqual(@as(u64, 2), l2.epoch);

    try checkStorageQuota(io, tmp_root, "default", "alpha", 1);
    try std.testing.expectError(error.StorageQuotaExceeded, checkStorageQuota(io, tmp_root, "default", "beta", 1));
    try checkStorageQuota(io, tmp_root, "default", "beta", 2);
}
