//! Zero-allocation HTTP/1.1 request parser, multi-app router, WebSocket detector, and forwarder.

const std = @import("std");
const assert = std.debug.assert;
const config = @import("../core/config.zig");

pub const Route = union(enum) {
    health,
    stats,
    metrics,
    list,
    deploy: []const u8,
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
    migrate: struct {
        app_name: []const u8,
        id: []const u8,
        query: []const u8,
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
    is_websocket: bool = false,
    wants_sse: bool = false,
    ws_key: ?[]const u8 = null,
    forwarded: bool,
    has_origin: bool = false,
    cross_site_fetch: bool = false,
    auth_bearer: ?[]const u8,
    egg_id_header: ?[]const u8,
    egg_app_header: ?[]const u8,
    region_hint: ?[]const u8 = null,
    route: Route,
};

pub const ParseResult = union(enum) {
    incomplete,
    invalid,
    payload_too_large,
    ok: ParsedRequest,
};

pub const ParsedResponseHead = struct {
    status_code: u16,
    header_end: usize,
    content_length: ?usize,
    chunked: bool,
    connection_close: bool,
    is_sse: bool,
};

pub const ResponseHeadResult = union(enum) {
    incomplete,
    invalid,
    ok: ParsedResponseHead,
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn hasConnectionToken(value: []const u8, token: []const u8) bool {
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |part| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, part, " \t"), token)) return true;
    }
    return false;
}

pub fn parseResponseHead(buf: []const u8, is_head_request: bool) ResponseHeadResult {
    const header_sep = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse return .incomplete;
    const header_end = header_sep + 4;
    const head = buf[0..header_sep];

    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse head.len;
    const status_line = head[0..line_end];
    if (!std.mem.startsWith(u8, status_line, "HTTP/1.")) return .invalid;
    const sp1 = std.mem.indexOfScalar(u8, status_line, ' ') orelse return .invalid;
    const after_sp1 = status_line[sp1 + 1 ..];
    const sp2 = std.mem.indexOfScalar(u8, after_sp1, ' ') orelse after_sp1.len;
    if (sp2 != 3) return .invalid;
    const status_code = std.fmt.parseInt(u16, after_sp1[0..3], 10) catch return .invalid;
    if (status_code < 100 or status_code > 599) return .invalid;

    var content_length: ?usize = null;
    var seen_cl = false;
    var chunked = false;
    var connection_close = std.mem.startsWith(u8, status_line, "HTTP/1.0");
    var is_sse = false;

    var pos: usize = if (line_end < head.len) line_end + 2 else head.len;
    while (pos < head.len) {
        const next_rel = std.mem.indexOf(u8, head[pos..], "\r\n");
        const line = if (next_rel) |rel| head[pos .. pos + rel] else head[pos..];
        pos += if (next_rel) |rel| rel + 2 else head.len - pos;

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return .invalid;
        const name = line[0..colon];
        if (!isValidHeaderName(name)) return .invalid;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (!isValidHeaderValue(value)) return .invalid;

        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            if (seen_cl) return .invalid;
            seen_cl = true;
            content_length = std.fmt.parseInt(usize, value, 10) catch return .invalid;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (value.len > 0) chunked = true;
        } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
            if (hasConnectionToken(value, "close")) {
                connection_close = true;
            } else if (hasConnectionToken(value, "keep-alive")) {
                connection_close = false;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
            if (containsIgnoreCase(value, "text/event-stream")) is_sse = true;
        }
    }

    if (chunked) {
        content_length = null;
    } else if (is_head_request or (status_code >= 100 and status_code < 200) or status_code == 204 or status_code == 304) {
        content_length = 0;
    }

    assert(header_end <= buf.len);
    assert(!chunked or content_length == null);
    return .{ .ok = .{
        .status_code = status_code,
        .header_end = header_end,
        .content_length = content_length,
        .chunked = chunked,
        .connection_close = connection_close,
        .is_sse = is_sse,
    } };
}

pub fn isValidEggId(id: []const u8) bool {
    return config.isValidName(id, config.MAX_EGG_ID_LEN);
}

pub fn isValidAppName(name: []const u8) bool {
    return config.isValidName(name, config.MAX_APP_NAME_LEN);
}

const HeaderState = struct {
    content_length: usize = 0,
    seen_content_length: bool = false,
    keep_alive: bool,
    is_websocket: bool = false,
    wants_sse: bool = false,
    ws_key: ?[]const u8 = null,
    forwarded: bool = false,
    has_origin: bool = false,
    cross_site_fetch: bool = false,
    auth_bearer: ?[]const u8 = null,
    egg_id_header: ?[]const u8 = null,
    egg_app_header: ?[]const u8 = null,
    region_hint: ?[]const u8 = null,
};

fn isValidHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        const ok = switch (c) {
            '0'...'9', 'a'...'z', 'A'...'Z', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
            else => false,
        };
        if (!ok) return false;
    }
    return true;
}

fn isValidHeaderValue(val: []const u8) bool {
    for (val) |c| {
        if (c == '\t') continue;
        if (c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

fn isValidMethod(method: []const u8) bool {
    if (method.len == 0 or method.len > 32) return false;
    return isValidHeaderName(method);
}

fn hexDigitValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn percentDecodeBounded(input: []const u8, out: []u8) ?[]const u8 {
    var i: usize = 0;
    var w: usize = 0;
    while (i < input.len) {
        if (w >= out.len) return null;
        if (input[i] == '%') {
            if (i + 2 >= input.len) return null;
            const hi = hexDigitValue(input[i + 1]) orelse return null;
            const lo = hexDigitValue(input[i + 2]) orelse return null;
            out[w] = (hi << 4) | lo;
            i += 3;
        } else {
            out[w] = input[i];
            i += 1;
        }
        w += 1;
    }
    return out[0..w];
}

fn isValidRequestTarget(target: []const u8) bool {
    if (target.len == 0 or target[0] != '/') return false;
    for (target) |c| {
        if (c < 0x21 or c >= 0x7f) return false;
    }
    const q = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    const raw_path = target[0..q];
    var it = std.mem.splitScalar(u8, raw_path, '/');
    var dec_buf: [128]u8 = undefined;
    var segs: usize = 0;
    while (it.next()) |seg| {
        segs += 1;
        if (segs > 256) return false;
        if (std.mem.eql(u8, seg, "..")) return false;
        if (std.mem.indexOfScalar(u8, seg, '%') != null) {
            const dec = percentDecodeBounded(seg, &dec_buf) orelse return false;
            for (dec) |dc| {
                if (dc == 0 or dc < 0x20 or dc == 0x7f) return false;
            }
            if (std.mem.eql(u8, dec, "..")) return false;
        }
    }
    return true;
}

fn isInternalPath(path: []const u8) bool {
    const q = std.mem.indexOfScalar(u8, path, '?') orelse path.len;
    const raw = path[0..q];
    var dec_buf: [128]u8 = undefined;
    const decoded = if (std.mem.indexOfScalar(u8, raw, '%') != null)
        percentDecodeBounded(raw, &dec_buf) orelse return true
    else
        raw;

    var start: usize = 0;
    while (start + 1 < decoded.len and decoded[start] == '/' and decoded[start + 1] == '/') : (start += 1) {}
    const norm = decoded[start..];
    if (norm.len < "/__eggs".len) return false;
    if (!std.ascii.eqlIgnoreCase(norm[0.."/__eggs".len], "/__eggs")) return false;
    return norm.len == "/__eggs".len or norm["/__eggs".len] == '/';
}

fn parseHeaderLine(line: []const u8, st: *HeaderState) bool {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return false;
    const name = line[0..colon];
    if (!isValidHeaderName(name)) return false;
    const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
    if (!isValidHeaderValue(value)) return false;

    if (std.ascii.eqlIgnoreCase(name, "content-length")) {
        if (st.seen_content_length) return false;
        st.seen_content_length = true;
        st.content_length = std.fmt.parseInt(usize, value, 10) catch return false;
    } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
        if (std.ascii.eqlIgnoreCase(value, "close")) {
            st.keep_alive = false;
        } else if (std.ascii.eqlIgnoreCase(value, "keep-alive")) {
            st.keep_alive = true;
        }
    } else if (std.ascii.eqlIgnoreCase(name, "upgrade")) {
        if (std.ascii.eqlIgnoreCase(value, "websocket")) st.is_websocket = true;
    } else if (std.ascii.eqlIgnoreCase(name, "sec-websocket-key")) {
        if (value.len > 0) st.ws_key = value;
    } else if (std.ascii.eqlIgnoreCase(name, "accept")) {
        if (std.mem.indexOf(u8, value, "text/event-stream") != null) st.wants_sse = true;
    } else if (std.ascii.eqlIgnoreCase(name, "x-eggs-forwarded")) {
        if (std.mem.eql(u8, value, "1")) st.forwarded = true;
    } else if (std.ascii.eqlIgnoreCase(name, "origin")) {
        if (value.len > 0) st.has_origin = true;
    } else if (std.ascii.eqlIgnoreCase(name, "sec-fetch-site")) {
        if (std.ascii.eqlIgnoreCase(value, "cross-site")) st.cross_site_fetch = true;
    } else if (std.ascii.eqlIgnoreCase(name, "authorization")) {
        if (value.len > "Bearer ".len and std.ascii.eqlIgnoreCase(value[0.."Bearer ".len], "Bearer ")) {
            st.auth_bearer = std.mem.trim(u8, value["Bearer ".len..], " \t");
        }
    } else if (std.ascii.eqlIgnoreCase(name, "x-egg-id")) {
        st.egg_id_header = value;
    } else if (std.ascii.eqlIgnoreCase(name, "x-egg-app")) {
        st.egg_app_header = value;
    } else if (std.ascii.eqlIgnoreCase(name, "x-egg-region")) {
        st.region_hint = value;
    } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
        return false;
    }
    return true;
}

pub fn parseRequest(buf: []const u8) ParseResult {
    const header_sep = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse return .incomplete;
    const header_end = header_sep + 4;
    const head = buf[0..header_sep];

    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return .invalid;
    const req_line = head[0..line_end];

    const sp1 = std.mem.indexOfScalar(u8, req_line, ' ') orelse return .invalid;
    const method = req_line[0..sp1];
    if (!isValidMethod(method)) return .invalid;

    const rest = req_line[sp1 + 1 ..];
    const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse return .invalid;
    const target = rest[0..sp2];
    const version = rest[sp2 + 1 ..];
    if (!isValidRequestTarget(target) or !std.mem.startsWith(u8, version, "HTTP/1.")) return .invalid;

    var st: HeaderState = .{ .keep_alive = std.mem.eql(u8, version, "HTTP/1.1") };
    var pos: usize = line_end + 2;
    while (pos < head.len) {
        const next_rel = std.mem.indexOf(u8, head[pos..], "\r\n");
        const line = if (next_rel) |rel| head[pos .. pos + rel] else head[pos..];
        pos += if (next_rel) |rel| rel + 2 else head.len - pos;
        if (!parseHeaderLine(line, &st)) return .invalid;
    }

    if (st.content_length > config.MAX_REQ_BODY_BYTES) return .payload_too_large;

    const avail_body = buf.len - header_end;
    const body_in_head = @min(avail_body, st.content_length);
    const route = matchRoute(method, target, st.egg_id_header, st.egg_app_header);

    switch (route) {
        .health, .stats, .metrics, .list, .deploy, .hibernate, .alarm_set, .alarm_cancel, .migrate, .not_found => {
            if (avail_body < st.content_length) return .incomplete;
        },
        .egg => {},
    }

    return .{ .ok = .{
        .method = method,
        .target = target,
        .header_end = header_end,
        .content_length = st.content_length,
        .body_in_head = body_in_head,
        .keep_alive = st.keep_alive,
        .is_websocket = st.is_websocket,
        .wants_sse = st.wants_sse,
        .ws_key = st.ws_key,
        .forwarded = st.forwarded,
        .has_origin = st.has_origin,
        .cross_site_fetch = st.cross_site_fetch,
        .auth_bearer = st.auth_bearer,
        .egg_id_header = st.egg_id_header,
        .egg_app_header = st.egg_app_header,
        .region_hint = st.region_hint,
        .route = route,
    } };
}

fn matchControlRoute(method: []const u8, path: []const u8, query: []const u8) ?Route {
    if (std.mem.eql(u8, path, "/_eggs/health")) return .health;
    if (std.mem.eql(u8, path, "/_eggs/stats")) return .stats;
    if (std.mem.eql(u8, path, "/_eggs/metrics")) return .metrics;
    if (std.mem.eql(u8, path, "/_eggs/list")) return .list;
    if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/_eggs/deploy")) {
        return .{ .deploy = query };
    }

    const hib_prefix = "/_eggs/hibernate/";
    if (std.mem.eql(u8, method, "POST") and std.mem.startsWith(u8, path, hib_prefix)) {
        const id = path[hib_prefix.len..];
        return if (isValidEggId(id)) .{ .hibernate = .{ .app_name = "default", .id = id } } else .not_found;
    }

    const mig_prefix = "/_eggs/migrate/";
    if (std.mem.eql(u8, method, "POST") and std.mem.startsWith(u8, path, mig_prefix)) {
        const id = path[mig_prefix.len..];
        return if (isValidEggId(id)) .{ .migrate = .{ .app_name = "default", .id = id, .query = query } } else .not_found;
    }

    const alarm_prefix = "/_eggs/alarm/";
    if (std.mem.startsWith(u8, path, alarm_prefix)) {
        const id = path[alarm_prefix.len..];
        if (!isValidEggId(id)) return .not_found;
        if (std.mem.eql(u8, method, "POST")) return .{ .alarm_set = .{ .app_name = "default", .id = id, .query = query } };
        if (std.mem.eql(u8, method, "DELETE")) return .{ .alarm_cancel = .{ .app_name = "default", .id = id } };
        return .not_found;
    }

    const ctrl_apps_prefix = "/_eggs/apps/";
    if (!std.mem.startsWith(u8, path, ctrl_apps_prefix)) return null;

    const after_apps = path[ctrl_apps_prefix.len..];
    const s1 = std.mem.indexOfScalar(u8, after_apps, '/') orelse return .not_found;
    const app_name = after_apps[0..s1];
    if (!isValidAppName(app_name)) return .not_found;
    const rem = after_apps[s1 + 1 ..];
    if (std.mem.eql(u8, method, "POST") and std.mem.startsWith(u8, rem, "hibernate/")) {
        const id = rem["hibernate/".len..];
        return if (isValidEggId(id)) .{ .hibernate = .{ .app_name = app_name, .id = id } } else .not_found;
    }
    if (std.mem.eql(u8, method, "POST") and std.mem.startsWith(u8, rem, "migrate/")) {
        const id = rem["migrate/".len..];
        return if (isValidEggId(id)) .{ .migrate = .{ .app_name = app_name, .id = id, .query = query } } else .not_found;
    }
    if (std.mem.startsWith(u8, rem, "alarm/")) {
        const id = rem["alarm/".len..];
        if (!isValidEggId(id)) return .not_found;
        if (std.mem.eql(u8, method, "POST")) return .{ .alarm_set = .{ .app_name = app_name, .id = id, .query = query } };
        if (std.mem.eql(u8, method, "DELETE")) return .{ .alarm_cancel = .{ .app_name = app_name, .id = id } };
    }
    return .not_found;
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

    if (matchControlRoute(method, path, query)) |ctrl| return ctrl;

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
        if (isInternalPath(forward_path)) return .not_found;
        return .{ .egg = .{
            .app_name = app_name,
            .id = id,
            .forward_path = forward_path,
        } };
    }

    const egg_prefix = "/eggs/";
    if (std.mem.startsWith(u8, path, egg_prefix)) {
        const after = path[egg_prefix.len..];
        const slash = std.mem.indexOfScalar(u8, after, '/');
        const id = if (slash) |s| after[0..s] else after;
        if (!isValidEggId(id)) return .not_found;

        const rest_start = egg_prefix.len + id.len;
        const forward_path = if (rest_start < target.len) target[rest_start..] else "/";
        if (isInternalPath(forward_path)) return .not_found;
        return .{ .egg = .{
            .app_name = "default",
            .id = id,
            .forward_path = forward_path,
        } };
    }

    if (egg_id_header) |id| {
        if (isValidEggId(id)) {
            if (isInternalPath(target)) return .not_found;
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

pub fn buildForwardRequest(
    out: []u8,
    req: ParsedRequest,
    raw_buf: []const u8,
) error{BufferTooSmall}!usize {
    return buildForwardRequestMode(out, req, raw_buf, false);
}

pub fn buildForwardRequestMode(
    out: []u8,
    req: ParsedRequest,
    raw_buf: []const u8,
    upstream_keep_alive: bool,
) error{BufferTooSmall}!usize {
    const egg_route = switch (req.route) {
        .egg => |e| e,
        else => unreachable,
    };
    return buildRewriteRequest(out, req, raw_buf, egg_route.forward_path, egg_route.id, null, false, upstream_keep_alive);
}

pub fn buildPoolForwardRequest(
    out: []u8,
    req: ParsedRequest,
    raw_buf: []const u8,
    egg_dir_abs: []const u8,
) error{BufferTooSmall}!usize {
    return buildPoolForwardRequestMode(out, req, raw_buf, egg_dir_abs, false);
}

pub fn buildPoolForwardRequestMode(
    out: []u8,
    req: ParsedRequest,
    raw_buf: []const u8,
    egg_dir_abs: []const u8,
    upstream_keep_alive: bool,
) error{BufferTooSmall}!usize {
    const egg_route = switch (req.route) {
        .egg => |e| e,
        else => unreachable,
    };
    return buildRewriteRequest(out, req, raw_buf, egg_route.forward_path, egg_route.id, egg_dir_abs, false, upstream_keep_alive);
}

pub fn buildPeerForwardRequest(
    out: []u8,
    req: ParsedRequest,
    raw_buf: []const u8,
) error{BufferTooSmall}!usize {
    return buildPeerForwardRequestMode(out, req, raw_buf, false);
}

pub fn buildPeerForwardRequestMode(
    out: []u8,
    req: ParsedRequest,
    raw_buf: []const u8,
    upstream_keep_alive: bool,
) error{BufferTooSmall}!usize {
    return buildRewriteRequest(out, req, raw_buf, req.target, null, null, true, upstream_keep_alive);
}

fn appendForwardHeaders(
    out: []u8,
    pos: *usize,
    raw_headers: []const u8,
    is_websocket: bool,
    strip_egg_id: bool,
) error{BufferTooSmall}!void {
    var hpos: usize = 0;
    while (hpos < raw_headers.len) {
        const next_rel = std.mem.indexOf(u8, raw_headers[hpos..], "\r\n");
        const line = if (next_rel) |rel| raw_headers[hpos .. hpos + rel] else raw_headers[hpos..];
        hpos += if (next_rel) |rel| rel + 2 else raw_headers.len - hpos;

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = line[0..colon];
        if (!is_websocket and std.ascii.eqlIgnoreCase(name, "connection")) continue;
        if (std.ascii.eqlIgnoreCase(name, "x-eggs-forwarded")) continue;
        if (std.ascii.eqlIgnoreCase(name, "x-eggs-internal-token")) continue;
        if (strip_egg_id and std.ascii.eqlIgnoreCase(name, "x-egg-id")) continue;
        if (strip_egg_id and std.ascii.eqlIgnoreCase(name, "x-egg-dir")) continue;

        if (pos.* + line.len + 2 > out.len) return error.BufferTooSmall;
        @memcpy(out[pos.* .. pos.* + line.len], line);
        pos.* += line.len;
        out[pos.*] = '\r';
        out[pos.* + 1] = '\n';
        pos.* += 2;
    }
}

fn buildRewriteRequest(
    out: []u8,
    req: ParsedRequest,
    raw_buf: []const u8,
    new_target: []const u8,
    egg_id: ?[]const u8,
    egg_dir_abs: ?[]const u8,
    add_forwarded_hdr: bool,
    upstream_keep_alive: bool,
) error{BufferTooSmall}!usize {
    var pos: usize = 0;
    const slash_prefix: []const u8 = if (new_target.len > 0 and new_target[0] == '?') "/" else "";
    const head_line = std.fmt.bufPrint(
        out[pos..],
        "{s} {s}{s} HTTP/1.1\r\n",
        .{ req.method, slash_prefix, new_target },
    ) catch return error.BufferTooSmall;
    pos += head_line.len;

    const head = raw_buf[0 .. req.header_end - 4];
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse unreachable;
    try appendForwardHeaders(out, &pos, head[line_end + 2 ..], req.is_websocket, egg_id != null);

    if (egg_id) |id| {
        const hdr = std.fmt.bufPrint(out[pos..], "X-Egg-Id: {s}\r\n", .{id}) catch
            return error.BufferTooSmall;
        pos += hdr.len;
    }
    if (egg_dir_abs) |dir| {
        const dhdr = std.fmt.bufPrint(out[pos..], "X-Egg-Dir: {s}\r\n", .{dir}) catch
            return error.BufferTooSmall;
        pos += dhdr.len;
    }

    if (add_forwarded_hdr) {
        const fwd_hdr = "X-Eggs-Forwarded: 1\r\n";
        if (pos + fwd_hdr.len > out.len) return error.BufferTooSmall;
        @memcpy(out[pos .. pos + fwd_hdr.len], fwd_hdr);
        pos += fwd_hdr.len;
    }

    if (!req.is_websocket) {
        const conn_hdr = if (upstream_keep_alive) "Connection: keep-alive\r\n" else "Connection: close\r\n";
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
    return writeTextResponse(out, status_code, reason, "application/json", body);
}

pub fn writeTextResponse(
    out: []u8,
    status_code: u16,
    reason: []const u8,
    content_type: []const u8,
    body: []const u8,
) error{BufferTooSmall}!usize {
    return writeTextResponseConn(out, status_code, reason, content_type, body, false);
}

pub fn writeTextResponseConn(
    out: []u8,
    status_code: u16,
    reason: []const u8,
    content_type: []const u8,
    body: []const u8,
    keep_alive: bool,
) error{BufferTooSmall}!usize {
    const conn_val = if (keep_alive) "keep-alive" else "close";
    const res = std.fmt.bufPrint(
        out,
        "HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: {s}\r\n\r\n{s}",
        .{ status_code, reason, content_type, body.len, conn_val, body },
    ) catch return error.BufferTooSmall;
    return res.len;
}

pub const CONNECTION_CLOSE_HDR = "Connection: close\r\n";

/// Ensures `Connection: close` is set in an HTTP/1.1 response head in `buf[0..len]`.
/// Rewrites an existing non-`close` `Connection:` header in place, or inserts one when
/// missing and buffer headroom permits. Returns the updated length.
pub fn injectConnectionClose(buf: []u8, len: usize) usize {
    assert(len <= buf.len);
    const inject = CONNECTION_CLOSE_HDR;
    const sep = std.mem.indexOf(u8, buf[0..len], "\r\n\r\n") orelse return len;
    const head = buf[0 .. sep + 2];
    var pos: usize = 0;
    while (std.mem.indexOf(u8, head[pos..], "\r\n")) |rel| {
        const line_start = pos + rel + 2;
        if (line_start >= head.len) break;
        const rest = head[line_start..];
        if (rest.len >= "connection:".len and std.ascii.eqlIgnoreCase(rest[0.."connection:".len], "connection:")) {
            const line_rel_end = std.mem.indexOf(u8, rest, "\r\n") orelse return len;
            const line_end = line_start + line_rel_end + 2;
            const old_len = line_end - line_start;
            const val = std.mem.trim(u8, rest["connection:".len..line_rel_end], " \t");
            if (std.ascii.eqlIgnoreCase(val, "close")) return len;
            if (inject.len <= old_len) {
                const shrink = old_len - inject.len;
                @memcpy(buf[line_start .. line_start + inject.len], inject);
                if (shrink > 0) {
                    std.mem.copyForwards(u8, buf[line_start + inject.len .. len - shrink], buf[line_end..len]);
                }
                const new_len = len - shrink;
                assert(new_len <= buf.len);
                return new_len;
            }
            const grow = inject.len - old_len;
            if (len + grow > buf.len) return len;
            std.mem.copyBackwards(u8, buf[line_end + grow .. len + grow], buf[line_end..len]);
            @memcpy(buf[line_start .. line_start + inject.len], inject);
            const new_len = len + grow;
            assert(new_len <= buf.len);
            return new_len;
        }
        pos = line_start;
    }
    if (len + inject.len > buf.len) return len;
    const insert_at = sep + 2;
    std.mem.copyBackwards(u8, buf[insert_at + inject.len .. len + inject.len], buf[insert_at..len]);
    @memcpy(buf[insert_at .. insert_at + inject.len], inject);
    const new_len = len + inject.len;
    assert(new_len <= buf.len);
    return new_len;
}

test "injectConnectionClose inserts or rewrites header idempotently" {
    var buf: [128]u8 = undefined;
    const raw = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}";
    @memcpy(buf[0..raw.len], raw);
    const n1 = injectConnectionClose(&buf, raw.len);
    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
        buf[0..n1],
    );

    // Already Connection: close (case-insensitive): unchanged.
    const with_close = "HTTP/1.1 200 OK\r\nconnection: CLOSE\r\n\r\n{}";
    @memcpy(buf[0..with_close.len], with_close);
    try std.testing.expectEqual(with_close.len, injectConnectionClose(&buf, with_close.len));

    // Existing connection: keep-alive is rewritten in place (shrinks by 5 bytes).
    const with_ka = "HTTP/1.1 200 OK\r\nconnection: keep-alive\r\n\r\n{}";
    @memcpy(buf[0..with_ka.len], with_ka);
    const n2 = injectConnectionClose(&buf, with_ka.len);
    try std.testing.expectEqual(with_ka.len - 5, n2);
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n{}", buf[0..n2]);
    try std.testing.expectEqual(n2, injectConnectionClose(&buf, n2));

    // Existing short Connection: x grows when headroom permits, unchanged when tight.
    const with_short = "HTTP/1.1 200 OK\r\nConnection: x\r\n\r\n{}";
    @memcpy(buf[0..with_short.len], with_short);
    const n3 = injectConnectionClose(&buf, with_short.len);
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n{}", buf[0..n3]);
    var tight_short: [with_short.len]u8 = undefined;
    @memcpy(&tight_short, with_short);
    try std.testing.expectEqual(with_short.len, injectConnectionClose(&tight_short, with_short.len));

    // Insufficient headroom on insert: unchanged.
    var tight: [raw.len]u8 = undefined;
    @memcpy(&tight, raw);
    try std.testing.expectEqual(raw.len, injectConnectionClose(&tight, raw.len));
}

test "parseRequest metrics, deploy, forwarded, and peer forward" {
    const m = "GET /_eggs/metrics HTTP/1.1\r\nHost: localhost\r\n\r\n";
    switch (parseRequest(m)) {
        .ok => |p| try std.testing.expect(p.route == .metrics),
        else => return error.ExpectedOk,
    }

    const d = "POST /_eggs/deploy?app=default&entry=v2.js HTTP/1.1\r\nHost: localhost\r\n\r\n";
    switch (parseRequest(d)) {
        .ok => |p| switch (p.route) {
            .deploy => |q| try std.testing.expectEqualStrings("app=default&entry=v2.js", q),
            else => return error.UnexpectedRoute,
        },
        else => return error.ExpectedOk,
    }

    const f = "POST /eggs/alpha/inc HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer sec123\r\nX-Eggs-Forwarded: 1\r\n\r\n";
    switch (parseRequest(f)) {
        .ok => |p| {
            try std.testing.expect(p.forwarded);
            try std.testing.expectEqualStrings("sec123", p.auth_bearer.?);
            var out: [1024]u8 = undefined;
            const n = try buildPeerForwardRequest(&out, p, f);
            try std.testing.expect(std.mem.startsWith(u8, out[0..n], "POST /eggs/alpha/inc HTTP/1.1\r\n"));
            try std.testing.expect(std.mem.indexOf(u8, out[0..n], "X-Eggs-Forwarded: 1\r\n") != null);
        },
        else => return error.ExpectedOk,
    }
}

test "parseResponseHead framing, keep-alive, chunked, SSE, and errors" {
    const r1 = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: keep-alive\r\n\r\n{\"ok\":true}";
    switch (parseResponseHead(r1, false)) {
        .ok => |rh| {
            try std.testing.expectEqual(@as(u16, 200), rh.status_code);
            try std.testing.expectEqual(@as(?usize, 11), rh.content_length);
            try std.testing.expect(!rh.chunked);
            try std.testing.expect(!rh.connection_close);
            try std.testing.expect(!rh.is_sse);
        },
        else => return error.ExpectedOk,
    }

    const r_head = "HTTP/1.1 200 OK\r\nContent-Length: 500\r\n\r\n";
    switch (parseResponseHead(r_head, true)) {
        .ok => |rh| try std.testing.expectEqual(@as(?usize, 0), rh.content_length),
        else => return error.ExpectedOk,
    }

    const r_204 = "HTTP/1.1 204 No Content\r\nConnection: keep-alive, close\r\n\r\n";
    switch (parseResponseHead(r_204, false)) {
        .ok => |rh| {
            try std.testing.expectEqual(@as(?usize, 0), rh.content_length);
            try std.testing.expect(rh.connection_close);
        },
        else => return error.ExpectedOk,
    }

    const r_chunk = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 10\r\n\r\n";
    switch (parseResponseHead(r_chunk, false)) {
        .ok => |rh| {
            try std.testing.expect(rh.chunked);
            try std.testing.expectEqual(@as(?usize, null), rh.content_length);
        },
        else => return error.ExpectedOk,
    }

    const r_sse = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\n\r\n";
    switch (parseResponseHead(r_sse, false)) {
        .ok => |rh| try std.testing.expect(rh.is_sse),
        else => return error.ExpectedOk,
    }

    try std.testing.expect(parseResponseHead("HTTP/1.1 200 OK\r\n", false) == .incomplete);
    try std.testing.expect(parseResponseHead("HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n", false) == .invalid);
    try std.testing.expect(parseResponseHead("HTTP/2 200 OK\r\n\r\n", false) == .invalid);

    const ka_req = "POST /eggs/alpha/inc HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
    const parsed = switch (parseRequest(ka_req)) {
        .ok => |p| p,
        else => return error.ExpectedOk,
    };
    var out: [512]u8 = undefined;
    const kn = try buildForwardRequestMode(&out, parsed, ka_req, true);
    try std.testing.expect(std.mem.indexOf(u8, out[0..kn], "Connection: keep-alive\r\n") != null);
}

test "parseRequest rejects invalid methods, control chars, traversal, and obfuscated internal paths" {
    try std.testing.expect(parseRequest("BAD\x01 /eggs/a/ HTTP/1.1\r\nHost: x\r\n\r\n") == .invalid);
    try std.testing.expect(parseRequest("GET http://127.0.0.1:8787/_eggs/health HTTP/1.1\r\nHost: x\r\n\r\n") == .invalid);
    try std.testing.expect(parseRequest("GET /eggs/a/\x01 HTTP/1.1\r\nHost: x\r\n\r\n") == .invalid);
    try std.testing.expect(parseRequest("GET /eggs/a/../b HTTP/1.1\r\nHost: x\r\n\r\n") == .invalid);
    try std.testing.expect(parseRequest("GET /eggs/a/%2e%2e/b HTTP/1.1\r\nHost: x\r\n\r\n") == .invalid);
    try std.testing.expect(parseRequest("GET /eggs/a/%zz HTTP/1.1\r\nHost: x\r\n\r\n") == .invalid);

    const obf_cases = [_][]const u8{
        "GET /eggs/a//__eggs/health HTTP/1.1\r\nHost: x\r\n\r\n",
        "GET /eggs/a/%5f%5feggs/activate HTTP/1.1\r\nHost: x\r\n\r\n",
        "GET /eggs/a/__EGGS/health HTTP/1.1\r\nHost: x\r\n\r\n",
        "GET /eggs/a/%2f__eggs/health HTTP/1.1\r\nHost: x\r\n\r\n",
    };
    for (obf_cases) |raw| {
        const res = parseRequest(raw);
        switch (res) {
            .ok => |p| try std.testing.expect(p.route == .not_found),
            .invalid => {},
            else => return error.ExpectedBlocked,
        }
    }
    try std.testing.expect(isInternalPath("//__eggs/health"));
    try std.testing.expect(isInternalPath("/%5f%5feggs/activate"));
    try std.testing.expect(isInternalPath("/%5F%5Feggs/health"));
    try std.testing.expect(isInternalPath("/__EGGS/hibernate"));
    try std.testing.expect(!isInternalPath("/__rpc"));
    try std.testing.expect(!isInternalPath("/__eggs_ok"));

    // Header validation, SSE/WS/Origin headers, migrate routes, invalid egg IDs, and small buffer error.
    try std.testing.expect(parseResponseHead("HTTP/1.1 200 OK\r\nX-Bad: \x01\r\n\r\n", false) == .invalid);

    const hdr_req =
        "GET /eggs/alpha/ws HTTP/1.1\r\n" ++
        "Host: 127.0.0.1\r\n" ++
        "Origin: https://example.com\r\n" ++
        "Accept: text/event-stream\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n";
    switch (parseRequest(hdr_req)) {
        .ok => |p| {
            try std.testing.expect(p.has_origin);
            try std.testing.expect(p.wants_sse);
            try std.testing.expectEqualStrings("dGhlIHNhbXBsZSBub25jZQ==", p.ws_key.?);
        },
        else => return error.ExpectedOk,
    }

    switch (parseRequest("POST /_eggs/migrate/alpha?to=eu HTTP/1.1\r\nHost: x\r\n\r\n")) {
        .ok => |p| try std.testing.expect(p.route == .migrate),
        else => return error.ExpectedOk,
    }
    switch (parseRequest("POST /_eggs/migrate/bad!id HTTP/1.1\r\nHost: x\r\n\r\n")) {
        .ok => |p| try std.testing.expect(p.route == .not_found),
        else => return error.ExpectedOk,
    }
    switch (parseRequest("POST /_eggs/apps/chat/migrate/room1?to=eu HTTP/1.1\r\nHost: x\r\n\r\n")) {
        .ok => |p| try std.testing.expect(p.route == .migrate),
        else => return error.ExpectedOk,
    }
    switch (parseRequest("POST /_eggs/apps/chat/migrate/bad!id HTTP/1.1\r\nHost: x\r\n\r\n")) {
        .ok => |p| try std.testing.expect(p.route == .not_found),
        else => return error.ExpectedOk,
    }
    switch (parseRequest("GET /eggs/bad!id/foo HTTP/1.1\r\nHost: x\r\n\r\n")) {
        .ok => |p| try std.testing.expect(p.route == .not_found),
        else => return error.ExpectedOk,
    }

    var tiny: [16]u8 = undefined;
    const pool_req = "POST /eggs/alpha/inc HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
    const parsed_pool = switch (parseRequest(pool_req)) {
        .ok => |p| p,
        else => return error.ExpectedOk,
    };
    try std.testing.expectError(
        error.BufferTooSmall,
        buildPoolForwardRequestMode(&tiny, parsed_pool, pool_req, "/tmp/a", true),
    );

    var fwd_buf: [512]u8 = undefined;
    const fwd_ka_len = try buildPeerForwardRequestMode(&fwd_buf, parsed_pool, pool_req, true);
    try std.testing.expect(std.mem.indexOf(u8, fwd_buf[0..fwd_ka_len], "X-Eggs-Forwarded: 1\r\nConnection: keep-alive\r\n") != null);
    const fwd_cl_len = try buildPeerForwardRequest(&fwd_buf, parsed_pool, pool_req);
    try std.testing.expect(std.mem.indexOf(u8, fwd_buf[0..fwd_cl_len], "X-Eggs-Forwarded: 1\r\nConnection: close\r\n") != null);
}
