//! Zero-allocation stack-buffered structured JSONL event logger.

const std = @import("std");
const assert = std.debug.assert;

fn wallMs() i64 {
    var ts: std.c.timespec = undefined;
    const rc = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    assert(rc == 0);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

pub fn emit(
    node_id: []const u8,
    event: []const u8,
    app: []const u8,
    egg_id: []const u8,
    comptime extra_fmt: []const u8,
    extra_args: anytype,
) void {
    var buf: [512]u8 = undefined;
    const prefix = std.fmt.bufPrint(
        &buf,
        "{{\"ts\":{d},\"node\":\"{s}\",\"event\":\"{s}\",\"app\":\"{s}\",\"egg\":\"{s}\"",
        .{ wallMs(), node_id, event, app, egg_id },
    ) catch return;

    var pos = prefix.len;
    if (extra_fmt.len > 0) {
        const extra = std.fmt.bufPrint(buf[pos..], "," ++ extra_fmt, extra_args) catch return;
        pos += extra.len;
    }

    if (pos + 2 > buf.len) return;
    buf[pos] = '}';
    buf[pos + 1] = '\n';
    pos += 2;

    std.debug.print("{s}", .{buf[0..pos]});
}
