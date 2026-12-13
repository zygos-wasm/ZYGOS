const std = @import("std");
const zygos = @import("zygos");

test "Lazy JIT Compilation On-Demand Verification" {
    if (@import("builtin").cpu.arch.isWasm() or @import("builtin").os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    const add_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
        0x03, 'a',  'd',  'd',  0x00, 0x00, 0x0A, 0x09,
        0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6A,
        0x0B,
    };

    var dec = zygos.decoder.Decoder.init(&add_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var lazy_jit = zygos.jit.LazyJitCompiler.init(allocator);
    defer lazy_jit.deinit();

    var disp_table: [1]?*const anyopaque = @splat(null);
    try std.testing.expectEqual(@as(?*const anyopaque, null), disp_table[0]);

    const compiled_ptr = try lazy_jit.compileOnDemand(&mod, 0, &disp_table);
    try std.testing.expect(disp_table[0] != null);
    try std.testing.expectEqual(compiled_ptr, disp_table[0].?);
}

test "Real Tier 1 -> Tier 2 JIT Promotion and Native Execution" {
    if (@import("builtin").cpu.arch.isWasm() or @import("builtin").os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    const add_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
        0x03, 'a',  'd',  'd',  0x00, 0x00, 0x0A, 0x09,
        0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6A,
        0x0B,
    };

    var dec = zygos.decoder.Decoder.init(&add_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    try disp.optimizeFunction(&store, 0);
    disp.lock();
    const compiled_tier = disp.compiled_funcs.items[0].tier;
    const compiled_opt_ptr = disp.compiled_funcs.items[0].opt_ptr;
    disp.unlock();
    try std.testing.expectEqual(zygos.jit.impl.JitTier.optimizing, compiled_tier);
    try std.testing.expect(compiled_opt_ptr != null);

    const args = [_]zygos.Value{ .{ .i32 = 19 }, .{ .i32 = 23 } };
    const res = try inst.invokeFunctionName(allocator, &store, "add", &args);
    defer allocator.free(res);
    try std.testing.expectEqual(@as(i32, 42), res[0].i32);
}

test "Autonomous Multi-Tier Profiler Threshold Escalation" {
    const allocator = std.testing.allocator;

    var profiler = zygos.jit.HotnessProfiler.initWithThresholds(allocator, .{
        .baseline = 5,
        .optimizing = 15,
        .tier3 = 30,
    });
    defer profiler.deinit();

    const func_key: usize = 0x100;

    // Increments 1 to 4: no tier threshold hit
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        const tier = try profiler.incrementAndCheckTier(func_key);
        try std.testing.expectEqual(@as(?u32, null), tier);
    }

    // Increment 5: hits baseline tier (1)
    const tier1 = try profiler.incrementAndCheckTier(func_key);
    try std.testing.expectEqual(@as(?u32, 1), tier1);

    // Increments 6 to 14
    while (i < 13) : (i += 1) {
        const tier = try profiler.incrementAndCheckTier(func_key);
        try std.testing.expectEqual(@as(?u32, null), tier);
    }

    // Increment 15: hits optimizing tier (2)
    const tier2 = try profiler.incrementAndCheckTier(func_key);
    try std.testing.expectEqual(@as(?u32, 2), tier2);

    // Increments 16 to 29
    while (i < 27) : (i += 1) {
        const tier = try profiler.incrementAndCheckTier(func_key);
        try std.testing.expectEqual(@as(?u32, null), tier);
    }

    // Increment 30: hits tier3 (3)
    const tier3 = try profiler.incrementAndCheckTier(func_key);
    try std.testing.expectEqual(@as(?u32, 3), tier3);
}

test "Background JIT Compiler Pool Multi-Threaded Dispatcher Integration" {
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    const dummy_mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
    var disp = zygos.jit.JitDispatcher.init(allocator, dummy_mem);
    defer disp.deinit();

    // Attach to store and initialize background compiler pool
    disp.attachToStore(&store);
    try disp.initBgCompiler(2);

    const metrics = disp.getBgCompilerMetrics();
    try std.testing.expect(metrics != null);
    try std.testing.expect(metrics.?.active_workers > 0);
}

test "On-Stack Replacement (OSR) Attachment and Trampoline Wire" {
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    const dummy_mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
    var disp = zygos.jit.JitDispatcher.init(allocator, dummy_mem);
    defer disp.deinit();

    disp.attachToStore(&store);

    // Store should have osr_callback and jit_dispatcher wired
    try std.testing.expect(store.osr_callback != null);
    try std.testing.expect(store.jit_dispatcher != null);
}

test "Zero-Pause Multi-Tier Execution & Atomic Promotion (Interp -> Tier 1 -> Tier 2 -> Tier 3)" {
    const builtin = @import("builtin");
    if (comptime builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    const mix_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03,
        'm',  'i',  'x',  0x00, 0x00, 0x0A, 0x0C, 0x01,
        0x0A, 0x00, 0x20, 0x00, 0x41, 0x07, 0x6C, 0x41,
        0x0D, 0x6A, 0x0B,
    };

    var dec = zygos.decoder.Decoder.init(&mix_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    // Tier 0: Interpreter verification
    const interp_args = [_]zygos.Value{.{ .i32 = 11 }};
    const interp_res = try inst.invokeFunctionName(allocator, &store, "mix", &interp_args);
    defer allocator.free(interp_res);
    try std.testing.expectEqual(@as(i32, 90), interp_res[0].i32);

    // Tier 1: Baseline JIT
    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.enable_perf_map = true;
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    const baseline_ptr = disp.jit_code_ptrs[0].load(.acquire);
    try std.testing.expect(baseline_ptr != 0);
    try std.testing.expectEqual(zygos.jit.impl.JitTier.baseline, disp.compiled_funcs.items[0].tier);

    // Trigger Tier 1 -> Tier 2 async promotion via BgCompiler without freezing execution
    var iter: i64 = 0;
    while (iter < 25) : (iter += 1) {
        const expected = iter * 7 + 13;
        const got = try disp.invoke(&store, 0, &.{iter});
        try std.testing.expectEqual(expected, got);
    }
    disp.waitUntilNoActiveCompilations();

    // Verify BgCompiler pool was autonomously activated and executed Tier 1 -> Tier 2 asynchronously
    try std.testing.expect(disp.bg_pool != null);
    const bg_snap = disp.getBgCompilerMetrics().?;
    try std.testing.expect(bg_snap.jobs_enqueued >= 1);
    try std.testing.expect(bg_snap.jobs_completed >= 1);

    const tier2_ptr = disp.jit_code_ptrs[0].load(.acquire);
    disp.lockShared();
    const tier_after_t2 = disp.compiled_funcs.items[0].tier;
    disp.unlockShared();
    try std.testing.expectEqual(zygos.jit.impl.JitTier.optimizing, tier_after_t2);
    try std.testing.expect(tier2_ptr != baseline_ptr);
    try std.testing.expectEqual(@as(i64, 83), try disp.invoke(&store, 0, &.{10}));

    // Verify PerfMapGenerator recorded symbols when enable_perf_map = true
    try std.testing.expect(disp.perf_map != null);
    const pmap = try disp.perf_map.?.copyInMemoryMap(allocator);
    defer allocator.free(pmap);
    try std.testing.expect(std.mem.indexOf(u8, pmap, "wasm_fn_0_optimizing") != null);

    // Tier 2 -> Tier 3 under -Dllvm=true, or honest LlvmBackendUnavailable otherwise
    if (comptime zygos.llvm_aot.has_llvm) {
        var t3_iter: i64 = 0;
        while (t3_iter < 25) : (t3_iter += 1) {
            const expected = t3_iter * 7 + 13;
            const got = try disp.invoke(&store, 0, &.{t3_iter});
            try std.testing.expectEqual(expected, got);
        }
        disp.waitUntilNoActiveCompilations();

        disp.lockShared();
        const tier_after_t3 = disp.compiled_funcs.items[0].tier;
        disp.unlockShared();
        const tier3_ptr = disp.jit_code_ptrs[0].load(.acquire);
        try std.testing.expectEqual(zygos.jit.impl.JitTier.tier3, tier_after_t3);
        try std.testing.expect(tier3_ptr != tier2_ptr);
        try std.testing.expectEqual(@as(i64, 153), try disp.invoke(&store, 0, &.{20}));
    } else {
        try std.testing.expectError(error.LlvmBackendUnavailable, disp.optimizeFunctionLlvm(&store, 0));
    }
}

test "Lazy JIT: per-function trampoline stubs compile on demand and tail-jump" {
    const builtin = @import("builtin");
    if (comptime builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    const two_fn_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x03, 0x02, 0x00, 0x00, 0x07, 0x12, 0x02,
        0x05, 'a',  'd',  'd',  '1',  '0',  0x00, 0x00,
        0x06, 'c',  'a',  'l',  'l',  'e',  'r',  0x00,
        0x01, 0x0A, 0x13, 0x02, 0x07, 0x00, 0x20, 0x00,
        0x41, 0x0A, 0x6A, 0x0B, 0x09, 0x00, 0x20, 0x00,
        0x10, 0x00, 0x41, 0x02, 0x6C, 0x0B,
    };

    var dec = zygos.decoder.Decoder.init(&two_fn_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.impl.call_bridge.compileModuleJitLazy(allocator, &mod, false);
    defer {
        disp.deinit();
        allocator.destroy(disp);
    }

    try std.testing.expect(disp.compiled_funcs.items[0].is_lazy);
    try std.testing.expect(disp.compiled_funcs.items[1].is_lazy);
    const stub0_addr = disp.jit_code_ptrs[0].load(.acquire);
    const stub1_addr = disp.jit_code_ptrs[1].load(.acquire);
    try std.testing.expect(stub0_addr != 0);
    try std.testing.expect(stub1_addr != 0);

    // Invoke caller (func 1) without pre-compiling either func 1 or callee func 0.
    const args1 = [_]i64{7};
    const r1 = try disp.invoke(&store, 1, &args1);
    try std.testing.expectEqual(@as(i64, 34), r1);

    // Both trampoline stubs must have compiled on demand and atomically published native code.
    try std.testing.expect(!disp.compiled_funcs.items[0].is_lazy);
    try std.testing.expect(!disp.compiled_funcs.items[1].is_lazy);
    try std.testing.expect(disp.jit_code_ptrs[0].load(.acquire) != stub0_addr);
    try std.testing.expect(disp.jit_code_ptrs[1].load(.acquire) != stub1_addr);

    // Fast-path re-invocation through patched pointers.
    const args2 = [_]i64{15};
    const r2 = try disp.invoke(&store, 1, &args2);
    try std.testing.expectEqual(@as(i64, 50), r2);
}

test "OSR loop execution via JitDispatcher.handleOsr transfers active frame to native code" {
    const builtin = @import("builtin");
    if (comptime builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    const loop_sum_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03,
        's',  'u',  'm',  0x00, 0x00, 0x0A, 0x26, 0x01,
        0x24, 0x01, 0x02, 0x7F, 0x41, 0x01, 0x21, 0x01,
        0x41, 0x00, 0x21, 0x02, 0x03, 0x40, 0x20, 0x02,
        0x20, 0x01, 0x6A, 0x21, 0x02, 0x20, 0x01, 0x41,
        0x01, 0x6A, 0x22, 0x01, 0x20, 0x00, 0x4D, 0x0D,
        0x00, 0x0B, 0x20, 0x02, 0x0B,
    };

    var dec = zygos.decoder.Decoder.init(&loop_sum_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer {
        disp.detachFromStore(&store);
        disp.deinit();
        allocator.destroy(disp);
    }

    try std.testing.expect(disp.osr_entries.count() >= 1);

    var out: [1]zygos.Value = undefined;
    try inst.invokeFunctionIdx(0, &.{.{ .i32 = 120 }}, &out);
    try std.testing.expectEqual(@as(i32, 7260), out[0].i32);
}

test "JIT -> Tier 3 ABI bridge adapts JitContext to aot.VmContext and executes native code" {
    const builtin = @import("builtin");
    if (comptime builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    const aot_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0D, 0x02, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x60, 0x02, 0x7C, 0x7C, 0x01, 0x7C, 0x03,
        0x03, 0x02, 0x00, 0x01, 0x0A, 0x14, 0x02, 0x0A,
        0x00, 0x20, 0x00, 0x41, 0x03, 0x6C, 0x20, 0x01,
        0x6A, 0x0B, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01,
        0xA0, 0x0B,
    };

    var dec = zygos.decoder.Decoder.init(&aot_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var compiler = zygos.aot.AotCompiler.init(allocator);
    var aot_inst = try compiler.compile(&mod);
    defer aot_inst.deinit();

    var jit_ctx = zygos.jit.impl.JitContext{ .store = &store };
    const osr_m = zygos.jit.impl.osr_mod;

    const params_i32 = [_]zygos.types.ValType{ .i32, .i32 };
    const meta0 = osr_m.Tier3BridgeMeta{
        .allocator = allocator,
        .tier3_fn_ptr = aot_inst.memory.ptr + aot_inst.function_offsets[0],
        .param_types = &params_i32,
        .result_type = .i32,
        .module = &mod,
        .globals_scratch = &.{},
    };
    const stub0 = try osr_m.emitTier3AbiBridgeStub(allocator, null, &meta0);
    defer if (stub0.mem) |m| {
        var mut_m = m;
        mut_m.deinit();
    };

    const fn0 = @as(*const fn (*zygos.jit.impl.JitContext, i64, i64) callconv(.c) i64, @ptrCast(@alignCast(stub0.ptr)));
    try std.testing.expectEqual(@as(i64, 19), fn0(&jit_ctx, 5, 4));

    const params_f64 = [_]zygos.types.ValType{ .f64, .f64 };
    const meta1 = osr_m.Tier3BridgeMeta{
        .allocator = allocator,
        .tier3_fn_ptr = aot_inst.memory.ptr + aot_inst.function_offsets[1],
        .param_types = &params_f64,
        .result_type = .f64,
        .module = &mod,
        .globals_scratch = &.{},
    };
    const stub1 = try osr_m.emitTier3AbiBridgeStub(allocator, null, &meta1);
    defer if (stub1.mem) |m| {
        var mut_m = m;
        mut_m.deinit();
    };

    const fn1 = @as(*const fn (*zygos.jit.impl.JitContext, i64, i64) callconv(.c) i64, @ptrCast(@alignCast(stub1.ptr)));
    const raw_res = fn1(&jit_ctx, @bitCast(@as(f64, 2.5)), @bitCast(@as(f64, 3.5)));
    try std.testing.expectEqual(@as(f64, 6.0), @as(f64, @bitCast(raw_res)));
}

test "JitSlabAllocator and JitCodeCacheGc respect active stackmaps without leaking RX pages" {
    const builtin = @import("builtin");
    if (comptime builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    const two_fn_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x03, 0x02, 0x00, 0x00, 0x0A, 0x11, 0x02,
        0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B,
        0x07, 0x00, 0x20, 0x00, 0x41, 0x02, 0x6A, 0x0B,
    };

    var dec = zygos.decoder.Decoder.init(&two_fn_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    const disp = try zygos.jit.impl.call_bridge.compileModuleJitLazy(allocator, &mod, false);
    defer {
        disp.deinit();
        allocator.destroy(disp);
    }

    try std.testing.expectEqual(@as(i64, 11), try disp.invoke(&store, 0, &.{10}));
    try std.testing.expectEqual(@as(i64, 12), try disp.invoke(&store, 1, &.{10}));

    // Pin func 0 via an active deopt stackmap PC; func 1 is unpinned.
    var sm0 = zygos.jit.impl.StackMap.init(allocator);
    sm0.has_osr_frame = true;
    try disp.deopt_metadata.put(.{ .func_idx = 0, .pc = 777 }, .{ .pc = 777, .stack_map = sm0 });

    var code_gc = zygos.jit.impl.JitCodeCacheGc.init(1024);
    const freed_partial = code_gc.collectGarbageWithStackMaps(disp, &.{}, &.{777});
    _ = freed_partial;

    try std.testing.expect(disp.jit_code_ptrs[0].load(.acquire) != 0);
    try std.testing.expectEqual(@as(usize, 0), disp.jit_code_ptrs[1].load(.acquire));

    const freed_rest = code_gc.collectGarbage(disp, &.{});
    try std.testing.expect(freed_rest > 0);
    try std.testing.expectEqual(@as(usize, 0), disp.jit_code_ptrs[0].load(.acquire));
}

test "Dispatcher automatic JitCodeCacheGc pressure & CompilationCache/BinaryImageLoader integration" {
    const builtin = @import("builtin");
    if (comptime builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    const mod_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x0A, 0x09, 0x01, 0x07,
        0x00, 0x20, 0x00, 0x41, 0x05, 0x6A, 0x0B,
    };
    var dec = zygos.decoder.Decoder.init(&mod_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    const img_path = "zygos_bg_test_img.zygos_mod";
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, img_path) catch {};
    try zygos.aot.binary_image.BinaryImageLoader.saveBinaryImage(allocator, &mod, img_path);

    const cache_dir = ".zygos_bg_disp_cache";
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, cache_dir) catch {};
    var cache = try zygos.aot.CompilationCache.init(allocator, cache_dir);
    defer cache.deinit();
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(0x33));

    var loaded_jit = try zygos.jit.impl.call_bridge.compileModuleJitFromBinaryImage(
        allocator,
        img_path,
        false,
        false,
        &cache,
        .{ .secret = kp.secret_key.toBytes(), .public = kp.public_key.toBytes() },
    );
    defer loaded_jit.deinit(allocator);

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &loaded_jit.mapped_image.mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    loaded_jit.dispatcher.attachToStore(&store);
    defer loaded_jit.dispatcher.detachFromStore(&store);

    // First call warms disk CompilationCache; subsequent lookup hits mmap cache
    const first_hit = try loaded_jit.dispatcher.lookupOrWarmCompilationCache(&store, loaded_jit.mapped_image.mapped_file.slice());
    try std.testing.expect(!first_hit);
    try std.testing.expectEqual(@as(i64, 47), try loaded_jit.dispatcher.invoke(&store, 0, &.{42}));

    const second_hit = try loaded_jit.dispatcher.lookupOrWarmCompilationCache(&store, loaded_jit.mapped_image.mapped_file.slice());
    try std.testing.expect(second_hit);

    // Trigger automatic CodeCache GC under RX budget pressure
    loaded_jit.dispatcher.code_gc.max_cache_size = 64;
    loaded_jit.dispatcher.obsolete_gc_threshold = 1;
    try std.testing.expect(loaded_jit.dispatcher.needsCodeGc());
    try std.testing.expectEqual(@as(i64, 15), try loaded_jit.dispatcher.invoke(&store, 0, &.{10}));
}

test "Autonomous Tiering: Interpreter -> Baseline -> Optimizing promotion on loopless function" {
    const builtin = @import("builtin");
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    // func 0(a: i32, b: i32) -> i32: a * 3 + b (no loops)
    const mul_add_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x0C, 0x01,
        0x0A, 0x00, 0x20, 0x00, 0x41, 0x03, 0x6C, 0x20,
        0x01, 0x6A, 0x0B,
    };

    var dec = zygos.decoder.Decoder.init(&mul_add_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 64);
    jit_mem.protectAndFlush() catch |err| {
        if (err == error.PermissionDenied or err == error.AccessDenied) {
            jit_mem.deinit();
            return;
        }
        return err;
    };
    if (jit_mem.interpreter_fallback) {
        jit_mem.deinit();
        return;
    }

    var disp = zygos.jit.JitDispatcher.init(allocator, jit_mem);
    defer disp.deinit();
    disp.module = &mod;
    disp.interp_baseline_threshold = 4;
    disp.hotness_profiler.thresholds.baseline = 5;
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    // GDB breakpoint must inhibit JIT promotion while active
    const gdb = try zygos.gdb.GdbState.init(allocator);
    defer gdb.deinit();
    store.gdb_state = gdb;
    const func_addr = inst.func_addrs[0];
    try gdb.addBreakpoint((@as(u64, func_addr) << 32) | 0);
    for (0..6) |_| {
        try std.testing.expectEqual(@as(i64, 17), try disp.invoke(&store, 0, &.{ 5, 2 }));
    }
    try std.testing.expectEqual(@as(usize, 0), disp.compiled_funcs.items.len);
    gdb.removeBreakpoint((@as(u64, func_addr) << 32) | 0);
    store.gdb_state = null;

    // Cross interp_baseline_threshold (4 calls): auto-promote to .baseline
    for (0..3) |_| {
        try std.testing.expectEqual(@as(i64, 17), try disp.invoke(&store, 0, &.{ 5, 2 }));
        try std.testing.expectEqual(@as(usize, 0), disp.compiled_funcs.items.len);
    }
    try std.testing.expectEqual(@as(i64, 17), try disp.invoke(&store, 0, &.{ 5, 2 }));
    try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);
    try std.testing.expectEqual(zygos.jit.impl.JitTier.baseline, disp.compiled_funcs.items[0].tier);
    try std.testing.expect(disp.jit_code_ptrs[0].load(.acquire) != 0);

    // Subsequent calls execute Baseline JIT and escalate cleanly through Optimizing -> Tier 3
    for (0..12) |i| {
        const a: i64 = @intCast(i + 1);
        try std.testing.expectEqual(a * 3 + 7, try disp.invoke(&store, 0, &.{ a, 7 }));
        disp.waitUntilNoActiveCompilations();
    }
    const escalated_tier = disp.compiled_funcs.items[0].tier;
    if (zygos.llvm_aot.has_llvm) {
        try std.testing.expect(escalated_tier == .optimizing or escalated_tier == .tier3);
    } else {
        try std.testing.expectEqual(zygos.jit.impl.JitTier.optimizing, escalated_tier);
    }
    try std.testing.expectEqual(@as(i64, 37), try disp.invoke(&store, 0, &.{ 10, 7 }));
}

test "Pause-Free Tier Transition: Concurrent execution during live tier upgrade" {
    const builtin = @import("builtin");
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding or comptime builtin.single_threaded) return;
    const allocator = std.testing.allocator;

    // func 0(a: i32, b: i32) -> i32: a * 7 + b
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x0C, 0x01,
        0x0A, 0x00, 0x20, 0x00, 0x41, 0x07, 0x6C, 0x20,
        0x01, 0x6A, 0x0B,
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
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    defer {
        disp.deinit();
        allocator.destroy(disp);
    }
    if (disp.jit_mem.interpreter_fallback) return;
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    const old_ptr = disp.jit_code_ptrs[0].load(.acquire);
    try std.testing.expect(old_ptr != 0);

    const WorkerCtx = struct {
        disp: *zygos.jit.JitDispatcher,
        store: *zygos.vm.Store,
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        calls: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
        max_call_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
        mismatch: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

        fn run(ctx: *@This()) void {
            var iter: i64 = 1;
            while (!ctx.stop.load(.acquire)) : (iter += 1) {
                const a: i64 = @mod(iter, 97);
                const b: i64 = @mod(iter, 31);
                const t0 = zygos.telemetry.getNsTimestamp();
                const res = ctx.disp.invoke(ctx.store, 0, &.{ a, b }) catch {
                    _ = ctx.mismatch.fetchAdd(1, .monotonic);
                    continue;
                };
                const elapsed = zygos.telemetry.getNsTimestamp() -| t0;
                if (res != a * 7 + b) {
                    _ = ctx.mismatch.fetchAdd(1, .monotonic);
                }
                var prev_max = ctx.max_call_ns.load(.monotonic);
                while (elapsed > prev_max) {
                    if (ctx.max_call_ns.cmpxchgWeak(prev_max, elapsed, .monotonic, .monotonic)) |cur| {
                        prev_max = cur;
                    } else break;
                }
                _ = ctx.calls.fetchAdd(1, .monotonic);
            }
        }
    };

    var ctx = WorkerCtx{ .disp = disp, .store = &store };
    const t1 = try std.Thread.spawn(.{}, WorkerCtx.run, .{&ctx});
    var thread_joined = false;
    defer if (!thread_joined) {
        ctx.stop.store(true, .release);
        t1.join();
    };
    while (ctx.calls.load(.acquire) < 50) {
        std.atomic.spinLoopHint();
    }

    try std.testing.expect(!store.safepoint_mgr.safepoint_requested.load(.acquire));
    try disp.optimizeFunction(&store, 0);
    // Pause-free upgrade never requests a blocking stop-the-world safepoint epoch
    try std.testing.expect(!store.safepoint_mgr.safepoint_requested.load(.acquire));

    const calls_at_swap = ctx.calls.load(.acquire);
    while (ctx.calls.load(.acquire) < calls_at_swap + 50) {
        std.atomic.spinLoopHint();
    }
    ctx.stop.store(true, .release);
    t1.join();
    thread_joined = true;

    try std.testing.expectEqual(@as(u64, 0), ctx.mismatch.load(.acquire));
    try std.testing.expect(ctx.calls.load(.acquire) >= 100);
    const new_ptr = disp.jit_code_ptrs[0].load(.acquire);
    try std.testing.expect(new_ptr != 0 and new_ptr != old_ptr);
    try std.testing.expectEqual(zygos.jit.impl.JitTier.optimizing, disp.compiled_funcs.items[0].tier);
}

test "Pause-Free Multi-Thread Promotion: Baseline -> Optimizing -> Tier 3 without safepoint stall" {
    const builtin = @import("builtin");
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding or comptime builtin.single_threaded) return;
    const allocator = std.testing.allocator;

    // func 0(a: i32, b: i32) -> i32: a * 7 + b
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x0C, 0x01,
        0x0A, 0x00, 0x20, 0x00, 0x41, 0x07, 0x6C, 0x20,
        0x01, 0x6A, 0x0B,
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
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    defer {
        disp.deinit();
        allocator.destroy(disp);
    }
    if (disp.jit_mem.interpreter_fallback) return;
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    const WorkerCtx = struct {
        disp: *zygos.jit.JitDispatcher,
        store: *zygos.vm.Store,
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        calls: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
        mismatch: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
        safepoint_observed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(ctx: *@This()) void {
            ctx.store.safepoint_mgr.registerThread();
            defer ctx.store.safepoint_mgr.unregisterThread();

            var iter: i64 = 1;
            while (!ctx.stop.load(.acquire)) : (iter += 1) {
                if (ctx.store.safepoint_mgr.safepoint_requested.load(.acquire)) {
                    ctx.safepoint_observed.store(true, .release);
                }
                const a: i64 = @mod(iter, 97);
                const b: i64 = @mod(iter, 31);
                const res = ctx.disp.invoke(ctx.store, 0, &.{ a, b }) catch {
                    _ = ctx.mismatch.fetchAdd(1, .monotonic);
                    continue;
                };
                if (res != a * 7 + b) {
                    _ = ctx.mismatch.fetchAdd(1, .monotonic);
                }
                _ = ctx.calls.fetchAdd(1, .monotonic);
            }
        }
    };

    const ptr_t1 = disp.jit_code_ptrs[0].load(.acquire);

    var ctx1 = WorkerCtx{ .disp = disp, .store = &store };
    var ctx2 = WorkerCtx{ .disp = disp, .store = &store };
    const t1 = try std.Thread.spawn(.{}, WorkerCtx.run, .{&ctx1});
    const t2 = try std.Thread.spawn(.{}, WorkerCtx.run, .{&ctx2});
    var joined = false;
    defer if (!joined) {
        ctx1.stop.store(true, .release);
        ctx2.stop.store(true, .release);
        t1.join();
        t2.join();
    };

    while (ctx1.calls.load(.acquire) < 50 or ctx2.calls.load(.acquire) < 50) {
        std.atomic.spinLoopHint();
    }

    // Phase 1: Baseline -> Optimizing
    try disp.optimizeFunction(&store, 0);
    disp.waitUntilNoActiveCompilations();
    const ptr_t2 = disp.jit_code_ptrs[0].load(.acquire);
    try std.testing.expect(ptr_t2 != 0 and ptr_t2 != ptr_t1);

    const calls_mid_1 = ctx1.calls.load(.acquire);
    const calls_mid_2 = ctx2.calls.load(.acquire);
    while (ctx1.calls.load(.acquire) < calls_mid_1 + 50 or ctx2.calls.load(.acquire) < calls_mid_2 + 50) {
        std.atomic.spinLoopHint();
    }

    // Phase 2: Optimizing -> Tier 3 (must never issue a blocking safepoint with registered threads)
    if (comptime zygos.llvm_aot.has_llvm) {
        disp.lockShared();
        const tier_before_llvm = disp.compiled_funcs.items[0].tier;
        disp.unlockShared();
        const ptr_before_llvm = disp.jit_code_ptrs[0].load(.acquire);
        try disp.optimizeFunctionLlvm(&store, 0);
        disp.waitUntilNoActiveCompilations();
        const ptr_t3 = disp.jit_code_ptrs[0].load(.acquire);
        try std.testing.expect(ptr_t3 != 0 and ptr_t3 != ptr_t1);
        if (tier_before_llvm != .tier3) {
            try std.testing.expect(ptr_t3 != ptr_before_llvm);
        }
        disp.lockShared();
        const final_tier = disp.compiled_funcs.items[0].tier;
        disp.unlockShared();
        try std.testing.expectEqual(zygos.jit.impl.JitTier.tier3, final_tier);
    } else {
        try std.testing.expectError(error.LlvmBackendUnavailable, disp.optimizeFunctionLlvm(&store, 0));
    }

    const calls_after_1 = ctx1.calls.load(.acquire);
    const calls_after_2 = ctx2.calls.load(.acquire);
    while (ctx1.calls.load(.acquire) < calls_after_1 + 50 or ctx2.calls.load(.acquire) < calls_after_2 + 50) {
        std.atomic.spinLoopHint();
    }

    ctx1.stop.store(true, .release);
    ctx2.stop.store(true, .release);
    t1.join();
    t2.join();
    joined = true;

    try std.testing.expectEqual(@as(u64, 0), ctx1.mismatch.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), ctx2.mismatch.load(.acquire));
    try std.testing.expect(!ctx1.safepoint_observed.load(.acquire));
    try std.testing.expect(!ctx2.safepoint_observed.load(.acquire));
    try std.testing.expect(!store.safepoint_mgr.safepoint_requested.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), store.safepoint_mgr.reached_safepoint.load(.acquire));
}
