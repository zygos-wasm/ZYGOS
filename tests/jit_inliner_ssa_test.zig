const std = @import("std");
const zygos = @import("zygos");
const ir = zygos.jit.ir;
const inliner = zygos.jit.inliner;
const BasicBlock = ir.BasicBlock;
const IrInstr = ir.IrInstr;
const JitInliner = inliner.JitInliner;

test "SSA Inliner - Single Block Instruction Splicing and Vreg Remapping" {
    const allocator = std.testing.allocator;

    var cfg = ir.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var caller_block = BasicBlock.init(allocator, 0);
    try caller_block.instructions.append(.{
        .op = .const_i32,
        .dst = .{ .vreg = 1 },
        .src1 = .{ .imm_i32 = 10 },
        .src2 = .none,
        .wasm_pc = 100,
    });
    try caller_block.instructions.append(.{
        .op = .call,
        .dst = .{ .vreg = 2 },
        .src1 = .{ .imm_i32 = 7 },
        .src2 = .none,
        .wasm_pc = 104,
    });
    try caller_block.instructions.append(.{
        .op = .i32_add,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 2 },
        .src2 = .{ .vreg = 1 },
        .wasm_pc = 108,
    });
    try cfg.blocks.append(caller_block);

    const callee_code = [_]IrInstr{
        .{
            .op = .const_i32,
            .dst = .{ .vreg = 1 },
            .src1 = .{ .imm_i32 = 5 },
            .src2 = .none,
        },
        .{
            .op = .i32_mul,
            .dst = .{ .vreg = 2 },
            .src1 = .{ .vreg = 1 },
            .src2 = .{ .imm_i32 = 2 },
        },
        .{
            .op = .ret,
            .dst = .none,
            .src1 = .{ .vreg = 2 },
            .src2 = .none,
        },
    };

    const candidates = [_]JitInliner.InlineCandidate{
        .{
            .func_idx = 7,
            .code_size = 16,
            .ir_count = callee_code.len,
            .param_count = 0,
            .has_return = true,
            .callee_instructions = &callee_code,
        },
    };

    const inlined_count = try JitInliner.inlineDirectCalls(allocator, &cfg, &candidates);
    try std.testing.expectEqual(@as(usize, 1), inlined_count);

    const instructions = cfg.blocks.items[0].instructions.items;
    try std.testing.expectEqual(@as(usize, 5), instructions.len);

    // Caller preamble
    try std.testing.expectEqual(ir.IrOpcode.const_i32, instructions[0].op);
    try std.testing.expectEqual(@as(u16, 1), instructions[0].dst.vreg);

    // Inlined callee instructions with remapped vregs (offset = max_vreg(3) + 1 = 4)
    try std.testing.expectEqual(ir.IrOpcode.const_i32, instructions[1].op);
    try std.testing.expectEqual(@as(u16, 5), instructions[1].dst.vreg);
    try std.testing.expectEqual(@as(u32, 104), instructions[1].wasm_pc);
    const expected_safepoint = (@as(u64, 7) << 32) | @as(u64, 104);
    try std.testing.expectEqual(expected_safepoint, instructions[1].inlined_safepoint);

    try std.testing.expectEqual(ir.IrOpcode.i32_mul, instructions[2].op);
    try std.testing.expectEqual(@as(u16, 6), instructions[2].dst.vreg);
    try std.testing.expectEqual(@as(u16, 5), instructions[2].src1.vreg);

    // Return instruction converted to mov into call dst (vreg 2)
    try std.testing.expectEqual(ir.IrOpcode.mov, instructions[3].op);
    try std.testing.expectEqual(@as(u16, 2), instructions[3].dst.vreg);
    try std.testing.expectEqual(@as(u16, 6), instructions[3].src1.vreg);

    // Caller postamble
    try std.testing.expectEqual(ir.IrOpcode.i32_add, instructions[4].op);
    try std.testing.expectEqual(@as(u16, 3), instructions[4].dst.vreg);
}

test "SSA Inliner - Multi-Block Loop Expansion and Phi-Node Predecessor Adjustment" {
    const allocator = std.testing.allocator;

    var cfg = ir.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    // Caller block calling loop function
    var caller_block = BasicBlock.init(allocator, 0);
    try caller_block.instructions.append(.{
        .op = .call,
        .dst = .{ .vreg = 10 },
        .src1 = .{ .imm_i32 = 42 },
        .src2 = .none,
        .wasm_pc = 200,
    });
    try caller_block.instructions.append(.{
        .op = .ret,
        .dst = .none,
        .src1 = .{ .vreg = 10 },
        .src2 = .none,
        .wasm_pc = 208,
    });
    try cfg.blocks.append(caller_block);

    // Callee with a loop: block 0 (entry), block 1 (loop header with phi), block 2 (exit)
    var cblock0 = BasicBlock.init(allocator, 0);
    defer cblock0.deinit();
    try cblock0.instructions.append(.{
        .op = .jump,
        .dst = .none,
        .src1 = .{ .imm_i32 = 1 },
        .src2 = .none,
    });

    var cblock1 = BasicBlock.init(allocator, 1);
    defer cblock1.deinit();
    cblock1.is_loop_header = true;
    // Phi instruction with incoming predecessor IDs 0 and 1: extra = 0 | (1 << 32)
    try cblock1.instructions.append(.{
        .op = .phi,
        .dst = .{ .vreg = 1 },
        .src1 = .{ .vreg = 0 },
        .src2 = .{ .vreg = 2 },
        .extra = (@as(u64, 1) << 32) | @as(u64, 0),
    });
    try cblock1.instructions.append(.{
        .op = .i32_add,
        .dst = .{ .vreg = 2 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .imm_i32 = 1 },
    });
    try cblock1.instructions.append(.{
        .op = .branch_if,
        .dst = .none,
        .src1 = .{ .vreg = 2 },
        .src2 = .none,
    });

    var cblock2 = BasicBlock.init(allocator, 2);
    defer cblock2.deinit();
    try cblock2.instructions.append(.{
        .op = .ret,
        .dst = .none,
        .src1 = .{ .vreg = 2 },
        .src2 = .none,
    });

    const callee_blocks = [_]BasicBlock{ cblock0, cblock1, cblock2 };

    const candidates = [_]JitInliner.InlineCandidate{
        .{
            .func_idx = 42,
            .code_size = 48,
            .ir_count = 6,
            .has_return = true,
            .callee_blocks = &callee_blocks,
        },
    };

    const inlined_count = try JitInliner.inlineDirectCalls(allocator, &cfg, &candidates);
    try std.testing.expectEqual(@as(usize, 1), inlined_count);

    // Verification of CFG block expansion
    // Original caller block (0) + 3 callee blocks (1, 2, 3) + 1 continuation block (4) = 5 blocks total
    try std.testing.expectEqual(@as(usize, 5), cfg.blocks.items.len);

    // Block 0 jumps to inlined entry block (1)
    const b0_instr = cfg.blocks.items[0].instructions.items;
    try std.testing.expectEqual(ir.IrOpcode.jump, b0_instr[0].op);
    try std.testing.expectEqual(@as(i32, 1), b0_instr[0].src1.imm_i32);
    try std.testing.expectEqual(@as(?u32, 1), cfg.blocks.items[0].successors[0]);

    // Block 2 is the inlined loop header
    const loop_block = cfg.blocks.items[2];
    try std.testing.expect(loop_block.is_loop_header);
    const phi_instr = loop_block.instructions.items[0];
    try std.testing.expectEqual(ir.IrOpcode.phi, phi_instr.op);

    // Phi predecessor block IDs remapped by block_id_offset (1):
    // 0 -> 1, 1 -> 2
    const pred1 = @as(u32, @truncate(phi_instr.extra));
    const pred2 = @as(u32, @truncate(phi_instr.extra >> 32));
    try std.testing.expectEqual(@as(u32, 1), pred1);
    try std.testing.expectEqual(@as(u32, 2), pred2);

    // Block 3 forwards return value to call dst (vreg 10) and jumps to continuation block (4)
    const ret_block = cfg.blocks.items[3];
    try std.testing.expectEqual(ir.IrOpcode.mov, ret_block.instructions.items[0].op);
    try std.testing.expectEqual(@as(u16, 10), ret_block.instructions.items[0].dst.vreg);
    try std.testing.expectEqual(ir.IrOpcode.jump, ret_block.instructions.items[1].op);
    try std.testing.expectEqual(@as(i32, 4), ret_block.instructions.items[1].src1.imm_i32);

    // Block 4 contains original caller instructions after call
    const cont_block = cfg.blocks.items[4];
    try std.testing.expectEqual(ir.IrOpcode.ret, cont_block.instructions.items[0].op);
    try std.testing.expectEqual(@as(u16, 10), cont_block.instructions.items[0].src1.vreg);
}

test "SSA Inliner - Max Inline Depth and Budget Thresholds" {
    try std.testing.expect(JitInliner.shouldInline(32, 16, 0));
    try std.testing.expect(JitInliner.shouldInline(64, 32, 2));
    try std.testing.expect(!JitInliner.shouldInline(64, 32, 3)); // Exceeds MAX_INLINE_DEPTH
    try std.testing.expect(!JitInliner.shouldInline(128, 64, 0)); // Exceeds both size and IR count
}

test "SSA Loop Unrolling - Counted Loop Detection and 4x/8x Scalar Unroll Preserving Phis" {
    const allocator = std.testing.allocator;
    const LoopUnrollEngine = zygos.jit.loop_unroll.LoopUnrollEngine;
    const Tier25LoopOptimizer = zygos.jit.tier2_5_loop_opt.Tier25LoopOptimizer;

    // 1. 8-iteration counted loop unrolled 4x in-place without duplicating phi nodes.
    {
        var cfg = ir.ControlFlowGraph.init(allocator);
        defer cfg.deinit();

        const entry = try cfg.newBlock();
        const header = try cfg.newBlock();
        const exit_blk = try cfg.newBlock();
        try cfg.addEdge(entry, header);
        try cfg.addEdge(header, header);
        try cfg.addEdge(header, exit_blk);

        try cfg.getBlock(entry).instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 0 } });
        try cfg.getBlock(entry).instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 2 }, .src1 = .{ .imm_i32 = 0 } });
        try cfg.getBlock(entry).instructions.append(.{ .op = .jump, .extra = header });

        const hb = cfg.getBlock(header);
        hb.is_loop_header = true;
        // phi(init, next): pred1=entry(0), pred2=header(1)
        try hb.instructions.append(.{ .op = .phi, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 5 }, .extra = (@as(u64, header) << 32) | entry });
        try hb.instructions.append(.{ .op = .phi, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .vreg = 6 }, .extra = (@as(u64, header) << 32) | entry });
        try hb.instructions.append(.{ .op = .i32_add, .dst = .{ .vreg = 6 }, .src1 = .{ .vreg = 4 }, .src2 = .{ .vreg = 3 } });
        try hb.instructions.append(.{ .op = .i32_add, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 3 }, .src2 = .{ .imm_i32 = 1 } });
        try hb.instructions.append(.{ .op = .i32_lt_s, .dst = .{ .vreg = 7 }, .src1 = .{ .vreg = 5 }, .src2 = .{ .imm_i32 = 8 } });
        try hb.instructions.append(.{ .op = .branch_if, .src1 = .{ .vreg = 7 }, .extra = header });
        hb.terminator = .branch;
        hb.successors = .{ header, exit_blk };

        try cfg.getBlock(exit_blk).instructions.append(.{ .op = .ret, .src1 = .{ .vreg = 6 } });

        const info = LoopUnrollEngine.detectCountedLoop(&cfg, header) orelse return error.ExpectedCountedLoop;
        try std.testing.expectEqual(@as(u64, 8), info.trip_count.?);
        try std.testing.expectEqual(@as(i64, 1), info.step);

        const unrolled = try LoopUnrollEngine.performLoopUnrolling(allocator, &cfg, .factor_4);
        try std.testing.expectEqual(@as(usize, 1), unrolled);

        // Verify phi nodes remain exactly once at the top of the header (not duplicated).
        var phi_count: usize = 0;
        var add_count: usize = 0;
        for (cfg.blocks.items[header].instructions.items, 0..) |ins, idx| {
            if (ins.op == .phi) {
                phi_count += 1;
                try std.testing.expect(idx < 2);
            }
            if (ins.op == .i32_add) add_count += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), phi_count);
        try std.testing.expectEqual(@as(usize, 8), add_count);
        try std.testing.expectEqual(ir.IrOpcode.branch_if, cfg.blocks.items[header].instructions.items[cfg.blocks.items[header].instructions.items.len - 1].op);
    }

    // 2. 16-iteration 2-block loop unrolled 8x via Tier25LoopOptimizer + epilogue remainder check on 10-trip loop.
    {
        var cfg = ir.ControlFlowGraph.init(allocator);
        defer cfg.deinit();

        const entry = try cfg.newBlock();
        const header = try cfg.newBlock();
        const exit_blk = try cfg.newBlock();
        try cfg.addEdge(entry, header);
        try cfg.addEdge(header, header);
        try cfg.addEdge(header, exit_blk);

        try cfg.getBlock(entry).instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 0 } });
        try cfg.getBlock(entry).instructions.append(.{ .op = .jump, .extra = header });

        const hb = cfg.getBlock(header);
        hb.is_loop_header = true;
        try hb.instructions.append(.{ .op = .phi, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 3 }, .extra = (@as(u64, header) << 32) | entry });
        try hb.instructions.append(.{ .op = .i32_add, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .imm_i32 = 1 } });
        try hb.instructions.append(.{ .op = .i32_lt_u, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 3 }, .src2 = .{ .imm_i32 = 10 } });
        try hb.instructions.append(.{ .op = .branch_if, .src1 = .{ .vreg = 4 }, .extra = header });
        hb.terminator = .branch;
        hb.successors = .{ header, exit_blk };

        var opt = Tier25LoopOptimizer.init(allocator);
        const unrolled = try opt.unrollCountedLoops(&cfg, .factor_8);
        try std.testing.expectEqual(@as(usize, 1), unrolled);
        // Epilogue remainder block created for remaining 2 iterations (10 % 8 == 2).
        try std.testing.expectEqual(@as(usize, 4), cfg.blocks.items.len);
        const rem_id = cfg.blocks.items[header].successors[1].?;
        try std.testing.expectEqual(@as(usize, 3), rem_id);
        try std.testing.expectEqual(@as(?u32, exit_blk), cfg.blocks.items[rem_id].successors[1]);
    }
}

test "Wasm SIMD dot-product opcodes (0xBA, 0x112, 0x113) selection on X64 and ARM64" {
    const allocator = std.testing.allocator;
    // Wasm module with 1 function: () -> v128 doing i32x4.dot_i16x8_s + relaxed_dot_i8x16_i7x16_s + _add_s
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7B, 0x03,
        0x02, 0x01, 0x00, 0x0A, 0x67, 0x01, 0x65, 0x00,
        0xFD, 0x0C, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, // v128.const a
        0xFD, 0x0C, 2, 0, 0, 0, 2, 0, 0, 0, 2, 0, 0, 0, 2, 0, 0, 0, // v128.const b
        0xFD, 0xBA, 0x01, // i32x4.dot_i16x8_s
        0xFD, 0x0C, 3, 0, 0, 0, 3, 0, 0, 0, 3, 0, 0, 0, 3, 0, 0, 0, // v128.const c
        0xFD, 0x92, 0x02, // i32x4.relaxed_dot_i8x16_i7x16_s (0x112)
        0xFD, 0x0C, 4, 0, 0, 0, 4, 0, 0, 0, 4, 0, 0, 0, 4, 0, 0, 0, // v128.const d
        0xFD, 0x0C, 5, 0, 0, 0, 5, 0, 0, 0, 5, 0, 0, 0, 5, 0, 0, 0, // v128.const e
        0xFD, 0x93, 0x02, // i32x4.relaxed_dot_i8x16_i7x16_add_s (0x113)
        0x0B,
    };

    var dec = zygos.decoder.Decoder.init(&wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var cfg = try zygos.jit.impl.buildCfg(allocator, mod.types[mod.functions[0]].def.func, mod.codes[0], false, &mod, false);
    defer cfg.deinit();

    var reg_map = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    var x64_mach = try zygos.jit.impl.selectInstructionsX64(allocator, &cfg, &reg_map, 0, 0, 0, 0);
    defer x64_mach.deinit();

    var saw_vpmaddwd = false;
    var saw_dot_pair = false;
    var saw_dot_add = false;
    var saw_dot_add_acc = false;
    for (x64_mach.items) |mi| {
        if (mi.kind == .avx512_vpmaddwd_helper) saw_vpmaddwd = true;
        if (mi.kind == .simd_i32x4_dot_i8x16_s_helper) saw_dot_pair = true;
        if (mi.kind == .simd_i32x4_dot_i8x16_u_helper) {
            saw_dot_add = true;
            if (mi.has_index) saw_dot_add_acc = true;
        }
    }
    try std.testing.expect(saw_vpmaddwd);
    try std.testing.expect(saw_dot_pair);
    try std.testing.expect(saw_dot_add);
    // The _add_s accumulator operand survives the builder as an
    // extra arg and reaches the X64 selector as has_index.
    try std.testing.expect(saw_dot_add_acc);

    var arm_mach = try zygos.jit.impl.selectInstructionsArm64(allocator, &cfg, &reg_map, 0, 0, 0);
    defer arm_mach.deinit();

    var saw_dot_strict_arm = false;
    var saw_dot_pair_arm = false;
    var saw_dot_add_arm = false;
    for (arm_mach.items) |mi| {
        if (mi.kind == .simd_i32x4_dot_i16x8_s_helper) saw_dot_strict_arm = true;
        if (mi.kind == .simd_i32x4_dot_i8x16_s_helper) saw_dot_pair_arm = true;
        if (mi.kind == .simd_i32x4_dot_i8x16_u_helper) saw_dot_add_arm = true;
    }
    try std.testing.expect(saw_dot_strict_arm);
    try std.testing.expect(saw_dot_pair_arm);
    try std.testing.expect(saw_dot_add_arm);
}
