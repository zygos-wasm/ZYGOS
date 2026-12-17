const std = @import("std");
const zygos = @import("zygos");
const arm64 = zygos.codegen_arm64;

test "ARM64 JIT Hardening - Instruction Encoding & AAPCS64 Compliance" {
    const allocator = std.testing.allocator;

    var encoder = arm64.Arm64Encoder.init(allocator);
    defer encoder.deinit();

    // 1. Emit AAPCS64 Function Prologue (BTI c, PACIASP, STP X29, X30, [SP, #-16]!, MOV X29, SP)
    try encoder.emitPrologAAPCS64(64);

    // 2. Emit FEAT_LSE Atomic Add, Swap, CAS
    try encoder.emitLdaddal(0, 1, 2, true); // LDADDAL X0, X1, [X2]
    try encoder.emitSwpal(3, 4, 5, true); // SWPAL X3, X4, [X5]
    try encoder.emitCasal(6, 7, 8, true); // CASAL X6, X7, [X8]

    // 3. Emit SVE Predicated Vector Add
    try encoder.emitSveAddVector(0, 1, 2, 3); // ADD Z0.S, P1/M, Z2.S, Z3.S

    // 4. Emit Speculation Barrier ISB & DMB ISH
    try encoder.emitWord(0xD5033FDF); // ISB
    try encoder.emitWord(0xD5033F9F); // DMB ISH

    // 5. Emit 128-bit NEON SIMD Vector Opcodes (FADD, FSUB, ADD, SUB, MUL, AND, ORR, EOR)
    try encoder.emitFaddV128(0, 1, 2);
    try encoder.emitFsubV128(3, 4, 5);
    try encoder.emitI32x4Add(6, 7, 8);
    try encoder.emitI32x4Sub(9, 10, 11);
    try encoder.emitI32x4Mul(12, 13, 14);
    try encoder.emitV128And(15, 16, 17);
    try encoder.emitV128Or(18, 19, 20);
    try encoder.emitV128Xor(21, 22, 23);

    // 6. Emit AAPCS64 Function Epilogue (MOV SP, X29, LDP X29, X30, [SP], #16, AUTIASP, RET)
    try encoder.emitEpilogAAPCS64();

    // 7. Emit encode() pipeline sequence containing store_mem, and_reg, shl_reg, cmp_eq, f_abs, f_copysign, swizzle, relaxed_fma
    const mach_instrs = [_]zygos.jit_impl.MachInstr{
        .{ .kind = .store_mem, .rd = 1, .rn = 2, .imm = 16, .op_size = 64 },
        .{ .kind = .and_reg, .rd = 3, .rn = 4, .rm = 5, .op_size = 64 },
        .{ .kind = .shl_reg, .rd = 6, .rn = 7, .rm = 8, .op_size = 64 },
        .{ .kind = .cmp_eq, .rd = 9, .rn = 10, .rm = 11, .op_size = 64 },
        .{ .kind = .f_abs, .rd = 12, .rn = 13, .op_size = 64 },
        .{ .kind = .f_copysign, .rd = 14, .rn = 15, .rm = 16, .op_size = 64 },
        .{ .kind = .simd_i8x16_swizzle_helper, .rd = 17, .rn = 18, .rm = 19 },
        .{ .kind = .relaxed_swizzle_helper, .rd = 20, .rn = 21, .rm = 22 },
        .{ .kind = .relaxed_fma_helper, .rd = 23, .rn = 24, .rm = 25, .op_size = 64 },
        .{ .kind = .simd_i16x8_add_helper, .rd = 26, .rn = 27, .rm = 28 },
    };

    for (mach_instrs) |mi| {
        try encoder.encode(mi);
    }

    const code = encoder.getCode();
    try std.testing.expect(code.len > 0);
    try std.testing.expectEqual(@as(usize, 0), code.len % 4); // All AArch64 instructions must be 4-byte aligned

    // Verify all emitted instruction words are non-zero
    var offset: usize = 0;
    while (offset < code.len) : (offset += 4) {
        const word = std.mem.readInt(u32, code[offset..][0..4], .little);
        try std.testing.expect(word != 0);
    }

    // Verify Prologue BTI c opcode: 0xD503245F
    const bti_word = std.mem.readInt(u32, code[0..4], .little);
    try std.testing.expectEqual(@as(u32, 0xD503245F), bti_word);

    // Verify Prologue PACIASP opcode: 0xD503233F
    const pac_word = std.mem.readInt(u32, code[4..8], .little);
    try std.testing.expectEqual(@as(u32, 0xD503233F), pac_word);
}

test "ARM64 SVE (p0-p15, z0-z31) and DotProd Bit-Exact Encodings" {
    const allocator = std.testing.allocator;
    var enc = arm64.Arm64Encoder.init(allocator);
    defer enc.deinit();

    try enc.emitSveAddVector(0, 1, 0, 3); // ADD Z0.S, P1/M, Z0.S, Z3.S -> 0x04800460
    try enc.emitSveAddVector(0, 1, 2, 3); // MOV Z0.D, Z2.D (0x04623040) + ADD Z0.S, P1/M, Z0.S, Z3.S (0x04800460)
    try arm64.sve.emitSveAddUnpred(&enc, .s, 0, 2, 3); // ADD Z0.S, Z2.S, Z3.S -> 0x04A30040
    try arm64.sve.emitSveAddPred(&enc, .d, 0, 7, 31); // ADD Z0.D, P7/M, Z0.D, Z31.D -> 0x04C01FE0
    try arm64.sve.emitSveMulPred(&enc, .s, 0, 1, 3); // MUL Z0.S, P1/M, Z0.S, Z3.S -> 0x04900460
    try arm64.sve.emitSveMulPred(&enc, .d, 5, 7, 31); // MUL Z5.D, P7/M, Z5.D, Z31.D -> 0x04D01FE5
    try arm64.sve.emitSvePtrue(&enc, .s, 0, .all); // PTRUE P0.S, ALL -> 0x2598E3E0
    try arm64.sve.emitSvePtrue(&enc, .d, 15, .all); // PTRUE P15.D, ALL -> 0x25D8E3EF
    try arm64.sve.emitSveWhilelt(&enc, .s, 0, 1, 2, false); // WHILELT P0.S, W1, W2 -> 0x25A20420
    try arm64.sve.emitSveWhilelt(&enc, .d, 15, 1, 2, true); // WHILELT P15.D, X1, X2 -> 0x25E2142F
    try arm64.sve.emitNeonSdot(&enc, 0, 1, 2); // SDOT V0.4S, V1.16B, V2.16B -> 0x4E829420
    try arm64.sve.emitNeonUdot(&enc, 0, 1, 2); // UDOT V0.4S, V1.16B, V2.16B -> 0x6E829420
    try arm64.sve.emitSveSdot(&enc, 0, 1, 2); // SDOT Z0.S, Z1.B, Z2.B -> 0x44820020
    try arm64.sve.emitSveUdot(&enc, 0, 1, 2); // UDOT Z0.S, Z1.B, Z2.B -> 0x44820420

    const expected = [_]u32{
        0x04800460,
        0x04623040,
        0x04800460,
        0x04A30040,
        0x04C01FE0,
        0x04900460,
        0x04D01FE5,
        0x2598E3E0,
        0x25D8E3EF,
        0x25A20420,
        0x25E2142F,
        0x4E829420,
        0x6E829420,
        0x44820020,
        0x44820420,
    };
    const code = enc.getCode();
    try std.testing.expectEqual(expected.len * 4, code.len);
    for (expected, 0..) |exp, idx| {
        try std.testing.expectEqual(exp, std.mem.readInt(u32, code[idx * 4 ..][0..4], .little));
    }
}

test "ARM64 MachInstr SVE/DotProd, Multi-Memory, Spectre v4 ISB, and Dirty Page Tracking" {
    const allocator = std.testing.allocator;
    var enc = arm64.Arm64Encoder.init(allocator);
    defer enc.deinit();

    const extra_mach = [_]zygos.jit_impl.MachInstr{
        .{ .kind = .sve_add_vec, .rd = 0, .rn = 2, .rm = 3, .imm = 1 },
        .{ .kind = .sve_sdot, .rd = 0, .rn = 1, .rm = 2 },
        .{ .kind = .sve_udot, .rd = 0, .rn = 1, .rm = 2 },
        .{ .kind = .neon_sdot, .rd = 0, .rn = 1, .rm = 2 },
        .{ .kind = .neon_udot, .rd = 0, .rn = 1, .rm = 2 },
        .{ .kind = .isb },
        .{ .kind = .mark_dirty_page, .rn = 16, .op_size = 4, .mem_offset = -8, .imm = 1 },
    };
    for (extra_mach) |mi| {
        try enc.encode(mi);
    }
    try std.testing.expectEqual(@as(usize, 0), enc.getCode().len % 4);
    try std.testing.expect(enc.getCode().len >= 7 * 4);

    var cfg = zygos.jit_impl.ControlFlowGraph.init(allocator);
    defer cfg.deinit();
    cfg.spectre_mitigation = true;
    cfg.is_mem64 = true;
    const b0 = try cfg.newBlock();
    try cfg.blocks.items[b0].addInstr(.{ .op = .i32_store, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 1 }, .mem_idx = 2 });
    try cfg.blocks.items[b0].addInstr(.{ .op = .i32_load, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 0 }, .mem_idx = 2 });

    var reg_map = [_]u8{ 0, 1, 2 };
    var mach = try zygos.jit.instruction_selector.selectInstructionsArm64(allocator, &cfg, &reg_map, 0, 0, 0);
    defer mach.deinit();

    var found_isb = false;
    var found_dirty = false;
    var found_mem2_off = false;
    const expected_mem2_base: i32 = @intCast(@offsetOf(zygos.jit_impl.JitContext, "memories_bases") + 2 * @sizeOf(?[*]u8));
    for (mach.items) |mi| {
        if (mi.kind == .isb) found_isb = true;
        if (mi.kind == .mark_dirty_page and mi.imm == 2) found_dirty = true;
        if (mi.kind == .load_mem and mi.mem_offset == expected_mem2_base) found_mem2_off = true;
    }
    try std.testing.expect(found_isb);
    try std.testing.expect(found_dirty);
    try std.testing.expect(found_mem2_off);
}

test "ARM64 mark_dirty_page preserves base register (no 2x offset) and updates Store/Memory bitset" {
    const builtin = @import("builtin");
    const allocator = std.testing.allocator;

    if (comptime builtin.cpu.arch == .aarch64 and zygos.has_native_jit) {
        // Live ARM64 JIT probe: store i32 to page 0 and verify Store + MemoryInstance dirty bitsets.
        const store_wasm = [_]u8{
            0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
            0x01, 0x06, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x00, // (i32, i32) -> ()
            0x03, 0x02, 0x01, 0x00,
            0x05, 0x03, 0x01, 0x00, 0x01, // 1 page memory
            0x07, 0x05, 0x01, 0x01, 'w',
            0x00, 0x00, 0x0A, 0x0B, 0x01,
            0x09, 0x00,
            0x20, 0x00, // local.get 0 (addr)
            0x20, 0x01, // local.get 1 (val)
            0x36, 0x02, 0x00, // i32.store align=2 offset=0
            0x0B,
        };
        var mod = try zygos.parseAndValidate(allocator, &store_wasm);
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
            disp.detachFromStore(&store);
            if (disp.decRef()) {
                disp.deinit();
                allocator.destroy(disp);
            }
        }
        disp.attachToStore(&store);

        _ = try disp.invoke(&store, 0, &.{ 0, 0x1357_2468 });
        try std.testing.expectEqual(@as(u32, 0x1357_2468), std.mem.readInt(u32, store.mems.items[0].data[0..4], .little));
        try std.testing.expectEqual(@as(u64, 1), store.dirty_bitset.words[0].load(.acquire) & 1);
        try std.testing.expectEqual(@as(u32, 1), store.dirty_bitset.dirty_word_count.load(.acquire));
        try std.testing.expectEqual(@as(u64, 1), store.mems.items[0].dirty_bitset.words[0].load(.acquire) & 1);
        try std.testing.expectEqual(@as(u32, 1), store.mems.items[0].dirty_bitset.dirty_word_count.load(.acquire));
    }

    var enc = arm64.Arm64Encoder.init(allocator);
    defer enc.deinit();
    try enc.encode(.{ .kind = .mark_dirty_page, .rn = 0, .op_size = 4, .mem_offset = -8, .imm = 0 });
    const code = enc.getCode();
    try std.testing.expect(code.len >= 32 and code.len % 4 == 0);

    // 0x8B0B016B is `ADD X11, X11, X11` (self-clobber that doubled words_off -> 0xfad0/0xee40).
    // 0x8B0C016B is `ADD X11, X11, X12` (distinct offset register X12 added to base X11).
    var bad_self_add: usize = 0;
    var good_add_x12: usize = 0;
    var off: usize = 0;
    while (off + 4 <= code.len) : (off += 4) {
        const w = std.mem.readInt(u32, code[off..][0..4], .little);
        if (w == 0x8B0B016B) bad_self_add += 1;
        if (w == 0x8B0C016B) good_add_x12 += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), bad_self_add);
    try std.testing.expect(good_add_x12 >= 4);
}

test "ARM64 mark_dirty_page saves and restores X15 (Rt=15, never Rt=31 XZR)" {
    const builtin = @import("builtin");
    const allocator = std.testing.allocator;

    if (comptime builtin.cpu.arch == .aarch64 and zygos.has_native_jit) {
        // Live ARM64 execution probe: load sentinel into X15, run mark_dirty_page, return X15.
        var store = zygos.vm.Store.init(allocator);
        defer store.deinit();
        var jit_ctx = std.mem.zeroes(zygos.jit_impl.JitContext);
        jit_ctx.store = &store;

        var stub_enc = arm64.Arm64Encoder.init(allocator);
        defer stub_enc.deinit();
        try stub_enc.emitStpPreIndex(29, 30, 31, -2); // STP X29, X30, [SP, #-16]!
        try stub_enc.emitWord(0x910003FD); // MOV X29, SP
        try stub_enc.emitWord(0xD10043FF); // SUB SP, SP, #16
        try stub_enc.emitStoreSignedOffset(0, 29, -8, true); // STR X0 (JitContext*), [X29, #-8]
        try stub_enc.emitMovImm(0, 0, true); // X0 = addr 0 (page 0)
        const sentinel: u64 = 0x1122_3344_5566_7788;
        try stub_enc.emitMovImm(15, @bitCast(sentinel), true); // X15 = sentinel
        try stub_enc.encode(.{ .kind = .mark_dirty_page, .rn = 0, .op_size = 4, .mem_offset = -8, .imm = 0 });
        try stub_enc.emitMovReg(0, 15, true); // MOV X0, X15
        try stub_enc.emitWord(0x910003BF); // MOV SP, X29
        try stub_enc.emitLdpPostIndex(29, 30, 31, 2); // LDP X29, X30, [SP], #16
        try stub_enc.emitRet();

        var mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
        defer mem.deinit();
        _ = try mem.writeCode(stub_enc.getCode());
        try mem.protectAndFlush();

        const StubFn = *const fn (*zygos.jit_impl.JitContext) callconv(.c) u64;
        const stub: StubFn = @ptrCast(@alignCast(mem.getExecutablePtr()));
        try std.testing.expectEqual(sentinel, stub(&jit_ctx));
        try std.testing.expectEqual(@as(u64, 1), store.dirty_bitset.words[0].load(.acquire) & 1);
        try std.testing.expectEqual(@as(u32, 1), store.dirty_bitset.dirty_word_count.load(.acquire));
    }

    var enc = arm64.Arm64Encoder.init(allocator);
    defer enc.deinit();
    try enc.encode(.{ .kind = .mark_dirty_page, .rn = 0, .op_size = 4, .mem_offset = -8, .imm = 0 });
    const code = enc.getCode();

    var bad_str_xzr: usize = 0;
    var bad_ldr_xzr: usize = 0;
    var good_str_x15: usize = 0;
    var good_ldr_x15: usize = 0;
    var off: usize = 0;
    while (off + 4 <= code.len) : (off += 4) {
        const w = std.mem.readInt(u32, code[off..][0..4], .little);
        if (w == 0xF9001BFF) bad_str_xzr += 1;
        if (w == 0xF9401BFF) bad_ldr_xzr += 1;
        if (w == 0xF9001BEF) good_str_x15 += 1;
        if (w == 0xF9401BEF) good_ldr_x15 += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), bad_str_xzr);
    try std.testing.expectEqual(@as(usize, 0), bad_ldr_xzr);
    try std.testing.expectEqual(@as(usize, 1), good_str_x15);
    try std.testing.expectEqual(@as(usize, 1), good_ldr_x15);
}

test "ExecutableMemory Apple Silicon MAP_JIT protection includes PROT_EXEC" {
    const aarch64_prot = zygos.ExecutableMemory.darwinInitProtSpec(.aarch64);
    try std.testing.expect(aarch64_prot.read);
    try std.testing.expect(aarch64_prot.write);
    try std.testing.expect(aarch64_prot.exec);

    const x64_prot = zygos.ExecutableMemory.darwinInitProtSpec(.x86_64);
    try std.testing.expect(x64_prot.read);
    try std.testing.expect(x64_prot.write);
    try std.testing.expect(!x64_prot.exec);
}
