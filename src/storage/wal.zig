//! SQLite WAL binary header/frame parser, checksum verifier, incremental delta
//! extractor, manifest JSON codec, and WAL tail recovery writer.

const std = @import("std");
const assert = std.debug.assert;
const config = @import("../core/config.zig");

pub const WAL_HEADER_SIZE: usize = 32;
pub const WAL_FRAME_HEADER_SIZE: usize = 24;
pub const WAL_MAGIC_LE: u32 = 0x377f0682;
pub const WAL_MAGIC_BE: u32 = 0x377f0683;
pub const WAL_FORMAT_VERSION: u32 = 3007000;
pub const MAX_WAL_FRAMES: usize = 4096;

pub const WalHeader = struct {
    magic: u32,
    format_version: u32,
    page_size: u32,
    checkpoint_seq: u32,
    salt1: u32,
    salt2: u32,
    cksum1: u32,
    cksum2: u32,

    pub fn bigEndianChecksum(self: WalHeader) bool {
        return self.magic == WAL_MAGIC_BE;
    }
};

pub const WalSummary = struct {
    header: WalHeader,
    valid_frames: u32,
    valid_bytes: usize,
};

pub const WalManifest = struct {
    base_epoch: u64,
    wal_seq: u32,
    frame_count: u32,
    page_size: u32,
};

pub const WalError = error{
    InvalidMagic,
    InvalidFormat,
    InvalidPageSize,
    InvalidChecksum,
    InvalidManifest,
};

pub fn walChecksum(data: []const u8, big_endian: bool, s0_in: u32, s1_in: u32) struct { u32, u32 } {
    assert(data.len % 8 == 0);
    var s0: u32 = s0_in;
    var s1: u32 = s1_in;
    var i: usize = 0;
    while (i < data.len) : (i += 8) {
        const x0 = std.mem.readInt(u32, data[i..][0..4], if (big_endian) .big else .little);
        const x1 = std.mem.readInt(u32, data[i + 4 ..][0..4], if (big_endian) .big else .little);
        s0 +%= x0 +% s1;
        s1 +%= x1 +% s0;
    }
    return .{ s0, s1 };
}

pub fn parseWalHeader(buf: []const u8) WalError!WalHeader {
    if (buf.len < WAL_HEADER_SIZE) return WalError.InvalidFormat;
    const magic = std.mem.readInt(u32, buf[0..4], .big);
    if (magic != WAL_MAGIC_LE and magic != WAL_MAGIC_BE) return WalError.InvalidMagic;
    const fmt_ver = std.mem.readInt(u32, buf[4..8], .big);
    if (fmt_ver != WAL_FORMAT_VERSION) return WalError.InvalidFormat;
    const page_size = std.mem.readInt(u32, buf[8..12], .big);
    if (page_size < 512 or page_size > 65536 or (page_size & (page_size - 1)) != 0) {
        return WalError.InvalidPageSize;
    }

    const hdr: WalHeader = .{
        .magic = magic,
        .format_version = fmt_ver,
        .page_size = page_size,
        .checkpoint_seq = std.mem.readInt(u32, buf[12..16], .big),
        .salt1 = std.mem.readInt(u32, buf[16..20], .big),
        .salt2 = std.mem.readInt(u32, buf[20..24], .big),
        .cksum1 = std.mem.readInt(u32, buf[24..28], .big),
        .cksum2 = std.mem.readInt(u32, buf[28..32], .big),
    };
    const ck = walChecksum(buf[0..24], hdr.bigEndianChecksum(), 0, 0);
    if (ck[0] != hdr.cksum1 or ck[1] != hdr.cksum2) return WalError.InvalidChecksum;
    return hdr;
}

pub fn inspectWal(wal_bytes: []const u8) WalError!WalSummary {
    const hdr = try parseWalHeader(wal_bytes);
    const frame_size: usize = WAL_FRAME_HEADER_SIZE + hdr.page_size;
    var s0: u32 = hdr.cksum1;
    var s1: u32 = hdr.cksum2;
    var pos: usize = WAL_HEADER_SIZE;
    var frames: u32 = 0;

    while (frames < MAX_WAL_FRAMES and pos + frame_size <= wal_bytes.len) : (frames += 1) {
        const fh = wal_bytes[pos .. pos + WAL_FRAME_HEADER_SIZE];
        const salt1 = std.mem.readInt(u32, fh[8..12], .big);
        const salt2 = std.mem.readInt(u32, fh[12..16], .big);
        if (salt1 != hdr.salt1 or salt2 != hdr.salt2) break;

        const c1 = std.mem.readInt(u32, fh[16..20], .big);
        const c2 = std.mem.readInt(u32, fh[20..24], .big);
        const ck1 = walChecksum(fh[0..8], hdr.bigEndianChecksum(), s0, s1);
        const page = wal_bytes[pos + WAL_FRAME_HEADER_SIZE .. pos + frame_size];
        const ck2 = walChecksum(page, hdr.bigEndianChecksum(), ck1[0], ck1[1]);
        if (ck2[0] != c1 or ck2[1] != c2) break;

        s0 = ck2[0];
        s1 = ck2[1];
        pos += frame_size;
    }

    return .{
        .header = hdr,
        .valid_frames = frames,
        .valid_bytes = pos,
    };
}

pub fn extractWalDelta(wal_bytes: []const u8, prev_offset: usize) ?[]const u8 {
    const summary = inspectWal(wal_bytes) catch return null;
    if (summary.valid_frames == 0) return null;
    if (summary.valid_bytes <= prev_offset) return null;
    const start = if (prev_offset < WAL_HEADER_SIZE) 0 else prev_offset;
    return wal_bytes[start..summary.valid_bytes];
}

pub fn formatManifest(out: []u8, m: WalManifest) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(
        out,
        "{{\"base_epoch\":{d},\"wal_seq\":{d},\"frame_count\":{d},\"page_size\":{d}}}",
        .{ m.base_epoch, m.wal_seq, m.frame_count, m.page_size },
    );
}

pub fn parseManifest(json: []const u8) WalError!WalManifest {
    const base_epoch = parseJsonU64(json, "base_epoch") orelse return WalError.InvalidManifest;
    const wal_seq = parseJsonU32(json, "wal_seq") orelse return WalError.InvalidManifest;
    const frame_count = parseJsonU32(json, "frame_count") orelse return WalError.InvalidManifest;
    const page_size = parseJsonU32(json, "page_size") orelse return WalError.InvalidManifest;
    return .{
        .base_epoch = base_epoch,
        .wal_seq = wal_seq,
        .frame_count = frame_count,
        .page_size = page_size,
    };
}

fn parseJsonU64(json: []const u8, field: []const u8) ?u64 {
    var key_buf: [48]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "\"{s}\":", .{field}) catch return null;
    const idx = std.mem.indexOf(u8, json, key) orelse return null;
    var pos = idx + key.len;
    while (pos < json.len and (json[pos] == ' ' or json[pos] == '\t')) : (pos += 1) {}
    const start = pos;
    while (pos < json.len and json[pos] >= '0' and json[pos] <= '9') : (pos += 1) {}
    if (pos == start) return null;
    return std.fmt.parseInt(u64, json[start..pos], 10) catch null;
}

fn parseJsonU32(json: []const u8, field: []const u8) ?u32 {
    const v = parseJsonU64(json, field) orelse return null;
    if (v > std.math.maxInt(u32)) return null;
    return @intCast(v);
}

pub fn writeWalSegment(
    io: std.Io,
    db_path: []const u8,
    seg_bytes: []const u8,
    truncate_first: bool,
) !void {
    var wal_path_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const wal_path = try std.fmt.bufPrint(&wal_path_buf, "{s}-wal", .{db_path});
    if (truncate_first) {
        const f = try std.Io.Dir.cwd().createFile(io, wal_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, seg_bytes);
        return;
    }
    const f = try std.Io.Dir.cwd().openFile(io, wal_path, .{ .mode = .read_write });
    defer f.close(io);
    const stat = try f.stat(io);
    var wbuf: [4096]u8 = undefined;
    var w = f.writer(io, &wbuf);
    try w.seekTo(stat.size);
    try w.interface.writeAll(seg_bytes);
    try w.interface.flush();
}

pub fn removeLocalWalFiles(io: std.Io, db_path: []const u8) void {
    var wal_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    if (std.fmt.bufPrint(&wal_buf, "{s}-wal", .{db_path})) |wal_path| {
        std.Io.Dir.cwd().deleteFile(io, wal_path) catch {};
    } else |_| {}
    var shm_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    if (std.fmt.bufPrint(&shm_buf, "{s}-shm", .{db_path})) |shm_path| {
        std.Io.Dir.cwd().deleteFile(io, shm_path) catch {};
    } else |_| {}
}

pub fn validateLocalWal(io: std.Io, allocator: std.mem.Allocator, db_path: []const u8) ?usize {
    var wal_buf: [config.MAX_PATH_BYTES]u8 = undefined;
    const wal_path = std.fmt.bufPrint(&wal_buf, "{s}-wal", .{db_path}) catch return null;
    const f = std.Io.Dir.cwd().openFile(io, wal_path, .{}) catch return null;
    defer f.close(io);
    const stat = f.stat(io) catch return null;
    if (stat.size < WAL_HEADER_SIZE or stat.size > config.MAX_SNAPSHOT_BYTES) return null;

    const bytes = allocator.alloc(u8, @intCast(stat.size)) catch return null;
    defer allocator.free(bytes);
    var rbuf: [4096]u8 = undefined;
    var r = f.reader(io, &rbuf);
    var total: usize = 0;
    while (total < bytes.len) {
        const n = r.interface.readSliceShort(bytes[total..]) catch return null;
        if (n == 0) break;
        total += n;
    }
    if (total == 0) return null;
    const summary = inspectWal(bytes[0..total]) catch return null;
    if (summary.valid_frames == 0 or summary.valid_bytes != total) return null;
    return summary.valid_bytes;
}

fn buildTestWalFrame(
    out: []u8,
    page_size: u32,
    page_num: u32,
    db_pages: u32,
    salt1: u32,
    salt2: u32,
    s0_in: u32,
    s1_in: u32,
    fill: u8,
) struct { u32, u32 } {
    std.mem.writeInt(u32, out[0..4], page_num, .big);
    std.mem.writeInt(u32, out[4..8], db_pages, .big);
    std.mem.writeInt(u32, out[8..12], salt1, .big);
    std.mem.writeInt(u32, out[12..16], salt2, .big);
    const page = out[WAL_FRAME_HEADER_SIZE .. WAL_FRAME_HEADER_SIZE + page_size];
    @memset(page, fill);
    const ck1 = walChecksum(out[0..8], false, s0_in, s1_in);
    const ck2 = walChecksum(page, false, ck1[0], ck1[1]);
    std.mem.writeInt(u32, out[16..20], ck2[0], .big);
    std.mem.writeInt(u32, out[20..24], ck2[1], .big);
    return ck2;
}

test "wal header, frame checksums, delta extraction, manifest round-trip" {
    const page_size: u32 = 512;
    const frame_sz = WAL_FRAME_HEADER_SIZE + page_size;
    var wal_buf: [WAL_HEADER_SIZE + frame_sz * 2]u8 = undefined;

    std.mem.writeInt(u32, wal_buf[0..4], WAL_MAGIC_LE, .big);
    std.mem.writeInt(u32, wal_buf[4..8], WAL_FORMAT_VERSION, .big);
    std.mem.writeInt(u32, wal_buf[8..12], page_size, .big);
    std.mem.writeInt(u32, wal_buf[12..16], 1, .big);
    std.mem.writeInt(u32, wal_buf[16..20], 0x11223344, .big);
    std.mem.writeInt(u32, wal_buf[20..24], 0x55667788, .big);
    const hck = walChecksum(wal_buf[0..24], false, 0, 0);
    std.mem.writeInt(u32, wal_buf[24..28], hck[0], .big);
    std.mem.writeInt(u32, wal_buf[28..32], hck[1], .big);

    const ck1 = buildTestWalFrame(wal_buf[WAL_HEADER_SIZE..], page_size, 1, 2, 0x11223344, 0x55667788, hck[0], hck[1], 0xAA);
    _ = buildTestWalFrame(wal_buf[WAL_HEADER_SIZE + frame_sz ..], page_size, 2, 2, 0x11223344, 0x55667788, ck1[0], ck1[1], 0xBB);

    const s = try inspectWal(&wal_buf);
    try std.testing.expectEqual(@as(u32, 2), s.valid_frames);
    try std.testing.expectEqual(wal_buf.len, s.valid_bytes);

    const d1 = extractWalDelta(wal_buf[0 .. WAL_HEADER_SIZE + frame_sz], 0).?;
    try std.testing.expectEqual(WAL_HEADER_SIZE + frame_sz, d1.len);

    const d2 = extractWalDelta(&wal_buf, WAL_HEADER_SIZE + frame_sz).?;
    try std.testing.expectEqual(frame_sz, d2.len);
    try std.testing.expectEqual(@as(?[]const u8, null), extractWalDelta(&wal_buf, wal_buf.len));

    // Corrupt second frame checksum -> stops at 1 valid frame.
    wal_buf[wal_buf.len - 1] ^= 0xff;
    const s_bad = try inspectWal(&wal_buf);
    try std.testing.expectEqual(@as(u32, 1), s_bad.valid_frames);

    var mbuf: [128]u8 = undefined;
    const mjson = try formatManifest(&mbuf, .{ .base_epoch = 7, .wal_seq = 3, .frame_count = 12, .page_size = 4096 });
    const parsed = try parseManifest(mjson);
    try std.testing.expectEqual(@as(u64, 7), parsed.base_epoch);
    try std.testing.expectEqual(@as(u32, 3), parsed.wal_seq);
    try std.testing.expectEqual(@as(u32, 12), parsed.frame_count);
    try std.testing.expectEqual(@as(u32, 4096), parsed.page_size);

    try std.testing.expectError(WalError.InvalidManifest, parseManifest("{\"base_epoch\":1}"));
    try std.testing.expectError(WalError.InvalidManifest, parseManifest("{\"base_epoch\":1,\"wal_seq\":2}"));
    try std.testing.expectError(WalError.InvalidManifest, parseManifest("{\"base_epoch\":1,\"wal_seq\":2,\"frame_count\":3}"));
}

test "wal validateLocalWal and removeLocalWalFiles" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tmp_root = "/tmp/eggs-wal-validate-test";
    std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, tmp_root);

    const db_path = "/tmp/eggs-wal-validate-test/egg.db";
    const page_size: u32 = 512;
    const frame_sz = WAL_FRAME_HEADER_SIZE + page_size;
    var wal_buf: [WAL_HEADER_SIZE + frame_sz]u8 = undefined;
    std.mem.writeInt(u32, wal_buf[0..4], WAL_MAGIC_LE, .big);
    std.mem.writeInt(u32, wal_buf[4..8], WAL_FORMAT_VERSION, .big);
    std.mem.writeInt(u32, wal_buf[8..12], page_size, .big);
    std.mem.writeInt(u32, wal_buf[12..16], 1, .big);
    std.mem.writeInt(u32, wal_buf[16..20], 0x11223344, .big);
    std.mem.writeInt(u32, wal_buf[20..24], 0x55667788, .big);
    const hck = walChecksum(wal_buf[0..24], false, 0, 0);
    std.mem.writeInt(u32, wal_buf[24..28], hck[0], .big);
    std.mem.writeInt(u32, wal_buf[28..32], hck[1], .big);
    const fck = buildTestWalFrame(wal_buf[WAL_HEADER_SIZE..], page_size, 1, 1, 0x11223344, 0x55667788, hck[0], hck[1], 0xCC);

    try writeWalSegment(io, db_path, &wal_buf, true);
    try std.testing.expectEqual(@as(?usize, wal_buf.len), validateLocalWal(io, std.testing.allocator, db_path));

    // Append a second valid frame segment and verify combined validation.
    var frame2: [frame_sz]u8 = undefined;
    _ = buildTestWalFrame(&frame2, page_size, 2, 2, 0x11223344, 0x55667788, fck[0], fck[1], 0xDD);
    try writeWalSegment(io, db_path, &frame2, false);
    try std.testing.expectEqual(@as(?usize, wal_buf.len + frame2.len), validateLocalWal(io, std.testing.allocator, db_path));

    // Mismatched salt stops inspectWal at 0 frames.
    var bad_salt = wal_buf;
    std.mem.writeInt(u32, bad_salt[WAL_HEADER_SIZE + 8 ..][0..4], 0xdeadbeef, .big);
    const s_salt = try inspectWal(&bad_salt);
    try std.testing.expectEqual(@as(u32, 0), s_salt.valid_frames);

    // Trailing corrupt byte must cause validation to fail.
    wal_buf[wal_buf.len - 1] ^= 0x01;
    try writeWalSegment(io, db_path, &wal_buf, true);
    try std.testing.expectEqual(@as(?usize, null), validateLocalWal(io, std.testing.allocator, db_path));

    removeLocalWalFiles(io, db_path);
    try std.testing.expectEqual(@as(?usize, null), validateLocalWal(io, std.testing.allocator, db_path));
}
