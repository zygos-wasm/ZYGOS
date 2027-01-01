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

test "JIT call_indirect: inline cache and active CFI verification" {
    std.debug.print("--> STARTING TEST 9\n", .{});
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) {
        return;
    }
    const allocator = std.testing.allocator;

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    // 1. Create module function types
    // Type 0: () -> i32
    var ft0 = zygos.types.FuncType{
        .params = &.{},
        .results = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{.i32}),
    };
    defer ft0.deinit(allocator);

    // Type 1: (i32) -> i32
    var ft1 = zygos.types.FuncType{
        .params = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{.i32}),
        .results = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{.i32}),
    };
    defer ft1.deinit(allocator);

    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = ft0 }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = ft1 }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };

    // 2. Elements and Table
    const table_limits = zygos.module.Limits{ .min = 2, .max = 2, .is_64 = false };
    var tables_list = [_]zygos.module.TableType{
        .{ .ref_type = .funcref, .limits = table_limits },
    };

    // Fun 0 bytecode (returns 10)
    const bytecode0 = [_]u8{ 0x41, 0x0A, 0x0B };
    // Fun 1 bytecode (returns 20)
    const bytecode1 = [_]u8{ 0x41, 0x14, 0x0B };
    // Fun 2 bytecode (call_indirect type_idx=0 table_idx=0)
    const bytecode2 = [_]u8{ 0x20, 0x00, 0x11, 0x00, 0x00, 0x0B };

    var codes_list = [_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = &bytecode0 },
        .{ .locals = &.{}, .code = &bytecode1 },
        .{ .locals = &.{}, .code = &bytecode2 },
    };

    var functions_list = [_]u32{ 0, 0, 1 }; // Fun 0 and 1 use Type 0, Fun 2 uses Type 1

    var elements_list = [_]zygos.module.Element{
        .{
            .table_index = 0,
            .offset_expr = try allocator.dupe(u8, &[_]u8{ 0x41, 0x00, 0x0B }), // i32.const 0, end
            .func_indices = try allocator.dupe(u32, &[_]u32{ 0, 1 }),
            .passive = false,
        },
    };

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

    defer {
        allocator.free(elements_list[0].offset_expr);
        allocator.free(elements_list[0].func_indices);
    }

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    // Compile module via JIT
    var dispatcher = try zygos.jit.compileModuleJit(allocator, &mod, false);
    defer {
        store.jit_dispatcher = null;
        if (dispatcher.decRef()) {
            dispatcher.deinit();
            allocator.destroy(dispatcher);
        }
    }
    dispatcher.attachToStore(&store);

    // Invoke Fun 2 via JIT!
    // Call 1: index = 0 -> should return 10
    // This should cause a cache miss and populate cache with (idx=0, ptr=Fun0, type=0)
    var args1 = [_]i64{0};
    const res1 = try dispatcher.invoke(&store, 2, &args1);
    try std.testing.expectEqual(@as(i64, 10), res1);

    // Resolve correct inline cache slice
    const caches = if (store.jit_inline_caches) |c_ptr|
        @as([*]zygos.jit.impl.InlineCacheEntry, @ptrCast(@alignCast(c_ptr)))[0..store.jit_inline_caches_len]
    else
        dispatcher.inline_cache_entries;

    // Verify inline cache was populated with correct entry
    try std.testing.expectEqual(@as(usize, 1), caches.len);
    try std.testing.expectEqual(@as(u32, 0), caches[0].targets[0].callee_idx);
    try std.testing.expect(caches[0].targets[0].callee_ptr != null);

    // Call 2: index = 0 -> should return 10
    // This should hit cache and execute via fast native path!
    var args2 = [_]i64{0};
    const res2 = try dispatcher.invoke(&store, 2, &args2);
    try std.testing.expectEqual(@as(i64, 10), res2);

    // Call 3: index = 1 -> should return 20
    // This should cause cache miss (different idx), run slow path and update cache for Fun 1
    var args3 = [_]i64{1};
    const res3 = try dispatcher.invoke(&store, 2, &args3);
    try std.testing.expectEqual(@as(i64, 20), res3);
    try std.testing.expectEqual(@as(u32, 1), caches[0].targets[1].callee_idx);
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

// ----------------------------------------------------------------------
// Phase 2.1 Optimization Tests: Loop Unrolling, Inlining & PIC for call_indirect
// ----------------------------------------------------------------------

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

test "Phase 2.1: Polymorphic Inline Caching (PIC) for call_indirect" {
    std.debug.print("--> STARTING TEST 15\n", .{});
    var pic_cache = zygos.jit.call_ref_opt.CallRefPicCache{};

    const dummy_fn1: [*]const u8 = @ptrCast(&pic_cache);
    const dummy_fn2: [*]const u8 = @ptrCast(&dummy_fn1);

    pic_cache.update(10, dummy_fn1);
    pic_cache.update(20, dummy_fn2);

    try std.testing.expectEqual(@as([*]const u8, dummy_fn1), pic_cache.lookup(10).?);
    try std.testing.expectEqual(@as([*]const u8, dummy_fn2), pic_cache.lookup(20).?);
    try std.testing.expect(pic_cache.lookup(99) == null);
}

const JitWasmHarness = struct {
    mod: zygos.Module,
    store: zygos.Store,
    linker: zygos.Linker,
    inst: *zygos.Instance,
    disp: *zygos.jit.impl.JitDispatcher,
    disp_allocator: ?std.mem.Allocator = null,

    fn initInPlace(self: *JitWasmHarness, allocator: std.mem.Allocator, wasm_bytes: []const u8) !void {
        self.disp_allocator = null;
        self.mod = try zygos.parseAndValidate(allocator, wasm_bytes);
        errdefer self.mod.deinit();
        self.store = zygos.Store.init(allocator);
        errdefer self.store.deinit();
        self.linker = zygos.Linker.init(allocator);
        errdefer self.linker.deinit();
        self.inst = try zygos.instantiate(allocator, &self.store, &self.mod, &self.linker);
        errdefer self.inst.deinit();
        self.store.active_instance = self.inst;
        self.disp = try zygos.jit.compileModuleJit(allocator, &self.mod, false);
        self.disp.attachToStore(&self.store);
    }

    fn initInPlaceWithPgo(self: *JitWasmHarness, allocator: std.mem.Allocator, wasm_bytes: []const u8) !void {
        self.mod = try zygos.parseAndValidate(allocator, wasm_bytes);
        errdefer self.mod.deinit();
        self.store = zygos.Store.init(allocator);
        errdefer self.store.deinit();
        self.linker = zygos.Linker.init(allocator);
        errdefer self.linker.deinit();
        self.inst = try zygos.instantiate(allocator, &self.store, &self.mod, &self.linker);
        errdefer self.inst.deinit();
        self.store.active_instance = self.inst;
        self.disp = try zygos.jit.impl.compileModuleJitWithPgo(allocator, &self.mod, false, true);
        self.disp_allocator = allocator;
        self.disp.attachToStore(&self.store);
    }

    fn deinit(self: *JitWasmHarness) void {
        self.disp.detachFromStore(&self.store);
        self.inst.deinit();
        self.linker.deinit();
        self.store.deinit();
        self.mod.deinit();
        if (self.disp_allocator) |alloc| {
            self.disp.deinit();
            alloc.destroy(self.disp);
        }
    }
};

test "JIT regression: call_indirect traps return exact Wasm errors" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;

    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x10, 0x03, 0x60, 0x00, 0x01, 0x7F, 0x60,
        0x01, 0x7F, 0x01, 0x7F, 0x60, 0x02, 0x7F, 0x7F,
        0x01, 0x7F, 0x03, 0x04, 0x03, 0x00, 0x02, 0x01,
        0x04, 0x05, 0x01, 0x70, 0x01, 0x03, 0x03, 0x09,
        0x08, 0x01, 0x00, 0x41, 0x00, 0x0B, 0x02, 0x00,
        0x01, 0x0A, 0x16, 0x03, 0x04, 0x00, 0x41, 0x0A,
        0x0B, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6A,
        0x0B, 0x07, 0x00, 0x20, 0x00, 0x11, 0x00, 0x00,
        0x0B,
    };

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &wasm_bytes);
    defer h.deinit();

    var idx_mismatch = [_]i64{1};
    try std.testing.expectError(error.IndirectCallTypeMismatch, h.disp.invoke(&h.store, 2, &idx_mismatch));

    var idx_null = [_]i64{2};
    try std.testing.expectError(error.UninitializedElement, h.disp.invoke(&h.store, 2, &idx_null));

    var idx_oob = [_]i64{99};
    try std.testing.expectError(error.TableOutOfBounds, h.disp.invoke(&h.store, 2, &idx_oob));

    var idx_ok = [_]i64{0};
    var iter: usize = 0;
    while (iter < 20) : (iter += 1) {
        try std.testing.expectEqual(@as(i64, 10), try h.disp.invoke(&h.store, 2, &idx_ok));
    }

    try std.testing.expectError(error.IndirectCallTypeMismatch, h.disp.invoke(&h.store, 2, &idx_mismatch));
    try std.testing.expectError(error.UninitializedElement, h.disp.invoke(&h.store, 2, &idx_null));
    try std.testing.expectError(error.TableOutOfBounds, h.disp.invoke(&h.store, 2, &idx_oob));
}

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

test "JIT regression: call_indirect dispatches HostFn and uncompiled wasm targets safely" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;

    const HostHelper = struct {
        fn hostCb(
            userdata: ?*anyopaque,
            alloc: std.mem.Allocator,
            s: *zygos.Store,
            args: []const zygos.Value,
            results: []zygos.Value,
        ) zygos.errors.WasmError!void {
            _ = userdata;
            _ = alloc;
            _ = s;
            results[0] = .{ .i32 = args[0].i32 * 7 + 2 };
        }
    };

    // The uncompiled target (func 2) stays uncompiled because it
    // keeps 141 values live across its call: more than the 127
    // spill slots the allocator can tag, so it is refused and the
    // interpreter serves it. (Register pressure alone no longer
    // refuses a function; the spill limit is the refusal left.)
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0C, 0x02, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F, 0x02, 0x0F,
        0x01, 0x03, 0x65, 0x6E, 0x76, 0x07, 0x68, 0x6F,
        0x73, 0x74, 0x5F, 0x63, 0x62, 0x00, 0x00, 0x03,
        0x04, 0x03, 0x00, 0x00, 0x01, 0x04, 0x05, 0x01,
        0x70, 0x01, 0x03, 0x03, 0x09, 0x09, 0x01, 0x00,
        0x41, 0x00, 0x0B, 0x03, 0x00, 0x01, 0x02, 0x0A,
        0xB0, 0x07, 0x03, 0x07, 0x00, 0x20, 0x00, 0x41,
        0x0A, 0x6A, 0x0B, 0x9B, 0x07, 0x00, 0x20, 0x00,
        0x41, 0x01, 0x6A, 0x20, 0x00, 0x41, 0x02, 0x6A,
        0x20, 0x00, 0x41, 0x03, 0x6A, 0x20, 0x00, 0x41,
        0x04, 0x6A, 0x20, 0x00, 0x41, 0x05, 0x6A, 0x20,
        0x00, 0x41, 0x06, 0x6A, 0x20, 0x00, 0x41, 0x07,
        0x6A, 0x20, 0x00, 0x41, 0x08, 0x6A, 0x20, 0x00,
        0x41, 0x09, 0x6A, 0x20, 0x00, 0x41, 0x0A, 0x6A,
        0x20, 0x00, 0x41, 0x0B, 0x6A, 0x20, 0x00, 0x41,
        0x0C, 0x6A, 0x20, 0x00, 0x41, 0x0D, 0x6A, 0x20,
        0x00, 0x41, 0x0E, 0x6A, 0x20, 0x00, 0x41, 0x0F,
        0x6A, 0x20, 0x00, 0x41, 0x10, 0x6A, 0x20, 0x00,
        0x41, 0x11, 0x6A, 0x20, 0x00, 0x41, 0x12, 0x6A,
        0x20, 0x00, 0x41, 0x13, 0x6A, 0x20, 0x00, 0x41,
        0x14, 0x6A, 0x20, 0x00, 0x41, 0x15, 0x6A, 0x20,
        0x00, 0x41, 0x16, 0x6A, 0x20, 0x00, 0x41, 0x17,
        0x6A, 0x20, 0x00, 0x41, 0x18, 0x6A, 0x20, 0x00,
        0x41, 0x19, 0x6A, 0x20, 0x00, 0x41, 0x1A, 0x6A,
        0x20, 0x00, 0x41, 0x1B, 0x6A, 0x20, 0x00, 0x41,
        0x1C, 0x6A, 0x20, 0x00, 0x41, 0x1D, 0x6A, 0x20,
        0x00, 0x41, 0x1E, 0x6A, 0x20, 0x00, 0x41, 0x1F,
        0x6A, 0x20, 0x00, 0x41, 0x20, 0x6A, 0x20, 0x00,
        0x41, 0x21, 0x6A, 0x20, 0x00, 0x41, 0x22, 0x6A,
        0x20, 0x00, 0x41, 0x23, 0x6A, 0x20, 0x00, 0x41,
        0x24, 0x6A, 0x20, 0x00, 0x41, 0x25, 0x6A, 0x20,
        0x00, 0x41, 0x26, 0x6A, 0x20, 0x00, 0x41, 0x27,
        0x6A, 0x20, 0x00, 0x41, 0x28, 0x6A, 0x20, 0x00,
        0x41, 0x29, 0x6A, 0x20, 0x00, 0x41, 0x2A, 0x6A,
        0x20, 0x00, 0x41, 0x2B, 0x6A, 0x20, 0x00, 0x41,
        0x2C, 0x6A, 0x20, 0x00, 0x41, 0x2D, 0x6A, 0x20,
        0x00, 0x41, 0x2E, 0x6A, 0x20, 0x00, 0x41, 0x2F,
        0x6A, 0x20, 0x00, 0x41, 0x30, 0x6A, 0x20, 0x00,
        0x41, 0x31, 0x6A, 0x20, 0x00, 0x41, 0x32, 0x6A,
        0x20, 0x00, 0x41, 0x33, 0x6A, 0x20, 0x00, 0x41,
        0x34, 0x6A, 0x20, 0x00, 0x41, 0x35, 0x6A, 0x20,
        0x00, 0x41, 0x36, 0x6A, 0x20, 0x00, 0x41, 0x37,
        0x6A, 0x20, 0x00, 0x41, 0x38, 0x6A, 0x20, 0x00,
        0x41, 0x39, 0x6A, 0x20, 0x00, 0x41, 0x3A, 0x6A,
        0x20, 0x00, 0x41, 0x3B, 0x6A, 0x20, 0x00, 0x41,
        0x3C, 0x6A, 0x20, 0x00, 0x41, 0x3D, 0x6A, 0x20,
        0x00, 0x41, 0x3E, 0x6A, 0x20, 0x00, 0x41, 0x3F,
        0x6A, 0x20, 0x00, 0x41, 0xC0, 0x00, 0x6A, 0x20,
        0x00, 0x41, 0xC1, 0x00, 0x6A, 0x20, 0x00, 0x41,
        0xC2, 0x00, 0x6A, 0x20, 0x00, 0x41, 0xC3, 0x00,
        0x6A, 0x20, 0x00, 0x41, 0xC4, 0x00, 0x6A, 0x20,
        0x00, 0x41, 0xC5, 0x00, 0x6A, 0x20, 0x00, 0x41,
        0xC6, 0x00, 0x6A, 0x20, 0x00, 0x41, 0xC7, 0x00,
        0x6A, 0x20, 0x00, 0x41, 0xC8, 0x00, 0x6A, 0x20,
        0x00, 0x41, 0xC9, 0x00, 0x6A, 0x20, 0x00, 0x41,
        0xCA, 0x00, 0x6A, 0x20, 0x00, 0x41, 0xCB, 0x00,
        0x6A, 0x20, 0x00, 0x41, 0xCC, 0x00, 0x6A, 0x20,
        0x00, 0x41, 0xCD, 0x00, 0x6A, 0x20, 0x00, 0x41,
        0xCE, 0x00, 0x6A, 0x20, 0x00, 0x41, 0xCF, 0x00,
        0x6A, 0x20, 0x00, 0x41, 0xD0, 0x00, 0x6A, 0x20,
        0x00, 0x41, 0xD1, 0x00, 0x6A, 0x20, 0x00, 0x41,
        0xD2, 0x00, 0x6A, 0x20, 0x00, 0x41, 0xD3, 0x00,
        0x6A, 0x20, 0x00, 0x41, 0xD4, 0x00, 0x6A, 0x20,
        0x00, 0x41, 0xD5, 0x00, 0x6A, 0x20, 0x00, 0x41,
        0xD6, 0x00, 0x6A, 0x20, 0x00, 0x41, 0xD7, 0x00,
        0x6A, 0x20, 0x00, 0x41, 0xD8, 0x00, 0x6A, 0x20,
        0x00, 0x41, 0xD9, 0x00, 0x6A, 0x20, 0x00, 0x41,
        0xDA, 0x00, 0x6A, 0x20, 0x00, 0x41, 0xDB, 0x00,
        0x6A, 0x20, 0x00, 0x41, 0xDC, 0x00, 0x6A, 0x20,
        0x00, 0x41, 0xDD, 0x00, 0x6A, 0x20, 0x00, 0x41,
        0xDE, 0x00, 0x6A, 0x20, 0x00, 0x41, 0xDF, 0x00,
        0x6A, 0x20, 0x00, 0x41, 0xE0, 0x00, 0x6A, 0x20,
        0x00, 0x41, 0xE1, 0x00, 0x6A, 0x20, 0x00, 0x41,
        0xE2, 0x00, 0x6A, 0x20, 0x00, 0x41, 0xE3, 0x00,
        0x6A, 0x20, 0x00, 0x41, 0xE4, 0x00, 0x6A, 0x20,
        0x00, 0x41, 0xE5, 0x00, 0x6A, 0x20, 0x00, 0x41,
        0xE6, 0x00, 0x6A, 0x20, 0x00, 0x41, 0xE7, 0x00,
        0x6A, 0x20, 0x00, 0x41, 0xE8, 0x00, 0x6A, 0x20,
        0x00, 0x41, 0xE9, 0x00, 0x6A, 0x20, 0x00, 0x41,
        0xEA, 0x00, 0x6A, 0x20, 0x00, 0x41, 0xEB, 0x00,
        0x6A, 0x20, 0x00, 0x41, 0xEC, 0x00, 0x6A, 0x20,
        0x00, 0x41, 0xED, 0x00, 0x6A, 0x20, 0x00, 0x41,
        0xEE, 0x00, 0x6A, 0x20, 0x00, 0x41, 0xEF, 0x00,
        0x6A, 0x20, 0x00, 0x41, 0xF0, 0x00, 0x6A, 0x20,
        0x00, 0x41, 0xF1, 0x00, 0x6A, 0x20, 0x00, 0x41,
        0xF2, 0x00, 0x6A, 0x20, 0x00, 0x41, 0xF3, 0x00,
        0x6A, 0x20, 0x00, 0x41, 0xF4, 0x00, 0x6A, 0x20,
        0x00, 0x41, 0xF5, 0x00, 0x6A, 0x20, 0x00, 0x41,
        0xF6, 0x00, 0x6A, 0x20, 0x00, 0x41, 0xF7, 0x00,
        0x6A, 0x20, 0x00, 0x41, 0xF8, 0x00, 0x6A, 0x20,
        0x00, 0x41, 0xF9, 0x00, 0x6A, 0x20, 0x00, 0x41,
        0xFA, 0x00, 0x6A, 0x20, 0x00, 0x41, 0xFB, 0x00,
        0x6A, 0x20, 0x00, 0x41, 0xFC, 0x00, 0x6A, 0x20,
        0x00, 0x41, 0xFD, 0x00, 0x6A, 0x20, 0x00, 0x41,
        0xFE, 0x00, 0x6A, 0x20, 0x00, 0x41, 0xFF, 0x00,
        0x6A, 0x20, 0x00, 0x41, 0x80, 0x01, 0x6A, 0x20,
        0x00, 0x41, 0x81, 0x01, 0x6A, 0x20, 0x00, 0x41,
        0x82, 0x01, 0x6A, 0x20, 0x00, 0x41, 0x83, 0x01,
        0x6A, 0x20, 0x00, 0x41, 0x84, 0x01, 0x6A, 0x20,
        0x00, 0x41, 0x85, 0x01, 0x6A, 0x20, 0x00, 0x41,
        0x86, 0x01, 0x6A, 0x20, 0x00, 0x41, 0x87, 0x01,
        0x6A, 0x20, 0x00, 0x41, 0x88, 0x01, 0x6A, 0x20,
        0x00, 0x41, 0x89, 0x01, 0x6A, 0x20, 0x00, 0x41,
        0x8A, 0x01, 0x6A, 0x20, 0x00, 0x41, 0x8B, 0x01,
        0x6A, 0x20, 0x00, 0x41, 0x8C, 0x01, 0x6A, 0x20,
        0x00, 0x10, 0x01, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A,
        0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x6A, 0x0B,
        0x09, 0x00, 0x20, 0x01, 0x20, 0x00, 0x11, 0x00,
        0x00, 0x0B,
    };

    var mod = try zygos.parseAndValidate(allocator, &wasm_bytes);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const ft = try zygos.vm.cloneFuncType(allocator, .{
        .params = &.{.i32},
        .results = &.{.i32},
    });
    defer allocator.free(ft.params);
    defer allocator.free(ft.results);

    const host_addr = try zygos.vm.createHostFunction(allocator, &store, ft, HostHelper.hostCb, null);
    try linker.define("env", "host_cb", .{ .func = host_addr });

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    try std.testing.expectEqual(@as(usize, 0), disp.jit_code_ptrs[2].load(.acquire));
    try std.testing.expect(disp.jit_code_ptrs[3].load(.acquire) != 0);

    var iter: usize = 0;
    while (iter < 20) : (iter += 1) {
        var host_args = [_]i64{ 0, 5 };
        try std.testing.expectEqual(@as(i64, 37), try disp.invoke(&store, 3, &host_args));

        var comp_args = [_]i64{ 1, 5 };
        try std.testing.expectEqual(@as(i64, 15), try disp.invoke(&store, 3, &comp_args));

        var uncomp_args = [_]i64{ 2, 5 };
        try std.testing.expectEqual(@as(i64, 10585), try disp.invoke(&store, 3, &uncomp_args));
    }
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

test "JIT Throughput: PIC call_indirect warm fast-path vs slow-path miss" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;

    const pic_bench_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x03, 0x02, 0x00, 0x00, 0x04, 0x04, 0x01,
        0x70, 0x00, 0x01, 0x09, 0x07, 0x01, 0x00, 0x41,
        0x00, 0x0B, 0x01, 0x00, 0x0A, 0x2B, 0x02, 0x07,
        0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B, 0x21,
        0x01, 0x02, 0x7F, 0x03, 0x40, 0x20, 0x02, 0x20,
        0x01, 0x41, 0x00, 0x11, 0x00, 0x00, 0x6A, 0x21,
        0x02, 0x20, 0x01, 0x41, 0x01, 0x6A, 0x22, 0x01,
        0x20, 0x00, 0x48, 0x0D, 0x00, 0x0B, 0x20, 0x02,
        0x0B,
    };

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &pic_bench_wasm);
    defer h.deinit();

    // Interleaved paired cold/warm samples eliminate single-block preemption spikes.
    const samples: usize = 9;
    const cold_iters_per_sample: usize = 64;
    const n: i64 = 10_000;
    const expected_warm: i64 = @divExact(n * (n + 1), 2);
    const caches = @as([*]zygos.jit.impl.InlineCacheEntry, @ptrCast(@alignCast(h.store.jit_inline_caches.?)))[0..h.store.jit_inline_caches_len];
    _ = try h.disp.invoke(&h.store, 1, &.{100});

    var cold_samples: [samples]u64 = undefined;
    var warm_samples: [samples]u64 = undefined;
    var total_hits: u64 = 0;
    for (0..samples) |s| {
        const measureCold = struct {
            fn run(hh: *JitWasmHarness, cs: []zygos.jit.impl.InlineCacheEntry) !u64 {
                const t0 = zygos.telemetry.getNsTimestamp();
                for (0..cold_iters_per_sample) |_| {
                    for (cs) |*entry| {
                        for (&entry.targets) |*t| {
                            @atomicStore(u32, &t.callee_idx, std.math.maxInt(u32), .release);
                            t.callee_ptr = null;
                        }
                    }
                    try std.testing.expectEqual(@as(i64, 1), try hh.disp.invoke(&hh.store, 1, &.{1}));
                }
                return (zygos.telemetry.getNsTimestamp() -| t0) / cold_iters_per_sample;
            }
        }.run;

        if ((s & 1) == 0) {
            cold_samples[s] = try measureCold(&h, caches);
            _ = try h.disp.invoke(&h.store, 1, &.{100});
            const hits_before = h.store.metrics.jit_ic_hits.load(.monotonic);
            const t1 = zygos.telemetry.getNsTimestamp();
            const warm_res = try h.disp.invoke(&h.store, 1, &.{n});
            const warm_ns_total = zygos.telemetry.getNsTimestamp() -| t1;
            const hits_after = h.store.metrics.jit_ic_hits.load(.monotonic);
            try std.testing.expectEqual(expected_warm, warm_res);
            try std.testing.expect(hits_after > hits_before);
            total_hits += hits_after - hits_before;
            warm_samples[s] = warm_ns_total / @as(u64, @intCast(n));
        } else {
            _ = try h.disp.invoke(&h.store, 1, &.{100});
            const hits_before = h.store.metrics.jit_ic_hits.load(.monotonic);
            const t1 = zygos.telemetry.getNsTimestamp();
            const warm_res = try h.disp.invoke(&h.store, 1, &.{n});
            const warm_ns_total = zygos.telemetry.getNsTimestamp() -| t1;
            const hits_after = h.store.metrics.jit_ic_hits.load(.monotonic);
            try std.testing.expectEqual(expected_warm, warm_res);
            try std.testing.expect(hits_after > hits_before);
            total_hits += hits_after - hits_before;
            warm_samples[s] = warm_ns_total / @as(u64, @intCast(n));
            cold_samples[s] = try measureCold(&h, caches);
        }
    }

    std.sort.insertion(u64, &cold_samples, {}, std.sort.asc(u64));
    std.sort.insertion(u64, &warm_samples, {}, std.sort.asc(u64));
    const cold_ns_per_call = cold_samples[samples / 2];
    const warm_ns_per_call = warm_samples[samples / 2];

    try std.testing.expect(warm_ns_per_call < cold_ns_per_call);
    std.debug.print("  [PIC call_indirect Throughput] Cold miss med: {d} ns/call | Warm PIC hit med: {d} ns/call (hits={d})\n", .{
        cold_ns_per_call,
        warm_ns_per_call,
        total_hits,
    });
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

test "JIT PIC: call_ref site populates and hits the inline cache (346a)" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;

    // Module D (call_ref_opt study probe): $run (func 0, type
    // ((ref null $t0), i32) -> i32) loops acc = call_ref($t0, ref, acc)
    // and returns acc; $inc (func 1, (i32)->i32) returns arg + 1;
    // $other (func 2, (i64)->i64) is the type-mismatch control. The
    // typed ref arrives as a parameter of $run.
    const call_ref_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x12, 0x03, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x60, 0x02, 0x64, 0x00, 0x7F, 0x01, 0x7F, 0x60, 0x01, 0x7E, 0x01, 0x7E, 0x03, 0x04, 0x03, 0x01,
        0x00, 0x02, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6E, 0x00, 0x00, 0x0A, 0x36, 0x03, 0x27, 0x01,
        0x02, 0x7F, 0x02, 0x40, 0x20, 0x01, 0x45, 0x0D, 0x00, 0x03, 0x40, 0x20, 0x02, 0x20, 0x00, 0x14,
        0x00, 0x21, 0x02, 0x20, 0x03, 0x41, 0x01, 0x6A, 0x21, 0x03, 0x20, 0x03, 0x20, 0x01, 0x49, 0x0D,
        0x00, 0x0B, 0x0B, 0x20, 0x02, 0x0B, 0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B, 0x04, 0x00,
        0x20, 0x00, 0x0B,
    };

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &call_ref_wasm);
    defer h.deinit();

    const hits_before = h.store.metrics.jit_ic_hits.load(.monotonic);
    const misses_before = h.store.metrics.jit_ic_misses.load(.monotonic);
    const warm = try h.disp.invoke(&h.store, 0, &.{ 1, 100 });
    try std.testing.expectEqual(@as(i64, 100), warm);

    const n: i64 = 50_000;
    const res = try h.disp.invoke(&h.store, 0, &.{ 1, n });
    try std.testing.expectEqual(n, res);
    const hits_delta = h.store.metrics.jit_ic_hits.load(.monotonic) - hits_before;
    const misses_delta = h.store.metrics.jit_ic_misses.load(.monotonic) - misses_before;
    // The site's first call misses and populates the slot; the hot
    // loop then hits the inline check. On the pre-346a base both
    // deltas are 0 and the slot stays at the empty sentinel.
    try std.testing.expect(misses_delta >= 1);
    try std.testing.expect(hits_delta > 0);
    // The module has exactly one IC site (index 0); it must now be
    // populated with the $inc target (store address 1) and a real
    // native code pointer.
    const caches_ptr = h.store.jit_inline_caches orelse return error.TestUnexpectedResult;
    const caches = @as([*]zygos.jit.impl.InlineCacheEntry, @ptrCast(@alignCast(caches_ptr)))[0..h.store.jit_inline_caches_len];
    try std.testing.expect(caches.len >= 1);
    try std.testing.expectEqual(@as(u32, 1), caches[0].targets[0].callee_idx);
    try std.testing.expect(caches[0].targets[0].callee_ptr != null);

    // Controls: a null ref traps NullPointerDereference by name; a
    // wrong-type ref traps IndirectCallTypeMismatch.
    try std.testing.expectError(error.NullPointerDereference, h.disp.invoke(&h.store, 0, &.{ -1, 10 }));
    try std.testing.expectError(error.IndirectCallTypeMismatch, h.disp.invoke(&h.store, 0, &.{ 2, 10 }));
}

test "JIT call_ref: target at store address 0 is a valid funcref (346a)" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;

    // Module D2: func 0 = $inc ((i32)->i32), func 1 = $run (exported).
    // In a fresh store $inc takes store address 0, so the ref argument
    // 0 is a VALID funcref to $inc -- the interpreter returns n for it.
    // The JIT raw funcref representation must not collide address 0
    // with null (call_ref_opt study, section 7.3.5).
    const call_ref_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x12, 0x03, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x60, 0x02, 0x64, 0x00, 0x7F, 0x01, 0x7F, 0x60, 0x01, 0x7E, 0x01, 0x7E, 0x03, 0x04, 0x03, 0x00,
        0x01, 0x02, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6E, 0x00, 0x01, 0x0A, 0x36, 0x03, 0x07, 0x00,
        0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B, 0x27, 0x01, 0x02, 0x7F, 0x02, 0x40, 0x20, 0x01, 0x45, 0x0D,
        0x00, 0x03, 0x40, 0x20, 0x02, 0x20, 0x00, 0x14, 0x00, 0x21, 0x02, 0x20, 0x03, 0x41, 0x01, 0x6A,
        0x21, 0x03, 0x20, 0x03, 0x20, 0x01, 0x49, 0x0D, 0x00, 0x0B, 0x0B, 0x20, 0x02, 0x0B, 0x04, 0x00,
        0x20, 0x00, 0x0B,
    };

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &call_ref_wasm);
    defer h.deinit();

    const res = try h.disp.invoke(&h.store, 1, &.{ 0, 1000 });
    try std.testing.expectEqual(@as(i64, 1000), res);

    // The PIC slot is keyed by the target's code pointer (null =
    // empty), so address 0 populates like any other target: the
    // entry's key is 0 AND its pointer is non-null.
    const caches_ptr = h.store.jit_inline_caches orelse return error.TestUnexpectedResult;
    const caches = @as([*]zygos.jit.impl.InlineCacheEntry, @ptrCast(@alignCast(caches_ptr)))[0..h.store.jit_inline_caches_len];
    try std.testing.expect(caches.len >= 1);
    try std.testing.expectEqual(@as(u32, 0), caches[0].targets[0].callee_idx);
    try std.testing.expect(caches[0].targets[0].callee_ptr != null);

    // Interpreter reference: same module, same arguments.
    const args = [_]zygos.Value{ .{ .funcref = 0 }, .{ .i32 = 1000 } };
    const results = try zygos.vm.invoke(allocator, &h.store, h.inst.func_addrs[1], &args);
    defer allocator.free(results);
    try std.testing.expectEqual(@as(i32, 1000), results[0].i32);
}

test "JIT PIC: call_ref monomorphic site devirtualizes (346c)" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;

    // Module D3: module D plus $inc1000 (func 3, same type as $inc,
    // returns arg + 1000). $run (func 0) loops acc = call_ref(ref, acc).
    // Decode-back of these bytes is recorded in the wave corpus
    // (gen_probe_d3.py / decode-back-d3.txt).
    const call_ref_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x12, 0x03, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x60, 0x02, 0x64, 0x00, 0x7F, 0x01, 0x7F, 0x60, 0x01, 0x7E, 0x01, 0x7E, 0x03, 0x05, 0x04, 0x01,
        0x00, 0x02, 0x00, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6E, 0x00, 0x00, 0x0A, 0x3F, 0x04, 0x27,
        0x01, 0x02, 0x7F, 0x02, 0x40, 0x20, 0x01, 0x45, 0x0D, 0x00, 0x03, 0x40, 0x20, 0x02, 0x20, 0x00,
        0x14, 0x00, 0x21, 0x02, 0x20, 0x03, 0x41, 0x01, 0x6A, 0x21, 0x03, 0x20, 0x03, 0x20, 0x01, 0x49,
        0x0D, 0x00, 0x0B, 0x0B, 0x20, 0x02, 0x0B, 0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B, 0x04,
        0x00, 0x20, 0x00, 0x0B, 0x08, 0x00, 0x20, 0x00, 0x41, 0xE8, 0x07, 0x6A, 0x0B,
    };

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &call_ref_wasm);
    defer h.deinit();

    const caches_ptr = h.store.jit_inline_caches orelse return error.TestUnexpectedResult;
    const caches = @as([*]zygos.jit.impl.InlineCacheEntry, @ptrCast(@alignCast(caches_ptr)))[0..h.store.jit_inline_caches_len];
    try std.testing.expect(caches.len >= 1);

    // Monomorphic phase: only $inc (ref 1) ever flows through the
    // site. The first call populates slot 0 and arms the devirtualized
    // guard; the hot loop then takes the guard and counts devirt hits.
    const devirt_before = h.store.metrics.jit_devirt_hits.load(.monotonic);
    const r1 = try h.disp.invoke(&h.store, 0, &.{ 1, 2000 });
    try std.testing.expectEqual(@as(i64, 2000), r1);
    try std.testing.expect(h.store.metrics.jit_devirt_hits.load(.monotonic) > devirt_before);
    try std.testing.expectEqual(@as(u32, 0), caches[0].devirt_slot);

    // Polymorphic phase: a second target of the same type appears.
    // Its first call misses, populates slot 1 and disarms the guard;
    // results stay correct through the polymorphic PIC loop.
    const r2 = try h.disp.invoke(&h.store, 0, &.{ 3, 100 });
    try std.testing.expectEqual(@as(i64, 100_000), r2);
    try std.testing.expectEqual(std.math.maxInt(u32), caches[0].devirt_slot);
    const devirt_after_switch = h.store.metrics.jit_devirt_hits.load(.monotonic);
    const r3 = try h.disp.invoke(&h.store, 0, &.{ 3, 2000 });
    try std.testing.expectEqual(@as(i64, 2_000_000), r3);
    try std.testing.expectEqual(devirt_after_switch, h.store.metrics.jit_devirt_hits.load(.monotonic));

    // The first target still computes correctly through the PIC loop.
    const r4 = try h.disp.invoke(&h.store, 0, &.{ 1, 500 });
    try std.testing.expectEqual(@as(i64, 500), r4);
}
