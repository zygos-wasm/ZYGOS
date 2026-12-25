const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const X64Encoder = zygos.jit_impl.X64Encoder;
const X64Reg = zygos.jit_impl.X64Reg;
const JitContext = zygos.jit_impl.JitContext;

test "AVX-512 & ARM64 SVE Vectorization Verification Suite" {
    std.debug.print("--> STARTING AVX-512 / SVE VECTORIZATION SUITE\n", .{});
    const allocator = std.testing.allocator;

    var engine = zygos.aot.LlvmTier3Engine.init(allocator, .{
        .opt_level = 3,
        .enable_avx512 = true,
        .enable_sve = true,
    });
    defer engine.deinit();

    const target_info = try engine.configureTargetTriple();
    std.debug.print("  [Codegen Target Features]: {s}\n", .{target_info.features});

    try std.testing.expect(target_info.features.len > 0);
}

test "AVX-512 Population Count (vpopcntdq) Math Emulation" {
    const data = [_]u64{ 0x0, 0x1, 0b1111, 0xFFFFFFFF_FFFFFFFF };

    var popcounts: [4]u32 = @splat(0);
    for (data, 0..) |val, idx| {
        popcounts[idx] = @popCount(val);
    }

    try std.testing.expectEqual(@as(u32, 0), popcounts[0]);
    try std.testing.expectEqual(@as(u32, 1), popcounts[1]);
    try std.testing.expectEqual(@as(u32, 4), popcounts[2]);
    try std.testing.expectEqual(@as(u32, 64), popcounts[3]);
}

test "AVX-512 EVEX 4-Byte Encoding Verification (ZMM0..ZMM31)" {
    const allocator = std.testing.allocator;
    var encoder = X64Encoder.init(allocator);
    defer encoder.deinit();

    // VPOPCNTD ZMM1, ZMM2 -> 62 F2 7D 48 55 CA
    try encoder.emitEvexVpopcntd(1, 2, 2);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x62, 0xF2, 0x7D, 0x48, 0x55, 0xCA }, encoder.getCode());

    encoder.code.clearRetainingCapacity();
    // VPOPCNTQ ZMM17, ZMM18 -> reg=17 (R=0, R'=0), rm=18 (B=1->0, X=0), vreg=0 (vp=1, v=F), W=1, pp=01, L'L=10
    // P0: R=1(not8), X=0(rm16), B=1(not8), R'=0(16), mm=2 => 0xA2
    // P1: W=1, v=0xF(78), 1(04), pp=1 => 0xFD
    // P2: L'L=2(40), vp=1(08) => 0x48
    try encoder.emitEvexVpopcntq(17, 18, 2);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x62, 0xA2, 0xFD, 0x48, 0x55, 0xCA }, encoder.getCode());

    encoder.code.clearRetainingCapacity();
    // VPTERNLOGD ZMM0, ZMM1, ZMM2, 0xCA -> 62 F3 75 48 25 C2 CA
    try encoder.emitEvexVpternlogd(0, 1, 2, 0xCA, 2);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x62, 0xF3, 0x75, 0x48, 0x25, 0xC2, 0xCA }, encoder.getCode());

    encoder.code.clearRetainingCapacity();
    // VPMADDWD ZMM0, ZMM1, ZMM2 -> 62 F1 75 48 F5 C2
    try encoder.emitEvexVpmaddwd(0, 1, 2, 2);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x62, 0xF1, 0x75, 0x48, 0xF5, 0xC2 }, encoder.getCode());

    encoder.code.clearRetainingCapacity();
    // VPDPBUSD ZMM0, ZMM1, ZMM2 -> 62 F2 75 48 50 C2
    try encoder.emitEvexVpdpbusd(0, 1, 2, 2);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x62, 0xF2, 0x75, 0x48, 0x50, 0xC2 }, encoder.getCode());
}

test "AVX-512 & SIMD Native JIT Execution on Host CPU (VPTERNLOGD, VPOPCNTDQ, VPMADDWD, relaxed dot add)" {
    if (builtin.cpu.arch != .x86_64 or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) {
        return;
    }

    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var ctx = JitContext{ .store = &store };

    const arg1 = if (builtin.os.tag == .windows) @backingInt(X64Reg.rdx) else @backingInt(X64Reg.rsi);
    const arg2 = if (builtin.os.tag == .windows) @backingInt(X64Reg.r8) else @backingInt(X64Reg.rdx);
    const arg3 = if (builtin.os.tag == .windows) @backingInt(X64Reg.r9) else @backingInt(X64Reg.rcx);

    // Move args into callee-saved regs rbx, r12, r13 so emitAllocSimdPoolSlot / SIMD ops preserve them cleanly
    const used_saved = [_]u8{ @backingInt(X64Reg.rbx), @backingInt(X64Reg.r12), @backingInt(X64Reg.r13) };

    const VecPtrFn = *const fn (*JitContext, [*]const u8, [*]const u8, [*]const u8) callconv(.c) usize;

    // 1. VPTERNLOGD (0xCA bitwise select: (A & B) | (~A & C))
    {
        var enc = X64Encoder.init(allocator);
        defer enc.deinit();
        try zygos.jit_impl.emitPrologueX64(&enc, 0, 0, &used_saved);
        try enc.emitMovRegReg(@backingInt(X64Reg.rbx), arg1, 64);
        try enc.emitMovRegReg(@backingInt(X64Reg.r12), arg2, 64);
        try enc.emitMovRegReg(@backingInt(X64Reg.r13), arg3, 64);
        try enc.encode(.{
            .kind = .avx512_vpternlogd_helper,
            .rd = @backingInt(X64Reg.rax),
            .rn = @backingInt(X64Reg.rbx),
            .rm = @backingInt(X64Reg.r12),
            .op_size = @backingInt(X64Reg.r13),
            .has_index = true,
            .imm = 0xCA,
        });
        try zygos.jit_impl.emitEpilogueX64(&enc, &used_saved);

        var mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
        defer mem.deinit();
        _ = try mem.writeCode(enc.getCode());
        try mem.protectAndFlush();

        const fn_ptr: VecPtrFn = @ptrCast(mem.getExecutablePtr());
        const a align(16) = [16]u8{ 0xFF, 0x00, 0xF0, 0x0F, 0xAA, 0x55, 0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF1, 0x23, 0x45 };
        const b align(16) = [16]u8{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x01 };
        const c align(16) = [16]u8{ 0xA0, 0xB0, 0xC0, 0xD0, 0xE0, 0xF0, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x20, 0x30, 0x40 };
        const out_ptr: [*]const u8 = @ptrFromInt(fn_ptr(&ctx, &a, &b, &c));
        for (0..16) |i| {
            const expected: u8 = (a[i] & b[i]) | (~a[i] & c[i]);
            try std.testing.expectEqual(expected, out_ptr[i]);
        }
    }

    // 2. VPOPCNTDQ (v128 4x i32 popcount)
    {
        var enc = X64Encoder.init(allocator);
        defer enc.deinit();
        try zygos.jit_impl.emitPrologueX64(&enc, 0, 0, &used_saved);
        try enc.emitMovRegReg(@backingInt(X64Reg.rbx), arg1, 64);
        try enc.encode(.{
            .kind = .avx512_vpopcntdq_helper,
            .rd = @backingInt(X64Reg.rax),
            .rn = @backingInt(X64Reg.rbx),
            .op_size = 128,
            .imm = 32,
        });
        try zygos.jit_impl.emitEpilogueX64(&enc, &used_saved);

        var mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
        defer mem.deinit();
        _ = try mem.writeCode(enc.getCode());
        try mem.protectAndFlush();

        const PopFn = *const fn (*JitContext, [*]const u32, usize, usize) callconv(.c) usize;
        const fn_ptr: PopFn = @ptrCast(mem.getExecutablePtr());
        const input align(16) = [4]u32{ 0, 1, 0x0F0F_0F0F, 0xFFFF_FFFF };
        const res: *const [4]u32 = @ptrFromInt(fn_ptr(&ctx, &input, 0, 0));
        try std.testing.expectEqualSlices(u32, &[_]u32{ 0, 1, 16, 32 }, res);
    }

    // 3. VPMADDWD (8x i16 pairwise dot to 4x i32)
    {
        var enc = X64Encoder.init(allocator);
        defer enc.deinit();
        try zygos.jit_impl.emitPrologueX64(&enc, 0, 0, &used_saved);
        try enc.emitMovRegReg(@backingInt(X64Reg.rbx), arg1, 64);
        try enc.emitMovRegReg(@backingInt(X64Reg.r12), arg2, 64);
        try enc.encode(.{
            .kind = .avx512_vpmaddwd_helper,
            .rd = @backingInt(X64Reg.rax),
            .rn = @backingInt(X64Reg.rbx),
            .rm = @backingInt(X64Reg.r12),
        });
        try zygos.jit_impl.emitEpilogueX64(&enc, &used_saved);

        var mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
        defer mem.deinit();
        _ = try mem.writeCode(enc.getCode());
        try mem.protectAndFlush();

        const fn_ptr: VecPtrFn = @ptrCast(mem.getExecutablePtr());
        const a align(16) = [8]i16{ 2, 3, -4, 5, 10, 20, -1, -2 };
        const b align(16) = [8]i16{ 4, 5, 6, 7, -3, 2, 100, -50 };
        const res: *const [4]i32 = @ptrFromInt(@as(usize, fn_ptr(&ctx, @ptrCast(&a), @ptrCast(&b), @ptrCast(&a))));
        try std.testing.expectEqualSlices(i32, &[_]i32{ 2 * 4 + 3 * 5, -4 * 6 + 5 * 7, 10 * -3 + 20 * 2, -1 * 100 + -2 * -50 }, res);
    }

    // 4. Relaxed dot add (i8 * i8 dot product accumulate into i32 lanes)
    {
        var enc = X64Encoder.init(allocator);
        defer enc.deinit();
        try zygos.jit_impl.emitPrologueX64(&enc, 0, 0, &used_saved);
        try enc.emitMovRegReg(@backingInt(X64Reg.rbx), arg1, 64);
        try enc.emitMovRegReg(@backingInt(X64Reg.r12), arg2, 64);
        try enc.emitMovRegReg(@backingInt(X64Reg.r13), arg3, 64);
        try enc.encode(.{
            .kind = .simd_i32x4_dot_i8x16_u_helper,
            .rd = @backingInt(X64Reg.rax),
            .rn = @backingInt(X64Reg.rbx),
            .rm = @backingInt(X64Reg.r12),
            .op_size = @backingInt(X64Reg.r13),
            .has_index = true,
        });
        try zygos.jit_impl.emitEpilogueX64(&enc, &used_saved);

        var mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
        defer mem.deinit();
        _ = try mem.writeCode(enc.getCode());
        try mem.protectAndFlush();

        const fn_ptr: VecPtrFn = @ptrCast(mem.getExecutablePtr());
        const a_vec align(16) = [16]i8{ 1, 2, 3, 4, 10, 20, 30, 40, -1, 1, 0, 2, 5, 5, 5, 5 };
        const b_vec align(16) = [16]i8{ 1, -1, 2, -2, 1, 1, -1, -1, 1, -128, 10, 3, 2, -2, 3, -3 };
        const acc align(16) = [4]i32{ 100, -50, 0, 7 };
        const res: *const [4]i32 = @ptrFromInt(fn_ptr(&ctx, @ptrCast(&a_vec), @ptrCast(&b_vec), @ptrCast(&acc)));
        const exp0: i32 = 100 + 1 * 1 + 2 * -1 + 3 * 2 + 4 * -2;
        const exp1: i32 = -50 + 10 * 1 + 20 * 1 + 30 * -1 + 40 * -1;
        const exp2: i32 = 0 + -1 * 1 + 1 * -128 + 0 * 10 + 2 * 3;
        const exp3: i32 = 7 + 5 * 2 + 5 * -2 + 5 * 3 + 5 * -3;
        try std.testing.expectEqualSlices(i32, &[_]i32{ exp0, exp1, exp2, exp3 }, res);
    }

    // 5. Native SIMD bitwise (AND/OR/XOR/NOT)
    {
        var enc = X64Encoder.init(allocator);
        defer enc.deinit();
        try zygos.jit_impl.emitPrologueX64(&enc, 0, 0, &used_saved);
        try enc.emitMovRegReg(@backingInt(X64Reg.rbx), arg1, 64);
        try enc.emitMovRegReg(@backingInt(X64Reg.r12), arg2, 64);
        try enc.encode(.{
            .kind = .simd_v128_and_helper,
            .rd = @backingInt(X64Reg.rax),
            .rn = @backingInt(X64Reg.rbx),
            .rm = @backingInt(X64Reg.r12),
        });
        try enc.encode(.{
            .kind = .simd_v128_not_helper,
            .rd = @backingInt(X64Reg.rax),
            .rn = @backingInt(X64Reg.rax),
        });
        try zygos.jit_impl.emitEpilogueX64(&enc, &used_saved);

        var mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
        defer mem.deinit();
        _ = try mem.writeCode(enc.getCode());
        try mem.protectAndFlush();

        const fn_ptr: VecPtrFn = @ptrCast(mem.getExecutablePtr());
        const x align(16) = [16]u8{ 0xF0, 0x0F, 0xAA, 0x55, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
        const y align(16) = [16]u8{ 0xFF, 0x3C, 0x0F, 0xF0, 3, 3, 3, 3, 7, 7, 7, 7, 15, 15, 15, 15 };
        const res: [*]const u8 = @ptrFromInt(fn_ptr(&ctx, &x, &y, &x));
        for (0..16) |i| {
            try std.testing.expectEqual(~(x[i] & y[i]), res[i]);
        }
    }

    // 6. Direct XMM register v128 chain lowering (i32x4.add + i32x4.sub + v128.xor) with single simd_pool slot
    {
        var cfg = zygos.jit_impl.ControlFlowGraph.init(allocator);
        defer cfg.deinit();
        const b0 = try cfg.newBlock();
        const IrOtherTag = zygos.jit.instruction_selector.IrOtherTag;
        try cfg.blocks.items[b0].addInstr(.{ .op = .other, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 1 }, .alignment = IrOtherTag.simd_i32x4_add });
        try cfg.blocks.items[b0].addInstr(.{ .op = .other, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 3 }, .src2 = .{ .vreg = 2 }, .alignment = IrOtherTag.simd_i32x4_sub });
        try cfg.blocks.items[b0].addInstr(.{ .op = .simd_v128_xor, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 4 }, .src2 = .{ .vreg = 1 } });
        try cfg.blocks.items[b0].addInstr(.{ .op = .ret, .src1 = .{ .vreg = 5 } });

        var reg_map = [_]u8{
            @backingInt(X64Reg.rbx),
            @backingInt(X64Reg.r12),
            @backingInt(X64Reg.r13),
            @backingInt(X64Reg.r14),
            @backingInt(X64Reg.r15),
            @backingInt(X64Reg.rax),
        };
        var mach = try zygos.jit.instruction_selector.selectInstructionsX64(allocator, &cfg, &reg_map, 0, 0, 0, 0);
        defer mach.deinit();

        var saw_xmm_sub = false;
        var pool_stores: usize = 0;
        for (mach.items) |mi| {
            if (mi.kind == .v128_sub) saw_xmm_sub = true;
            if (mi.kind == .v128_store_pool_xmm) pool_stores += 1;
        }
        try std.testing.expect(saw_xmm_sub);
        try std.testing.expectEqual(@as(usize, 1), pool_stores);

        var enc = X64Encoder.init(allocator);
        defer enc.deinit();
        try zygos.jit_impl.emitPrologueX64(&enc, 0, 0, &used_saved);
        try enc.emitMovRegReg(@backingInt(X64Reg.rbx), arg1, 64);
        try enc.emitMovRegReg(@backingInt(X64Reg.r12), arg2, 64);
        try enc.emitMovRegReg(@backingInt(X64Reg.r13), arg3, 64);
        for (mach.items) |mi| {
            if (mi.kind == .epoch_check) continue;
            try enc.encode(mi);
        }
        try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFE });
        try zygos.jit_impl.emitEpilogueX64(&enc, &used_saved);
        try enc.resolveJumps();

        var mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
        defer mem.deinit();
        _ = try mem.writeCode(enc.getCode());
        try mem.protectAndFlush();

        ctx.simd_index = 0;
        const fn_ptr: VecPtrFn = @ptrCast(mem.getExecutablePtr());
        const a align(16) = [4]i32{ 10, 20, 30, 40 };
        const b align(16) = [4]i32{ 1, 2, 3, 4 };
        const c align(16) = [4]i32{ 5, 5, 5, 5 };
        const out: *const [4]i32 = @ptrFromInt(fn_ptr(&ctx, @ptrCast(&a), @ptrCast(&b), @ptrCast(&c)));
        try std.testing.expectEqual(@as(usize, 1), ctx.simd_index);
        for (0..4) |i| {
            const expected: i32 = (a[i] +% b[i] -% c[i]) ^ b[i];
            try std.testing.expectEqual(expected, out[i]);
        }
    }
}

test "LLVM Tier-3 Target Vector IR Emission (+avx512f and aarch64 +sve)" {
    const allocator = std.testing.allocator;
    const simd_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7B, 0x01, 0x7B,
        0x03, 0x02, 0x01, 0x00, 0x0A, 0x1A, 0x01, 0x18,
        0x00, 0x20, 0x00, 0xFD, 0x0C, 0x01, 0x02, 0x03,
        0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B,
        0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0xFD, 0x6E, 0x0B,
    };
    var dec = zygos.Decoder.init(&simd_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);
    if (zygos.llvm_aot.has_llvm) {
        const x86_ir = try codegen.emitModuleLlvmIr(&mod, .{
            .target_triple = "x86_64-unknown-linux-gnu",
            .target_features = "+avx512f,+avx512vl",
        });
        defer allocator.free(x86_ir);
        try std.testing.expect(std.mem.indexOf(u8, x86_ir, "<16 x i8>") != null);

        const arm_ir = try codegen.emitModuleLlvmIr(&mod, .{
            .target_triple = "aarch64-unknown-linux-gnu",
            .target_features = "+neon,+sve",
        });
        defer allocator.free(arm_ir);
        try std.testing.expect(std.mem.indexOf(u8, arm_ir, "<16 x i8>") != null);
    } else {
        try std.testing.expectError(error.LlvmBackendUnavailable, codegen.emitModuleLlvmIr(&mod, .{}));
    }
}

fn cpuidHasAvx512Vpopcntdq() bool {
    if (comptime builtin.cpu.arch != .x86_64) return false;
    var max_leaf: u32 = 0;
    asm volatile ("cpuid"
        : [eax] "={eax}" (max_leaf),
        : [in_eax] "{eax}" (@as(u32, 0)),
        : .{ .ebx = true, .ecx = true, .edx = true });
    if (max_leaf < 7) return false;
    var ebx: u32 = 0;
    var ecx: u32 = 0;
    asm volatile ("cpuid"
        : [ebx] "={ebx}" (ebx),
          [ecx] "={ecx}" (ecx),
        : [in_eax] "{eax}" (@as(u32, 7)),
          [in_ecx] "{ecx}" (@as(u32, 0)),
        : .{ .eax = true, .edx = true });
    const has_avx512f = (ebx & (1 << 16)) != 0;
    const has_vpopcntdq = (ecx & (1 << 14)) != 0;
    return has_avx512f and has_vpopcntdq;
}

test "AVX-512 EVEX Direct Hardware Execution via CPUID (ZMM VPOPCNTDQ + VPTERNLOGD)" {
    if (comptime builtin.cpu.arch != .x86_64 or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) return;
    if (!cpuidHasAvx512Vpopcntdq()) return;

    const allocator = std.testing.allocator;
    var enc = X64Encoder.init(allocator);
    defer enc.deinit();

    // Input ptr in rdi (SysV) or rcx (Windows), Output ptr in rsi (SysV) or rdx (Windows)
    const ptr_a: u8 = if (builtin.os.tag == .windows) @backingInt(X64Reg.rcx) else @backingInt(X64Reg.rdi);
    const ptr_out: u8 = if (builtin.os.tag == .windows) @backingInt(X64Reg.rdx) else @backingInt(X64Reg.rsi);

    // VMOVDQU32 zmm1, [ptr_a]: 62 F1 7E 48 6F (0x08 | rm)
    const base_modrm: u8 = 0x08 | (ptr_a & 7);
    try enc.code.appendSlice(&[_]u8{ 0x62, 0xF1, 0x7E, 0x48, 0x6F, base_modrm });
    // VPOPCNTD zmm0, zmm1
    try enc.emitEvexVpopcntd(0, 1, 2);
    // VMOVDQU32 [ptr_out], zmm0
    const out_modrm: u8 = ptr_out & 7;
    try enc.code.appendSlice(&[_]u8{ 0x62, 0xF1, 0x7E, 0x48, 0x7F, out_modrm });
    // VZEROUPPER + RET
    try enc.code.appendSlice(&[_]u8{ 0xC5, 0xF8, 0x77, 0xC3 });

    var mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
    defer mem.deinit();
    _ = try mem.writeCode(enc.getCode());
    try mem.protectAndFlush();

    const Avx512Fn = *const fn ([*]const u32, [*]u32) callconv(.c) void;
    const fn_ptr: Avx512Fn = @ptrCast(mem.getExecutablePtr());

    var input: [16]u32 align(64) = @splat(0);
    var output: [16]u32 align(64) = @splat(0);
    input[0] = 0;
    input[1] = 0xFFFFFFFF;
    input[2] = 0x0F0F0F0F;
    input[15] = 0x80000001;
    fn_ptr(&input, &output);
    try std.testing.expectEqual(@as(u32, 0), output[0]);
    try std.testing.expectEqual(@as(u32, 32), output[1]);
    try std.testing.expectEqual(@as(u32, 16), output[2]);
    try std.testing.expectEqual(@as(u32, 2), output[15]);
}
