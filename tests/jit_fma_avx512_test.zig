const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const ir = zygos.jit_impl;
const simd_opt = zygos.jit.simd_opt;
const ControlFlowGraph = zygos.jit_impl.ControlFlowGraph;
const BasicBlock = zygos.jit_impl.BasicBlock;
const IrInstr = zygos.jit_impl.IrInstr;

test "Phase 1.4: FMA3 Super-Optimization (f32_mul + f32_add -> f32_fma)" {
    const allocator = std.testing.allocator;
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var bb = BasicBlock.init(allocator, 0);

    // v0 = f32.mul(v1, v2)
    // v3 = f32.add(v0, v4)
    try bb.instructions.append(.{
        .op = .f32_mul,
        .dst = .{ .vreg = 0 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });

    try bb.instructions.append(.{
        .op = .f32_add,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 0 },
        .src2 = .{ .vreg = 4 },
    });

    try cfg.blocks.append(bb);

    const fused_count = simd_opt.performFmaSuperOptimization(&cfg);
    try std.testing.expectEqual(@as(usize, 1), fused_count);

    // Check instructions in basic block 0
    const instrs = cfg.blocks.items[0].instructions.items;
    try std.testing.expectEqual(ir.IrOpcode.nop, instrs[0].op);
    try std.testing.expectEqual(ir.IrOpcode.f32_fma, instrs[1].op);
    try std.testing.expectEqual(@as(u32, 1), instrs[1].src1.vreg);
    try std.testing.expectEqual(@as(u32, 2), instrs[1].src2.vreg);
    try std.testing.expectEqual(@as(u64, 4), instrs[1].extra);
}

test "Phase 1.4: FMA3 Super-Optimization (f64_mul + f64_add -> f64_fma)" {
    const allocator = std.testing.allocator;
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var bb = BasicBlock.init(allocator, 0);

    // v10 = f64.mul(v11, v12)
    // v13 = f64.add(v14, v10)
    try bb.instructions.append(.{
        .op = .f64_mul,
        .dst = .{ .vreg = 10 },
        .src1 = .{ .vreg = 11 },
        .src2 = .{ .vreg = 12 },
    });

    try bb.instructions.append(.{
        .op = .f64_add,
        .dst = .{ .vreg = 13 },
        .src1 = .{ .vreg = 14 },
        .src2 = .{ .vreg = 10 },
    });

    try cfg.blocks.append(bb);

    const fused_count = simd_opt.performFmaSuperOptimization(&cfg);
    try std.testing.expectEqual(@as(usize, 1), fused_count);

    const instrs = cfg.blocks.items[0].instructions.items;
    try std.testing.expectEqual(ir.IrOpcode.nop, instrs[0].op);
    try std.testing.expectEqual(ir.IrOpcode.f64_fma, instrs[1].op);
    try std.testing.expectEqual(@as(u32, 11), instrs[1].src1.vreg);
    try std.testing.expectEqual(@as(u32, 12), instrs[1].src2.vreg);
    try std.testing.expectEqual(@as(u64, 14), instrs[1].extra);
}

test "Phase 1.4: AVX-512 Vectorization (3-way Bitwise Select -> VPTERNLOGD)" {
    const allocator = std.testing.allocator;
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var bb = BasicBlock.init(allocator, 0);

    // (A & B) | (~A & C)
    try bb.instructions.append(.{
        .op = .simd_v128_and,
        .dst = .{ .vreg = 20 },
        .src1 = .{ .vreg = 21 },
        .src2 = .{ .vreg = 22 },
    });
    try bb.instructions.append(.{
        .op = .simd_v128_not,
        .dst = .{ .vreg = 23 },
        .src1 = .{ .vreg = 21 },
    });
    try bb.instructions.append(.{
        .op = .simd_v128_or,
        .dst = .{ .vreg = 24 },
        .src1 = .{ .vreg = 20 },
        .src2 = .{ .vreg = 23 },
    });

    try cfg.blocks.append(bb);

    const vec_count = simd_opt.performAvx512Vectorization(&cfg);
    try std.testing.expectEqual(@as(usize, 1), vec_count);

    const instrs = cfg.blocks.items[0].instructions.items;
    try std.testing.expectEqual(ir.IrOpcode.avx512_vpternlogd, instrs[0].op);
    try std.testing.expectEqual(@as(u64, 0xCA), instrs[0].extra); // Truth table 0xCA for bitwise select
    try std.testing.expectEqual(ir.IrOpcode.nop, instrs[1].op);
    try std.testing.expectEqual(ir.IrOpcode.nop, instrs[2].op);
}

test "Phase 1.4: Native x86_64 Execution of FMA3 Machine Code (f32_fma / f64_fma)" {
    if (builtin.cpu.arch != .x86_64 or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) {
        return;
    }

    const allocator = std.testing.allocator;
    const X64Encoder = zygos.jit_impl.X64Encoder;
    const X64Reg = zygos.jit_impl.X64Reg;

    var encoder = X64Encoder.init(allocator);
    defer encoder.deinit();

    // ABI C args: Windows (rcx, rdx, r8), SysV (rdi, rsi, rdx) -> return f32 bits in rax
    const arg0 = if (builtin.os.tag == .windows) @backingInt(X64Reg.rcx) else @backingInt(X64Reg.rdi);
    const arg1 = if (builtin.os.tag == .windows) @backingInt(X64Reg.rdx) else @backingInt(X64Reg.rsi);
    const arg2 = if (builtin.os.tag == .windows) @backingInt(X64Reg.r8) else @backingInt(X64Reg.rdx);

    try encoder.encode(.{
        .kind = .f32_fma_helper,
        .rd = @backingInt(X64Reg.rax),
        .rn = arg0,
        .rm = arg1,
        .imm = arg2,
        .op_size = 32,
    });
    try encoder.encode(.{ .kind = .ret });

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
    defer jit_mem.deinit();
    _ = try jit_mem.writeCode(encoder.getCode());
    try jit_mem.protectAndFlush();

    const Fma32Fn = *const fn (a_bits: u32, b_bits: u32, c_bits: u32) callconv(.c) u32;
    const fn_ptr: Fma32Fn = @ptrCast(jit_mem.getExecutablePtr());

    // 2.5 * 4.0 + 1.25 = 11.25
    const a: u32 = @bitCast(@as(f32, 2.5));
    const b: u32 = @bitCast(@as(f32, 4.0));
    const c: u32 = @bitCast(@as(f32, 1.25));
    const res_bits = fn_ptr(a, b, c);
    const res_f32: f32 = @bitCast(res_bits);
    try std.testing.expectApproxEqAbs(@as(f32, 11.25), res_f32, 1e-6);
}

test "Tier 2 Packed SIMD FMA3: f32x4.mul + f32x4.add lowers to simd_f32x4_fma and vfmadd231ps" {
    const allocator = std.testing.allocator;
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var bb = BasicBlock.init(allocator, 0);
    try bb.instructions.append(.{
        .op = .other,
        .dst = .{ .vreg = 0 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
        .alignment = simd_opt.simd_f32x4_mul_tag,
    });
    try bb.instructions.append(.{
        .op = .other,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 0 },
        .src2 = .{ .vreg = 4 },
        .alignment = simd_opt.simd_f32x4_add_tag,
    });
    try cfg.blocks.append(bb);

    const fused = simd_opt.performFmaSuperOptimization(&cfg);
    try std.testing.expectEqual(@as(usize, 1), fused);

    const instrs = cfg.blocks.items[0].instructions.items;
    try std.testing.expectEqual(ir.IrOpcode.nop, instrs[0].op);
    try std.testing.expectEqual(ir.IrOpcode.simd_f32x4_fma, instrs[1].op);
    try std.testing.expectEqual(@as(u16, 1), instrs[1].src1.vreg);
    try std.testing.expectEqual(@as(u16, 2), instrs[1].src2.vreg);
    try std.testing.expectEqual(@as(u64, 4), instrs[1].extra);

    if (comptime builtin.cpu.arch != .x86_64 or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) {
        return;
    }

    // Verify instruction selector lowers both fused .simd_f32x4_fma and unfused pair to .relaxed_fma_helper
    var reg_map = [_]u8{ 0, 1, 2, 0, 3 };
    var mach_fused = try zygos.jit.instruction_selector.selectInstructionsX64(allocator, &cfg, &reg_map, 0, 0, 0, 0);
    defer mach_fused.deinit();
    var saw_relaxed_fma = false;
    for (mach_fused.items) |mi| {
        if (mi.kind == .relaxed_fma_helper and mi.op_size == 128) saw_relaxed_fma = true;
    }
    try std.testing.expect(saw_relaxed_fma);

    // Emit machine code and verify VEX 3-byte vfmadd231ps bytes + native execution
    const X64Encoder = zygos.jit_impl.X64Encoder;
    const X64Reg = zygos.jit_impl.X64Reg;
    var encoder = X64Encoder.init(allocator);
    defer encoder.deinit();

    const arg1 = if (builtin.os.tag == .windows) @backingInt(X64Reg.rdx) else @backingInt(X64Reg.rsi);
    const arg2 = if (builtin.os.tag == .windows) @backingInt(X64Reg.r8) else @backingInt(X64Reg.rdx);
    const arg3 = if (builtin.os.tag == .windows) @backingInt(X64Reg.r9) else @backingInt(X64Reg.rcx);

    try zygos.jit.emitPrologueX64(&encoder, 0, 0, &.{});
    try encoder.encode(.{
        .kind = .relaxed_fma_helper,
        .rd = @backingInt(X64Reg.rax),
        .rn = arg1,
        .rm = arg2,
        .imm = arg3,
        .has_index = true,
        .op_size = 128,
    });
    try zygos.jit.emitEpilogueX64(&encoder, &.{});

    const code = encoder.getCode();
    if (zygos.vm.cpu.hasFeature(.fma)) {
        // VEX 3-byte: vfmadd231ps xmm0, xmm1, xmm2 = C4 E2 71 B8 C2
        const vfmadd_seq = [_]u8{ 0xC4, 0xE2, 0x71, 0xB8, 0xC2 };
        try std.testing.expect(std.mem.indexOf(u8, code, &vfmadd_seq) != null);
    }

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
    defer jit_mem.deinit();
    _ = try jit_mem.writeCode(code);
    try jit_mem.protectAndFlush();
    if (jit_mem.interpreter_fallback) return;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var jit_ctx = zygos.jit_impl.JitContext{ .store = &store };

    const SimdFmaFn = *const fn (*zygos.jit_impl.JitContext, *const [4]f32, *const [4]f32, *const [4]f32) callconv(.c) *const [4]f32;
    const fn_ptr: SimdFmaFn = @ptrCast(@alignCast(jit_mem.getExecutablePtr()));

    const va = [4]f32{ 1.5, -2.0, 3.25, 0.5 };
    const vb = [4]f32{ 4.0, 3.5, -2.0, 8.0 };
    const vc = [4]f32{ 0.25, 10.0, 1.5, -1.0 };
    const res_ptr = fn_ptr(&jit_ctx, &va, &vb, &vc);

    try std.testing.expectApproxEqAbs(@as(f32, 6.25), res_ptr[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), res_ptr[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -5.0), res_ptr[2], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), res_ptr[3], 1e-6);
}

test "2026 CPU Frontier: Intel APX (REX2 + EVEX NDD/NF + 32 GPRs) & AVX10.2 Encodings" {
    const allocator = std.testing.allocator;
    const X64Encoder = zygos.jit_impl.X64Encoder;

    var enc = X64Encoder.init(allocator);
    defer enc.deinit();

    // Golden bytes cross-checked with LLVM 21 (-mcpu=x86_64+egpr+ndd+nf+avx10_2):
    // 1. addq %r17, %r16  -> d5 58 01 c8
    try enc.encode(.{ .kind = .add_reg, .rd = 16, .rm = 17, .op_size = 64 });
    // 2. movq %r18, %r19  -> d5 58 89 d3
    try enc.encode(.{ .kind = .mov_reg, .rd = 19, .rn = 18, .op_size = 64 });
    // 3. sete %r16b (+ movzbl) -> d5 90 94 c0 d5 d0 b6 c0
    try enc.encode(.{ .kind = .sete, .rd = 16 });
    // 4. addq %r20, %r21, %r22 (EVEX NDD Map 4) -> 62 ec cc 10 01 e5
    try enc.emitApxAddNdd(22, 21, 20, true, false);
    // 5. {nf} addq %rax, %r16 (EVEX NF=1 Map 4) -> 62 fc fc 0c 01 c0
    try enc.emitEvexApxNdd(true, 0, 0, 16, false, true, 0, 0x01);
    // 6. imulq %rdx, %r20, %r21 (EVEX NDD Map 4) -> 62 e4 d4 10 af e2
    try enc.emitApxImulNdd(21, 20, 2, true, false);
    // 7. AVX10.2 vpdpbsud %zmm1, %zmm2, %zmm0 -> 62 f2 6e 48 50 c1
    try enc.emitAvx10Vpdpbsud(0, 2, 1, 2);
    // 8. AVX10.2 vminmaxps $0, %ymm1, %ymm2, %ymm0 -> 62 f3 6d 28 52 c1 00
    try enc.emitAvx10Vminmaxps(0, 2, 1, 0, 1);

    const expected = [_]u8{
        0xd5, 0x58, 0x01, 0xc8,
        0xd5, 0x58, 0x89, 0xd3,
        0xd5, 0x90, 0x94, 0xc0,
        0xd5, 0xd0, 0xb6, 0xc0,
        0x62, 0xec, 0xcc, 0x10,
        0x01, 0xe5, 0x62, 0xfc,
        0xfc, 0x0c, 0x01, 0xc0,
        0x62, 0xe4, 0xd4, 0x10,
        0xaf, 0xe2, 0x62, 0xf2,
        0x6e, 0x48, 0x50, 0xc1,
        0x62, 0xf3, 0x6d, 0x28,
        0x52, 0xc1, 0x00,
    };
    try std.testing.expectEqualSlices(u8, &expected, enc.getCode());
    try std.testing.expectEqual(@as(usize, 27), zygos.jit_impl.LinearScanAllocator.x64_apx_allocatable.len);
    _ = zygos.vm.cpu.avx10Version();
}

test "2026 CPU Frontier: ARMv9 SME & SME2 Encodings (SMSTART/SMSTOP/ZERO/FMOPA/BMOPA/MOVA)" {
    const allocator = std.testing.allocator;
    var arm_enc = zygos.jit.Arm64Encoder.init(allocator);
    defer arm_enc.deinit();

    const sme = zygos.jit.codegen_arm64.sve;
    try sme.emitSmstart(&arm_enc, .all); // 0xd503477f
    try sme.emitSmstart(&arm_enc, .sm); // 0xd503437f
    try sme.emitSmstart(&arm_enc, .za); // 0xd503457f
    try sme.emitSmstop(&arm_enc, .all); // 0xd503467f
    try sme.emitSmeZeroZa(&arm_enc, 0xFF); // 0xc00800ff
    try sme.emitSmeFmopa(&arm_enc, 1, 0, 1, 2, 3); // 0x80832041 (fmopa za1.s, p0/m, p1/m, z2.s, z3.s)
    try sme.emitSme2Bmopa(&arm_enc, 0, 0, 1, 0, 1); // 0x80812008 (bmopa za0.s, p0/m, p1/m, z0.s, z1.s)
    try sme.emitSmeMovaTileToVec(&arm_enc, 1, 2, false, 1, 1, 2); // 0xc08228c1
    try sme.emitSmeMovaVecToTile(&arm_enc, 2, false, 2, 1, 3, 4); // 0xc0804c89

    const expected_words = [_]u32{
        0xd503477f, 0xd503437f, 0xd503457f, 0xd503467f,
        0xc00800ff, 0x80832041, 0x80812008, 0xc08228c1,
        0xc0804c89,
    };
    const raw = arm_enc.getCode();
    try std.testing.expectEqual(expected_words.len * 4, raw.len);
    for (expected_words, 0..) |w, idx| {
        try std.testing.expectEqual(w, std.mem.readInt(u32, raw[idx * 4 ..][0..4], .little));
    }

    _ = zygos.vm.cpu.hasFeature(.sme);
    _ = zygos.vm.cpu.hasFeature(.sme2);
}
