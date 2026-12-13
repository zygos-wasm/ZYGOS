const std = @import("std");
const zygos = @import("zygos");
const jit = zygos.jit.impl;
const riscv = zygos.jit.codegen_riscv64;
const RV64Enc = riscv.RiscV64Encoder;
const unwind = jit;
const ControlFlowGraph = jit.ControlFlowGraph;
const BasicBlock = jit.BasicBlock;
const LinearScanAllocator = jit.LinearScanAllocator;

fn readWordAt(code: []const u8, byte_idx: usize) u32 {
    return std.mem.readInt(u32, code[byte_idx..][0..4], .little);
}

fn containsWord(code: []const u8, expected: u32) bool {
    var i: usize = 0;
    while (i + 2 <= code.len) : (i += 2) {
        if (i + 4 <= code.len and readWordAt(code, i) == expected) return true;
    }
    return false;
}

fn containsHalf(code: []const u8, expected: u16) bool {
    var i: usize = 0;
    while (i + 2 <= code.len) : (i += 2) {
        if (std.mem.readInt(u16, code[i..][0..2], .little) == expected) return true;
    }
    return false;
}

fn decodeJImm(word: u32) i32 {
    const imm20 = (word >> 31) & 1;
    const imm10_1 = (word >> 21) & 0x3FF;
    const imm11 = (word >> 20) & 1;
    const imm19_12 = (word >> 12) & 0xFF;
    const raw: u32 = (imm20 << 20) | (imm19_12 << 12) | (imm11 << 11) | (imm10_1 << 1);
    const signed: i32 = @bitCast(raw << 11);
    return signed >> 11;
}

test "RISC-V 64-bit Instruction Encoding Validation" {
    const allocator = std.testing.allocator;
    var enc = riscv.Riscv64Encoder.init(allocator);
    defer enc.deinit();

    try enc.add(.a0, .a1, .a2);
    try enc.sub(.t0, .t1, .t2);
    try enc.ld(.s0, .sp, 0);
    try enc.sd(.s0, .sp, 8);
    try enc.fld(.fs0, .sp, 16);
    try enc.fsd(.fs0, .sp, 24);
    try enc.beq(.a0, .a1, 8);
    try enc.bne(.a0, .a1, 16);
    try enc.emitPrologue(64);
    try enc.emitEpilogue(64);
    try enc.vsetvli(.t0, .a0, 0x88);
    try enc.vadd_vv(1, 2, 3);

    try std.testing.expectEqual(@as(usize, 96), enc.code.items.len);
}

test "RISC-V Hardware Trap Handler Guard Page Validation" {
    const base_addr: usize = 0x10000000;
    const size: usize = 0x10000;
    const res = riscv.RiscvTrapHandler.handleSignal(13, 0x20000000, base_addr, size);
    try std.testing.expectError(error.MemoryOutOfBounds, res);
}

test "RISC-V 64 Register Pools Exclude Reserved and Scratch Registers" {
    for (LinearScanAllocator.riscv64_allocatable) |reg| {
        try std.testing.expect(reg != 0 and reg != 1 and reg != 2 and reg != 3 and reg != 4 and reg != 8);
        try std.testing.expect(reg != 5 and reg != 6 and reg != 7 and reg != 30 and reg != 31);
    }
    for (LinearScanAllocator.riscv64_callee_saved) |reg| {
        try std.testing.expect(reg == 9 or (reg >= 18 and reg <= 27));
    }
    for (LinearScanAllocator.riscv64_fp_allocatable) |freg| {
        const hw = freg - LinearScanAllocator.RISCV64_FP_BASE;
        try std.testing.expect(hw < 28); // f28-f31 reserved as FP scratch
    }
}

test "RISC-V 64 Prologue ParamSave and Epilogue Frame Layout" {
    const allocator = std.testing.allocator;
    var enc = RV64Enc.init(allocator);
    defer enc.deinit();

    try unwind.emitPrologueRiscV64WithSpills(&enc, 9, 4);
    if (enc.enable_rvc) {
        try std.testing.expect(containsHalf(enc.getCode(), 0x840A));
    } else {
        try std.testing.expect(containsWord(enc.getCode(), 0x00010413));
    }
    const after_prologue = enc.code.items.len;

    try unwind.emitRiscV64ParamSave(&enc, 9, 8);
    try std.testing.expect(enc.code.items.len > after_prologue);

    const before_epilogue = enc.code.items.len;
    try unwind.emitEpilogueRiscV64(&enc);
    if (enc.enable_rvc) {
        try std.testing.expect(containsHalf(enc.getCode()[before_epilogue..], 0x8122));
        try std.testing.expect(containsHalf(enc.getCode()[before_epilogue..], 0x8082));
    } else {
        try std.testing.expect(containsWord(enc.getCode()[before_epilogue..], 0x00040113));
        try std.testing.expectEqual(@as(u32, 0x00008067), readWordAt(enc.getCode(), enc.code.items.len - 4));
    }
}

test "RISC-V 64 Full Pipeline CFG Arithmetic Bitops DivRem Float and Loop" {
    const allocator = std.testing.allocator;
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var bb0 = BasicBlock.init(allocator, 0);
    bb0.terminator = .jump;
    bb0.successors[0] = 1;
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 0 }, .src1 = .{ .imm_i32 = 42 } });
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 7 } });
    try bb0.instructions.append(.{ .op = .i32_add, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 1 } });
    try bb0.instructions.append(.{ .op = .i32_clz, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 2 } });
    try bb0.instructions.append(.{ .op = .i32_ctz, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 2 } });
    try bb0.instructions.append(.{ .op = .i32_popcnt, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 2 } });
    try bb0.instructions.append(.{ .op = .i32_rotl, .dst = .{ .vreg = 6 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .imm_i32 = 3 } });
    try bb0.instructions.append(.{ .op = .i32_div_s, .dst = .{ .vreg = 7 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .vreg = 1 } });
    try bb0.instructions.append(.{ .op = .i64_rem_s, .dst = .{ .vreg = 8 }, .src1 = .{ .imm_i64 = 100 }, .src2 = .{ .imm_i64 = 9 } });
    try bb0.instructions.append(.{ .op = .f64_convert_i32_s, .dst = .{ .vreg = 9 }, .src1 = .{ .vreg = 7 } });
    try bb0.instructions.append(.{ .op = .f64_sqrt, .dst = .{ .vreg = 10 }, .src1 = .{ .vreg = 9 } });
    try bb0.instructions.append(.{ .op = .f64_gt, .dst = .{ .vreg = 11 }, .src1 = .{ .vreg = 10 }, .src2 = .{ .imm_f64 = 1.0 } });
    try bb0.instructions.append(.{ .op = .i32_trunc_f64_s, .dst = .{ .vreg = 12 }, .src1 = .{ .vreg = 10 } });
    try bb0.instructions.append(.{ .op = .store_local, .dst = .{ .local = 0 }, .src1 = .{ .vreg = 12 } });
    try bb0.instructions.append(.{ .op = .load_local, .dst = .{ .vreg = 13 }, .src1 = .{ .local = 0 } });
    try bb0.instructions.append(.{ .op = .ret, .src1 = .{ .vreg = 13 } });

    var bb1 = BasicBlock.init(allocator, 1);
    bb1.is_loop_header = true;
    bb1.terminator = .jump;
    bb1.successors[0] = 0;
    try bb1.instructions.append(.{ .op = .atomic_fence });
    try bb1.instructions.append(.{ .op = .ret, .src1 = .{ .vreg = 0 } });

    try cfg.blocks.append(bb0);
    try cfg.blocks.append(bb1);
    cfg.next_vreg = 14;

    const reg_map = &[_]u8{ 10, 11, 12, 13, 14, 15, 16, 17, 28, 29, 10, 11, 12, 13 };
    var mach = try jit.selectInstructionsRiscV64(allocator, &cfg, reg_map, 0, 2, 0);
    defer mach.deinit();

    var enc = RV64Enc.init(allocator);
    defer enc.deinit();
    enc.cfg = &cfg;
    enc.reg_map = reg_map;
    enc.func_idx = 0;

    try unwind.emitPrologueRiscV64(&enc, 2);
    try unwind.emitRiscV64ParamSave(&enc, 2, 0);
    for (mach.items) |mi| {
        try enc.encode(mi);
    }
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFE });
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFF });
    try unwind.emitEpilogueRiscV64(&enc);
    try enc.resolveJumps();

    const code = enc.getCode();
    try std.testing.expect(code.len > 128);
    if (!@import("builtin").single_threaded) {
        try std.testing.expect(containsWord(code, 0x0330000F));
    }
}

test "RISC-V 64 Zbb RVC Compression and Inline RVV Encoding" {
    const allocator = std.testing.allocator;

    // 1. Zbb emits single-instruction clz/ctz/cpop/rol/sext.b instead of multi-instruction software loops
    var enc_sw = RV64Enc.init(allocator);
    defer enc_sw.deinit();
    enc_sw.enable_zbb = false;
    var enc_zbb = RV64Enc.init(allocator);
    defer enc_zbb.deinit();
    enc_zbb.enable_zbb = true;

    const bitops = [_]jit.jit.MachInstr{
        .{ .kind = .clz_reg, .rd = 10, .rn = 11, .op_size = 64 },
        .{ .kind = .ctz_reg, .rd = 10, .rn = 11, .op_size = 64 },
        .{ .kind = .popcnt_reg, .rd = 10, .rn = 11, .op_size = 64 },
        .{ .kind = .rotl_reg, .rd = 10, .rn = 11, .rm = 12, .op_size = 64 },
        .{ .kind = .sxtb, .rd = 10, .rn = 11, .op_size = 64 },
    };
    for (bitops) |mi| {
        try enc_sw.encode(mi);
        try enc_zbb.encode(mi);
    }
    try std.testing.expect(enc_zbb.code.items.len < enc_sw.code.items.len);
    try std.testing.expectEqual(@as(usize, 20), enc_zbb.code.items.len);

    // 2. RVC shrinks sequences while preserving exact epilogue alignment
    var enc_full = RV64Enc.init(allocator);
    defer enc_full.deinit();
    enc_full.enable_rvc = false;
    var enc_rvc = RV64Enc.init(allocator);
    defer enc_rvc.deinit();
    enc_rvc.enable_rvc = true;

    const seq = [_]jit.jit.MachInstr{
        .{ .kind = .mov_imm, .rd = 10, .imm = 5, .op_size = 32 },
        .{ .kind = .mov_reg, .rd = 11, .rn = 10, .op_size = 64 },
        .{ .kind = .add_reg, .rd = 11, .rn = 11, .rm = 10, .op_size = 64 },
        .{ .kind = .nop },
        .{ .kind = .ret },
    };
    for (seq) |mi| {
        try enc_full.encode(mi);
        try enc_rvc.encode(mi);
    }
    try std.testing.expect(enc_rvc.code.items.len < enc_full.code.items.len);

    // 3. Inline RVV emits vsetivli (0xCC087057) + vle8/vadd.vv/vse8 without C helper calls
    var enc_rvv = RV64Enc.init(allocator);
    defer enc_rvv.deinit();
    enc_rvv.enable_rvv = true;
    try enc_rvv.encode(.{ .kind = .simd_i8x16_add_helper, .rd = 10, .rn = 11, .rm = 12, .mem_offset = -16 });
    try std.testing.expect(containsWord(enc_rvv.getCode(), 0xCC087057));
}

test "RISC-V 64 Dedicated FP Register Allocation and Spill Slots" {
    const allocator = std.testing.allocator;

    // Build CFG with 16 simultaneous live integer values (exceeds 10 leaf GPRs -> triggers stack spills)
    // plus a pure f64 chain -> triggers dedicated FP register allocation (>= 32).
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var bb0 = BasicBlock.init(allocator, 0);
    var v: u16 = 0;
    while (v < 15) : (v += 1) {
        try bb0.instructions.append(.{ .op = .const_i64, .dst = .{ .vreg = v }, .src1 = .{ .imm_i64 = @intCast(v + 1) } });
    }
    var acc: u16 = 0;
    var k: u16 = 1;
    while (k < 15) : (k += 1) {
        const next_v = 15 + k - 1;
        try bb0.instructions.append(.{ .op = .i64_add, .dst = .{ .vreg = next_v }, .src1 = .{ .vreg = acc }, .src2 = .{ .vreg = k } });
        acc = next_v;
    }
    const f0: u16 = 30;
    const f1: u16 = 31;
    const f2: u16 = 32;
    try bb0.instructions.append(.{ .op = .const_f64, .dst = .{ .vreg = f0 }, .src1 = .{ .imm_f64 = 9.0 } });
    try bb0.instructions.append(.{ .op = .f64_sqrt, .dst = .{ .vreg = f1 }, .src1 = .{ .vreg = f0 } });
    try bb0.instructions.append(.{ .op = .f64_add, .dst = .{ .vreg = f2 }, .src1 = .{ .vreg = f1 }, .src2 = .{ .vreg = f0 } });
    try bb0.instructions.append(.{ .op = .i32_trunc_f64_s, .dst = .{ .vreg = 33 }, .src1 = .{ .vreg = f2 } });
    try bb0.instructions.append(.{ .op = .i64_add, .dst = .{ .vreg = 34 }, .src1 = .{ .vreg = acc }, .src2 = .{ .vreg = 33 } });
    try bb0.instructions.append(.{ .op = .ret, .src1 = .{ .vreg = 34 } });

    try cfg.blocks.append(bb0);
    cfg.next_vreg = 35;

    var ls = LinearScanAllocator.init(allocator);
    defer ls.deinit();
    const reg_map = try ls.allocateRiscV64(&cfg);
    try std.testing.expect(!ls.has_spills);
    try std.testing.expect(ls.num_spill_slots > 0);
    try std.testing.expect(reg_map[f0] >= LinearScanAllocator.RISCV64_FP_BASE);
    try std.testing.expect(reg_map[f1] >= LinearScanAllocator.RISCV64_FP_BASE);
    try std.testing.expect(reg_map[f2] >= LinearScanAllocator.RISCV64_FP_BASE);

    var mach = try jit.selectInstructionsRiscV64(allocator, &cfg, reg_map, 0, 1, 0);
    defer mach.deinit();

    var enc = RV64Enc.init(allocator);
    defer enc.deinit();
    enc.cfg = &cfg;
    enc.reg_map = reg_map;
    try unwind.emitPrologueRiscV64WithSpills(&enc, 1, ls.num_spill_slots);
    for (mach.items) |mi| {
        try enc.encode(mi);
    }
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFE });
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFF });
    try unwind.emitEpilogueRiscV64(&enc);
    try enc.resolveJumps();
    try std.testing.expect(enc.getCode().len > 0);
}

test "RISC-V 64 Linear Memory Spectre v1 Branchless Masking and Atomics" {
    const allocator = std.testing.allocator;
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var bb0 = BasicBlock.init(allocator, 0);
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 0 }, .src1 = .{ .imm_i32 = 16 } });
    try bb0.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 1 }, .src1 = .{ .vreg = 0 }, .extra = 8 });
    try bb0.instructions.append(.{ .op = .atomic_rmw_add, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .imm_i32 = 5 }, .alignment = 4 });
    try bb0.instructions.append(.{ .op = .ret, .src1 = .{ .vreg = 2 } });
    try cfg.blocks.append(bb0);
    cfg.next_vreg = 3;

    const reg_map = &[_]u8{ 10, 11, 12 };
    var mach = try jit.selectInstructionsRiscV64(allocator, &cfg, reg_map, 0, 1, 0);
    defer mach.deinit();

    var saw_csdb = false;
    for (mach.items) |mi| {
        if (mi.kind == .csdb) saw_csdb = true;
    }
    try std.testing.expect(saw_csdb);

    var enc = RV64Enc.init(allocator);
    defer enc.deinit();
    enc.cfg = &cfg;
    enc.reg_map = reg_map;
    for (mach.items) |mi| {
        try enc.encode(mi);
    }
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFE });
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFF });
    try enc.resolveJumps();

    const code = enc.getCode();
    if (enc.enable_rvc) {
        try std.testing.expect(containsHalf(code, 0x13FD));
    } else {
        try std.testing.expect(containsWord(code, 0xFFF38393));
    }
    try std.testing.expect(containsWord(code, 0x0330000F));
}

test "RISC-V 64 Call Patch J-Type Encoding and Deopt StackMap" {
    const allocator = std.testing.allocator;
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var bb0 = BasicBlock.init(allocator, 0);
    try bb0.instructions.append(.{ .op = .const_i64, .dst = .{ .vreg = 0 }, .src1 = .{ .imm_i64 = 99 } });
    try bb0.instructions.append(.{ .op = .call, .dst = .{ .vreg = 1 }, .src1 = .{ .vreg = 0 }, .extra = 0 });
    try bb0.instructions.append(.{ .op = .memory_grow, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .wasm_pc = 0x44 });
    try bb0.instructions.append(.{ .op = .ret, .src1 = .{ .vreg = 2 } });
    try cfg.blocks.append(bb0);
    cfg.next_vreg = 3;

    const reg_map = &[_]u8{ 18, 19, 20 };
    var mach = try jit.selectInstructionsRiscV64(allocator, &cfg, reg_map, 0, 2, 0);
    defer mach.deinit();

    var enc = RV64Enc.init(allocator);
    defer enc.deinit();
    enc.cfg = &cfg;
    enc.reg_map = reg_map;
    enc.func_idx = 3;

    for (mach.items) |mi| {
        try enc.encode(mi);
    }
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFE });
    try enc.resolveJumps();

    try std.testing.expectEqual(@as(usize, 1), enc.call_patches.items.len);
    try std.testing.expectEqual(@as(usize, 1), enc.deopt_metadata.items.len);
    try std.testing.expectEqual(@as(u32, 0x44), enc.deopt_metadata.items[0].pc);

    const diff: i64 = -256;
    const uimm: u32 = @bitCast(@as(i32, @intCast(diff)));
    const jal_word: u32 = (((uimm >> 20) & 1) << 31) |
        (((uimm >> 1) & 0x3FF) << 21) |
        (((uimm >> 11) & 1) << 20) |
        (((uimm >> 12) & 0xFF) << 12) |
        (1 << 7) | 0x6F;
    try std.testing.expectEqual(@as(u32, 0x6F), jal_word & 0x7F);
    try std.testing.expectEqual(@as(u32, 1), (jal_word >> 7) & 0x1F);
    try std.testing.expectEqual(@as(i32, -256), decodeJImm(jal_word));
}

test "RISC-V 64 Tier-2 GraphColoringAllocator Dual-Bank GPR+FP Coalescing and Spilling" {
    const allocator = std.testing.allocator;
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var bb0 = BasicBlock.init(allocator, 0);
    // 18 live f64 vregs (exceeds 16 allocatable FP regs) + 2 live integer vregs
    var fp_vregs: [18]u16 = undefined;
    for (0..18) |i| {
        const v = try cfg.allocVreg();
        fp_vregs[i] = v;
        try bb0.instructions.append(.{ .op = .const_f64, .dst = .{ .vreg = v }, .src1 = .{ .imm_f64 = @floatFromInt(i + 1) } });
    }
    const g0 = try cfg.allocVreg();
    const g1 = try cfg.allocVreg();
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = g0 }, .src1 = .{ .imm_i32 = 11 } });
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = g1 }, .src1 = .{ .imm_i32 = 22 } });
    const g_sum = try cfg.allocVreg();
    try bb0.instructions.append(.{ .op = .i32_add, .dst = .{ .vreg = g_sum }, .src1 = .{ .vreg = g0 }, .src2 = .{ .vreg = g1 } });

    var acc = fp_vregs[0];
    for (1..18) |i| {
        const nxt = try cfg.allocVreg();
        try bb0.instructions.append(.{ .op = .f64_add, .dst = .{ .vreg = nxt }, .src1 = .{ .vreg = acc }, .src2 = .{ .vreg = fp_vregs[i] } });
        acc = nxt;
    }
    try bb0.instructions.append(.{ .op = .ret, .src1 = .{ .vreg = acc } });
    try cfg.blocks.append(bb0);

    var gc = jit.GraphColoringAllocator.init(allocator);
    defer gc.deinit();
    const reg_map = try gc.allocateWithWeightsRiscV64(&cfg, null);

    var saw_fp_reg = false;
    var saw_fp_spill = false;
    for (fp_vregs) |v| {
        const phys = reg_map[v];
        if (phys >= LinearScanAllocator.RISCV64_FP_BASE and phys < 64) saw_fp_reg = true;
        if (phys >= LinearScanAllocator.RISCV64_SPILL_BASE) saw_fp_spill = true;
    }
    try std.testing.expect(saw_fp_reg);
    try std.testing.expect(saw_fp_spill);
    try std.testing.expect(gc.num_spill_slots >= 2);
    try std.testing.expect(reg_map[g0] < LinearScanAllocator.RISCV64_FP_BASE);
    try std.testing.expect(reg_map[g1] < LinearScanAllocator.RISCV64_FP_BASE);
    try std.testing.expect(reg_map[g_sum] < LinearScanAllocator.RISCV64_FP_BASE);
}

test "RISC-V 64 RVC Compressed Load/Store Encoding (c.ld/c.sd/c.fld/c.fsd/sp)" {
    const allocator = std.testing.allocator;
    var enc = RV64Enc.init(allocator);
    defer enc.deinit();
    enc.enable_rvc = true;

    try enc.emitLoadSignedOffset(10, 2, 16, 5, 3); // c.ldsp a0, 16(sp) -> 2B
    try std.testing.expectEqual(@as(usize, 2), enc.code.items.len);
    try enc.emitStoreSignedOffset(10, 2, 24, 5, 3); // c.sdsp a0, 24(sp) -> 2B
    try std.testing.expectEqual(@as(usize, 4), enc.code.items.len);
    try enc.emitLoadSignedOffset(11, 2, 12, 5, 2); // c.lwsp a1, 12(sp) -> 2B
    try std.testing.expectEqual(@as(usize, 6), enc.code.items.len);
    try enc.emitStoreSignedOffset(11, 2, 12, 5, 2); // c.swsp a1, 12(sp) -> 2B
    try std.testing.expectEqual(@as(usize, 8), enc.code.items.len);
    try enc.emitFld(8, 2, 96, 5); // c.fldsp fs0, 96(sp) -> 2B
    try std.testing.expectEqual(@as(usize, 10), enc.code.items.len);
    try enc.emitFsd(8, 2, 104, 5); // c.fsdsp fs0, 104(sp) -> 2B
    try std.testing.expectEqual(@as(usize, 12), enc.code.items.len);

    try enc.emitLoadSignedOffset(10, 8, 64, 5, 3); // c.ld a0, 64(s0) -> 2B
    try std.testing.expectEqual(@as(usize, 14), enc.code.items.len);
    try enc.emitStoreSignedOffset(11, 9, 32, 5, 3); // c.sd a1, 32(s1) -> 2B
    try std.testing.expectEqual(@as(usize, 16), enc.code.items.len);
    try enc.emitFld(10, 8, 16, 5); // c.fld fa0, 16(s0) -> 2B
    try std.testing.expectEqual(@as(usize, 18), enc.code.items.len);
    try enc.emitFsd(11, 8, 24, 5); // c.fsd fa1, 24(s0) -> 2B
    try std.testing.expectEqual(@as(usize, 20), enc.code.items.len);

    // RV32-only flw/fsw (funct3==2) and rd==0 ldsp must NOT compress on RV64
    try enc.emitFpLoadSigned(10, 8, 0, 5, 2); // flw -> 4B
    try std.testing.expectEqual(@as(usize, 24), enc.code.items.len);
    try enc.emitLoadSignedOffset(0, 2, 8, 5, 3); // ld x0, 8(sp) -> 4B
    try std.testing.expectEqual(@as(usize, 28), enc.code.items.len);
}

test "RISC-V 64 Native Tail-Call, GC, and EH Selection/Emission Without Deopt" {
    const allocator = std.testing.allocator;
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var bb0 = BasicBlock.init(allocator, 0);
    const v0 = try cfg.allocVreg();
    const v1 = try cfg.allocVreg();
    const v2 = try cfg.allocVreg();
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = v0 }, .src1 = .{ .imm_i32 = 42 } });
    try bb0.instructions.append(.{ .op = .struct_new, .dst = .{ .vreg = v1 }, .src1 = .{ .vreg = v0 }, .extra = 0, .alignment = 1 });
    try bb0.instructions.append(.{ .op = .struct_get, .dst = .{ .vreg = v2 }, .src1 = .{ .vreg = v1 }, .extra = 0, .alignment = 0 });
    try bb0.instructions.append(.{ .op = .load_exception_param, .dst = .{ .vreg = v0 }, .extra = 1 });
    try bb0.instructions.append(.{ .op = .return_call, .src1 = .{ .vreg = v2 }, .extra = 0 });
    bb0.terminator = .ret;
    try cfg.blocks.append(bb0);

    const reg_map = &[_]u8{ 18, 19, 20 };
    var mach = try jit.selectInstructionsRiscV64(allocator, &cfg, reg_map, 0, 2, 0);
    defer mach.deinit();

    var enc = RV64Enc.init(allocator);
    defer enc.deinit();
    enc.cfg = &cfg;
    enc.reg_map = reg_map;
    for (mach.items) |mi| {
        try enc.encode(mi);
    }
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFE });
    try enc.resolveJumps();

    try std.testing.expectEqual(@as(usize, 0), enc.deopt_metadata.items.len);
    try std.testing.expectEqual(@as(usize, 1), enc.call_patches.items.len);
    const patch_pos = enc.call_patches.items[0].patch_pos;
    const orig_word = readWordAt(enc.code.items, patch_pos);
    // jal x0, 0 -> rd must be 0 (tail jump, not jal ra)
    try std.testing.expectEqual(@as(u32, 0x0000006F), orig_word);
}

test "RISC-V 64 Extended Arity (6-Arg Call / 8-Field Struct) & GraphColoring Copy Coalescing" {
    const allocator = std.testing.allocator;
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const mod_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0B, 0x01, 0x60, 0x06, 0x7F, 0x7F, 0x7F,
        0x7F, 0x7F, 0x7F, 0x01, 0x7F, 0x03, 0x02, 0x01,
        0x00, 0x0A, 0x06, 0x01, 0x04, 0x00, 0x20, 0x00,
        0x0B,
    };
    var mod = try zygos.parseAndValidate(allocator, &mod_bytes);
    defer mod.deinit();
    cfg.module = &mod;

    var bb0 = BasicBlock.init(allocator, 0);
    const v0 = try cfg.allocVreg();
    const v1 = try cfg.allocVreg();
    const v2 = try cfg.allocVreg();
    const v3 = try cfg.allocVreg();
    const v4 = try cfg.allocVreg();
    const v5 = try cfg.allocVreg();
    const v6 = try cfg.allocVreg();
    const v7 = try cfg.allocVreg();
    const v_mov = try cfg.allocVreg();
    const v_struct = try cfg.allocVreg();
    const v_res = try cfg.allocVreg();

    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = v0 }, .src1 = .{ .imm_i32 = 1 } });
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = v1 }, .src1 = .{ .imm_i32 = 2 } });
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = v2 }, .src1 = .{ .imm_i32 = 3 } });
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = v3 }, .src1 = .{ .imm_i32 = 4 } });
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = v4 }, .src1 = .{ .imm_i32 = 5 } });
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = v5 }, .src1 = .{ .imm_i32 = 6 } });
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = v6 }, .src1 = .{ .imm_i32 = 7 } });
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = v7 }, .src1 = .{ .imm_i32 = 8 } });
    // v7 dies at mov; copy coalescing should match reg_map[v_mov] == reg_map[v7]
    try bb0.instructions.append(.{ .op = .mov, .dst = .{ .vreg = v_mov }, .src1 = .{ .vreg = v7 } });

    const s_extra = try cfg.appendExtraArgs(&[_]u16{ v2, v3, v4, v5, v6, v_mov });
    try bb0.instructions.append(.{ .op = .struct_new, .dst = .{ .vreg = v_struct }, .src1 = .{ .vreg = v0 }, .src2 = .{ .vreg = v1 }, .extra = 0, .arg_start = s_extra, .arg_len = 6 });

    const c_extra = try cfg.appendExtraArgs(&[_]u16{ v2, v3, v4, v5 });
    try bb0.instructions.append(.{ .op = .call, .dst = .{ .vreg = v_res }, .src1 = .{ .vreg = v0 }, .src2 = .{ .vreg = v1 }, .extra = 0, .arg_start = c_extra, .arg_len = 4 });
    try bb0.instructions.append(.{ .op = .ret, .src1 = .{ .vreg = v_res } });
    bb0.terminator = .ret;
    try cfg.blocks.append(bb0);

    var gc = jit.GraphColoringAllocator.init(allocator);
    defer gc.deinit();
    const reg_map = try gc.allocateWithWeightsRiscV64(&cfg, null);
    try std.testing.expectEqual(reg_map[v7], reg_map[v_mov]);

    var mach = try jit.selectInstructionsRiscV64(allocator, &cfg, reg_map, 0, 2, 0);
    defer mach.deinit();

    var store_extra_count: usize = 0;
    for (mach.items) |mi| {
        if (mi.kind == .store_extra_arg) store_extra_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 10), store_extra_count);

    var enc = RV64Enc.init(allocator);
    defer enc.deinit();
    enc.cfg = &cfg;
    enc.reg_map = reg_map;
    for (mach.items) |mi| try enc.encode(mi);
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFE });
    try enc.resolveJumps();
    try std.testing.expectEqual(@as(usize, 0), enc.deopt_metadata.items.len);
}

test "RISC-V 64 4-Slot PIC, Inline GC Fast-Path & Intra-JIT EH Encoding" {
    const allocator = std.testing.allocator;
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var bb0 = BasicBlock.init(allocator, 0);
    var bb1 = BasicBlock.init(allocator, 1);
    const v0 = try cfg.allocVreg();
    const v1 = try cfg.allocVreg();
    const v2 = try cfg.allocVreg();
    const v3 = try cfg.allocVreg();

    try bb0.instructions.append(.{ .op = .try_begin });
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = v0 }, .src1 = .{ .imm_i32 = 1 } });
    try bb0.instructions.append(.{ .op = .array_len, .dst = .{ .vreg = v1 }, .src1 = .{ .vreg = v0 } });
    try bb0.instructions.append(.{ .op = .ref_test, .dst = .{ .vreg = v2 }, .src1 = .{ .vreg = v0 }, .extra = 0, .alignment = 0 });
    try bb0.instructions.append(.{ .op = .call_indirect, .dst = .{ .vreg = v3 }, .src1 = .{ .vreg = v0 }, .src2 = .{ .vreg = v1 }, .extra = 0, .alignment = 0 });
    try bb0.instructions.append(.{ .op = .throw_exception, .extra = 0, .alignment = 2 }); // intra jump -> block 1 (2-1=1)
    bb0.terminator = .jump;
    bb0.successors[0] = 1;

    try bb1.instructions.append(.{ .op = .try_end });
    try bb1.instructions.append(.{ .op = .check_exception_tag, .dst = .{ .vreg = v3 }, .extra = 0 });
    try bb1.instructions.append(.{ .op = .clear_exception });
    try bb1.instructions.append(.{ .op = .ret, .src1 = .{ .vreg = v3 } });
    bb1.terminator = .ret;
    try cfg.blocks.append(bb0);
    try cfg.blocks.append(bb1);

    const reg_map = &[_]u8{ 18, 19, 20, 21 };
    var mach = try jit.selectInstructionsRiscV64(allocator, &cfg, reg_map, 0, 2, 0);
    defer mach.deinit();

    var enc = RV64Enc.init(allocator);
    defer enc.deinit();
    enc.cfg = &cfg;
    enc.reg_map = reg_map;
    for (mach.items) |mi| try enc.encode(mi);
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFE });
    try enc.resolveJumps();
    try std.testing.expect(enc.code.items.len > 128);
    try std.testing.expectEqual(@as(usize, 0), enc.deopt_metadata.items.len);
}

test "RISC-V 64 RVV 1.0 Bit-Exact Vector Instruction Encodings" {
    const allocator = std.testing.allocator;
    var enc = riscv.Riscv64Encoder.init(allocator);
    defer enc.deinit();

    // e32, m1, ta, ma => vtype = 0b000_1_1_010_000 = 0x0D0
    try enc.vsetvli(.t0, .a0, 0x0D0);
    try enc.vle32_v(1, .a0);
    try enc.vse32_v(1, .a0);
    try enc.vadd_vv(3, 2, 1);
    try enc.vmul_vv(3, 2, 1);

    const expected = [_]u32{
        0x0D0572D7, // vsetvli t0, a0, e32, m1, ta, ma
        0x02056087, // vle32.v v1, (a0)
        0x020560A7, // vse32.v v1, (a0)
        0x022081D7, // vadd.vv v3, v2, v1
        0x9620A1D7, // vmul.vv v3, v2, v1
    };
    try std.testing.expectEqual(expected.len * 4, enc.code.items.len);
    for (expected, 0..) |exp, idx| {
        try std.testing.expectEqual(exp, readWordAt(enc.code.items, idx * 4));
    }
}

test "RISC-V 64 Store/Atomic Dirty Page Bitset Signaling" {
    const allocator = std.testing.allocator;
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var bb0 = BasicBlock.init(allocator, 0);
    const v_addr = try cfg.allocVreg();
    const v_val = try cfg.allocVreg();
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = v_addr }, .src1 = .{ .imm_i32 = 4096 } });
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = v_val }, .src1 = .{ .imm_i32 = 0x1234 } });
    try bb0.instructions.append(.{ .op = .i32_store, .src1 = .{ .vreg = v_addr }, .src2 = .{ .vreg = v_val }, .mem_idx = 0 });
    try bb0.instructions.append(.{ .op = .atomic_store32, .src1 = .{ .vreg = v_addr }, .src2 = .{ .vreg = v_val }, .alignment = 4, .mem_idx = 0 });
    try bb0.instructions.append(.{ .op = .ret });
    bb0.terminator = .ret;
    try cfg.blocks.append(bb0);

    const reg_map = &[_]u8{ 18, 19 };
    var mach = try jit.selectInstructionsRiscV64(allocator, &cfg, reg_map, 0, 0, 0);
    defer mach.deinit();

    var dirty_ops: usize = 0;
    for (mach.items) |mi| {
        if (mi.kind == .mark_dirty_page) dirty_ops += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), dirty_ops);

    var enc = RV64Enc.init(allocator);
    defer enc.deinit();
    enc.cfg = &cfg;
    enc.reg_map = reg_map;
    for (mach.items) |mi| try enc.encode(mi);
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFE });
    try enc.resolveJumps();

    // Verify encoded machine buffer contains RV64A AMOOR.D.AQRL (opcode 0x2F, funct3=3, funct7=0x23)
    var found_amoor = false;
    var off: usize = 0;
    while (off + 4 <= enc.code.items.len) : (off += 4) {
        const w = readWordAt(enc.code.items, off);
        if ((w & 0x7F) == 0x2F and ((w >> 12) & 7) == 0b011 and ((w >> 25) & 0x7F) == 0x23) {
            found_amoor = true;
            break;
        }
    }
    try std.testing.expect(found_amoor);
}
