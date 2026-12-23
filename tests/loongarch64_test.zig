const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const la64 = zygos.jit.codegen_loongarch64;
const jit_impl = zygos.jit.impl;
const ControlFlowGraph = jit_impl.ControlFlowGraph;
const BasicBlock = jit_impl.BasicBlock;
const LinearScanAllocator = jit_impl.LinearScanAllocator;
const GraphColoringAllocator = jit_impl.GraphColoringAllocator;

// LoongArch64 Cross-Compilation & Codegen Validation Test Suite
// Validates LA64 + LSX 128-bit & LASX 256-bit SIMD instruction emission, ABI prologues/epilogues, and fault traps.

test "LoongArch64 Instruction & SIMD Encoding Validation" {
    const allocator = std.testing.allocator;
    var enc = la64.LoongArch64Encoder.init(allocator);
    defer enc.deinit();

    // 1. Base Integer Arithmetic & Memory Load/Store
    try enc.add_d(.a0, .a1, .a2);
    try enc.sub_d(.t0, .t1, .t2);
    try enc.ld_d(.s0, .sp, 0);
    try enc.st_d(.s0, .sp, 8);

    // 2. FPU Extension Load/Store
    try enc.fld_d(.fs0, .sp, 16);
    try enc.fst_d(.fs0, .sp, 24);

    // 3. Branch Instructions
    try enc.beq(.a0, .a1, 8);
    try enc.bne(.a0, .a1, 16);

    // 4. ABI Trampoline Prologue & Epilogue
    try enc.emitPrologue(64);
    try enc.emitEpilogue(64);

    // 5. LSX (128-bit) and LASX (256-bit) SIMD Instruction Encoding
    try enc.vadd_w(1, 2, 3);
    try enc.xvadd_w(4, 5, 6);

    // 26 instructions * 4 bytes = 104 bytes total
    try std.testing.expectEqual(@as(usize, 104), enc.code.items.len);
}

test "LoongArch Hardware Trap Handler Guard Page Validation" {
    const base_addr: usize = 0x10000000;
    const size: usize = 0x10000; // 64KB

    // Out-of-bounds Load Page Fault (ecode=2)
    const res = la64.LoongArchTrapHandler.handleSignal(2, 0x20000000, base_addr, size);
    try std.testing.expectError(error.MemoryOutOfBounds, res);
}

test "LoongArch64 LASX 256-bit Vector Addition Verification" {
    const allocator = std.testing.allocator;
    var enc = la64.LoongArch64Encoder.init(allocator);
    defer enc.deinit();

    // Verify 256-bit LASX vector addition instruction encoding
    try enc.xvadd_w(7, 8, 9);
    try std.testing.expect(enc.code.items.len > 0);
}

test "LoongArch64 Bit-Exact LA64, LSX, LASX, Full ABI Trampoline & Trap Verification" {
    const allocator = std.testing.allocator;
    var enc = la64.LoongArch64Encoder.init(allocator);
    defer enc.deinit();

    try enc.add_d(.a0, .a1, .a2);
    try enc.sub_d(.t0, .t1, .t2);
    try enc.ld_d(.s0, .sp, 0);
    try enc.st_d(.s0, .sp, 8);
    try enc.bl(16);
    try enc.bl(-16);
    try enc.jirl(.zero, .ra, 0);
    try enc.vadd_w(1, 2, 3);
    try enc.vld(1, .a0, 16);
    try enc.vst(1, .a0, 32);
    try enc.xvadd_w(4, 5, 6);
    try enc.xvld(4, .a0, 16);
    try enc.xvst(4, .a0, 32);

    const expected = [_]u32{
        0x001098A4, // add.d $a0, $a1, $a2
        0x0011B9AC, // sub.d $t0, $t1, $t2
        0x28C00077, // ld.d $s0, $sp, 0
        0x29C02077, // st.d $s0, $sp, 8
        0x54001000, // bl 16
        0x57FFF3FF, // bl -16
        0x4C000020, // jirl $zero, $ra, 0
        0x700B0C41, // vadd.w $vr1, $vr2, $vr3
        0x2C004081, // vld $vr1, $a0, 16
        0x2C408081, // vst $vr1, $a0, 32
        0x740B18A4, // xvadd.w $xr4, $xr5, $xr6
        0x2C804084, // xvld $xr4, $a0, 16
        0x2CC08084, // xvst $xr4, $a0, 32
    };
    try std.testing.expectEqual(expected.len * 4, enc.code.items.len);
    for (expected, 0..) |exp, idx| {
        const word = std.mem.readInt(u32, enc.code.items[idx * 4 ..][0..4], .little);
        try std.testing.expectEqual(exp, word);
    }

    var abi_enc = la64.LoongArch64Encoder.init(allocator);
    defer abi_enc.deinit();
    try abi_enc.emitAbiTrampolinePrologue(160);
    try abi_enc.emitAbiTrampolineEpilogue(160);
    // Prologue: 1 addi.d + 11 st.d + 8 fst.d + 1 addi.d = 21 instrs
    // Epilogue: 11 ld.d + 8 fld.d + 1 addi.d + 1 jirl = 21 instrs
    try std.testing.expectEqual(@as(usize, 42 * 4), abi_enc.code.items.len);
    try std.testing.expectError(error.InvalidFrameSize, abi_enc.emitAbiTrampolinePrologue(64));

    const base_addr: usize = 0x10000000;
    const size: usize = 0x10000;
    try la64.LoongArchTrapHandler.handleSignal(2, base_addr + 0x100, base_addr, size);
    try std.testing.expectError(error.UnalignedMemoryAccess, la64.LoongArchTrapHandler.handleSignal(9, 0, base_addr, size));
    try std.testing.expectError(error.MemoryOutOfBounds, la64.LoongArchTrapHandler.handleSignal(10, 0, base_addr, size));
    try std.testing.expectError(error.BreakpointTrap, la64.LoongArchTrapHandler.handleSignal(12, 0, base_addr, size));
}

test "LoongArch64 LSX/LASX Extended SIMD Opcodes & WASM v128 Pipeline Compilation" {
    const allocator = std.testing.allocator;
    var enc = la64.LoongArch64Encoder.init(allocator);
    defer enc.deinit();

    try enc.vadd_b(1, 2, 3);
    try enc.vsub_b(1, 2, 3);
    try enc.vand_v(1, 2, 3);
    try enc.vor_v(1, 2, 3);
    try enc.vxor_v(1, 2, 3);
    try enc.vnor_v(1, 2, 3);
    try enc.xvadd_b(4, 5, 6);
    try enc.xvand_v(4, 5, 6);
    try enc.xvor_v(4, 5, 6);
    try enc.xvxor_v(4, 5, 6);
    try enc.xvnor_v(4, 5, 6);
    try enc.pcaddi(.t0, 4);

    const expected = [_]u32{
        0x700A0C41, // vadd.b $vr1, $vr2, $vr3
        0x700C0C41, // vsub.b $vr1, $vr2, $vr3
        0x71260C41, // vand.v $vr1, $vr2, $vr3
        0x71268C41, // vor.v  $vr1, $vr2, $vr3
        0x71270C41, // vxor.v $vr1, $vr2, $vr3
        0x71278C41, // vnor.v $vr1, $vr2, $vr3
        0x740A18A4, // xvadd.b $xr4, $xr5, $xr6
        0x752618A4, // xvand.v $xr4, $xr5, $xr6
        0x752698A4, // xvor.v  $xr4, $xr5, $xr6
        0x752718A4, // xvxor.v $xr4, $xr5, $xr6
        0x752798A4, // xvnor.v $xr4, $xr5, $xr6
        0x1800008C, // pcaddi $t0, 4
    };
    try std.testing.expectEqual(expected.len * 4, enc.code.items.len);
    for (expected, 0..) |exp, idx| {
        const word = std.mem.readInt(u32, enc.code.items[idx * 4 ..][0..4], .little);
        try std.testing.expectEqual(exp, word);
    }

    // Full WASM v128 -> LA64 LSX 128-bit pipeline compilation: (local.get 0, local.get 1, i8x16.add, v128.not, end)
    const ft = zygos.types.FuncType{
        .params = &[_]zygos.types.ValType{ .v128, .v128 },
        .results = &[_]zygos.types.ValType{.v128},
    };
    const wasm_bc = [_]u8{
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1
        0xFD, 0x6E, // i8x16.add
        0xFD, 0x4D, // v128.not
        0x0B, // end
    };
    const body = zygos.module.FuncBody{ .locals = &.{}, .code = &wasm_bc };

    const lsx_code = try la64.compileFunctionSimd(allocator, ft, body, .lsx_128);
    defer allocator.free(lsx_code);
    try std.testing.expect(lsx_code.len >= 18 * 4);
    try std.testing.expectEqual(@as(usize, 0), lsx_code.len % 4);

    var found_vadd_b = false;
    var found_vnor_v = false;
    var off: usize = 0;
    while (off + 4 <= lsx_code.len) : (off += 4) {
        const word = std.mem.readInt(u32, lsx_code[off..][0..4], .little);
        if ((word >> 15) == 0x0E014) found_vadd_b = true;
        if ((word >> 15) == 0x0E24F) found_vnor_v = true;
    }
    try std.testing.expect(found_vadd_b);
    try std.testing.expect(found_vnor_v);

    // Full WASM v128 -> LA64 LASX 256-bit pipeline with v128.const + v128.xor + v128.and
    const ft_const = zygos.types.FuncType{
        .params = &[_]zygos.types.ValType{.v128},
        .results = &[_]zygos.types.ValType{.v128},
    };
    const wasm_const_bc = [_]u8{
        0x20, 0x00, // local.get 0
        0xFD, 0x0C, // v128.const
        0x01, 0x02,
        0x03, 0x04,
        0x05, 0x06,
        0x07, 0x08,
        0x09, 0x0A,
        0x0B, 0x0C,
        0x0D, 0x0E,
        0x0F, 0x10,
        0xFD, 0x51, // v128.xor
        0x0B, // end
    };
    const body_const = zygos.module.FuncBody{ .locals = &.{}, .code = &wasm_const_bc };
    const lasx_code = try la64.compileFunctionSimd(allocator, ft_const, body_const, .lasx_256);
    defer allocator.free(lasx_code);

    var found_xvld = false;
    var found_xvxor_v = false;
    off = 0;
    while (off + 4 <= lasx_code.len) : (off += 4) {
        const word = std.mem.readInt(u32, lasx_code[off..][0..4], .little);
        if ((word >> 22) == 0x0B2) found_xvld = true;
        if ((word >> 15) == 0x0EA4E) found_xvxor_v = true;
    }
    try std.testing.expect(found_xvld);
    try std.testing.expect(found_xvxor_v);
}

test "LoongArch64 LP64D Register Banks Exclude Reserved/FP & Preserve Callee-Saved Across Calls" {
    const allocator = std.testing.allocator;

    // 1. Validate LP64D register bank definitions
    try std.testing.expectEqual(@as(usize, 16), LinearScanAllocator.la64_allocatable.len);
    for (LinearScanAllocator.la64_allocatable) |reg| {
        try std.testing.expect(reg >= 4 and reg <= 19); // $a0-$a7 (4..11), $t0-$t7 (12..19)
    }
    try std.testing.expectEqual(@as(usize, 9), LinearScanAllocator.la64_callee_saved.len);
    for (LinearScanAllocator.la64_callee_saved) |reg| {
        try std.testing.expect(reg >= 23 and reg <= 31); // $s0-$s8, excludes $fp (22)
    }
    try std.testing.expectEqual(@as(usize, 24), LinearScanAllocator.la64_fp_allocatable.len);
    for (LinearScanAllocator.la64_fp_allocatable) |freg| {
        const hw = freg - LinearScanAllocator.LA64_FP_BASE;
        try std.testing.expect(hw <= 23); // $f0-$f23
    }

    // 2. Multi-vreg GPR + FP dual-bank allocation (LinearScanAllocator + GraphColoringAllocator)
    var cfg_leaf = ControlFlowGraph.init(allocator);
    defer cfg_leaf.deinit();
    var bb_leaf = BasicBlock.init(allocator, 0);
    var gpr_vregs: [12]u16 = undefined;
    for (0..12) |i| {
        gpr_vregs[i] = try cfg_leaf.allocVreg();
        try bb_leaf.instructions.append(.{ .op = .const_i64, .dst = .{ .vreg = gpr_vregs[i] }, .src1 = .{ .imm_i64 = @intCast(i + 10) } });
    }
    var fp_vregs: [6]u16 = undefined;
    for (0..6) |i| {
        fp_vregs[i] = try cfg_leaf.allocVreg();
        try bb_leaf.instructions.append(.{ .op = .const_f64, .dst = .{ .vreg = fp_vregs[i] }, .src1 = .{ .imm_f64 = @floatFromInt(i + 1) } });
    }
    var g_acc = gpr_vregs[0];
    for (1..12) |i| {
        const nxt = try cfg_leaf.allocVreg();
        try bb_leaf.instructions.append(.{ .op = .i64_add, .dst = .{ .vreg = nxt }, .src1 = .{ .vreg = g_acc }, .src2 = .{ .vreg = gpr_vregs[i] } });
        g_acc = nxt;
    }
    var f_acc = fp_vregs[0];
    for (1..6) |i| {
        const nxt = try cfg_leaf.allocVreg();
        try bb_leaf.instructions.append(.{ .op = .f64_add, .dst = .{ .vreg = nxt }, .src1 = .{ .vreg = f_acc }, .src2 = .{ .vreg = fp_vregs[i] } });
        f_acc = nxt;
    }
    const f_to_i = try cfg_leaf.allocVreg();
    try bb_leaf.instructions.append(.{ .op = .i32_trunc_f64_s, .dst = .{ .vreg = f_to_i }, .src1 = .{ .vreg = f_acc } });
    const final_v = try cfg_leaf.allocVreg();
    try bb_leaf.instructions.append(.{ .op = .i64_add, .dst = .{ .vreg = final_v }, .src1 = .{ .vreg = g_acc }, .src2 = .{ .vreg = f_to_i } });
    try bb_leaf.instructions.append(.{ .op = .ret, .src1 = .{ .vreg = final_v } });
    try cfg_leaf.blocks.append(bb_leaf);

    var ls = LinearScanAllocator.init(allocator);
    defer ls.deinit();
    const ls_map = try ls.allocateForArch(.loongarch64, &cfg_leaf);
    var gc = GraphColoringAllocator.init(allocator);
    defer gc.deinit();
    const gc_map = try gc.allocateForArch(.loongarch64, &cfg_leaf);
    var gc_compat = zygos.graph_coloring.GraphColoringAllocator.init(allocator);
    defer gc_compat.deinit();
    const gc_compat_map = try gc_compat.allocateForArch(.loongarch64, &cfg_leaf);

    for (gpr_vregs) |v| {
        try std.testing.expect(ls_map[v] >= 4 and ls_map[v] <= 20);
        try std.testing.expect(gc_map[v] >= 4 and gc_map[v] <= 20);
        try std.testing.expect(gc_compat_map[v] >= 4 and gc_compat_map[v] <= 20);
    }
    for (fp_vregs) |v| {
        try std.testing.expect(ls_map[v] >= LinearScanAllocator.LA64_FP_BASE and ls_map[v] <= 55);
        try std.testing.expect(gc_map[v] >= LinearScanAllocator.LA64_FP_BASE and gc_map[v] <= 55);
    }

    // 3. Call interference forces callee-saved $s0..$s8 (r23..r31) and $fs0..$fs7 (f24..f31)
    var cfg_call = ControlFlowGraph.init(allocator);
    defer cfg_call.deinit();
    var bb_call = BasicBlock.init(allocator, 0);
    const cv0 = try cfg_call.allocVreg();
    const cv1 = try cfg_call.allocVreg();
    const cv2 = try cfg_call.allocVreg();
    const cf0 = try cfg_call.allocVreg();
    try bb_call.instructions.append(.{ .op = .const_i64, .dst = .{ .vreg = cv0 }, .src1 = .{ .imm_i64 = 11 } });
    try bb_call.instructions.append(.{ .op = .const_f64, .dst = .{ .vreg = cf0 }, .src1 = .{ .imm_f64 = 2.5 } });
    try bb_call.instructions.append(.{ .op = .call, .dst = .{ .vreg = cv1 }, .src1 = .{ .vreg = cv0 }, .extra = 0 });
    try bb_call.instructions.append(.{ .op = .i64_add, .dst = .{ .vreg = cv2 }, .src1 = .{ .vreg = cv0 }, .src2 = .{ .vreg = cv1 } });
    try bb_call.instructions.append(.{ .op = .f64_add, .dst = .{ .vreg = cf0 }, .src1 = .{ .vreg = cf0 }, .src2 = .{ .vreg = cf0 } });
    try bb_call.instructions.append(.{ .op = .ret, .src1 = .{ .vreg = cv2 } });
    try cfg_call.blocks.append(bb_call);

    const ls_call_map = try ls.allocateForArch(.loongarch64, &cfg_call);
    const gc_call_map = try gc.allocateForArch(.loongarch64, &cfg_call);
    for ([_]u16{ cv0, cv1, cv2 }) |v| {
        try std.testing.expect(ls_call_map[v] >= 23 and ls_call_map[v] <= 31);
        try std.testing.expect(gc_call_map[v] >= 23 and gc_call_map[v] <= 31);
    }
    try std.testing.expect(ls_call_map[cf0] >= 56 and ls_call_map[cf0] <= 63);
    try std.testing.expect(gc_call_map[cf0] >= 56 and gc_call_map[cf0] <= 63);

    // 4. End-to-end LoongArch64 codegen (and native execution when running on loongarch64 / qemu-loongarch64)
    const add_ft = zygos.types.FuncType{
        .params = &[_]zygos.types.ValType{ .i64, .i64 },
        .results = &[_]zygos.types.ValType{.i64},
    };
    const add_bc = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x7C, 0x0B }; // local.get 0; local.get 1; i64.add; end
    const add_body = zygos.module.FuncBody{ .locals = &.{}, .code = &add_bc };

    const code_ls = try la64.compileFunctionLa64(allocator, add_ft, add_body, false);
    defer allocator.free(code_ls);
    const code_gc = try la64.compileFunctionLa64(allocator, add_ft, add_body, true);
    defer allocator.free(code_gc);
    try std.testing.expect(code_ls.len >= 17 * 4);
    try std.testing.expectEqual(@as(usize, 0), code_ls.len % 4);
    try std.testing.expect(code_gc.len >= 17 * 4);

    if (comptime builtin.cpu.arch == .loongarch64 and zygos.has_native_jit) {
        var exec_mem = try zygos.ExecutableMemory.init(allocator, code_gc.len);
        defer exec_mem.deinit();
        try exec_mem.makeWritable();
        @memcpy(exec_mem.ptr[0..code_gc.len], code_gc);
        try exec_mem.makeExecutable();
        const fn_ptr: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(exec_mem.ptr));
        try std.testing.expectEqual(@as(i64, 42), fn_ptr(19, 23));
    }
}

test "LoongArch64 Mach Selection: Founding Subset Kinds" {
    const allocator = std.testing.allocator;
    // (func (param i32 i32) (result i32) local.get 0 local.get 1 i32.add)
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x09, 0x01,
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B,
    };
    var module = try zygos.parseAndValidate(allocator, &wasm);
    defer module.deinit();
    const func_type = module.types[0].def.func;
    var cfg = try jit_impl.buildCfg(allocator, func_type, module.codes[0], false, &module, false);
    defer cfg.deinit();
    var alloc_ls = LinearScanAllocator.init(allocator);
    defer alloc_ls.deinit();
    const reg_map = try alloc_ls.allocateForArch(.loongarch64, &cfg);
    var num_locals: u32 = @intCast(func_type.params.len);
    for (module.codes[0].locals) |loc| num_locals += loc.count;
    var mach = try jit_impl.selectInstructionsLoongArch64(allocator, &cfg, reg_map, 0, num_locals, 0);
    defer mach.deinit();

    try std.testing.expect(mach.items.len >= 6);
    try std.testing.expect(mach.items[0].kind == .label);
    try std.testing.expect(mach.items[1].kind == .epoch_check);
    var load_count: usize = 0;
    var add_count: usize = 0;
    for (mach.items) |mi| {
        try std.testing.expect(mi.kind != .deopt_trap);
        if (mi.kind == .load_mem) load_count += 1;
        if (mi.kind == .add_reg) {
            add_count += 1;
            try std.testing.expectEqual(@as(u8, 32), mi.op_size);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), load_count);
    try std.testing.expectEqual(@as(usize, 1), add_count);
    const last = mach.items[mach.items.len - 1];
    try std.testing.expect(last.kind == .jmp);
    try std.testing.expectEqual(@as(u32, 0xFFFFFFFE), last.jump_target);
}

test "LoongArch64 Mach Selection: Outside the Subset Refused by Name" {
    const allocator = std.testing.allocator;
    // (func (param f64) (result i32) local.get 0 i32.trunc_sat_f64_s)
    // trunc_sat stays outside the unit's coverage (it is refused
    // by name, with the saturating conversions named in the
    // unit's scope record), so the refusal-by-name contract is
    // exercised with an op the widened selector still refuses.
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7C, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x0A, 0x08, 0x01, 0x06,
        0x00, 0x20, 0x00, 0xFC, 0x02, 0x0B,
    };
    var module = try zygos.parseAndValidate(allocator, &wasm);
    defer module.deinit();
    const func_type = module.types[0].def.func;
    var cfg = try jit_impl.buildCfg(allocator, func_type, module.codes[0], false, &module, false);
    defer cfg.deinit();
    var alloc_ls = LinearScanAllocator.init(allocator);
    defer alloc_ls.deinit();
    const reg_map = try alloc_ls.allocateForArch(.loongarch64, &cfg);
    var num_locals: u32 = @intCast(func_type.params.len);
    for (module.codes[0].locals) |loc| num_locals += loc.count;
    try std.testing.expectError(
        error.UnsupportedLoongArchOp,
        jit_impl.selectInstructionsLoongArch64(allocator, &cfg, reg_map, 0, num_locals, 0),
    );
}

test "LoongArch64 Mach Selection: Spilled Allocation Refused by Name" {
    const allocator = std.testing.allocator;
    // (func (param i32 i32) (result i32) local.get 0 local.get 1 i32.add)
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x09, 0x01,
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B,
    };
    var module = try zygos.parseAndValidate(allocator, &wasm);
    defer module.deinit();
    const func_type = module.types[0].def.func;
    var cfg = try jit_impl.buildCfg(allocator, func_type, module.codes[0], false, &module, false);
    defer cfg.deinit();
    var alloc_ls = LinearScanAllocator.init(allocator);
    defer alloc_ls.deinit();
    const reg_map = try alloc_ls.allocateForArch(.loongarch64, &cfg);
    var num_locals: u32 = @intCast(func_type.params.len);
    for (module.codes[0].locals) |loc| num_locals += loc.count;
    const forged = try allocator.dupe(u8, reg_map);
    defer allocator.free(forged);
    forged[0] = 0x80;
    try std.testing.expectError(
        error.UnsupportedLoongArchSpill,
        jit_impl.selectInstructionsLoongArch64(allocator, &cfg, forged, 0, num_locals, 0),
    );
}

test "LoongArch64 Mach Selection: Scalar Coverage Selects the Mul Family" {
    const allocator = std.testing.allocator;
    // (func (param i32 i32) (result i32) local.get 0 local.get 1 i32.mul)
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x09, 0x01,
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6C, 0x0B,
    };
    var module = try zygos.parseAndValidate(allocator, &wasm);
    defer module.deinit();
    const func_type = module.types[0].def.func;
    var cfg = try jit_impl.buildCfg(allocator, func_type, module.codes[0], false, &module, false);
    defer cfg.deinit();
    var alloc_ls = LinearScanAllocator.init(allocator);
    defer alloc_ls.deinit();
    const reg_map = try alloc_ls.allocateForArch(.loongarch64, &cfg);
    var num_locals: u32 = @intCast(func_type.params.len);
    for (module.codes[0].locals) |loc| num_locals += loc.count;
    var mach = try jit_impl.selectInstructionsLoongArch64(allocator, &cfg, reg_map, 0, num_locals, 0);
    defer mach.deinit();
    var mul_count: usize = 0;
    var deopt_count: usize = 0;
    for (mach.items) |mi| {
        switch (mi.kind) {
            .mul_reg => mul_count += 1,
            .deopt_trap => deopt_count += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), mul_count);
    try std.testing.expectEqual(@as(usize, 0), deopt_count);
}

test "LoongArch64 Mach Selection: Global Get and Set Emit the Helpers" {
    const allocator = std.testing.allocator;
    // (module (global (mut i32) (i32.const 0))
    //   (func (result i32) global.get 0)
    //   (func (param i32) local.get 0 global.set 0))
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x09, 0x02, 0x60, 0x00, 0x01, 0x7F, 0x60,
        0x01, 0x7F, 0x00, 0x03, 0x03, 0x02, 0x00, 0x01,
        0x06, 0x06, 0x01, 0x7F, 0x01, 0x41, 0x00, 0x0B,
        0x0A, 0x0D, 0x02, 0x04, 0x00, 0x23, 0x00, 0x0B,
        0x06, 0x00, 0x20, 0x00, 0x24, 0x00, 0x0B,
    };
    var module = try zygos.parseAndValidate(allocator, &wasm);
    defer module.deinit();
    var alloc_ls = LinearScanAllocator.init(allocator);
    defer alloc_ls.deinit();

    const get_type = module.types[0].def.func;
    var get_cfg = try jit_impl.buildCfg(allocator, get_type, module.codes[0], false, &module, false);
    defer get_cfg.deinit();
    const get_map = try alloc_ls.allocateForArch(.loongarch64, &get_cfg);
    var get_mach = try jit_impl.selectInstructionsLoongArch64(allocator, &get_cfg, get_map, 0, 0, 0);
    defer get_mach.deinit();
    var get_count: usize = 0;
    for (get_mach.items) |mi| {
        if (mi.kind == .global_get_helper) get_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), get_count);

    const set_type = module.types[1].def.func;
    var set_cfg = try jit_impl.buildCfg(allocator, set_type, module.codes[1], false, &module, false);
    defer set_cfg.deinit();
    const set_map = try alloc_ls.allocateForArch(.loongarch64, &set_cfg);
    var set_mach = try jit_impl.selectInstructionsLoongArch64(allocator, &set_cfg, set_map, 0, 1, 0);
    defer set_mach.deinit();
    var set_count: usize = 0;
    for (set_mach.items) |mi| {
        if (mi.kind == .global_set_helper) set_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), set_count);
}

test "LoongArch64 Mach Selection: Tls Base Emits the Helper" {
    const allocator = std.testing.allocator;
    // Module C of the guest TLS tests: memory (min 1), no TLS
    // declaration, "probe" () -> i32 = thread.tls_base (0xFE 0x51).
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
        0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01,
        0x07, 0x09, 0x01, 0x05, 0x70, 0x72, 0x6F, 0x62,
        0x65, 0x00, 0x00, 0x0A, 0x06, 0x01, 0x04, 0x00,
        0xFE, 0x51, 0x0B,
    };
    var module = try zygos.parseAndValidate(allocator, &wasm);
    defer module.deinit();
    const func_type = module.types[0].def.func;
    var cfg = try jit_impl.buildCfg(allocator, func_type, module.codes[0], false, &module, false);
    defer cfg.deinit();
    var alloc_ls = LinearScanAllocator.init(allocator);
    defer alloc_ls.deinit();
    const reg_map = try alloc_ls.allocateForArch(.loongarch64, &cfg);
    var mach = try jit_impl.selectInstructionsLoongArch64(allocator, &cfg, reg_map, 0, 0, 0);
    defer mach.deinit();
    var tls_count: usize = 0;
    var deopt_count: usize = 0;
    for (mach.items) |mi| {
        switch (mi.kind) {
            .tls_base_helper => tls_count += 1,
            .deopt_trap => deopt_count += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), tls_count);
    try std.testing.expectEqual(@as(usize, 0), deopt_count);
}

test "LoongArch64 Mach Selection: Direct and Indirect Calls Emit" {
    const allocator = std.testing.allocator;
    var alloc_ls = LinearScanAllocator.init(allocator);
    defer alloc_ls.deinit();

    // (module (func (param i32) (result i32) local.get 0)
    //         (func (result i32) i32.const 41 call 0))
    const direct_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0A, 0x02, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x60, 0x00, 0x01, 0x7F, 0x03, 0x03, 0x02, 0x00,
        0x01, 0x0A, 0x0D, 0x02, 0x04, 0x00, 0x20, 0x00,
        0x0B, 0x06, 0x00, 0x41, 0x29, 0x10, 0x00, 0x0B,
    };
    var direct_mod = try zygos.parseAndValidate(allocator, &direct_wasm);
    defer direct_mod.deinit();
    const caller_type = direct_mod.types[1].def.func;
    var caller_cfg = try jit_impl.buildCfg(allocator, caller_type, direct_mod.codes[1], false, &direct_mod, false);
    defer caller_cfg.deinit();
    const caller_map = try alloc_ls.allocateForArch(.loongarch64, &caller_cfg);
    var caller_mach = try jit_impl.selectInstructionsLoongArch64(allocator, &caller_cfg, caller_map, 0, 0, 0);
    defer caller_mach.deinit();
    var direct_count: usize = 0;
    for (caller_mach.items) |mi| {
        if (mi.kind == .call_direct) direct_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), direct_count);

    // (module (table 1 funcref)
    //   (func (result i32) i32.const 0 call_indirect (type 0)))
    const indirect_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
        0x02, 0x01, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00,
        0x01, 0x0A, 0x09, 0x01, 0x07, 0x00, 0x41, 0x00,
        0x11, 0x00, 0x00, 0x0B,
    };
    var indirect_mod = try zygos.parseAndValidate(allocator, &indirect_wasm);
    defer indirect_mod.deinit();
    const ind_type = indirect_mod.types[0].def.func;
    var ind_cfg = try jit_impl.buildCfg(allocator, ind_type, indirect_mod.codes[0], false, &indirect_mod, false);
    defer ind_cfg.deinit();
    const ind_map = try alloc_ls.allocateForArch(.loongarch64, &ind_cfg);
    var ind_mach = try jit_impl.selectInstructionsLoongArch64(allocator, &ind_cfg, ind_map, 0, 0, 0);
    defer ind_mach.deinit();
    var indirect_count: usize = 0;
    for (ind_mach.items) |mi| {
        if (mi.kind == .call_indirect_ic) indirect_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), indirect_count);
}

// ---------------------------------------------------------------------------
// LA-U4: SIMD selection. The forms the CFG builder lowers select
// to the helper kinds the encoder executes natively with LSX;
// the dot products refuse by name.
// ---------------------------------------------------------------------------

const LaMachInstrKind = zygos.jit.instruction_selector.MachInstrKind;

fn buildSimdBinopModule(a: std.mem.Allocator, op: []const u8) ![]u8 {
    var wasm = std.ArrayList(u8).empty;
    errdefer wasm.deinit(a);
    try wasm.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    try wasm.appendSlice(a, &.{ 0x01, 0x07, 0x01, 0x60, 0x02, 0x7B, 0x7B, 0x01, 0x7B });
    try wasm.appendSlice(a, &.{ 0x03, 0x02, 0x01, 0x00 });
    var body = std.ArrayList(u8).empty;
    defer body.deinit(a);
    try body.appendSlice(a, &.{ 0x00, 0x20, 0x00, 0x20, 0x01 });
    try body.appendSlice(a, op);
    try body.append(a, 0x0B);
    try wasm.append(a, 0x0A);
    try wasm.append(a, @intCast(body.items.len + 2));
    try wasm.append(a, 0x01);
    try wasm.append(a, @intCast(body.items.len));
    try wasm.appendSlice(a, body.items);
    return wasm.toOwnedSlice(a);
}

fn expectSimdKind(a: std.mem.Allocator, wasm: []const u8, kind: LaMachInstrKind) !void {
    var module = try zygos.parseAndValidate(a, wasm);
    defer module.deinit();
    const func_type = module.types[0].def.func;
    var cfg = try jit_impl.buildCfg(a, func_type, module.codes[0], false, &module, false);
    defer cfg.deinit();
    var alloc_ls = LinearScanAllocator.init(a);
    defer alloc_ls.deinit();
    const reg_map = try alloc_ls.allocateForArch(.loongarch64, &cfg);
    var num_locals: u32 = @intCast(func_type.params.len);
    for (module.codes[0].locals) |loc| num_locals += loc.count;
    var mach = try jit_impl.selectInstructionsLoongArch64(a, &cfg, reg_map, 0, num_locals, 0);
    defer mach.deinit();
    var count: usize = 0;
    for (mach.items) |mi| {
        try std.testing.expect(mi.kind != .deopt_trap);
        if (mi.kind == kind) count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "LoongArch64 Mach Selection: SIMD Surface Emits the Helper Kinds" {
    const a = std.testing.allocator;
    const cases = [_]struct { op: []const u8, kind: LaMachInstrKind }{
        .{ .op = &.{ 0xFD, 0x6E }, .kind = .simd_i8x16_add_helper },
        .{ .op = &.{ 0xFD, 0x4E }, .kind = .simd_v128_and_helper },
        .{ .op = &.{ 0xFD, 0x50 }, .kind = .simd_v128_or_helper },
        .{ .op = &.{ 0xFD, 0x51 }, .kind = .simd_v128_xor_helper },
        .{ .op = &.{ 0xFD, 0x8E, 0x01 }, .kind = .simd_i16x8_add_helper },
        .{ .op = &.{ 0xFD, 0x91, 0x01 }, .kind = .simd_i16x8_sub_helper },
        .{ .op = &.{ 0xFD, 0xAE, 0x01 }, .kind = .simd_i32x4_add_helper },
        .{ .op = &.{ 0xFD, 0xB1, 0x01 }, .kind = .simd_i32x4_sub_helper },
        .{ .op = &.{ 0xFD, 0xCE, 0x01 }, .kind = .simd_i64x2_add_helper },
        .{ .op = &.{ 0xFD, 0xD1, 0x01 }, .kind = .simd_i64x2_sub_helper },
    };
    for (cases) |c| {
        const wasm = try buildSimdBinopModule(a, c.op);
        defer a.free(wasm);
        try expectSimdKind(a, wasm, c.kind);
    }
    // (func (param v128) (result v128) local.get 0 v128.not)
    const not_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7B, 0x01, 0x7B,
        0x03, 0x02, 0x01, 0x00, 0x0A, 0x08, 0x01, 0x06,
        0x00, 0x20, 0x00, 0xFD, 0x4D, 0x0B,
    };
    try expectSimdKind(a, &not_wasm, .simd_v128_not_helper);
    // (func (result v128) v128.const 1..16)
    const const_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7B, 0x03,
        0x02, 0x01, 0x00, 0x0A, 0x16, 0x01, 0x14, 0x00,
        0xFD, 0x0C, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06,
        0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E,
        0x0F, 0x10, 0x0B,
    };
    try expectSimdKind(a, &const_wasm, .simd_v128_const_helper);
    // (module (memory 1) (func (param i32) (result v128)
    //   local.get 0 v128.load))
    const load_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7B,
        0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00,
        0x01, 0x0A, 0x0A, 0x01, 0x08, 0x00, 0x20, 0x00,
        0xFD, 0x00, 0x00, 0x00, 0x0B,
    };
    try expectSimdKind(a, &load_wasm, .simd_v128_load_helper);
}

test "LoongArch64 Mach Selection: SIMD Dot Products Refused by Name" {
    const a = std.testing.allocator;
    // (func (param v128 v128) (result v128) local.get 0
    //   local.get 1 i32x4.dot_i16x8_s)
    const wasm = try buildSimdBinopModule(a, &.{ 0xFD, 0xBA, 0x01 });
    defer a.free(wasm);
    var module = try zygos.parseAndValidate(a, wasm);
    defer module.deinit();
    const func_type = module.types[0].def.func;
    var cfg = try jit_impl.buildCfg(a, func_type, module.codes[0], false, &module, false);
    defer cfg.deinit();
    var alloc_ls = LinearScanAllocator.init(a);
    defer alloc_ls.deinit();
    const reg_map = try alloc_ls.allocateForArch(.loongarch64, &cfg);
    var num_locals: u32 = @intCast(func_type.params.len);
    for (module.codes[0].locals) |loc| num_locals += loc.count;
    try std.testing.expectError(
        error.UnsupportedLoongArchOp,
        jit_impl.selectInstructionsLoongArch64(a, &cfg, reg_map, 0, num_locals, 0),
    );
}
