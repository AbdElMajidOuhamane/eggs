//! Native Zig micro-benchmark suite.
//!
//! Run in ReleaseFast: `zig build bench -Doptimize=ReleaseFast`
//! Measures:
//!   - Throughput (ops/sec)
//!   - Latency distribution (p50, p99, p99.9 in ns/us)
//!   - Allocation discipline via CountingAllocator (asserts 0 hot-path allocs
//!     for zero-alloc subsystems)

const std = @import("std");
const assert = std.debug.assert;
const CountingAllocator = @import("core/counting_allocator.zig").CountingAllocator;
const config = @import("core/config.zig");
const pool_mod = @import("core/pool.zig");
const ui = @import("core/ui.zig");
const http = @import("net/http.zig");
const alarm_mod = @import("lifecycle/alarm.zig");
const egg_table = @import("lifecycle/egg_table.zig");
const upstream_pool_mod = @import("net/upstream_pool.zig");
const s3_worker = @import("storage/s3_worker.zig");
const xev = @import("xev");

const SAMPLES: usize = 512;

fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    const rc = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    assert(rc == 0);
    return @intCast(@as(i64, ts.sec) * std.time.ns_per_s + ts.nsec);
}

fn pct(sorted: []const u64, p: f64) u64 {
    const idx_f = p * @as(f64, @floatFromInt(sorted.len - 1));
    const idx: usize = @intFromFloat(idx_f);
    return sorted[idx];
}

fn report(
    name: []const u8,
    total_ns: u64,
    total_ops: usize,
    samples: []u64,
    allocs: usize,
    bytes: usize,
    assert_zero_alloc: bool,
) void {
    if (assert_zero_alloc) {
        assert(allocs == 0);
        assert(bytes == 0);
    }
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const ops_s = @as(f64, @floatFromInt(total_ops)) / (@as(f64, @floatFromInt(total_ns)) / 1e9);
    const p50_us = @as(f64, @floatFromInt(pct(samples, 0.50))) / 1e3;
    const p99_us = @as(f64, @floatFromInt(pct(samples, 0.99))) / 1e3;
    const p999_us = @as(f64, @floatFromInt(pct(samples, 0.999))) / 1e3;
    std.debug.print(
        "{s: <22} | {d: >11.0} ops/s | p50={d: >7.2}us | p99={d: >7.2}us | p99.9={d: >7.2}us | allocs={d: >6} | bytes={d}\n",
        .{ name, ops_s, p50_us, p99_us, p999_us, allocs, bytes },
    );
}

pub fn main() !void {
    var ca: CountingAllocator = .{ .base = std.heap.smp_allocator };
    _ = ca.allocator();

    std.debug.print("\n=== Native Zig Benchmarks ===\n", .{});
    std.debug.print("{s: <22} | {s: >17} | {s: >12} | {s: >12} | {s: >14} | {s: >13} | {s}\n", .{
        "Benchmark", "Throughput", "p50", "p99", "p99.9", "Allocs", "Bytes",
    });
    const sep: [112]u8 = @splat('-');
    std.debug.print("{s}\n", .{&sep});

    var samples: [SAMPLES]u64 = undefined;

    // 1. HTTP/1.1 request parser + multi-app route match (0 allocs)
    {
        const raw = "POST /apps/router/eggs/default/route HTTP/1.1\r\nHost: 127.0.0.1:8787\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}";
        ca.reset();
        const batch: usize = 64;
        const t0 = nowNs();
        for (0..SAMPLES) |i| {
            const s0 = nowNs();
            for (0..batch) |_| {
                const res = http.parseRequest(raw);
                std.mem.doNotOptimizeAway(res);
            }
            samples[i] = (nowNs() - s0) / batch;
        }
        report("http_parse_req", nowNs() - t0, SAMPLES * batch, &samples, ca.alloc_count, ca.bytes_allocated, true);
    }

    // 2. HTTP forward request rewrite (0 allocs)
    {
        const raw = "POST /apps/router/eggs/default/route HTTP/1.1\r\nHost: 127.0.0.1:8787\r\nContent-Length: 2\r\n\r\n{}";
        const parsed = switch (http.parseRequest(raw)) {
            .ok => |r| r,
            else => unreachable,
        };
        var out: [1024]u8 = undefined;
        ca.reset();
        const batch: usize = 64;
        const t0 = nowNs();
        for (0..SAMPLES) |i| {
            const s0 = nowNs();
            for (0..batch) |_| {
                const n = try http.buildForwardRequest(&out, parsed, raw);
                std.mem.doNotOptimizeAway(n);
            }
            samples[i] = (nowNs() - s0) / batch;
        }
        report("http_build_fwd", nowNs() - t0, SAMPLES * batch, &samples, ca.alloc_count, ca.bytes_allocated, true);
    }

    // 3. HTTP Connection: close header injection (0 allocs)
    {
        const resp_src = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}";
        var buf: [256]u8 = undefined;
        ca.reset();
        const batch: usize = 64;
        const t0 = nowNs();
        for (0..SAMPLES) |i| {
            const s0 = nowNs();
            for (0..batch) |_| {
                @memcpy(buf[0..resp_src.len], resp_src);
                const n = http.injectConnectionClose(&buf, resp_src.len);
                std.mem.doNotOptimizeAway(n);
            }
            samples[i] = (nowNs() - s0) / batch;
        }
        report("http_inject_close", nowNs() - t0, SAMPLES * batch, &samples, ca.alloc_count, ca.bytes_allocated, true);
    }

    // 4. StaticSlotPool acquire + release (0 allocs)
    {
        var pool: pool_mod.StaticSlotPool(config.MAX_EGGS) = .{};
        pool.init();
        ca.reset();
        const batch: usize = 128;
        const t0 = nowNs();
        for (0..SAMPLES) |i| {
            const s0 = nowNs();
            for (0..batch) |_| {
                const slot = pool.acquire().?;
                pool.release(slot);
            }
            samples[i] = (nowNs() - s0) / batch;
        }
        report("pool_acq_rel", nowNs() - t0, SAMPLES * batch, &samples, ca.alloc_count, ca.bytes_allocated, true);
    }

    // 5. AlarmTable set + popDue (0 allocs)
    {
        var alarms: alarm_mod.AlarmTable = .{};
        alarms.init();
        var out_app: u8 = 0;
        var out_id: [config.MAX_EGG_ID_LEN]u8 = undefined;
        ca.reset();
        const batch: usize = 64;
        const t0 = nowNs();
        for (0..SAMPLES) |i| {
            const s0 = nowNs();
            for (0..batch) |_| {
                try alarms.set(0, "alice", 1000);
                const popped = alarms.popDue(1000, &out_app, &out_id);
                std.mem.doNotOptimizeAway(popped);
            }
            samples[i] = (nowNs() - s0) / batch;
        }
        report("alarm_set_pop", nowNs() - t0, SAMPLES * batch, &samples, ca.alloc_count, ca.bytes_allocated, true);
    }

    // 6. EggTable.findByKey SoA scan (0 allocs)
    {
        const tbl = try std.heap.smp_allocator.create(egg_table.EggTable);
        defer std.heap.smp_allocator.destroy(tbl);
        tbl.init();
        for (0..32) |k| {
            var id_buf: [16]u8 = undefined;
            const id = std.fmt.bufPrint(&id_buf, "egg-{d}", .{k}) catch unreachable;
            _ = tbl.allocateSlot(0, id, 19000, 100).?;
        }
        ca.reset();
        const batch: usize = 64;
        const t0 = nowNs();
        for (0..SAMPLES) |i| {
            const s0 = nowNs();
            for (0..batch) |_| {
                const found = tbl.findByKey(0, "egg-31");
                std.mem.doNotOptimizeAway(found);
            }
            samples[i] = (nowNs() - s0) / batch;
        }
        report("egg_find_by_key", nowNs() - t0, SAMPLES * batch, &samples, ca.alloc_count, ca.bytes_allocated, true);
    }

    // 7. UI lifecycle event formatter (0 allocs)
    {
        var buf: [512]u8 = undefined;
        ca.reset();
        const batch: usize = 64;
        const t0 = nowNs();
        for (0..SAMPLES) |i| {
            const s0 = nowNs();
            for (0..batch) |_| {
                const line = ui.formatEventPretty(&buf, 1798067339926, "egg_hatch", "default", "alice", "\"port\":19000,\"pid\":42", false);
                std.mem.doNotOptimizeAway(line.len);
            }
            samples[i] = (nowNs() - s0) / batch;
        }
        report("ui_format_event", nowNs() - t0, SAMPLES * batch, &samples, ca.alloc_count, ca.bytes_allocated, true);
    }

    // 8. CLI config.parseArgs (0 allocs)
    {
        const argv = [_][]const u8{
            "eggs",
            "--entry",
            "examples/slack/channel.js",
            "--app",
            "workspace=examples/slack/workspace.js",
            "--port",
            "8787",
            "--idle-ms",
            "15000",
        };
        ca.reset();
        const batch: usize = 64;
        const t0 = nowNs();
        for (0..SAMPLES) |i| {
            const s0 = nowNs();
            for (0..batch) |_| {
                const cfg = try config.parseArgs(&argv);
                std.mem.doNotOptimizeAway(cfg.port);
            }
            samples[i] = (nowNs() - s0) / batch;
        }
        report("config_parse_args", nowNs() - t0, SAMPLES * batch, &samples, ca.alloc_count, ca.bytes_allocated, true);
    }

    // 9. PeerPool acquire / release (0 allocs)
    {
        var pp: upstream_pool_mod.PeerPool = .{};
        pp.init();
        const addr = try std.Io.net.IpAddress.parse("10.0.0.2", 8787);
        pp.release(addr, xev.TCP.initFd(100), 1000);
        ca.reset();
        const batch: usize = 512;
        const t0 = nowNs();
        for (0..SAMPLES) |i| {
            const s0 = nowNs();
            for (0..batch) |_| {
                const got = pp.acquire(addr).?;
                pp.release(addr, got, 1000);
            }
            samples[i] = (nowNs() - s0) / batch;
        }
        pp.in_use = @splat(false);
        pp.count = 0;
        report("peer_pool_acq_rel", nowNs() - t0, SAMPLES * batch, &samples, ca.alloc_count, ca.bytes_allocated, true);
    }

    // 10. S3 RingQueue push / pop (0 allocs)
    {
        var rq: s3_worker.RingQueue(u64, 64) = .{};
        rq.init();
        ca.reset();
        const batch: usize = 512;
        const t0 = nowNs();
        for (0..SAMPLES) |i| {
            const s0 = nowNs();
            for (0..batch) |j| {
                const ok = rq.push(j);
                assert(ok);
                const got = rq.pop().?;
                std.mem.doNotOptimizeAway(got);
            }
            samples[i] = (nowNs() - s0) / batch;
        }
        report("s3_ring_push_pop", nowNs() - t0, SAMPLES * batch, &samples, ca.alloc_count, ca.bytes_allocated, true);
    }

    assert(ca.balanced());
}
