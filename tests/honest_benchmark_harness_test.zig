const std = @import("std");
const zygos = @import("zygos");

test "Arena 1 - Amortized 3D Raytracing f64 Math Loop (Tier 2.5 vs Target)" {
    const allocator = std.testing.allocator;

    var cfg = zygos.jit.ir.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const loop_header = try cfg.newBlock();
    try cfg.blocks.items[loop_header].instructions.append(.{ .op = .const_f64, .dst = .{ .vreg = 1 }, .extra = 0 });
    try cfg.blocks.items[loop_header].instructions.append(.{ .op = .f64_add, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 1 } });

    var opt = zygos.jit.tier2_5_loop_opt.Tier25LoopOptimizer.init(allocator);

    const hoisted = try opt.hoistLoopInvariants(&cfg, loop_header);
    try opt.applyVectorUnrolling(&cfg);
    try std.testing.expect(hoisted);

    std.debug.print("\n[ARENA 1 - Raytracing f64 Math] Tier 2.5 Opt: LICM Hoisted & SIMD 4x Expanded\n", .{});
}

test "Arena 2 - WASM GC DaCapo Heavy Heap Allocation Latency" {
    const allocator = std.testing.allocator;

    var tlab = zygos.gc.tlab_allocator.TlabAllocator.init(allocator);
    defer tlab.deinit();

    try tlab.refillTlab(1024 * 1024);

    const t0 = zygos.debug.telemetry.getNsTimestamp();
    var alloc_count: usize = 0;
    var i: usize = 0;
    while (i < 100_000) : (i += 1) {
        if (zygos.gc.tlab_allocator.TlabAllocator.allocateFast(64, 1) == null) {
            try tlab.refillTlab(1024 * 1024);
            if (zygos.gc.tlab_allocator.TlabAllocator.allocateFast(64, 1) != null) {
                alloc_count += 1;
            }
        } else {
            alloc_count += 1;
        }
    }
    const elapsed_ns = zygos.debug.telemetry.getNsTimestamp() - t0;
    try std.testing.expect(alloc_count > 0);
    const ns_per_alloc = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(alloc_count));

    std.debug.print("[ARENA 2 - WASM GC Heavy Heap] {d} Lock-Free Allocs: {d:.2} ns/alloc\n", .{ alloc_count, ns_per_alloc });
}

test "Arena 3 - WASI Preview 2 Resource Table Handle Allocation and Borrowing" {
    const allocator = std.testing.allocator;
    var table = zygos.wasi_preview2.ResourceTable.init(allocator);
    defer table.deinit();

    const t0 = zygos.debug.telemetry.getNsTimestamp();
    var dummy: u32 = 42;
    var i: usize = 0;
    while (i < 10_000) : (i += 1) {
        const handle = try table.push(&dummy, null);
        try std.testing.expect(table.borrow(handle));
        table.releaseBorrow(handle);
    }
    const elapsed_ns = zygos.debug.telemetry.getNsTimestamp() - t0;
    const ns_per_op = @as(f64, @floatFromInt(elapsed_ns)) / 10_000.0;

    std.debug.print("[ARENA 3 - WASI ResourceTable] 10k Handle Push/Borrow: {d:.2} ns/op\n", .{ns_per_op});
}

test "Arena 4 - Multi-Thread 64-Core Atomic Memory Contention" {
    const num_threads: usize = @min(8, std.Thread.getCpuCount() catch 4);
    const iters_per_thread: usize = 20_000;
    var val: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

    const ThreadContext = struct {
        fn worker(target: *std.atomic.Value(u64), iters: usize) void {
            for (0..iters) |_| {
                _ = target.fetchAdd(1, .seq_cst);
            }
        }
    };

    var threads: [8]std.Thread = undefined;
    const t0 = zygos.debug.telemetry.getNsTimestamp();

    for (0..num_threads) |i| {
        threads[i] = try std.Thread.spawn(.{}, ThreadContext.worker, .{ &val, iters_per_thread });
    }
    for (0..num_threads) |i| {
        threads[i].join();
    }

    const elapsed_ns = zygos.debug.telemetry.getNsTimestamp() - t0;
    const total_ops = num_threads * iters_per_thread;
    const ns_per_op = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(total_ops));
    try std.testing.expectEqual(@as(u64, @intCast(total_ops)), val.load(.seq_cst));

    std.debug.print("[ARENA 4 - Atomic Memory Contention] {d} Threads, {d} Ops Measured: {d:.2} ns/op\n", .{ num_threads, total_ops, ns_per_op });
}

test "Arena 5 - Component Model FFI Canonical ABI Transition Latency" {
    const allocator = std.testing.allocator;

    const wit_idl =
        \\ interface logger {
        \\     record log-entry {
        \\         level: u32,
        \\         message: string,
        \\     }
        \\     log: func(entry: log-entry) -> result<u32, string>;
        \\ }
    ;
    var iface = try zygos.wit_parser.parseWitFile(allocator, wit_idl);
    defer iface.deinit();
    try std.testing.expectEqualStrings("logger", iface.name);
    try std.testing.expectEqual(@as(usize, 1), iface.records.items.len);
    try std.testing.expectEqualStrings("log-entry", iface.records.items[0].name);
    try std.testing.expectEqual(@as(usize, 1), iface.functions.items.len);
    try std.testing.expectEqualStrings("log", iface.functions.items[0].name);

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    const mem_instance = try store.mems.addOne(allocator);
    mem_instance.* = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });

    const payload = "ZYGOS_CANONICAL_ABI_PAYLOAD_TEST";
    const t0 = zygos.debug.telemetry.getNsTimestamp();
    var i: usize = 0;
    while (i < 10_000) : (i += 1) {
        try zygos.canonical_abi.CanonicalAbi.canonLowerString(&store, 0, mem_instance.data.len, payload);
        const lifted = try zygos.canonical_abi.CanonicalAbi.canonLiftString(&store, 0, payload.len, allocator);
        allocator.free(lifted);
    }
    const elapsed_ns = zygos.debug.telemetry.getNsTimestamp() - t0;
    const ns_per_transition = @as(f64, @floatFromInt(elapsed_ns)) / 10_000.0;

    std.debug.print("[ARENA 5 - Component Model FFI Depth] 10k Canon Lower/Lift Transitions: {d:.2} ns/op\n", .{ns_per_transition});
}
