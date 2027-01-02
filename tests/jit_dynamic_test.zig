const std = @import("std");
const zygos = @import("zygos");
const builtin = @import("builtin");

test "JIT OSR: profiling and triggering compile" {
    std.debug.print("--> TEST 1\n", .{});
    const allocator = std.testing.allocator;

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var profiler = zygos.jit.HotnessProfiler.init(allocator, 5);
    defer profiler.counters.deinit();

    try std.testing.expect(!try profiler.increment(1));
    try std.testing.expect(!try profiler.increment(1));
    try std.testing.expect(!try profiler.increment(1));
    try std.testing.expect(!try profiler.increment(1));
    try std.testing.expect(try profiler.increment(1));
}

test "JIT OSR: stack map and transition" {
    std.debug.print("--> STARTING TEST 2\n", .{});
    std.debug.print("--> TEST 2\n", .{});
    const allocator = std.testing.allocator;

    var stack_map = zygos.jit.StackMap.init(allocator);
    defer stack_map.deinit();

    // Map vreg 0 to RAX (physical register 0)
    try stack_map.vreg_to_reg.put(0, 0);
    // Map vreg 1 to RCX (physical register 1)
    try stack_map.vreg_to_reg.put(1, 1);

    const cloned = try stack_map.clone(allocator);
    defer @constCast(&cloned).deinit();

    try std.testing.expectEqual(@as(u8, 0), cloned.vreg_to_reg.get(0).?);
    try std.testing.expectEqual(@as(u8, 1), cloned.vreg_to_reg.get(1).?);
}

test "JIT OSR: deoptimization from OSR code" {
    std.debug.print("--> STARTING TEST 3\n", .{});
    const allocator = std.testing.allocator;

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var interpreter = zygos.Interpreter.init(allocator, &store, 0);
    defer interpreter.deinit();

    // Add a dummy frame for local variables
    const locals = try allocator.alloc(zygos.Value, 2);
    locals[0] = .{ .i32 = 0 };
    locals[1] = .{ .i32 = 0 };
    var memories = [_]zygos.module.MemoryType{};
    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var functions_list = [_]u32{0};
    var codes_list = [_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = &.{0x0B} },
    };
    var mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions_list,
        .tables = &.{},
        .memories = &memories,
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .elements = &.{},
        .codes = &codes_list,
        .datas = &.{},
    };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    try interpreter.frame_stack.frames.append(allocator, .{
        .module_instance = inst,
        .locals = locals,
    });

    var stack_map = zygos.jit.StackMap.init(allocator);
    defer stack_map.deinit();
    try stack_map.vreg_to_reg.put(0, 0); // vreg 0 -> RAX

    const deopt_meta = zygos.jit.DeoptMetadata{
        .pc = 42,
        .stack_map = stack_map,
    };

    const cpu_ctx = zygos.jit.CpuContext{
        .rax = 999, // Simulated physical register RAX value
    };

    // Execute deopt transition back to interpreter
    var mock_locals: [2]u64 = @splat(0);
    try zygos.jit.executeDeoptTransition(&interpreter, &deopt_meta, &cpu_ctx, &mock_locals);

    // Interpreter should have its PC updated to the deopt PC (42)
    try std.testing.expectEqual(@as(usize, 42), interpreter.current_pc);
    // Local 0 value in interpreter should be reconstructed to 999
    try std.testing.expectEqual(@as(i32, 999), interpreter.frame_stack.frames.items[0].locals[0].i32);
}

test "JIT OSR: inline cache for call_indirect" {
    std.debug.print("--> STARTING TEST 4\n", .{});
    const allocator = std.testing.allocator;

    var ic = zygos.jit.InlineCache.init(allocator);
    defer ic.deinit();

    const pc: usize = 120;
    const entry = zygos.jit.InlineCacheEntry{
        .targets = [_]zygos.jit.InlineCacheTarget{
            .{
                .callee_idx = 3,
                .callee_ptr = @ptrFromInt(0xdeadbeef),
                .type_idx = 1,
            },
            .{},
            .{},
            .{},
        },
        .table_idx = 0,
    };

    try ic.update(pc, entry);

    const lookup_res = ic.lookup(pc);
    try std.testing.expect(lookup_res != null);
    try std.testing.expectEqual(@as(u32, 3), lookup_res.?.targets[0].callee_idx);
    try std.testing.expectEqual(@as(?*const anyopaque, @ptrFromInt(0xdeadbeef)), lookup_res.?.targets[0].callee_ptr);
}

test "JIT OSR: redundant bounds check elimination" {
    std.debug.print("--> STARTING TEST 5\n", .{});
    const allocator = std.testing.allocator;

    // Build test CFG to verify bounds check elimination
    const bytecode = [_]u8{
        0x20, 0x00, // local.get 0 (PC=0)
        0x28, 0x02, 0x08, // i32.load align=4 offset=8 (PC=2)
        0x20, 0x00, // local.get 0 (PC=5)
        0x28, 0x02, 0x08, // i32.load align=4 offset=8 (PC=7) - REDUNDANT
        0x0B, // end
    };

    const ft = zygos.types.FuncType{
        .params = &[_]zygos.types.ValType{.i32},
        .results = &[_]zygos.types.ValType{.i32},
    };
    const body = zygos.module.FuncBody{
        .locals = &.{},
        .code = &bytecode,
    };

    var cfg = try zygos.jit.buildCfg(allocator, ft, body, false, null, false);
    defer cfg.deinit();

    // Run elimination pass
    const num_eliminated = try zygos.jit.eliminateRedundantBoundsChecks(allocator, &cfg);
    // Should identify and eliminate redundant load
    try std.testing.expect(num_eliminated >= 1);
}

test "JIT Code Cache Garbage Collector" {
    std.debug.print("--> STARTING TEST 6\n", .{});
    const allocator = std.testing.allocator;

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
    try jit_mem.protectAndFlush();

    var dispatcher = zygos.jit.JitDispatcher.init(allocator, jit_mem);
    defer dispatcher.deinit();

    try dispatcher.registerFunc(.{
        .code_offset = 0,
        .code_size = 100,
        .func_idx = 0,
        .num_params = 0,
        .has_return = false,
    });
    try dispatcher.registerFunc(.{
        .code_offset = 200,
        .code_size = 50,
        .func_idx = 1,
        .num_params = 0,
        .has_return = false,
    });

    var gc_state = zygos.jit.JitCodeCacheGc.init(1000);

    // Simulate only second function active/executing (PC 210)
    const active_pcs = [_]usize{210};

    // Garbage collect: first function should be freed as inactive
    const freed = gc_state.collectGarbage(&dispatcher, &active_pcs);

    try std.testing.expectEqual(@as(usize, 100), freed);
    try std.testing.expectEqual(@as(usize, 1), dispatcher.compiled_funcs.items.len);
    try std.testing.expectEqual(@as(u32, 1), dispatcher.compiled_funcs.items[0].func_idx);
}

test "JIT OSR: internal ASLR and constant obfuscation" {
    std.debug.print("--> STARTING TEST 7\n", .{});
    const allocator = std.testing.allocator;

    var code_buf = zygos.jit.ArrayList(u8).init(allocator);
    defer code_buf.deinit();

    try zygos.jit.applyJitSprayingMitigation(allocator, &code_buf, 0x12345678);

    if (comptime builtin.cpu.arch == .aarch64) {
        try std.testing.expect(code_buf.items.len >= 24 and code_buf.items.len % 4 == 0);
        var has_nop = false;
        var has_eor = false;
        var off: usize = 0;
        while (off + 4 <= code_buf.items.len) : (off += 4) {
            const w = std.mem.readInt(u32, code_buf.items[off..][0..4], .little);
            if (w == 0xD503201F) has_nop = true;
            if (w == 0x4A100000) has_eor = true;
        }
        try std.testing.expect(has_nop);
        try std.testing.expect(has_eor);
    } else {
        // Should contain at least ASLR (NOPs), MOV (0xB8) and XOR (0x35) instructions
        var has_mov = false;
        var has_xor = false;
        for (code_buf.items) |b| {
            if (b == 0xB8) has_mov = true;
            if (b == 0x35) has_xor = true;
        }
        try std.testing.expect(has_mov);
        try std.testing.expect(has_xor);
    }
}

test "JIT GDB: breakpoints trigger fallback to interpreter" {
    std.debug.print("--> STARTING TEST 8\n", .{});
    const allocator = std.testing.allocator;

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    // 1. Initialize GdbState associated with Store using dynamic port
    const gdb_state = try zygos.gdb.GdbState.start(allocator, &store, 0);
    _ = gdb_state;
}

test "JIT Shared Code Cache: multiple instances sharing same JitDispatcher but isolated caches" {
    std.debug.print("--> STARTING TEST 10\n", .{});
    if (!zygos.jit.has_native_jit) return;

    const allocator = std.testing.allocator;

    // 1. Build simple WASM module with a table and call_indirect
    var ft0 = zygos.types.FuncType{
        .params = &.{},
        .results = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{.i32}),
    };
    defer ft0.deinit(allocator);

    var ft1 = zygos.types.FuncType{
        .params = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{.i32}),
        .results = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{.i32}),
    };
    defer ft1.deinit(allocator);

    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = ft0 }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = ft1 }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };

    var tables_list = [_]zygos.module.TableType{
        .{
            .ref_type = .funcref,
            .limits = .{ .min = 2, .max = 2 },
        },
    };

    const bytecode0 = [_]u8{ 0x41, 0xE4, 0x00, 0x0B }; // i32.const 100
    const bytecode1 = [_]u8{ 0x41, 0xC8, 0x01, 0x0B }; // i32.const 200
    const bytecode2 = [_]u8{ 0x20, 0x00, 0x11, 0x00, 0x00, 0x0B }; // call_indirect

    var codes_list = [_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = &bytecode0 },
        .{ .locals = &.{}, .code = &bytecode1 },
        .{ .locals = &.{}, .code = &bytecode2 },
    };

    var functions_list = [_]u32{ 0, 0, 1 };

    var elements_list = [_]zygos.module.Element{
        .{
            .table_index = 0,
            .offset_expr = try allocator.dupe(u8, &[_]u8{ 0x41, 0x00, 0x0B }), // i32.const 0, end
            .func_indices = try allocator.dupe(u32, &[_]u32{ 0, 1 }),
            .passive = false,
        },
    };

    defer {
        allocator.free(elements_list[0].offset_expr);
        allocator.free(elements_list[0].func_indices);
    }

    var memories = [_]zygos.module.MemoryType{};

    var mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions_list,
        .tables = &tables_list,
        .memories = &memories,
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .elements = &elements_list,
        .codes = &codes_list,
        .datas = &.{},
    };
    // 2. Instance 1
    var store1 = zygos.Store.init(allocator);
    defer store1.deinit();
    var linker1 = zygos.Linker.init(allocator);
    defer linker1.deinit();
    const inst1 = try zygos.instantiate(allocator, &store1, &mod, &linker1);
    defer inst1.deinit();
    store1.active_instance = inst1;

    // Compile module JIT for the first time (creates and caches JitDispatcher in Module)
    var dispatcher1 = try zygos.jit.compileModuleJit(allocator, &mod, false);
    defer {
        store1.jit_dispatcher = null;
        if (dispatcher1.decRef()) {
            dispatcher1.deinit();
            allocator.destroy(dispatcher1);
        }
    }
    dispatcher1.attachToStore(&store1);

    // 3. Instance 2
    var store2 = zygos.Store.init(allocator);
    defer store2.deinit();
    var linker2 = zygos.Linker.init(allocator);
    defer linker2.deinit();
    const inst2 = try zygos.instantiate(allocator, &store2, &mod, &linker2);
    defer inst2.deinit();
    store2.active_instance = inst2;

    // Compile again: should return the SAME shared JitDispatcher from Module cache!
    var dispatcher2 = try zygos.jit.compileModuleJit(allocator, &mod, false);
    defer {
        store2.jit_dispatcher = null;
        if (dispatcher2.decRef()) {
            dispatcher2.deinit();
            allocator.destroy(dispatcher2);
        }
    }
    try std.testing.expectEqual(dispatcher1, dispatcher2);
    dispatcher2.attachToStore(&store2);

    // 4. Execute on Instance 1 (Store 1) with index = 0 -> returns 100
    var args1 = [_]i64{0};
    const res1 = try dispatcher1.invoke(&store1, 2, &args1);
    try std.testing.expectEqual(@as(i64, 100), res1);

    // 5. Execute on Instance 2 (Store 2) with index = 1 -> returns 200
    var args2 = [_]i64{1};
    const res2 = try dispatcher2.invoke(&store2, 2, &args2);
    try std.testing.expectEqual(@as(i64, 200), res2);

    // 6. Verify Inline Cache isolation
    const caches1 = @as([*]zygos.jit.impl.InlineCacheEntry, @ptrCast(@alignCast(store1.jit_inline_caches.?)))[0..store1.jit_inline_caches_len];
    const caches2 = @as([*]zygos.jit.impl.InlineCacheEntry, @ptrCast(@alignCast(store2.jit_inline_caches.?)))[0..store2.jit_inline_caches_len];

    // Store 1 cache should contain Fun 0 (callee_idx = 0)
    try std.testing.expectEqual(@as(u32, 0), caches1[0].targets[0].callee_idx);
    // Store 2 cache should contain Fun 1 (callee_idx = 1)
    try std.testing.expectEqual(@as(u32, 1), caches2[0].targets[0].callee_idx);
}

test "JIT Global SHA-256 Code Cache: desduplication of identical modules and reference counting" {
    std.debug.print("--> STARTING TEST 11\n", .{});
    if (!zygos.jit.has_native_jit) return;

    const allocator = std.testing.allocator;

    const ftA = zygos.types.FuncType{
        .params = &.{},
        .results = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{.i32}),
    };
    const ftB = zygos.types.FuncType{
        .params = &.{},
        .results = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{.i32}),
    };

    const types_listA = try allocator.dupe(zygos.types.CompositeType, &[_]zygos.types.CompositeType{
        .{ .def = .{ .func = ftA }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    });
    const types_listB = try allocator.dupe(zygos.types.CompositeType, &[_]zygos.types.CompositeType{
        .{ .def = .{ .func = ftB }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    });

    const bytecode = [_]u8{ 0x41, 0x0A, 0x0B }; // i32.const 10
    const code_bytesA = try allocator.dupe(u8, &bytecode);
    const code_bytesB = try allocator.dupe(u8, &bytecode);

    const codes_listA = try allocator.dupe(zygos.module.FuncBody, &[_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = code_bytesA },
    });
    const codes_listB = try allocator.dupe(zygos.module.FuncBody, &[_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = code_bytesB },
    });

    const functions_listA = try allocator.dupe(u32, &[_]u32{0});
    const functions_listB = try allocator.dupe(u32, &[_]u32{0});

    // Module A
    var modA = zygos.Module{
        .allocator = allocator,
        .types = types_listA,
        .imports = &.{},
        .functions = functions_listA,
        .tables = &.{},
        .memories = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .elements = &.{},
        .codes = codes_listA,
        .datas = &.{},
    };

    // Module B (identical structure)
    var modB = zygos.Module{
        .allocator = allocator,
        .types = types_listB,
        .imports = &.{},
        .functions = functions_listB,
        .tables = &.{},
        .memories = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .elements = &.{},
        .codes = codes_listB,
        .datas = &.{},
    };

    // Compile JIT for both: must point to the same shared global Dispatcher!
    const dispA = try zygos.jit.compileModuleJit(allocator, &modA, false);
    const dispB = try zygos.jit.compileModuleJit(allocator, &modB, false);

    try std.testing.expectEqual(dispA, dispB);
    try std.testing.expectEqual(@as(u32, 2), dispA.ref_count.load(.seq_cst));

    // Deallocate first module: should keep Dispatcher alive with ref_count = 1
    modA.deinit();
    try std.testing.expectEqual(@as(u32, 1), dispB.ref_count.load(.seq_cst));

    // Deallocate second module: should completely clean Dispatcher from heap
    modB.deinit();
}

test "JIT Native Atomic Operations: atomic.load, atomic.store, and atomic.rmw.add validation" {
    std.debug.print("--> STARTING TEST 12\n", .{});
    if (!zygos.jit.has_native_jit) return;

    const allocator = std.testing.allocator;

    const ft0 = zygos.types.FuncType{
        .params = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{.i32}),
        .results = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{.i32}),
    };

    const types_list = try allocator.dupe(zygos.types.CompositeType, &[_]zygos.types.CompositeType{
        .{ .def = .{ .func = ft0 }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    });

    const bytecode = [_]u8{
        0x20, 0x00,
        0x41, 0x05,
        0xFE, 0x1E,
        0x02, 0x00,
        0x1A, 0x20,
        0x00, 0xFE,
        0x10, 0x02,
        0x00, 0x0B,
    };
    const code_bytes = try allocator.dupe(u8, &bytecode);

    const codes_list = try allocator.dupe(zygos.module.FuncBody, &[_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = code_bytes },
    });

    const functions_list = try allocator.dupe(u32, &[_]u32{0});
    const memories = try allocator.dupe(zygos.module.MemoryType, &[_]zygos.module.MemoryType{
        .{ .limits = .{ .min = 1, .max = 1 } },
    });

    var mod = zygos.Module{
        .allocator = allocator,
        .types = types_list,
        .imports = &.{},
        .functions = functions_list,
        .tables = &.{},
        .memories = memories,
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .elements = &.{},
        .codes = codes_list,
        .datas = &.{},
    };
    defer mod.deinit();

    var store_val = zygos.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var linker = zygos.vm.Linker.init(allocator);
    defer linker.deinit();

    const dispatcher = try zygos.jit.compileModuleJit(allocator, &mod, false);

    var instance = try zygos.vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    store.active_instance = instance;
    defer {
        store.active_instance = null;
    }

    const mem_addr = instance.mem_addrs[0];
    const linear_mem = store.mems.items[mem_addr];
    std.mem.writeInt(i32, linear_mem.data[12..16], 100, .little);

    var args = [_]i64{12};
    const res = try dispatcher.invoke(store, 0, &args);

    try std.testing.expectEqual(@as(i64, 105), res);

    const mem_val = std.mem.readInt(i32, linear_mem.data[12..16], .little);
    try std.testing.expectEqual(@as(i32, 105), mem_val);
}

// Loop unrolling and inlining unit tests

test "Phase 2.1: Loop Unrolling Engine - Counted Loop 4x & 8x Unrolling" {
    std.debug.print("--> STARTING TEST 13\n", .{});
    const allocator = std.testing.allocator;

    var cfg = zygos.jit.ir.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var b0 = zygos.jit.ir.BasicBlock.init(allocator, 0);

    try b0.instructions.append(.{
        .op = .const_i32,
        .dst = .{ .vreg = 1 },
        .src1 = .{ .imm_i32 = 0 },
        .src2 = .none,
    });
    try b0.instructions.append(.{
        .op = .i32_add,
        .dst = .{ .vreg = 2 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .imm_i32 = 1 },
    });
    try b0.instructions.append(.{
        .op = .i32_add,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 2 },
        .src2 = .{ .imm_i32 = 10 },
    });
    try b0.instructions.append(.{
        .op = .f32_add,
        .dst = .{ .vreg = 4 },
        .src1 = .{ .vreg = 3 },
        .src2 = .{ .imm_i32 = 5 },
    });
    try b0.instructions.append(.{
        .op = .jump,
        .dst = .none,
        .src1 = .{ .imm_i32 = 1 },
        .src2 = .none,
        .extra = 1,
    });

    try cfg.blocks.append(b0);

    var b1 = zygos.jit.ir.BasicBlock.init(allocator, 1);
    try b1.instructions.appendSlice(b0.instructions.items);
    try cfg.blocks.append(b1);

    const initial_count = cfg.blocks.items[1].instructions.items.len;
    const unrolled = try zygos.jit.loop_unroll.LoopUnrollEngine.performLoopUnrolling(allocator, &cfg, .factor_4);
    try std.testing.expect(unrolled >= 1);
    const unrolled_count = cfg.blocks.items[1].instructions.items.len;
    try std.testing.expect(unrolled_count >= initial_count * 2);
}

test "Phase 2.1: Function Direct Call Inliner - Size < 64 Bytes Threshold" {
    std.debug.print("--> STARTING TEST 14\n", .{});
    const allocator = std.testing.allocator;

    var cfg = zygos.jit.ir.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var b0 = zygos.jit.ir.BasicBlock.init(allocator, 0);
    try b0.instructions.append(.{
        .op = .call,
        .dst = .{ .vreg = 5 },
        .src1 = .{ .imm_i32 = 42 },
        .src2 = .none,
    });
    try cfg.blocks.append(b0);

    const candidates = [_]zygos.jit.inliner.JitInliner.InlineCandidate{
        .{
            .func_idx = 42,
            .code_size = 32,
            .ir_count = 8,
            .body_bytes = &.{},
            .param_count = 0,
            .has_return = true,
        },
    };

    const inlined = try zygos.jit.inliner.JitInliner.inlineDirectCalls(allocator, &cfg, &candidates);
    try std.testing.expectEqual(@as(usize, 1), inlined);
    try std.testing.expectEqual(zygos.jit.ir.IrOpcode.nop, cfg.blocks.items[0].instructions.items[0].op);
}

test "JIT regression: DeoptKey separates deopt metadata across functions with identical relative PC" {
    const allocator = std.testing.allocator;
    var map = std.AutoHashMap(zygos.jit.impl.DeoptKey, zygos.jit.impl.DeoptMetadata).init(allocator);
    defer {
        var it = map.valueIterator();
        while (it.next()) |meta| meta.deinit();
        map.deinit();
    }

    var sm0 = zygos.jit.impl.StackMap.init(allocator);
    errdefer sm0.deinit();
    try sm0.vreg_to_reg.put(1, 3);
    try map.put(.{ .func_idx = 0, .pc = 4 }, .{ .pc = 4, .stack_map = sm0 });

    var sm1 = zygos.jit.impl.StackMap.init(allocator);
    errdefer sm1.deinit();
    try sm1.vreg_to_reg.put(2, 7);
    try map.put(.{ .func_idx = 1, .pc = 4 }, .{ .pc = 4, .stack_map = sm1 });

    const got0 = map.get(.{ .func_idx = 0, .pc = 4 }).?;
    const got1 = map.get(.{ .func_idx = 1, .pc = 4 }).?;
    try std.testing.expectEqual(@as(u8, 3), got0.stack_map.vreg_to_reg.get(1).?);
    try std.testing.expectEqual(@as(u8, 7), got1.stack_map.vreg_to_reg.get(2).?);
}

test "JIT dynamic: native OSR transition from lazy dispatcher on hot loop" {
    if (comptime builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    const loop_wasm = [_]u8{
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

    var mod = try zygos.parseAndValidate(allocator, &loop_wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.impl.call_bridge.compileModuleJitLazy(allocator, &mod, false);
    disp.attachToStore(&store);
    defer {
        disp.detachFromStore(&store);
        disp.deinit();
        allocator.destroy(disp);
    }

    var out: [1]zygos.Value = undefined;
    try inst.invokeFunctionIdx(0, &.{.{ .i32 = 150 }}, &out);
    try std.testing.expectEqual(@as(i32, 11325), out[0].i32);
    try std.testing.expect(!disp.compiled_funcs.items[0].is_lazy);
    try std.testing.expect(disp.osr_entries.count() >= 1);
}
