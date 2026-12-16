//! Zero-allocation HTTP/1.1 request parser, multi-app router, WebSocket detector, and forwarder.

const std = @import("std");
const assert = std.debug.assert;
const config = @import("../core/config.zig");

pub const Route = union(enum) {
    health,
    stats,
    list,
    hibernate: struct {
        app_name: []const u8,
        id: []const u8,
    },
    alarm_set: struct {
        app_name: []const u8,
        id: []const u8,
        query: []const u8,
    },
    alarm_cancel: struct {
        app_name: []const u8,
        id: []const u8,
    },
    egg: struct {
        app_name: []const u8,
        id: []const u8,
        forward_path: []const u8,
    },
    not_found,
};

pub const ParsedRequest = struct {
    method: []const u8,
    target: []const u8,
    header_end: usize,
    content_length: usize,
    body_in_head: usize,
    keep_alive: bool,
    is_websocket: bool,
    egg_id_header: ?[]const u8,
    egg_app_header: ?[]const u8,
    route: Route,
};

pub const ParseResult = union(enum) {
    incomplete,
    invalid,
    payload_too_large,
    ok: ParsedRequest,
};

pub fn isValidEggId(id: []const u8) bool {
    return config.isValidName(id, config.MAX_EGG_ID_LEN);
}

pub fn isValidAppName(name: []const u8) bool {
    return config.isValidName(name, config.MAX_APP_NAME_LEN);
}

pub fn parseRequest(buf: []const u8) ParseResult {
    const header_sep = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse return .incomplete;
    const header_end = header_sep + 4;
    const head = buf[0..header_sep];

    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return .invalid;
    const req_line = head[0..line_end];

    const sp1 = std.mem.indexOfScalar(u8, req_line, ' ') orelse return .invalid;
    const method = req_line[0..sp1];
    if (method.len == 0) return .invalid;

    const rest = req_line[sp1 + 1 ..];
    const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse return .invalid;
    const target = rest[0..sp2];
    const version = rest[sp2 + 1 ..];
    if (target.len == 0 or !std.mem.startsWith(u8, version, "HTTP/1.")) return .invalid;

    var content_length: usize = 0;
    var keep_alive = std.mem.eql(u8, version, "HTTP/1.1");
    var is_websocket = false;
    var egg_id_header: ?[]const u8 = null;
    var egg_app_header: ?[]const u8 = null;

    var pos: usize = line_end + 2;
    while (pos < head.len) {
        const next_rel = std.mem.indexOf(u8, head[pos..], "\r\n");
        const line = if (next_rel) |rel| head[pos .. pos + rel] else head[pos..];
        pos += if (next_rel) |rel| rel + 2 else head.len - pos;

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return .invalid;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");

        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_length = std.fmt.parseInt(usize, value, 10) catch return .invalid;
        } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
            if (std.ascii.eqlIgnoreCase(value, "close")) {
                keep_alive = false;
            } else if (std.ascii.eqlIgnoreCase(value, "keep-alive")) {
                keep_alive = true;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "upgrade")) {
            if (std.ascii.eqlIgnoreCase(value, "websocket")) {
                is_websocket = true;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "x-egg-id")) {
            egg_id_header = value;
        } else if (std.ascii.eqlIgnoreCase(name, "x-egg-app")) {
            egg_app_header = value;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (std.ascii.eqlIgnoreCase(value, "chunked")) return .invalid;
        }
    }

    if (content_length > config.MAX_REQ_BODY_BYTES) return .payload_too_large;

    const avail_body = buf.len - header_end;
    const body_in_head = @min(avail_body, content_length);
    const route = matchRoute(method, target, egg_id_header, egg_app_header);

    // Control routes require their tiny body (if any) to be complete in the head buffer.
    switch (route) {
        .health, .stats, .list, .hibernate, .alarm_set, .alarm_cancel, .not_found => {
            if (avail_body < content_length) return .incomplete;
        },
        .egg => {},
    }

    return .{ .ok = .{
        .method = method,
        .target = target,
        .header_end = header_end,
        .content_length = content_length,
        .body_in_head = body_in_head,
        .keep_alive = keep_alive,
        .is_websocket = is_websocket,
        .egg_id_header = egg_id_header,
        .egg_app_header = egg_app_header,
        .route = route,
    } };
}

fn matchRoute(
    method: []const u8,
    target: []const u8,
    egg_id_header: ?[]const u8,
    egg_app_header: ?[]const u8,
) Route {
    const qmark = std.mem.indexOfScalar(u8, target, '?');
    const path = if (qmark) |q| target[0..q] else target;
    const query = if (qmark) |q| target[q + 1 ..] else "";

    if (std.mem.eql(u8, path, "/_eggs/health")) return .health;
    if (std.mem.eql(u8, path, "/_eggs/stats")) return .stats;
    if (std.mem.eql(u8, path, "/_eggs/list")) return .list;

    // Control: /_eggs/hibernate/<id> or /_eggs/apps/<app>/hibernate/<id>
    const hib_prefix = "/_eggs/hibernate/";
    if (std.mem.eql(u8, method, "POST") and std.mem.startsWith(u8, path, hib_prefix)) {
        const id = path[hib_prefix.len..];
        if (isValidEggId(id)) return .{ .hibernate = .{ .app_name = "default", .id = id } };
        return .not_found;
    }

    // Control: /_eggs/alarm/<id>?in_ms=...
    const alarm_prefix = "/_eggs/alarm/";
    if (std.mem.startsWith(u8, path, alarm_prefix)) {
        const id = path[alarm_prefix.len..];
        if (!isValidEggId(id)) return .not_found;
        if (std.mem.eql(u8, method, "POST")) {
            return .{ .alarm_set = .{ .app_name = "default", .id = id, .query = query } };
        }
        if (std.mem.eql(u8, method, "DELETE")) {
            return .{ .alarm_cancel = .{ .app_name = "default", .id = id } };
        }
        return .not_found;
    }

    // Control: /_eggs/apps/<app>/(hibernate|alarm)/<id>
    const ctrl_apps_prefix = "/_eggs/apps/";
    if (std.mem.startsWith(u8, path, ctrl_apps_prefix)) {
        const after_apps = path[ctrl_apps_prefix.len..];
        const s1 = std.mem.indexOfScalar(u8, after_apps, '/') orelse return .not_found;
        const app_name = after_apps[0..s1];
        if (!isValidAppName(app_name)) return .not_found;
        const rem = after_apps[s1 + 1 ..];
        if (std.mem.eql(u8, method, "POST") and std.mem.startsWith(u8, rem, "hibernate/")) {
            const id = rem["hibernate/".len..];
            if (isValidEggId(id)) return .{ .hibernate = .{ .app_name = app_name, .id = id } };
            return .not_found;
        }
        if (std.mem.startsWith(u8, rem, "alarm/")) {
            const id = rem["alarm/".len..];
            if (!isValidEggId(id)) return .not_found;
            if (std.mem.eql(u8, method, "POST")) {
                return .{ .alarm_set = .{ .app_name = app_name, .id = id, .query = query } };
            }
            if (std.mem.eql(u8, method, "DELETE")) {
                return .{ .alarm_cancel = .{ .app_name = app_name, .id = id } };
            }
        }
        return .not_found;
    }

    // Multi-app egg route: /apps/<app>/eggs/<id>[/...]
    const apps_prefix = "/apps/";
    if (std.mem.startsWith(u8, path, apps_prefix)) {
        const after_apps = path[apps_prefix.len..];
        const s1 = std.mem.indexOfScalar(u8, after_apps, '/') orelse return .not_found;
        const app_name = after_apps[0..s1];
        if (!isValidAppName(app_name)) return .not_found;
        const rem = after_apps[s1..];
        const eggs_seg = "/eggs/";
        if (!std.mem.startsWith(u8, rem, eggs_seg)) return .not_found;

        const after_id_start = apps_prefix.len + app_name.len + eggs_seg.len;
        const after_eggs = path[after_id_start..];
        const s2 = std.mem.indexOfScalar(u8, after_eggs, '/');
        const id = if (s2) |s| after_eggs[0..s] else after_eggs;
        if (!isValidEggId(id)) return .not_found;

        const rest_start = after_id_start + id.len;
        const forward_path = if (rest_start < target.len) target[rest_start..] else "/";
        return .{ .egg = .{
            .app_name = app_name,
            .id = id,
            .forward_path = forward_path,
        } };
    }

    // Default app egg route: /eggs/<id>[/...]
    const egg_prefix = "/eggs/";
    if (std.mem.startsWith(u8, path, egg_prefix)) {
        const after = path[egg_prefix.len..];
        const slash = std.mem.indexOfScalar(u8, after, '/');
        const id = if (slash) |s| after[0..s] else after;
        if (!isValidEggId(id)) return .not_found;

        const rest_start = egg_prefix.len + id.len;
        const forward_path = if (rest_start < target.len) target[rest_start..] else "/";
        return .{ .egg = .{
            .app_name = "default",
            .id = id,
            .forward_path = forward_path,
        } };
    }

    if (egg_id_header) |id| {
        if (isValidEggId(id)) {
            const app_name = egg_app_header orelse "default";
            if (!isValidAppName(app_name)) return .not_found;
            return .{ .egg = .{
                .app_name = app_name,
                .id = id,
                .forward_path = target,
            } };
        }
    }

    return .not_found;
}

/// Formats the forwarded HTTP/1.1 head + `body_in_head` bytes into `out`.
/// For WebSocket upgrades, preserves `Connection` and `Upgrade` headers.
/// For normal HTTP, forces `Connection: close`.
pub fn buildForwardRequest(
    out: []u8,
    req: ParsedRequest,
    raw_buf: []const u8,
) error{BufferTooSmall}!usize {
    const egg_route = switch (req.route) {
        .egg => |e| e,
        else => unreachable,
    };

    var pos: usize = 0;
    const head_line = std.fmt.bufPrint(
        out[pos..],
        "{s} {s} HTTP/1.1\r\n",
        .{ req.method, egg_route.forward_path },
    ) catch return error.BufferTooSmall;
    pos += head_line.len;

    const head = raw_buf[0 .. req.header_end - 4];
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse unreachable;
    var hpos: usize = line_end + 2;
    var has_egg_header = false;

    while (hpos < head.len) {
        const next_rel = std.mem.indexOf(u8, head[hpos..], "\r\n");
        const line = if (next_rel) |rel| head[hpos .. hpos + rel] else head[hpos..];
        hpos += if (next_rel) |rel| rel + 2 else head.len - hpos;

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (!req.is_websocket and std.ascii.eqlIgnoreCase(name, "connection")) continue;
        if (std.ascii.eqlIgnoreCase(name, "x-egg-id")) has_egg_header = true;

        if (pos + line.len + 2 > out.len) return error.BufferTooSmall;
        @memcpy(out[pos .. pos + line.len], line);
        pos += line.len;
        out[pos] = '\r';
        out[pos + 1] = '\n';
        pos += 2;
    }

    if (!has_egg_header) {
        const hdr = std.fmt.bufPrint(out[pos..], "X-Egg-Id: {s}\r\n", .{egg_route.id}) catch
            return error.BufferTooSmall;
        pos += hdr.len;
    }

    if (!req.is_websocket) {
        const conn_hdr = "Connection: close\r\n";
        if (pos + conn_hdr.len > out.len) return error.BufferTooSmall;
        @memcpy(out[pos .. pos + conn_hdr.len], conn_hdr);
        pos += conn_hdr.len;
    }

    if (pos + 2 + req.body_in_head > out.len) return error.BufferTooSmall;
    out[pos] = '\r';
    out[pos + 1] = '\n';
    pos += 2;

    if (req.body_in_head > 0) {
        const body = raw_buf[req.header_end .. req.header_end + req.body_in_head];
        @memcpy(out[pos .. pos + req.body_in_head], body);
        pos += req.body_in_head;
    }

    assert(pos <= out.len);
    return pos;
}

pub fn writeJsonResponse(
    out: []u8,
    status_code: u16,
    reason: []const u8,
    body: []const u8,
) error{BufferTooSmall}!usize {
    const res = std.fmt.bufPrint(
        out,
        "HTTP/1.1 {d} {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ status_code, reason, body.len, body },
    ) catch return error.BufferTooSmall;
    return res.len;
}

test "parseRequest multi-app, websocket, alarm, and large body" {
    const req1 = "POST /apps/chat/eggs/room-1/send?x=1 HTTP/1.1\r\nHost: localhost\r\nContent-Length: 200000\r\n\r\nhello";
    switch (parseRequest(req1)) {
        .ok => |p| {
            try std.testing.expectEqual(@as(usize, 200000), p.content_length);
            try std.testing.expectEqual(@as(usize, 5), p.body_in_head);
            switch (p.route) {
                .egg => |e| {
                    try std.testing.expectEqualStrings("chat", e.app_name);
                    try std.testing.expectEqualStrings("room-1", e.id);
                    try std.testing.expectEqualStrings("/send?x=1", e.forward_path);
                },
                else => return error.UnexpectedRoute,
            }
        },
        else => return error.ExpectedOk,
    }

    const ws_req = "GET /apps/chat/eggs/room-1/ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n";
    switch (parseRequest(ws_req)) {
        .ok => |p| {
            try std.testing.expect(p.is_websocket);
            var out: [1024]u8 = undefined;
            const n = try buildForwardRequest(&out, p, ws_req);
            try std.testing.expect(std.mem.indexOf(u8, out[0..n], "Connection: Upgrade\r\n") != null);
            try std.testing.expect(std.mem.indexOf(u8, out[0..n], "Upgrade: websocket\r\n") != null);
        },
        else => return error.ExpectedOk,
    }

    const alarm_req = "POST /_eggs/alarm/alpha?in_ms=500 HTTP/1.1\r\nHost: localhost\r\n\r\n";
    switch (parseRequest(alarm_req)) {
        .ok => |p| switch (p.route) {
            .alarm_set => |a| {
                try std.testing.expectEqualStrings("default", a.app_name);
                try std.testing.expectEqualStrings("alpha", a.id);
                try std.testing.expectEqualStrings("in_ms=500", a.query);
            },
            else => return error.UnexpectedRoute,
        },
        else => return error.ExpectedOk,
    }
}
