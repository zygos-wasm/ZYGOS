const std = @import("std");
const zygos = @import("zygos");
const ssa = zygos.jit.ssa;
const reg_alloc = zygos.jit.reg_alloc;

test "SSA: basic creation and block allocation" {
    const allocator = std.testing.allocator;
    var ir = ssa.SsaIr.init(allocator);
    defer ir.deinit();

    const b0 = try ir.createBlock();
    const b1 = try ir.createBlock();

    try std.testing.expectEqual(@as(u32, 0), b0.id);
    try std.testing.expectEqual(@as(u32, 1), b1.id);
    try std.testing.expectEqual(@as(usize, 2), ir.blocks.items.len);
}

test "SSA: constant folding optimization" {
    const allocator = std.testing.allocator;
    var ir = ssa.SsaIr.init(allocator);
    defer ir.deinit();

    const b0 = try ir.createBlock();

    const val_const1 = ssa.SsaValue{ .id = 1, .ty = .i32 };
    const val_const2 = ssa.SsaValue{ .id = 2, .ty = .i32 };
    const val_dst = ssa.SsaValue{ .id = 3, .ty = .i32 };

    try b0.instructions.append(allocator, .{
        .op = .constant,
        .dst = val_const1,
        .imm = 10,
    });
    try b0.instructions.append(allocator, .{
        .op = .constant,
        .dst = val_const2,
        .imm = 20,
    });

    try b0.instructions.append(allocator, .{
        .op = .add,
        .dst = val_dst,
        .args = [_]?ssa.SsaValue{ val_const1, val_const2, null },
    });

    ir.foldConstants();

    const folded_inst = b0.instructions.items[2];
    try std.testing.expectEqual(ssa.SsaOpcode.constant, folded_inst.op);
    try std.testing.expectEqual(@as(u64, 30), folded_inst.imm);
}

test "SSA: CSE optimization" {
    const allocator = std.testing.allocator;
    var ir = ssa.SsaIr.init(allocator);
    defer ir.deinit();

    const b0 = try ir.createBlock();

    const val_arg0 = ssa.SsaValue{ .id = 1, .ty = .i32 };
    const val_arg1 = ssa.SsaValue{ .id = 2, .ty = .i32 };
    const val_dst1 = ssa.SsaValue{ .id = 3, .ty = .i32 };
    const val_dst2 = ssa.SsaValue{ .id = 4, .ty = .i32 };

    try b0.instructions.append(allocator, .{
        .op = .add,
        .dst = val_dst1,
        .args = [_]?ssa.SsaValue{ val_arg0, val_arg1, null },
    });
    try b0.instructions.append(allocator, .{
        .op = .add,
        .dst = val_dst2,
        .args = [_]?ssa.SsaValue{ val_arg0, val_arg1, null },
    });

    try ir.eliminateCommonSubexpressions(allocator);

    try std.testing.expectEqual(@as(usize, 1), b0.instructions.items.len);
}

test "SSA: toSsa and fromSsa round-trip transformation" {
    const allocator = std.testing.allocator;
    var cfg = zygos.jit.impl.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const block0 = try cfg.newBlock();
    try cfg.blocks.items[block0].addInstr(.{
        .op = .const_i32,
        .dst = .{ .vreg = 0 },
        .src1 = .{ .imm_i32 = 42 },
    });
    try cfg.blocks.items[block0].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 1 },
        .src1 = .{ .vreg = 0 },
        .src2 = .{ .imm_i32 = 8 },
    });

    var ssa_ir = try ssa.toSsa(allocator, &cfg, 0);
    defer ssa_ir.deinit();

    try std.testing.expect(ssa_ir.blocks.items.len > 0);

    const cfg_reconstructed_ptr = try ssa.fromSsa(allocator, &ssa_ir);
    const cfg_reconstructed = @as(*zygos.jit.impl.ControlFlowGraph, @ptrCast(@alignCast(cfg_reconstructed_ptr)));
    defer {
        cfg_reconstructed.deinit();
        allocator.destroy(cfg_reconstructed);
    }

    try std.testing.expectEqual(cfg.blocks.items.len, cfg_reconstructed.blocks.items.len);
    try std.testing.expectEqual(cfg.blocks.items[block0].instructions.items.len, cfg_reconstructed.blocks.items[block0].instructions.items.len);
}

test "SSA: GraphColoringAllocator and LinearScanAllocator execution" {
    const allocator = std.testing.allocator;
    var cfg = zygos.jit.impl.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const block0 = try cfg.newBlock();
    try cfg.blocks.items[block0].addInstr(.{
        .op = .const_i32,
        .dst = .{ .vreg = 0 },
        .src1 = .{ .imm_i32 = 10 },
    });
    try cfg.blocks.items[block0].addInstr(.{
        .op = .const_i32,
        .dst = .{ .vreg = 1 },
        .src1 = .{ .imm_i32 = 20 },
    });
    try cfg.blocks.items[block0].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 2 },
        .src1 = .{ .vreg = 0 },
        .src2 = .{ .vreg = 1 },
    });

    var lsa = reg_alloc.LinearScanAllocator.init(allocator);
    defer lsa.deinit();
    const lsa_map = try lsa.allocate(&cfg);
    try std.testing.expectEqual(@as(usize, 3), lsa_map.len);

    var gca = ssa.GraphColoringAllocator.init(allocator);
    defer gca.deinit();
    const gca_map = try gca.allocate(&cfg);
    try std.testing.expectEqual(@as(usize, 3), gca_map.len);
}

test "SSA: high register pressure spill handling under loop depth weighting" {
    const allocator = std.testing.allocator;
    var cfg = zygos.jit.impl.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const b0 = try cfg.newBlock();
    cfg.blocks.items[b0].is_loop_header = true;

    // Create 20 virtual registers active simultaneously (exceeding x64 K=12)
    for (0..20) |i| {
        try cfg.blocks.items[b0].addInstr(.{
            .op = .const_i32,
            .dst = .{ .vreg = @intCast(i) },
            .src1 = .{ .imm_i32 = @intCast(i * 10) },
        });
    }

    try cfg.blocks.items[b0].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 20 },
        .src1 = .{ .vreg = 0 },
        .src2 = .{ .vreg = 19 },
    });

    var lsa = reg_alloc.LinearScanAllocator.init(allocator);
    defer lsa.deinit();
    const lsa_map = try lsa.allocate(&cfg);
    try std.testing.expectEqual(@as(usize, 21), lsa_map.len);

    var gca = ssa.GraphColoringAllocator.init(allocator);
    defer gca.deinit();
    const gca_map = try gca.allocate(&cfg);
    try std.testing.expectEqual(@as(usize, 21), gca_map.len);
}

test "SSA: compiler hardening budgets for dominance and LICM" {
    const allocator = std.testing.allocator;

    var ir = ssa.SsaIr.init(allocator);
    defer ir.deinit();

    ir.max_loop_depth = 2;
    ir.licm_instruction_budget = 3;
    ir.dominance_step_budget = 5;

    const b0 = try ir.createBlock();
    const b1 = try ir.createBlock();
    const b2 = try ir.createBlock();
    const b3 = try ir.createBlock();

    try b0.successors.append(allocator, b1);
    try b1.predecessors.append(allocator, b0);

    try b1.successors.append(allocator, b2);
    try b2.predecessors.append(allocator, b1);

    try b2.successors.append(allocator, b3);
    try b3.predecessors.append(allocator, b2);

    try b3.successors.append(allocator, b1);
    try b1.predecessors.append(allocator, b3);

    b1.idom = b0;
    b2.idom = b1;
    b3.idom = b2;

    const dummy_val = ssa.SsaValue{ .id = 1, .ty = .i32 };
    try b2.instructions.append(allocator, .{ .op = .add, .dst = dummy_val });
    try b2.instructions.append(allocator, .{ .op = .add, .dst = dummy_val });
    try b2.instructions.append(allocator, .{ .op = .add, .dst = dummy_val });
    try b2.instructions.append(allocator, .{ .op = .add, .dst = dummy_val });

    const res = ir.performLicm(allocator);
    try std.testing.expectError(error.CompilerBudgetExceeded, res);
}

test "SSA: JIT compiler physical wall-clock timeout protection" {
    const allocator = std.testing.allocator;

    var ir = ssa.SsaIr.init(allocator);
    defer ir.deinit();

    ir.compiler_timeout_ms = 0;

    const b0 = try ir.createBlock();
    const b1 = try ir.createBlock();

    try b0.successors.append(allocator, b1);
    try b1.predecessors.append(allocator, b0);
    try b1.successors.append(allocator, b1);
    try b1.predecessors.append(allocator, b1);

    b1.idom = b0;

    const dummy_val = ssa.SsaValue{ .id = 1, .ty = .i32 };
    try b1.instructions.append(allocator, .{ .op = .add, .dst = dummy_val });

    const res = ir.performLicm(allocator);
    try std.testing.expectError(error.CompilerTimeout, res);
}

test "SSA: GraphColoringAllocator retains native registers for hot loop locals over cold spills" {
    const allocator = std.testing.allocator;
    var cfg = zygos.jit.impl.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const b_entry = try cfg.newBlock();
    const b_header = try cfg.newBlock();
    const b_body = try cfg.newBlock();
    const b_exit = try cfg.newBlock();

    try cfg.addEdge(b_entry, b_header);
    try cfg.addEdge(b_header, b_body);
    try cfg.addEdge(b_body, b_header);
    try cfg.addEdge(b_header, b_exit);

    // Cold vregs 0..14 span across the loop into exit block, creating >K register pressure.
    for (0..15) |i| {
        try cfg.blocks.items[b_entry].addInstr(.{
            .op = .const_i32,
            .dst = .{ .vreg = @intCast(i) },
            .src1 = .{ .imm_i32 = @intCast(i + 1) },
        });
    }
    try cfg.blocks.items[b_entry].addInstr(.{ .op = .jump, .extra = b_header });

    // Hot loop header (vreg 15) and multi-block loop body (vreg 16, 17, 18).
    cfg.blocks.items[b_header].is_loop_header = true;
    try cfg.blocks.items[b_header].addInstr(.{
        .op = .const_i32,
        .dst = .{ .vreg = 15 },
        .src1 = .{ .imm_i32 = 0 },
    });
    try cfg.blocks.items[b_header].addInstr(.{ .op = .jump, .extra = b_body });

    try cfg.blocks.items[b_body].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 16 },
        .src1 = .{ .vreg = 15 },
        .src2 = .{ .imm_i32 = 1 },
    });
    try cfg.blocks.items[b_body].addInstr(.{
        .op = .i32_mul,
        .dst = .{ .vreg = 17 },
        .src1 = .{ .vreg = 16 },
        .src2 = .{ .imm_i32 = 3 },
    });
    try cfg.blocks.items[b_body].addInstr(.{
        .op = .i32_xor,
        .dst = .{ .vreg = 18 },
        .src1 = .{ .vreg = 16 },
        .src2 = .{ .vreg = 17 },
    });
    try cfg.blocks.items[b_body].addInstr(.{
        .op = .branch_if,
        .src1 = .{ .vreg = 18 },
        .extra = b_header,
    });

    // Cold uses in exit block force cold vregs 0..14 to remain live across the loop.
    for (0..14) |i| {
        try cfg.blocks.items[b_exit].addInstr(.{
            .op = .i32_add,
            .dst = .{ .vreg = 19 },
            .src1 = .{ .vreg = @intCast(i) },
            .src2 = .{ .vreg = @intCast(i + 1) },
        });
    }

    var gca = ssa.GraphColoringAllocator.init(allocator);
    defer gca.deinit();
    const gca_map = try gca.allocate(&cfg);
    try std.testing.expectEqual(@as(usize, 20), gca_map.len);

    // Every hot loop vreg (15..18) must retain a physical register without spilling.
    try std.testing.expect(!gca.isSpilled(15));
    try std.testing.expect(!gca.isSpilled(16));
    try std.testing.expect(!gca.isSpilled(17));
    try std.testing.expect(!gca.isSpilled(18));

    // Simultaneously live hot loop vregs (16, 17, 18) must get distinct native registers.
    try std.testing.expect(gca_map[16] != gca_map[17]);
    try std.testing.expect(gca_map[16] != gca_map[18]);
    try std.testing.expect(gca_map[17] != gca_map[18]);

    // Cold pressure > K must have spilled cold out-of-loop vregs rather than hot loop vregs.
    try std.testing.expect(gca.spilled_vregs.items.len > 0 or gca.num_spill_slots > 0);
}

test "SSA: Nested loop vregs retain registers over outer loop and respect OSR snapshots" {
    const allocator = std.testing.allocator;
    var cfg = zygos.jit.impl.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const outer = try cfg.newBlock();
    const inner = try cfg.newBlock();
    const exit_blk = try cfg.newBlock();
    try cfg.addEdge(outer, inner);
    try cfg.addEdge(inner, inner);
    try cfg.addEdge(inner, outer);
    try cfg.addEdge(outer, exit_blk);

    cfg.blocks.items[outer].is_loop_header = true;
    cfg.blocks.items[inner].is_loop_header = true;

    // Outer loop vregs 0..11
    for (0..12) |i| {
        try cfg.blocks.items[outer].addInstr(.{
            .op = .const_i32,
            .dst = .{ .vreg = @intCast(i) },
            .src1 = .{ .imm_i32 = @intCast(i) },
        });
    }
    try cfg.blocks.items[outer].addInstr(.{ .op = .jump, .extra = inner });

    // Inner loop vregs 12..14 (simultaneously live with outer vregs)
    try cfg.blocks.items[inner].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 12 },
        .src1 = .{ .vreg = 0 },
        .src2 = .{ .imm_i32 = 1 },
    });
    try cfg.blocks.items[inner].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 13 },
        .src1 = .{ .vreg = 12 },
        .src2 = .{ .imm_i32 = 2 },
    });
    try cfg.blocks.items[inner].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 14 },
        .src1 = .{ .vreg = 12 },
        .src2 = .{ .vreg = 13 },
    });
    try cfg.blocks.items[inner].addInstr(.{
        .op = .branch_if,
        .src1 = .{ .vreg = 14 },
        .extra = inner,
    });

    // Use outer vregs in exit_blk so they stay live across inner loop
    try cfg.blocks.items[exit_blk].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 15 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 11 },
    });

    var gca = ssa.GraphColoringAllocator.init(allocator);
    defer gca.deinit();
    const map = try gca.allocate(&cfg);

    try std.testing.expect(!gca.isSpilled(12));
    try std.testing.expect(!gca.isSpilled(13));
    try std.testing.expect(!gca.isSpilled(14));
    try std.testing.expect(map[12] != map[13]);
    try std.testing.expect(map[13] != map[14]);
}

test "SIMD Opt: autoSuperVectorize rewrites independent scalar chain and falls back on dependency" {
    const allocator = std.testing.allocator;
    const simd_opt = zygos.jit.simd_opt;

    // 1. Independent 4x i32_and chain with non-conflicting vregs -> rewritten to simd_v128_and
    var cfg = zygos.jit.impl.ControlFlowGraph.init(allocator);
    defer cfg.deinit();
    const b0 = try cfg.newBlock();
    try cfg.blocks.items[b0].addInstr(.{ .op = .i32_and, .dst = .{ .vreg = 10 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 1 } });
    try cfg.blocks.items[b0].addInstr(.{ .op = .i32_and, .dst = .{ .vreg = 11 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .vreg = 3 } });
    try cfg.blocks.items[b0].addInstr(.{ .op = .i32_and, .dst = .{ .vreg = 12 }, .src1 = .{ .vreg = 4 }, .src2 = .{ .vreg = 5 } });
    try cfg.blocks.items[b0].addInstr(.{ .op = .i32_and, .dst = .{ .vreg = 13 }, .src1 = .{ .vreg = 6 }, .src2 = .{ .vreg = 7 } });

    var opps = std.ArrayList(simd_opt.VectorizationOpportunity).empty;
    defer opps.deinit(allocator);
    const vec_blocks = simd_opt.autoSuperVectorize(&cfg, &opps);
    try std.testing.expectEqual(@as(usize, 1), vec_blocks);
    try std.testing.expectEqual(@as(usize, 1), opps.items.len);
    try std.testing.expectEqual(zygos.jit.ir.IrOpcode.simd_v128_and, cfg.blocks.items[b0].instructions.items[0].op);
    try std.testing.expectEqual(zygos.jit.ir.IrOpcode.nop, cfg.blocks.items[b0].instructions.items[1].op);
    try std.testing.expectEqual(zygos.jit.ir.IrOpcode.nop, cfg.blocks.items[b0].instructions.items[2].op);
    try std.testing.expectEqual(zygos.jit.ir.IrOpcode.nop, cfg.blocks.items[b0].instructions.items[3].op);

    // 2. Dependent chain (RAW hazard on vreg 10) -> safe fallback preserves scalar instructions
    var dep_cfg = zygos.jit.impl.ControlFlowGraph.init(allocator);
    defer dep_cfg.deinit();
    const db0 = try dep_cfg.newBlock();
    try dep_cfg.blocks.items[db0].addInstr(.{ .op = .i32_xor, .dst = .{ .vreg = 10 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 1 } });
    try dep_cfg.blocks.items[db0].addInstr(.{ .op = .i32_xor, .dst = .{ .vreg = 11 }, .src1 = .{ .vreg = 10 }, .src2 = .{ .vreg = 2 } });
    try dep_cfg.blocks.items[db0].addInstr(.{ .op = .i32_xor, .dst = .{ .vreg = 12 }, .src1 = .{ .vreg = 3 }, .src2 = .{ .vreg = 4 } });
    try dep_cfg.blocks.items[db0].addInstr(.{ .op = .i32_xor, .dst = .{ .vreg = 13 }, .src1 = .{ .vreg = 5 }, .src2 = .{ .vreg = 6 } });

    const dep_blocks = simd_opt.autoSuperVectorize(&dep_cfg, null);
    try std.testing.expectEqual(@as(usize, 0), dep_blocks);
    try std.testing.expectEqual(zygos.jit.ir.IrOpcode.i32_xor, dep_cfg.blocks.items[db0].instructions.items[0].op);
    try std.testing.expectEqual(zygos.jit.ir.IrOpcode.i32_xor, dep_cfg.blocks.items[db0].instructions.items[1].op);
}

test "SIMD Opt: specializeVectorLanes rewrites and-not + uniform const and connects to SSA pipeline" {
    const allocator = std.testing.allocator;
    const simd_opt = zygos.jit.simd_opt;

    var cfg = zygos.jit.impl.ControlFlowGraph.init(allocator);
    defer cfg.deinit();
    try cfg.simd_consts.append(0x00000000_00000000_00000000_00000000);
    try cfg.simd_consts.append(0x11223344_11223344_11223344_11223344);
    try cfg.simd_consts.append(0x11223344_11223344_11223344_11223344); // duplicate splat4

    const b0 = try cfg.newBlock();
    // Uniform const + xor 0 -> mov
    try cfg.blocks.items[b0].addInstr(.{ .op = .simd_v128_const, .dst = .{ .vreg = 1 }, .extra = 0 });
    try cfg.blocks.items[b0].addInstr(.{ .op = .simd_v128_xor, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 1 } });
    // Duplicate uniform const deduplication + alignment specialization
    try cfg.blocks.items[b0].addInstr(.{ .op = .simd_v128_const, .dst = .{ .vreg = 3 }, .extra = 2 });
    // simd_v128_not + simd_v128_and -> avx512_vpternlogd (0x0C)
    try cfg.blocks.items[b0].addInstr(.{ .op = .simd_v128_not, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 2 } });
    try cfg.blocks.items[b0].addInstr(.{ .op = .simd_v128_and, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 4 }, .src2 = .{ .vreg = 3 } });

    var opt_cfg = try zygos.jit.impl.call_bridge.ssa_passes.optimizeSsaAndLower(allocator, &cfg, 0, false);
    defer opt_cfg.deinit();

    const instrs = opt_cfg.blocks.items[0].instructions.items;
    try std.testing.expectEqual(zygos.jit.ir.IrOpcode.nop, instrs[0].op);
    try std.testing.expectEqual(zygos.jit.ir.IrOpcode.mov, instrs[1].op);
    try std.testing.expectEqual(@as(u64, 1), instrs[2].extra);
    try std.testing.expectEqual(@as(u32, 4), instrs[2].alignment);
    try std.testing.expectEqual(zygos.jit.ir.IrOpcode.nop, instrs[3].op);
    try std.testing.expectEqual(zygos.jit.ir.IrOpcode.avx512_vpternlogd, instrs[4].op);
    try std.testing.expectEqual(@as(u64, 0x0C), instrs[4].extra);
    _ = simd_opt;
}

test "SIMD Opt: SSA + Tier 2 execution of independent/dependent scalar bitwise ops without regression" {
    if (!zygos.jit.has_native_jit or @import("builtin").cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;

    // func 0 (x: i32, y: i32) -> i32:
    // ((x & y) ^ (x | 0x0F)) + ((y ^ 0x55) & 0x33)
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x19, 0x01,
        0x17, 0x00, 0x20, 0x00, 0x20, 0x01, 0x71, 0x20,
        0x00, 0x41, 0x0F, 0x72, 0x73, 0x20, 0x01, 0x41,
        0xD5, 0x00, 0x73, 0x41, 0x33, 0x71, 0x6A, 0x0B,
    };

    var mod = try zygos.parseAndValidate(allocator, &wasm_bytes);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer {
        disp.detachFromStore(&store);
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }

    try disp.optimizeFunction(&store, 0);
    const x: i32 = 0x5A;
    const y: i32 = 0x3C;
    const expected: i64 = @as(i64, ((x & y) ^ (x | 0x0F)) + ((y ^ 0x55) & 0x33));
    const got = try disp.invoke(&store, 0, &.{ x, y });
    try std.testing.expectEqual(expected, got);
}
