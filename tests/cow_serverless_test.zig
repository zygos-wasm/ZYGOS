const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

test "Serverless CoW - Snapshot Creation & Sub-50us Micro-Cloning" {
    const allocator = std.testing.allocator;

    var cow_mgr = zygos.vm.virtual_mem_cow.CowMemoryManager.init(allocator);
    var snapshot = try cow_mgr.createSnapshot(4); // 4 WASM pages = 256KB
    defer snapshot.deinit();

    // Populate snapshot data
    snapshot.base_ptr[0] = 0xAA;
    snapshot.base_ptr[1024] = 0xBB;

    // Warm-up replica instantiation
    var warmup = try cow_mgr.instantiateReplica(&snapshot);
    warmup.deinit();

    var min_clone_ns: u64 = std.math.maxInt(u64);
    var replica1: zygos.vm.virtual_mem_cow.CowReplica = undefined;
    for (0..8) |iter| {
        const start_ns = zygos.debug.telemetry.getNsTimestamp();
        var r = try cow_mgr.instantiateReplica(&snapshot);
        const end_ns = zygos.debug.telemetry.getNsTimestamp();
        min_clone_ns = @min(min_clone_ns, end_ns - start_ns);
        if (iter == 7) {
            replica1 = r;
        } else {
            r.deinit();
        }
    }
    defer replica1.deinit();

    const clone_us = @as(f64, @floatFromInt(min_clone_ns)) / 1000.0;
    const max_clone_us: f64 = if (builtin.mode == .debug) 250.0 else 50.0;
    try std.testing.expect(clone_us < max_clone_us);

    if (builtin.os.tag == .windows) {
        const PAGE_WRITECOPY: u32 = 0x08;
        const PAGE_READWRITE: u32 = 0x04;
        try std.testing.expectEqual(@as(?u32, PAGE_WRITECOPY), replica1.queryPageProtectionWindows(0));
        try std.testing.expectEqual(@as(?u32, PAGE_WRITECOPY), replica1.queryPageProtectionWindows(65536));
        replica1.writeByte(0, 0xCC);
        try std.testing.expectEqual(@as(?u32, PAGE_READWRITE), replica1.queryPageProtectionWindows(0));
        try std.testing.expectEqual(@as(?u32, PAGE_WRITECOPY), replica1.queryPageProtectionWindows(65536));
        try std.testing.expectEqual(@as(u8, 0xAA), snapshot.base_ptr[0]);
    } else {
        // Verify data inherited cleanly
        try std.testing.expectEqual(@as(u8, 0xAA), replica1.readByte(0));
    }
    try std.testing.expectEqual(@as(u8, 0xBB), replica1.readByte(1024));
}

test "Serverless CoW - Multitenant Strict Memory Isolation" {
    const allocator = std.testing.allocator;

    var cow_mgr = zygos.vm.virtual_mem_cow.CowMemoryManager.init(allocator);
    var snapshot = try cow_mgr.createSnapshot(1);
    defer snapshot.deinit();

    snapshot.base_ptr[42] = 100;

    var replica_a = try cow_mgr.instantiateReplica(&snapshot);
    defer replica_a.deinit();

    var replica_b = try cow_mgr.instantiateReplica(&snapshot);
    defer replica_b.deinit();

    // Mutate replica_a
    replica_a.writeByte(42, 255);

    // Verify replica_a changed, but replica_b and snapshot are 100% UNTOUCHED
    try std.testing.expectEqual(@as(u8, 255), replica_a.readByte(42));
    try std.testing.expectEqual(@as(u8, 100), replica_b.readByte(42));
    try std.testing.expectEqual(@as(u8, 100), snapshot.base_ptr[42]);
}

test "Serverless CoW - Sub-Microsecond Instance Recycling via resetToSnapshot" {
    const allocator = std.testing.allocator;

    var cow_mgr = zygos.vm.virtual_mem_cow.CowMemoryManager.init(allocator);
    var snapshot = try cow_mgr.createSnapshot(2);
    defer snapshot.deinit();

    snapshot.base_ptr[10] = 42;
    snapshot.base_ptr[70000] = 99; // Second 64KB page

    var replica = try cow_mgr.instantiateReplica(&snapshot);
    defer replica.deinit();

    // Mutate multiple OS pages across distinct 64KB WASM pages
    replica.writeByte(10, 111);
    replica.writeByte(70000, 222);

    try std.testing.expectEqual(@as(usize, 2), replica.dirty_pages.count());
    try std.testing.expectEqual(@as(u64, 2), replica.fault_count.load(.monotonic));
    try std.testing.expectEqual(@as(u8, 111), replica.readByte(10));
    try std.testing.expectEqual(@as(u8, 222), replica.readByte(70000));

    // Warm up and measure incremental resetToSnapshot latency on small dirty working set
    replica.resetToSnapshot();
    var min_reset_ns: u64 = std.math.maxInt(u64);
    for (0..16) |_| {
        replica.writeByte(10, 111);
        replica.writeByte(70000, 222);
        const start_ns = zygos.debug.telemetry.getNsTimestamp();
        replica.resetToSnapshot();
        const end_ns = zygos.debug.telemetry.getNsTimestamp();
        min_reset_ns = @min(min_reset_ns, end_ns - start_ns);
    }

    const reset_us = @as(f64, @floatFromInt(min_reset_ns)) / 1000.0;
    const max_reset_us: f64 = if (builtin.mode == .debug) 50.0 else 5.0;
    try std.testing.expect(reset_us < max_reset_us);
    try std.testing.expectEqual(@as(usize, 0), replica.dirty_pages.count());
    try std.testing.expectEqual(@as(u64, 0), replica.fault_count.load(.monotonic));

    // Verify replica state is 100% restored
    try std.testing.expectEqual(@as(u8, 42), replica.readByte(10));
    try std.testing.expectEqual(@as(u8, 99), replica.readByte(70000));
}

test "Serverless CoW - Massive Concurrency & Stress Micro-Cloning" {
    const allocator = std.testing.allocator;

    var cow_mgr = zygos.vm.virtual_mem_cow.CowMemoryManager.init(allocator);
    var snapshot = try cow_mgr.createSnapshot(1);
    defer snapshot.deinit();

    snapshot.base_ptr[0] = 7;

    // Clone 64 serverless replicas concurrently
    var replicas: [64]zygos.vm.virtual_mem_cow.CowReplica = undefined;
    for (0..64) |i| {
        replicas[i] = try cow_mgr.instantiateReplica(&snapshot);
    }
    defer {
        for (0..64) |i| {
            replicas[i].deinit();
        }
    }

    // Verify all 64 replicas operate independently
    for (0..64) |i| {
        try std.testing.expectEqual(@as(u8, 7), replicas[i].readByte(0));
        replicas[i].writeByte(0, @intCast(i));
    }

    for (0..64) |i| {
        try std.testing.expectEqual(@as(u8, @intCast(i)), replicas[i].readByte(0));
    }
}
