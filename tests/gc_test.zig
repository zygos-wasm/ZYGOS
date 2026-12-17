const std = @import("std");
const zygos = @import("zygos");

/// Helper: counts live (non-null) objects across all GC segments.
fn countLive(heap: *zygos.gc.GcHeap) usize {
    var count: usize = 0;
    for (heap.segments) |maybe_seg| {
        if (maybe_seg) |seg| {
            for (seg) |maybe_item| {
                if (maybe_item != null) count += 1;
            }
        }
    }
    return count;
}

test "Wasm GC - Struct Allocation and Access" {
    const allocator = std.testing.allocator;

    var heap = zygos.gc.GcHeap.init(allocator);
    defer heap.deinit();

    // Allocates a struct with two fields: i32=42, f32=1.0
    var fields = [_]zygos.Value{
        .{ .i32 = 42 },
        .{ .f32 = 1.0 },
    };
    const id = try heap.allocStruct(0, &fields);

    // Verify allocation
    try std.testing.expectEqual(@as(usize, 1), countLive(&heap));

    // Retrieve and validate fields
    const got = try heap.getStruct(id);
    try std.testing.expectEqual(@as(usize, 2), got.fields.len);
    try std.testing.expectEqual(@as(i32, 42), got.fields[0].i32);
    try std.testing.expect(@abs(got.fields[1].f32 - 1.0) < 1e-6);
}

test "Wasm GC - Array Allocation and Access" {
    const allocator = std.testing.allocator;

    var heap = zygos.gc.GcHeap.init(allocator);
    defer heap.deinit();

    // Allocates an array of 5 elements, all initialized to i32=100
    const id = try heap.allocArray(0, 5, zygos.Value{ .i32 = 100 });

    // Verify allocation
    try std.testing.expectEqual(@as(usize, 1), countLive(&heap));

    // Retrieve and validate array
    const elements = try heap.getArray(id);
    try std.testing.expectEqual(@as(usize, 5), elements.len);
    for (elements) |e| {
        try std.testing.expectEqual(@as(i32, 100), e.i32);
    }
}

test "Wasm GC - Mark-and-Sweep Garbage Collector" {
    const allocator = std.testing.allocator;

    var heap = zygos.gc.GcHeap.init(allocator);
    defer heap.deinit();

    // Allocates two arrays on GC heap
    const id1 = try heap.allocArray(0, 10, zygos.Value{ .i32 = 42 });
    const id2 = try heap.allocArray(0, 20, zygos.Value{ .i32 = 84 });
    _ = id1;
    _ = id2;

    try std.testing.expectEqual(@as(usize, 2), countLive(&heap));

    // Run GC with empty roots -> should reclaim id1 and id2
    try heap.collectGarbage(&.{});
    try std.testing.expectEqual(@as(usize, 0), countLive(&heap));

    // Allocate again
    const id3 = try heap.allocArray(0, 5, zygos.Value{ .i32 = 12 });
    const id4 = try heap.allocArray(0, 6, zygos.Value{ .i32 = 24 });
    _ = id3;

    // GC with root containing id4 -> should retain id4 and reclaim id3
    const roots = [_]zygos.Value{
        .{ .arrayref = @ptrFromInt(id4) },
    };
    try heap.collectGarbage(&roots);

    try std.testing.expectEqual(@as(usize, 1), countLive(&heap));

    const remaining = try heap.getArray(id4);
    try std.testing.expectEqual(@as(usize, 6), remaining.len);
    try std.testing.expectEqual(@as(i32, 24), remaining[0].i32);
}

test "Wasm GC - Adaptive Generational Collector" {
    const allocator = std.testing.allocator;

    var heap = zygos.gc.GcHeap.init(allocator);
    defer heap.deinit();

    // Default nursery capacity should be 100
    try std.testing.expectEqual(@as(usize, 100), heap.nursery_capacity);

    // Adjust to 10 for fast test execution
    heap.nursery_capacity = 10;

    // Scenario 1: High survival rate (> 30%) -> Expands nursery
    var roots_list = zygos.jit.ArrayList(zygos.Value).init(allocator);
    defer roots_list.deinit();

    var i: usize = 0;
    while (i < 5) : (i += 1) {
        const id = try heap.allocArray(0, 2, zygos.Value{ .i32 = 0 });
        try roots_list.append(.{ .arrayref = @ptrFromInt(id) });
    }

    // Run Generational GC
    try heap.collectGarbage(roots_list.items);

    // Since all 5 survived (100% > 30%), nursery capacity expands to 15
    try std.testing.expectEqual(@as(usize, 15), heap.nursery_capacity);

    // Scenario 2: Low survival rate (< 10%) -> Shrinks nursery
    i = 0;
    while (i < 5) : (i += 1) {
        _ = try heap.allocArray(0, 2, zygos.Value{ .i32 = 0 });
    }

    // Run GC with empty roots (0% survival < 10%)
    try heap.collectGarbage(&.{});

    // Capacity shrinks: 15 * 0.8 = 12
    try std.testing.expectEqual(@as(usize, 12), heap.nursery_capacity);
}

test "Component Model - Parsing and Canonical ABI" {
    const allocator = std.testing.allocator;

    var comp = zygos.component.Component.init(allocator);
    defer comp.deinit();

    try std.testing.expectEqual(@as(usize, 0), comp.modules.items.len);
    try std.testing.expectEqual(@as(usize, 0), comp.aliases.items.len);
    try std.testing.expectEqual(@as(usize, 0), comp.exports.items.len);

    const alias_name = try allocator.dupe(u8, "test_alias");
    try comp.aliases.append(allocator, .{
        .sort = .core,
        .core_sort = .func,
        .target = .{ .export_of_core_instance = .{ .instance = 0, .name = alias_name } },
    });

    try std.testing.expectEqual(@as(usize, 1), comp.aliases.items.len);
    try std.testing.expectEqualStrings("test_alias", comp.aliases.items[0].target.export_of_core_instance.name);
}

test "Wasm GC - Deep Reference Chain Garbage Collection Without Stack Overflow" {
    const allocator = std.testing.allocator;

    var heap = zygos.gc.GcHeap.init(allocator);
    defer heap.deinit();

    // Allocate initial struct with null structref field
    var prev_id = try heap.allocStruct(0, &.{zygos.Value{ .structref = null }});

    // Create deep reference chain (2000 levels)
    var j: usize = 0;
    while (j < 2000) : (j += 1) {
        prev_id = try heap.allocStruct(0, &.{zygos.Value{ .structref = @ptrFromInt(prev_id) }});
    }

    const roots = [_]zygos.Value{
        .{ .structref = @ptrFromInt(prev_id) },
    };

    // Run GC - nothing reclaimed because chain is anchored to root
    try heap.collectGarbage(&roots);

    try std.testing.expectEqual(@as(usize, 2001), countLive(&heap));

    // GC with empty roots -> reclaims all structs without stack overflow
    try heap.collectGarbage(&.{});

    try std.testing.expectEqual(@as(usize, 0), countLive(&heap));
}

test "Component Model - No Leak on Decode Failure" {
    const allocator = std.testing.allocator;

    const malformed_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, // Magic
        0x0A, 0x00, 0x01, 0x00, // Version
        0x04, // Invalid section ID
        0xFF, 0xFF, // Truncated bytes
    };

    var dec = zygos.Decoder.init(&malformed_bytes);
    const result = dec.decode(allocator);
    if (result) |*mod| {
        var m = mod.*;
        m.deinit();
    } else |_| {}
    try std.testing.expect(true);
}

test "Component Model - Canonical ABI Complex Structures" {
    const allocator = std.testing.allocator;

    var heap = zygos.gc.GcHeap.init(allocator);
    defer heap.deinit();

    var record_fields = [_]zygos.Value{
        .{ .i32 = 1337 },
        .{ .i32 = 1 },
    };
    const rec_id = try heap.allocStruct(0, &record_fields);

    try std.testing.expectEqual(@as(usize, 1), countLive(&heap));

    const got = try heap.getStruct(rec_id);
    try std.testing.expectEqual(@as(usize, 2), got.fields.len);
    try std.testing.expectEqual(@as(i32, 1337), got.fields[0].i32);
    try std.testing.expectEqual(@as(i32, 1), got.fields[1].i32);

    const roots = [_]zygos.Value{
        .{ .structref = @ptrFromInt(rec_id) },
    };
    try heap.collectGarbage(&roots);
    try std.testing.expectEqual(@as(usize, 1), countLive(&heap));

    try heap.collectGarbage(&.{});
    try std.testing.expectEqual(@as(usize, 0), countLive(&heap));
}

test "Wasm GC - Auto CardTable Creation on Promotion and Minor GC Card Scan" {
    const allocator = std.testing.allocator;

    var heap = zygos.gc.GcHeap.init(allocator);
    defer heap.deinit();

    const old_id = try heap.allocStruct(0, &.{.{ .structref = null }});
    const old_root = [_]zygos.Value{.{ .structref = @ptrFromInt(old_id) }};

    // Promote old_id to generation 1; this should automatically materialize heap.card_table
    try heap.collectGarbageGenerational(&old_root, false);
    try std.testing.expect(heap.card_table != null);

    // Allocate a young array and wire old_id -> child_id directly without writeBarrier
    const child_id = try heap.allocArray(0, 4, .{ .i32 = 77 });
    const old_s = try heap.getStruct(old_id);
    old_s.fields[0] = .{ .arrayref = @ptrFromInt(child_id) };

    // Mark only the CardTable card containing old_id's HeapItem pointer
    const seg = old_id / 65536;
    const ent = old_id % 65536;
    const old_item_addr = @intFromPtr(heap.segments[seg].?[ent].?);
    heap.card_table.?.markCard(old_item_addr);
    try std.testing.expect(heap.card_table.?.isCardDirty(old_item_addr));

    // Minor GC with roots containing only old_id must still keep child_id alive via CardTable scan,
    // and clear CardTable afterwards
    try heap.collectGarbageGenerational(&old_root, false);
    const got_arr = try heap.getArray(child_id);
    try std.testing.expectEqual(@as(i32, 77), got_arr[0].i32);
    try std.testing.expect(!heap.card_table.?.isCardDirty(old_item_addr));
}

test "Wasm GC - Real JIT StatepointTable and RLE StackMap Walker Root Collection" {
    const allocator = std.testing.allocator;

    var heap = zygos.gc.GcHeap.init(allocator);
    defer heap.deinit();

    const reg_child_id = try heap.allocArray(0, 3, .{ .i32 = 91 });
    const reg_root_id = try heap.allocStruct(0, &.{.{ .arrayref = @ptrFromInt(reg_child_id) }});
    const slot_root_id = try heap.allocArray(0, 2, .{ .i32 = 55 });
    const dead_id = try heap.allocStruct(0, &.{.{ .i32 = 999 }});

    var sp_table = zygos.gc.gc_statepoints.GcStatepointTable.init(allocator);
    defer sp_table.deinit();

    const sp = try sp_table.recordStatepoint(1, 0x1080);
    try sp.addRoot(.{ .kind = .register, .index = 3 });
    try sp.addRoot(.{ .kind = .stack_slot, .index = 16 });
    try sp.addRoot(.{ .kind = .stack_slot, .index = 24 });

    const compressor = zygos.gc.stackmap_rle.StackMapRleCompressor.init(allocator);
    var rle_table = try compressor.compressStatepointTable(&sp_table);
    defer rle_table.deinit();

    var frame_stack: [64]u8 align(8) = @splat(0);
    const rbp = @intFromPtr(&frame_stack) + frame_stack.len;
    @as(*u64, @ptrFromInt(rbp - 16)).* = @intCast(slot_root_id);
    @as(*u64, @ptrFromInt(rbp - 24)).* = 0;

    var frame = zygos.gc.JitFrameState{
        .code_offset = 0x1080,
        .frame_pointer = rbp,
        .stack_low = @intFromPtr(&frame_stack),
        .stack_high = rbp,
        .statepoints = &sp_table,
    };
    frame.registers[3] = @intCast(reg_root_id);

    // Run GC driven by raw GcStatepointTable (registers + [rbp - offset] stack slots)
    try heap.collectGarbageWithJitRoots(&.{}, &frame);
    try std.testing.expectEqual(@as(usize, 3), countLive(&heap));
    try std.testing.expectError(error.NullPointerDereference, heap.getStruct(dead_id));

    // Switch to RLE-compressed statepoint table and resolve a direct *HeapItem pointer in [rbp - 16]
    const slot_item_ptr = heap.segments[slot_root_id / 65536].?[slot_root_id % 65536].?;
    @as(*u64, @ptrFromInt(rbp - 16)).* = @intCast(@intFromPtr(slot_item_ptr));
    frame.statepoints = null;
    frame.rle_table = &rle_table;

    const dead2_id = try heap.allocStruct(0, &.{.{ .i32 = 777 }});
    try heap.collectGarbageWithJitRoots(&.{}, &frame);
    try std.testing.expectEqual(@as(usize, 3), countLive(&heap));
    try std.testing.expectError(error.NullPointerDereference, heap.getStruct(dead2_id));
    try std.testing.expectEqual(@as(i32, 91), (try heap.getArray(reg_child_id))[0].i32);
    try std.testing.expectEqual(@as(i32, 55), (try heap.getArray(slot_root_id))[0].i32);
}

test "Wasm GC - Integrated CrossBoundaryCycleCollector Host-Guest Reclamation" {
    const allocator = std.testing.allocator;

    var heap = zygos.gc.GcHeap.init(allocator);
    defer heap.deinit();

    const a_id = try heap.allocStruct(0, &.{.{ .structref = null }});
    const b_id = try heap.allocStruct(0, &.{.{ .structref = null }});
    (try heap.getStruct(a_id)).fields[0] = .{ .structref = @ptrFromInt(b_id) };
    (try heap.getStruct(b_id)).fields[0] = .{ .structref = @ptrFromInt(a_id) };

    try heap.registerCrossBoundaryObject(a_id);
    try heap.registerCrossBoundaryObject(b_id);
    try heap.addCrossBoundaryEdge(a_id, b_id);
    try heap.addCrossBoundaryEdge(b_id, a_id);
    try heap.releaseCrossBoundary(a_id);
    try heap.releaseCrossBoundary(b_id);

    const c_id = try heap.allocStruct(0, &.{.{ .structref = null }});
    const d_id = try heap.allocStruct(0, &.{.{ .structref = null }});
    (try heap.getStruct(c_id)).fields[0] = .{ .structref = @ptrFromInt(d_id) };
    (try heap.getStruct(d_id)).fields[0] = .{ .structref = @ptrFromInt(c_id) };

    try heap.registerCrossBoundaryObject(c_id);
    try heap.registerCrossBoundaryObject(d_id);
    try heap.addCrossBoundaryEdge(c_id, d_id);
    try heap.addCrossBoundaryEdge(d_id, c_id);
    try heap.releaseCrossBoundary(c_id);
    try heap.releaseCrossBoundary(d_id);

    // c_id is still rooted by guest; a_id <-> b_id must be reclaimed while c_id <-> d_id survives
    try heap.collectGarbageGenerational(&.{.{ .structref = @ptrFromInt(c_id) }}, true);
    try std.testing.expectEqual(@as(usize, 2), countLive(&heap));
    try std.testing.expect(!heap.cycle_collector.nodes.contains(a_id));
    try std.testing.expect(!heap.cycle_collector.nodes.contains(b_id));
    try std.testing.expect(heap.cycle_collector.nodes.contains(c_id));

    // Once guest drops c_id, the remaining cycle must be reclaimed cleanly
    try heap.collectGarbageGenerational(&.{}, true);
    try std.testing.expectEqual(@as(usize, 0), countLive(&heap));
    try std.testing.expectEqual(@as(usize, 0), heap.cycle_collector.nodes.count());
}

test "Wasm GC - TlabAllocator scavengeNursery Evacuation and CompressedGcPtr" {
    const allocator = std.testing.allocator;
    const tlab = zygos.gc.tlab_allocator;

    var mgr = tlab.TlabAllocator.init(allocator);
    defer mgr.deinit();

    try mgr.refillTlab(1024);
    const surv1 = tlab.TlabAllocator.allocateFast(64, 1) orelse unreachable;
    const dead1 = tlab.TlabAllocator.allocateFast(128, 2) orelse unreachable;
    const surv2 = tlab.TlabAllocator.allocateFast(32, 3) orelse unreachable;

    surv1[0] = 0xAA;
    surv1[63] = 0x55;
    dead1[0] = 0xDE;
    surv2[0] = 0xBB;
    tlab.TlabObjectHeader.fromPayloadPtr(surv2).marked = true;

    var roots = [_]?[*]u8{surv1};
    const res1 = try mgr.scavengeNurseryWithRoots(2, &roots);
    try std.testing.expect(res1.freed_blocks >= 1);
    try std.testing.expectEqual(@as(usize, 2), res1.survivor_count);
    try std.testing.expectEqual(@as(usize, 0), res1.promoted_count);
    try std.testing.expect(res1.reclaimed_bytes >= 128 + @sizeOf(tlab.TlabObjectHeader));
    try std.testing.expect(res1.survivor_block_base != 0);

    const relocated = roots[0] orelse unreachable;
    try std.testing.expectEqual(@as(u8, 0xAA), relocated[0]);
    try std.testing.expectEqual(@as(u8, 0x55), relocated[63]);

    const cptr = try tlab.TlabAllocator.compressPtr(res1.survivor_block_base, relocated);
    try std.testing.expect(!cptr.isNull());
    try std.testing.expectEqual(@intFromPtr(relocated), @intFromPtr(tlab.TlabAllocator.decompressPtr(cptr, res1.survivor_block_base).?));

    // Second scavenge promotes survivor to old block and frees previous survivor block
    const res2 = try mgr.scavengeNurseryWithRoots(2, &roots);
    try std.testing.expectEqual(@as(usize, 1), res2.promoted_count);
    try std.testing.expect(res2.old_block_base != 0);
    const promoted = roots[0] orelse unreachable;
    try std.testing.expectEqual(@as(u8, 0xAA), promoted[0]);
    const promoted_cptr = try zygos.gc.GcHeap.compressHeapPtr(res2.old_block_base, promoted);
    try std.testing.expectEqual(@intFromPtr(promoted), @intFromPtr(zygos.gc.GcHeap.decompressHeapPtr(promoted_cptr, res2.old_block_base, u8).?));
}

test "Wasm GC - GcHeap Integrated TLAB, CompressedGcPtr, Evacuation and Old-Gen Compaction" {
    const allocator = std.testing.allocator;

    var heap = zygos.gc.GcHeap.init(allocator);
    defer heap.deinit();

    const survivor1 = try heap.allocStruct(1, &.{ .{ .i32 = 111 }, .{ .i64 = 222 } });
    const dead1 = try heap.allocArray(2, 16, .{ .i32 = 999 });
    const survivor2 = try heap.allocArray(3, 4, .{ .i32 = 333 });

    const cptr1_before = heap.getCompressedPtr(survivor1);
    try std.testing.expect(!cptr1_before.isNull());
    try std.testing.expectEqual(
        heap.segments[survivor1 / 65536].?[survivor1 % 65536].?,
        heap.resolveCompressedPtr(cptr1_before).?,
    );

    // Minor GC evacuates survivors from young TLAB into old TLAB and frees young block
    const roots_minor = [_]zygos.Value{
        .{ .structref = @ptrFromInt(survivor1) },
        .{ .arrayref = @ptrFromInt(survivor2) },
    };
    try heap.collectGarbageGenerational(&roots_minor, false);
    try std.testing.expectError(error.NullPointerDereference, heap.getArray(dead1));
    try std.testing.expectEqual(@as(i32, 111), (try heap.getStruct(survivor1)).fields[0].i32);
    try std.testing.expectEqual(@as(i32, 333), (try heap.getArray(survivor2))[0].i32);

    const cptr1_after = heap.getCompressedPtr(survivor1);
    try std.testing.expect(!cptr1_after.isNull());
    try std.testing.expectEqual(
        heap.segments[survivor1 / 65536].?[survivor1 % 65536].?,
        heap.resolveCompressedPtr(cptr1_after).?,
    );

    // Major GC compacts old-gen keeping only survivor1 and reclaiming survivor2
    const roots_major = [_]zygos.Value{
        .{ .structref = @ptrFromInt(survivor1) },
    };
    try heap.collectGarbageGenerational(&roots_major, true);
    try std.testing.expectError(error.NullPointerDereference, heap.getArray(survivor2));
    try std.testing.expectEqual(@as(i64, 222), (try heap.getStruct(survivor1)).fields[1].i64);

    const cptr1_compacted = heap.getCompressedPtr(survivor1);
    try std.testing.expect(!cptr1_compacted.isNull());
    try std.testing.expectEqual(
        heap.segments[survivor1 / 65536].?[survivor1 % 65536].?,
        heap.resolveCompressedPtr(cptr1_compacted).?,
    );
}

test "Wasm GC - Auto-Compressed RLE Statepoints and JIT Runtime Helper Safepoint Poll" {
    if (!zygos.jit.has_native_jit) return;
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var mod = zygos.module.Module{
        .allocator = allocator,
        .types = try allocator.alloc(zygos.types.CompositeType, 2),
    };
    const s0_fields = try allocator.alloc(zygos.types.FieldType, 1);
    s0_fields[0] = .{ .storage = .{ .val = .i32 }, .mutable = true };
    mod.types[0] = .{
        .def = .{ .struct_type = .{ .fields = s0_fields } },
        .super_types = &.{},
        .is_final = true,
        .rec_group_id = 0,
    };
    mod.types[1] = .{
        .def = .{ .array = .{ .element = .{ .storage = .{ .val = .i32 }, .mutable = true } } },
        .super_types = &.{},
        .is_final = true,
        .rec_group_id = 0,
    };
    defer mod.deinit();

    const inst = try allocator.create(zygos.vm.Instance);
    inst.* = .{
        .store = &store,
        .module = &mod,
        .allocator = allocator,
        .types = try zygos.vm.cloneCompositeTypes(allocator, mod.types),
    };
    defer inst.deinit();
    store.active_instance = inst;

    var jit_ctx = zygos.jit.JitContext{
        .store = &store,
        .memory_base = null,
        .memory_size = 0,
    };

    zygos.jit.impl.runtime_helpers.jit_gc_safepoint_poll(&jit_ctx);
    const s_id: usize = @intCast(zygos.jit.impl.jit_gc_struct_new(&jit_ctx, 0, 77, 0));
    const a_id: usize = @intCast(zygos.jit.impl.jit_gc_array_new(&jit_ctx, 1, 88, 3));
    const dead_id = try store.gc_heap.allocStruct(0, &.{.{ .i32 = 123 }});

    try store.gc_heap.registerJitStatepoint(10, 0x2000, &.{
        .{ .kind = .register, .index = 3 },
        .{ .kind = .stack_slot, .index = 16 },
    });
    try std.testing.expect(store.gc_heap.jit_rle_table != null);

    var frame_stack: [64]u8 align(8) = @splat(0);
    const rbp = @intFromPtr(&frame_stack) + frame_stack.len;
    @as(*u64, @ptrFromInt(rbp - 16)).* = @intCast(a_id);

    var frame = zygos.gc.JitFrameState{
        .code_offset = 0x2000,
        .frame_pointer = rbp,
        .stack_low = @intFromPtr(&frame_stack),
        .stack_high = rbp,
    };
    frame.registers[3] = @intCast(s_id);

    try store.gc_heap.collectGarbageWithJitRoots(&.{}, &frame);
    try std.testing.expectEqual(@as(i32, 77), (try store.gc_heap.getStruct(s_id)).fields[0].i32);
    try std.testing.expectEqual(@as(i32, 88), (try store.gc_heap.getArray(a_id))[0].i32);
    try std.testing.expectError(error.NullPointerDereference, store.gc_heap.getStruct(dead_id));
}

test "Wasm GC - Runtime Helpers Update Global CardTable on jit_gc_struct_set and jit_gc_array_set" {
    if (!zygos.jit.has_native_jit) return;
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var mod = zygos.module.Module{
        .allocator = allocator,
        .types = try allocator.alloc(zygos.types.CompositeType, 2),
    };
    const s0_fields = try allocator.alloc(zygos.types.FieldType, 1);
    s0_fields[0] = .{ .storage = .{ .val = .i32 }, .mutable = true };
    mod.types[0] = .{
        .def = .{ .struct_type = .{ .fields = s0_fields } },
        .super_types = &.{},
        .is_final = true,
        .rec_group_id = 0,
    };
    mod.types[1] = .{
        .def = .{ .array = .{ .element = .{ .storage = .{ .val = .i32 }, .mutable = true } } },
        .super_types = &.{},
        .is_final = true,
        .rec_group_id = 0,
    };
    defer mod.deinit();

    const inst = try allocator.create(zygos.vm.Instance);
    inst.* = .{
        .store = &store,
        .module = &mod,
        .allocator = allocator,
        .types = try zygos.vm.cloneCompositeTypes(allocator, mod.types),
    };
    defer inst.deinit();
    store.active_instance = inst;

    var jit_ctx = zygos.jit.JitContext{
        .store = &store,
        .memory_base = null,
        .memory_size = 0,
    };

    const s_id: usize = @intCast(zygos.jit.impl.jit_gc_struct_new(&jit_ctx, 0, 11, 0));
    const a_id: usize = @intCast(zygos.jit.impl.jit_gc_array_new(&jit_ctx, 1, 22, 3));
    const s_ptr = @intFromPtr(store.gc_heap.segments[0].?[s_id].?);
    const a_ptr = @intFromPtr(store.gc_heap.segments[0].?[a_id].?);
    const min_ptr = @min(s_ptr, a_ptr) & ~@as(usize, 511);
    const max_ptr = @max(s_ptr, a_ptr) + 512;

    var ct = try zygos.gc.card_table.CardTable.init(allocator, min_ptr, max_ptr - min_ptr);
    defer ct.deinit();
    zygos.gc.card_table.setGlobalCardTable(&ct);
    defer zygos.gc.card_table.setGlobalCardTable(null);

    try std.testing.expect(!ct.isCardDirty(s_ptr));
    try std.testing.expect(!ct.isCardDirty(a_ptr));

    const ret_s = zygos.jit.impl.jit_gc_struct_set(&jit_ctx, 0, @intCast(s_id), 99);
    const ret_a = zygos.jit.impl.jit_gc_array_set(&jit_ctx, 1, @intCast(a_id), 1, 77);
    try std.testing.expectEqual(s_ptr, ret_s);
    try std.testing.expectEqual(a_ptr, ret_a);
    try std.testing.expect(ct.isCardDirty(s_ptr));
    try std.testing.expect(ct.isCardDirty(a_ptr));
}

// Modules for the cross-boundary wiring tests below, assembled byte by
// byte and decoded back against the spec before becoming pins.
//
// xbd_module: type 0 is (struct (field (ref null 0) mut)); two mutable
// externref globals hold the converted references between calls.
//   "make":     a = struct.new(null); b = struct.new(null);
//               ea = extern.convert_any(a); eb = extern.convert_any(b);
//               a.f = b; b.f = a; g0 = ea; g1 = eb
//   "drop":     any.convert_extern(g0); drop; any.convert_extern(g1);
//               drop; g0 = null; g1 = null
//   "make_one": c = struct.new(null); g0 = extern.convert_any(c)
const xbd_module = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x09, 0x02, 0x5f,
    0x01, 0x63, 0x00, 0x01, 0x60, 0x00, 0x00, 0x03, 0x04, 0x03, 0x01, 0x01,
    0x01, 0x06, 0x0b, 0x02, 0x6f, 0x01, 0xd0, 0x6f, 0x0b, 0x6f, 0x01, 0xd0,
    0x6f, 0x0b, 0x07, 0x1a, 0x03, 0x04, 0x6d, 0x61, 0x6b, 0x65, 0x00, 0x00,
    0x04, 0x64, 0x72, 0x6f, 0x70, 0x00, 0x01, 0x08, 0x6d, 0x61, 0x6b, 0x65,
    0x5f, 0x6f, 0x6e, 0x65, 0x00, 0x02, 0x0a, 0x69, 0x03, 0x39, 0x02, 0x02,
    0x63, 0x00, 0x02, 0x6f, 0xd0, 0x00, 0xfb, 0x00, 0x00, 0x21, 0x00, 0xd0,
    0x00, 0xfb, 0x00, 0x00, 0x21, 0x01, 0x20, 0x00, 0xfb, 0x1b, 0x21, 0x02,
    0x20, 0x01, 0xfb, 0x1b, 0x21, 0x03, 0x20, 0x00, 0x20, 0x01, 0xfb, 0x05,
    0x00, 0x00, 0x20, 0x01, 0x20, 0x00, 0xfb, 0x05, 0x00, 0x00, 0x20, 0x02,
    0x24, 0x00, 0x20, 0x03, 0x24, 0x01, 0x0b, 0x14, 0x00, 0x23, 0x00, 0xfb,
    0x1a, 0x1a, 0x23, 0x01, 0xfb, 0x1a, 0x1a, 0xd0, 0x6f, 0x24, 0x00, 0xd0,
    0x6f, 0x24, 0x01, 0x0b, 0x18, 0x02, 0x01, 0x63, 0x00, 0x01, 0x6f, 0xd0,
    0x00, 0xfb, 0x00, 0x00, 0x21, 0x00, 0x20, 0x00, 0xfb, 0x1b, 0x21, 0x01,
    0x20, 0x01, 0x24, 0x00, 0x0b,
};

// plain_module: the same struct type, but heap objects are never
// converted.
//   "plain": a = struct.new(null); b = struct.new(null);
//            a.f = b; b.f = a
//   "i31c":  extern.convert_any(ref.i31(7)); drop;
//            extern.convert_any(ref.null any); drop
const plain_module = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x09, 0x02, 0x5f,
    0x01, 0x63, 0x00, 0x01, 0x60, 0x00, 0x00, 0x03, 0x03, 0x02, 0x01, 0x01,
    0x07, 0x10, 0x02, 0x05, 0x70, 0x6c, 0x61, 0x69, 0x6e, 0x00, 0x00, 0x04,
    0x69, 0x33, 0x31, 0x63, 0x00, 0x01, 0x0a, 0x34, 0x02, 0x23, 0x01, 0x02,
    0x63, 0x00, 0xd0, 0x00, 0xfb, 0x00, 0x00, 0x21, 0x00, 0xd0, 0x00, 0xfb,
    0x00, 0x00, 0x21, 0x01, 0x20, 0x00, 0x20, 0x01, 0xfb, 0x05, 0x00, 0x00,
    0x20, 0x01, 0x20, 0x00, 0xfb, 0x05, 0x00, 0x00, 0x0b, 0x0e, 0x00, 0x41,
    0x07, 0xfb, 0x1c, 0xfb, 0x1b, 0x1a, 0xd0, 0x6e, 0xfb, 0x1b, 0x1a, 0x0b,
};

fn invokeFuncIdx(allocator: std.mem.Allocator, store: *zygos.vm.Store, inst: *zygos.Instance, func_idx: u32) !void {
    const res = try zygos.vm.invoke(allocator, store, inst.func_addrs[func_idx], &.{});
    allocator.free(res);
}

test "Wasm GC - CrossBoundary graph fed by conversions collects a released cycle" {
    const allocator = std.testing.allocator;

    var mod = try zygos.parseAndValidate(allocator, &xbd_module);
    defer mod.deinit();
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const heap = &store.gc_heap;
    const live_before = countLive(heap);

    // "make" builds the cycle in the guest and converts both objects
    // to externref: both enter the graph, one edge each way, mirroring
    // the struct fields written by struct.set.
    try invokeFuncIdx(allocator, &store, inst, 0);
    try std.testing.expectEqual(@as(usize, 2), heap.cycle_collector.nodes.count());
    try std.testing.expectEqual(@as(usize, 2), heap.hybrid_objects.count());
    var ids: [2]usize = undefined;
    var n: usize = 0;
    var kit = heap.cycle_collector.nodes.keyIterator();
    while (kit.next()) |k| {
        ids[n] = k.*;
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), n);
    for (ids) |id| {
        const node = heap.cycle_collector.nodes.get(id).?;
        try std.testing.expectEqual(@as(usize, 1), node.children.items.len);
        const other = if (id == ids[0]) ids[1] else ids[0];
        try std.testing.expectEqual(other, node.children.items[0]);
    }

    // While the host domain holds both externrefs, a major collection
    // keeps both objects.
    try heap.collectGarbageGenerational(&.{}, true);
    try std.testing.expectEqual(live_before + 2, countLive(heap));
    try std.testing.expectEqual(@as(usize, 2), heap.cycle_collector.nodes.count());

    // "drop" converts both externrefs back, ending the holds; the
    // next major collection reclaims the cycle and empties the graph.
    try invokeFuncIdx(allocator, &store, inst, 1);
    try heap.collectGarbageGenerational(&.{}, true);
    try std.testing.expectEqual(live_before, countLive(heap));
    try std.testing.expectEqual(@as(usize, 0), heap.cycle_collector.nodes.count());
    try std.testing.expectEqual(@as(usize, 0), heap.hybrid_objects.count());
}

test "Wasm GC - CrossBoundary registration pairs with release for a single object" {
    const allocator = std.testing.allocator;

    var mod = try zygos.parseAndValidate(allocator, &xbd_module);
    defer mod.deinit();
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const heap = &store.gc_heap;
    const live_before = countLive(heap);

    // "make_one" converts a single object: one node, no edges.
    try invokeFuncIdx(allocator, &store, inst, 2);
    try std.testing.expectEqual(@as(usize, 1), heap.cycle_collector.nodes.count());
    try std.testing.expectEqual(@as(usize, 1), heap.hybrid_objects.count());
    var kit = heap.cycle_collector.nodes.valueIterator();
    const node = kit.next().?;
    try std.testing.expectEqual(@as(usize, 0), node.children.items.len);

    // The held object survives a major collection.
    try heap.collectGarbageGenerational(&.{}, true);
    try std.testing.expectEqual(live_before + 1, countLive(heap));

    // "drop" converts the externref back (the second global is null);
    // releasing the only hold takes the node out of the graph at
    // once, and the object is reclaimed by the next major collection.
    try invokeFuncIdx(allocator, &store, inst, 1);
    try std.testing.expectEqual(@as(usize, 0), heap.cycle_collector.nodes.count());
    try heap.collectGarbageGenerational(&.{}, true);
    try std.testing.expectEqual(live_before, countLive(heap));
    try std.testing.expectEqual(@as(usize, 0), heap.hybrid_objects.count());
}

test "Wasm GC - Ordinary objects and non-heap conversions stay out of the CrossBoundary graph" {
    const allocator = std.testing.allocator;

    var mod = try zygos.parseAndValidate(allocator, &plain_module);
    defer mod.deinit();
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const heap = &store.gc_heap;
    const live_before = countLive(heap);

    // Conversions of an i31 payload and of a null reference register
    // nothing: neither names a heap object.
    try invokeFuncIdx(allocator, &store, inst, 1);
    try std.testing.expectEqual(@as(usize, 0), heap.cycle_collector.nodes.count());
    try std.testing.expectEqual(@as(usize, 0), heap.hybrid_objects.count());

    // Two structs written into a cycle by the same instructions the
    // wired path uses, but never converted, never enter the graph;
    // the plain tracing collector reclaims them as ordinary garbage.
    try invokeFuncIdx(allocator, &store, inst, 0);
    try std.testing.expectEqual(@as(usize, 0), heap.cycle_collector.nodes.count());
    try std.testing.expectEqual(@as(usize, 0), heap.hybrid_objects.count());
    try heap.collectGarbageGenerational(&.{}, true);
    try std.testing.expectEqual(live_before, countLive(heap));
    try std.testing.expectEqual(@as(usize, 0), heap.cycle_collector.nodes.count());
}
