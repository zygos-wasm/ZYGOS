const std = @import("std");
const vm = @import("../vm.zig");
const jit = @import("../jit_impl.zig");
const arm64_gc_eh = @import("arm64/emit_gc_eh.zig");
const sve = @import("arm64/emit_sve.zig");
const MachInstr = jit.MachInstr;

fn emitIndexedMem(encoder: anytype, base_op: u32, rt: u8, rn: u8, rm: u8) !void {
    const word: u32 = base_op |
        (@as(u32, @as(u5, @intCast(rm & 31))) << 16) |
        (@as(u32, @as(u5, @intCast(rn & 31))) << 5) |
        @as(u32, @as(u5, @intCast(rt & 31)));
    try encoder.emitWord(word);
}

fn emitMovReg64(encoder: anytype, rd: u5, rm: u5) !void {
    const word: u32 = 0xAA0003E0 | (@as(u32, rm) << 16) | @as(u32, rd);
    try encoder.emitWord(word);
}

fn emitLdpOffset(encoder: anytype, rt1: u5, rt2: u5, rn: u5, imm7: i7) !void {
    const offset: u32 = @as(u32, @bitCast(@as(i32, imm7))) & 0x7F;
    const word: u32 = (0b10_101_0_010_1 << 22) | (offset << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | @as(u32, rt1);
    try encoder.emitWord(word);
}

fn emitLoadSavedOrReg(encoder: anytype, dest: u5, src_reg: u8) !void {
    if (src_reg < 16) {
        const idx: u32 = src_reg;
        try encoder.emitWord(0xF94003E0 | (idx << 10) | dest); // LDR Xdest, [SP, #src*8]
    } else {
        try emitMovReg64(encoder, dest, @intCast(src_reg & 31));
    }
}

fn emitSaveX0To15(encoder: anytype) !void {
    try encoder.emitWord(0xD10203FF); // SUB SP, SP, #128
    var pair: u5 = 0;
    while (pair < 16) : (pair += 2) {
        try encoder.emitStpOffset(pair, pair + 1, 31, @intCast(pair));
    }
}

fn emitRestoreX0To15(encoder: anytype, dst_opt: ?u5) !void {
    try emitMovReg64(encoder, 16, 0);
    var pair: u5 = 0;
    while (pair < 16) : (pair += 2) {
        try emitLdpOffset(encoder, pair, pair + 1, 31, @intCast(pair));
    }
    try encoder.emitWord(0x910203FF); // ADD SP, SP, #128
    if (dst_opt) |rd| {
        try emitMovReg64(encoder, rd, 16);
    }
}

fn emitCallFnPtr(encoder: anytype, fn_addr: usize) !void {
    try encoder.emitMovz(17, @intCast(fn_addr & 0xFFFF), 0, true);
    try encoder.emitMovk(17, @intCast((fn_addr >> 16) & 0xFFFF), 1, true);
    try encoder.emitMovk(17, @intCast((fn_addr >> 32) & 0xFFFF), 2, true);
    try encoder.emitMovk(17, @intCast((fn_addr >> 48) & 0xFFFF), 3, true);
    try encoder.emitWord(0xD63F0220); // BLR X17
}

pub fn encodeArm64Extended(encoder: anytype, instr: MachInstr) !bool {
    if (try @import("arm64_math_helpers.zig").encodeArm64MathAndAtomics(encoder, instr)) return true;
    if (try @import("arm64_conv_helpers.zig").encodeArm64Conv(encoder, instr)) return true;
    if (try @import("arm64/emit_gc_eh.zig").encodeArm64GcEh(encoder, instr)) return true;
    switch (instr.kind) {
        .csdb => {
            try encoder.emitWord(0xD503229F);
            return true;
        },
        .isb => {
            try encoder.emitWord(0xD5033FDF);
            return true;
        },
        .sve_add_vec => {
            try encoder.emitSveAddVector(@intCast(instr.rd & 31), @intCast(instr.imm & 7), @intCast(instr.rn & 31), @intCast(instr.rm & 31));
            return true;
        },
        .sve_sdot => {
            try sve.emitSveSdot(encoder, @intCast(instr.rd & 31), @intCast(instr.rn & 31), @intCast(instr.rm & 31));
            return true;
        },
        .sve_udot => {
            try sve.emitSveUdot(encoder, @intCast(instr.rd & 31), @intCast(instr.rn & 31), @intCast(instr.rm & 31));
            return true;
        },
        .neon_sdot => {
            try sve.emitNeonSdot(encoder, @intCast(instr.rd & 31), @intCast(instr.rn & 31), @intCast(instr.rm & 31));
            return true;
        },
        .neon_udot => {
            try sve.emitNeonUdot(encoder, @intCast(instr.rd & 31), @intCast(instr.rn & 31), @intCast(instr.rm & 31));
            return true;
        },
        .mark_dirty_page => {
            try emitArm64MarkDirtyPage(encoder, instr);
            return true;
        },
        .csel => {
            const cond: u4 = @intCast(@as(u32, @bitCast(@as(i32, @truncate(instr.imm)))) & 0xF);
            const sf: u32 = if (instr.op_size == 64) 0x80000000 else 0;
            const rd: u5 = @intCast(instr.rd & 31);
            const rn: u5 = @intCast(instr.rn & 31);
            const rm: u5 = @intCast(instr.rm & 31);
            const word: u32 = sf | 0x1A800000 | (@as(u32, rm) << 16) | (@as(u32, cond) << 12) | (@as(u32, rn) << 5) | rd;
            try encoder.emitWord(word);
            return true;
        },
        .ud2 => {
            // UDF #0 triggers SIGILL -> error.UnreachableInstruction in posixSignalHandler
            try encoder.emitWord(0x00000000);
            return true;
        },
        .oob_trap => {
            const addr = @intFromPtr(&jit.triggerOobTrap);
            try encoder.emitMovz(17, @intCast(addr & 0xFFFF), 0, true);
            try encoder.emitMovk(17, @intCast((addr >> 16) & 0xFFFF), 1, true);
            try encoder.emitMovk(17, @intCast((addr >> 32) & 0xFFFF), 2, true);
            try encoder.emitMovk(17, @intCast((addr >> 48) & 0xFFFF), 3, true);
            try encoder.emitBr(17);
            return true;
        },
        .load_mem => {
            if (!instr.has_index) return false;
            const base_op: u32 = if (instr.op_size == 64) 0xF8606800 else 0xB8606800;
            try emitIndexedMem(encoder, base_op, instr.rd, instr.rn, instr.rm);
            return true;
        },
        .store_mem => {
            if (!instr.has_index) return false;
            const base_op: u32 = if (instr.op_size == 64) 0xF8206800 else 0xB8206800;
            try emitIndexedMem(encoder, base_op, instr.rd, instr.rn, instr.rm);
            return true;
        },
        .load_mem8_u => {
            try emitIndexedMem(encoder, 0x38606800, instr.rd, instr.rn, instr.rm);
            return true;
        },
        .load_mem8_s => {
            const base_op: u32 = if (instr.op_size == 64) 0x38A06800 else 0x38E06800;
            try emitIndexedMem(encoder, base_op, instr.rd, instr.rn, instr.rm);
            return true;
        },
        .load_mem16_u => {
            try emitIndexedMem(encoder, 0x78606800, instr.rd, instr.rn, instr.rm);
            return true;
        },
        .load_mem16_s => {
            const base_op: u32 = if (instr.op_size == 64) 0x78A06800 else 0x78E06800;
            try emitIndexedMem(encoder, base_op, instr.rd, instr.rn, instr.rm);
            return true;
        },
        .load_mem32_u => {
            try emitIndexedMem(encoder, 0xB8606800, instr.rd, instr.rn, instr.rm);
            return true;
        },
        .load_mem32_s => {
            try emitIndexedMem(encoder, 0xB8A06800, instr.rd, instr.rn, instr.rm);
            return true;
        },
        .store_mem8 => {
            try emitIndexedMem(encoder, 0x38206800, instr.rd, instr.rn, instr.rm);
            return true;
        },
        .store_mem16 => {
            try emitIndexedMem(encoder, 0x78206800, instr.rd, instr.rn, instr.rm);
            return true;
        },
        .store_mem32 => {
            try emitIndexedMem(encoder, 0xB8206800, instr.rd, instr.rn, instr.rm);
            return true;
        },
        .store_extra_arg => {
            try encoder.emitLoadSignedOffset(16, 29, instr.mem_offset, true);
            const off: i64 = @intCast(@offsetOf(jit.JitContext, "extra_call_args") + @as(usize, @intCast(instr.imm)) * 8);
            try encoder.emitStoreSignedOffset(@intCast(instr.rn & 31), 16, off, true);
            return true;
        },
        .call_direct => {
            const param_count = instr.imm;
            const gc_site = try arm64_gc_eh.emitCallSitePushArm64(encoder);
            // SUB SP, SP, #128
            try encoder.emitWord(0xD10203FF);
            var pair: u5 = 0;
            while (pair < 16) : (pair += 2) {
                try encoder.emitStpOffset(pair, pair + 1, 31, @intCast(pair));
            }
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            if (param_count > 2) {
                const max_p = @min(@as(usize, @intCast(param_count)), 6);
                var pi: usize = 2;
                while (pi < max_p) : (pi += 1) {
                    const off: i64 = @intCast(@offsetOf(jit.JitContext, "extra_call_args") + pi * 8);
                    try encoder.emitLoadSignedOffset(@intCast(1 + pi), 0, off, true);
                }
            }
            // Load arg0/arg1 after extra_call_args: emitLoadSignedOffset uses X16/X17
            // as scratch because JitContext.extra_call_args sits past the 16 KiB simd_pool.
            if (param_count >= 1) try emitLoadSavedOrReg(encoder, 1, instr.rn);
            if (param_count >= 2) try emitLoadSavedOrReg(encoder, 2, instr.rm);
            try encoder.call_patches.append(.{
                .patch_pos = encoder.code.items.len,
                .target_func_idx = instr.jump_target,
            });
            // Placeholder BL #0
            try encoder.emitWord(0x94000000);
            if (gc_site) |site_id| try arm64_gc_eh.emitCallSitePopArm64(encoder, site_id);
            try emitMovReg64(encoder, 16, 0);
            pair = 0;
            while (pair < 16) : (pair += 2) {
                try emitLdpOffset(encoder, pair, pair + 1, 31, @intCast(pair));
            }
            // ADD SP, SP, #128
            try encoder.emitWord(0x910203FF);
            if (instr.has_index) {
                try emitMovReg64(encoder, @intCast(instr.rd & 31), 16);
            }
            return true;
        },
        .call_indirect_ic => {
            const gc_site = try arm64_gc_eh.emitCallSitePushArm64(encoder);
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            if (instr.has_index) {
                try emitLoadSavedOrReg(encoder, 16, instr.rm);
                const arg0_off: u32 = @intCast(@offsetOf(jit.JitContext, "indirect_arg0"));
                try encoder.emitWord(0xF9000010 | ((arg0_off >> 3) << 10)); // STR X16, [X0, #indirect_arg0]
            }
            const type_and_ic: u64 = (@as(u64, @as(u32, @truncate(@as(u64, @bitCast(instr.imm))))) << 32) | instr.jump_target;
            try encoder.emitMovImm(1, @bitCast(type_and_ic), true);
            try emitLoadSavedOrReg(encoder, 2, instr.rn);
            try encoder.emitMovImm(3, 0, true);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jitCallIndirectSlowPathHelper));
            try emitMovReg64(encoder, 17, 0);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            if (instr.has_index) {
                try emitLoadSavedOrReg(encoder, 1, instr.rm);
                var si: usize = 1;
                while (si <= instr.scale) : (si += 1) {
                    const off: i64 = @intCast(@offsetOf(jit.JitContext, "extra_call_args") + si * 8);
                    try encoder.emitLoadSignedOffset(@intCast(1 + si), 0, off, true);
                }
            }
            try encoder.emitWord(0xD63F0220); // BLR X17
            if (gc_site) |site_id| try arm64_gc_eh.emitCallSitePopArm64(encoder, site_id);
            try emitRestoreX0To15(encoder, if (instr.op_size == 1) @as(u5, @intCast(instr.rd & 31)) else null);
            return true;
        },
        .simd_v128_const_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            const val: u128 = if (encoder.cfg) |c| c.simd_consts.items[@intCast(instr.imm)] else @intCast(@as(u64, @bitCast(instr.imm)));
            const low: u64 = @truncate(val);
            const high: u64 = @truncate(val >> 64);
            try encoder.emitMovImm(1, @bitCast(low), true);
            try encoder.emitMovImm(2, @bitCast(high), true);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_v128_const));
            try emitRestoreX0To15(encoder, @intCast(instr.rd & 31));
            return true;
        },
        .simd_v128_load_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try emitLoadSavedOrReg(encoder, 1, instr.rn);
            try encoder.emitMovImm(2, instr.imm, false);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_v128_load));
            try emitRestoreX0To15(encoder, @intCast(instr.rd & 31));
            return true;
        },
        .simd_i8x16_add_helper, .simd_i32x4_add_helper, .simd_v128_and_helper, .simd_v128_or_helper, .simd_v128_xor_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try emitLoadSavedOrReg(encoder, 1, instr.rn);
            try emitLoadSavedOrReg(encoder, 2, instr.rm);
            const fn_addr: usize = switch (instr.kind) {
                .simd_i8x16_add_helper => @intFromPtr(&jit.jit_i8x16_add),
                .simd_i32x4_add_helper => @intFromPtr(&jit.jit_i32x4_add),
                .simd_v128_and_helper => @intFromPtr(&jit.jit_v128_and),
                .simd_v128_or_helper => @intFromPtr(&jit.jit_v128_or),
                .simd_v128_xor_helper => @intFromPtr(&jit.jit_v128_xor),
                else => unreachable,
            };
            try emitCallFnPtr(encoder, fn_addr);
            try emitRestoreX0To15(encoder, @intCast(instr.rd & 31));
            return true;
        },
        .simd_i8x16_shuffle_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try emitLoadSavedOrReg(encoder, 1, instr.rn);
            try emitLoadSavedOrReg(encoder, 2, instr.rm);
            const val: u128 = if (encoder.cfg) |c| c.simd_consts.items[@intCast(instr.imm)] else @intCast(@as(u64, @bitCast(instr.imm)));
            const low: u64 = @truncate(val);
            const high: u64 = @truncate(val >> 64);
            try encoder.emitMovImm(3, @bitCast(low), true);
            try encoder.emitMovImm(4, @bitCast(high), true);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_i8x16_shuffle));
            try emitRestoreX0To15(encoder, @intCast(instr.rd & 31));
            return true;
        },
        .simd_i32x4_dot_i8x16_s_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try emitLoadSavedOrReg(encoder, 1, instr.rn);
            try emitLoadSavedOrReg(encoder, 2, instr.rm);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_relaxed_dot_i8x16_i7x16_s));
            try emitRestoreX0To15(encoder, @intCast(instr.rd & 31));
            return true;
        },
        .simd_i32x4_dot_i16x8_s_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try emitLoadSavedOrReg(encoder, 1, instr.rn);
            try emitLoadSavedOrReg(encoder, 2, instr.rm);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_dot_i16x8_s));
            try emitRestoreX0To15(encoder, @intCast(instr.rd & 31));
            return true;
        },
        .simd_i32x4_dot_i8x16_u_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try emitLoadSavedOrReg(encoder, 1, instr.rn);
            try emitLoadSavedOrReg(encoder, 2, instr.rm);
            try emitLoadSavedOrReg(encoder, 3, instr.op_size);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_relaxed_dot_i8x16_i7x16_add_s));
            try emitRestoreX0To15(encoder, @intCast(instr.rd & 31));
            return true;
        },
        .simd_v128_not_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try emitLoadSavedOrReg(encoder, 1, instr.rn);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_v128_not));
            try emitRestoreX0To15(encoder, @intCast(instr.rd & 31));
            return true;
        },
        else => return false,
    }
}

fn emitArm64BitsetMarkWord(encoder: anytype, base_reg: u5, page_reg: u5, words_off: i64, count_off: i64) !void {
    // Scratch: X11=word_addr, X12=offset/bit_mask, X13=old, X14=desired, X15=status.
    // Load words_off into X12 first so base_reg (which is X11 at all call sites) is not
    // clobbered before ADD X11, Xbase, X12.
    try encoder.emitMovImm(12, words_off, true);
    try encoder.emitWord(0x8B000000 | (@as(u32, 12) << 16) | (@as(u32, base_reg) << 5) | 11); // ADD X11, Xbase, X12
    try encoder.emitWord(0xD346FC00 | (@as(u32, page_reg) << 5) | 12); // LSR X12, Xpage, #6 (word_idx)
    try encoder.emitWord(0x8B0C0D6B); // ADD X11, X11, X12, LSL #3
    try encoder.emitWord(0x92401400 | (@as(u32, page_reg) << 5) | 13); // AND X13, Xpage, #63
    try encoder.emitWord(0xD280002C); // MOV X12, #1
    try encoder.emitWord(0x9ACD218C); // LSLV X12, X12, X13
    // CAS loop:
    const loop_off: i64 = @intCast(encoder.code.items.len);
    try encoder.emitWord(0xC85FFD6D); // LDAXR X13, [X11]
    try encoder.emitWord(0xEA0C01BF); // TST X13, X12
    const bne_skip_idx = encoder.code.items.len;
    try encoder.emitWord(0x54000001); // B.NE done
    try encoder.emitWord(0xAA0C01AE); // ORR X14, X13, X12
    try encoder.emitWord(0xC80FFD6E); // STLXR W15, X14, [X11]
    const loop_delta: i32 = @intCast((loop_off - @as(i64, @intCast(encoder.code.items.len))) >> 2);
    try encoder.emitWord(0x35000000 | ((@as(u32, @bitCast(loop_delta)) & 0x7FFFF) << 5) | 15); // CBNZ W15, loop
    const cbz_skip_idx = encoder.code.items.len;
    try encoder.emitWord(0xB5000000 | 13); // CBNZ X13, done (prev != 0)
    // Atomically increment dirty_word_count (u32).
    // When base_reg == 11, X11 now holds word_addr; reload the original base pointer saved at [SP, #56].
    if (base_reg == 11) {
        try encoder.emitWord(0xF9401FEB); // LDR X11, [SP, #56]
    }
    try encoder.emitMovImm(12, count_off, true);
    try encoder.emitWord(0x8B000000 | (@as(u32, 12) << 16) | (@as(u32, base_reg) << 5) | 11); // ADD X11, Xbase, X12
    const cnt_loop_off: i64 = @intCast(encoder.code.items.len);
    try encoder.emitWord(0x885FFD6D); // LDAXR W13, [X11]
    try encoder.emitWord(0x110005AE); // ADD W14, W13, #1
    try encoder.emitWord(0x880FFD6E); // STLXR W15, W14, [X11]
    const cnt_delta: i32 = @intCast((cnt_loop_off - @as(i64, @intCast(encoder.code.items.len))) >> 2);
    try encoder.emitWord(0x35000000 | ((@as(u32, @bitCast(cnt_delta)) & 0x7FFFF) << 5) | 15); // CBNZ W15, cnt_loop
    const done_off = encoder.code.items.len;
    const bne_d: i32 = @intCast((@as(i64, @intCast(done_off)) - @as(i64, @intCast(bne_skip_idx))) >> 2);
    std.mem.writeInt(u32, encoder.code.items[bne_skip_idx..][0..4], 0x54000001 | ((@as(u32, @bitCast(bne_d)) & 0x7FFFF) << 5), .little);
    const cbz_d: i32 = @intCast((@as(i64, @intCast(done_off)) - @as(i64, @intCast(cbz_skip_idx))) >> 2);
    std.mem.writeInt(u32, encoder.code.items[cbz_skip_idx..][0..4], 0xB5000000 | ((@as(u32, @bitCast(cbz_d)) & 0x7FFFF) << 5) | 13, .little);
}

fn emitArm64MarkDirtyPage(encoder: anytype, instr: MachInstr) !void {
    const DirtyPageBitset = @import("../vm/dirty_pages.zig").DirtyPageBitset;
    const store_words_off: i64 = @intCast(@offsetOf(vm.Store, "dirty_bitset") + @offsetOf(DirtyPageBitset, "words"));
    const store_cnt_off: i64 = @intCast(@offsetOf(vm.Store, "dirty_bitset") + @offsetOf(DirtyPageBitset, "dirty_word_count"));
    const mem_words_off: i64 = @intCast(@offsetOf(vm.MemoryInstance, "dirty_bitset") + @offsetOf(DirtyPageBitset, "words"));
    const mem_cnt_off: i64 = @intCast(@offsetOf(vm.MemoryInstance, "dirty_bitset") + @offsetOf(DirtyPageBitset, "dirty_word_count"));
    const mem_idx: u32 = @truncate(@as(u64, @bitCast(instr.imm)));
    const store_bytes: i64 = if (instr.op_size > 1) @intCast(instr.op_size) else 1;

    // Preserve X9..X15 cleanly on stack (64 bytes, 16-byte aligned)
    try encoder.emitWord(0xD10103FF); // SUB SP, SP, #64
    try encoder.emitStpOffset(9, 10, 31, 0);
    try encoder.emitStpOffset(11, 12, 31, 2);
    try encoder.emitStpOffset(13, 14, 31, 4);
    try encoder.emitWord(0xF9001BEF); // STR X15, [SP, #48]

    // X9 = start_page = addr >> 16; X10 = end_page = (addr + store_bytes - 1) >> 16
    const rn: u5 = @intCast(instr.rn & 31);
    try encoder.emitWord(0xD350FC00 | (@as(u32, rn) << 5) | 9); // LSR X9, Xrn, #16
    if (store_bytes > 1) {
        try encoder.emitMovImm(10, store_bytes - 1, true);
        try encoder.emitWord(0x8B0A0000 | (@as(u32, rn) << 5) | 10); // ADD X10, Xrn, X10
        try encoder.emitWord(0xD350FC00 | (@as(u32, 10) << 5) | 10); // LSR X10, X10, #16
    }

    // X9 < 65536
    try encoder.emitMovImm(11, 65536, true);
    try encoder.emitWord(0xEB0B013F); // CMP X9, X11
    const bhs_oob_idx = encoder.code.items.len;
    try encoder.emitWord(0x54000002); // B.HS done

    try encoder.emitLoadSignedOffset(11, 29, instr.mem_offset, true); // JitContext*
    try encoder.emitLoadSignedOffset(11, 11, @intCast(@offsetOf(jit.JitContext, "store")), true); // Store*
    const cbz_store_idx = encoder.code.items.len;
    try encoder.emitWord(0xB400000B); // CBZ X11, done
    // Save Store* in [SP, #56]
    try encoder.emitWord(0xF9001FEB); // STR X11, [SP, #56]

    try emitArm64BitsetMarkWord(encoder, 11, 9, store_words_off, store_cnt_off);
    if (store_bytes > 1) {
        try encoder.emitWord(0xEB09015F); // CMP X10, X9
        const beq_s_idx = encoder.code.items.len;
        try encoder.emitWord(0x54000000); // B.EQ skip_end_store
        try encoder.emitMovImm(11, 65536, true);
        try encoder.emitWord(0xEB0B015F); // CMP X10, X11
        const bhs_s_idx = encoder.code.items.len;
        try encoder.emitWord(0x54000002); // B.HS skip_end_store
        try encoder.emitWord(0xF9401FEB); // LDR X11, [SP, #56]
        try emitArm64BitsetMarkWord(encoder, 11, 10, store_words_off, store_cnt_off);
        const s_done = encoder.code.items.len;
        const eq_d: i32 = @intCast((@as(i64, @intCast(s_done)) - @as(i64, @intCast(beq_s_idx))) >> 2);
        std.mem.writeInt(u32, encoder.code.items[beq_s_idx..][0..4], 0x54000000 | ((@as(u32, @bitCast(eq_d)) & 0x7FFFF) << 5), .little);
        const hs_d: i32 = @intCast((@as(i64, @intCast(s_done)) - @as(i64, @intCast(bhs_s_idx))) >> 2);
        std.mem.writeInt(u32, encoder.code.items[bhs_s_idx..][0..4], 0x54000002 | ((@as(u32, @bitCast(hs_d)) & 0x7FFFF) << 5), .little);
    }

    // Resolve Store.active_instance -> mem_addrs[mem_idx] -> Store.mems.items[mem_addr]
    try encoder.emitWord(0xF9401FEB); // LDR X11, [SP, #56] (Store*)
    try encoder.emitLoadSignedOffset(12, 11, @intCast(@offsetOf(vm.Store, "active_instance")), true);
    const cbz_inst_idx = encoder.code.items.len;
    try encoder.emitWord(0xB400000C); // CBZ X12, done
    const mem_addrs_ptr_off: i64 = @intCast(@offsetOf(vm.Instance, "mem_addrs"));
    const mem_addrs_len_off: i64 = @intCast(@offsetOf(vm.Instance, "mem_addrs") + @sizeOf(usize));
    try encoder.emitLoadSignedOffset(13, 12, mem_addrs_len_off, true);
    try encoder.emitMovImm(14, mem_idx, true);
    try encoder.emitWord(0xEB0D01DF); // CMP X14, X13
    const bhs_ma_idx = encoder.code.items.len;
    try encoder.emitWord(0x54000002); // B.HS done
    try encoder.emitLoadSignedOffset(12, 12, mem_addrs_ptr_off, true);
    try encoder.emitWord(0xB86E798C); // LDR W12, [X12, X14, LSL #2]
    const mems_ptr_off: i64 = @intCast(@offsetOf(vm.Store, "mems") + @offsetOf(@FieldType(vm.Store, "mems"), "items"));
    const mems_len_off: i64 = @intCast(@offsetOf(vm.Store, "mems") + @offsetOf(@FieldType(vm.Store, "mems"), "items") + @sizeOf(usize));
    try encoder.emitLoadSignedOffset(13, 11, mems_len_off, true);
    try encoder.emitWord(0xEB0D019F); // CMP X12, X13
    const bhs_ms_idx = encoder.code.items.len;
    try encoder.emitWord(0x54000002); // B.HS done
    try encoder.emitLoadSignedOffset(11, 11, mems_ptr_off, true);
    try encoder.emitMovImm(13, @intCast(@sizeOf(vm.MemoryInstance)), true);
    try encoder.emitWord(0x9B0D7D8C); // MUL X12, X12, X13
    try encoder.emitWord(0x8B0C016B); // ADD X11, X11, X12 (MemoryInstance*)
    try encoder.emitWord(0xF9001FEB); // STR X11, [SP, #56]

    try emitArm64BitsetMarkWord(encoder, 11, 9, mem_words_off, mem_cnt_off);
    if (store_bytes > 1) {
        try encoder.emitWord(0xEB09015F); // CMP X10, X9
        const beq_m_idx = encoder.code.items.len;
        try encoder.emitWord(0x54000000);
        try encoder.emitMovImm(11, 65536, true);
        try encoder.emitWord(0xEB0B015F);
        const bhs_m_idx = encoder.code.items.len;
        try encoder.emitWord(0x54000002);
        try encoder.emitWord(0xF9401FEB); // LDR X11, [SP, #56]
        try emitArm64BitsetMarkWord(encoder, 11, 10, mem_words_off, mem_cnt_off);
        const m_done = encoder.code.items.len;
        const eq_md: i32 = @intCast((@as(i64, @intCast(m_done)) - @as(i64, @intCast(beq_m_idx))) >> 2);
        std.mem.writeInt(u32, encoder.code.items[beq_m_idx..][0..4], 0x54000000 | ((@as(u32, @bitCast(eq_md)) & 0x7FFFF) << 5), .little);
        const hs_md: i32 = @intCast((@as(i64, @intCast(m_done)) - @as(i64, @intCast(bhs_m_idx))) >> 2);
        std.mem.writeInt(u32, encoder.code.items[bhs_m_idx..][0..4], 0x54000002 | ((@as(u32, @bitCast(hs_md)) & 0x7FFFF) << 5), .little);
    }

    const done_off = encoder.code.items.len;
    inline for (.{
        .{ bhs_oob_idx, 0x54000002 },
        .{ cbz_store_idx, 0xB400000B },
        .{ cbz_inst_idx, 0xB400000C },
        .{ bhs_ma_idx, 0x54000002 },
        .{ bhs_ms_idx, 0x54000002 },
    }) |pair| {
        const idx = pair[0];
        const base_w: u32 = pair[1];
        const d: i32 = @intCast((@as(i64, @intCast(done_off)) - @as(i64, @intCast(idx))) >> 2);
        std.mem.writeInt(u32, encoder.code.items[idx..][0..4], base_w | ((@as(u32, @bitCast(d)) & 0x7FFFF) << 5), .little);
    }

    try encoder.emitWord(0xF9401BEF); // LDR X15, [SP, #48]
    try emitLdpOffset(encoder, 13, 14, 31, 4);
    try emitLdpOffset(encoder, 11, 12, 31, 2);
    try emitLdpOffset(encoder, 9, 10, 31, 0);
    try encoder.emitWord(0x910103FF); // ADD SP, SP, #64
}

/// Emits the coverage entry increment for one basic block: an
/// atomic +1 on the block's heap counter through an LDXR/STXR
/// loop, so the sequence runs on every ARMv8.0 part (the LDADDAL
/// form would also work here, but it needs FEAT_LSE; the guest
/// atomic path already relies on LSE where it is used, and the
/// coverage sequence does not widen that requirement). X16 holds
/// the counter address, X17 the value, W15 the STXR status; all
/// three are encoder scratch (the allocator pool is X0-X7,
/// X9-X12 and X19-X28) and the guest's flags are untouched.
/// Eight words, always: four to materialize the address, four
/// for the retry loop.
pub fn emitCoverageBlockEntry(encoder: anytype, bb_idx: u32) !void {
    const gen = encoder.coverage_generator orelse return;
    const counter = gen.counterFor(encoder.func_idx, bb_idx) orelse return;
    const addr: u64 = @intFromPtr(&counter.hits);
    try encoder.emitMovz(16, @truncate(addr), 0, true);
    try encoder.emitMovk(16, @truncate(addr >> 16), 1, true);
    try encoder.emitMovk(16, @truncate(addr >> 32), 2, true);
    try encoder.emitMovk(16, @truncate(addr >> 48), 3, true);
    const loop_pos = encoder.code.items.len;
    // LDXR X17, [X16]
    try encoder.emitWord(0xC85F7C00 | (16 << 5) | 17);
    // ADD X17, X17, #1
    try encoder.emitWord(0x91000000 | (1 << 10) | (17 << 5) | 17);
    // STXR W15, X17, [X16]
    try encoder.emitWord(0xC8007C00 | (15 << 16) | (16 << 5) | 17);
    // CBNZ W15, loop_pos (three words back)
    const offset_words: i32 = @intCast(@divExact(@as(i64, @intCast(loop_pos)) - @as(i64, @intCast(encoder.code.items.len)), 4));
    const imm19: u32 = @as(u32, @bitCast(offset_words)) & 0x7FFFF;
    try encoder.emitWord(0x35000000 | (imm19 << 5) | 15);
}

/// Emit a scalar floating-point copysign: the result carries the
/// magnitude bits of rn and the sign bit of rm. The baseline selector
/// holds scalar float operands as raw bits in general-purpose
/// registers, so the composition runs in that domain: the sign of rm
/// is isolated in the encoder scratch register x17 with a shift
/// pair, rn is masked down to its magnitude bits with a logical
/// immediate, and the two parts merge with an OR. rm is consumed
/// before rd is written and rn is read by the masking instruction,
/// so rd may alias rn or rm. The composition matches the one the
/// interpreter applies for f32.copysign and f64.copysign.
pub fn emitCopysignArm64(encoder: anytype, instr: anytype) !void {
    const rd: u32 = @as(u32, @as(u5, @intCast(instr.rd & 31)));
    const rn: u32 = @as(u32, @as(u5, @intCast(instr.rn & 31)));
    const rm: u32 = @as(u32, @as(u5, @intCast(instr.rm & 31)));
    if (instr.op_size == 64) {
        // MOV X17, X(rm)
        try encoder.emitWord(0xAA0003E0 | (rm << 16) | 17);
        // LSR X17, X17, #63 / LSL X17, X17, #63
        try encoder.emitWord(0xD3400000 | (63 << 16) | (63 << 10) | (17 << 5) | 17);
        try encoder.emitWord(0xD3400000 | (1 << 16) | (17 << 5) | 17);
        // AND X(rd), X(rn), #0x7fffffffffffffff
        try encoder.emitWord(0x92400000 | (62 << 10) | (rn << 5) | rd);
        // ORR X(rd), X(rd), X17
        try encoder.emitWord(0xAA000000 | (17 << 16) | (rd << 5) | rd);
    } else {
        // MOV W17, W(rm)
        try encoder.emitWord(0x2A0003E0 | (rm << 16) | 17);
        // LSR W17, W17, #31 / LSL W17, W17, #31
        try encoder.emitWord(0x53000000 | (31 << 16) | (31 << 10) | (17 << 5) | 17);
        try encoder.emitWord(0x53000000 | (1 << 16) | (17 << 5) | 17);
        // AND W(rd), W(rn), #0x7fffffff
        try encoder.emitWord(0x12000000 | (30 << 10) | (rn << 5) | rd);
        // ORR W(rd), W(rd), W17
        try encoder.emitWord(0x2A000000 | (17 << 16) | (rd << 5) | rd);
    }
}
