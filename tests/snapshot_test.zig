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
    store.active_instance = &dummy_inst;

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

    const snap = try store.snapshot(allocator);
    defer snap.deinit();

    var pool = try zygos.InstancePool.init(allocator, snap, null, null, 4);
    defer pool.deinit();
    try pool.releaseInstance(inst);

    // 1. Acquire from pool, execute WASM writes on pages 0 and 2, and inject an untracked sentinel on clean page 4.
    const acquired1 = try pool.acquireInstance(&store);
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
    try pool.releaseInstance(acquired1);

    const acquired2 = try pool.acquireInstance(&store);
    const res2 = try acquired2.invokeFunctionName(allocator, &store, "write", &.{});
    allocator.free(res2);
    try std.testing.expectEqual(@as(u8, 0xAB), mem.data[0]);
    try pool.releaseInstance(acquired2);

    const acquired3 = try pool.acquireInstance(&store);
    try std.testing.expectEqual(@as(u8, 0x33), mem.data[0]);
    try std.testing.expectEqual(@as(u8, 0x33), mem.data[131072]);
    try pool.releaseInstance(acquired3);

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

test "Incremental CoW snapshot capture copies only dirty pages" {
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

    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const mem = &store.mems.items[inst.mem_addrs[0]];
    @memset(mem.data, 0x33);

    const res = try inst.invokeFunctionName(allocator, &store, "write", &.{});
    allocator.free(res);
    try std.testing.expectEqual(@as(usize, 2), mem.dirtyPageCount());
    try std.testing.expect(mem.dirty_bitset.isDirty(0));
    try std.testing.expect(mem.dirty_bitset.isDirty(2));

    const snap_full = try store.snapshot(allocator);
    defer snap_full.deinit();
    try std.testing.expectEqual(@as(usize, 8), snap_full.last_capture_copied_pages);
    try std.testing.expectEqual(@as(usize, 0), mem.dirtyPageCount());

    const one_page_offset = 65536 * 5 + 7;
    mem.data[one_page_offset] = 0x9C;
    mem.markMemoryWrite(one_page_offset, 1);
    try std.testing.expectEqual(@as(usize, 1), mem.dirtyPageCount());

    const snap_inc = try store.snapshotIncremental(allocator, inst, snap_full);
    defer snap_inc.deinit();
    try std.testing.expectEqual(@as(usize, 1), snap_inc.last_capture_copied_pages);
    try std.testing.expectEqual(@as(usize, 0), mem.dirtyPageCount());

    const snap_check = try store.snapshot(allocator);
    defer snap_check.deinit();
    try std.testing.expectEqual(@as(usize, 8), snap_check.last_capture_copied_pages);

    const inc_cs = snap_inc.cow_snapshot.?;
    const check_cs = snap_check.cow_snapshot.?;
    try std.testing.expectEqualSlices(u8, check_cs.base_ptr[0..mem.data.len], inc_cs.base_ptr[0..mem.data.len]);
    try std.testing.expectEqualSlices(u8, mem.data, inc_cs.base_ptr[0..mem.data.len]);
    try std.testing.expectEqual(@as(u8, 0xAB), inc_cs.base_ptr[0]);
    try std.testing.expectEqual(@as(u8, 0xCD), inc_cs.base_ptr[131072]);
    try std.testing.expectEqual(@as(u8, 0x33), inc_cs.base_ptr[65536]);
    try std.testing.expectEqual(@as(u8, 0x9C), inc_cs.base_ptr[one_page_offset]);
}

test "Incremental CoW snapshot capture timing" {
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    const mem_instance = try store.mems.addOne(allocator);
    mem_instance.* = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 256, .max = 256 });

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
    store.active_instance = &dummy_inst;

    @memset(mem_instance.data, 0x44);

    // The study's discriminating shape: an 8-page memory with exactly 1
    // dirty page, incremental from a fresh full parent each iteration.
    var store2 = zygos.vm.Store.init(allocator);
    defer store2.deinit();
    const mem2 = try store2.mems.addOne(allocator);
    mem2.* = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 8, .max = 8 });
    var dummy_inst2 = zygos.vm.Instance{
        .store = &store2,
        .module = &dummy_mod,
        .allocator = allocator,
        .mem_addrs = try allocator.alloc(u32, 1),
    };
    dummy_inst2.mem_addrs[0] = 0;
    defer allocator.free(dummy_inst2.mem_addrs);
    store2.active_instance = &dummy_inst2;
    @memset(mem2.data, 0x44);
    var min_case_ns: u64 = std.math.maxInt(u64);
    for (0..12) |i| {
        const parent = try store2.snapshot(allocator);
        defer parent.deinit();
        const off = 65536 * 5 + 7;
        mem2.data[off] = @intCast(0x70 + i);
        mem2.markMemoryWrite(off, 1);
        const start_ns = zygos.debug.telemetry.getNsTimestamp();
        const child = try store2.snapshotIncremental(allocator, &dummy_inst2, parent);
        const elapsed_ns = zygos.debug.telemetry.getNsTimestamp() - start_ns;
        try std.testing.expectEqual(@as(usize, 1), child.last_capture_copied_pages);
        child.deinit();
        min_case_ns = @min(min_case_ns, elapsed_ns);
    }

    // Small dirty set: 1 page of 256. Each timed capture is incremental from
    // a fresh full parent, so the parent is the latest capture of this memory
    // and holds an OS copy-on-write backing.
    var min_small_ns: u64 = std.math.maxInt(u64);
    var min_full_ns: u64 = std.math.maxInt(u64);
    for (0..12) |i| {
        const full_start_ns = zygos.debug.telemetry.getNsTimestamp();
        const parent = try store.snapshot(allocator);
        min_full_ns = @min(min_full_ns, zygos.debug.telemetry.getNsTimestamp() - full_start_ns);
        defer parent.deinit();
        try std.testing.expectEqual(@as(usize, 256), parent.last_capture_copied_pages);
        const offset = 65536 * 3 + 11;
        mem_instance.data[offset] = @intCast(0x50 + i);
        mem_instance.markMemoryWrite(offset, 1);
        const start_ns = zygos.debug.telemetry.getNsTimestamp();
        const child = try store.snapshotIncremental(allocator, &dummy_inst, parent);
        const elapsed_ns = zygos.debug.telemetry.getNsTimestamp() - start_ns;
        try std.testing.expectEqual(@as(usize, 1), child.last_capture_copied_pages);
        try std.testing.expectEqual(@as(u8, @intCast(0x50 + i)), child.cow_snapshot.?.base_ptr[offset]);
        child.deinit();
        min_small_ns = @min(min_small_ns, elapsed_ns);
    }

    // Large dirty set: 128 pages of 256, same fresh-parent setup. A dedicated
    // full parent is kept alive for the stale-parent check at the end.
    const stale_parent = try store.snapshot(allocator);
    defer stale_parent.deinit();
    var min_large_ns: u64 = std.math.maxInt(u64);
    for (0..12) |i| {
        const parent = try store.snapshot(allocator);
        var page: usize = 0;
        while (page < 256) : (page += 2) {
            const offset = page * 65536 + 13;
            mem_instance.data[offset] = @intCast(0x60 + i);
            mem_instance.markMemoryWrite(offset, 1);
        }
        try std.testing.expectEqual(@as(usize, 128), mem_instance.dirtyPageCount());
        const start_ns = zygos.debug.telemetry.getNsTimestamp();
        const child = try store.snapshotIncremental(allocator, &dummy_inst, parent);
        const elapsed_ns = zygos.debug.telemetry.getNsTimestamp() - start_ns;
        try std.testing.expectEqual(@as(usize, 128), child.last_capture_copied_pages);
        try std.testing.expectEqualSlices(u8, mem_instance.data, child.cow_snapshot.?.base_ptr[0..mem_instance.data.len]);
        child.deinit();
        parent.deinit();
        min_large_ns = @min(min_large_ns, elapsed_ns);
    }

    // A parent that is not the latest capture of this memory cannot serve as
    // the incremental base: the capture falls back to a full copy.
    const stale = try store.snapshotIncremental(allocator, &dummy_inst, stale_parent);
    defer stale.deinit();
    try std.testing.expectEqual(@as(usize, 256), stale.last_capture_copied_pages);
    try std.testing.expectEqualSlices(u8, mem_instance.data, stale.cow_snapshot.?.base_ptr[0..mem_instance.data.len]);

    std.debug.print("\n--- INCREMENTAL SNAPSHOT CAPTURE LATENCY ---\n", .{});
    std.debug.print("  [1 dirty page of 8]      : {d} ns ({d:.3} us)\n", .{ min_case_ns, @as(f64, @floatFromInt(min_case_ns)) / 1000.0 });
    std.debug.print("  [full capture 256 pages] : {d} ns ({d:.3} us)\n", .{ min_full_ns, @as(f64, @floatFromInt(min_full_ns)) / 1000.0 });
    std.debug.print("  [1 dirty page of 256]    : {d} ns ({d:.3} us)\n", .{ min_small_ns, @as(f64, @floatFromInt(min_small_ns)) / 1000.0 });
    std.debug.print("  [128 dirty pages of 256] : {d} ns ({d:.3} us)\n", .{ min_large_ns, @as(f64, @floatFromInt(min_large_ns)) / 1000.0 });
}

test "InstancePool release runs the attached MemoryCompactor check" {
    const allocator = std.testing.allocator;

    // Minimal module: one memory (1 page) and one immutable i32 global.
    const wasm_bytes = &[_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x05, 0x03, 0x01, 0x00, 0x01, // memory section: 1 memory, min 1 page
        0x06, 0x06, 0x01, 0x7f, 0x00, 0x41, 0x07, 0x0b, // global section: i32 = 7
    };

    var module = try zygos.parseAndValidate(allocator, wasm_bytes);
    defer module.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    // Source store with a live instance, filled with a known pattern:
    // the snapshot taken from it carries the CoW backing handle the
    // compaction cycle resets idle stores against.
    var src_store = zygos.vm.Store.init(allocator);
    defer src_store.deinit();
    const src_inst = try zygos.instantiate(allocator, &src_store, &module, &linker);
    defer src_inst.deinit();
    const src_mem = &src_store.mems.items[src_inst.mem_addrs[0]];
    @memset(src_mem.data, 0x33);

    const snap = try src_store.snapshot(allocator);
    defer snap.deinit();
    // Fixture premise, executed: a snapshot of a virtual-memory-backed
    // instance carries the backing the cycle maps from.
    try std.testing.expect(snap.memory_backing != null);

    // Arm 1: compactor attached, policy fires on the first release.
    {
        const pool = try zygos.InstancePool.init(allocator, snap, &module, &linker, 2);
        defer pool.deinit();

        var compactor = zygos.compactor.MemoryCompactor.init(allocator, .{
            .fragmentation_threshold = 0.1,
            .min_release_interval = 1,
            .max_rss_bytes = 512 * 1024 * 1024,
        });
        defer compactor.deinit();
        pool.compactor = &compactor;

        const warm = try pool.acquire();
        const mem = &warm.mems.items[0];
        // Acquire laid the snapshot image down.
        try std.testing.expectEqual(@as(u8, 0x33), mem.data[1234]);
        mem.data[1234] = 0x77;

        try pool.release(warm);

        // The release itself ran the cycle: the returned store is back
        // at the snapshot baseline before any re-acquire reset, and
        // live_bytes was fed from the pool's real state (one warm store
        // holding one 64 KiB page).
        try std.testing.expectEqual(@as(usize, 1), compactor.stats.compaction_count);
        try std.testing.expectEqual(@as(u8, 0x33), mem.data[1234]);
        try std.testing.expectEqual(@as(usize, 65536), compactor.stats.live_bytes);
    }

    // Arm 2: compactor attached, but the policy interval has not been
    // reached, so the gate holds and nothing is reset at release time.
    {
        const pool = try zygos.InstancePool.init(allocator, snap, &module, &linker, 2);
        defer pool.deinit();

        var compactor = zygos.compactor.MemoryCompactor.init(allocator, .{
            .fragmentation_threshold = 0.1,
            .min_release_interval = 1000,
            .max_rss_bytes = 512 * 1024 * 1024,
        });
        defer compactor.deinit();
        pool.compactor = &compactor;

        const warm = try pool.acquire();
        const mem = &warm.mems.items[0];
        mem.data[1234] = 0x77;

        try pool.release(warm);

        try std.testing.expectEqual(@as(usize, 0), compactor.stats.compaction_count);
        try std.testing.expectEqual(@as(u8, 0x77), mem.data[1234]);
    }

    // Arm 3: no compactor attached. Release alone does not reset; the
    // reset still happens on the next acquire, exactly as before.
    {
        const pool = try zygos.InstancePool.init(allocator, snap, &module, &linker, 2);
        defer pool.deinit();

        const warm = try pool.acquire();
        const mem = &warm.mems.items[0];
        mem.data[1234] = 0x77;

        try pool.release(warm);
        try std.testing.expectEqual(@as(u8, 0x77), mem.data[1234]);

        const again = try pool.acquire();
        try std.testing.expectEqual(@as(u8, 0x33), again.mems.items[0].data[1234]);
        try pool.release(again);
    }
}

test "Snapshot record with an older format version is refused by name" {
    const allocator = std.testing.allocator;
    const checkpoint = zygos.snapshot.FullStateCheckpoint;

    const record = try checkpoint.captureSnapshotImage(allocator, &.{ 0xAA, 0xBB }, &.{});
    defer allocator.free(record);

    // Forge an older-version record whose integrity trailer is valid
    // for its bytes, so the version gate is the only check that can
    // refuse it.
    std.mem.writeInt(u32, record[8..12], checkpoint.FORMAT_VERSION - 1, .little);
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(record[0 .. record.len - 32], &digest, .{});
    @memcpy(record[record.len - 32 ..], &digest);

    try std.testing.expectError(error.UnsupportedCheckpointVersion, checkpoint.verifyIntegrity(record));
}
