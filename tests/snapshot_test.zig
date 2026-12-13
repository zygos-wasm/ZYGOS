const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

test "Instant Dirty Page Snapshot Restoration <5 Microseconds" {
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    const mem_instance = try store.mems.addOne(allocator);
    mem_instance.* = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 16, .max = 16 });

    // Clean baseline memory state (1MB)
    const clean_mem = try allocator.alloc(u8, mem_instance.data.len);
    defer allocator.free(clean_mem);
    @memset(clean_mem, 0xAA);
    @memcpy(mem_instance.data, clean_mem);

    var dummy_mod = zygos.module.Module{ .allocator = allocator };
    defer dummy_mod.deinit();

    var dummy_inst = zygos.vm.Instance{
        .store = &store,
        .module = &dummy_mod,
        .allocator = allocator,
        .mem_addrs = try allocator.alloc(u32, 1),
    };
    dummy_inst.mem_addrs[0] = 0;
    defer allocator.free(dummy_inst.mem_addrs);

    // Warm-up run for CPU cache and page table preparation
    mem_instance.data[10] = 0x55;
    mem_instance.markMemoryWrite(10, 1);
    store.restoreInstantSnapshot(&dummy_inst, clean_mem);

    // Measure genuine instant restoration latency across multiple clean dirty-page cycles
    // so a single OS scheduler preemption during parallel `zig build` compilation does not flake.
    var min_elapsed_ns: u64 = std.math.maxInt(u64);
    for (0..5) |_| {
        mem_instance.data[100] = 0xFF;
        mem_instance.markMemoryWrite(100, 1);
        mem_instance.data[65536 * 5 + 500] = 0xBB;
        mem_instance.markMemoryWrite(65536 * 5 + 500, 1);

        try std.testing.expect(mem_instance.dirty_bitset.isDirty(0));
        try std.testing.expect(mem_instance.dirty_bitset.isDirty(5));
        try std.testing.expect(!mem_instance.dirty_bitset.isDirty(1));

        const start_ns = zygos.debug.telemetry.getNsTimestamp();
        store.restoreInstantSnapshot(&dummy_inst, clean_mem);
        const iter_ns = zygos.debug.telemetry.getNsTimestamp() - start_ns;
        min_elapsed_ns = @min(min_elapsed_ns, iter_ns);
    }

    const elapsed_us = @as(f64, @floatFromInt(min_elapsed_ns)) / 1000.0;

    std.debug.print("\n--- INSTANT SNAPSHOT RESTORATION LATENCY ---\n", .{});
    std.debug.print("  [Restoration Time] : {d:.3} µs (Mode: {s})\n", .{ elapsed_us, @tagName(builtin.mode) });

    // Explicit latency check with allowance for unoptimized debug mode overhead
    const max_allowed_us: f64 = if (builtin.mode == .debug) 150.0 else 5.0;
    try std.testing.expect(elapsed_us < max_allowed_us);

    // Assert clean restoration
    try std.testing.expectEqual(@as(u8, 0xAA), mem_instance.data[100]);
    try std.testing.expectEqual(@as(u8, 0xAA), mem_instance.data[65536 * 5 + 500]);
    try std.testing.expect(!mem_instance.dirty_bitset.isDirty(0));
    try std.testing.expect(!mem_instance.dirty_bitset.isDirty(5));

    // Test OS Decommit
    mem_instance.markMemoryWrite(200, 1);
    store.decommitDirtyPagesOs(&dummy_inst);
}

test "End-to-End WASM i32.store and memory.fill Automatic Dirty Page Tracking" {
    const allocator = std.testing.allocator;

    // Minimal valid WASM module:
    // memory 5 pages (320KB); func 0: i32.store(offset 0, 0xCAFEBABE),
    // i32.store(offset 2*65536=131072, 0x12345678), memory.fill(dst=4*65536=262144, val=0x5A, len=16)
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
        0x03, 0x02, 0x01, 0x00, // function: [0]
        0x05, 0x03, 0x01, 0x00, 0x05, // memory: min=5
        0x07, 0x07, 0x01, 0x03, 'r', 'u', 'n', 0x00, 0x00, // export "run" -> func 0
        0x0A, 0x28, 0x01, 0x26, 0x00, // code section (1 body, 38 bytes, 0 locals)
        0x41, 0x00, // i32.const 0
        0x41, 0xBE, 0xF5, 0xFA, 0xD7, 0x7C, // i32.const 0xCAFEBABE (signed LEB128)
        0x36, 0x02, 0x00, // i32.store align=4 offset=0
        0x41, 0x80, 0x80, 0x08, // i32.const 131072 (page 2)
        0x41, 0xF8, 0xAC, 0xD1, 0x91, 0x01, // i32.const 0x12345678
        0x36, 0x02, 0x00, // i32.store align=4 offset=0
        0x41, 0x80, 0x80, 0x10, // i32.const 262144 (page 4)
        0x41, 0xDA, 0x00, // i32.const 0x5A (unsigned 90, signed LEB128 = 0xDA 0x00)
        0x41, 0x10, // i32.const 16
        0xFC, 0x0B, 0x00, // memory.fill mem=0
        0x0B, // end
    };

    var dec = zygos.decoder.Decoder.init(&wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const clean_mem = try allocator.alloc(u8, store.mems.items[inst.mem_addrs[0]].data.len);
    defer allocator.free(clean_mem);
    @memset(clean_mem, 0);

    const res = try inst.invokeFunctionName(allocator, &store, "run", &.{});
    allocator.free(res);

    const mem = &store.mems.items[inst.mem_addrs[0]];
    try std.testing.expect(mem.dirty_bitset.isDirty(0));
    try std.testing.expect(!mem.dirty_bitset.isDirty(1));
    try std.testing.expect(mem.dirty_bitset.isDirty(2));
    try std.testing.expect(!mem.dirty_bitset.isDirty(3));
    try std.testing.expect(mem.dirty_bitset.isDirty(4));
    try std.testing.expectEqual(@as(u8, 0x5A), mem.data[262144]);

    store.restoreInstantSnapshot(inst, clean_mem);
    try std.testing.expect(!mem.dirty_bitset.isDirty(0));
    try std.testing.expect(!mem.dirty_bitset.isDirty(2));
    try std.testing.expect(!mem.dirty_bitset.isDirty(4));
    try std.testing.expectEqual(@as(u8, 0), mem.data[0]);
    try std.testing.expectEqual(@as(u8, 0), mem.data[131072]);
    try std.testing.expectEqual(@as(u8, 0), mem.data[262144]);
}

test "Incremental Dirty-Page Restoration Exclusivity & InstancePool Sub-5us Reset" {
    const allocator = std.testing.allocator;

    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00,
        0x05, 0x03, 0x01, 0x00, 0x08, // 8 WASM pages = 512KB
        0x07, 0x09, 0x01, 0x05, 'w',
        'r',  'i',  't',  'e',  0x00,
        0x00, 0x0A, 0x16, 0x01, 0x14,
        0x00,
        0x41, 0x00, // i32.const 0 (page 0)
        0x41, 0xAB, 0x01, // i32.const 0xAB
        0x36, 0x02, 0x00, // i32.store
        0x41, 0x80, 0x80, 0x08, // i32.const 131072 (page 2)
        0x41, 0xCD, 0x01, // i32.const 0xCD
        0x36, 0x02, 0x00, // i32.store
        0x0B,
    };

    var dec = zygos.decoder.Decoder.init(&wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    const mem = &store.mems.items[inst.mem_addrs[0]];
    @memset(mem.data, 0x33);

    const baseline = try allocator.dupe(u8, mem.data);
    defer allocator.free(baseline);

    const snap = try store.snapshot(allocator, inst);
    defer snap.deinit();

    var pool = try zygos.InstancePool.init(allocator, snap, 4);
    defer pool.deinit();
    try pool.release(inst);

    // 1. Acquire from pool, execute WASM writes on pages 0 and 2, and inject an untracked sentinel on clean page 4.
    const acquired1 = try pool.acquire(&store);
    const res1 = try acquired1.invokeFunctionName(allocator, &store, "write", &.{});
    allocator.free(res1);
    try std.testing.expectEqual(@as(usize, 2), mem.dirtyPageCount());

    const untracked_offset = 65536 * 4 + 17;
    mem.data[untracked_offset] = 0x77;

    // Incremental restoreDirtyPages must restore ONLY dirty pages (0 and 2) and leave unmarked page 4 untouched.
    const restored_count = mem.restoreDirtyPages(baseline);
    try std.testing.expectEqual(@as(usize, 2), restored_count);
    try std.testing.expectEqual(@as(u8, 0x33), mem.data[0]);
    try std.testing.expectEqual(@as(u8, 0x33), mem.data[131072]);
    try std.testing.expectEqual(@as(u8, 0x77), mem.data[untracked_offset]);
    try std.testing.expectEqual(@as(usize, 0), mem.dirtyPageCount());

    // Restore sentinel before returning to pool and verify InstancePool.acquire incremental reset.
    mem.data[untracked_offset] = 0x33;
    try pool.release(acquired1);

    const acquired2 = try pool.acquire(&store);
    const res2 = try acquired2.invokeFunctionName(allocator, &store, "write", &.{});
    allocator.free(res2);
    try std.testing.expectEqual(@as(u8, 0xAB), mem.data[0]);
    try pool.release(acquired2);

    const acquired3 = try pool.acquire(&store);
    try std.testing.expectEqual(@as(u8, 0x33), mem.data[0]);
    try std.testing.expectEqual(@as(u8, 0x33), mem.data[131072]);
    try pool.release(acquired3);

    // 2. Measure real incremental restoration latency for a small 1-page working set.
    mem.data[64] = 0xEE;
    mem.markMemoryWrite(64, 1);
    _ = mem.restoreDirtyPages(baseline);

    var min_ns: u64 = std.math.maxInt(u64);
    for (0..16) |_| {
        mem.data[64] = 0xEE;
        mem.markMemoryWrite(64, 1);
        const start_ns = zygos.debug.telemetry.getNsTimestamp();
        const count = mem.restoreDirtyPages(baseline);
        const end_ns = zygos.debug.telemetry.getNsTimestamp();
        try std.testing.expectEqual(@as(usize, 1), count);
        min_ns = @min(min_ns, end_ns - start_ns);
    }

    const elapsed_us = @as(f64, @floatFromInt(min_ns)) / 1000.0;
    const max_allowed_us: f64 = if (builtin.mode == .debug) 50.0 else 5.0;
    try std.testing.expect(elapsed_us < max_allowed_us);
}
