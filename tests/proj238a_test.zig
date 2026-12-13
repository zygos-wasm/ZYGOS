// Project 238a tests: the escape-analysis verdict write-back, the consumer
// pass (scalarization of non-escaping structs), and its proofs.
const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const module = zygos.module;
const types = zygos.types;

fn freeCompilation(allocator: std.mem.Allocator, res: anytype) void {
    allocator.free(res.code);
    zygos.jit_impl.freeDeoptMetadata(&res.deopt_metadata);
    res.call_patches.deinit();
    allocator.free(res.exception_table);
    zygos.gc.gc_statepoints.freeSites(allocator, res.gc_statepoints);
    allocator.free(res.gc_root_locations);
}

/// Compiles a module function through the production optimizing tier and
/// executes the generated code natively against `store`. The function must
/// have type () -> i32.
fn compileAndRunI32(allocator: std.mem.Allocator, store: *zygos.Store, mod: *module.Module, func_idx: u32) !i32 {
    const ft = mod.types[mod.functions[func_idx]].def.func;
    var res = try zygos.jit.compileFunctionJit(allocator, ft, mod.codes[func_idx], 0, .optimizing, false, mod, false);
    defer freeCompilation(allocator, &res);

    var mem = try zygos.jit_impl.JitMemory.alloc(allocator, res.code.len);
    defer mem.deinit();
    _ = try mem.writeCode(res.code);
    try mem.protectAndFlush();
    if (mem.interpreter_fallback) return error.JitInterpreterFallback;

    var ctx = std.mem.zeroes(zygos.jit_impl.JitContext);
    ctx.store = store;
    const fn_ptr: *const fn (*zygos.jit_impl.JitContext) callconv(.c) i64 = @ptrCast(@alignCast(mem.ptr));
    return @truncate(fn_ptr(&ctx));
}

fn gen0Allocs(store: *zygos.Store) usize {
    return @atomicLoad(usize, &store.gc_heap.gen0_allocs, .seq_cst);
}

// ---------------------------------------------------------------------------
// Checkpoint zero: prove the introspection used by the discriminating test.
// GcHeap.gen0_allocs must advance by exactly one per allocStruct/allocArray,
// both at the heap API level and on the JIT-executed path. The JIT functions
// below allocate objects that can never be promoted by the 238a consumer
// (reference fields, objects stored into other objects, arrays), so the
// expected deltas hold with the consumer on or off.
// ---------------------------------------------------------------------------

test "Project 238a - checkpoint zero: gen0_allocs counts one per heap allocation" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    // Heap API level.
    {
        var store = zygos.Store.init(allocator);
        defer store.deinit();
        const heap = &store.gc_heap;
        const before = @atomicLoad(usize, &heap.gen0_allocs, .seq_cst);
        var fields = [_]types.Value{ .{ .i32 = 1 }, .{ .i32 = 2 } };
        for (0..4) |_| {
            _ = try heap.allocStruct(0, &fields);
        }
        for (0..3) |_| {
            _ = try heap.allocArray(0, 5, .{ .i32 = 7 });
        }
        const after = @atomicLoad(usize, &heap.gen0_allocs, .seq_cst);
        try std.testing.expectEqual(@as(usize, 7), after - before);
    }

    // JIT-executed path.
    var inner_fields = [_]types.FieldType{
        .{ .storage = .{ .val = .i32 }, .mutable = true },
        .{ .storage = .{ .val = .i32 }, .mutable = true },
    };
    var outer_fields = [_]types.FieldType{
        .{ .storage = .{ .val = .structref }, .mutable = true },
        .{ .storage = .{ .val = .i32 }, .mutable = true },
    };
    var mod_types = [_]types.CompositeType{
        .{ .def = .{ .struct_type = .{ .fields = &inner_fields } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .struct_type = .{ .fields = &outer_fields } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .array = .{ .element = .{ .storage = .{ .val = .i32 }, .mutable = true } } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{.i32} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };

    // Four struct.news: two scalar inners, each stored into a reference
    // field of an outer struct; the outers have a reference field. Reads
    // inner.a (3) + outer1.y (5) + outer2.y (9) = 17.
    const struct_code = [_]u8{
        0x41, 0x03, 0x41, 0x04, 0xFB, 0x00, 0x00, 0x21, 0x00, // inner2 -> local 0
        0x41, 0x01, 0x41, 0x02, 0xFB, 0x00, 0x00, // inner1
        0x41, 0x05, 0xFB, 0x00, 0x01, 0x21, 0x01, // outer1 -> local 1
        0x20, 0x00, 0x41, 0x09, 0xFB, 0x00, 0x01, 0x21, 0x02, // outer2 -> local 2
        0x20, 0x00, 0xFB, 0x02, 0x00, 0x00, // inner2.a
        0x20, 0x01, 0xFB, 0x02, 0x01, 0x01, // outer1.y
        0x6A,
        0x20, 0x02, 0xFB, 0x02, 0x01, 0x01, // outer2.y
        0x6A, 0x0B,
    };
    // Two array.news; returns len(a1) + len(a2) = 3 + 4 = 7.
    const array_code = [_]u8{
        0x41, 0x07, 0x41, 0x03, 0xFB, 0x10, 0x02, 0x21, 0x00, // a1 -> local 0
        0x41, 0x09, 0x41, 0x04, 0xFB, 0x10, 0x02, 0x21, 0x01, // a2 -> local 1
        0x20, 0x00, 0xFB, 0x17, // array.len a1
        0x20, 0x01, 0xFB, 0x17, // array.len a2
        0x6A, 0x0B,
    };

    var struct_locals = [_]module.Locals{.{ .count = 3, .type = .structref }};
    var array_locals = [_]module.Locals{.{ .count = 2, .type = .arrayref }};
    var functions = [_]u32{ 3, 3 };
    var codes = [_]module.FuncBody{
        .{ .locals = &struct_locals, .code = &struct_code },
        .{ .locals = &array_locals, .code = &array_code },
    };
    var mod = module.Module{
        .allocator = allocator,
        .types = &mod_types,
        .functions = &functions,
        .codes = &codes,
    };

    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const before_structs = gen0Allocs(&store);
    const struct_result = try compileAndRunI32(allocator, &store, &mod, 0);
    try std.testing.expectEqual(@as(i32, 17), struct_result);
    try std.testing.expectEqual(@as(usize, 4), gen0Allocs(&store) - before_structs);

    const before_arrays = gen0Allocs(&store);
    const array_result = try compileAndRunI32(allocator, &store, &mod, 1);
    try std.testing.expectEqual(@as(i32, 7), array_result);
    try std.testing.expectEqual(@as(usize, 2), gen0Allocs(&store) - before_arrays);
}

// ---------------------------------------------------------------------------
// Verdict write-back (design section 0 / 6e): after performEscapeAnalysis,
// the escapes flag on the struct_new instruction itself must carry the
// verdict -- false for a non-escaping allocation, true for an escaping one.
// ---------------------------------------------------------------------------

fn ssaEscapeVerdict(allocator: std.mem.Allocator, mod: *module.Module, func_idx: u32) !bool {
    const ft = mod.types[mod.functions[func_idx]].def.func;
    var cfg = try zygos.jit.buildCfg(allocator, ft, mod.codes[func_idx], false, mod, false);
    defer cfg.deinit();
    var ssa_graph = try zygos.jit.ssa.toSsa(allocator, &cfg, 0);
    defer ssa_graph.deinit();
    try ssa_graph.performEscapeAnalysis(allocator);
    for (ssa_graph.blocks.items) |block| {
        for (block.instructions.items) |inst| {
            if (inst.op == .other and inst.original_op == .struct_new) return inst.escapes;
        }
    }
    return error.StructNewNotFound;
}

test "Project 238a - escape verdict is persisted on the allocation instruction" {
    const allocator = std.testing.allocator;

    var fields = [_]types.FieldType{
        .{ .storage = .{ .val = .i32 }, .mutable = true },
        .{ .storage = .{ .val = .i32 }, .mutable = true },
    };
    var mod_types = [_]types.CompositeType{
        .{ .def = .{ .struct_type = .{ .fields = &fields } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{.i32} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &.{.structref}, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{.structref} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };

    // Non-escaping: fields are read back and a scalar is returned.
    const code_local = [_]u8{ 0x41, 0x0A, 0x41, 0x14, 0xFB, 0x00, 0x00, 0xFB, 0x02, 0x00, 0x00, 0x0B };
    // Escaping: the object is passed as a call argument.
    const code_call = [_]u8{ 0x41, 0x0A, 0x41, 0x14, 0xFB, 0x00, 0x00, 0x10, 0x01, 0x41, 0x00, 0x0B };
    // Escaping: the object itself is returned.
    const code_ret = [_]u8{ 0x41, 0x0A, 0x41, 0x14, 0xFB, 0x00, 0x00, 0x0B };
    const code_callee = [_]u8{0x0B};

    var functions = [_]u32{ 1, 2, 1, 3 };
    var codes = [_]module.FuncBody{
        .{ .locals = &.{}, .code = &code_local },
        .{ .locals = &.{}, .code = &code_callee },
        .{ .locals = &.{}, .code = &code_call },
        .{ .locals = &.{}, .code = &code_ret },
    };
    var mod = module.Module{
        .allocator = allocator,
        .types = &mod_types,
        .functions = &functions,
        .codes = &codes,
    };

    try std.testing.expectEqual(false, try ssaEscapeVerdict(allocator, &mod, 0));
    try std.testing.expectEqual(true, try ssaEscapeVerdict(allocator, &mod, 2));
    try std.testing.expectEqual(true, try ssaEscapeVerdict(allocator, &mod, 3));
}

// ---------------------------------------------------------------------------
// Scalarization rewrite at the SSA level: a struct_set advances the field
// version and a later struct_get reads the new version. This shape (write
// then read of the same object) cannot be expressed in bytecode without
// routing the object through a local, which the v1 whitelist refuses, so
// it is proven here on a hand-built SSA graph taken through fromSsa.
// ---------------------------------------------------------------------------

test "Project 238a - scalarization rewrites set and get to field versions" {
    const allocator = std.testing.allocator;
    const ssa = zygos.jit.ssa;

    var fields = [_]types.FieldType{
        .{ .storage = .{ .val = .i32 }, .mutable = true },
        .{ .storage = .{ .val = .i32 }, .mutable = true },
        .{ .storage = .{ .val = .i32 }, .mutable = true },
        .{ .storage = .{ .val = .i32 }, .mutable = true },
    };
    var mod_types = [_]types.CompositeType{
        .{ .def = .{ .struct_type = .{ .fields = &fields } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var mod = module.Module{
        .allocator = allocator,
        .types = &mod_types,
    };

    var graph = ssa.SsaIr.init(allocator);
    defer graph.deinit();
    const blk = try graph.createBlock();
    try graph.extra_args.appendSlice(allocator, &.{ 2, 3 });

    const val = struct {
        fn v(id: u32) ssa.SsaValue {
            return .{ .id = id, .ty = .i32 };
        }
        fn opnd(id: u32) ssa.CompactIrOperand {
            return .{ .tag = 1, .val = id };
        }
    };
    // v0..v3 = 10, 20, 30, 40 (field values)
    for (0..4) |i| {
        try blk.instructions.append(blk.allocator, .{
            .op = .constant,
            .dst = val.v(@intCast(i)),
            .imm = 10 * (i + 1),
        });
    }
    // v4 = struct.new 0 (v0, v1, v2, v3); fields 2.. live in extra_args.
    try blk.instructions.append(blk.allocator, .{
        .op = .other,
        .original_op = .struct_new,
        .dst = val.v(4),
        .args = .{ val.v(0), val.v(1), null },
        .orig_dst = val.opnd(4),
        .orig_src1 = val.opnd(0),
        .orig_src2 = val.opnd(1),
        .orig_extra = 0,
        .orig_alignment = 4,
        .orig_arg_start = 0,
        .orig_arg_len = 2,
    });
    // v5 = 99
    try blk.instructions.append(blk.allocator, .{
        .op = .constant,
        .dst = val.v(5),
        .imm = 99,
    });
    // struct.set 0 2 (v4, v5)
    try blk.instructions.append(blk.allocator, .{
        .op = .other,
        .original_op = .struct_set,
        .args = .{ val.v(4), val.v(5), null },
        .orig_src1 = val.opnd(4),
        .orig_src2 = val.opnd(5),
        .orig_extra = 2,
        .orig_alignment = 0,
    });
    // v6 = struct.get 0 2 (v4)
    try blk.instructions.append(blk.allocator, .{
        .op = .other,
        .original_op = .struct_get,
        .dst = val.v(6),
        .args = .{ val.v(4), null, null },
        .orig_dst = val.opnd(6),
        .orig_src1 = val.opnd(4),
        .orig_extra = 2,
        .orig_alignment = 0,
    });
    // ret v6
    try blk.instructions.append(blk.allocator, .{
        .op = .other,
        .original_op = .ret,
        .args = .{ val.v(6), null, null },
        .orig_src1 = val.opnd(6),
    });

    try graph.performEscapeAnalysis(allocator);
    try std.testing.expectEqual(false, blk.instructions.items[4].escapes);

    try graph.performScalarization(allocator, &mod);

    const res = try ssa.fromSsa(allocator, &graph);
    const cfg_ptr: *zygos.jit.impl.ControlFlowGraph = @ptrCast(@alignCast(res));
    defer {
        cfg_ptr.deinit();
        allocator.destroy(cfg_ptr);
    }

    var saw_alloc_mov = false;
    var saw_get_mov = false;
    for (cfg_ptr.blocks.items) |block| {
        for (block.instructions.items) |instr| {
            // No GC operation of the promoted web survives the rewrite.
            try std.testing.expect(instr.op != .struct_new and instr.op != .struct_set and instr.op != .struct_get);
            if (instr.op == .mov and instr.dst == .vreg and instr.dst.vreg == 4 and instr.src1 == .vreg and instr.src1.vreg == 0) {
                saw_alloc_mov = true;
            }
            // The get reads the version written by the set (v5), not the
            // version the field was created with (v2).
            if (instr.op == .mov and instr.dst == .vreg and instr.dst.vreg == 6 and instr.src1 == .vreg and instr.src1.vreg == 5) {
                saw_get_mov = true;
            }
        }
    }
    try std.testing.expect(saw_alloc_mov);
    try std.testing.expect(saw_get_mov);
}

// ---------------------------------------------------------------------------
// Discriminating test (design 6b): a scalar struct with four fields (the
// extra_args path) is created, written and read inside one block. With
// the consumer on, it never reaches the heap; with the consumer off, it
// does. Execution goes through the production optimizing tier.
// ---------------------------------------------------------------------------

test "Project 238a - discriminating: promoted struct skips the heap only when the consumer is on" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const promotion = &zygos.jit.ssa.scalarize.promotion_enabled;

    var fields = [_]types.FieldType{
        .{ .storage = .{ .val = .i32 }, .mutable = true },
        .{ .storage = .{ .val = .i32 }, .mutable = true },
        .{ .storage = .{ .val = .i32 }, .mutable = true },
        .{ .storage = .{ .val = .i32 }, .mutable = true },
    };
    var mod_types = [_]types.CompositeType{
        .{ .def = .{ .struct_type = .{ .fields = &fields } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{.i32} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    // Three four-field structs in one block: the first is read (f2), the
    // second is written (f1 = 99) as its last use, the third is read (f0).
    // Returns 30 + 5 = 35.
    const code = [_]u8{
        0x41, 0x0A, 0x41, 0x14, 0x41, 0x1E, 0x41, 0x28, 0xFB, 0x00, 0x00, // obj1
        0xFB, 0x02, 0x00, 0x02, // get f2 -> 30
        0x41, 0x01, 0x41, 0x02, 0x41, 0x03, 0x41, 0x04, 0xFB, 0x00, 0x00, // obj2
        0x41, 0x63, 0xFB, 0x05, 0x00, 0x01, // set f1 = 99
        0x41, 0x05, 0x41, 0x06, 0x41, 0x07, 0x41, 0x08, 0xFB, 0x00, 0x00, // obj3
        0xFB, 0x02, 0x00, 0x00, // get f0 -> 5
        0x6A, 0x0B,
    };
    // struct_new_default: reads a default field (0) ...
    const code_default_get = [_]u8{ 0xFB, 0x01, 0x00, 0xFB, 0x02, 0x00, 0x02, 0x0B };
    // ... and a default object whose only use is a write.
    const code_default_set = [_]u8{ 0xFB, 0x01, 0x00, 0x41, 0x07, 0xFB, 0x05, 0x00, 0x03, 0x41, 0x2A, 0x0B };

    var functions = [_]u32{ 1, 1, 1 };
    var codes = [_]module.FuncBody{
        .{ .locals = &.{}, .code = &code },
        .{ .locals = &.{}, .code = &code_default_get },
        .{ .locals = &.{}, .code = &code_default_set },
    };
    var mod = module.Module{
        .allocator = allocator,
        .types = &mod_types,
        .functions = &functions,
        .codes = &codes,
    };

    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    // Consumer ON (the production default): nothing reaches the heap.
    promotion.store(true, .seq_cst);
    var before = gen0Allocs(&store);
    try std.testing.expectEqual(@as(i32, 35), try compileAndRunI32(allocator, &store, &mod, 0));
    try std.testing.expectEqual(@as(usize, 0), gen0Allocs(&store) - before);
    before = gen0Allocs(&store);
    try std.testing.expectEqual(@as(i32, 0), try compileAndRunI32(allocator, &store, &mod, 1));
    try std.testing.expectEqual(@as(usize, 0), gen0Allocs(&store) - before);
    before = gen0Allocs(&store);
    try std.testing.expectEqual(@as(i32, 42), try compileAndRunI32(allocator, &store, &mod, 2));
    try std.testing.expectEqual(@as(usize, 0), gen0Allocs(&store) - before);

    // Consumer OFF: the same functions allocate every struct on the heap.
    promotion.store(false, .seq_cst);
    defer promotion.store(true, .seq_cst);
    before = gen0Allocs(&store);
    try std.testing.expectEqual(@as(i32, 35), try compileAndRunI32(allocator, &store, &mod, 0));
    try std.testing.expectEqual(@as(usize, 3), gen0Allocs(&store) - before);
    before = gen0Allocs(&store);
    try std.testing.expectEqual(@as(i32, 0), try compileAndRunI32(allocator, &store, &mod, 1));
    try std.testing.expectEqual(@as(usize, 1), gen0Allocs(&store) - before);
}

// ---------------------------------------------------------------------------
// Negative tests (design 6c): shapes outside the v1 scope keep allocating
// on the heap with the consumer on, and keep working.
// ---------------------------------------------------------------------------

test "Project 238a - negatives: escaping, reference-field, cross-block and nested structs stay on the heap" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    zygos.jit.ssa.scalarize.promotion_enabled.store(true, .seq_cst);

    var quad_fields = [_]types.FieldType{
        .{ .storage = .{ .val = .i32 }, .mutable = true },
        .{ .storage = .{ .val = .i32 }, .mutable = true },
        .{ .storage = .{ .val = .i32 }, .mutable = true },
        .{ .storage = .{ .val = .i32 }, .mutable = true },
    };
    var ref_holder_fields = [_]types.FieldType{
        .{ .storage = .{ .val = .structref }, .mutable = true },
        .{ .storage = .{ .val = .i32 }, .mutable = true },
    };
    var holder_fields = [_]types.FieldType{
        .{ .storage = .{ .val = .structref }, .mutable = true },
    };
    var mod_types = [_]types.CompositeType{
        .{ .def = .{ .struct_type = .{ .fields = &quad_fields } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .struct_type = .{ .fields = &ref_holder_fields } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .struct_type = .{ .fields = &holder_fields } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{.i32} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{.structref} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };

    // (i) The struct is returned: it escapes.
    const code_return = [_]u8{ 0x41, 0x0A, 0x41, 0x14, 0x41, 0x1E, 0x41, 0x28, 0xFB, 0x00, 0x00, 0x0B };
    // (ii)+(iv) A scalar struct stored into a reference field of another
    // struct: the outer has a reference field, the inner is nested. Both
    // allocate; the read of the outer scalar field returns 7.
    const code_nested = [_]u8{
        0x41, 0x01, 0x41, 0x02, 0x41, 0x03, 0x41, 0x04, 0xFB, 0x00, 0x00, // inner quad
        0x41, 0x07, 0xFB, 0x00, 0x01, // outer ref-holder
        0xFB, 0x02, 0x01, 0x01, // get outer.y -> 7
        0x0B,
    };
    // (iii) Created in the entry block, read after an if merge: the web
    // crosses blocks, so v1 refuses. Returns f0 = 10.
    const code_cross = [_]u8{
        0x41, 0x0A, 0x41, 0x14, 0x41, 0x1E, 0x41, 0x28, 0xFB, 0x00, 0x00, // obj
        0x41, 0x01, 0x04, 0x40, 0x0B, // if (empty) ... end
        0xFB, 0x02, 0x00, 0x00, // get f0 -> 10
        0x0B,
    };
    // (iv) The nested struct read back out of its holder: two heap
    // allocations, and the inner field read returns 30.
    const code_readback = [_]u8{
        0x41, 0x0A, 0x41, 0x14, 0x41, 0x1E, 0x41, 0x28, 0xFB, 0x00, 0x00, // inner quad
        0xFB, 0x00, 0x02, // holder
        0xFB, 0x02, 0x02, 0x00, // get holder.ref
        0xFB, 0x02, 0x00, 0x02, // get quad.f2 -> 30
        0x0B,
    };

    var functions = [_]u32{ 4, 3, 3, 3 };
    var codes = [_]module.FuncBody{
        .{ .locals = &.{}, .code = &code_return },
        .{ .locals = &.{}, .code = &code_nested },
        .{ .locals = &.{}, .code = &code_cross },
        .{ .locals = &.{}, .code = &code_readback },
    };
    var mod = module.Module{
        .allocator = allocator,
        .types = &mod_types,
        .functions = &functions,
        .codes = &codes,
    };

    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    var before = gen0Allocs(&store);
    _ = try compileAndRunI32(allocator, &store, &mod, 0);
    try std.testing.expectEqual(@as(usize, 1), gen0Allocs(&store) - before);

    before = gen0Allocs(&store);
    try std.testing.expectEqual(@as(i32, 7), try compileAndRunI32(allocator, &store, &mod, 1));
    try std.testing.expectEqual(@as(usize, 2), gen0Allocs(&store) - before);

    before = gen0Allocs(&store);
    try std.testing.expectEqual(@as(i32, 10), try compileAndRunI32(allocator, &store, &mod, 2));
    try std.testing.expectEqual(@as(usize, 1), gen0Allocs(&store) - before);

    before = gen0Allocs(&store);
    try std.testing.expectEqual(@as(i32, 30), try compileAndRunI32(allocator, &store, &mod, 3));
    try std.testing.expectEqual(@as(usize, 2), gen0Allocs(&store) - before);
}

// ---------------------------------------------------------------------------
// GC pressure (design 6d): a promoted scalar struct stays live (on the
// operand stack) while twenty unrelated allocations force real
// collections through the heap hook. Its fields are plain scalars after
// promotion, so no root can be lost; the value read back after the
// collections must be exact, and only the twenty forcing allocations may
// be counted. The forcing allocations are dropped arrays: nothing on
// the heap is used after a collection point, which is exactly the
// property the promoted object no longer needs.
// ---------------------------------------------------------------------------

const PressureCtx = struct {
    store: *zygos.Store,

    fn collect(ctx: ?*anyopaque) zygos.WasmError!void {
        const self: *PressureCtx = @ptrCast(@alignCast(ctx orelse return));
        try self.store.gc_heap.collectGarbage(&.{});
    }
};

test "Project 238a - GC pressure: promoted fields survive collections forced by other allocations" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    zygos.jit.ssa.scalarize.promotion_enabled.store(true, .seq_cst);

    var fields = [_]types.FieldType{
        .{ .storage = .{ .val = .i32 }, .mutable = true },
        .{ .storage = .{ .val = .i32 }, .mutable = true },
        .{ .storage = .{ .val = .i32 }, .mutable = true },
        .{ .storage = .{ .val = .i32 }, .mutable = true },
    };
    var mod_types = [_]types.CompositeType{
        .{ .def = .{ .struct_type = .{ .fields = &fields } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .array = .{ .element = .{ .storage = .{ .val = .i32 }, .mutable = true } } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{.i32} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };

    // objP = Quad(10, 20, 30, 40) stays on the stack; twenty array
    // allocations run above it, their lengths accumulated into an i32
    // local (a real use, so no pass can drop the allocations). The
    // nursery is sized so no collection fires during that phase: every
    // array is consumed by array.len right after its birth, and a
    // collection at a birth point would sweep the newborn (the JIT
    // roots machinery is not wired in this runtime, so a heap object
    // held only by JIT code is not a root -- the hazard design section 4
    // documents). One final dropped allocation then crosses the
    // nursery limit: the collection fires at its birth, when everything
    // on the heap is already garbage, and only then is objP.f2 read.
    // The result 240 = 210 (sum of lengths) + 30 proves the promoted
    // field read back exactly after a real collection.
    var code: [11 + 20 * 12 + 6 + 9]u8 = undefined;
    var pos: usize = 0;
    const head = [_]u8{ 0x41, 0x0A, 0x41, 0x14, 0x41, 0x1E, 0x41, 0x28, 0xFB, 0x00, 0x00 };
    @memcpy(code[pos..][0..head.len], &head);
    pos += head.len;
    for (1..21) |k| {
        const forcing = [_]u8{ 0x41, @intCast(k), 0xFB, 0x11, 0x01, 0xFB, 0x17, 0x20, 0x00, 0x6A, 0x21, 0x00 };
        @memcpy(code[pos..][0..forcing.len], &forcing);
        pos += forcing.len;
    }
    const trigger = [_]u8{ 0x41, 0x01, 0xFB, 0x11, 0x01, 0x1A }; // i32.const 1; array.new_default 1; drop
    @memcpy(code[pos..][0..trigger.len], &trigger);
    pos += trigger.len;
    const tail = [_]u8{ 0xFB, 0x02, 0x00, 0x02, 0x20, 0x00, 0x6A, 0x0B }; // get objP.f2; local.get 0; i32.add; end
    @memcpy(code[pos..][0..tail.len], &tail);
    pos += tail.len;

    var functions = [_]u32{2};
    var pressure_locals = [_]module.Locals{.{ .count = 1, .type = .i32 }};
    var codes = [_]module.FuncBody{
        .{ .locals = &pressure_locals, .code = code[0..pos] },
    };
    var mod = module.Module{
        .allocator = allocator,
        .types = &mod_types,
        .functions = &functions,
        .codes = &codes,
    };

    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    // Run A, no collection hook and the default nursery: the exact
    // allocation count of the whole function is the twenty arrays plus
    // the trigger. The promoted struct contributes zero.
    var before = gen0Allocs(&store);
    try std.testing.expectEqual(@as(i32, 240), try compileAndRunI32(allocator, &store, &mod, 0));
    try std.testing.expectEqual(@as(usize, 21), gen0Allocs(&store) - before);

    // Run B: the nursery holds the twenty used allocations; the
    // twenty-first (the dropped trigger) crosses the limit and collects
    // while the promoted struct is live. (gen0_allocs is reset by the
    // collector at every cycle, so no delta is asserted across a
    // collection; gc_count is the monotone witness.)
    @atomicStore(usize, &store.gc_heap.nursery_capacity, 21, .seq_cst);
    var pctx = PressureCtx{ .store = &store };
    store.gc_heap.collect_garbage_fn = PressureCtx.collect;
    store.gc_heap.collect_garbage_ctx = &pctx;
    defer {
        store.gc_heap.collect_garbage_fn = null;
        store.gc_heap.collect_garbage_ctx = null;
    }

    const gc_before = @atomicLoad(usize, &store.gc_heap.gc_count, .seq_cst);
    before = gen0Allocs(&store);
    const result = try compileAndRunI32(allocator, &store, &mod, 0);
    try std.testing.expectEqual(@as(i32, 240), result);
    try std.testing.expect(@atomicLoad(usize, &store.gc_heap.gc_count, .seq_cst) > gc_before);
}
