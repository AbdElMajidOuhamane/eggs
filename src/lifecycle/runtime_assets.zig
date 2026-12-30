//! Embedded Fairyfly runtime bootstrappers materialized into `<data_dir>/.runtime/`,
//! plus startup `ff` binary discovery and `--version` verification.

const std = @import("std");
const assert = std.debug.assert;
const eggcfg = @import("eggcfg");
const config = @import("../core/config.zig");

pub const EGG_BOOT_JS: []const u8 = @embedFile("egg_boot_js");
pub const EGG_POOL_WORKER_JS: []const u8 = @embedFile("egg_pool_worker_js");
pub const HAS_EMBEDDED_FF: bool = eggcfg.has_embedded_ff;
pub const EMBEDDED_FF_BIN: []const u8 = @embedFile("embedded_ff_bin");

comptime {
    assert(EGG_BOOT_JS.len > 0);
    assert(EGG_POOL_WORKER_JS.len > 0);
    if (HAS_EMBEDDED_FF) assert(EMBEDDED_FF_BIN.len > 0);
}

const MAX_PATH_ENTRIES: usize = 256;
const PROBE_TIMEOUT_MS: i32 = 1000;
const PROBE_BUF_BYTES: usize = 256;
const MAX_PROBE_POLLS: usize = 64;

pub const FfVersion = struct {
    major: u16,
    minor: u16,
    patch: u16,

    pub fn atLeast(self: FfVersion, min: FfVersion) bool {
        if (self.major != min.major) return self.major > min.major;
        if (self.minor != min.minor) return self.minor > min.minor;
        return self.patch >= min.patch;
    }
};

pub const MIN_FF_VERSION: FfVersion = .{ .major = 0, .minor = 6, .patch = 0 };

pub const ResolveFfError = error{
    FfNotFound,
    FfNotFairyfly,
    FfVersionTooOld,
    PathTooLong,
};

pub const ProbeOutcome = union(enum) {
    ok: FfVersion,
    too_old: FfVersion,
    not_fairyfly,
};

pub const ResolvedFf = struct {
    path: []const u8,
    version: FfVersion,
};

pub const MaterializedPaths = struct {
    boot_path: []const u8,
    pool_boot_path: []const u8,
};

const SearchState = struct {
    saw_not_fairyfly: bool = false,
    too_old_ver: ?FfVersion = null,
    too_old_path: [config.MAX_PATH_BYTES]u8 = undefined,
    too_old_path_len: usize = 0,

    fn recordTooOld(self: *SearchState, path: []const u8, ver: FfVersion) void {
        if (self.too_old_ver != null) return;
        if (path.len == 0 or path.len > self.too_old_path.len) return;
        @memcpy(self.too_old_path[0..path.len], path);
        self.too_old_path_len = path.len;
        self.too_old_ver = ver;
    }

    fn finishError(
        self: *const SearchState,
        explicit: bool,
        out: *[config.MAX_PATH_BYTES]u8,
        out_too_old: ?*FfVersion,
    ) ResolveFfError {
        if (self.too_old_ver) |ver| {
            if (out_too_old) |dst| dst.* = ver;
            @memcpy(out[0..self.too_old_path_len], self.too_old_path[0..self.too_old_path_len]);
            return error.FfVersionTooOld;
        }
        if (explicit and self.saw_not_fairyfly) return error.FfNotFairyfly;
        return error.FfNotFound;
    }
};

fn monotonicNowMs() i64 {
    var ts: std.c.timespec = undefined;
    const rc = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    assert(rc == 0);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

pub fn parseFfVersion(output: []const u8) ?FfVersion {
    const trimmed = std.mem.trim(u8, output, " \r\n\t");
    if (!std.mem.startsWith(u8, trimmed, "ff ")) return null;

    const rest = std.mem.trimStart(u8, trimmed["ff ".len..], " \t");
    if (rest.len == 0) return null;

    const tok_end = std.mem.indexOfAny(u8, rest, " \t\r\n") orelse rest.len;
    const full_tok = rest[0..tok_end];
    const suffix_pos = std.mem.indexOfAny(u8, full_tok, "-+") orelse full_tok.len;
    const core = full_tok[0..suffix_pos];
    if (core.len == 0) return null;

    var parts = std.mem.splitScalar(u8, core, '.');
    const major_s = parts.next() orelse return null;
    const minor_s = parts.next() orelse return null;
    const patch_s = parts.next() orelse return null;
    if (parts.next() != null) return null;

    if (major_s.len == 0 or minor_s.len == 0 or patch_s.len == 0) return null;
    const major = std.fmt.parseInt(u16, major_s, 10) catch return null;
    const minor = std.fmt.parseInt(u16, minor_s, 10) catch return null;
    const patch = std.fmt.parseInt(u16, patch_s, 10) catch return null;
    return .{ .major = major, .minor = minor, .patch = patch };
}

fn readPipeOnce(fd: std.posix.fd_t, buf: *[PROBE_BUF_BYTES]u8, total: *usize) bool {
    if (total.* >= buf.len) return false;
    const n = std.c.read(fd, buf[total.*..].ptr, buf.len - total.*);
    if (n > 0) {
        total.* += @intCast(n);
        return true;
    }
    if (n == 0) return false;
    const err = std.posix.errno(n);
    return err == .INTR or err == .AGAIN;
}

const ProbePipes = struct {
    out_buf: [PROBE_BUF_BYTES]u8 = undefined,
    out_len: usize = 0,
    err_buf: [PROBE_BUF_BYTES]u8 = undefined,
    err_len: usize = 0,
};

fn readPipesBounded(stdout_fd: std.posix.fd_t, stderr_fd: std.posix.fd_t, dst: *ProbePipes) bool {
    const deadline_ms = monotonicNowMs() + PROBE_TIMEOUT_MS;
    var out_open = true;
    var err_open = true;
    var polls: usize = 0;

    while ((out_open or err_open) and polls < MAX_PROBE_POLLS) : (polls += 1) {
        const remaining = deadline_ms - monotonicNowMs();
        if (remaining <= 0) return false;

        var pfds: [2]std.posix.pollfd = undefined;
        var nfds: usize = 0;
        var out_slot: ?usize = null;
        var err_slot: ?usize = null;

        if (out_open) {
            out_slot = nfds;
            pfds[nfds] = .{ .fd = stdout_fd, .events = std.posix.POLL.IN | std.posix.POLL.HUP, .revents = 0 };
            nfds += 1;
        }
        if (err_open) {
            err_slot = nfds;
            pfds[nfds] = .{ .fd = stderr_fd, .events = std.posix.POLL.IN | std.posix.POLL.HUP, .revents = 0 };
            nfds += 1;
        }

        const rc = std.posix.poll(pfds[0..nfds], @intCast(@min(remaining, PROBE_TIMEOUT_MS))) catch return false;
        if (rc == 0) return false;

        if (out_slot) |s| {
            if (pfds[s].revents != 0) {
                if (!readPipeOnce(stdout_fd, &dst.out_buf, &dst.out_len)) out_open = false;
            }
        }
        if (err_slot) |s| {
            if (pfds[s].revents != 0) {
                if (!readPipeOnce(stderr_fd, &dst.err_buf, &dst.err_len)) err_open = false;
            }
        }
    }
    return true;
}

pub fn probeFfVersion(io: std.Io, path: []const u8) ProbeOutcome {
    assert(path.len > 0);

    const argv = [_][]const u8{ path, "--version" };
    var child = std.process.spawn(io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch return .not_fairyfly;

    var reaped = false;
    defer if (!reaped) child.kill(io);

    const stdout_file = child.stdout orelse return .not_fairyfly;
    const stderr_file = child.stderr orelse return .not_fairyfly;
    var pipes: ProbePipes = .{};
    if (!readPipesBounded(stdout_file.handle, stderr_file.handle, &pipes)) return .not_fairyfly;

    const term = child.wait(io) catch return .not_fairyfly;
    reaped = true;
    if (term != .exited or term.exited != 0) return .not_fairyfly;

    const ver = parseFfVersion(pipes.out_buf[0..pipes.out_len]) orelse
        parseFfVersion(pipes.err_buf[0..pipes.err_len]) orelse
        return .not_fairyfly;
    if (!ver.atLeast(MIN_FF_VERSION)) return .{ .too_old = ver };
    return .{ .ok = ver };
}

fn isExecutableFile(io: std.Io, path: []const u8) bool {
    if (path.len == 0 or path.len >= config.MAX_PATH_BYTES) return false;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;

    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (st.kind != .file) return false;

    var z_buf: [config.MAX_PATH_BYTES + 1]u8 = undefined;
    @memcpy(z_buf[0..path.len], path);
    z_buf[path.len] = 0;
    return std.c.access(@ptrCast(&z_buf), std.c.X_OK) == 0;
}

fn copyPath(src: []const u8, out: *[config.MAX_PATH_BYTES]u8) ResolveFfError![]const u8 {
    assert(src.len > 0);
    if (src.len > out.len) return error.PathTooLong;
    @memcpy(out[0..src.len], src);
    assert(out[0..src.len].len == src.len);
    return out[0..src.len];
}

fn probeCandidate(
    io: std.Io,
    candidate: []const u8,
    state: *SearchState,
    out: *[config.MAX_PATH_BYTES]u8,
) ?ResolvedFf {
    if (!isExecutableFile(io, candidate)) return null;
    switch (probeFfVersion(io, candidate)) {
        .ok => |ver| {
            const path = copyPath(candidate, out) catch return null;
            return .{ .path = path, .version = ver };
        },
        .too_old => |ver| {
            state.recordTooOld(candidate, ver);
            return null;
        },
        .not_fairyfly => {
            state.saw_not_fairyfly = true;
            return null;
        },
    }
}

fn tryCandidateInDir(
    io: std.Io,
    dir: []const u8,
    name: []const u8,
    state: *SearchState,
    out: *[config.MAX_PATH_BYTES]u8,
) ?ResolvedFf {
    if (dir.len == 0 or name.len == 0) return null;
    const trimmed = if (dir.len > 1 and dir[dir.len - 1] == '/') dir[0 .. dir.len - 1] else dir;
    var candidate_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const candidate = std.fmt.bufPrint(&candidate_buf, "{s}/{s}", .{ trimmed, name }) catch return null;
    return probeCandidate(io, candidate, state, out);
}

fn searchPathEnv(
    io: std.Io,
    path_env: []const u8,
    name: []const u8,
    state: *SearchState,
    out: *[config.MAX_PATH_BYTES]u8,
) ?ResolvedFf {
    var it = std.mem.splitScalar(u8, path_env, ':');
    var entries: usize = 0;
    while (entries < MAX_PATH_ENTRIES) : (entries += 1) {
        const dir = it.next() orelse break;
        if (dir.len == 0) continue;
        if (tryCandidateInDir(io, dir, name, state, out)) |found| return found;
    }
    return null;
}

fn formatEmbeddedFfName(bytes: []const u8, out: *[32]u8) []const u8 {
    const hex_chars = "0123456789abcdef";
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});

    const prefix = "ff-";
    @memcpy(out[0..prefix.len], prefix);
    var pos: usize = prefix.len;
    for (digest[0..8]) |b| {
        out[pos] = hex_chars[b >> 4];
        out[pos + 1] = hex_chars[b & 0x0f];
        pos += 2;
    }
    return out[0..pos];
}

fn writeExecutableAtomic(io: std.Io, dst_path: []const u8, bytes: []const u8) !void {
    assert(dst_path.len > 0);
    assert(bytes.len > 0);

    var tmp_path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_path_buf, "{s}.tmp.{d}", .{ dst_path, std.c.getpid() });
    errdefer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};

    {
        const tmp_file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true });
        defer tmp_file.close(io);
        try tmp_file.writeStreamingAll(io, bytes);
    }

    if (tmp_path.len >= config.MAX_PATH_BYTES) return error.PathTooLong;
    var z_buf: [config.MAX_PATH_BYTES + 1]u8 = undefined;
    @memcpy(z_buf[0..tmp_path.len], tmp_path);
    z_buf[tmp_path.len] = 0;
    if (std.c.chmod(@ptrCast(&z_buf), 0o755) != 0) return error.ChmodFailed;

    try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), dst_path, io);
}

fn materializeEmbeddedFfInDir(
    io: std.Io,
    dir: []const u8,
    filename: []const u8,
    bytes: []const u8,
    out: *[config.MAX_PATH_BYTES]u8,
) ![]const u8 {
    assert(dir.len > 0);
    assert(filename.len > 0);
    assert(bytes.len > 0);

    const trimmed_dir = if (dir.len > 1 and dir[dir.len - 1] == '/') dir[0 .. dir.len - 1] else dir;
    const dst_path = try std.fmt.bufPrint(out, "{s}/{s}", .{ trimmed_dir, filename });

    if (std.Io.Dir.cwd().statFile(io, dst_path, .{})) |st| {
        if (st.kind == .file and st.size == bytes.len and isExecutableFile(io, dst_path)) {
            return dst_path;
        }
    } else |_| {}

    try std.Io.Dir.cwd().createDirPath(io, trimmed_dir);
    try writeExecutableAtomic(io, dst_path, bytes);
    return dst_path;
}

pub fn materializeEmbeddedFfBytes(
    io: std.Io,
    bytes: []const u8,
    home_env: ?[]const u8,
    data_dir: ?[]const u8,
    out: *[config.MAX_PATH_BYTES]u8,
) ?[]const u8 {
    if (bytes.len == 0) return null;

    var name_buf: [32]u8 = undefined;
    const filename = formatEmbeddedFfName(bytes, &name_buf);

    if (home_env) |home| {
        if (home.len > 0) {
            const trimmed = if (home.len > 1 and home[home.len - 1] == '/') home[0 .. home.len - 1] else home;
            var cache_dir_buf: [config.MAX_PATH_BYTES]u8 = undefined;
            if (std.fmt.bufPrint(&cache_dir_buf, "{s}/.cache/eggs", .{trimmed})) |cache_dir| {
                if (materializeEmbeddedFfInDir(io, cache_dir, filename, bytes, out)) |path| {
                    return path;
                } else |_| {}
            } else |_| {}
        }
    }

    if (data_dir) |d| {
        if (d.len > 0) {
            const trimmed = if (d.len > 1 and d[d.len - 1] == '/') d[0 .. d.len - 1] else d;
            var runtime_dir_buf: [config.MAX_PATH_BYTES]u8 = undefined;
            if (std.fmt.bufPrint(&runtime_dir_buf, "{s}/.runtime", .{trimmed})) |runtime_dir| {
                if (materializeEmbeddedFfInDir(io, runtime_dir, filename, bytes, out)) |path| {
                    return path;
                } else |_| {}
            } else |_| {}
        }
    }

    return null;
}

pub fn resolveFfBinWithEmbedded(
    io: std.Io,
    cfg_ff_bin: []const u8,
    explicit: bool,
    path_env: ?[]const u8,
    home_env: ?[]const u8,
    self_dir: ?[]const u8,
    data_dir: ?[]const u8,
    embedded_bytes: []const u8,
    out: *[config.MAX_PATH_BYTES]u8,
    out_too_old: ?*FfVersion,
) ResolveFfError!ResolvedFf {
    assert(cfg_ff_bin.len > 0);
    if (out_too_old) |dst| dst.* = .{ .major = 0, .minor = 0, .patch = 0 };

    if (std.mem.indexOfScalar(u8, cfg_ff_bin, '/') != null) {
        if (!isExecutableFile(io, cfg_ff_bin)) return error.FfNotFound;
        switch (probeFfVersion(io, cfg_ff_bin)) {
            .ok => |ver| return .{ .path = try copyPath(cfg_ff_bin, out), .version = ver },
            .too_old => |ver| {
                if (out_too_old) |dst| dst.* = ver;
                _ = try copyPath(cfg_ff_bin, out);
                return error.FfVersionTooOld;
            },
            .not_fairyfly => return error.FfNotFairyfly,
        }
    }

    var state: SearchState = .{};
    if (path_env) |p| {
        if (searchPathEnv(io, p, cfg_ff_bin, &state, out)) |found| return found;
    }
    if (explicit) return state.finishError(true, out, out_too_old);

    if (self_dir) |dir| {
        if (tryCandidateInDir(io, dir, cfg_ff_bin, &state, out)) |found| return found;
    }
    if (home_env) |home| {
        if (home.len > 0) {
            const trimmed = if (home.len > 1 and home[home.len - 1] == '/') home[0 .. home.len - 1] else home;
            var local_bin_buf: [config.MAX_PATH_BYTES]u8 = undefined;
            if (std.fmt.bufPrint(&local_bin_buf, "{s}/.local/bin", .{trimmed})) |local_bin| {
                if (tryCandidateInDir(io, local_bin, cfg_ff_bin, &state, out)) |found| return found;
            } else |_| {}
        }
    }

    if (embedded_bytes.len > 0) {
        var emb_path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
        if (materializeEmbeddedFfBytes(io, embedded_bytes, home_env, data_dir, &emb_path_buf)) |emb_path| {
            if (probeCandidate(io, emb_path, &state, out)) |found| return found;
        }
    }
    return state.finishError(false, out, out_too_old);
}

pub fn resolveFfBinWithEnv(
    io: std.Io,
    cfg_ff_bin: []const u8,
    explicit: bool,
    path_env: ?[]const u8,
    home_env: ?[]const u8,
    self_dir: ?[]const u8,
    out: *[config.MAX_PATH_BYTES]u8,
    out_too_old: ?*FfVersion,
) ResolveFfError!ResolvedFf {
    return resolveFfBinWithEmbedded(io, cfg_ff_bin, explicit, path_env, home_env, self_dir, null, "", out, out_too_old);
}

pub fn resolveFfBin(
    io: std.Io,
    cfg_ff_bin: []const u8,
    explicit: bool,
    data_dir: []const u8,
    out: *[config.MAX_PATH_BYTES]u8,
    out_too_old: ?*FfVersion,
) ResolveFfError!ResolvedFf {
    assert(cfg_ff_bin.len > 0);

    const path_env: ?[]const u8 = if (std.c.getenv("PATH")) |p| std.mem.span(p) else null;
    const home_env: ?[]const u8 = if (std.c.getenv("HOME")) |h| std.mem.span(h) else null;

    var self_exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const self_dir: ?[]const u8 = if (std.process.executablePath(io, &self_exe_buf)) |exe_len|
        std.fs.path.dirname(self_exe_buf[0..exe_len])
    else |_|
        null;

    const embedded_bytes: []const u8 = if (HAS_EMBEDDED_FF) EMBEDDED_FF_BIN else "";
    return resolveFfBinWithEmbedded(
        io,
        cfg_ff_bin,
        explicit,
        path_env,
        home_env,
        self_dir,
        data_dir,
        embedded_bytes,
        out,
        out_too_old,
    );
}

fn writeFileAtomic(io: std.Io, dst_path: []const u8, bytes: []const u8) !void {
    assert(dst_path.len > 0);
    assert(bytes.len > 0);

    var tmp_path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_path_buf, "{s}.tmp.{d}", .{ dst_path, std.c.getpid() });
    errdefer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};

    {
        const tmp_file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true });
        defer tmp_file.close(io);
        try tmp_file.writeStreamingAll(io, bytes);
    }

    try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), dst_path, io);
}

pub fn materialize(
    io: std.Io,
    data_dir: []const u8,
    boot_out: *[config.MAX_PATH_BYTES]u8,
    pool_boot_out: *[config.MAX_PATH_BYTES]u8,
) !MaterializedPaths {
    assert(data_dir.len > 0);

    var runtime_dir_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const runtime_dir = try std.fmt.bufPrint(&runtime_dir_buf, "{s}/.runtime", .{data_dir});
    try std.Io.Dir.cwd().createDirPath(io, runtime_dir);

    const boot_path = try std.fmt.bufPrint(boot_out, "{s}/egg_boot.js", .{runtime_dir});
    const pool_boot_path = try std.fmt.bufPrint(pool_boot_out, "{s}/egg_pool_worker.js", .{runtime_dir});

    try writeFileAtomic(io, boot_path, EGG_BOOT_JS);
    try writeFileAtomic(io, pool_boot_path, EGG_POOL_WORKER_JS);

    return .{
        .boot_path = boot_path,
        .pool_boot_path = pool_boot_path,
    };
}

fn readFileInto(io: std.Io, path: []const u8, allocator: std.mem.Allocator) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024));
}

test "parseFfVersion valid and invalid outputs" {
    try std.testing.expectEqual(FfVersion{ .major = 0, .minor = 6, .patch = 0 }, parseFfVersion("ff 0.6.0 (macos-aarch64)\n").?);
    try std.testing.expectEqual(FfVersion{ .major = 1, .minor = 2, .patch = 3 }, parseFfVersion("ff 1.2.3-dev").?);
    try std.testing.expectEqual(FfVersion{ .major = 0, .minor = 5, .patch = 9 }, parseFfVersion("  ff 0.5.9\r\n").?);
    try std.testing.expect((FfVersion{ .major = 0, .minor = 6, .patch = 0 }).atLeast(MIN_FF_VERSION));
    try std.testing.expect((FfVersion{ .major = 1, .minor = 0, .patch = 0 }).atLeast(MIN_FF_VERSION));
    try std.testing.expect(!(FfVersion{ .major = 0, .minor = 5, .patch = 9 }).atLeast(MIN_FF_VERSION));

    try std.testing.expectEqual(@as(?FfVersion, null), parseFfVersion("ffmpeg 6.0"));
    try std.testing.expectEqual(@as(?FfVersion, null), parseFfVersion("ff"));
    try std.testing.expectEqual(@as(?FfVersion, null), parseFfVersion("ff 0.6"));
    try std.testing.expectEqual(@as(?FfVersion, null), parseFfVersion("ff 0.6.0.1"));
    try std.testing.expectEqual(@as(?FfVersion, null), parseFfVersion(""));
}

test "embedded runtime assets materialize identically and idempotently" {
    try std.testing.expect(std.mem.indexOf(u8, EGG_BOOT_JS, "/__eggs/activate") != null);
    try std.testing.expect(std.mem.indexOf(u8, EGG_POOL_WORKER_JS, "MAX_CONTEXTS") != null);

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tmp_root = "/tmp/eggs-runtime-assets-test";
    std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};

    var boot_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    var pool_buf: [config.MAX_PATH_BYTES]u8 = undefined;

    const first = try materialize(io, tmp_root, &boot_buf, &pool_buf);
    try std.testing.expectEqualStrings("/tmp/eggs-runtime-assets-test/.runtime/egg_boot.js", first.boot_path);
    try std.testing.expectEqualStrings("/tmp/eggs-runtime-assets-test/.runtime/egg_pool_worker.js", first.pool_boot_path);

    const got_boot = try readFileInto(io, first.boot_path, std.testing.allocator);
    defer std.testing.allocator.free(got_boot);
    try std.testing.expectEqualSlices(u8, EGG_BOOT_JS, got_boot);

    const got_pool = try readFileInto(io, first.pool_boot_path, std.testing.allocator);
    defer std.testing.allocator.free(got_pool);
    try std.testing.expectEqualSlices(u8, EGG_POOL_WORKER_JS, got_pool);

    const second = try materialize(io, tmp_root, &boot_buf, &pool_buf);
    try std.testing.expectEqualStrings(first.boot_path, second.boot_path);
    try std.testing.expectEqualStrings(first.pool_boot_path, second.pool_boot_path);
}

fn createTestScript(io: std.Io, path: []const u8, content: []const u8, mode: std.c.mode_t) !void {
    {
        const f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, content);
    }
    var z_buf: [config.MAX_PATH_BYTES + 1]u8 = undefined;
    assert(path.len < config.MAX_PATH_BYTES);
    @memcpy(z_buf[0..path.len], path);
    z_buf[path.len] = 0;
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(@ptrCast(&z_buf), mode));
}

test "resolveFfBinWithEnv verifies ff --version and skips bad candidates" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const root = "/tmp/eggs-ff-resolve-test";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    try std.Io.Dir.cwd().createDirPath(io, root ++ "/path_bad/ff");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/path_nonexec");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/path_other");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/path_old");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/path_ok");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/sibling");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/home/.local/bin");

    const script_ok = "#!/bin/sh\necho 'ff 0.6.0 (test)'\n";
    const script_ok_stderr = "#!/bin/sh\necho 'ff 0.6.0 (test)' >&2\n";
    const script_old = "#!/bin/sh\necho 'ff 0.5.0 (test)'\n";
    const script_other = "#!/bin/sh\necho 'other tool 2.0'\n";

    try createTestScript(io, root ++ "/path_nonexec/ff", script_ok, 0o644);
    try createTestScript(io, root ++ "/path_other/ff", script_other, 0o755);
    try createTestScript(io, root ++ "/path_old/ff", script_old, 0o755);
    try createTestScript(io, root ++ "/path_ok/ff", script_ok_stderr, 0o755);
    try createTestScript(io, root ++ "/sibling/ff", script_ok, 0o755);
    try createTestScript(io, root ++ "/home/.local/bin/ff", script_ok, 0o755);

    var out: [config.MAX_PATH_BYTES]u8 = undefined;
    var old_ver: FfVersion = .{ .major = 0, .minor = 0, .patch = 0 };

    // 1. PATH skips directory, non-exec, unrelated binary, and outdated ff.
    const from_path = try resolveFfBinWithEnv(
        io,
        "ff",
        false,
        root ++ "/path_bad:" ++ root ++ "/path_nonexec:" ++ root ++ "/path_other:" ++ root ++ "/path_old:" ++ root ++ "/path_ok",
        root ++ "/home",
        root ++ "/sibling",
        &out,
        &old_ver,
    );
    try std.testing.expectEqualStrings(root ++ "/path_ok/ff", from_path.path);
    try std.testing.expectEqual(FfVersion{ .major = 0, .minor = 6, .patch = 0 }, from_path.version);

    // 2. Outdated ff in PATH falls back to valid ff in sibling directory.
    const from_sibling = try resolveFfBinWithEnv(
        io,
        "ff",
        false,
        root ++ "/path_old",
        root ++ "/home",
        root ++ "/sibling",
        &out,
        &old_ver,
    );
    try std.testing.expectEqualStrings(root ++ "/sibling/ff", from_sibling.path);

    // 3. Outdated ff in PATH with no sibling falls back to $HOME/.local/bin/ff.
    const from_home = try resolveFfBinWithEnv(
        io,
        "ff",
        false,
        root ++ "/path_old",
        root ++ "/home",
        null,
        &out,
        &old_ver,
    );
    try std.testing.expectEqualStrings(root ++ "/home/.local/bin/ff", from_home.path);

    // 4. Only outdated ff present returns FfVersionTooOld with version.
    try std.testing.expectError(
        error.FfVersionTooOld,
        resolveFfBinWithEnv(io, "ff", false, root ++ "/path_old", root ++ "/missing", null, &out, &old_ver),
    );
    try std.testing.expectEqual(FfVersion{ .major = 0, .minor = 5, .patch = 0 }, old_ver);

    // 5. Missing everywhere returns FfNotFound.
    try std.testing.expectError(
        error.FfNotFound,
        resolveFfBinWithEnv(io, "ff", false, "", root ++ "/missing", null, &out, &old_ver),
    );

    // 6. Explicit paths return exact error without falling back.
    const from_explicit = try resolveFfBinWithEnv(io, root ++ "/sibling/ff", true, null, null, null, &out, &old_ver);
    try std.testing.expectEqualStrings(root ++ "/sibling/ff", from_explicit.path);
    try std.testing.expectError(
        error.FfNotFairyfly,
        resolveFfBinWithEnv(io, root ++ "/path_other/ff", true, root ++ "/path_ok", root ++ "/home", null, &out, &old_ver),
    );
    try std.testing.expectError(
        error.FfVersionTooOld,
        resolveFfBinWithEnv(io, root ++ "/path_old/ff", true, root ++ "/path_ok", root ++ "/home", null, &out, &old_ver),
    );
    try std.testing.expectEqual(FfVersion{ .major = 0, .minor = 5, .patch = 0 }, old_ver);
    try std.testing.expectError(
        error.FfNotFound,
        resolveFfBinWithEnv(io, root ++ "/nope/ff", true, root ++ "/path_ok", root ++ "/home", null, &out, &old_ver),
    );
    try std.testing.expectError(
        error.FfNotFairyfly,
        resolveFfBinWithEnv(io, "ff", true, root ++ "/path_other", root ++ "/home", root ++ "/sibling", &out, &old_ver),
    );
}

test "materializeEmbeddedFfBytes and resolveFfBinWithEmbedded" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const root = "/tmp/eggs-ff-embed-test";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    try std.Io.Dir.cwd().createDirPath(io, root ++ "/old_path");
    const script_old = "#!/bin/sh\necho 'ff 0.5.0 (test)'\n";
    try createTestScript(io, root ++ "/old_path/ff", script_old, 0o755);

    const embedded_ok = "#!/bin/sh\necho 'ff 0.6.0 (embedded-test)'\n";
    const embedded_bad = "#!/bin/sh\necho 'not fairyfly'\n";

    var out: [config.MAX_PATH_BYTES]u8 = undefined;
    var emb_out: [config.MAX_PATH_BYTES]u8 = undefined;
    var old_ver: FfVersion = .{ .major = 0, .minor = 0, .patch = 0 };

    // 1. No host ff -> materializes into $HOME/.cache/eggs/ff-<16hex> with 0755.
    const r1 = try resolveFfBinWithEmbedded(
        io,
        "ff",
        false,
        "",
        root ++ "/home",
        null,
        root ++ "/data",
        embedded_ok,
        &out,
        &old_ver,
    );
    try std.testing.expect(std.mem.startsWith(u8, r1.path, root ++ "/home/.cache/eggs/ff-"));
    try std.testing.expectEqual(@as(usize, (root ++ "/home/.cache/eggs/ff-").len + 16), r1.path.len);
    try std.testing.expectEqual(FfVersion{ .major = 0, .minor = 6, .patch = 0 }, r1.version);
    try std.testing.expect(isExecutableFile(io, r1.path));

    var first_path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    @memcpy(first_path_buf[0..r1.path.len], r1.path);
    const first_path = first_path_buf[0..r1.path.len];

    // 2. Second call idempotently reuses the materialized file.
    const r2 = try resolveFfBinWithEmbedded(
        io,
        "ff",
        false,
        "",
        root ++ "/home",
        null,
        root ++ "/data",
        embedded_ok,
        &out,
        &old_ver,
    );
    try std.testing.expectEqualStrings(first_path, r2.path);
    try std.testing.expect(isExecutableFile(io, r2.path));

    // 3. No HOME -> falls back to <data_dir>/.runtime/ff-<16hex>.
    const fb = materializeEmbeddedFfBytes(io, embedded_ok, null, root ++ "/data/", &emb_out) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, fb, root ++ "/data/.runtime/ff-"));
    try std.testing.expect(isExecutableFile(io, fb));

    // 4. Outdated host ff skips to embedded ff.
    const r_skip = try resolveFfBinWithEmbedded(
        io,
        "ff",
        false,
        root ++ "/old_path",
        root ++ "/home/",
        null,
        root ++ "/data",
        embedded_ok,
        &out,
        &old_ver,
    );
    try std.testing.expectEqualStrings(first_path, r_skip.path);

    // 5. Explicit missing path does NOT fall back to embedded ff.
    try std.testing.expectError(
        error.FfNotFound,
        resolveFfBinWithEmbedded(
            io,
            root ++ "/missing/ff",
            true,
            "",
            root ++ "/home",
            null,
            root ++ "/data",
            embedded_ok,
            &out,
            &old_ver,
        ),
    );

    // 6. Empty embedded bytes returns FfNotFound (and materialize returns null).
    try std.testing.expectEqual(@as(?[]const u8, null), materializeEmbeddedFfBytes(io, "", root ++ "/home", root ++ "/data", &emb_out));
    try std.testing.expectEqual(@as(?[]const u8, null), materializeEmbeddedFfBytes(io, embedded_ok, null, null, &emb_out));
    try std.testing.expectError(
        error.FfNotFound,
        resolveFfBinWithEmbedded(io, "ff", false, "", root ++ "/home", null, root ++ "/data", "", &out, &old_ver),
    );

    // 7. Invalid (non-Fairyfly) embedded script fails probe cleanly.
    try std.testing.expectError(
        error.FfNotFound,
        resolveFfBinWithEmbedded(io, "ff", false, "", root ++ "/home_bad", null, root ++ "/data_bad", embedded_bad, &out, &old_ver),
    );
}
