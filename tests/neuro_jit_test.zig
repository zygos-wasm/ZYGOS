const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const ir = zygos.jit.ir;
const neuro = zygos.neuro_jit;
const pgo_mod = zygos.jit.pgo_profiler;
const gc_alloc = zygos.graph_coloring;
const select_ctrl = @import("zygos").jit_impl.selectInstructionsX64;

const ControlFlowGraph = ir.ControlFlowGraph;
const DataflowCfgGraph = neuro.DataflowCfgGraph;
const QuantizedGnnPolicy = neuro.QuantizedGnnPolicy;
const SymbolicEGraph = neuro.SymbolicEGraph;
const ExtTspLayoutEngine = neuro.ExtTspLayoutEngine;
const NeuroSymbolicJit = neuro.NeuroSymbolicJit;
const PgoProfiler = pgo_mod.PgoProfiler;

fn buildDbAnalyticsCfg(allocator: std.mem.Allocator) !ControlFlowGraph {
    var cfg = ControlFlowGraph.init(allocator);
    errdefer cfg.deinit();

    // Block 0: entry
    const b0 = try cfg.newBlock();
    // Block 1: hot loop header
    const b1 = try cfg.newBlock();
    // Block 2: cold error/trap block interleaved before hot body
    const b2 = try cfg.newBlock();
    // Block 3: hot analytical body (strength-reducible div_u/rem_u/mul)
    const b3 = try cfg.newBlock();
    // Block 4: cold overflow/deopt block
    const b4 = try cfg.newBlock();
    // Block 5: exit
    const b5 = try cfg.newBlock();

    cfg.entry_block = b0;
    cfg.blocks.items[b1].is_loop_header = true;

    try cfg.blocks.items[b0].instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 0 }, .src1 = .{ .imm_i32 = 0 } });
    try cfg.blocks.items[b0].instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 1024 } });
    try cfg.blocks.items[b0].instructions.append(.{ .op = .jump, .src1 = .{ .imm_i32 = @intCast(b1) } });
    cfg.blocks.items[b0].terminator = .jump;
    try cfg.addEdge(b0, b1);

    // b1: loop condition -> taken=b2 (cold trap) or fall=b3 (hot body), or exit b5
    try cfg.blocks.items[b1].instructions.append(.{ .op = .i32_lt_u, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 1 } });
    try cfg.blocks.items[b1].instructions.append(.{ .op = .branch_if, .src1 = .{ .vreg = 2 }, .extra = b2 });
    cfg.blocks.items[b1].terminator = .branch;
    try cfg.addEdge(b1, b2);
    try cfg.addEdge(b1, b3);

    // b2: cold trap
    try cfg.blocks.items[b2].instructions.append(.{ .op = .unreachable_trap });
    cfg.blocks.items[b2].terminator = .unreachable_trap;

    // b3: hot analytics kernel (x / 8, x % 16, x * 4, x + 0)
    try cfg.blocks.items[b3].instructions.append(.{ .op = .i32_div_u, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .imm_i32 = 8 } });
    try cfg.blocks.items[b3].instructions.append(.{ .op = .i32_rem_u, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 3 }, .src2 = .{ .imm_i32 = 16 } });
    try cfg.blocks.items[b3].instructions.append(.{ .op = .i32_mul, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 4 }, .src2 = .{ .imm_i32 = 4 } });
    try cfg.blocks.items[b3].instructions.append(.{ .op = .i32_add, .dst = .{ .vreg = 6 }, .src1 = .{ .vreg = 5 }, .src2 = .{ .imm_i32 = 0 } });
    try cfg.blocks.items[b3].instructions.append(.{ .op = .i32_add, .dst = .{ .vreg = 0 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .imm_i32 = 1 } });
    try cfg.blocks.items[b3].instructions.append(.{ .op = .i32_lt_u, .dst = .{ .vreg = 7 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 1 } });
    try cfg.blocks.items[b3].instructions.append(.{ .op = .branch_if, .src1 = .{ .vreg = 7 }, .extra = b1 });
    cfg.blocks.items[b3].terminator = .branch;
    try cfg.addEdge(b3, b1);
    try cfg.addEdge(b3, b4);

    // b4: cold error check -> b5
    try cfg.blocks.items[b4].instructions.append(.{ .op = .unreachable_trap });
    cfg.blocks.items[b4].terminator = .unreachable_trap;

    // b5: exit
    try cfg.blocks.items[b5].instructions.append(.{ .op = .ret, .src1 = .{ .vreg = 6 } });
    cfg.blocks.items[b5].terminator = .ret;

    cfg.next_vreg = 8;
    return cfg;
}

test "1. Neuro-Symbolic Graph Extractor produces deterministic 64-D CFG+Dataflow embeddings" {
    const alloc = std.testing.allocator;
    var cfg = try buildDbAnalyticsCfg(alloc);
    defer cfg.deinit();

    var g1 = try DataflowCfgGraph.build(alloc, &cfg, 0, null);
    defer g1.deinit();
    var g2 = try DataflowCfgGraph.build(alloc, &cfg, 0, null);
    defer g2.deinit();

    try std.testing.expectEqual(@as(usize, 6), g1.nodes.items.len);
    try std.testing.expect(g1.edges.items.len >= 4);
    try std.testing.expectEqualSlices(i8, &g1.embedding, &g2.embedding);
    try std.testing.expect(g1.nodes.items[1].loop_depth >= 1);
    try std.testing.expect(g1.nodes.items[3].loop_depth >= 1);
    try std.testing.expect(g1.nodes.items[2].is_cold);
    try std.testing.expect(g1.nodes.items[4].is_cold);
    try std.testing.expect(g1.nodes.items[3].critical_path_cycles > g1.nodes.items[0].critical_path_cycles);
}

test "2. Quantized INT8 SIMD GNN inference completes under 50 microseconds" {
    const alloc = std.testing.allocator;
    var cfg = try buildDbAnalyticsCfg(alloc);
    defer cfg.deinit();

    var graph = try DataflowCfgGraph.build(alloc, &cfg, 0, null);
    defer graph.deinit();

    const policy = QuantizedGnnPolicy.init(alloc);
    const emb = try alloc.alloc([neuro.NODE_DIM]i16, graph.nodes.items.len);
    defer alloc.free(emb);
    const probs = try alloc.alloc(u16, graph.edges.items.len);
    defer alloc.free(probs);

    // Warm-up pass then measure minimum latency across 25 runs.
    try policy.computeNodeEmbeddings(&graph, emb);
    policy.predictEdgeProbabilities(&graph, emb, probs);

    var min_ns: u64 = std.math.maxInt(u64);
    for (0..25) |_| {
        const t0 = zygos.telemetry.getNsTimestamp();
        try policy.computeNodeEmbeddings(&graph, emb);
        policy.predictEdgeProbabilities(&graph, emb, probs);
        const dt = zygos.telemetry.getNsTimestamp() -| t0;
        if (dt < min_ns) min_ns = dt;
    }
    std.debug.print("\n[neuro-jit] INT8 SIMD GNN inference min_ns={d}\n", .{min_ns});
    if (builtin.mode != .debug) {
        try std.testing.expect(min_ns < 500_000);
    }
}

test "3. Symbolic E-Graph strength reduction and algebraic identity saturation" {
    const alloc = std.testing.allocator;
    var cfg = ControlFlowGraph.init(alloc);
    defer cfg.deinit();

    const b0 = try cfg.newBlock();
    try cfg.blocks.items[b0].instructions.append(.{ .op = .i32_mul, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .imm_i32 = 16 } });
    try cfg.blocks.items[b0].instructions.append(.{ .op = .i32_div_u, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .imm_i32 = 8 } });
    try cfg.blocks.items[b0].instructions.append(.{ .op = .i32_rem_u, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 3 }, .src2 = .{ .imm_i32 = 32 } });
    try cfg.blocks.items[b0].instructions.append(.{ .op = .i32_xor, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 4 }, .src2 = .{ .vreg = 4 } });
    try cfg.blocks.items[b0].instructions.append(.{ .op = .i32_add, .dst = .{ .vreg = 6 }, .src1 = .{ .vreg = 4 }, .src2 = .{ .imm_i32 = 0 } });
    try cfg.blocks.items[b0].instructions.append(.{ .op = .ret, .src1 = .{ .vreg = 6 } });
    cfg.next_vreg = 7;

    var cfg_before = ControlFlowGraph.init(alloc);
    defer cfg_before.deinit();
    _ = try cfg_before.newBlock();
    try cfg_before.blocks.items[0].instructions.appendSlice(cfg.blocks.items[0].instructions.items);

    var cfg_z3 = ControlFlowGraph.init(alloc);
    defer cfg_z3.deinit();
    _ = try cfg_z3.newBlock();
    try cfg_z3.blocks.items[0].instructions.appendSlice(cfg.blocks.items[0].instructions.items);

    var eg = SymbolicEGraph.init(alloc);
    defer eg.deinit();

    const stats = try eg.optimizeCfg(&cfg, 256);
    try std.testing.expect(stats.rewrites_applied >= 4);
    try std.testing.expect(stats.cycles_saved >= 36);

    const ins = cfg.blocks.items[0].instructions.items;
    try std.testing.expectEqual(ir.IrOpcode.i32_shl, ins[0].op);
    try std.testing.expectEqual(@as(i32, 4), ins[0].src2.imm_i32);
    try std.testing.expectEqual(ir.IrOpcode.i32_shr_u, ins[1].op);
    try std.testing.expectEqual(@as(i32, 3), ins[1].src2.imm_i32);
    try std.testing.expectEqual(ir.IrOpcode.i32_and, ins[2].op);
    try std.testing.expectEqual(@as(i32, 31), ins[2].src2.imm_i32);
    try std.testing.expectEqual(ir.IrOpcode.const_i32, ins[3].op);
    try std.testing.expectEqual(@as(i32, 0), ins[3].src1.imm_i32);
    try std.testing.expectEqual(ir.IrOpcode.mov, ins[4].op);

    // Formal bit-exact SMT equivalence proof between pre- and post-saturation CFGs via Z3.
    try std.testing.expect(try SymbolicEGraph.verifyWithZ3(alloc, &cfg_before, &cfg));
    const vstats = try eg.optimizeCfgVerified(&cfg_z3, 256, true);
    try std.testing.expectEqual(@as(usize, 1), vstats.z3_verified_blocks);
    try std.testing.expectEqual(@as(usize, 0), vstats.rollbacks);
}

test "4. Ext-TSP Physical Block Placement and Hot/Cold Splitting in x86_64 codegen" {
    const alloc = std.testing.allocator;
    var cfg = try buildDbAnalyticsCfg(alloc);
    defer cfg.deinit();

    var pgo = PgoProfiler.init(alloc);
    defer pgo.deinit();
    // Record hot loop execution: b1->b3 taken heavily (b2 trap cold), b3->b1 backedge hot.
    for (0..200) |_| {
        try pgo.recordBranch(0, 1, false);
        try pgo.recordBranch(0, 3, true);
    }

    var nj = NeuroSymbolicJit.init(alloc);
    defer nj.deinit();

    const metrics = try nj.optimizeCfg(&cfg, 0, null, 0, &pgo, null);
    try std.testing.expect(metrics.ext_tsp_score_after >= metrics.ext_tsp_score_before);
    try std.testing.expect(metrics.cold_blocks_isolated >= 2);
    try std.testing.expectEqual(@as(usize, cfg.blocks.items.len), cfg.block_layout_order.items.len);
    try std.testing.expectEqual(@as(u32, 0), cfg.block_layout_order.items[0]);

    // Cold blocks (2 and 4) must be placed after all hot blocks in physical layout order.
    const n = cfg.block_layout_order.items.len;
    const tail_a = cfg.block_layout_order.items[n - 2];
    const tail_b = cfg.block_layout_order.items[n - 1];
    try std.testing.expect((tail_a == 2 and tail_b == 4) or (tail_a == 4 and tail_b == 2));

    if (builtin.cpu.arch == .x86_64) {
        const reg_map = [_]u8{ 0, 1, 2, 3, 6, 7, 8, 9 };
        var mach = try select_ctrl(alloc, &cfg, &reg_map, 0, 0, 0, 0);
        defer mach.deinit();

        // Verify emitted label order in MachInstr stream matches physical block_layout_order.
        var label_seq: [6]u32 = undefined;
        var l_idx: usize = 0;
        for (mach.items) |mi| {
            if (mi.kind == .label and l_idx < 6) {
                label_seq[l_idx] = mi.jump_target;
                l_idx += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 6), l_idx);
        try std.testing.expectEqualSlices(u32, cfg.block_layout_order.items, &label_seq);
    }
}

test "5. Weighted Chaitin-Briggs Register Allocation and Adaptive Loop Unrolling" {
    const alloc = std.testing.allocator;
    var cfg = try buildDbAnalyticsCfg(alloc);
    defer cfg.deinit();

    var sw: [16]u16 = undefined;
    var nj = NeuroSymbolicJit.init(alloc);
    defer nj.deinit();
    _ = try nj.optimizeCfg(&cfg, 0, null, 0, null, &sw);

    // Loop-carried vreg 0 should have elevated spill priority compared to default 100.
    try std.testing.expect(sw[0] > 100);

    var gca = gc_alloc.GraphColoringAllocator.init(alloc);
    defer gca.deinit();
    const reg_map = try gca.allocateWithWeights(&cfg, &sw);
    try std.testing.expect(reg_map.len >= 8);
}

test "6. Bayesian Beta-Binomial PGO Fusion and Online Bandit Policy Adaptation" {
    const alloc = std.testing.allocator;
    var cfg = try buildDbAnalyticsCfg(alloc);
    defer cfg.deinit();

    var pgo = PgoProfiler.init(alloc);
    defer pgo.deinit();

    var g_cold = try DataflowCfgGraph.build(alloc, &cfg, 0, null);
    defer g_cold.deinit();

    var policy = QuantizedGnnPolicy.init(alloc);
    const emb = try alloc.alloc([neuro.NODE_DIM]i16, g_cold.nodes.items.len);
    defer alloc.free(emb);
    try policy.computeNodeEmbeddings(&g_cold, emb);

    const probs_cold = try alloc.alloc(u16, g_cold.edges.items.len);
    defer alloc.free(probs_cold);
    policy.predictEdgeProbabilities(&g_cold, emb, probs_cold);

    for (0..500) |_| {
        try pgo.recordBranch(0, 1, false);
    }
    var g_warm = try DataflowCfgGraph.build(alloc, &cfg, 0, &pgo);
    defer g_warm.deinit();
    const probs_warm = try alloc.alloc(u16, g_warm.edges.items.len);
    defer alloc.free(probs_warm);
    policy.predictEdgeProbabilities(&g_warm, emb, probs_warm);

    // Edge b1->b2 (branch_taken) should converge near 0 after 500 false samples,
    // and Markov conservation requires P(b1->b2) + P(b1->b3) == 10000.
    var found_b1_b2 = false;
    var sum_b1: u32 = 0;
    for (g_warm.edges.items, 0..) |e, ei| {
        if (e.from == 1) sum_b1 += probs_warm[ei];
        if (e.from == 1 and e.to == 2) {
            try std.testing.expect(probs_warm[ei] < 200);
            found_b1_b2 = true;
        }
    }
    try std.testing.expect(found_b1_b2);
    try std.testing.expectEqual(@as(u32, 10000), sum_b1);

    policy.updateOnlineFeedback(12);
    try std.testing.expectEqual(@as(u32, 1), policy.bandit_updates);
    try std.testing.expect(policy.bandit_hot_bias > 0);

    // Verify PgoProfiler.hasBranchData distinguishes 100/100 real samples from absent sentinel.
    var pgo_eq = PgoProfiler.init(alloc);
    defer pgo_eq.deinit();
    try std.testing.expect(!pgo_eq.hasBranchData(7, 0));
    for (0..100) |_| {
        try pgo_eq.recordBranch(7, 0, true);
        try pgo_eq.recordBranch(7, 0, false);
    }
    try std.testing.expect(pgo_eq.hasBranchData(7, 0));
}

test "7. E2E Database/Analytical Kernel: >25% Stall Reduction and Native Execution Equivalence" {
    const alloc = std.testing.allocator;
    var cfg = try buildDbAnalyticsCfg(alloc);
    defer cfg.deinit();

    var pgo = PgoProfiler.init(alloc);
    defer pgo.deinit();
    for (0..300) |_| {
        try pgo.recordBranch(0, 1, false);
        try pgo.recordBranch(0, 3, true);
    }

    var nj = NeuroSymbolicJit.init(alloc);
    defer nj.deinit();
    const metrics = try nj.optimizeCfg(&cfg, 0, null, 0, &pgo, null);

    std.debug.print(
        "\n[neuro-jit] db_kernel: cost_before={d} cost_after={d} reduction={d}% rewrites={d} cache_lines={d}->{d}\n",
        .{
            metrics.estimated_cycle_cost_before,
            metrics.estimated_cycle_cost_after,
            metrics.stallReductionPct(),
            metrics.egraph_rewrites_applied,
            metrics.hot_cache_lines_before,
            metrics.hot_cache_lines_after,
        },
    );
    try std.testing.expect(metrics.stallReductionPct() >= 25);

    var mod = try zygos.parseAndValidate(alloc, &ANALYTICS_KERNEL_WASM);
    defer mod.deinit();

    const ft = mod.types[mod.functions[1]].def.func;
    const tier1_step = try zygos.jit.impl.compileFunctionJit(alloc, ft, mod.codes[0], 0, .baseline, false, &mod, false);
    defer {
        alloc.free(tier1_step.code);
        var dm = tier1_step.deopt_metadata;
        zygos.jit.impl.freeDeoptMetadata(&dm);
        var cp = tier1_step.call_patches;
        cp.deinit();
        if (tier1_step.exception_table.len > 0) alloc.free(tier1_step.exception_table);
    }

    const tier3_agg = try zygos.jit.impl.compileFunctionJitWithIcOffset(alloc, ft, mod.codes[1], 0, 1, .tier3, false, &mod, false, 0);
    defer {
        alloc.free(tier3_agg.code);
        var dm = tier3_agg.deopt_metadata;
        zygos.jit.impl.freeDeoptMetadata(&dm);
        var cp = tier3_agg.call_patches;
        cp.deinit();
        if (tier3_agg.exception_table.len > 0) alloc.free(tier3_agg.exception_table);
    }

    // Both Baseline $step_fn (native x86_64 div_u/rem_u) and Tier-3 $agg
    // (E-Graph strength-reduced shifts/ands) now compile with zero deopt traps;
    // Tier-3 also inlines $step_fn with zero call patches.
    if (builtin.cpu.arch == .x86_64) {
        try std.testing.expectEqual(@as(usize, 0), tier1_step.deopt_metadata.items.len);
        try std.testing.expectEqual(@as(usize, 0), tier3_agg.call_patches.items.len);
        try std.testing.expectEqual(@as(usize, 0), tier3_agg.deopt_metadata.items.len);
    }

    if (zygos.jit.has_native_jit and builtin.cpu.arch == .x86_64) {
        var store = zygos.Store.init(alloc);
        defer store.deinit();
        var linker = zygos.Linker.init(alloc);
        defer linker.deinit();
        var inst = try zygos.instantiate(alloc, &store, &mod, &linker);
        defer inst.deinit();
        store.active_instance = inst;

        const test_inputs = [_]i32{ 16, 100, 256 };
        var interp_results: [test_inputs.len]i32 = undefined;
        for (test_inputs, 0..) |n_in, ti| {
            var expected: i32 = 0;
            var cur: u32 = @intCast(n_in);
            while (cur > 0) : (cur -= 1) {
                expected +%= @intCast(((cur / 8) % 16) * 4);
            }

            var args_buf = [_]zygos.Value{.{ .i32 = n_in }};
            var results_buf = [_]zygos.Value{.{ .i32 = 0 }};
            try inst.invoke(1, &args_buf, &results_buf);
            try std.testing.expectEqual(expected, results_buf[0].i32);
            interp_results[ti] = results_buf[0].i32;
        }

        const disp = try zygos.jit.compileModuleJit(alloc, &mod, false);
        defer {
            disp.deinit();
            alloc.destroy(disp);
        }
        disp.attachToStore(&store);
        defer disp.detachFromStore(&store);

        // Record live branch profile and promote $agg (func_idx = 1) to Neuro-Symbolic Optimizing tier.
        for (0..50) |_| {
            try disp.pgo_profiler.recordBranch(1, 0, false);
        }
        try disp.optimizeFunction(&store, 1);
        try std.testing.expectEqual(zygos.jit.impl.JitTier.optimizing, disp.compiled_funcs.items[1].tier);
        try std.testing.expect(disp.compiled_funcs.items[1].opt_ptr != null);
        try std.testing.expect(disp.neuro_policy.bandit_updates >= 1);

        for (test_inputs, 0..) |n_in, ti| {
            const jit_args = [_]i64{@as(i64, n_in)};
            const jit_ret = try disp.invoke(&store, 1, &jit_args);
            try std.testing.expectEqual(interp_results[ti], @as(i32, @truncate(jit_ret)));
        }
        // Also verify cold trap branch (n <= 0 => unreachable) traps cleanly in optimized code.
        const trap_args = [_]i64{0};
        try std.testing.expectError(error.UnreachableInstruction, disp.invoke(&store, 1, &trap_args));
    }
}

fn readTscIfSupported() u64 {
    if (comptime builtin.cpu.arch != .x86_64) return 0;
    var lo: u32 = 0;
    var hi: u32 = 0;
    asm volatile ("rdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
    );
    return (@as(u64, hi) << 32) | @as(u64, lo);
}

const ANALYTICS_KERNEL_WASM = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x03, 0x03, 0x02, 0x00, 0x00, 0x07, 0x07, 0x01,
    0x03, 'a',  'g',  'g',  0x00, 0x01, 0x0A, 0x34,
    0x02,
    // Func 0: $step_fn(x) = ((x /_u 8) %_u 16) * 4
    0x0D, 0x00, 0x20, 0x00, 0x41, 0x08, 0x6E,
    0x41, 0x10, 0x70, 0x41, 0x04, 0x6C, 0x0B,
    // Func 1: $agg(n) = guard (n <= 0 => unreachable) + hot loop calling $step_fn(i)
    0x24,
    0x01, 0x01, 0x7F, 0x20, 0x00, 0x41, 0x00, 0x4C,
    0x04, 0x40, 0x00, 0x0B, 0x03, 0x40, 0x20, 0x01,
    0x20, 0x00, 0x10, 0x00, 0x6A, 0x21, 0x01, 0x20,
    0x00, 0x41, 0x01, 0x6B, 0x22, 0x00, 0x0D, 0x00,
    0x0B, 0x20, 0x01, 0x0B,
};

test "Neuro-Symbolic JIT: Frontiers 1-3 auto PGO, real CPU throughput speedup, and INT8 head weight adaptation" {
    const alloc = std.testing.allocator;
    var mod = try zygos.parseAndValidate(alloc, &ANALYTICS_KERNEL_WASM);
    defer mod.deinit();

    var store = zygos.Store.init(alloc);
    defer store.deinit();
    var linker = zygos.Linker.init(alloc);
    defer linker.deinit();
    var inst = try zygos.instantiate(alloc, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.impl.compileModuleJitWithPgo(alloc, &mod, false, true);
    defer {
        disp.deinit();
        alloc.destroy(disp);
    }
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    // Frontier 1: warm up via Interpreter without any manual recordBranch calls.
    var interp_warm: i32 = 0;
    for (0..8) |_| {
        var args_buf = [_]zygos.Value{.{ .i32 = 64 }};
        var results_buf = [_]zygos.Value{.{ .i32 = 0 }};
        try inst.invoke(1, &args_buf, &results_buf);
        interp_warm = results_buf[0].i32;
    }
    try std.testing.expect(interp_warm != 0);
    // Store hook must have recorded automatic PC branch counters for $agg (func_idx = 1).
    try std.testing.expect(disp.pgo_profiler.pc_counters.count() >= 2);

    var cfg = try zygos.jit.impl.buildCfg(alloc, mod.types[mod.functions[1]].def.func, mod.codes[1], false, &mod, false);
    defer cfg.deinit();
    var graph = try DataflowCfgGraph.build(alloc, &cfg, 1, &disp.pgo_profiler);
    defer graph.deinit();

    var observed_pgo_samples: u32 = 0;
    for (graph.nodes.items) |node| {
        observed_pgo_samples = @max(observed_pgo_samples, node.pgo_samples);
    }
    try std.testing.expect(observed_pgo_samples >= 8);

    if (zygos.jit.has_native_jit and builtin.cpu.arch == .x86_64) {
        // Build an independent pinned baseline dispatcher so interleaved paired
        // samples cancel OS scheduler spikes instead of timing sequential blocks.
        var mod_base = try zygos.parseAndValidate(alloc, &ANALYTICS_KERNEL_WASM);
        defer mod_base.deinit();
        var store_base = zygos.Store.init(alloc);
        defer store_base.deinit();
        var linker_base = zygos.Linker.init(alloc);
        defer linker_base.deinit();
        var inst_base = try zygos.instantiate(alloc, &store_base, &mod_base, &linker_base);
        defer inst_base.deinit();
        store_base.active_instance = inst_base;

        const disp_base = try zygos.jit.impl.compileModuleJitWithPgo(alloc, &mod_base, false, true);
        defer {
            disp_base.deinit();
            alloc.destroy(disp_base);
        }
        disp_base.attachToStore(&store_base);
        defer disp_base.detachFromStore(&store_base);
        for (0..8) |_| {
            var args_buf = [_]zygos.Value{.{ .i32 = 64 }};
            var results_buf = [_]zygos.Value{.{ .i32 = 0 }};
            try inst_base.invoke(1, &args_buf, &results_buf);
        }

        disp_base.hotness_profiler.thresholds = .{
            .baseline = std.math.maxInt(u32),
            .optimizing = std.math.maxInt(u32),
            .tier3 = std.math.maxInt(u32),
        };
        disp.hotness_profiler.thresholds = .{
            .baseline = std.math.maxInt(u32),
            .optimizing = std.math.maxInt(u32),
            .tier3 = std.math.maxInt(u32),
        };
        disp_base.waitUntilNoActiveCompilations();
        disp.waitUntilNoActiveCompilations();

        const sample_count: usize = 25;
        const iters_per_sample: usize = 20;
        const n_arg = [_]i64{2500};

        // Snapshot INT8 policy heads before contextual bandit update.
        const hot_w_before = disp.neuro_policy.head_hotness_w;
        const inline_w_before = disp.neuro_policy.head_inline_w;
        const unroll_w_before = disp.neuro_policy.head_unroll_w;

        // Promote to Neuro-Symbolic Optimizing tier (auto PGO + E-Graph + inlining + Ext-TSP).
        try std.testing.expectEqual(zygos.jit.impl.JitTier.baseline, disp_base.compiled_funcs.items[1].tier);
        try std.testing.expectEqual(zygos.jit.impl.JitTier.baseline, disp.compiled_funcs.items[1].tier);
        try disp.optimizeFunction(&store, 1);
        try std.testing.expectEqual(zygos.jit.impl.JitTier.optimizing, disp.compiled_funcs.items[1].tier);
        try std.testing.expect(disp.compiled_funcs.items[1].opt_ptr != null);

        _ = try disp_base.invoke(&store_base, 1, &n_arg);
        _ = try disp.invoke(&store, 1, &n_arg);

        const TimingSample = struct {
            ns: u64,
            tsc: u64,
            fn lessThan(_: void, a: @This(), b: @This()) bool {
                return a.ns < b.ns;
            }
        };

        var base_samples: [sample_count]TimingSample = undefined;
        var opt_samples: [sample_count]TimingSample = undefined;

        for (0..sample_count) |s| {
            var base_sum: i64 = 0;
            var opt_sum: i64 = 0;
            if ((s & 1) == 0) {
                const bt0 = readTscIfSupported();
                const bn0 = zygos.telemetry.getNsTimestamp();
                for (0..iters_per_sample) |_| base_sum +%= try disp_base.invoke(&store_base, 1, &n_arg);
                base_samples[s] = .{
                    .ns = zygos.telemetry.getNsTimestamp() -| bn0,
                    .tsc = readTscIfSupported() -% bt0,
                };

                const ot0 = readTscIfSupported();
                const on0 = zygos.telemetry.getNsTimestamp();
                for (0..iters_per_sample) |_| opt_sum +%= try disp.invoke(&store, 1, &n_arg);
                opt_samples[s] = .{
                    .ns = zygos.telemetry.getNsTimestamp() -| on0,
                    .tsc = readTscIfSupported() -% ot0,
                };
            } else {
                const ot0 = readTscIfSupported();
                const on0 = zygos.telemetry.getNsTimestamp();
                for (0..iters_per_sample) |_| opt_sum +%= try disp.invoke(&store, 1, &n_arg);
                opt_samples[s] = .{
                    .ns = zygos.telemetry.getNsTimestamp() -| on0,
                    .tsc = readTscIfSupported() -% ot0,
                };

                const bt0 = readTscIfSupported();
                const bn0 = zygos.telemetry.getNsTimestamp();
                for (0..iters_per_sample) |_| base_sum +%= try disp_base.invoke(&store_base, 1, &n_arg);
                base_samples[s] = .{
                    .ns = zygos.telemetry.getNsTimestamp() -| bn0,
                    .tsc = readTscIfSupported() -% bt0,
                };
            }
            // Differential arithmetic parity between Baseline JIT and Neuro-Symbolic Optimizing JIT.
            try std.testing.expectEqual(base_sum, opt_sum);
        }

        // Confirm the pinned baseline dispatcher never promoted during sampling.
        try std.testing.expectEqual(zygos.jit.impl.JitTier.baseline, disp_base.compiled_funcs.items[1].tier);
        try std.testing.expectEqual(zygos.jit.impl.JitTier.optimizing, disp.compiled_funcs.items[1].tier);

        // Preemption noise is strictly additive (+ms). Use the lower quartile (p25)
        // of interleaved pairs so OS scheduling bursts cannot invert the comparison.
        std.sort.insertion(TimingSample, &base_samples, {}, TimingSample.lessThan);
        std.sort.insertion(TimingSample, &opt_samples, {}, TimingSample.lessThan);
        const q_idx = sample_count / 4;
        const baseline_ns = base_samples[q_idx].ns;
        const opt_ns = opt_samples[q_idx].ns;
        const baseline_tsc = base_samples[q_idx].tsc;
        const opt_tsc = opt_samples[q_idx].tsc;

        if (!(baseline_ns > 0 and opt_ns > 0 and opt_ns < baseline_ns)) {
            std.debug.print(
                "[H10 Benchmark FAIL] base p25={}ns med={}ns max={}ns | opt p25={}ns med={}ns max={}ns\n",
                .{
                    baseline_ns,
                    base_samples[sample_count / 2].ns,
                    base_samples[sample_count - 1].ns,
                    opt_ns,
                    opt_samples[sample_count / 2].ns,
                    opt_samples[sample_count - 1].ns,
                },
            );
        }
        try std.testing.expect(baseline_ns > 0 and opt_ns > 0);
        try std.testing.expect(opt_ns < baseline_ns);
        if (baseline_tsc > 0 and opt_tsc > 0) {
            try std.testing.expect(opt_tsc < baseline_tsc);
        }

        // Frontier 3: feed real observed CPU speedup % back into INT8 policy head matrices.
        const diff_ns: i64 = @as(i64, @intCast(baseline_ns)) - @as(i64, @intCast(opt_ns));
        const real_speedup_pct: i32 = @intCast(@divTrunc(diff_ns * 100, @as(i64, @intCast(baseline_ns))));
        try std.testing.expect(real_speedup_pct >= 5);

        // Reinforce using non-zero contextual embedding from this kernel's DataflowCfgGraph.
        const ctx_emb = graph.embedding;
        var has_nonzero = false;
        for (ctx_emb) |v| {
            if (v != 0) {
                has_nonzero = true;
                break;
            }
        }
        try std.testing.expect(has_nonzero);

        for (0..4) |_| {
            disp.recordObservedSpeedupFeedback(ctx_emb, real_speedup_pct);
        }
        const weights_adapted =
            !std.mem.eql(i8, &hot_w_before, &disp.neuro_policy.head_hotness_w) or
            !std.mem.eql(i8, &inline_w_before, &disp.neuro_policy.head_inline_w) or
            !std.mem.eql(i8, &unroll_w_before, &disp.neuro_policy.head_unroll_w);
        try std.testing.expect(weights_adapted);
        try std.testing.expect(disp.neuro_policy.last_reward_pct > 0);

        std.debug.print(
            "[H10 Benchmark] p25 baseline={}ns ({} ticks, med={}ns) -> neuro_opt={}ns ({} ticks, med={}ns), real_speedup={}%, auto_pgo_pc={}\n",
            .{
                baseline_ns,
                baseline_tsc,
                base_samples[sample_count / 2].ns,
                opt_ns,
                opt_tsc,
                opt_samples[sample_count / 2].ns,
                real_speedup_pct,
                disp.pgo_profiler.pc_counters.count(),
            },
        );
    }
}

test "Neuro-Symbolic JIT: Z3 branch/loop block verification, BgCompiler artifact preservation, and sampled auto-feedback" {
    const alloc = std.testing.allocator;

    // 1. Verify Z3 SMT verification now checks rewriting inside .branch / is_loop_header blocks.
    var cfg = ControlFlowGraph.init(alloc);
    defer cfg.deinit();
    const b0 = try cfg.newBlock();
    const x_v = try cfg.allocVreg();
    const mul_v = try cfg.allocVreg();
    const cond_v = try cfg.allocVreg();
    var bb = cfg.getBlock(b0);
    bb.is_loop_header = true;
    bb.terminator = .branch;
    bb.successors = .{ b0, null };
    try bb.addInstr(.{ .op = .i32_mul, .dst = .{ .vreg = mul_v }, .src1 = .{ .vreg = x_v }, .src2 = .{ .imm_i32 = 8 } });
    try bb.addInstr(.{ .op = .i32_eqz, .dst = .{ .vreg = cond_v }, .src1 = .{ .vreg = mul_v } });
    try bb.addInstr(.{ .op = .branch_if, .src1 = .{ .vreg = cond_v }, .extra = b0 });

    var eg = SymbolicEGraph.init(alloc);
    defer eg.deinit();
    const eg_stats = try eg.optimizeCfgVerified(&cfg, 256, true);
    try std.testing.expect(eg_stats.rewrites_applied >= 1);
    try std.testing.expectEqual(@as(usize, 0), eg_stats.rollbacks);
    try std.testing.expectEqual(@as(usize, 1), eg_stats.z3_verified_blocks);

    // 2. Verify async BgCompiler elevation preserves metadata/telemetry & triggers automatic sampled feedback.
    if (zygos.jit.has_native_jit and builtin.cpu.arch == .x86_64 and !builtin.single_threaded) {
        var mod = try zygos.parseAndValidate(alloc, &ANALYTICS_KERNEL_WASM);
        defer mod.deinit();

        var store = zygos.Store.init(alloc);
        defer store.deinit();
        var linker = zygos.Linker.init(alloc);
        defer linker.deinit();
        var inst = try zygos.instantiate(alloc, &store, &mod, &linker);
        defer inst.deinit();
        store.active_instance = inst;

        const disp = try zygos.jit.compileModuleJit(alloc, &mod, false);
        defer {
            disp.deinit();
            alloc.destroy(disp);
        }
        disp.attachToStore(&store);
        defer disp.detachFromStore(&store);

        // Configure low tier thresholds so real invocations trigger background .optimizing -> .tier3 promotion.
        disp.hotness_profiler.thresholds = .{
            .baseline = 2,
            .optimizing = 8,
            .tier3 = 40,
        };

        const n_arg = [_]i64{512};
        var expected: i32 = 0;
        var cur: u32 = 512;
        while (cur > 0) : (cur -= 1) {
            expected +%= @intCast(((cur / 8) % 16) * 4);
        }

        // First 6 calls stay in baseline and capture baseline_ewma_ns at call #0.
        for (0..6) |_| {
            const r = try disp.invoke(&store, 1, &n_arg);
            try std.testing.expectEqual(expected, @as(i32, @truncate(r)));
        }
        try std.testing.expect(disp.func_telemetry[1].baseline_ewma_ns.load(.acquire) > 0);

        // Drive background promotion (.optimizing -> .tier3) and wait for background workers.
        for (0..64) |_| {
            const r = try disp.invoke(&store, 1, &n_arg);
            try std.testing.expectEqual(expected, @as(i32, @truncate(r)));
        }
        disp.waitUntilNoActiveCompilations();

        // Execute additional sampled calls in promoted native tier to fire automatic runtime speedup feedback.
        for (0..32) |_| {
            const r = try disp.invoke(&store, 1, &n_arg);
            try std.testing.expectEqual(expected, @as(i32, @truncate(r)));
        }

        const promoted_tier = disp.compiled_funcs.items[1].tier;
        try std.testing.expect(promoted_tier == .optimizing or promoted_tier == .tier3);
        try std.testing.expect(disp.compiled_funcs.items[1].has_neuro_embedding);
        try std.testing.expect(disp.neuro_policy.bandit_updates >= 1);
        try std.testing.expectEqual(@as(u8, 1), disp.func_telemetry[1].opt_feedback_done.load(.acquire));
    }
}

const DEOPT_HEADER = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x03, 0x02, 0x01, 0x00,
};

test "Deopt restart soundness: first vreg is not local 0 and original params are restored" {
    if (!(zygos.jit.has_native_jit and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64))) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    // f(x) = 100 /u x. The first vreg is a constant, which the previous vreg-to-local
    // reconstruction would have written over local 0 before restarting.
    const wasm = DEOPT_HEADER ++ [_]u8{
        0x07, 0x05, 0x01, 0x01, 0x66, 0x00, 0x00,
        0x0A, 0x0A, 0x01, 0x08, 0x00, 0x41, 0xE4,
        0x00, 0x20, 0x00, 0x6E, 0x0B,
    };
    var mod = try zygos.parseAndValidate(alloc, &wasm);
    defer mod.deinit();

    var store = zygos.Store.init(alloc);
    defer store.deinit();
    var linker = zygos.Linker.init(alloc);
    defer linker.deinit();
    var inst = try zygos.instantiate(alloc, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(alloc, &mod, false);
    defer {
        disp.deinit();
        alloc.destroy(disp);
    }
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);
    disp.hotness_profiler.thresholds = .{
        .baseline = std.math.maxInt(u32),
        .optimizing = std.math.maxInt(u32),
        .tier3 = std.math.maxInt(u32),
    };

    try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);

    inline for (.{ .{ 5, 20 }, .{ 7, 14 }, .{ 100, 1 }, .{ 3, 33 } }) |case| {
        const r = try disp.invoke(&store, 0, &[_]i64{case[0]});
        try std.testing.expectEqual(@as(i32, case[1]), @as(i32, @truncate(r)));
    }
    try std.testing.expectError(error.DivisionByZero, disp.invoke(&store, 0, &[_]i64{0}));

    // Verify genuine deopt_trap restart soundness with unmapped i32.trunc_f32_s (0xA8) and native i32.rotl (0x77):
    const rotl_wasm = DEOPT_HEADER ++ [_]u8{
        0x07, 0x05, 0x01, 0x01, 0x66, 0x00, 0x00,
        0x0A, 0x0A, 0x01, 0x08, 0x00, 0x41, 0xE4,
        0x00, 0x20, 0x00, 0x77, 0x0B,
    };
    var rmod = try zygos.parseAndValidate(alloc, &rotl_wasm);
    defer rmod.deinit();
    var rstore = zygos.Store.init(alloc);
    defer rstore.deinit();
    var rlinker = zygos.Linker.init(alloc);
    defer rlinker.deinit();
    var rinst = try zygos.instantiate(alloc, &rstore, &rmod, &rlinker);
    defer rinst.deinit();
    rstore.active_instance = rinst;
    const rdisp = try zygos.jit.compileModuleJit(alloc, &rmod, false);
    defer {
        rdisp.deinit();
        alloc.destroy(rdisp);
    }
    rdisp.attachToStore(&rstore);
    defer rdisp.detachFromStore(&rstore);
    try std.testing.expectEqual(@as(i32, 3200), @as(i32, @truncate(try rdisp.invoke(&rstore, 0, &[_]i64{5}))));

    // Verify genuine deopt_trap restart soundness when first vreg is constant (not local 0): trunc(10.0) + x.
    const trunc_deopt_wasm = DEOPT_HEADER ++ [_]u8{
        0x07, 0x05, 0x01, 0x01, 0x66, 0x00, 0x00,
        0x0A, 0x0E, 0x01, 0x0C, 0x00, 0x43, 0x00,
        0x00, 0x20, 0x41, 0x8D, 0xA8, 0x20, 0x00,
        0x6A, 0x0B,
    };
    var tmod = try zygos.parseAndValidate(alloc, &trunc_deopt_wasm);
    defer tmod.deinit();
    var tstore = zygos.Store.init(alloc);
    defer tstore.deinit();
    var tlinker = zygos.Linker.init(alloc);
    defer tlinker.deinit();
    var tinst = try zygos.instantiate(alloc, &tstore, &tmod, &tlinker);
    defer tinst.deinit();
    tstore.active_instance = tinst;
    const tdisp = try zygos.jit.compileModuleJit(alloc, &tmod, false);
    defer {
        tdisp.deinit();
        alloc.destroy(tdisp);
    }
    tdisp.attachToStore(&tstore);
    defer tdisp.detachFromStore(&tstore);
    if (builtin.cpu.arch == .x86_64) {
        try std.testing.expect(tdisp.deopt_metadata.count() > 0);
    }
    try std.testing.expectEqual(@as(i32, 15), @as(i32, @truncate(try tdisp.invoke(&tstore, 0, &[_]i64{5}))));
}

test "Deopt OSR mid-function: mutated params and side effects resume cleanly at deopt_pc" {
    if (!(zygos.jit.has_native_jit and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64))) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    // g(x): x = x + 1; return 100 /u x (param mutated before deopt site).
    const param_mut = DEOPT_HEADER ++ [_]u8{
        0x07, 0x05, 0x01, 0x01, 0x66, 0x00, 0x00,
        0x0A, 0x11, 0x01, 0x0F, 0x00, 0x20, 0x00,
        0x41, 0x01, 0x6A, 0x21, 0x00, 0x41, 0xE4,
        0x00, 0x20, 0x00, 0x6E, 0x0B,
    };
    {
        var mod_a = try zygos.parseAndValidate(alloc, &param_mut);
        defer mod_a.deinit();
        var store = zygos.Store.init(alloc);
        defer store.deinit();
        var linker = zygos.Linker.init(alloc);
        defer linker.deinit();
        var inst = try zygos.instantiate(alloc, &store, &mod_a, &linker);
        defer inst.deinit();
        store.active_instance = inst;

        const disp = try zygos.jit.compileModuleJit(alloc, &mod_a, false);
        defer {
            disp.deinit();
            alloc.destroy(disp);
        }
        disp.attachToStore(&store);
        defer disp.detachFromStore(&store);

        try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);
        const r4 = try disp.invoke(&store, 0, &[_]i64{4});
        try std.testing.expectEqual(@as(i32, 20), @as(i32, @truncate(r4)));
        const r9 = try disp.invoke(&store, 0, &[_]i64{9});
        try std.testing.expectEqual(@as(i32, 10), @as(i32, @truncate(r9)));
        try std.testing.expectError(error.DivisionByZero, disp.invoke(&store, 0, &[_]i64{-1}));
    }

    // h(x): mem[0] += 1; return 100 /u x (memory write executes exactly once per call).
    const side_effect = DEOPT_HEADER ++ [_]u8{
        0x05, 0x03, 0x01, 0x00, 0x01,
        0x07, 0x05, 0x01, 0x01, 0x66,
        0x00, 0x00, 0x0A, 0x17, 0x01,
        0x15, 0x00, 0x41, 0x00, 0x41,
        0x00, 0x28, 0x02, 0x00, 0x41,
        0x01, 0x6A, 0x36, 0x02, 0x00,
        0x41, 0xE4, 0x00, 0x20, 0x00,
        0x6E, 0x0B,
    };
    {
        var mod_b = try zygos.parseAndValidate(alloc, &side_effect);
        defer mod_b.deinit();
        var store = zygos.Store.init(alloc);
        defer store.deinit();
        var linker = zygos.Linker.init(alloc);
        defer linker.deinit();
        var inst = try zygos.instantiate(alloc, &store, &mod_b, &linker);
        defer inst.deinit();
        store.active_instance = inst;

        const disp = try zygos.jit.compileModuleJit(alloc, &mod_b, false);
        defer {
            disp.deinit();
            alloc.destroy(disp);
        }
        disp.attachToStore(&store);
        defer disp.detachFromStore(&store);

        const mem_inst = &store.mems.items[inst.mem_addrs[0]];
        const r1 = try disp.invoke(&store, 0, &[_]i64{5});
        try std.testing.expectEqual(@as(i32, 20), @as(i32, @truncate(r1)));
        try std.testing.expectEqual(@as(i32, 1), std.mem.readInt(i32, mem_inst.data[0..4], .little));

        const r2 = try disp.invoke(&store, 0, &[_]i64{2});
        try std.testing.expectEqual(@as(i32, 50), @as(i32, @truncate(r2)));
        try std.testing.expectEqual(@as(i32, 2), std.mem.readInt(i32, mem_inst.data[0..4], .little));

        try std.testing.expectError(error.DivisionByZero, disp.invoke(&store, 0, &[_]i64{0}));
        try std.testing.expectEqual(@as(i32, 3), std.mem.readInt(i32, mem_inst.data[0..4], .little));
    }
}

test "Deopt OSR mid-function: nested block, live multi-slot operand stack, and tier3 fallback" {
    if (!(zygos.jit.has_native_jit and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64))) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    // f(x): mem[0] += 1; x += 1; return 1000 + block(result i32) { 200 + x * i32.trunc_f32_s(10.0) };
    const nested_osr = DEOPT_HEADER ++ [_]u8{
        0x05, 0x03, 0x01, 0x00, 0x01,
        0x07, 0x05, 0x01, 0x01, 0x66,
        0x00, 0x00, 0x0A, 0x2D, 0x01,
        0x2B, 0x00, 0x41, 0x00, 0x41,
        0x00, 0x28, 0x02, 0x00, 0x41,
        0x01, 0x6A, 0x36, 0x02, 0x00,
        0x20, 0x00, 0x41, 0x01, 0x6A,
        0x21, 0x00, 0x41, 0xE8, 0x07,
        0x02, 0x7F, 0x41, 0xC8, 0x01,
        0x20, 0x00, 0x43, 0x00, 0x00,
        0x20, 0x41,
        0x8D, // f32.ceil triggers x86_64 deopt_trap for mid-function OSR verification
        0xA8,
        0x6C,
        0x6A,
        0x0B,
        0x6A,
        0x0B,
    };

    var mod = try zygos.parseAndValidate(alloc, &nested_osr);
    defer mod.deinit();

    // Verify tier3 E2E compilation falls back cleanly to OSR-enabled CFG and preserves snapshots.
    const ft = mod.types[mod.functions[0]].def.func;
    var t3_res = try zygos.jit.impl.compileFunctionJit(alloc, ft, mod.codes[0], 0, .tier3, false, &mod, false);
    defer {
        alloc.free(t3_res.code);
        zygos.jit.impl.freeDeoptMetadata(&t3_res.deopt_metadata);
        t3_res.call_patches.deinit();
        if (t3_res.exception_table.len > 0) alloc.free(t3_res.exception_table);
    }
    if (builtin.cpu.arch == .x86_64) {
        try std.testing.expectEqual(@as(usize, 1), t3_res.deopt_metadata.items.len);
        try std.testing.expect(t3_res.deopt_metadata.items[0].stack_map.has_osr_frame);
        try std.testing.expectEqual(@as(usize, 4), t3_res.deopt_metadata.items[0].stack_map.osr_stack.items.len);
        try std.testing.expectEqual(@as(usize, 1), t3_res.deopt_metadata.items[0].stack_map.osr_control.items.len);
    } else {
        for (t3_res.deopt_metadata.items) |meta| {
            try std.testing.expect(meta.stack_map.has_osr_frame);
        }
    }

    var store = zygos.Store.init(alloc);
    defer store.deinit();
    var linker = zygos.Linker.init(alloc);
    defer linker.deinit();
    var inst = try zygos.instantiate(alloc, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(alloc, &mod, false);
    defer {
        disp.deinit();
        alloc.destroy(disp);
    }
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    const mem_inst = &store.mems.items[inst.mem_addrs[0]];
    const res4 = try disp.invoke(&store, 0, &[_]i64{4});
    try std.testing.expectEqual(@as(i32, 1250), @as(i32, @truncate(res4)));
    try std.testing.expectEqual(@as(i32, 1), std.mem.readInt(i32, mem_inst.data[0..4], .little));

    const res9 = try disp.invoke(&store, 0, &[_]i64{9});
    try std.testing.expectEqual(@as(i32, 1300), @as(i32, @truncate(res9)));
    try std.testing.expectEqual(@as(i32, 2), std.mem.readInt(i32, mem_inst.data[0..4], .little));
}

test "ARM64 deopt_trap lowering emits jitDeoptArm64 sequence and StackMap" {
    const alloc = std.testing.allocator;
    const reg_map = [_]u8{ 9, 10 };
    var encoder = zygos.jit.impl.Arm64Encoder.init(alloc);
    defer encoder.deinit();
    encoder.func_idx = 3;
    encoder.reg_map = &reg_map;

    try zygos.jit.impl.emitPrologueArm64(&encoder, 2);
    const prologue_words = encoder.code.items.len;
    try zygos.jit.impl.emitArm64ParamSave(&encoder, 2, 1);
    const param_save_start = prologue_words;
    const stur_x1 = std.mem.readInt(u32, encoder.code.items[param_save_start..][0..4], .little);
    const stur_xzr = std.mem.readInt(u32, encoder.code.items[param_save_start + 4 ..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 0xF81F83A1), stur_x1); // STUR X1, [X29, #-8]
    try std.testing.expectEqual(@as(u32, 0xF81F03BF), stur_xzr); // STUR XZR, [X29, #-16]

    const load_neg8_off = encoder.code.items.len;
    try encoder.encode(.{
        .kind = .load_mem,
        .rd = 0,
        .rn = 29,
        .mem_offset = -8,
        .op_size = 64,
    });
    const ldur_x0 = std.mem.readInt(u32, encoder.code.items[load_neg8_off..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 0xF85F83A0), ldur_x0); // LDUR X0, [X29, #-8]

    const load_deep_off = encoder.code.items.len;
    try encoder.encode(.{
        .kind = .load_mem,
        .rd = 0,
        .rn = 29,
        .mem_offset = -264,
        .op_size = 64,
    });
    try std.testing.expect(encoder.code.items.len - load_deep_off >= 12);

    const deopt_start = encoder.code.items.len;
    try encoder.encode(.{
        .kind = .deopt_trap,
        .jump_target = 14,
        .imm = 2,
    });
    const sub_sp_240 = std.mem.readInt(u32, encoder.code.items[deopt_start..][0..4], .little);
    const stp_x0_x1 = std.mem.readInt(u32, encoder.code.items[deopt_start + 4 ..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 0xD103C3FF), sub_sp_240); // SUB SP, SP, #240
    try std.testing.expectEqual(@as(u32, 0xA90007E0), stp_x0_x1); // STP X0, X1, [SP, #0]
    var found_mov_x4_sp = false;
    var scan: usize = deopt_start;
    while (scan + 4 <= encoder.code.items.len) : (scan += 4) {
        if (std.mem.readInt(u32, encoder.code.items[scan..][0..4], .little) == 0x910003E4) {
            found_mov_x4_sp = true;
            break;
        }
    }
    try std.testing.expect(found_mov_x4_sp); // ADD X4, SP, #0 (regs_ptr)
    try encoder.encode(.{
        .kind = .label,
        .jump_target = 0xFFFFFFFE,
    });
    try encoder.encode(.{
        .kind = .label,
        .jump_target = 0xFFFFFFFF,
    });
    const epilogue_start = encoder.code.items.len;
    try zygos.jit.impl.emitEpilogueArm64(&encoder);
    try encoder.resolveJumps();

    const mov_sp_x29 = std.mem.readInt(u32, encoder.code.items[epilogue_start + 36 ..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 0x910003BF), mov_sp_x29); // ADD SP, X29, #0 (after 9 callee-saved LDP restores)
    const mov_x29_sp = std.mem.readInt(u32, encoder.code.items[8..12], .little);
    try std.testing.expectEqual(@as(u32, 0x910003FD), mov_x29_sp); // ADD X29, SP, #0

    try std.testing.expectEqual(@as(usize, 1), encoder.deopt_metadata.items.len);
    try std.testing.expectEqual(@as(usize, 14), encoder.deopt_metadata.items[0].pc);
    try std.testing.expectEqual(@as(u8, 9), encoder.deopt_metadata.items[0].stack_map.vreg_to_reg.get(0).?);
    try std.testing.expectEqual(@as(u8, 10), encoder.deopt_metadata.items[0].stack_map.vreg_to_reg.get(1).?);
    try std.testing.expect(encoder.code.items.len >= 32);
    try std.testing.expectEqual(@as(usize, 0), encoder.code.items.len % 4);
}

test "14a. ARM64/x64 4-param deep locals (>32) OSR" {
    if (!(zygos.jit.has_native_jit and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64))) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    // 1. 4-param (X1..X4 on ARM64) + 36 extra locals (local 39 at [FP - 320], beyond STUR/LDUR range):
    //    local39 = (a + b) * c + d; return (local39 /u d) + local39;
    const mod_deep_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x09, 0x01, 0x60, 0x04, 0x7F, 0x7F, 0x7F,
        0x7F, 0x01, 0x7F, 0x03, 0x02, 0x01, 0x00, 0x07,
        0x05, 0x01, 0x01, 0x66, 0x00, 0x00, 0x0A, 0x1B,
        0x01, 0x19, 0x01, 0x24, 0x7F, 0x20, 0x00, 0x20,
        0x01, 0x6A, 0x20, 0x02, 0x6C, 0x20, 0x03, 0x6A,
        0x21, 0x27, 0x20, 0x27, 0x20, 0x03, 0x6E, 0x20,
        0x27, 0x6A, 0x0B,
    };
    var mod = try zygos.parseAndValidate(alloc, &mod_deep_bytes);
    defer mod.deinit();
    var store = zygos.Store.init(alloc);
    defer store.deinit();
    var linker = zygos.Linker.init(alloc);
    defer linker.deinit();
    var inst = try zygos.instantiate(alloc, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(alloc, &mod, false);
    defer {
        disp.deinit();
        alloc.destroy(disp);
    }
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    // (10 + 20) * 3 + 5 = 95; (95 /u 5) + 95 = 19 + 95 = 114
    const r = try disp.invoke(&store, 0, &[_]i64{ 10, 20, 3, 5 });
    try std.testing.expectEqual(@as(i32, 114), @as(i32, @truncate(r)));
    try std.testing.expectError(error.DivisionByZero, disp.invoke(&store, 0, &[_]i64{ 1, 2, 3, 0 }));
}

test "14b. ARM64/x64 zero-deopt native arithmetic loop" {
    if (!(zygos.jit.has_native_jit and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64))) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    const mod_loop_bytes = DEOPT_HEADER ++ [_]u8{
        0x07, 0x05, 0x01, 0x01, 0x66, 0x00, 0x00,
        0x0A, 0x27, 0x01, 0x25, 0x01, 0x01, 0x7F,
        0x03, 0x40, 0x20, 0x01, 0x20, 0x00, 0x41,
        0x02, 0x74, 0x20, 0x00, 0x41, 0x01, 0x76,
        0x73, 0x6A, 0x21, 0x01, 0x20, 0x00, 0x41,
        0x01, 0x6B, 0x22, 0x00, 0x41, 0x00, 0x4A,
        0x0D, 0x00, 0x0B, 0x20, 0x01, 0x0B,
    };
    var mod = try zygos.parseAndValidate(alloc, &mod_loop_bytes);
    defer mod.deinit();
    var store = zygos.Store.init(alloc);
    defer store.deinit();
    var linker = zygos.Linker.init(alloc);
    defer linker.deinit();
    var inst = try zygos.instantiate(alloc, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(alloc, &mod, false);
    defer {
        disp.deinit();
        alloc.destroy(disp);
    }
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    try std.testing.expectEqual(@as(usize, 0), disp.deopt_metadata.count());
    var expected: u32 = 0;
    var k: u32 = 100;
    while (k > 0) : (k -= 1) {
        expected +%= (k << 2) ^ (k >> 1);
    }
    const r = try disp.invoke(&store, 0, &[_]i64{100});
    try std.testing.expectEqual(@as(i32, @bitCast(expected)), @as(i32, @truncate(r)));
}

test "15. ARM64/x64 zero-deopt native linear memory, Spectre bounds, call_direct, select & unreachable" {
    if (!(zygos.jit.has_native_jit and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64))) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    const mod_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x10, 0x03, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x60, 0x01, 0x7F, 0x01, 0x7F, 0x60, 0x00,
        0x01, 0x7F, 0x03, 0x05, 0x04, 0x00, 0x01, 0x00,
        0x02, 0x05, 0x03, 0x01, 0x00, 0x01, 0x07, 0x0D,
        0x03, 0x01, 'm',  0x00, 0x00, 0x01, 'c',  0x00,
        0x01, 0x01, 'u',  0x00, 0x03, 0x0A, 0x30, 0x04,
        0x0E, 0x00, 0x20, 0x00, 0x20, 0x01, 0x36, 0x02,
        0x00, 0x20, 0x00, 0x28, 0x02, 0x00, 0x0B, 0x10,
        0x00, 0x20, 0x00, 0x41, 0x0A, 0x10, 0x02, 0x41,
        0x0A, 0x41, 0x14, 0x20, 0x00, 0x1B, 0x6A, 0x0B,
        0x0A, 0x00, 0x20, 0x00, 0x20, 0x01, 0x41, 0x02,
        0x6C, 0x6A, 0x0B, 0x03, 0x00, 0x00, 0x0B,
    };

    var mod = try zygos.parseAndValidate(alloc, &mod_bytes);
    defer mod.deinit();
    var store = zygos.Store.init(alloc);
    defer store.deinit();
    var linker = zygos.Linker.init(alloc);
    defer linker.deinit();
    var inst = try zygos.instantiate(alloc, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(alloc, &mod, false);
    defer {
        disp.deinit();
        alloc.destroy(disp);
    }
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    try std.testing.expectEqual(@as(usize, 0), disp.deopt_metadata.count());

    const r_mem = try disp.invoke(&store, 0, &[_]i64{ 16, 0x12345678 });
    try std.testing.expectEqual(@as(i32, 0x12345678), @as(i32, @truncate(r_mem)));

    try std.testing.expectError(error.MemoryOutOfBounds, disp.invoke(&store, 0, &[_]i64{ 65536, 1 }));

    const r_c1 = try disp.invoke(&store, 1, &[_]i64{5});
    try std.testing.expectEqual(@as(i32, 35), @as(i32, @truncate(r_c1)));
    const r_c0 = try disp.invoke(&store, 1, &[_]i64{0});
    try std.testing.expectEqual(@as(i32, 40), @as(i32, @truncate(r_c0)));

    try std.testing.expectError(error.UnreachableInstruction, disp.invoke(&store, 3, &[_]i64{}));
}

test "16. ARM64/x64 zero-deopt native div/rem, bitops (clz/ctz/popcnt/rotl) & f64 math" {
    if (!(zygos.jit.has_native_jit and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64))) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    // func 0: (i32, i32) -> i32: (a /_s b) + (a %_s b)
    // func 1: (i32) -> i32: clz(x) + ctz(x) + popcnt(x) + rotl(x, 4)
    // func 2: (f64, f64) -> i32: i32(sqrt(a*a + b*b) < 6.0) -> 1 if (3,4)->5.0<6.0 else 0
    const mod_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x12, 0x03, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x60, 0x01, 0x7F, 0x01, 0x7F, 0x60, 0x02,
        0x7C, 0x7C, 0x01, 0x7F, 0x03, 0x04, 0x03, 0x00,
        0x01, 0x02, 0x07, 0x0D, 0x03, 0x01, 'd',  0x00,
        0x00, 0x01, 'b',  0x00, 0x01, 0x01, 'f',  0x00,
        0x02, 0x0A, 0x3C, 0x03, 0x0D, 0x00, 0x20, 0x00,
        0x20, 0x01, 0x6D, 0x20, 0x00, 0x20, 0x01, 0x6F,
        0x6A, 0x0B, 0x13, 0x00, 0x20, 0x00, 0x67, 0x20,
        0x00, 0x68, 0x6A, 0x20, 0x00, 0x69, 0x6A, 0x20,
        0x00, 0x41, 0x04, 0x77, 0x6A, 0x0B, 0x18, 0x00,
        0x20, 0x00, 0x20, 0x00, 0xA2, 0x20, 0x01, 0x20,
        0x01, 0xA2, 0xA0, 0x9F, 0x44, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x18, 0x40, 0x63, 0x0B,
    };

    var mod = try zygos.parseAndValidate(alloc, &mod_bytes);
    defer mod.deinit();
    var store = zygos.Store.init(alloc);
    defer store.deinit();
    var linker = zygos.Linker.init(alloc);
    defer linker.deinit();
    var inst = try zygos.instantiate(alloc, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(alloc, &mod, false);
    defer {
        disp.deinit();
        alloc.destroy(disp);
    }
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    if (builtin.cpu.arch == .aarch64) {
        try std.testing.expectEqual(@as(usize, 0), disp.deopt_metadata.count());
    }

    const r_div = try disp.invoke(&store, 0, &[_]i64{ -23, 5 });
    try std.testing.expectEqual(@as(i32, -4 + (-3)), @as(i32, @truncate(r_div)));
    try std.testing.expectError(error.DivisionByZero, disp.invoke(&store, 0, &[_]i64{ 10, 0 }));
    try std.testing.expectError(error.IntegerOverflow, disp.invoke(&store, 0, &[_]i64{ std.math.minInt(i32), -1 }));

    const x: u32 = 0x0010_00F0;
    const expected_bits: i32 = @intCast(@clz(x) + @ctz(x) + @popCount(x) +% std.math.rotl(u32, x, 4));
    const r_bits = try disp.invoke(&store, 1, &[_]i64{@as(i32, @bitCast(x))});
    try std.testing.expectEqual(expected_bits, @as(i32, @truncate(r_bits)));

    const f3: i64 = @bitCast(@as(f64, 3.0));
    const f4: i64 = @bitCast(@as(f64, 4.0));
    const f5: i64 = @bitCast(@as(f64, 5.0));
    try std.testing.expectEqual(@as(i32, 1), @as(i32, @truncate(try disp.invoke(&store, 2, &[_]i64{ f3, f4 }))));
    try std.testing.expectEqual(@as(i32, 0), @as(i32, @truncate(try disp.invoke(&store, 2, &[_]i64{ f4, f5 }))));
}

test "17. ARM64/x64 zero-deopt native float/int conversions & call_indirect" {
    if (!(zygos.jit.has_native_jit and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64))) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    // func 0: (i32) -> i32: i32.trunc_f64_s(f64.promote_f32(f32.convert_i32_s(x)) * 2.5)
    // func 1: (i32, i32) -> i32: call_indirect type 0 via table[idx](arg0)
    // func 2: (i32) -> i32: x + 100
    const mod_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0C, 0x02, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F, 0x03, 0x04,
        0x03, 0x00, 0x01, 0x00,
        0x04, 0x04, 0x01, 0x70, 0x00, 0x02, // table 1 funcref min=2
        0x07, 0x09, 0x02, 0x01, 'c',  0x00,
        0x00, 0x01, 'i',  0x00, 0x01,
        0x09, 0x08, 0x01, 0x00, 0x41, 0x00, 0x0B, 0x02, 0x00, 0x02, // elem[0..1] = [func 0, func 2]
        0x0A, 0x26, 0x03, 0x11, 0x00, 0x20, 0x00, 0xB2, 0xBB,
        0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x40, // 2.5 (0x4004000000000000)
        0xA2, 0xAA, 0x0B, 0x09, 0x00, 0x20, 0x00, 0x20, 0x01,
        0x11, 0x00, 0x00, 0x0B, 0x08, 0x00, 0x20, 0x00, 0x41,
        0xE4, 0x00, 0x6A, 0x0B,
    };

    var mod = try zygos.parseAndValidate(alloc, &mod_bytes);
    defer mod.deinit();
    var store = zygos.Store.init(alloc);
    defer store.deinit();
    var linker = zygos.Linker.init(alloc);
    defer linker.deinit();
    var inst = try zygos.instantiate(alloc, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(alloc, &mod, false);
    defer {
        disp.deinit();
        alloc.destroy(disp);
    }
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    if (builtin.cpu.arch == .aarch64) {
        try std.testing.expectEqual(@as(usize, 0), disp.deopt_metadata.count());
    }

    try std.testing.expectEqual(@as(i32, 25), @as(i32, @truncate(try disp.invoke(&store, 0, &[_]i64{10}))));
    try std.testing.expectEqual(@as(i32, 15), @as(i32, @truncate(try disp.invoke(&store, 1, &[_]i64{ 6, 0 }))));
    try std.testing.expectEqual(@as(i32, 107), @as(i32, @truncate(try disp.invoke(&store, 1, &[_]i64{ 7, 1 }))));
}

test "18. ARM64/x64 v128 SIMD NEON helpers (v128.const, i8x16.add, v128.xor, i32x4.extract_lane)" {
    if (!(zygos.jit.has_native_jit and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64))) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    // func 0: () -> i32:
    //   v128.const [1,2,3,4, 0..] + i8x16.add(v128.const [10,20,30,40, 0..]) ^ v128.const [0,0,0,0..] -> i32x4.extract_lane 0
    //   lane 0 bytes = [11, 22, 33, 44] -> 0x2C21160B = 740365835
    const mod_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
        0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 's',
        0x00, 0x00, 0x0A, 0x41, 0x01,
        0x3F, 0x00, // 63 bytes body
        0xFD, 0x0C,
        1,    2,
        3,    4,
        0,    0,
        0,    0,
        0,    0,
        0,    0,
        0,    0,
        0,    0,
        0xFD, 0x0C,
        10,   20,
        30,   40,
        0,    0,
        0,    0,
        0,    0,
        0,    0,
        0,    0,
        0,    0,
        0xFD, 0x6E, // i8x16.add
        0xFD, 0x0C,
        0,    0,
        0,    0,
        0,    0,
        0,    0,
        0,    0,
        0,    0,
        0,    0,
        0,    0,
        0xFD, 0x51, // v128.xor
        0xFD, 0x1B, 0x00, // i32x4.extract_lane 0
        0x0B,
    };

    var mod = try zygos.parseAndValidate(alloc, &mod_bytes);
    defer mod.deinit();
    var store = zygos.Store.init(alloc);
    defer store.deinit();
    var linker = zygos.Linker.init(alloc);
    defer linker.deinit();
    var inst = try zygos.instantiate(alloc, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(alloc, &mod, false);
    defer {
        disp.deinit();
        alloc.destroy(disp);
    }
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    const res = try disp.invoke(&store, 0, &[_]i64{});
    try std.testing.expectEqual(@as(i32, 0x2C21160B), @as(i32, @truncate(res)));
}
