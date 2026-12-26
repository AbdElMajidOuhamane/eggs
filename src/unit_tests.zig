const std = @import("std");

comptime {
    _ = @import("core/counting_allocator.zig");
    _ = @import("core/pool.zig");
    _ = @import("core/config.zig");
    _ = @import("core/ui.zig");
    _ = @import("net/http.zig");
    _ = @import("storage/lease.zig");
    _ = @import("storage/s3.zig");
    _ = @import("lifecycle/alarm.zig");
    _ = @import("lifecycle/egg_table.zig");
    _ = @import("safety_tests.zig");
}
