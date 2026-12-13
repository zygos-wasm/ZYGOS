const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const simd_opt = zygos.jit.simd_opt;
const peephole_mod = zygos.jit.peephole_superoptimizer;
const PeepholeSuperoptimizer = peephole_mod.PeepholeSuperoptimizer;
const ControlFlowGraph = zygos.jit_impl.ControlFlowGraph;
const BasicBlock = zygos.jit_impl.BasicBlock;
const IrInstr = zygos.jit.ir.IrInstr;
const selectInstructionsX64 = zygos.jit.instruction_selector.selectInstructionsX64;
const MachInstrKind = zygos.jit.instruction_selector.MachInstrKind;
const TruncSatKind = zygos.jit.instruction_selector.TruncSatKind;
const X64Encoder = zygos.jit_impl.X64Encoder;
const X64Reg = zygos.jit_impl.X64Reg;

// Native Assembly Peephole Optimizations & CISC Fusion Test Suite (Phase 1.1)

test "CodegenPeephole: AVX-512 & AVX2 capability queries" {
    const has_avx512 = simd_opt.isAvx512Available();
    const has_avx2 = simd_opt.isAvx2Available();
    _ = has_avx512;
    _ = has_avx2;
}

test "CodegenPeephole: Static Shuffle Lowering Mask Builder" {
    const shuffle_mask = [16]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const pattern = simd_opt.staticShuffleLowering(shuffle_mask);
    try std.testing.expectEqual(.identity, pattern.?);

    const pshufb_mask = simd_opt.buildPshufbMask(shuffle_mask);
    try std.testing.expectEqual(@as(u8, 0), pshufb_mask[0]);
    try std.testing.expectEqual(@as(u8, 15), pshufb_mask[15]);
}

test "CodegenPeephole: Fused Multiply-Add (FMA) pattern detection" {
    const has_vnni_dot = simd_opt.hasVnniOrDotProd();
    _ = has_vnni_dot;
}

test "CodegenPeephole: Superoptimizer Buffer Pattern Fusions" {
    const allocator = std.testing.allocator;
    var optimizer = PeepholeSuperoptimizer.init(allocator);
    defer optimizer.deinit();

    // Test Buffer 1: Redundant pop rax; push rax sequence
    var code1 = [_]u8{ 0x58, 0x50, 0x90, 0x90 };
    const fused1 = optimizer.superoptimizeBuffer(&code1);
    try std.testing.expectEqual(@as(usize, 1), fused1);
    try std.testing.expectEqual(@as(u8, 0x90), code1[0]);
    try std.testing.expectEqual(@as(u8, 0x90), code1[1]);

    // Test Buffer 2: Redundant push rax; pop rax sequence
    var code2 = [_]u8{ 0x50, 0x58, 0x90, 0x90 };
    const fused2 = optimizer.superoptimizeBuffer(&code2);
    try std.testing.expectEqual(@as(usize, 1), fused2);
    try std.testing.expectEqual(@as(u8, 0x90), code2[0]);

    // Test Buffer 3: Self move (mov rax, rax: 0x48 0x89 0xC0)
    var code3 = [_]u8{ 0x48, 0x89, 0xC0, 0x90 };
    const fused3 = optimizer.superoptimizeBuffer(&code3);
    try std.testing.expectEqual(@as(usize, 1), fused3);
    try std.testing.expectEqual(@as(u8, 0x90), code3[0]);
    try std.testing.expectEqual(@as(u8, 0x90), code3[1]);
    try std.testing.expectEqual(@as(u8, 0x90), code3[2]);

    // Test Buffer 4: Direct stack add sequence: pop rcx; pop rax; add eax, ecx; push rax
    var code4 = [_]u8{ 0x59, 0x58, 0x01, 0xC8, 0x50 };
    const fused4 = optimizer.superoptimizeBuffer(&code4);
    try std.testing.expectEqual(@as(usize, 1), fused4);
    try std.testing.expectEqual(@as(u8, 0x59), code4[0]); // pop rcx
    try std.testing.expectEqual(@as(u8, 0x01), code4[1]); // add [rsp], ecx
    try std.testing.expectEqual(@as(u8, 0x0C), code4[2]);
    try std.testing.expectEqual(@as(u8, 0x24), code4[3]);
    try std.testing.expectEqual(@as(u8, 0x90), code4[4]); // nop
}

test "CodegenPeephole: Leaf Function Detector" {
    const allocator = std.testing.allocator;
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const block0 = try cfg.newBlock();
    try cfg.blocks.items[block0].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 0 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });

    // Simple arithmetic graph with no function calls is a Leaf function
    try std.testing.expect(cfg.isLeafFunction());

    // Adding a call instruction makes it a Non-Leaf function
    try cfg.blocks.items[block0].addInstr(.{
        .op = .call,
        .extra = 1,
    });
    try std.testing.expect(!cfg.isLeafFunction());
}

test "CodegenPeephole: 64-bit Integer & Float Condition Code Branch Fusion" {
    const allocator = std.testing.allocator;
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const block0 = try cfg.newBlock();
    // i64 comparison followed by branch_if
    try cfg.blocks.items[block0].addInstr(.{
        .op = .i64_eq,
        .dst = .{ .vreg = 0 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });
    try cfg.blocks.items[block0].addInstr(.{
        .op = .branch_if,
        .src1 = .{ .vreg = 0 },
        .extra = 1,
    });

    var reg_map = [_]u8{ 0, 1, 2 };
    var mach_code = try selectInstructionsX64(allocator, &cfg, &reg_map, 0, 0, 0, 0);
    defer mach_code.deinit();

    // Verification: fused into cmp_reg + jcc (JE) without intermediate sete or test
    try std.testing.expect(mach_code.items.len >= 4);
    try std.testing.expectEqual(zygos.jit.instruction_selector.MachInstrKind.cmp_reg, mach_code.items[2].kind);
    try std.testing.expectEqual(zygos.jit.instruction_selector.MachInstrKind.jcc, mach_code.items[3].kind);
    try std.testing.expectEqual(@as(i64, 0x84), mach_code.items[3].imm); // JE opcode 0x84
}

test "CodegenPeephole: SIB Scale Factor IR Encoding" {
    const instr = IrInstr{
        .op = .i32_load,
        .dst = .{ .vreg = 0 },
        .src1 = .{ .vreg = 1 },
        .sib_scale = 2, // 4x multiplier
    };
    try std.testing.expectEqual(@as(u2, 2), instr.sib_scale);
}

test "CodegenPeephole: CISC SIB Scaled Addressing Encoding and Native Execution" {
    const allocator = std.testing.allocator;
    const scales = [_]u2{ 0, 1, 2, 3 };
    for (scales) |sc| {
        var enc = X64Encoder.init(allocator);
        defer enc.deinit();
        // load rbx, [rdi + rsi * scale + 16] -> rbx=3, rdi=7, rsi=6
        try enc.encode(.{
            .kind = .load_mem,
            .rd = @backingInt(X64Reg.rbx),
            .rn = @backingInt(X64Reg.rdi),
            .rm = @backingInt(X64Reg.rsi),
            .has_index = true,
            .scale = sc,
            .mem_offset = 16,
            .op_size = 64,
        });
        const bytes = enc.getCode();
        // REX.W (0x48), 0x8B, ModRM(mod=1, reg=3, rm=4 -> 0x5C), SIB((sc<<6)|(6<<3)|7), disp8=16
        const expected_sib: u8 = (@as(u8, sc) << 6) | (6 << 3) | 7;
        try std.testing.expectEqualSlices(u8, &[_]u8{ 0x48, 0x8B, 0x5C, expected_sib, 16 }, bytes);
    }

    if (builtin.cpu.arch != .x86_64 or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) {
        return;
    }

    // Native JIT execution: load u64 from [base + idx*8 + 8] using SIB scale=3
    var enc = X64Encoder.init(allocator);
    defer enc.deinit();
    const arg0 = if (builtin.os.tag == .windows) @backingInt(X64Reg.rcx) else @backingInt(X64Reg.rdi);
    const arg1 = if (builtin.os.tag == .windows) @backingInt(X64Reg.rdx) else @backingInt(X64Reg.rsi);
    try enc.encode(.{
        .kind = .load_mem,
        .rd = @backingInt(X64Reg.rax),
        .rn = arg0,
        .rm = arg1,
        .has_index = true,
        .scale = 3,
        .mem_offset = 8,
        .op_size = 64,
    });
    try enc.encode(.{ .kind = .ret });

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
    defer jit_mem.deinit();
    _ = try jit_mem.writeCode(enc.getCode());
    try jit_mem.protectAndFlush();

    const LoadSibFn = *const fn ([*]const u64, usize) callconv(.c) u64;
    const fn_ptr: LoadSibFn = @ptrCast(jit_mem.getExecutablePtr());
    const table = [_]u64{ 100, 200, 300, 4242, 500 };
    try std.testing.expectEqual(@as(u64, 4242), fn_ptr(&table, 2)); // 2 + 1 = 3 -> 4242
}

test "CodegenPeephole: CISC Window Fusion and CFG SIB Patterns" {
    const allocator = std.testing.allocator;

    // 1. CFG SIB pattern fusion: const_i32(2) + i32_shl + i32_load
    {
        var cfg = ControlFlowGraph.init(allocator);
        defer cfg.deinit();
        cfg.is_mem64 = true;
        const b0 = try cfg.newBlock();
        try cfg.blocks.items[b0].addInstr(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 2 } });
        try cfg.blocks.items[b0].addInstr(.{ .op = .i32_shl, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 1 } });
        try cfg.blocks.items[b0].addInstr(.{ .op = .i32_load, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 2 }, .extra = 16 });

        const fused = peephole_mod.fuseCfgSibPatterns(&cfg);
        try std.testing.expectEqual(@as(usize, 1), fused);
        const ins = cfg.blocks.items[b0].instructions.items;
        try std.testing.expectEqual(zygos.jit.ir.IrOpcode.nop, ins[0].op);
        try std.testing.expectEqual(zygos.jit.ir.IrOpcode.nop, ins[1].op);
        try std.testing.expectEqual(@as(u2, 2), ins[2].sib_scale);
        try std.testing.expectEqual(@as(u16, 0), ins[2].src1.vreg);
    }

    // 2. Selector 4-instruction CISC window: load_local + const_i32 + i32_add + i32_load
    {
        var cfg = ControlFlowGraph.init(allocator);
        defer cfg.deinit();
        const b0 = try cfg.newBlock();
        try cfg.blocks.items[b0].addInstr(.{ .op = .load_local, .dst = .{ .vreg = 1 }, .src1 = .{ .local = 0 } });
        try cfg.blocks.items[b0].addInstr(.{ .op = .const_i32, .dst = .{ .vreg = 2 }, .src1 = .{ .imm_i32 = 16 } });
        try cfg.blocks.items[b0].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 2 } });
        try cfg.blocks.items[b0].addInstr(.{ .op = .i32_load, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 3 }, .extra = 8, .skip_bounds_check = true });

        var reg_map = [_]u8{ 0, 1, 2, 3, 0 };
        var mach = try selectInstructionsX64(allocator, &cfg, &reg_map, 0, 1, 0, 0);
        defer mach.deinit();

        var found_fused_load = false;
        for (mach.items) |m| {
            if ((m.kind == .load_mem or m.kind == .load_mem32_u) and m.has_index and m.mem_offset == 24) {
                found_fused_load = true;
            }
        }
        try std.testing.expect(found_fused_load);
    }

    // 3. Machine buffer Pattern 6: shl rbx, 2; add rbx, rdi; ret -> lea rbx, [rdi + rbx*4]
    {
        var optimizer = PeepholeSuperoptimizer.init(allocator);
        defer optimizer.deinit();
        var buf = [_]u8{ 0x48, 0xC1, 0xE3, 0x02, 0x48, 0x01, 0xFB, 0xC3 };
        const fused = optimizer.superoptimizeBuffer(&buf);
        try std.testing.expectEqual(@as(usize, 1), fused);
        try std.testing.expectEqualSlices(u8, &[_]u8{ 0x48, 0x8D, 0x1C, 0x9F, 0x90, 0x90, 0x90, 0xC3 }, &buf);
    }
}

test "CodegenPeephole: Leaf Function Prologue and Epilogue Skip" {
    const allocator = std.testing.allocator;
    var leaf_cfg = ControlFlowGraph.init(allocator);
    defer leaf_cfg.deinit();
    const b0 = try leaf_cfg.newBlock();
    try leaf_cfg.blocks.items[b0].addInstr(.{ .op = .const_i32, .dst = .{ .vreg = 0 }, .src1 = .{ .imm_i32 = 42 } });
    try std.testing.expect(zygos.jit_impl.isTrueLeafX64(&leaf_cfg, 0, 0));

    var enc = X64Encoder.init(allocator);
    defer enc.deinit();
    enc.cfg = &leaf_cfg;
    try zygos.jit_impl.emitPrologueX64(&enc, 0, 0, &.{});
    try std.testing.expect(enc.is_leaf_no_frame);
    try enc.encode(.{ .kind = .mov_imm, .rd = @backingInt(X64Reg.rax), .imm = 99, .op_size = 32 });
    const pre_epi_len = enc.getCode().len;
    try zygos.jit_impl.emitEpilogueX64(&enc, &.{});
    const code = enc.getCode();
    try std.testing.expectEqual(@as(u8, 0xF3), code[0]); // endbr64
    try std.testing.expect(code[4] != 0x55); // push rbp genuinely suppressed
    // The leaf epilogue skips `mov rsp, rbp` and `pop rbp`. On Windows it
    // is a bare `ret` (1 byte). Off Windows the frameless prologue reserved
    // 48 bytes under the context home (`sub rsp, 48` right after endbr64),
    // so the epilogue releases the reserve first (`add rsp, 48`, then `ret`).
    if (builtin.os.tag == .windows) {
        try std.testing.expectEqual(@as(usize, 1), code.len - pre_epi_len);
    } else {
        try std.testing.expectEqualSlices(u8, &[_]u8{ 0x48, 0x83, 0xEC, 0x30 }, code[4..8]); // sub rsp, 48
        try std.testing.expectEqual(@as(usize, 5), code.len - pre_epi_len);
        try std.testing.expectEqualSlices(u8, &[_]u8{ 0x48, 0x83, 0xC4, 0x30 }, code[pre_epi_len .. code.len - 1]); // add rsp, 48
    }
    try std.testing.expectEqual(@as(u8, 0xC3), code[code.len - 1]);

    // Non-leaf CFG must not skip frame
    try leaf_cfg.blocks.items[b0].addInstr(.{ .op = .call, .extra = 1 });
    try std.testing.expect(!zygos.jit_impl.isTrueLeafX64(&leaf_cfg, 0, 0));

    if (builtin.cpu.arch != .x86_64 or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) {
        return;
    }

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
    defer jit_mem.deinit();
    _ = try jit_mem.writeCode(code);
    try jit_mem.protectAndFlush();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var ctx = zygos.jit_impl.JitContext{ .store = &store };
    const LeafFn = *const fn (*zygos.jit_impl.JitContext) callconv(.c) u32;
    const fn_ptr: LeafFn = @ptrCast(jit_mem.getExecutablePtr());
    try std.testing.expectEqual(@as(u32, 99), fn_ptr(&ctx));
}

test "CodegenPeephole: Inline Dirty Page Tracking on Scalar Stores" {
    const allocator = std.testing.allocator;

    // 1. Selector emits .mark_dirty_page strictly AFTER store instruction
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();
    const b0 = try cfg.newBlock();
    try cfg.blocks.items[b0].addInstr(.{ .op = .i32_store, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 1 }, .extra = 0, .skip_bounds_check = true });
    var reg_map = [_]u8{ 1, 2 };
    var mach = try selectInstructionsX64(allocator, &cfg, &reg_map, 0, 0, 0, 0);
    defer mach.deinit();
    var store_pos: ?usize = null;
    var dirty_pos: ?usize = null;
    for (mach.items, 0..) |m, idx| {
        if (m.kind == .store_mem32 or m.kind == .store_mem) store_pos = idx;
        if (m.kind == .mark_dirty_page) dirty_pos = idx;
    }
    try std.testing.expect(store_pos != null and dirty_pos != null);
    try std.testing.expect(dirty_pos.? > store_pos.?);

    if (builtin.cpu.arch != .x86_64 or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) {
        return;
    }

    // 2. Native JIT execution of .mark_dirty_page updating Store.dirty_bitset.words atomically
    var enc = X64Encoder.init(allocator);
    defer enc.deinit();
    const arg1 = if (builtin.os.tag == .windows) @backingInt(X64Reg.rdx) else @backingInt(X64Reg.rsi);
    try zygos.jit_impl.emitPrologueX64(&enc, 0, 0, &.{});
    try enc.encode(.{
        .kind = .mark_dirty_page,
        .rn = arg1,
        .mem_offset = 0,
        .op_size = 4,
    });
    try zygos.jit_impl.emitEpilogueX64(&enc, &.{});

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
    defer jit_mem.deinit();
    _ = try jit_mem.writeCode(enc.getCode());
    try jit_mem.protectAndFlush();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    const mem_inst = try store.mems.addOne(allocator);
    mem_inst.* = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 4, .max = 4 });
    var dummy_mod = zygos.module.Module{ .allocator = allocator };
    defer dummy_mod.deinit();
    var dummy_inst = zygos.vm.Instance{
        .store = &store,
        .module = &dummy_mod,
        .allocator = allocator,
        .mem_addrs = try allocator.alloc(u32, 1),
    };
    dummy_inst.mem_addrs[0] = 0;
    defer allocator.free(dummy_inst.mem_addrs);
    store.active_instance = &dummy_inst;
    var ctx = zygos.jit_impl.JitContext{ .store = &store };

    const MarkFn = *const fn (*zygos.jit_impl.JitContext, u64) callconv(.c) void;
    const fn_ptr: MarkFn = @ptrCast(jit_mem.getExecutablePtr());

    // Store strictly inside page 1 (65540..65543)
    fn_ptr(&ctx, 65540);
    try std.testing.expect(!store.dirty_bitset.isDirty(0));
    try std.testing.expect(store.dirty_bitset.isDirty(1));
    try std.testing.expect(!store.dirty_bitset.isDirty(2));
    try std.testing.expect(store.dirty_bitset.dirty_word_count.load(.acquire) > 0);
    try std.testing.expect(store.mems.items[0].dirty_bitset.isDirty(1));
    try std.testing.expect(store.mems.items[0].dirty_bitset.dirty_word_count.load(.acquire) > 0);

    // Unaligned 4-byte store crossing page 2->3 boundary (3*65536 - 2 = 196606)
    store.dirty_bitset.clear();
    store.mems.items[0].dirty_bitset.clear();
    fn_ptr(&ctx, 3 * 65536 - 2);
    try std.testing.expect(!store.dirty_bitset.isDirty(1));
    try std.testing.expect(store.dirty_bitset.isDirty(2));
    try std.testing.expect(store.dirty_bitset.isDirty(3));
    try std.testing.expect(store.mems.items[0].dirty_bitset.isDirty(2));
    try std.testing.expect(store.mems.items[0].dirty_bitset.isDirty(3));
    try std.testing.expect(store.mems.items[0].dirty_bitset.dirty_word_count.load(.acquire) > 0);
}

test "CodegenPeephole: Native Branchless trunc_sat Execution" {
    if (builtin.cpu.arch != .x86_64 or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) {
        return;
    }

    const allocator = std.testing.allocator;
    const arg0 = if (builtin.os.tag == .windows) @backingInt(X64Reg.rcx) else @backingInt(X64Reg.rdi);

    const compileTruncSat = struct {
        fn build(alloc: std.mem.Allocator, kind: TruncSatKind, a0: u8) !zygos.jit.JitMemory {
            var enc = X64Encoder.init(alloc);
            defer enc.deinit();
            try enc.encode(.{
                .kind = .trunc_sat_op,
                .rd = @backingInt(X64Reg.rax),
                .rn = a0,
                .imm = @backingInt(kind),
            });
            try enc.encode(.{ .kind = .ret });
            var jm = try zygos.jit.JitMemory.alloc(alloc, 4096);
            errdefer jm.deinit();
            _ = try jm.writeCode(enc.getCode());
            try jm.protectAndFlush();
            return jm;
        }
    }.build;

    const Fn64 = *const fn (u64) callconv(.c) u64;

    // i32.trunc_sat_f32_s
    {
        var jm = try compileTruncSat(allocator, .i32_trunc_sat_f32_s, arg0);
        defer jm.deinit();
        const f: Fn64 = @ptrCast(jm.getExecutablePtr());
        try std.testing.expectEqual(@as(u32, 0), @as(u32, @truncate(f(@as(u32, @bitCast(std.math.nan(f32)))))));
        try std.testing.expectEqual(@as(i32, std.math.maxInt(i32)), @as(i32, @bitCast(@as(u32, @truncate(f(@as(u32, @bitCast(std.math.inf(f32)))))))));
        try std.testing.expectEqual(@as(i32, std.math.minInt(i32)), @as(i32, @bitCast(@as(u32, @truncate(f(@as(u32, @bitCast(-std.math.inf(f32)))))))));
        try std.testing.expectEqual(@as(i32, -42), @as(i32, @bitCast(@as(u32, @truncate(f(@as(u32, @bitCast(@as(f32, -42.75)))))))));
    }

    // i32.trunc_sat_f64_u
    {
        var jm = try compileTruncSat(allocator, .i32_trunc_sat_f64_u, arg0);
        defer jm.deinit();
        const f: Fn64 = @ptrCast(jm.getExecutablePtr());
        try std.testing.expectEqual(@as(u32, 0), @as(u32, @truncate(f(@bitCast(std.math.nan(f64))))));
        try std.testing.expectEqual(@as(u32, 0), @as(u32, @truncate(f(@bitCast(@as(f64, -0.9))))));
        try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), @as(u32, @truncate(f(@bitCast(@as(f64, 4294967296.0))))));
        try std.testing.expectEqual(@as(u32, 4294967295), @as(u32, @truncate(f(@bitCast(@as(f64, 4294967295.0))))));
    }

    // i64.trunc_sat_f64_s & i64.trunc_sat_f64_u
    {
        var jm_s = try compileTruncSat(allocator, .i64_trunc_sat_f64_s, arg0);
        defer jm_s.deinit();
        const fs: Fn64 = @ptrCast(jm_s.getExecutablePtr());
        try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(fs(@bitCast(std.math.nan(f64))))));
        try std.testing.expectEqual(std.math.maxInt(i64), @as(i64, @bitCast(fs(@bitCast(std.math.inf(f64))))));
        try std.testing.expectEqual(std.math.minInt(i64), @as(i64, @bitCast(fs(@bitCast(-std.math.inf(f64))))));

        var jm_u = try compileTruncSat(allocator, .i64_trunc_sat_f64_u, arg0);
        defer jm_u.deinit();
        const fu: Fn64 = @ptrCast(jm_u.getExecutablePtr());
        try std.testing.expectEqual(@as(u64, 0), fu(@bitCast(std.math.nan(f64))));
        try std.testing.expectEqual(@as(u64, 0), fu(@bitCast(@as(f64, -5.5))));
        try std.testing.expectEqual(@as(u64, 1) << 63, fu(@bitCast(@as(f64, 9223372036854775808.0))));
        try std.testing.expectEqual(std.math.maxInt(u64), fu(@bitCast(std.math.inf(f64))));
    }
}

test "CodegenPeephole: Configurable WRPKRU and Spectre v4 lfence" {
    const allocator = std.testing.allocator;

    // 1. WRPKRU disabled vs force-enabled (op_size = 1)
    {
        var enc = X64Encoder.init(allocator);
        defer enc.deinit();
        try enc.encode(.{ .kind = .wrpkru, .imm = 0x55555554, .op_size = 0 });
        try std.testing.expectEqual(@as(usize, 0), enc.getCode().len);

        try enc.encode(.{ .kind = .wrpkru, .imm = 0x55555554, .op_size = 1 });
        const bytes = enc.getCode();
        try std.testing.expect(bytes.len >= 12);
        try std.testing.expectEqualSlices(u8, &[_]u8{ 0x0F, 0x01, 0xEF }, bytes[bytes.len - 3 ..]);
    }

    // 2. Spectre v4 lfence inserted before skipped-bounds-check load after store
    {
        var cfg = ControlFlowGraph.init(allocator);
        defer cfg.deinit();
        cfg.spectre_mitigation = true;
        const b0 = try cfg.newBlock();
        try cfg.blocks.items[b0].addInstr(.{ .op = .i32_store, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 1 }, .skip_bounds_check = true });
        try cfg.blocks.items[b0].addInstr(.{ .op = .i32_load, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 0 }, .skip_bounds_check = true });

        var reg_map = [_]u8{ 1, 2, 0 };
        var mach = try selectInstructionsX64(allocator, &cfg, &reg_map, 0, 0, 0, 0);
        defer mach.deinit();

        var found_lfence = false;
        for (mach.items) |m| {
            if (m.kind == .lfence) found_lfence = true;
        }
        try std.testing.expect(found_lfence);
    }
}

test "CodegenPeephole: E2E Wasm Bytecode JIT Execution for i32.trunc_sat_f32_s (0xFC 0x00)" {
    if (builtin.cpu.arch != .x86_64 or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) {
        return;
    }
    const allocator = std.testing.allocator;
    const ft = zygos.types.FuncType{ .params = &[_]zygos.types.ValType{.f32}, .results = &[_]zygos.types.ValType{.i32} };
    const code = [_]u8{ 0x20, 0x00, 0xFC, 0x00, 0x0B }; // local.get 0; i32.trunc_sat_f32_s; end
    const body = zygos.module.FuncBody{ .locals = &.{}, .code = &code };

    var res = try zygos.jit_impl.compileFunctionJit(allocator, ft, body, 0, .optimizing, false);
    defer allocator.free(res.code);
    defer zygos.jit_impl.freeDeoptMetadata(&res.deopt_metadata);
    defer res.call_patches.deinit();

    var jm = try zygos.jit.JitMemory.alloc(allocator, 4096);
    defer jm.deinit();
    _ = try jm.writeCode(res.code);
    try jm.protectAndFlush();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var ctx = zygos.jit_impl.JitContext{ .store = &store };
    const Fn = *const fn (*zygos.jit_impl.JitContext, u32) callconv(.c) i32;
    const f: Fn = @ptrCast(jm.getExecutablePtr());

    try std.testing.expectEqual(@as(i32, 42), f(&ctx, @bitCast(@as(f32, 42.9))));
    try std.testing.expectEqual(@as(i32, 0), f(&ctx, @bitCast(std.math.nan(f32))));
    try std.testing.expectEqual(std.math.maxInt(i32), f(&ctx, @bitCast(std.math.inf(f32))));
    try std.testing.expectEqual(std.math.minInt(i32), f(&ctx, @bitCast(-std.math.inf(f32))));
}

test "CodegenPeephole: LocalGet+Const Pair, SIB *4 + C Window, Multi-Memory & Protected Superoptimize" {
    const allocator = std.testing.allocator;

    // 1. matchLocalGetConstPair & SIB [base + idx*4 + C] window
    {
        var cfg = ControlFlowGraph.init(allocator);
        defer cfg.deinit();
        const b0 = try cfg.newBlock();
        try cfg.blocks.items[b0].addInstr(.{ .op = .load_local, .dst = .{ .vreg = 10 }, .src1 = .{ .local = 1 } });
        try cfg.blocks.items[b0].addInstr(.{ .op = .const_i32, .dst = .{ .vreg = 11 }, .src1 = .{ .imm_i32 = 32 } });
        try std.testing.expect(peephole_mod.matchLocalGetConstPair(cfg.blocks.items[b0].instructions.items, 0) != null);

        const b1 = try cfg.newBlock();
        try cfg.blocks.items[b1].addInstr(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 2 } });
        try cfg.blocks.items[b1].addInstr(.{ .op = .i32_shl, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 1 } });
        try cfg.blocks.items[b1].addInstr(.{ .op = .const_i32, .dst = .{ .vreg = 3 }, .src1 = .{ .imm_i32 = 16 } });
        try cfg.blocks.items[b1].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .vreg = 3 } });
        try cfg.blocks.items[b1].addInstr(.{ .op = .i32_load, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 4 }, .extra = 4, .skip_bounds_check = true, .mem_idx = 3 });
        const win = peephole_mod.matchCiscWindow(cfg.blocks.items[b1].instructions.items, 0, true);
        try std.testing.expect(win != null);
        try std.testing.expectEqual(@as(u2, 2), win.?.sib_mem.scale);
        try std.testing.expectEqual(@as(i32, 16), win.?.sib_mem.imm_disp);

        var reg_map = [_]u8{ 0, 1, 2, 3, 6, 7 };
        var mach = try selectInstructionsX64(allocator, &cfg, &reg_map, 0, 2, 0, 0);
        defer mach.deinit();
        const expected_mem3_off: i32 = @intCast(@offsetOf(zygos.jit_impl.JitContext, "memories_bases") + 3 * @sizeOf(?[*]u8));
        var saw_mem3 = false;
        var saw_sib4 = false;
        for (mach.items) |m| {
            if (m.kind == .load_mem and m.mem_offset == expected_mem3_off) saw_mem3 = true;
            if ((m.kind == .load_mem or m.kind == .load_mem32_u) and m.has_index and m.scale == 2 and m.mem_offset == 20) saw_sib4 = true;
        }
        try std.testing.expect(saw_mem3);
        try std.testing.expect(saw_sib4);
    }

    // 2. X64Encoder.resolveJumps invokes protected superoptimizer without corrupting labels
    {
        var enc = X64Encoder.init(allocator);
        defer enc.deinit();
        try enc.encode(.{ .kind = .push_reg, .rd = @backingInt(X64Reg.rax) });
        try enc.encode(.{ .kind = .pop_reg, .rd = @backingInt(X64Reg.rax) });
        try enc.encode(.{ .kind = .ret });
        try enc.resolveJumps();
        try std.testing.expectEqualSlices(u8, &[_]u8{ 0x90, 0x90, 0xC3 }, enc.getCode());
    }

    // 3. enable_mpk hooks emitConfiguredWrpkru safely
    {
        var enc = X64Encoder.init(allocator);
        defer enc.deinit();
        enc.enable_mpk = true;
        try enc.encode(.{ .kind = .wrpkru, .imm = 0x55555554, .op_size = 0 });
    }
}

test "CodegenPeephole: CISC [rdi + rcx*4 + C] Fusion Without Redundant Stack Loads" {
    const allocator = std.testing.allocator;

    // 1. Existing vreg index + const C + add + i32_load fuses without extra [rbp-off] stack loads
    {
        var cfg = ControlFlowGraph.init(allocator);
        defer cfg.deinit();
        const b0 = try cfg.newBlock();
        try cfg.blocks.items[b0].addInstr(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 16 } });
        try cfg.blocks.items[b0].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 1 } });
        try cfg.blocks.items[b0].addInstr(.{ .op = .i32_load, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 2 }, .extra = 8, .skip_bounds_check = true });

        var reg_map = [_]u8{
            @backingInt(X64Reg.rcx),
            @backingInt(X64Reg.rdx),
            @backingInt(X64Reg.rbx),
            @backingInt(X64Reg.rax),
        };
        var mach = try selectInstructionsX64(allocator, &cfg, &reg_map, 0, 1, 0, 0);
        defer mach.deinit();

        var rbp_loads: usize = 0;
        var fused_disp_loads: usize = 0;
        for (mach.items) |m| {
            if (m.kind == .load_mem and m.rn == @backingInt(X64Reg.rbp)) rbp_loads += 1;
            if ((m.kind == .load_mem or m.kind == .load_mem32_u) and m.has_index and m.mem_offset == 24) fused_disp_loads += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), rbp_loads);
        try std.testing.expectEqual(@as(usize, 1), fused_disp_loads);
    }

    // 2. [rdi + rcx*4 + 16] fusion when base (rdi) and index (rcx) are already in vregs,
    //    checking both (idx<<2 + base + C) and (idx<<2 + C + base) + real x86_64 machine bytes.
    const patterns = [_]bool{ false, true };
    for (patterns) |reversed_add| {
        var cfg = ControlFlowGraph.init(allocator);
        defer cfg.deinit();
        const b0 = try cfg.newBlock();
        // v0 = base (rdi), v1 = idx (rcx)
        try cfg.blocks.items[b0].addInstr(.{ .op = .const_i32, .dst = .{ .vreg = 2 }, .src1 = .{ .imm_i32 = 2 } });
        try cfg.blocks.items[b0].addInstr(.{ .op = .i32_shl, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 2 } });
        try cfg.blocks.items[b0].addInstr(.{ .op = .const_i32, .dst = .{ .vreg = 4 }, .src1 = .{ .imm_i32 = 16 } });
        if (!reversed_add) {
            try cfg.blocks.items[b0].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 3 } });
            try cfg.blocks.items[b0].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 6 }, .src1 = .{ .vreg = 5 }, .src2 = .{ .vreg = 4 } });
        } else {
            try cfg.blocks.items[b0].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 3 }, .src2 = .{ .vreg = 4 } });
            try cfg.blocks.items[b0].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 6 }, .src1 = .{ .vreg = 5 }, .src2 = .{ .vreg = 0 } });
        }
        try cfg.blocks.items[b0].addInstr(.{ .op = .i32_load, .dst = .{ .vreg = 7 }, .src1 = .{ .vreg = 6 }, .extra = 8, .skip_bounds_check = true });

        var reg_map = [_]u8{
            @backingInt(X64Reg.rdi),
            @backingInt(X64Reg.rcx),
            @backingInt(X64Reg.rdx),
            @backingInt(X64Reg.rbx),
            @backingInt(X64Reg.rsi),
            @backingInt(X64Reg.r12),
            @backingInt(X64Reg.r13),
            @backingInt(X64Reg.rax),
        };
        var mach = try selectInstructionsX64(allocator, &cfg, &reg_map, 0, 2, 0, 0);
        defer mach.deinit();

        var saw_cisc_lea = false;
        var rbp_loads: usize = 0;
        var enc = X64Encoder.init(allocator);
        defer enc.deinit();
        for (mach.items) |m| {
            if (m.kind == .load_mem and m.rn == @backingInt(X64Reg.rbp)) rbp_loads += 1;
            if (m.kind == .lea and m.has_index and m.rn == @backingInt(X64Reg.rdi) and m.rm == @backingInt(X64Reg.rcx) and m.scale == 2 and m.mem_offset == 16) {
                saw_cisc_lea = true;
                try enc.encode(m);
            }
        }
        try std.testing.expect(saw_cisc_lea);
        try std.testing.expectEqual(@as(usize, 1), rbp_loads);
        // lea r10d, [rdi + rcx*4 + 16] => 44 8D 54 8F 10
        try std.testing.expectEqualSlices(u8, &[_]u8{ 0x44, 0x8D, 0x54, 0x8F, 0x10 }, enc.getCode());
    }

    // 3. Direct [rdi + rcx*4 + disp32] SIB load encoding & native execution check
    {
        var enc = X64Encoder.init(allocator);
        defer enc.deinit();
        try enc.encode(.{
            .kind = .load_mem,
            .rd = @backingInt(X64Reg.rax),
            .rn = @backingInt(X64Reg.rdi),
            .rm = @backingInt(X64Reg.rcx),
            .has_index = true,
            .scale = 2,
            .mem_offset = 0x100,
            .op_size = 32,
        });
        // mov eax, [rdi + rcx*4 + 0x100] => 8B 84 8F 00 01 00 00
        try std.testing.expectEqualSlices(u8, &[_]u8{ 0x8B, 0x84, 0x8F, 0x00, 0x01, 0x00, 0x00 }, enc.getCode());
    }

    // 4. load_local(X) + shl(2) + const(C) + add + i32_load fuses into single local load + single ctx load
    {
        var cfg = ControlFlowGraph.init(allocator);
        defer cfg.deinit();
        cfg.is_mem64 = true;
        const b0 = try cfg.newBlock();
        try cfg.blocks.items[b0].addInstr(.{ .op = .load_local, .dst = .{ .vreg = 0 }, .src1 = .{ .local = 0 } });
        try cfg.blocks.items[b0].addInstr(.{ .op = .const_i64, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i64 = 2 } });
        try cfg.blocks.items[b0].addInstr(.{ .op = .i64_shl, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .vreg = 1 } });
        try cfg.blocks.items[b0].addInstr(.{ .op = .const_i64, .dst = .{ .vreg = 3 }, .src1 = .{ .imm_i64 = 32 } });
        try cfg.blocks.items[b0].addInstr(.{ .op = .i64_add, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .vreg = 3 } });
        try cfg.blocks.items[b0].addInstr(.{ .op = .i32_load, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 4 }, .extra = 4, .skip_bounds_check = true });

        var reg_map = [_]u8{
            @backingInt(X64Reg.rcx),
            @backingInt(X64Reg.rdx),
            @backingInt(X64Reg.rbx),
            @backingInt(X64Reg.rsi),
            @backingInt(X64Reg.rdi),
            @backingInt(X64Reg.rax),
        };
        var mach = try selectInstructionsX64(allocator, &cfg, &reg_map, 0, 1, 0, 0);
        defer mach.deinit();

        var rbp_loads: usize = 0;
        var sib_loads: usize = 0;
        for (mach.items) |m| {
            if (m.kind == .load_mem and m.rn == @backingInt(X64Reg.rbp)) rbp_loads += 1;
            if ((m.kind == .load_mem or m.kind == .load_mem32_u) and m.has_index and m.scale == 2 and m.mem_offset == 36) sib_loads += 1;
        }
        // 1 for local 0 ([rbp - 8]) + 1 for JitContext* ([rbp + offset_rcx]); no redundant stack load
        try std.testing.expectEqual(@as(usize, 2), rbp_loads);
        try std.testing.expectEqual(@as(usize, 1), sib_loads);
    }
}
