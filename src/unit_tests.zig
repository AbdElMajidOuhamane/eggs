const std = @import("std");

comptime {
    _ = @import("core/counting_allocator.zig");
    _ = @import("core/pool.zig");
    _ = @import("core/config.zig");
    _ = @import("core/ui.zig");
    _ = @import("core/upgrade.zig");
    _ = @import("net/http.zig");
    _ = @import("net/upstream_pool.zig");
    _ = @import("net/ws_sse.zig");
    _ = @import("net/migration.zig");
    _ = @import("storage/lease.zig");
    _ = @import("storage/s3.zig");
    _ = @import("storage/s3_worker.zig");
    _ = @import("storage/wal.zig");
    _ = @import("lifecycle/alarm.zig");
    _ = @import("lifecycle/egg_table.zig");
    _ = @import("lifecycle/runtime_assets.zig");
    _ = @import("lifecycle/zygote.zig");
    _ = @import("lifecycle/worker_pool.zig");
    _ = @import("safety_tests.zig");
}
