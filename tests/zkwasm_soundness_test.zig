const std = @import("std");
const zygos = @import("zygos");
const zk = zygos.zk;

const Fp = zk.Fp;
const Fp2 = zk.Fp2;
const CpuCol = zk.trace_schema.CpuCol;
const MemCol = zk.trace_schema.MemCol;
const MEM_OFF = zk.trace_schema.NUM_CPU_COLS;
const PreparedProgram = zk.PreparedProgram;
const LookupTableData = zk.LookupTableData;
const MultiChipTrace = zk.MultiChipTrace;
const ZkWasmProver = zk.ZkWasmProver;
const ZkWasmVerifier = zk.ZkWasmVerifier;

const fx = @import("zkwasm_soundness_fixtures.zig");
const fib_wasm = fx.fib_wasm;
const mul64_wasm = fx.mul64_wasm;
const const32_wasm = fx.const32_wasm;
const div_wasm = fx.div_wasm;
const sl_wasm = fx.sl_wasm;
const indirect_signext_wasm = fx.indirect_signext_wasm;
const i64_unreach_wasm = fx.i64_unreach_wasm;
const cmp3_wasm = fx.cmp3_wasm;
const rot_wasm = fx.rot_wasm;
const bitcnt_wasm = fx.bitcnt_wasm;
const mcpy_wasm = fx.mcpy_wasm;
const alias_wasm = fx.alias_wasm;
const max_pages_512_wasm = fx.max_pages_512_wasm;
const buildTracedProgram = fx.buildTracedProgram;
const forgeCmpOutputOneToZero = fx.forgeCmpOutputOneToZero;

test "soundness 1: forged local.get/DST/OUT propagation rejected by LogUp and AIR" {
    const alloc = std.testing.allocator;
    var ctx = try buildTracedProgram(alloc, &fib_wasm, "fib", &.{10});
    defer {
        ctx.tr.deinit();
        ctx.lkp.deinit(alloc);
        ctx.prog.deinit();
    }
    try std.testing.expectEqual(@as(i64, 55), ctx.out);

    for (0..ctx.tr.exec_domain_len) |r| {
        if (ctx.tr.exec_cols[CpuCol.OPCODE][r].val == 0x20) {
            ctx.tr.exec_cols[CpuCol.DST0][r] = Fp.init(999);
        }
    }
    ctx.tr.exec_cols[CpuCol.OUT0][ctx.tr.exec_domain_len - 1] = Fp.init(999);

    var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "fib", &.{10}, 999);
    defer forged.deinit(alloc);
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "fib", &.{10}, 999));
}

test "soundness 2: forged stack/SP/FP/PC control flow is rejected" {
    const alloc = std.testing.allocator;
    var ctx = try buildTracedProgram(alloc, &fib_wasm, "fib", &.{6});
    defer {
        ctx.tr.deinit();
        ctx.lkp.deinit(alloc);
        ctx.prog.deinit();
    }
    ctx.tr.exec_cols[CpuCol.PC][1] = ctx.tr.exec_cols[CpuCol.PC][1].add(Fp.ONE);
    ctx.tr.exec_cols[CpuCol.SP][2] = ctx.tr.exec_cols[CpuCol.SP][2].add(Fp.ONE);

    var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "fib", &.{6}, ctx.out);
    defer forged.deinit(alloc);
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "fib", &.{6}, ctx.out));
}

test "soundness 3: forged i64.mul result via ALU carry/limbs is rejected" {
    const alloc = std.testing.allocator;
    var ctx = try buildTracedProgram(alloc, &mul64_wasm, "mul", &.{ 3, 4 });
    defer {
        ctx.tr.deinit();
        ctx.lkp.deinit(alloc);
        ctx.prog.deinit();
    }
    try std.testing.expectEqual(@as(i64, 12), ctx.out);

    for (0..ctx.tr.exec_domain_len) |r| {
        if (ctx.tr.exec_cols[CpuCol.OPCODE][r].val == 0x7E) {
            ctx.tr.exec_cols[CpuCol.DST0][r] = Fp.init(999);
            ctx.tr.exec_cols[CpuCol.ALU_CARRY0][r] = Fp.init(42);
            break;
        }
    }
    ctx.tr.exec_cols[CpuCol.OUT0][ctx.tr.exec_domain_len - 1] = Fp.init(999);

    var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "mul", &.{ 3, 4 }, 999);
    defer forged.deinit(alloc);
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "mul", &.{ 3, 4 }, 999));
}

test "soundness 4: forged i32.div_s quotient/remainder witness is rejected" {
    const alloc = std.testing.allocator;
    var ctx = try buildTracedProgram(alloc, &div_wasm, "divs", &.{ -21, 5 });
    defer {
        ctx.tr.deinit();
        ctx.lkp.deinit(alloc);
        ctx.prog.deinit();
    }
    try std.testing.expectEqual(@as(i64, -4), ctx.out);

    for (0..ctx.tr.exec_domain_len) |r| {
        if (ctx.tr.exec_cols[CpuCol.OPCODE][r].val == 0x6D) {
            ctx.tr.exec_cols[CpuCol.ALU_Q0][r] = ctx.tr.exec_cols[CpuCol.ALU_Q0][r].add(Fp.ONE);
            ctx.tr.exec_cols[CpuCol.ALU_R0][r] = ctx.tr.exec_cols[CpuCol.ALU_R0][r].add(Fp.ONE);
            break;
        }
    }
    var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "divs", &.{ -21, 5 }, -4);
    defer forged.deinit(alloc);
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "divs", &.{ -21, 5 }, -4));
}

test "soundness 5: forged i32.const literal or tampered ROM multiplicity is rejected" {
    const alloc = std.testing.allocator;
    var ctx = try buildTracedProgram(alloc, &const32_wasm, "val", &.{});
    defer {
        ctx.tr.deinit();
        ctx.lkp.deinit(alloc);
        ctx.prog.deinit();
    }
    ctx.tr.rom_mult[0] = ctx.tr.rom_mult[0].add(Fp.ONE);
    ctx.tr.exec_cols[CpuCol.DST0][0] = Fp.init(999);
    ctx.tr.exec_cols[CpuCol.OUT0][ctx.tr.exec_domain_len - 1] = Fp.init(999);

    var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "val", &.{}, 999);
    defer forged.deinit(alloc);
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "val", &.{}, 999));
}

test "soundness 6: forged linear RAM Read-After-Write consistency is rejected" {
    const alloc = std.testing.allocator;
    var ctx = try buildTracedProgram(alloc, &sl_wasm, "sl", &.{42});
    defer {
        ctx.tr.deinit();
        ctx.lkp.deinit(alloc);
        ctx.prog.deinit();
    }
    ctx.tr.exec_cols[MEM_OFF + MemCol.L0][0] = Fp.init(777);
    ctx.tr.exec_cols[MEM_OFF + MemCol.IS_NEW_READ][0] = Fp.ONE;

    var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "sl", &.{42}, 42);
    defer forged.deinit(alloc);
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "sl", &.{42}, 42));
}

test "soundness 7: FRI half-domain interpolation & PoW bypass attempts are rejected" {
    const alloc = std.testing.allocator;
    var prog = try PreparedProgram.compile(alloc, &fib_wasm);
    defer prog.deinit();
    var lkp = try LookupTableData.build(alloc);
    defer lkp.deinit(alloc);
    var proof = try ZkWasmProver.provePrepared(alloc, &prog, &lkp, "fib", &.{6});
    defer proof.deinit(alloc);

    // Corrupt bilateral pair opening half_b (breaks bilateral x / -x FRI consistency).
    proof.phase1_open.exec_main.fp_b[0].val +%= 1;
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &lkp, "fib", &.{6}, 8));
    proof.phase1_open.exec_main.fp_b[0].val -%= 1;

    // Corrupt PoW nonce (breaks grind_bits Transcript binding).
    proof.fri_proof.pow_nonce +%= 1;
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &lkp, "fib", &.{6}, 8));
    proof.fri_proof.pow_nonce -%= 1;

    // Corrupt Phase 2 LogUp running sum balance.
    proof.exec_sums[0] = proof.exec_sums[0].add(Fp2.ONE);
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &lkp, "fib", &.{6}, 8));
    proof.exec_sums[0] = proof.exec_sums[0].sub(Fp2.ONE);

    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &lkp, "fib", &.{6}, 8));
}

test "soundness 8: forged call_indirect, sub-word load sign-ext, and extend8_s are rejected" {
    const alloc = std.testing.allocator;

    // Verify honest trace first.
    {
        var ctx = try buildTracedProgram(alloc, &indirect_signext_wasm, "test_fn", &.{254});
        defer {
            ctx.tr.deinit();
            ctx.lkp.deinit(alloc);
            ctx.prog.deinit();
        }
        try std.testing.expectEqual(@as(i64, 6), ctx.out);
        var valid_proof = try ZkWasmProver.proveTrace(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "test_fn", &.{254}, ctx.out);
        defer valid_proof.deinit(alloc);
        try std.testing.expect(try ZkWasmVerifier.verify(alloc, &valid_proof, &ctx.prog.vk, &ctx.lkp, "test_fn", &.{254}, ctx.out));
    }

    // (a) Forge call_indirect (0x11) CASE_IDX/TARGET_PC to redirect from slot 1 to slot 0.
    {
        var ctx = try buildTracedProgram(alloc, &indirect_signext_wasm, "test_fn", &.{254});
        defer {
            ctx.tr.deinit();
            ctx.lkp.deinit(alloc);
            ctx.prog.deinit();
        }
        var found_call_indirect = false;
        for (0..ctx.tr.exec_domain_len) |r| {
            if (ctx.tr.exec_cols[CpuCol.SEL_REAL][r].val == 1 and
                ctx.tr.exec_cols[CpuCol.OPCODE][r].val == 0x11 and
                ctx.tr.exec_cols[CpuCol.MICRO_OP][r].val == 0)
            {
                const InitMemCol = zk.wasm_program_vk.InitMemCol;
                for (ctx.prog.init_mem_rows) |ir| {
                    if (ir[InitMemCol.SEL].val == 1 and ir[InitMemCol.SPACE].val == zk.wasm_program_vk.SPACE_TABLE and ir[InitMemCol.ADDR].val == 0) {
                        ctx.tr.exec_cols[CpuCol.ACC0][r] = ir[InitMemCol.L0];
                        ctx.tr.exec_cols[CpuCol.ACC1][r] = ir[InitMemCol.L1];
                        found_call_indirect = true;
                        break;
                    }
                }
                if (found_call_indirect) break;
            }
        }
        try std.testing.expect(found_call_indirect);

        var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "test_fn", &.{254}, ctx.out);
        defer forged.deinit(alloc);
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "test_fn", &.{254}, ctx.out));
    }

    // (b) Forge i32.load8_s (0x2C) final load_limb row as zero-extended (0x00FE instead of 0xFFFFFFFE).
    {
        var ctx = try buildTracedProgram(alloc, &indirect_signext_wasm, "test_fn", &.{254});
        defer {
            ctx.tr.deinit();
            ctx.lkp.deinit(alloc);
            ctx.prog.deinit();
        }
        var found_load8s = false;
        const w0 = CpuCol.writePort(0);
        for (0..ctx.tr.exec_domain_len) |r| {
            if (ctx.tr.exec_cols[CpuCol.SEL_REAL][r].val == 1 and
                ctx.tr.exec_cols[CpuCol.OPCODE][r].val == 0x2C and
                ctx.tr.exec_cols[CpuCol.MICRO_OP][r].val == 2 and
                ctx.tr.exec_cols[CpuCol.IS_FINAL_MICRO][r].val == 1)
            {
                ctx.tr.exec_cols[CpuCol.SIGN_A][r] = Fp.ZERO;
                ctx.tr.exec_cols[CpuCol.DST0][r] = Fp.init(0x00FE);
                ctx.tr.exec_cols[CpuCol.DST1][r] = Fp.ZERO;
                ctx.tr.exec_cols[w0.l0][r] = Fp.init(0x00FE);
                ctx.tr.exec_cols[w0.l1][r] = Fp.ZERO;
                found_load8s = true;
                break;
            }
        }
        try std.testing.expect(found_load8s);
        ctx.tr.exec_cols[CpuCol.OUT0][ctx.tr.exec_domain_len - 1] = Fp.init(262);

        var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "test_fn", &.{254}, 262);
        defer forged.deinit(alloc);
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "test_fn", &.{254}, 262));
    }

    // (c) Forge i32.extend8_s (0xC0) output/sign as unsigned (0x00FE instead of 0xFFFFFFFE).
    {
        var ctx = try buildTracedProgram(alloc, &indirect_signext_wasm, "test_fn", &.{254});
        defer {
            ctx.tr.deinit();
            ctx.lkp.deinit(alloc);
            ctx.prog.deinit();
        }
        var found_extend8s = false;
        const w0 = CpuCol.writePort(0);
        for (0..ctx.tr.exec_domain_len) |r| {
            if (ctx.tr.exec_cols[CpuCol.SEL_REAL][r].val == 1 and
                ctx.tr.exec_cols[CpuCol.OPCODE][r].val == 0xC0 and
                ctx.tr.exec_cols[CpuCol.MICRO_OP][r].val == 0)
            {
                ctx.tr.exec_cols[CpuCol.SIGN_A][r] = Fp.ZERO;
                ctx.tr.exec_cols[CpuCol.DST0][r] = Fp.init(0x00FE);
                ctx.tr.exec_cols[CpuCol.DST1][r] = Fp.ZERO;
                ctx.tr.exec_cols[w0.l0][r] = Fp.init(0x00FE);
                ctx.tr.exec_cols[w0.l1][r] = Fp.ZERO;
                found_extend8s = true;
                break;
            }
        }
        try std.testing.expect(found_extend8s);
        ctx.tr.exec_cols[CpuCol.OUT0][ctx.tr.exec_domain_len - 1] = Fp.init(262);

        var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "test_fn", &.{254}, 262);
        defer forged.deinit(alloc);
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "test_fn", &.{254}, 262));
    }
}

test "soundness 9: unreachable execution, 64-bit sign-ext forgeries, and cross-program VK mismatch rejected" {
    const alloc = std.testing.allocator;
    const RomCol = zk.wasm_program_vk.RomCol;

    // Cross-program ProgramVk mismatch must reject.
    {
        var fib_prog = try PreparedProgram.compile(alloc, &fib_wasm);
        defer fib_prog.deinit();
        var ctx = try buildTracedProgram(alloc, &i64_unreach_wasm, "go64", &.{ 0, -2 });
        defer {
            ctx.tr.deinit();
            ctx.lkp.deinit(alloc);
            ctx.prog.deinit();
        }
        try std.testing.expectEqual(@as(i64, -6), ctx.out);
        var proof = try ZkWasmProver.proveTrace(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "go64", &.{ 0, -2 }, ctx.out);
        defer proof.deinit(alloc);
        try std.testing.expect(try ZkWasmVerifier.verify(alloc, &proof, &ctx.prog.vk, &ctx.lkp, "go64", &.{ 0, -2 }, ctx.out));
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &proof, &fib_prog.vk, &ctx.lkp, "go64", &.{ 0, -2 }, ctx.out));
    }

    // (a) Forge execution touching unreachable (0x00, RomCol.SEL = 0) row in ROM.
    {
        var ctx = try buildTracedProgram(alloc, &i64_unreach_wasm, "go64", &.{ 0, -2 });
        defer {
            ctx.tr.deinit();
            ctx.lkp.deinit(alloc);
            ctx.prog.deinit();
        }
        var unreach_pc: ?u64 = null;
        var unreach_rom_idx: ?usize = null;
        for (ctx.prog.rom_rows, 0..) |rr, ri| {
            if (rr[RomCol.OPCODE].val == 0x00 and rr[RomCol.PC].val != 0) {
                unreach_pc = rr[RomCol.PC].val;
                unreach_rom_idx = ri;
                break;
            }
        }
        try std.testing.expect(unreach_pc != null);
        ctx.tr.exec_cols[CpuCol.OPCODE][1] = Fp.ZERO;
        ctx.tr.exec_cols[CpuCol.PC][1] = Fp.init(unreach_pc.?);
        ctx.tr.rom_mult[unreach_rom_idx.?] = ctx.tr.rom_mult[unreach_rom_idx.?].add(Fp.ONE);

        var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "go64", &.{ 0, -2 }, ctx.out);
        defer forged.deinit(alloc);
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "go64", &.{ 0, -2 }, ctx.out));
    }

    // (b) Forge i64.load32_s (0x34) upper 32 bits as zero-extended (0x00000000_FFFFFFFE).
    {
        var ctx = try buildTracedProgram(alloc, &i64_unreach_wasm, "go64", &.{ 0, -2 });
        defer {
            ctx.tr.deinit();
            ctx.lkp.deinit(alloc);
            ctx.prog.deinit();
        }
        const w0 = CpuCol.writePort(0);
        var found = false;
        for (0..ctx.tr.exec_domain_len) |r| {
            if (ctx.tr.exec_cols[CpuCol.SEL_REAL][r].val == 1 and
                ctx.tr.exec_cols[CpuCol.OPCODE][r].val == 0x34 and
                ctx.tr.exec_cols[CpuCol.MICRO_OP][r].val == 2 and
                ctx.tr.exec_cols[CpuCol.IS_FINAL_MICRO][r].val == 1)
            {
                ctx.tr.exec_cols[CpuCol.SIGN_A][r] = Fp.ZERO;
                ctx.tr.exec_cols[CpuCol.DST2][r] = Fp.ZERO;
                ctx.tr.exec_cols[CpuCol.DST3][r] = Fp.ZERO;
                ctx.tr.exec_cols[w0.l2][r] = Fp.ZERO;
                ctx.tr.exec_cols[w0.l3][r] = Fp.ZERO;
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
        const last = ctx.tr.exec_domain_len - 1;
        ctx.tr.exec_cols[CpuCol.OUT2][last] = Fp.ZERO;
        ctx.tr.exec_cols[CpuCol.OUT3][last] = Fp.ZERO;

        var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "go64", &.{ 0, -2 }, 4294967290);
        defer forged.deinit(alloc);
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "go64", &.{ 0, -2 }, 4294967290));
    }

    // (c) Forge i64.extend8_s (0xC2) and i64.extend32_s (0xC4) as unsigned.
    for ([_]u8{ 0xC2, 0xC4 }) |op| {
        var ctx = try buildTracedProgram(alloc, &i64_unreach_wasm, "go64", &.{ 0, -2 });
        defer {
            ctx.tr.deinit();
            ctx.lkp.deinit(alloc);
            ctx.prog.deinit();
        }
        const w0 = CpuCol.writePort(0);
        var found = false;
        for (0..ctx.tr.exec_domain_len) |r| {
            if (ctx.tr.exec_cols[CpuCol.SEL_REAL][r].val == 1 and
                ctx.tr.exec_cols[CpuCol.OPCODE][r].val == op and
                ctx.tr.exec_cols[CpuCol.MICRO_OP][r].val == 0)
            {
                ctx.tr.exec_cols[CpuCol.SIGN_A][r] = Fp.ZERO;
                if (op == 0xC2) {
                    ctx.tr.exec_cols[CpuCol.DST0][r] = Fp.init(0x00FE);
                    ctx.tr.exec_cols[CpuCol.DST1][r] = Fp.ZERO;
                    ctx.tr.exec_cols[w0.l0][r] = Fp.init(0x00FE);
                    ctx.tr.exec_cols[w0.l1][r] = Fp.ZERO;
                }
                ctx.tr.exec_cols[CpuCol.DST2][r] = Fp.ZERO;
                ctx.tr.exec_cols[CpuCol.DST3][r] = Fp.ZERO;
                ctx.tr.exec_cols[w0.l2][r] = Fp.ZERO;
                ctx.tr.exec_cols[w0.l3][r] = Fp.ZERO;
                found = true;
                break;
            }
        }
        try std.testing.expect(found);

        var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "go64", &.{ 0, -2 }, ctx.out);
        defer forged.deinit(alloc);
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "go64", &.{ 0, -2 }, ctx.out));
    }
}

test "soundness 10: alu_cmp mode swap (lt_s -> eq), 32-bit CMP_DIFF2 forgery, and eqz spoof rejected" {
    const alloc = std.testing.allocator;
    const u8_mult = zk.trace_schema.LookupMultCol.U8;

    // (a) Mode-swap forgery on i32.lt_s(-5, 3): switch cm[2] -> cm[0] ('eq') with full LogUp-consistent output=0.
    {
        var ctx = try buildTracedProgram(alloc, &cmp3_wasm, "lts", &.{ -5, 3 });
        defer {
            ctx.tr.deinit();
            ctx.lkp.deinit(alloc);
            ctx.prog.deinit();
        }
        try std.testing.expectEqual(@as(i64, 1), ctx.out);
        ctx.tr.exec_cols[CpuCol.ALU_Q0 + 2][2] = Fp.ZERO;
        ctx.tr.exec_cols[CpuCol.ALU_Q0][2] = Fp.ONE;
        forgeCmpOutputOneToZero(&ctx.tr, 2);

        var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "lts", &.{ -5, 3 }, 0);
        defer forged.deinit(alloc);
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "lts", &.{ -5, 3 }, 0));
    }

    // (b) 32-bit equal-operand CMP_DIFF2 forgery on i32.eq(5, 5): claim 5 != 5 with full LogUp-consistent output=0.
    {
        var ctx = try buildTracedProgram(alloc, &cmp3_wasm, "eq", &.{ 5, 5 });
        defer {
            ctx.tr.deinit();
            ctx.lkp.deinit(alloc);
            ctx.prog.deinit();
        }
        try std.testing.expectEqual(@as(i64, 1), ctx.out);
        ctx.tr.exec_cols[CpuCol.EQ_FLAG][2] = Fp.ZERO;
        ctx.tr.exec_cols[CpuCol.LT_FLAG][2] = Fp.ZERO;
        ctx.tr.exec_cols[CpuCol.CMP_DIFF0 + 2][2] = Fp.ONE;
        ctx.tr.exec_cols[CpuCol.CMP_BYTES0 + 4][2] = Fp.ONE;
        ctx.tr.lookup_mult[u8_mult][0].val -= 1;
        ctx.tr.lookup_mult[u8_mult][1].val += 1;
        ctx.tr.exec_cols[CpuCol.INV_NZ_X][2] = Fp.ONE;
        forgeCmpOutputOneToZero(&ctx.tr, 2);

        var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "eq", &.{ 5, 5 }, 0);
        defer forged.deinit(alloc);
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "eq", &.{ 5, 5 }, 0));
    }

    // (c) Unary i32.eqz(0) with forged cm[0]=0 / cm[1]=1 mode swap (claiming 0 != 0 -> output=1 vs spoofed R1_EN=1).
    {
        var ctx = try buildTracedProgram(alloc, &cmp3_wasm, "eqz", &.{0});
        defer {
            ctx.tr.deinit();
            ctx.lkp.deinit(alloc);
            ctx.prog.deinit();
        }
        try std.testing.expectEqual(@as(i64, 1), ctx.out);
        ctx.tr.exec_cols[CpuCol.ALU_Q0][1] = Fp.ZERO;
        ctx.tr.exec_cols[CpuCol.ALU_Q0 + 1][1] = Fp.ONE;
        forgeCmpOutputOneToZero(&ctx.tr, 1);

        var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "eqz", &.{0}, 0);
        defer forged.deinit(alloc);
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "eqz", &.{0}, 0));
    }
}

test "soundness 11: forged rotl, popcnt, clz, and memory.copy proofs rejected by STARK verifier" {
    const alloc = std.testing.allocator;
    const u8_m = zk.trace_schema.LookupMultCol.U8;
    const pop_m = zk.trace_schema.LookupMultCol.POPCNT;

    // (a) Forge i32.rotl(0x12345678, 8) output from 0x34567812 to 0 while keeping U8 LogUp balanced.
    {
        var ctx = try buildTracedProgram(alloc, &rot_wasm, "rot", &.{ 0x12345678, 8 });
        defer {
            ctx.tr.deinit();
            ctx.lkp.deinit(alloc);
            ctx.prog.deinit();
        }
        try std.testing.expectEqual(@as(i64, 0x34567812), ctx.out);
        var found = false;
        for (0..ctx.tr.exec_domain_len) |r| {
            if (ctx.tr.exec_cols[CpuCol.SEL_REAL][r].val == 1 and ctx.tr.exec_cols[CpuCol.OPCODE][r].val == 0x77) {
                for (0..4) |bi| {
                    const b: usize = @intCast(ctx.tr.exec_cols[CpuCol.DST_BYTES0 + bi][r].val);
                    ctx.tr.lookup_mult[u8_m][b] = Fp.sub(ctx.tr.lookup_mult[u8_m][b], Fp.ONE);
                    ctx.tr.lookup_mult[u8_m][0] = Fp.add(ctx.tr.lookup_mult[u8_m][0], Fp.ONE);
                    ctx.tr.exec_cols[CpuCol.DST_BYTES0 + bi][r] = Fp.ZERO;
                }
                ctx.tr.exec_cols[CpuCol.DST0][r] = Fp.ZERO;
                ctx.tr.exec_cols[CpuCol.DST1][r] = Fp.ZERO;
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
        const last = ctx.tr.exec_domain_len - 1;
        ctx.tr.exec_cols[CpuCol.OUT0][last] = Fp.ZERO;
        ctx.tr.exec_cols[CpuCol.OUT1][last] = Fp.ZERO;

        var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "rot", &.{ 0x12345678, 8 }, 0);
        defer forged.deinit(alloc);
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "rot", &.{ 0x12345678, 8 }, 0));
    }

    // (b) Forge i32.popcnt(0xFF0F) result (12 -> 13) with balanced U8 + tampered POPCNT8 bus.
    {
        var ctx = try buildTracedProgram(alloc, &bitcnt_wasm, "pop", &.{0xFF0F});
        defer {
            ctx.tr.deinit();
            ctx.lkp.deinit(alloc);
            ctx.prog.deinit();
        }
        try std.testing.expectEqual(@as(i64, 12), ctx.out);
        var found = false;
        for (0..ctx.tr.exec_domain_len) |r| {
            if (ctx.tr.exec_cols[CpuCol.SEL_REAL][r].val == 1 and
                ctx.tr.exec_cols[CpuCol.OPCODE][r].val == 0x69 and
                ctx.tr.exec_cols[CpuCol.IS_FINAL_MICRO][r].val == 1)
            {
                ctx.tr.lookup_mult[u8_m][12] = Fp.sub(ctx.tr.lookup_mult[u8_m][12], Fp.ONE);
                ctx.tr.lookup_mult[u8_m][13] = Fp.add(ctx.tr.lookup_mult[u8_m][13], Fp.ONE);
                ctx.tr.exec_cols[CpuCol.DST_BYTES0][r] = Fp.init(13);
                ctx.tr.exec_cols[CpuCol.DST0][r] = Fp.init(13);
                ctx.tr.lookup_mult[pop_m][0xFF] = Fp.add(ctx.tr.lookup_mult[pop_m][0xFF], Fp.ONE);
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
        ctx.tr.exec_cols[CpuCol.OUT0][ctx.tr.exec_domain_len - 1] = Fp.init(13);

        var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "pop", &.{0xFF0F}, 13);
        defer forged.deinit(alloc);
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "pop", &.{0xFF0F}, 13));
    }

    // (c) Forge i32.clz(0x100) result (23 -> 24) while keeping U8 LogUp balanced.
    {
        var ctx = try buildTracedProgram(alloc, &bitcnt_wasm, "clz", &.{0x100});
        defer {
            ctx.tr.deinit();
            ctx.lkp.deinit(alloc);
            ctx.prog.deinit();
        }
        try std.testing.expectEqual(@as(i64, 23), ctx.out);
        var found = false;
        for (0..ctx.tr.exec_domain_len) |r| {
            if (ctx.tr.exec_cols[CpuCol.SEL_REAL][r].val == 1 and ctx.tr.exec_cols[CpuCol.OPCODE][r].val == 0x67) {
                ctx.tr.lookup_mult[u8_m][23] = Fp.sub(ctx.tr.lookup_mult[u8_m][23], Fp.ONE);
                ctx.tr.lookup_mult[u8_m][24] = Fp.add(ctx.tr.lookup_mult[u8_m][24], Fp.ONE);
                ctx.tr.exec_cols[CpuCol.DST_BYTES0][r] = Fp.init(24);
                ctx.tr.exec_cols[CpuCol.DST0][r] = Fp.init(24);
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
        ctx.tr.exec_cols[CpuCol.OUT0][ctx.tr.exec_domain_len - 1] = Fp.init(24);

        var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "clz", &.{0x100}, 24);
        defer forged.deinit(alloc);
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "clz", &.{0x100}, 24));
    }

    // (d) Forge memory.copy overlap direction flag (LT_FLAG) on 0xFC 0x0A.
    {
        var ctx = try buildTracedProgram(alloc, &mcpy_wasm, "mcpy", &.{});
        defer {
            ctx.tr.deinit();
            ctx.lkp.deinit(alloc);
            ctx.prog.deinit();
        }
        try std.testing.expectEqual(@as(i64, 0x00123434), ctx.out);
        var found = false;
        for (0..ctx.tr.exec_domain_len) |r| {
            if (ctx.tr.exec_cols[CpuCol.SEL_REAL][r].val == 1 and
                ctx.tr.exec_cols[CpuCol.OPCODE][r].val == 0xFC and
                ctx.tr.exec_cols[CpuCol.MICRO_OP][r].val == 0)
            {
                const cur_lt = ctx.tr.exec_cols[CpuCol.LT_FLAG][r].val;
                ctx.tr.exec_cols[CpuCol.LT_FLAG][r] = Fp.init(1 - cur_lt);
                found = true;
                break;
            }
        }
        try std.testing.expect(found);

        var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "mcpy", &.{}, ctx.out);
        defer forged.deinit(alloc);
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "mcpy", &.{}, ctx.out));
    }
}

test "soundness 12: forged W1 write injection into SPACE_TABLE bypassing call_indirect rejected" {
    const alloc = std.testing.allocator;
    const SPACE_TABLE = zk.wasm_program_vk.SPACE_TABLE;
    const mb = MEM_OFF;
    const mc = MemCol;
    const u8_m = zk.trace_schema.LookupMultCol.U8;

    var ctx = try buildTracedProgram(alloc, &fx.const_f_wasm, "f", &.{});
    defer {
        ctx.tr.deinit();
        ctx.lkp.deinit(alloc);
        ctx.prog.deinit();
    }
    try std.testing.expectEqual(@as(i64, 7), ctx.out);

    var const_row: ?usize = null;
    for (0..ctx.tr.exec_domain_len) |r| {
        if (ctx.tr.exec_cols[CpuCol.SEL_REAL][r].val == 1 and ctx.tr.exec_cols[CpuCol.OPCODE][r].val == 0x41) {
            const_row = r;
            break;
        }
    }
    const r_cpu = const_row orelse return error.TestUnexpectedResult;

    var last_mem: usize = 0;
    while (last_mem < ctx.tr.exec_domain_len and ctx.tr.exec_cols[mb + mc.SEL][last_mem].val == 1) : (last_mem += 1) {}
    try std.testing.expect(last_mem > 0 and last_mem < ctx.tr.exec_domain_len);
    const prev_r = last_mem - 1;
    const prev_space = ctx.tr.exec_cols[mb + mc.SPACE][prev_r].val;
    try std.testing.expect(prev_space < SPACE_TABLE);

    const w1 = CpuCol.writePort(1);
    const clk = ctx.tr.exec_cols[CpuCol.CLK][r_cpu].val;
    ctx.tr.exec_cols[w1.en][r_cpu] = Fp.ONE;
    ctx.tr.exec_cols[w1.space][r_cpu] = Fp.init(SPACE_TABLE);
    ctx.tr.exec_cols[w1.addr][r_cpu] = Fp.init(99);
    ctx.tr.exec_cols[w1.l0][r_cpu] = Fp.init(42);

    const diff_s = SPACE_TABLE - prev_space - 1;
    ctx.tr.exec_cols[mb + mc.DIFF_L0][prev_r] = Fp.init(diff_s);
    ctx.tr.exec_cols[mb + mc.DIFF_B0][prev_r] = Fp.init(diff_s);
    ctx.tr.lookup_mult[u8_m][0] = Fp.sub(ctx.tr.lookup_mult[u8_m][0], Fp.ONE);
    ctx.tr.lookup_mult[u8_m][diff_s] = Fp.add(ctx.tr.lookup_mult[u8_m][diff_s], Fp.ONE);

    ctx.tr.exec_cols[mb + mc.SEL][last_mem] = Fp.ONE;
    ctx.tr.exec_cols[mb + mc.SPACE][last_mem] = Fp.init(SPACE_TABLE);
    ctx.tr.exec_cols[mb + mc.ADDR][last_mem] = Fp.init(99);
    ctx.tr.exec_cols[mb + mc.MCLK][last_mem] = Fp.init(clk * 4 + 2);
    ctx.tr.exec_cols[mb + mc.IS_WRITE][last_mem] = Fp.ONE;
    ctx.tr.exec_cols[mb + mc.L0][last_mem] = Fp.init(42);
    ctx.tr.lookup_mult[u8_m][0] = Fp.add(ctx.tr.lookup_mult[u8_m][0], Fp.init(4));

    const ch_a = Fp2.init(Fp.init(1111), Fp.init(2222));
    const ch_g = Fp2.init(Fp.init(3333), Fp.init(4444));
    var aux = try zk.logup.LogupAuxTables.build(alloc, &ctx.prog, &ctx.tr, &ctx.lkp, ch_a, ch_g);
    defer aux.deinit();
    const canon_args = try zk.stark_types.canonicalizeArgs(alloc, ctx.prog.vk.findExport("f").?, &.{});
    defer alloc.free(canon_args);
    const pub_sum = try zk.logup.computePublicArgsLogupSum(ctx.prog.vk.findExport("f").?, canon_args, ch_a, ch_g);
    try std.testing.expect(Fp2.add(aux.totalChipSum(), pub_sum).eql(Fp2.ZERO));

    var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &ctx.prog, &ctx.lkp, &ctx.tr, "f", &.{}, 7);
    defer forged.deinit(alloc);
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &ctx.prog.vk, &ctx.lkp, "f", &.{}, 7));
}

test "soundness 13: RlcFolder bucket separation blocks X=1 pole cancellation in ROM quotient" {
    const alloc = std.testing.allocator;
    const ac = zk.air_constraints;
    const gl = zk.goldilocks;
    const num_rom_cols = zk.wasm_program_vk.NUM_ROM_COLS;

    var prog = try PreparedProgram.compile(alloc, &fib_wasm);
    defer prog.deinit();
    var lkp = try LookupTableData.build(alloc);
    defer lkp.deinit(alloc);
    var exec = try zk.wasm_trace_vm.TraceVm.executeExport(alloc, &prog, "fib", &[_]i64{5});
    defer exec.deinit();
    var tr = try MultiChipTrace.build(alloc, &prog, &exec);
    defer tr.deinit();

    const alpha = Fp2.init(Fp.init(1111), Fp.init(2222));
    const gamma = Fp2.init(Fp.init(3333), Fp.init(4444));
    var aux = try zk.logup.LogupAuxTables.build(alloc, &prog, &tr, &lkp, alpha, gamma);
    defer aux.deinit();

    const rom_len = tr.rom_domain_len;
    const forged_d = Fp2.init(Fp.init(0xABCDEF), Fp.init(0x13572468));
    const true_sum = aux.rom_sums[0];
    const forged_sum = Fp2.sub(true_sum, forged_d);
    const inv_n = Fp2.fromFp(Fp.inv(Fp.init(rom_len)));
    const true_drift = Fp2.mul(true_sum, inv_n);
    const forged_drift = Fp2.mul(forged_sum, inv_n);

    var rom_cs: [num_rom_cols][]const Fp = undefined;
    for (0..num_rom_cols) |ci| rom_cs[ci] = prog.rom_cols[ci];

    // Recover true per-row terms before rewriting rom_aux[0] backwards.
    const row_terms = try alloc.alloc(Fp2, rom_len);
    defer alloc.free(row_terms);
    for (0..rom_len - 1) |r| {
        row_terms[r] = Fp2.add(Fp2.sub(aux.rom_aux[0][r + 1], aux.rom_aux[0][r]), true_drift);
    }
    row_terms[rom_len - 1] = Fp2.add(Fp2.sub(aux.rom_aux[0][0], aux.rom_aux[0][rom_len - 1]), true_drift);

    // Compute s_0 = D * d_0(0) / N and propagate backward s_r = s_{r+1} + forged_drift - true_term_r.
    const batch0 = zk.logup.romBatchAtView(
        ac.LdeView(Fp){ .cols = &rom_cs, .row = 0 },
        Fp2.fromFp(tr.rom_mult[0]),
        alpha,
        gamma,
    );
    const s0 = Fp2.mul(Fp2.mul(forged_d, batch0.dens[0]), inv_n);
    aux.rom_aux[0][0] = s0;
    var next_s = s0;
    var r = rom_len;
    while (r > 1) {
        r -= 1;
        aux.rom_aux[0][r] = Fp2.sub(Fp2.add(next_s, forged_drift), row_terms[r]);
        next_s = aux.rom_aux[0][r];
    }

    const blowup = zk.FRI_BLOWUP;
    const shift = Fp.init(gl.GENERATOR);
    var rom_ldes: [num_rom_cols][]Fp = undefined;
    for (0..num_rom_cols) |ci| {
        rom_ldes[ci] = try gl.extendCosetLde(alloc, prog.rom_cols[ci], blowup, shift);
    }
    defer for (&rom_ldes) |c| alloc.free(c);
    var rom_ldes_cs: [num_rom_cols][]const Fp = undefined;
    for (0..num_rom_cols) |ci| rom_ldes_cs[ci] = rom_ldes[ci];

    const rmult_lde = try gl.extendCosetLde(alloc, tr.rom_mult, blowup, shift);
    defer alloc.free(rmult_lde);
    const rmult_cs = [_][]const Fp{rmult_lde};

    const raux_lde = try gl.extendCosetLdeFp2(alloc, aux.rom_aux[0], blowup, shift);
    defer alloc.free(raux_lde);
    const raux_cs = [_][]const Fp2{raux_lde};

    const forged_drifts = try ac.buildDrifts(alloc, &[_]Fp2{forged_sum}, rom_len);
    defer alloc.free(forged_drifts);

    const legacy_ch = ac.ChallengeSet{
        .alpha = alpha,
        .gamma = gamma,
        .air_beta = Fp2.init(Fp.init(7777), Fp.init(8888)),
        .rho_trans = Fp2.ONE,
        .rho_b0 = Fp2.ONE,
        .rho_blast = Fp2.ONE,
    };
    const qc_legacy = try ac.computeChipQuotientChunksLdeChecked(alloc, rom_len, blowup, shift, legacy_ch, .{ .rom = .{
        .rom_ldes = &rom_ldes_cs,
        .mult_ldes = &rmult_cs,
        .aux_ldes = &raux_cs,
        .drift = forged_drifts[0],
    } }, true);
    for (qc_legacy) |c| alloc.free(c);

    const fixed_ch = ac.ChallengeSet{
        .alpha = alpha,
        .gamma = gamma,
        .air_beta = Fp2.init(Fp.init(7777), Fp.init(8888)),
        .rho_trans = Fp2.init(Fp.init(1919), Fp.init(2323)),
        .rho_b0 = Fp2.init(Fp.init(4141), Fp.init(5959)),
        .rho_blast = Fp2.init(Fp.init(6767), Fp.init(8383)),
    };
    try std.testing.expectError(
        error.NonZeroQuotientRemainder,
        ac.computeChipQuotientChunksLdeChecked(alloc, rom_len, blowup, shift, fixed_ch, .{ .rom = .{
            .rom_ldes = &rom_ldes_cs,
            .mult_ldes = &rmult_cs,
            .aux_ldes = &raux_cs,
            .drift = forged_drifts[0],
        } }, true),
    );
}

test "soundness 14: export_name transcript binding, strict max_pages, canonicalizeArgs bounds, and FriProof/VK wire checks" {
    const alloc = std.testing.allocator;

    var prog = try PreparedProgram.compile(alloc, &alias_wasm);
    defer prog.deinit();
    var lkp = try LookupTableData.build(alloc);
    defer lkp.deinit(alloc);

    var proof_f1 = try ZkWasmProver.provePrepared(alloc, &prog, &lkp, "f1", &[_]i64{41});
    defer proof_f1.deinit(alloc);
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &proof_f1, &prog.vk, &lkp, "f1", &[_]i64{41}, 42));
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &proof_f1, &prog.vk, &lkp, "f2", &[_]i64{41}, 42));

    try std.testing.expectError(error.MemoryLimitExceeded, zk.wasm_decoder.ParsedModule.parse(alloc, &max_pages_512_wasm));

    const exp_f1 = prog.vk.findExport("f1").?;
    const truncated_args = try zk.stark_types.canonicalizeArgs(alloc, exp_f1, &[_]i64{@as(i64, @bitCast(@as(u64, 0xCAFE_0000_0000_0005)))});
    defer alloc.free(truncated_args);
    try std.testing.expectEqual(@as(u64, 5), truncated_args[0]);

    const fri_bytes = try proof_f1.fri_proof.toBytes(alloc);
    defer alloc.free(fri_bytes);
    try std.testing.expectEqual(proof_f1.fri_proof.serializedSize(), fri_bytes.len);

    var bad_fri = zk.goldilocks.WireWriter.init(alloc);
    defer bad_fri.deinit();
    try bad_fri.writeBytes("ZYGF");
    try bad_fri.writeU16(1);
    try bad_fri.writeU64(0);
    try bad_fri.writeU32(1);
    try bad_fri.writeHash(@splat(0));
    try bad_fri.writeU32(0);
    try bad_fri.writeU32(0);
    const bad_fri_slice = try bad_fri.toOwnedSlice();
    defer alloc.free(bad_fri_slice);
    try std.testing.expectError(error.InvalidWireFormat, zk.FriProof.fromBytes(alloc, bad_fri_slice));
}
