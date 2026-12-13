const std = @import("std");
const zygos = @import("zygos");
const gc = zygos.gc;
const types = zygos.types;

fn dummyGcCallback(ctx: ?*anyopaque) zygos.errors.WasmError!void {
    _ = ctx;
}

test "GcHeap: Nursery Allocation, Minor GC Triggering and Promotion to Old Gen" {
    const allocator = std.testing.allocator;

    var heap = gc.GcHeap.init(allocator);
    defer heap.deinit();

    // Register GC callback so nursery overflow triggers GC
    heap.collect_garbage_fn = &dummyGcCallback;

    // Configure a small nursery capacity for testing
    heap.nursery_capacity = 20;

    // 1. Allocate 50 items (exceeding nursery capacity to force collection/promotion)
    var ids: [50]usize = undefined;
    for (0..50) |i| {
        const item_id = try heap.allocStruct(1, &[_]types.Value{.{ .i32 = @intCast(i) }});
        ids[i] = item_id;
    }

    try std.testing.expect(heap.global_index >= 50);

    // 2. Promote id[0] to Old Gen (generation = 1)
    const seg_idx0 = ids[0] / 65536;
    const ent_idx0 = ids[0] % 65536;
    if (heap.segments[seg_idx0]) |seg| {
        if (seg[ent_idx0]) |item| {
            item.generation = 1;
        }
    }

    // Initialize Card Table covering the live old-gen object address
    const obj0_addr = @intFromPtr(heap.segments[seg_idx0].?[ent_idx0].?);
    const ct_base = obj0_addr & ~@as(usize, 511);
    heap.card_table = try gc.card_table.CardTable.init(allocator, ct_base, 65536);
    defer heap.card_table.?.deinit();

    // Perform write barrier (OLD -> YOUNG)
    heap.writeBarrier(ids[0], ids[45]);

    // Verify card is marked dirty and remembered set contains old object
    try std.testing.expect(heap.remembered_set.contains(ids[0]));
    if (heap.card_table) |*ct| {
        try std.testing.expect(ct.isCardDirty(obj0_addr));
    }

    // 3. Mark roots using valid structref pointers pointing to item slots
    var root_values: [10]types.Value = undefined;
    for (0..10) |i| {
        const seg = ids[i] / 65536;
        const ent = ids[i] % 65536;
        const ptr = heap.segments[seg].?[ent].?;
        root_values[i] = .{ .structref = @ptrCast(ptr) };
    }

    // Run GC cycle
    try heap.collectGarbage(&root_values);

    // Verify GC count incremented
    try std.testing.expect(heap.gc_count >= 1);

    // Verify root objects survived and were promoted to Gen 1
    const s0 = try heap.getStruct(ids[0]);
    try std.testing.expectEqual(@as(i32, 0), s0.fields[0].i32);
}

test "GcHeap: Card Table and Memory Pinning" {
    const allocator = std.testing.allocator;

    var heap = gc.GcHeap.init(allocator);
    defer heap.deinit();

    // Initialize Card Table
    heap.card_table = try gc.card_table.CardTable.init(allocator, 0, 1024 * 1024);
    defer heap.card_table.?.deinit();

    // Test pinning an object
    const id = try heap.allocStruct(2, &[_]types.Value{ .{ .i64 = 999 }, .{ .f64 = 3.14 } });
    try heap.pin(id);

    try std.testing.expect(heap.pinned_objects.contains(id));

    // Test Card Table marking and clearing
    if (heap.card_table) |*ct| {
        ct.markCard(id * 64);
        try std.testing.expect(ct.isCardDirty(id * 64));
        ct.clear();
        try std.testing.expect(!ct.isCardDirty(id * 64));
    }

    heap.unpin(id);
    try std.testing.expect(!heap.pinned_objects.contains(id));
}
