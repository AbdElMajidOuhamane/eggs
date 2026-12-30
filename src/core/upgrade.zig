//! Self-upgrade helpers for `eggs upgrade`.
//! All parsing, validation, digest verification, signature verification, and
//! atomic replacement run with fixed stack buffers and explicit bounds.

const std = @import("std");
const assert = std.debug.assert;
const config = @import("config.zig");

pub const DEFAULT_REPO: []const u8 = "AbdElMajidOuhamane/eggs";
pub const MAX_MANIFEST_BYTES: usize = 64 * 1024;
pub const MAX_BINARY_BYTES: usize = 64 * 1024 * 1024;
pub const MAX_SIG_BYTES: usize = 1024;
pub const MAX_MANIFEST_LINES: usize = 512;
pub const MAX_TAG_BYTES: usize = 64;
pub const MAX_URL_BYTES: usize = 512;
pub const MAX_ARGS: usize = 64;
pub const MAX_REPO_BYTES: usize = 128;

pub const Semver = struct {
    major: u16,
    minor: u16,
    patch: u16,
};

pub fn parseSemver(raw: []const u8) ?Semver {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;
    if (s[0] == 'v') s = s[1..];
    if (s.len == 0) return null;

    const suffix_pos = std.mem.indexOfAny(u8, s, "-+") orelse s.len;
    const core = s[0..suffix_pos];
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

pub fn compareSemver(a: Semver, b: Semver) std.math.Order {
    if (a.major != b.major) return std.math.order(a.major, b.major);
    if (a.minor != b.minor) return std.math.order(a.minor, b.minor);
    return std.math.order(a.patch, b.patch);
}

pub const UpgradeArgs = struct {
    check_only: bool = false,
    require_sig: bool = false,
    show_help: bool = false,
    pubkey_hex: ?[]const u8 = null,
};

pub const UpgradeArgError = error{
    UnknownFlag,
    MissingValue,
    MissingPubkey,
    TooManyArgs,
};

pub fn parseUpgradeArgs(
    args: []const []const u8,
    env_pubkey: ?[]const u8,
    bad_arg: *?[]const u8,
) UpgradeArgError!UpgradeArgs {
    bad_arg.* = null;
    if (args.len > MAX_ARGS) return error.TooManyArgs;

    var res: UpgradeArgs = .{};
    if (env_pubkey) |pk| {
        const trimmed = std.mem.trim(u8, pk, " \t\r\n");
        if (trimmed.len > 0) res.pubkey_hex = trimmed;
    }

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            res.show_help = true;
            return res;
        }
        if (std.mem.eql(u8, arg, "--check")) {
            res.check_only = true;
        } else if (std.mem.eql(u8, arg, "--require-sig")) {
            res.require_sig = true;
        } else if (std.mem.eql(u8, arg, "--pubkey")) {
            if (i + 1 >= args.len) {
                bad_arg.* = arg;
                return error.MissingValue;
            }
            i += 1;
            const val = std.mem.trim(u8, args[i], " \t\r\n");
            if (val.len == 0) {
                bad_arg.* = arg;
                return error.MissingValue;
            }
            res.pubkey_hex = val;
        } else if (std.mem.startsWith(u8, arg, "--pubkey=")) {
            const val = std.mem.trim(u8, arg["--pubkey=".len..], " \t\r\n");
            if (val.len == 0) {
                bad_arg.* = "--pubkey";
                return error.MissingValue;
            }
            res.pubkey_hex = val;
        } else {
            bad_arg.* = arg;
            return error.UnknownFlag;
        }
    }

    if (res.require_sig and res.pubkey_hex == null) return error.MissingPubkey;
    return res;
}

pub fn isValidRepo(repo: []const u8) bool {
    if (repo.len < 3 or repo.len > MAX_REPO_BYTES) return false;
    if (std.mem.indexOf(u8, repo, "..") != null) return false;

    var slash_pos: ?usize = null;
    for (repo, 0..) |ch, idx| {
        if (ch == '/') {
            if (slash_pos != null) return false;
            slash_pos = idx;
            continue;
        }
        const ok = std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-';
        if (!ok) return false;
    }

    const sp = slash_pos orelse return false;
    return sp > 0 and sp + 1 < repo.len;
}

pub fn formatAssetName(
    os_tag: std.Target.Os.Tag,
    arch: std.Target.Cpu.Arch,
    use_io_uring: bool,
    out: *[64]u8,
) error{UnsupportedPlatform}![]const u8 {
    const name: []const u8 = switch (os_tag) {
        .macos => switch (arch) {
            .aarch64 => "eggs-macos-aarch64",
            .x86_64 => "eggs-macos-x86_64",
            else => return error.UnsupportedPlatform,
        },
        .linux => switch (arch) {
            .x86_64 => if (use_io_uring) "eggs-linux-x86_64" else "eggs-linux-x86_64-epoll",
            .aarch64 => if (use_io_uring) "eggs-linux-aarch64" else "eggs-linux-aarch64-epoll",
            else => return error.UnsupportedPlatform,
        },
        else => return error.UnsupportedPlatform,
    };
    assert(name.len <= out.len);
    @memcpy(out[0..name.len], name);
    return out[0..name.len];
}

pub fn parseTagName(json: []const u8) ?[]const u8 {
    const key = "\"tag_name\"";
    const ki = std.mem.indexOf(u8, json, key) orelse return null;

    var pos = ki + key.len;
    while (pos < json.len and (json[pos] == ' ' or json[pos] == '\t' or json[pos] == '\r' or json[pos] == '\n')) : (pos += 1) {}
    if (pos >= json.len or json[pos] != ':') return null;
    pos += 1;
    while (pos < json.len and (json[pos] == ' ' or json[pos] == '\t' or json[pos] == '\r' or json[pos] == '\n')) : (pos += 1) {}
    if (pos >= json.len or json[pos] != '"') return null;
    const start = pos + 1;

    const end = std.mem.indexOfScalarPos(u8, json, start, '"') orelse return null;
    const tag = json[start..end];
    if (tag.len == 0 or tag.len > MAX_TAG_BYTES) return null;
    if (std.mem.indexOf(u8, tag, "..") != null) return null;
    for (tag) |ch| {
        if (ch < 0x21 or ch >= 0x7f) return null;
        if (ch == '/' or ch == '\\' or ch == '?' or ch == '#' or ch == '%') return null;
    }
    return tag;
}

pub const DownloadUrls = struct {
    binary: []const u8,
    sums: []const u8,
    sig: []const u8,
};

pub fn formatApiUrl(repo: []const u8, out: *[MAX_URL_BYTES]u8) ![]const u8 {
    assert(isValidRepo(repo));
    return std.fmt.bufPrint(out, "https://api.github.com/repos/{s}/releases/latest", .{repo});
}

pub fn formatDownloadUrls(
    repo: []const u8,
    tag: []const u8,
    asset: []const u8,
    bin_out: *[MAX_URL_BYTES]u8,
    sums_out: *[MAX_URL_BYTES]u8,
    sig_out: *[MAX_URL_BYTES]u8,
) !DownloadUrls {
    assert(isValidRepo(repo));
    assert(tag.len > 0 and tag.len <= MAX_TAG_BYTES);
    assert(asset.len > 0);
    return .{
        .binary = try std.fmt.bufPrint(bin_out, "https://github.com/{s}/releases/download/{s}/{s}", .{ repo, tag, asset }),
        .sums = try std.fmt.bufPrint(sums_out, "https://github.com/{s}/releases/download/{s}/sha256sums.txt", .{ repo, tag }),
        .sig = try std.fmt.bufPrint(sig_out, "https://github.com/{s}/releases/download/{s}/sha256sums.txt.sig", .{ repo, tag }),
    };
}

/// Find the SHA-256 hex digest for `asset` in a sha256sum manifest
/// ("<64 hex>  <name>" or "<64 hex> *<name>"), normalized to lowercase.
pub fn expectedDigest(sums: []const u8, asset: []const u8) ?[64]u8 {
    assert(asset.len > 0);
    var lines = std.mem.splitScalar(u8, sums, '\n');
    var count: usize = 0;
    while (count < MAX_MANIFEST_LINES) : (count += 1) {
        const raw = lines.next() orelse break;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len < 66) continue;

        var hash_buf: [64]u8 = undefined;
        var ok = true;
        for (line[0..64], 0..) |ch, idx| {
            if (!std.ascii.isHex(ch)) {
                ok = false;
                break;
            }
            hash_buf[idx] = std.ascii.toLower(ch);
        }
        if (!ok) continue;

        var rest = std.mem.trimStart(u8, line[64..], " \t");
        if (rest.len > 0 and rest[0] == '*') rest = rest[1..];
        if (std.mem.eql(u8, rest, asset)) return hash_buf;
    }
    return null;
}

pub fn verifySha256(bytes: []const u8, expected_hex: *const [64]u8, got_out: *[64]u8) bool {
    const hex_chars = "0123456789abcdef";
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    for (digest, 0..) |b, idx| {
        got_out[idx * 2] = hex_chars[b >> 4];
        got_out[idx * 2 + 1] = hex_chars[b & 0x0f];
    }
    return std.crypto.timing_safe.eql([64]u8, got_out.*, expected_hex.*);
}

pub fn parseHexKey(hex: []const u8) error{InvalidPublicKey}![32]u8 {
    const trimmed = std.mem.trim(u8, hex, " \t\r\n");
    if (trimmed.len != 64) return error.InvalidPublicKey;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, trimmed) catch return error.InvalidPublicKey;
    return out;
}

pub fn parseHexSig(hex: []const u8) error{InvalidSignature}![64]u8 {
    const trimmed = std.mem.trim(u8, hex, " \t\r\n");
    if (trimmed.len != 128) return error.InvalidSignature;
    var out: [64]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, trimmed) catch return error.InvalidSignature;
    return out;
}

pub fn verifyManifestSignature(
    manifest: []const u8,
    sig_text: []const u8,
    pubkey_hex: []const u8,
) error{ InvalidPublicKey, InvalidSignature, SignatureVerificationFailed }!void {
    const pk_bytes = try parseHexKey(pubkey_hex);
    const sig_bytes = try parseHexSig(sig_text);
    const pk = std.crypto.sign.Ed25519.PublicKey.fromBytes(pk_bytes) catch
        return error.InvalidPublicKey;
    const sig = std.crypto.sign.Ed25519.Signature.fromBytes(sig_bytes);
    sig.verify(manifest, pk) catch return error.SignatureVerificationFailed;
}

pub fn resolveInstallPath(
    exe_path: ?[]const u8,
    home_env: ?[]const u8,
    out: *[config.MAX_PATH_BYTES]u8,
) error{ PathTooLong, NoInstallPath }![]const u8 {
    if (exe_path) |p| {
        if (p.len > 0 and std.fs.path.isAbsolute(p)) {
            if (p.len >= out.len) return error.PathTooLong;
            @memcpy(out[0..p.len], p);
            return out[0..p.len];
        }
    }
    if (home_env) |home| {
        if (home.len > 0) {
            const trimmed = if (home.len > 1 and home[home.len - 1] == '/') home[0 .. home.len - 1] else home;
            return std.fmt.bufPrint(out, "{s}/.local/bin/eggs", .{trimmed}) catch return error.PathTooLong;
        }
    }
    return error.NoInstallPath;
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

pub fn installVerifiedBinary(
    io: std.Io,
    dst_path: []const u8,
    bin_bytes: []const u8,
    sums_bytes: []const u8,
    asset: []const u8,
    sig_bytes: ?[]const u8,
    pubkey_hex: ?[]const u8,
    got_hex_out: *[64]u8,
) !void {
    assert(dst_path.len > 0);
    assert(asset.len > 0);
    if (bin_bytes.len == 0) return error.EmptyBinary;

    if (pubkey_hex) |pk_hex| {
        const sig = sig_bytes orelse return error.SignatureMissing;
        try verifyManifestSignature(sums_bytes, sig, pk_hex);
    }

    const want = expectedDigest(sums_bytes, asset) orelse return error.ChecksumMissing;
    if (!verifySha256(bin_bytes, &want, got_hex_out)) return error.ChecksumMismatch;

    if (std.fs.path.dirname(dst_path)) |dir_path| {
        if (dir_path.len > 0) {
            try std.Io.Dir.cwd().createDirPath(io, dir_path);
        }
    }
    try writeExecutableAtomic(io, dst_path, bin_bytes);
}

test "upgrade parseSemver and compareSemver" {
    try std.testing.expectEqual(Semver{ .major = 0, .minor = 1, .patch = 0 }, parseSemver("0.1.0").?);
    try std.testing.expectEqual(Semver{ .major = 1, .minor = 2, .patch = 3 }, parseSemver("  v1.2.3-rc1\n").?);
    try std.testing.expectEqual(Semver{ .major = 2, .minor = 0, .patch = 1 }, parseSemver("v2.0.1+build.7").?);

    try std.testing.expectEqual(@as(?Semver, null), parseSemver(""));
    try std.testing.expectEqual(@as(?Semver, null), parseSemver("v"));
    try std.testing.expectEqual(@as(?Semver, null), parseSemver("v-rc1"));
    try std.testing.expectEqual(@as(?Semver, null), parseSemver("1.2"));
    try std.testing.expectEqual(@as(?Semver, null), parseSemver("1.2.3.4"));
    try std.testing.expectEqual(@as(?Semver, null), parseSemver("1..3"));
    try std.testing.expectEqual(@as(?Semver, null), parseSemver("1.x.3"));

    try std.testing.expectEqual(std.math.Order.lt, compareSemver(.{ .major = 0, .minor = 1, .patch = 0 }, .{ .major = 1, .minor = 0, .patch = 0 }));
    try std.testing.expectEqual(std.math.Order.lt, compareSemver(.{ .major = 0, .minor = 1, .patch = 0 }, .{ .major = 0, .minor = 2, .patch = 0 }));
    try std.testing.expectEqual(std.math.Order.lt, compareSemver(.{ .major = 0, .minor = 1, .patch = 0 }, .{ .major = 0, .minor = 1, .patch = 1 }));
    try std.testing.expectEqual(std.math.Order.eq, compareSemver(.{ .major = 0, .minor = 1, .patch = 0 }, .{ .major = 0, .minor = 1, .patch = 0 }));
    try std.testing.expectEqual(std.math.Order.gt, compareSemver(.{ .major = 0, .minor = 2, .patch = 0 }, .{ .major = 0, .minor = 1, .patch = 9 }));
}

test "upgrade parseUpgradeArgs" {
    var bad: ?[]const u8 = null;

    const a0 = try parseUpgradeArgs(&.{}, null, &bad);
    try std.testing.expect(!a0.check_only and !a0.require_sig and !a0.show_help and a0.pubkey_hex == null);

    const a1 = try parseUpgradeArgs(&.{ "--check", "--require-sig", "--pubkey", "abcd" }, null, &bad);
    try std.testing.expect(a1.check_only and a1.require_sig);
    try std.testing.expectEqualStrings("abcd", a1.pubkey_hex.?);

    const a2 = try parseUpgradeArgs(&.{ "--require-sig", "--pubkey=ef01" }, "envpk", &bad);
    try std.testing.expectEqualStrings("ef01", a2.pubkey_hex.?);

    const a3 = try parseUpgradeArgs(&.{"--require-sig"}, " envpk\n", &bad);
    try std.testing.expectEqualStrings("envpk", a3.pubkey_hex.?);

    const a4 = try parseUpgradeArgs(&.{"--help"}, null, &bad);
    try std.testing.expect(a4.show_help);

    try std.testing.expectError(error.UnknownFlag, parseUpgradeArgs(&.{"--bogus"}, null, &bad));
    try std.testing.expectEqualStrings("--bogus", bad.?);
    try std.testing.expectError(error.MissingValue, parseUpgradeArgs(&.{"--pubkey"}, null, &bad));
    try std.testing.expectError(error.MissingValue, parseUpgradeArgs(&.{"--pubkey="}, null, &bad));
    try std.testing.expectError(error.MissingValue, parseUpgradeArgs(&.{ "--pubkey", "  " }, null, &bad));
    try std.testing.expectError(error.MissingPubkey, parseUpgradeArgs(&.{"--require-sig"}, null, &bad));

    var too_many: [MAX_ARGS + 1][]const u8 = @splat("--check");
    try std.testing.expectError(error.TooManyArgs, parseUpgradeArgs(&too_many, null, &bad));
}

test "upgrade isValidRepo formatAssetName parseTagName and urls" {
    try std.testing.expect(isValidRepo(DEFAULT_REPO));
    try std.testing.expect(isValidRepo("org-1/my_repo.2"));
    try std.testing.expect(!isValidRepo("ab"));
    try std.testing.expect(!isValidRepo("owner"));
    try std.testing.expect(!isValidRepo("owner/"));
    try std.testing.expect(!isValidRepo("/repo"));
    try std.testing.expect(!isValidRepo("a/b/c"));
    try std.testing.expect(!isValidRepo("a/../b"));
    try std.testing.expect(!isValidRepo("owner/re po"));

    var abuf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("eggs-macos-aarch64", try formatAssetName(.macos, .aarch64, true, &abuf));
    try std.testing.expectEqualStrings("eggs-macos-x86_64", try formatAssetName(.macos, .x86_64, true, &abuf));
    try std.testing.expectEqualStrings("eggs-linux-x86_64", try formatAssetName(.linux, .x86_64, true, &abuf));
    try std.testing.expectEqualStrings("eggs-linux-x86_64-epoll", try formatAssetName(.linux, .x86_64, false, &abuf));
    try std.testing.expectEqualStrings("eggs-linux-aarch64", try formatAssetName(.linux, .aarch64, true, &abuf));
    try std.testing.expectEqualStrings("eggs-linux-aarch64-epoll", try formatAssetName(.linux, .aarch64, false, &abuf));
    try std.testing.expectError(error.UnsupportedPlatform, formatAssetName(.windows, .x86_64, true, &abuf));
    try std.testing.expectError(error.UnsupportedPlatform, formatAssetName(.linux, .riscv64, true, &abuf));

    try std.testing.expectEqualStrings("v0.2.0", parseTagName("{\"tag_name\": \"v0.2.0\",\"name\":\"x\"}").?);
    try std.testing.expectEqualStrings("v1.0.0-rc1", parseTagName("{\"tag_name\":\"v1.0.0-rc1\"}").?);
    try std.testing.expectEqual(@as(?[]const u8, null), parseTagName("{\"name\":\"none\"}"));
    try std.testing.expectEqual(@as(?[]const u8, null), parseTagName("{\"tag_name\": \"../bad\"}"));
    try std.testing.expectEqual(@as(?[]const u8, null), parseTagName("{\"tag_name\": \"v1/2\"}"));
    try std.testing.expectEqual(@as(?[]const u8, null), parseTagName("{\"tag_name\": \"v1 2\"}"));
    try std.testing.expectEqual(@as(?[]const u8, null), parseTagName("{\"tag_name\": \"\"}"));
    try std.testing.expectEqual(@as(?[]const u8, null), parseTagName("{\"tag_name\" \"v1.0.0\"}"));
    try std.testing.expectEqual(@as(?[]const u8, null), parseTagName("{\"tag_name\": v1.0.0}"));
    try std.testing.expectEqual(@as(?[]const u8, null), parseTagName("{\"tag_name\": \"v1.0.0"));

    var api_buf: [MAX_URL_BYTES]u8 = undefined;
    var bin_buf: [MAX_URL_BYTES]u8 = undefined;
    var sums_buf: [MAX_URL_BYTES]u8 = undefined;
    var sig_buf: [MAX_URL_BYTES]u8 = undefined;
    const api = try formatApiUrl(DEFAULT_REPO, &api_buf);
    try std.testing.expectEqualStrings("https://api.github.com/repos/AbdElMajidOuhamane/eggs/releases/latest", api);
    const urls = try formatDownloadUrls(DEFAULT_REPO, "v0.2.0", "eggs-macos-aarch64", &bin_buf, &sums_buf, &sig_buf);
    try std.testing.expectEqualStrings("https://github.com/AbdElMajidOuhamane/eggs/releases/download/v0.2.0/eggs-macos-aarch64", urls.binary);
    try std.testing.expectEqualStrings("https://github.com/AbdElMajidOuhamane/eggs/releases/download/v0.2.0/sha256sums.txt", urls.sums);
    try std.testing.expectEqualStrings("https://github.com/AbdElMajidOuhamane/eggs/releases/download/v0.2.0/sha256sums.txt.sig", urls.sig);
}

test "upgrade expectedDigest verifySha256 and Ed25519 manifest signature" {
    const sums = "short\n" ++
        "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz  eggs-bad\n" ++
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA  eggs-linux-x86_64\n" ++
        "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb *eggs-macos-aarch64\n";
    try std.testing.expectEqualStrings(
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        &expectedDigest(sums, "eggs-linux-x86_64").?,
    );
    try std.testing.expectEqualStrings(
        "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        &expectedDigest(sums, "eggs-macos-aarch64").?,
    );
    try std.testing.expectEqual(@as(?[64]u8, null), expectedDigest(sums, "eggs-missing"));

    const payload = "hello eggs";
    var good_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload, &good_digest, .{});
    const good_hex = std.fmt.bytesToHex(good_digest, .lower);
    var got_hex: [64]u8 = undefined;
    try std.testing.expect(verifySha256(payload, &good_hex, &got_hex));
    try std.testing.expectEqualStrings(&good_hex, &got_hex);

    const bad_hex: [64]u8 = @splat('0');
    try std.testing.expect(!verifySha256(payload, &bad_hex, &got_hex));

    const seed: [32]u8 = @splat(0x42);
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    const pk_hex = std.fmt.bytesToHex(kp.public_key.toBytes(), .lower);
    const sig = try kp.sign(sums, null);
    const sig_hex = std.fmt.bytesToHex(sig.toBytes(), .lower);
    try verifyManifestSignature(sums, &sig_hex, &pk_hex);

    const tampered = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc  eggs-linux-x86_64\n";
    try std.testing.expectError(error.SignatureVerificationFailed, verifyManifestSignature(tampered, &sig_hex, &pk_hex));
    try std.testing.expectError(error.InvalidPublicKey, verifyManifestSignature(sums, &sig_hex, "abcd"));
    try std.testing.expectError(error.InvalidSignature, verifyManifestSignature(sums, "1234", &pk_hex));
}

test "upgrade resolveInstallPath and installVerifiedBinary" {
    var path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    try std.testing.expectEqualStrings("/usr/local/bin/eggs", try resolveInstallPath("/usr/local/bin/eggs", "/home/u", &path_buf));
    try std.testing.expectEqualStrings("/home/u/.local/bin/eggs", try resolveInstallPath("eggs", "/home/u/", &path_buf));
    try std.testing.expectError(error.NoInstallPath, resolveInstallPath("eggs", null, &path_buf));
    var huge_path: [config.MAX_PATH_BYTES + 1]u8 = @splat('a');
    huge_path[0] = '/';
    try std.testing.expectError(error.PathTooLong, resolveInstallPath(&huge_path, null, &path_buf));

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const root = "/tmp/eggs-upgrade-test";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const dst = root ++ "/bin/eggs";
    const bin = "#!/bin/sh\necho 'eggs 9.9.9'\n";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bin, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    var sums_buf: [128]u8 = undefined;
    const sums = try std.fmt.bufPrint(&sums_buf, "{s}  eggs-macos-aarch64\n", .{&hex});

    const seed: [32]u8 = @splat(0x24);
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    const pk_hex = std.fmt.bytesToHex(kp.public_key.toBytes(), .lower);
    const sig = try kp.sign(sums, null);
    const sig_hex = std.fmt.bytesToHex(sig.toBytes(), .lower);

    var got_hex: [64]u8 = undefined;
    try std.testing.expectError(error.EmptyBinary, installVerifiedBinary(io, dst, "", sums, "eggs-macos-aarch64", &sig_hex, &pk_hex, &got_hex));
    try std.testing.expectError(error.SignatureMissing, installVerifiedBinary(io, dst, bin, sums, "eggs-macos-aarch64", null, &pk_hex, &got_hex));
    try std.testing.expectError(error.ChecksumMissing, installVerifiedBinary(io, dst, bin, sums, "eggs-other", null, null, &got_hex));
    try std.testing.expectError(error.ChecksumMismatch, installVerifiedBinary(io, dst, "tampered", sums, "eggs-macos-aarch64", &sig_hex, &pk_hex, &got_hex));

    try installVerifiedBinary(io, dst, bin, sums, "eggs-macos-aarch64", &sig_hex, &pk_hex, &got_hex);
    try std.testing.expectEqualStrings(&hex, &got_hex);

    const installed = try std.Io.Dir.cwd().readFileAlloc(io, dst, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(installed);
    try std.testing.expectEqualStrings(bin, installed);

    var z_dst: [config.MAX_PATH_BYTES + 1]u8 = undefined;
    @memcpy(z_dst[0..dst.len], dst);
    z_dst[dst.len] = 0;
    try std.testing.expectEqual(@as(c_int, 0), std.c.access(@ptrCast(&z_dst), std.c.X_OK));

    // A failed upgrade must leave the existing binary intact.
    try std.testing.expectError(error.ChecksumMismatch, installVerifiedBinary(io, dst, "bad", sums, "eggs-macos-aarch64", null, null, &got_hex));
    const still_there = try std.Io.Dir.cwd().readFileAlloc(io, dst, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(still_there);
    try std.testing.expectEqualStrings(bin, still_there);
}
