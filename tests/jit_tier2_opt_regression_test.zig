const std = @import("std");
const zygos = @import("zygos");
const builtin = @import("builtin");
const JitWasmHarness = @import("jit_wasm_harness.zig").JitWasmHarness;

test "JIT regression: live vregs across call preserved on x86_64 and spill safely" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;

    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x04, 0x03, 0x00, 0x00, 0x00, 0x0A, 0x6B,
        0x03, 0x0D, 0x00, 0x20, 0x00, 0x41, 0x11, 0x6C,
        0x41, 0x2A, 0x73, 0x41, 0x03, 0x6A, 0x0B, 0x24,
        0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x20, 0x00,
        0x41, 0x02, 0x6A, 0x20, 0x00, 0x41, 0x03, 0x6A,
        0x20, 0x00, 0x41, 0x04, 0x6A, 0x20, 0x00, 0x41,
        0x05, 0x6A, 0x20, 0x00, 0x10, 0x00, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x0B, 0x36, 0x00, 0x20, 0x00,
        0x41, 0x01, 0x6A, 0x20, 0x00, 0x41, 0x02, 0x6A,
        0x20, 0x00, 0x41, 0x03, 0x6A, 0x20, 0x00, 0x41,
        0x04, 0x6A, 0x20, 0x00, 0x41, 0x05, 0x6A, 0x20,
        0x00, 0x41, 0x06, 0x6A, 0x20, 0x00, 0x41, 0x07,
        0x6A, 0x20, 0x00, 0x41, 0x08, 0x6A, 0x20, 0x00,
        0x10, 0x00, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x0B,
    };

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &wasm_bytes);
    defer h.deinit();

    var i: i32 = 1;
    while (i <= 20) : (i += 1) {
        const helper: i32 = ((i * 17) ^ 42) + 3;
        var args = [_]i64{i};
        const res5 = try h.disp.invoke(&h.store, 1, &args);
        try std.testing.expectEqual(@as(i64, 5 * i + 15 + helper), res5);
        const res8 = try h.disp.invoke(&h.store, 2, &args);
        try std.testing.expectEqual(@as(i64, 8 * i + 36 + helper), res8);
    }
}

test "JIT regression: if-else and block value merges preserve SSA outputs" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;

    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x03, 0x02, 0x00, 0x00, 0x0A, 0x23, 0x02,
        0x0F, 0x00, 0x20, 0x00, 0x04, 0x7F, 0x41, 0x0B,
        0x05, 0x41, 0x16, 0x0B, 0x41, 0x05, 0x6A, 0x0B,
        0x11, 0x00, 0x02, 0x7F, 0x41, 0x07, 0x20, 0x00,
        0x0D, 0x00, 0x1A, 0x41, 0x19, 0x0B, 0x41, 0x02,
        0x6A, 0x0B,
    };

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &wasm_bytes);
    defer h.deinit();

    var iter: usize = 0;
    while (iter < 20) : (iter += 1) {
        const cond: i64 = @intCast(iter & 1);
        var args = [_]i64{cond};
        const expected_if: i64 = if (cond != 0) 16 else 27;
        try std.testing.expectEqual(expected_if, try h.disp.invoke(&h.store, 0, &args));
        const expected_blk: i64 = if (cond != 0) 9 else 27;
        try std.testing.expectEqual(expected_blk, try h.disp.invoke(&h.store, 1, &args));
    }
}

test "JIT regression: imported Zig HostFn with null c_func executes safely across tiers" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;

    const HostHelper = struct {
        fn addWeighted(
            userdata: ?*anyopaque,
            alloc: std.mem.Allocator,
            s: *zygos.Store,
            args: []const zygos.Value,
            results: []zygos.Value,
        ) zygos.errors.WasmError!void {
            _ = userdata;
            _ = alloc;
            _ = s;
            results[0] = .{ .i32 = args[0].i32 * 3 + args[1].i32 };
        }
    };

    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x02, 0x10, 0x01, 0x03, 'e',  'n',  'v',
        0x08, 'h',  'o',  's',  't',  '_',  'a',  'd',
        'd',  0x00, 0x00, 0x03, 0x02, 0x01, 0x00, 0x0A,
        0x0D, 0x01, 0x0B, 0x00, 0x20, 0x00, 0x20, 0x01,
        0x10, 0x00, 0x41, 0x0A, 0x6A, 0x0B,
    };

    var mod = try zygos.parseAndValidate(allocator, &wasm_bytes);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const ft = try zygos.vm.cloneFuncType(allocator, .{
        .params = &.{ .i32, .i32 },
        .results = &.{.i32},
    });
    defer allocator.free(ft.params);
    defer allocator.free(ft.results);

    const host_addr = try zygos.vm.createHostFunction(allocator, &store, ft, HostHelper.addWeighted, null);
    try linker.define("env", "host_add", .{ .func = host_addr });

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    var iter: usize = 0;
    while (iter < 20) : (iter += 1) {
        const a: i64 = @intCast(iter + 1);
        const b: i64 = @intCast(iter + 5);
        var args = [_]i64{ a, b };
        try std.testing.expectEqual(a * 3 + b + 10, try disp.invoke(&store, 1, &args));
    }
}

test "JIT regression: PreparedRuntimeBridge.proveJit direct calls cross Tier-2 cleanly" {
    if (!zygos.zk_bridge.supports_native_jit) return;
    const allocator = std.testing.allocator;

    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x03, 0x02, 0x00, 0x00, 0x07, 0x0A, 0x01,
        0x06, 'c',  'a',  'l',  'l',  'e',  'r',  0x00,
        0x01, 0x0A, 0x16, 0x02, 0x0A, 0x00, 0x20, 0x00,
        0x41, 0x02, 0x6C, 0x41, 0x01, 0x6A, 0x0B, 0x09,
        0x00, 0x20, 0x00, 0x10, 0x00, 0x41, 0x03, 0x6A,
        0x0B,
    };

    var bridge = try zygos.zk_bridge.PreparedRuntimeBridge.init(allocator, &wasm_bytes);
    defer bridge.deinit();

    var iter: usize = 0;
    while (iter < 20) : (iter += 1) {
        const x: i64 = @intCast(iter);
        var res = try bridge.proveJit("caller", &.{x});
        defer res.deinit(allocator);
        try std.testing.expectEqual(x * 2 + 4, res.proof.public_output);
        if (iter == 0 or iter >= 15) {
            try std.testing.expect(try zygos.zk.ZkWasmVerifier.verify(
                allocator,
                &res.proof,
                &bridge.prog.vk,
                &bridge.lookup_data,
                "caller",
                &.{x},
                res.proof.public_output,
            ));
        }
    }
}

test "JIT Throughput: JitInliner direct call vs unoptimized baseline loop" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;

    const inline_bench_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x03, 0x02, 0x00, 0x00, 0x07, 0x07, 0x01,
        0x03, 'r',  'u',  'n',  0x00, 0x01, 0x0A, 0x2B,
        0x02, 0x0A, 0x00, 0x20, 0x00, 0x41, 0x03, 0x6C,
        0x41, 0x07, 0x6A, 0x0B, 0x1E, 0x01, 0x02, 0x7F,
        0x03, 0x40, 0x20, 0x02, 0x20, 0x01, 0x10, 0x00,
        0x6A, 0x21, 0x02, 0x20, 0x01, 0x41, 0x01, 0x6A,
        0x22, 0x01, 0x20, 0x00, 0x48, 0x0D, 0x00, 0x0B,
        0x20, 0x02, 0x0B,
    };

    var mod_base = try zygos.parseAndValidate(allocator, &inline_bench_wasm);
    defer mod_base.deinit();
    var mod_opt = try zygos.parseAndValidate(allocator, &inline_bench_wasm);
    defer mod_opt.deinit();

    var store_base = zygos.Store.init(allocator);
    defer store_base.deinit();
    var linker_base = zygos.Linker.init(allocator);
    defer linker_base.deinit();
    const inst_base = try zygos.instantiate(allocator, &store_base, &mod_base, &linker_base);
    defer inst_base.deinit();
    store_base.active_instance = inst_base;

    const disp_base = try zygos.jit.impl.call_bridge.compileModuleJit(allocator, &mod_base, false);
    disp_base.hotness_profiler.thresholds.baseline = std.math.maxInt(u32);
    disp_base.attachToStore(&store_base);
    defer {
        disp_base.detachFromStore(&store_base);
        if (disp_base.decRef()) {
            disp_base.deinit();
            allocator.destroy(disp_base);
        }
    }

    var store_opt = zygos.Store.init(allocator);
    defer store_opt.deinit();
    var linker_opt = zygos.Linker.init(allocator);
    defer linker_opt.deinit();
    const inst_opt = try zygos.instantiate(allocator, &store_opt, &mod_opt, &linker_opt);
    defer inst_opt.deinit();
    store_opt.active_instance = inst_opt;

    const disp_opt = try zygos.jit.impl.call_bridge.compileModuleJit(allocator, &mod_opt, false);
    disp_opt.attachToStore(&store_opt);
    defer {
        disp_opt.detachFromStore(&store_opt);
        if (disp_opt.decRef()) {
            disp_opt.deinit();
            allocator.destroy(disp_opt);
        }
    }
    try disp_opt.optimizeFunction(&store_opt, 1);
    try std.testing.expectEqual(zygos.jit.impl.JitTier.optimizing, disp_opt.compiled_funcs.items[1].tier);

    const n: i64 = 50_000;
    const expected_sum: i64 = @divExact(n * (n - 1), 2) * 3 + n * 7;
    const rounds: usize = 15;
    _ = try disp_base.invoke(&store_base, 1, &.{100});
    _ = try disp_opt.invoke(&store_opt, 1, &.{100});

    var base_samples: [rounds]u64 = undefined;
    var opt_samples: [rounds]u64 = undefined;
    for (0..rounds) |r| {
        var base_sum: i64 = 0;
        var opt_sum: i64 = 0;
        if ((r & 1) == 0) {
            const t0 = zygos.telemetry.getNsTimestamp();
            base_sum = try disp_base.invoke(&store_base, 1, &.{n});
            base_samples[r] = zygos.telemetry.getNsTimestamp() -| t0;

            const t1 = zygos.telemetry.getNsTimestamp();
            opt_sum = try disp_opt.invoke(&store_opt, 1, &.{n});
            opt_samples[r] = zygos.telemetry.getNsTimestamp() -| t1;
        } else {
            const t1 = zygos.telemetry.getNsTimestamp();
            opt_sum = try disp_opt.invoke(&store_opt, 1, &.{n});
            opt_samples[r] = zygos.telemetry.getNsTimestamp() -| t1;

            const t0 = zygos.telemetry.getNsTimestamp();
            base_sum = try disp_base.invoke(&store_base, 1, &.{n});
            base_samples[r] = zygos.telemetry.getNsTimestamp() -| t0;
        }
        try std.testing.expectEqual(base_sum, opt_sum);
        try std.testing.expectEqual(expected_sum, opt_sum);
    }

    std.sort.insertion(u64, &base_samples, {}, std.sort.asc(u64));
    std.sort.insertion(u64, &opt_samples, {}, std.sort.asc(u64));
    const base_ns = base_samples[rounds / 2];
    const opt_ns = opt_samples[rounds / 2];

    try std.testing.expect(opt_ns < base_ns);
    try std.testing.expect(opt_ns * 10 < base_ns * 9);
    std.debug.print("  [Inliner Throughput] Baseline med: {d} ns/round | Optimizing+Inliner med: {d} ns/round\n", .{ base_ns, opt_ns });
}

test "PGO Dynamic Branch Instrumentation in JIT Tier 1/2" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    // func 0(x: i32) -> i32: if (x > 10) 100 else 200
    const branch_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x0A, 0x13, 0x01, 0x11,
        0x00, 0x20, 0x00, 0x41, 0x0A, 0x4A, 0x04, 0x7F,
        0x41, 0xE4, 0x00, 0x05, 0x41, 0xC8, 0x01, 0x0B,
        0x0B,
    };

    var h: JitWasmHarness = undefined;
    try h.initInPlaceWithPgo(allocator, &branch_wasm);
    defer h.deinit();
    if (h.disp.jit_mem.interpreter_fallback) return;

    // Run 40 true branches and 5 false branches in Baseline Tier 1
    for (0..40) |_| {
        try std.testing.expectEqual(@as(i64, 100), try h.disp.invoke(&h.store, 0, &.{50}));
    }
    for (0..5) |_| {
        try std.testing.expectEqual(@as(i64, 200), try h.disp.invoke(&h.store, 0, &.{3}));
    }

    try std.testing.expect(h.disp.pgo_profiler.counters.count() > 0);
    var branch_w: ?@TypeOf(h.disp.pgo_profiler.getPgoBranchWeights(0, 0)) = null;
    var block_it = h.disp.pgo_profiler.counters.iterator();
    while (block_it.next()) |entry| {
        if (entry.key_ptr.func_idx == 0) {
            branch_w = h.disp.pgo_profiler.getPgoBranchWeights(0, entry.key_ptr.block_id);
            break;
        }
    }
    try std.testing.expect(branch_w != null);
    try std.testing.expectEqual(@as(u32, 40), branch_w.?.true_weight);
    try std.testing.expectEqual(@as(u32, 5), branch_w.?.false_weight);

    // Promote to Tier 2 Optimizing using collected PGO data and execute again
    try h.disp.optimizeFunction(&h.store, 0);
    try std.testing.expectEqual(@as(i64, 100), try h.disp.invoke(&h.store, 0, &.{25}));
    try std.testing.expectEqual(@as(i64, 200), try h.disp.invoke(&h.store, 0, &.{1}));

    // Verify PC-keyed PGO counters also populated for Tier 3 consumption
    try std.testing.expect(h.disp.pgo_profiler.pc_counters.count() > 0);
    var pc_it = h.disp.pgo_profiler.pc_counters.iterator();
    var pc_w: ?@TypeOf(h.disp.pgo_profiler.getPgoBranchWeightsAtPc(0, 0)) = null;
    while (pc_it.next()) |entry| {
        if (entry.key_ptr.func_idx == 0) {
            pc_w = h.disp.pgo_profiler.getPgoBranchWeightsAtPc(0, entry.key_ptr.wasm_pc);
            break;
        }
    }
    try std.testing.expect(pc_w != null);
    try std.testing.expectEqual(@as(u32, 41), pc_w.?.true_weight);
    try std.testing.expectEqual(@as(u32, 6), pc_w.?.false_weight);

    // Feed real PGO stats to Tier 3 engine and verify non-default branch weights
    var engine = zygos.aot.LlvmTier3Engine.init(allocator, .{});
    defer engine.deinit();
    var pc_it2 = h.disp.pgo_profiler.pc_counters.iterator();
    while (pc_it2.next()) |entry| {
        const w = h.disp.pgo_profiler.getPgoBranchWeightsAtPc(entry.key_ptr.func_idx, entry.key_ptr.wasm_pc);
        engine.pgo_stats.syncBranchCounts(entry.key_ptr.wasm_pc, w.true_weight, w.false_weight);
        const tier3_w = engine.pgo_stats.getBranchWeights(entry.key_ptr.wasm_pc);
        try std.testing.expectEqual(w.true_weight, tier3_w.taken);
        try std.testing.expectEqual(w.false_weight, tier3_w.not_taken);
        break;
    }
}

test "Tier 2 FMA3 Super-Optimization Lowering and Native Execution" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    // Codegen assertion: Tier 2 block layout triggers FMA3 fusion to .f32_fma_helper / .f64_fma_helper
    var cfg = zygos.jit.impl.ControlFlowGraph.init(allocator);
    defer cfg.deinit();
    const bb_id = try cfg.newBlock();
    const bb = cfg.getBlock(bb_id);
    try bb.addInstr(.{ .op = .f32_mul, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 1 } });
    try bb.addInstr(.{ .op = .f32_add, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 3 }, .src2 = .{ .vreg = 2 } });
    try bb.addInstr(.{ .op = .f64_mul, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 1 } });
    try bb.addInstr(.{ .op = .f64_add, .dst = .{ .vreg = 6 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .vreg = 5 } });
    try bb.addInstr(.{ .op = .ret, .src1 = .{ .vreg = 6 } });
    try cfg.block_layout_order.append(0);

    const reg_map = [_]u8{ 0, 1, 2, 3, 4, 5, 6 };
    var mach = try zygos.jit.impl.selectInstructionsX64(allocator, &cfg, &reg_map, 0, 0, 0, 0);
    defer mach.deinit();

    var saw_f32_fma = false;
    var saw_f64_fma = false;
    for (mach.items) |mi| {
        if (mi.kind == .f32_fma_helper) saw_f32_fma = true;
        if (mi.kind == .f64_fma_helper) saw_f64_fma = true;
    }
    try std.testing.expect(saw_f32_fma);
    try std.testing.expect(saw_f64_fma);

    // E2E Wasm execution in Tier 2: func 0(a: f64, b: f64, c: f64) -> f64: a * b + c
    const fma64_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x08, 0x01, 0x60, 0x03, 0x7C, 0x7C, 0x7C,
        0x01, 0x7C, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x0C,
        0x01, 0x0A, 0x00, 0x20, 0x00, 0x20, 0x01, 0xA2,
        0x20, 0x02, 0xA0, 0x0B,
    };

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &fma64_wasm);
    defer h.deinit();
    if (h.disp.jit_mem.interpreter_fallback) return;

    try h.disp.optimizeFunction(&h.store, 0);
    try std.testing.expectEqual(zygos.jit.impl.JitTier.optimizing, h.disp.compiled_funcs.items[0].tier);

    const a_bits: i64 = @bitCast(@as(f64, 2.5));
    const b_bits: i64 = @bitCast(@as(f64, 4.0));
    const c_bits: i64 = @bitCast(@as(f64, 3.25));
    const res_bits = try h.disp.invoke(&h.store, 0, &.{ a_bits, b_bits, c_bits });
    const res_f64: f64 = @bitCast(res_bits);
    try std.testing.expectApproxEqAbs(@as(f64, 13.25), res_f64, 1e-12);
}

test "JIT Spraying Mitigation: ASLR RX offset randomization, INT3 sled, and blinded execution" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x0C, 0x01,
        0x0A, 0x00, 0x20, 0x00, 0x41, 0x03, 0x6C, 0x20,
        0x01, 0x6A, 0x0B,
    };

    var mod = try zygos.parseAndValidate(allocator, &wasm_bytes);
    defer mod.deinit();

    var store1 = zygos.Store.init(allocator);
    defer store1.deinit();
    var linker1 = zygos.Linker.init(allocator);
    defer linker1.deinit();
    const inst1 = try zygos.instantiate(allocator, &store1, &mod, &linker1);
    defer inst1.deinit();
    store1.active_instance = inst1;

    const disp1 = try zygos.jit.impl.compileModuleJitExt(allocator, &mod, false, false);
    defer {
        disp1.detachFromStore(&store1);
        disp1.deinit();
        allocator.destroy(disp1);
    }
    disp1.attachToStore(&store1);

    var store2 = zygos.Store.init(allocator);
    defer store2.deinit();
    var linker2 = zygos.Linker.init(allocator);
    defer linker2.deinit();
    const inst2 = try zygos.instantiate(allocator, &store2, &mod, &linker2);
    defer inst2.deinit();
    store2.active_instance = inst2;

    const disp2 = try zygos.jit.impl.compileModuleJitExt(allocator, &mod, false, false);
    defer {
        disp2.detachFromStore(&store2);
        disp2.deinit();
        allocator.destroy(disp2);
    }
    disp2.attachToStore(&store2);

    if (disp1.jit_mem.interpreter_fallback or disp2.jit_mem.interpreter_fallback) return;

    const off1 = disp1.compiled_funcs.items[0].code_offset;
    const off2 = disp2.compiled_funcs.items[0].code_offset;
    try std.testing.expect(off1 > 4);
    try std.testing.expect(off2 > 4);
    try std.testing.expect(off1 != off2);

    const sled1 = disp1.jit_mem.ptr[0 .. off1 - 4];
    try std.testing.expect(sled1.len >= 8);
    for (sled1) |b| try std.testing.expectEqual(@as(u8, 0xCC), b);

    const code1 = disp1.jit_mem.ptr[off1 .. off1 + disp1.compiled_funcs.items[0].code_size];
    var saw_mov_eax = false;
    var saw_xor_eax = false;
    for (code1) |b| {
        if (b == 0xB8) saw_mov_eax = true;
        if (b == 0x35) saw_xor_eax = true;
    }
    try std.testing.expect(saw_mov_eax);
    try std.testing.expect(saw_xor_eax);

    try std.testing.expectEqual(@as(i64, 26), try disp1.invoke(&store1, 0, &.{ 7, 5 }));
    try std.testing.expectEqual(@as(i64, 26), try disp2.invoke(&store2, 0, &.{ 7, 5 }));
}

test "JIT Native Card Table Write Barrier: emits shr/mov and marks CARD_DIRTY on struct.set and array.set" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    // 1. Verify native inline write barrier machine code for x86_64 and ARM64
    var x64_enc = zygos.jit.impl.X64Encoder.init(allocator);
    defer x64_enc.deinit();
    try x64_enc.encode(.{ .kind = .gc_struct_set_helper, .rn = 0, .rm = 1, .imm = 0 });
    try x64_enc.encode(.{ .kind = .gc_array_set_helper, .rd = 2, .rn = 0, .rm = 1, .jump_target = 0 });
    const x64_bytes = x64_enc.getCode();
    const shr_rax_9 = [_]u8{ 0x48, 0xC1, 0xE8, 0x09 };
    const mov_card_dirty = [_]u8{ 0x41, 0xC6, 0x04, 0x02, 0x01 };
    const first_shr = std.mem.indexOf(u8, x64_bytes, &shr_rax_9) orelse return error.MissingWriteBarrierShr;
    const first_mov = std.mem.indexOf(u8, x64_bytes[first_shr..], &mov_card_dirty) orelse return error.MissingWriteBarrierMov;
    try std.testing.expect(first_mov > 0);
    try std.testing.expect(std.mem.indexOf(u8, x64_bytes[first_shr + first_mov + 1 ..], &shr_rax_9) != null);
    try std.testing.expect(std.mem.indexOf(u8, x64_bytes[first_shr + first_mov + 1 ..], &mov_card_dirty) != null);

    var arm_enc = zygos.jit.impl.Arm64Encoder.init(allocator);
    defer arm_enc.deinit();
    try arm_enc.encode(.{ .kind = .gc_struct_set_helper, .rn = 1, .rm = 2, .imm = 0, .mem_offset = -16 });
    const arm_bytes = arm_enc.code.items;
    var saw_lsr9 = false;
    var saw_strb = false;
    var wi: usize = 0;
    while (wi + 4 <= arm_bytes.len) : (wi += 4) {
        const w = std.mem.readInt(u32, arm_bytes[wi..][0..4], .little);
        if (w == 0xD349FC00) saw_lsr9 = true;
        if (w == 0x38206A2E) saw_strb = true;
    }
    try std.testing.expect(saw_lsr9);
    try std.testing.expect(saw_strb);

    // 2. Real WasmGC JIT execution updating struct and array fields and marking CardTable
    const gc_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0C, 0x03, 0x5F, 0x01, 0x7F, 0x01, 0x5E,
        0x7F, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03, 0x02,
        0x01, 0x02, 0x0A, 0x3E, 0x01, 0x3C, 0x02, 0x01,
        0x6B, 0x01, 0x6A, 0x41, 0x2A, 0xFB, 0x00, 0x00,
        0x22, 0x00, 0x41, 0x07, 0xFB, 0x05, 0x00, 0x00,
        0x20, 0x00, 0xFB, 0x02, 0x00, 0x00, 0x41, 0x0A,
        0x41, 0x04, 0xFB, 0x06, 0x01, 0x22, 0x01, 0x41,
        0x02, 0x41, 0x23, 0xFB, 0x0E, 0x01, 0x20, 0x01,
        0x41, 0x02, 0xFB, 0x0B, 0x01, 0x6A, 0x20, 0x01,
        0xFB, 0x0F, 0x6A, 0x20, 0x00, 0xFB, 0x14, 0x00,
        0x6A, 0x0B,
    };

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &gc_wasm);
    defer h.deinit();
    if (h.disp.jit_mem.interpreter_fallback) return;

    try h.store.gc_heap.tlab.refillTlab(64 * 1024);
    const blk_mem = h.store.gc_heap.tlab.allocated_blocks.items[0].memory;
    const ct_base = @intFromPtr(blk_mem.ptr) & ~@as(usize, 511);
    h.store.gc_heap.card_table = try zygos.gc.card_table.CardTable.init(allocator, ct_base, blk_mem.len + 512);

    const res = try h.disp.invoke(&h.store, 0, &.{});
    try std.testing.expectEqual(@as(i64, 47), res);

    const ct = &h.store.gc_heap.card_table.?;
    const s_item_addr = @intFromPtr(h.store.gc_heap.segments[0].?[1].?);
    const a_item_addr = @intFromPtr(h.store.gc_heap.segments[0].?[2].?);
    try std.testing.expect(ct.isCardDirty(s_item_addr));
    try std.testing.expect(ct.isCardDirty(a_item_addr));
}
