const std = @import("std");
const zygos = @import("zygos");
const Value = zygos.types.Value;

test "Async ABI - Future Lifecycle, Polling & Failure Rejection" {
    const allocator = std.testing.allocator;

    var async_mgr = zygos.component.AsyncCanonicalAbiManager.init(allocator);
    defer async_mgr.deinit();

    // 1. Success path
    const fut1 = try async_mgr.futureNew();
    try std.testing.expectEqual(@as(?Value, null), try async_mgr.futurePoll(fut1));

    try async_mgr.futureFulfill(fut1, Value{ .i32 = 1337 });
    const res1 = try async_mgr.futurePoll(fut1);
    try std.testing.expect(res1 != null);
    try std.testing.expectEqual(@as(i32, 1337), res1.?.i32);

    const lowered1 = try async_mgr.asyncLower(fut1);
    try std.testing.expectEqual(@as(i32, 1337), lowered1.i32);

    // 2. Failure path
    const fut2 = try async_mgr.futureNew();
    async_mgr.lock();
    if (async_mgr.futures.get(fut2)) |h| {
        h.reject(404);
    }
    async_mgr.unlock();

    try std.testing.expectError(error.AsyncExecutionFailed, async_mgr.futurePoll(fut2));
    try std.testing.expectError(error.AsyncExecutionFailed, async_mgr.asyncLower(fut2));
}

test "Async ABI - Stream Queuing, Ordered Reading & Safe Closure" {
    const allocator = std.testing.allocator;

    var async_mgr = zygos.component.AsyncCanonicalAbiManager.init(allocator);
    defer async_mgr.deinit();

    const strm = try async_mgr.streamNew();
    try std.testing.expectEqual(@as(?Value, null), try async_mgr.streamRead(strm));

    for (0..10) |i| {
        try async_mgr.streamPush(strm, Value{ .i32 = @intCast(i * 10) });
    }

    for (0..10) |i| {
        const item = try async_mgr.streamRead(strm);
        try std.testing.expect(item != null);
        try std.testing.expectEqual(@as(i32, @intCast(i * 10)), item.?.i32);
    }

    try std.testing.expectEqual(@as(?Value, null), try async_mgr.streamRead(strm));
}

test "Async ABI - High-Throughput 1000 Concurrent Futures" {
    const allocator = std.testing.allocator;

    var async_mgr = zygos.component.AsyncCanonicalAbiManager.init(allocator);
    defer async_mgr.deinit();

    var future_ids: [1000]u32 = undefined;
    for (0..1000) |i| {
        future_ids[i] = try async_mgr.futureNew();
    }

    for (0..1000) |i| {
        try async_mgr.futureFulfill(future_ids[i], Value{ .i32 = @intCast(i) });
    }

    for (0..1000) |i| {
        const val = try async_mgr.asyncLower(future_ids[i]);
        try std.testing.expectEqual(@as(i32, @intCast(i)), val.i32);
    }
}
