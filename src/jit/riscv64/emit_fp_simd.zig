const std = @import("std");
const jit = @import("../../jit_impl.zig");
const enc_mod = @import("encoder.zig");
const emit_rvv = @import("emit_rvv.zig");
const emit_gc_eh = @import("emit_gc_eh.zig");
const ConvKind = @import("../arm64_conv_helpers.zig").ConvKind;

const MachInstr = jit.MachInstr;
const RiscV64Encoder = enc_mod.RiscV64Encoder;
const RV_RA = enc_mod.RV_RA;
const RV_SP = enc_mod.RV_SP;
const RV_T0 = enc_mod.RV_T0;
const RV_T1 = enc_mod.RV_T1;
const RV_T2 = enc_mod.RV_T2;
const RV_FP = enc_mod.RV_FP;
const RV_A0 = enc_mod.RV_A0;
const RV_A1 = enc_mod.RV_A1;
const RV_A2 = enc_mod.RV_A2;
const RV_A3 = enc_mod.RV_A3;
const RV_A4 = enc_mod.RV_A4;
const RV_T5 = enc_mod.RV_T5;
const RV_FT8 = enc_mod.RV_FT8;
const RV_FT9 = enc_mod.RV_FT9;

const caller_save_regs = [_]u5{ 5, 6, 7, 10, 11, 12, 13, 14, 15, 16, 17, 28, 29, 30 };
const caller_save_fregs = [_]u5{ 0, 1, 2, 3, 4, 5, 6, 7, 10, 11, 12, 13, 14, 15, 16, 17, 28, 29, 30, 31 };

pub fn isFpReg(r: u8) bool {
    return r >= 32 and r < 64;
}

pub fn reg5(r: u8) u5 {
    return @intCast(r & 31);
}

pub fn fp5(r: u8) u5 {
    return @intCast((r - 32) & 31);
}

fn emitJumpFn(e: *RiscV64Encoder, addr: usize) !void {
    try e.emitLoadImm(RV_T0, @bitCast(@as(u64, addr)));
    try e.emitJalr(0, RV_T0, 0);
}

pub fn emitCallFn(e: *RiscV64Encoder, addr: usize) !void {
    try e.emitLoadImm(RV_T0, @bitCast(@as(u64, addr)));
    try e.emitJalr(RV_RA, RV_T0, 0);
}

pub fn emitFmvToFp(e: *RiscV64Encoder, fp_reg: u5, gp_reg: u5, is64: bool) !void {
    try e.emitR(0x53, fp_reg, 0, gp_reg, 0, if (is64) 0x79 else 0x78);
}

pub fn emitFmvFromFp(e: *RiscV64Encoder, gp_reg: u5, fp_reg: u5, is64: bool) !void {
    try e.emitR(0x53, gp_reg, 0, fp_reg, 0, if (is64) 0x71 else 0x70);
    if (!is64) {
        try e.emitSlli(gp_reg, gp_reg, 32);
        try e.emitSrli(gp_reg, gp_reg, 32);
    }
}

fn loadFpOperand(e: *RiscV64Encoder, scratch_freg: u5, raw_reg: u8, is64: bool) !u5 {
    if (isFpReg(raw_reg)) return fp5(raw_reg);
    try emitFmvToFp(e, scratch_freg, reg5(raw_reg), is64);
    return scratch_freg;
}

pub fn emitSaveCallerRegs(e: *RiscV64Encoder) !void {
    try e.emitAddi(RV_SP, RV_SP, @bitCast(@as(i12, -272)));
    for (caller_save_regs, 0..) |r, i| {
        try e.emitStoreSignedOffset(r, RV_SP, @intCast(i * 8), enc_mod.RV_T6, 3);
    }
    for (caller_save_fregs, 0..) |fr, i| {
        try e.emitFpStoreSigned(fr, RV_SP, @intCast(112 + i * 8), enc_mod.RV_T6, 3);
    }
}

pub fn emitRestoreCallerRegs(e: *RiscV64Encoder, dst_raw_opt: ?u8) !void {
    try e.emitAddi(enc_mod.RV_T6, RV_A0, 0);
    for (caller_save_regs, 0..) |r, i| {
        try e.emitLoadSignedOffset(r, RV_SP, @intCast(i * 8), RV_T0, 3);
    }
    for (caller_save_fregs, 0..) |fr, i| {
        try e.emitFpLoadSigned(fr, RV_SP, @intCast(112 + i * 8), RV_T0, 3);
    }
    try e.emitAddi(RV_SP, RV_SP, 272);
    if (dst_raw_opt) |dst_raw| {
        if (isFpReg(dst_raw)) {
            try emitFmvToFp(e, fp5(dst_raw), enc_mod.RV_T6, true);
        } else {
            try e.emitAddi(reg5(dst_raw), enc_mod.RV_T6, 0);
        }
    }
}

fn savedStackSlotOffset(reg: u5) ?i64 {
    for (caller_save_regs, 0..) |r, i| {
        if (r == reg) return @intCast(i * 8);
    }
    return null;
}

pub fn loadSavedRegOrDirect(e: *RiscV64Encoder, target_reg: u5, src_reg: u5) !void {
    if (savedStackSlotOffset(src_reg)) |off| {
        try e.emitLoadSignedOffset(target_reg, RV_SP, off, RV_T0, 3);
    } else {
        try e.emitAddi(target_reg, src_reg, 0);
    }
}

fn encodeConvOp(e: *RiscV64Encoder, instr: MachInstr) !void {
    const kind: ConvKind = @fromBackingInt(@intCast(@as(u8, @intCast(instr.imm & 0xFF))));
    const rd_fp = isFpReg(instr.rd);
    const rd_raw = if (rd_fp) fp5(instr.rd) else reg5(instr.rd);

    switch (kind) {
        .wrap_i64 => {
            if (isFpReg(instr.rn) and rd_fp) {
                if (rd_raw != fp5(instr.rn)) try e.emitR(0x53, rd_raw, 0, fp5(instr.rn), fp5(instr.rn), 0x10);
            } else if (isFpReg(instr.rn)) {
                try emitFmvFromFp(e, rd_raw, fp5(instr.rn), false);
            } else if (rd_fp) {
                try emitFmvToFp(e, rd_raw, reg5(instr.rn), false);
            } else {
                try e.emitSlli(rd_raw, reg5(instr.rn), 32);
                try e.emitSrli(rd_raw, rd_raw, 32);
            }
        },
        .f32_from_i32_s, .f32_from_i32_u, .f64_from_i32_s, .f64_from_i32_u, .f32_from_i64_s, .f32_from_i64_u, .f64_from_i64_s, .f64_from_i64_u => {
            const dst_f64 = switch (kind) {
                .f64_from_i32_s, .f64_from_i32_u, .f64_from_i64_s, .f64_from_i64_u => true,
                else => false,
            };
            const rs2_src: u5 = switch (kind) {
                .f32_from_i32_s, .f64_from_i32_s => 0,
                .f32_from_i32_u, .f64_from_i32_u => 1,
                .f32_from_i64_s, .f64_from_i64_s => 2,
                .f32_from_i64_u, .f64_from_i64_u => 3,
                else => unreachable,
            };
            const fd = if (rd_fp) rd_raw else RV_FT8;
            try e.emitR(0x53, fd, 0, reg5(instr.rn), rs2_src, if (dst_f64) 0x69 else 0x68);
            if (!rd_fp) try emitFmvFromFp(e, rd_raw, fd, dst_f64);
        },
        .f64_promote_f32 => {
            const fs = try loadFpOperand(e, RV_FT8, instr.rn, false);
            const fd = if (rd_fp) rd_raw else RV_FT8;
            try e.emitR(0x53, fd, 0, fs, 0, 0x21);
            if (!rd_fp) try emitFmvFromFp(e, rd_raw, fd, true);
        },
        .f32_demote_f64 => {
            const fs = try loadFpOperand(e, RV_FT8, instr.rn, true);
            const fd = if (rd_fp) rd_raw else RV_FT8;
            try e.emitR(0x53, fd, 0, fs, 1, 0x20);
            if (!rd_fp) try emitFmvFromFp(e, rd_raw, fd, false);
        },
        .i32_trunc_f32_s, .i32_trunc_f32_u, .i32_trunc_f64_s, .i32_trunc_f64_u, .i64_trunc_f32_s, .i64_trunc_f32_u, .i64_trunc_f64_s, .i64_trunc_f64_u => {
            const src_f64 = switch (kind) {
                .i32_trunc_f64_s, .i32_trunc_f64_u, .i64_trunc_f64_s, .i64_trunc_f64_u => true,
                else => false,
            };
            const rs2_dst: u5 = switch (kind) {
                .i32_trunc_f32_s, .i32_trunc_f64_s => 0,
                .i32_trunc_f32_u, .i32_trunc_f64_u => 1,
                .i64_trunc_f32_s, .i64_trunc_f64_s => 2,
                .i64_trunc_f32_u, .i64_trunc_f64_u => 3,
                else => unreachable,
            };
            const dst_64 = rs2_dst >= 2;
            const fs = try loadFpOperand(e, RV_FT8, instr.rn, src_f64);
            try e.emitWord(0x00101073); // csrrw zero, fflags, zero
            try e.emitR(0x53, rd_raw, 1, fs, rs2_dst, if (src_f64) 0x61 else 0x60);
            try e.emitWord(0x001022F3); // csrrs t0, fflags, zero
            try e.emitI(0x13, RV_T0, 7, RV_T0, 0x10);
            const beq_pos = e.code.items.len;
            try e.emitB(0x63, 0, RV_T0, 0, 0);
            try emitJumpFn(e, @intFromPtr(&jit.triggerIntOverflowTrap));
            const skip = e.code.items.len - beq_pos;
            std.mem.writeInt(u32, e.code.items[beq_pos..][0..4], RiscV64Encoder.encodeB(0x63, 0, RV_T0, 0, @intCast(skip)), .little);
            if (!dst_64 and (rs2_dst == 1)) {
                try e.emitSlli(rd_raw, rd_raw, 32);
                try e.emitSrli(rd_raw, rd_raw, 32);
            }
        },
    }
}

pub fn encodeRiscV64FpSimdControl(e: *RiscV64Encoder, instr: MachInstr) !bool {
    if (try emit_rvv.encodeRiscV64RvvSimd(e, instr)) return true;

    const rd = reg5(instr.rd);
    const rn = reg5(instr.rn);
    const rm = reg5(instr.rm);
    const is64 = instr.op_size == 64;

    switch (instr.kind) {
        .conv_op => {
            try encodeConvOp(e, instr);
            return true;
        },
        .f32_add_gp, .f32_sub_gp, .f32_mul_gp, .f32_div_gp, .f64_add_gp, .f64_sub_gp, .f64_mul_gp, .f64_div_gp => {
            const fp64 = switch (instr.kind) {
                .f64_add_gp, .f64_sub_gp, .f64_mul_gp, .f64_div_gp => true,
                else => false,
            };
            const fmt: u7 = if (fp64) 1 else 0;
            const op: u7 = switch (instr.kind) {
                .f32_add_gp, .f64_add_gp => 0x00 | fmt,
                .f32_sub_gp, .f64_sub_gp => 0x04 | fmt,
                .f32_mul_gp, .f64_mul_gp => 0x08 | fmt,
                .f32_div_gp, .f64_div_gp => 0x0C | fmt,
                else => unreachable,
            };
            const fa = try loadFpOperand(e, RV_FT8, instr.rn, fp64);
            const fb = try loadFpOperand(e, RV_FT9, instr.rm, fp64);
            const fd = if (isFpReg(instr.rd)) fp5(instr.rd) else RV_FT8;
            try e.emitR(0x53, fd, 0, fa, fb, op);
            if (!isFpReg(instr.rd)) try emitFmvFromFp(e, rd, fd, fp64);
            return true;
        },
        .f_abs_gp, .f_neg_gp, .f_sqrt_gp => {
            const fmt: u7 = if (is64) 1 else 0;
            const fs = try loadFpOperand(e, RV_FT8, instr.rn, is64);
            const fd = if (isFpReg(instr.rd)) fp5(instr.rd) else RV_FT8;
            switch (instr.kind) {
                .f_abs_gp => try e.emitR(0x53, fd, 2, fs, fs, 0x10 | fmt),
                .f_neg_gp => try e.emitR(0x53, fd, 1, fs, fs, 0x10 | fmt),
                .f_sqrt_gp => try e.emitR(0x53, fd, 0, fs, 0, 0x2C | fmt),
                else => unreachable,
            }
            if (!isFpReg(instr.rd)) try emitFmvFromFp(e, rd, fd, is64);
            return true;
        },
        .fcmp_gp => {
            const fmt: u7 = if (is64) 1 else 0;
            const fa = try loadFpOperand(e, RV_FT8, instr.rn, is64);
            const fb = try loadFpOperand(e, RV_FT9, instr.rm, is64);
            switch (instr.imm) {
                0 => try e.emitR(0x53, rd, 2, fa, fb, 0x50 | fmt),
                1 => {
                    try e.emitR(0x53, rd, 2, fa, fb, 0x50 | fmt);
                    try e.emitI(0x13, rd, 4, rd, 1);
                },
                4 => try e.emitR(0x53, rd, 1, fa, fb, 0x50 | fmt),
                9 => try e.emitR(0x53, rd, 0, fa, fb, 0x50 | fmt),
                12 => try e.emitR(0x53, rd, 1, fb, fa, 0x50 | fmt),
                10 => try e.emitR(0x53, rd, 0, fb, fa, 0x50 | fmt),
                else => try e.emitR(0x53, rd, 2, fa, fb, 0x50 | fmt),
            }
            return true;
        },
        .atomic_load_mem, .atomic_load_mem8_u, .atomic_load_mem16_u, .atomic_load_mem32_u => {
            try e.emitAdd(RV_T0, rn, rm);
            const funct3: u3 = switch (instr.kind) {
                .atomic_load_mem8_u => 4,
                .atomic_load_mem16_u => 5,
                .atomic_load_mem32_u => 6,
                .atomic_load_mem => if (is64) 3 else 6,
                else => unreachable,
            };
            try e.emitLoadSignedOffset(rd, RV_T0, 0, RV_T1, funct3);
            try e.emitFenceRwRw();
            return true;
        },
        .atomic_store_mem, .atomic_store_mem8, .atomic_store_mem16, .atomic_store_mem32 => {
            try e.emitFenceRwRw();
            try e.emitAdd(RV_T0, rn, rm);
            const funct3: u3 = switch (instr.kind) {
                .atomic_store_mem8 => 0,
                .atomic_store_mem16 => 1,
                .atomic_store_mem32 => 2,
                .atomic_store_mem => if (is64) 3 else 2,
                else => unreachable,
            };
            try e.emitStoreSignedOffset(rd, RV_T0, 0, RV_T1, funct3);
            try e.emitFenceRwRw();
            return true;
        },
        .atomic_rmw_add_mem => {
            try e.emitAdd(RV_T0, rn, RV_T1);
            try e.emitR(0x2F, rd, if (is64) 3 else 2, RV_T0, rm, 0x03);
            return true;
        },
        .atomic_rmw32_add_u_mem => {
            try e.emitAdd(RV_T0, rn, RV_T1);
            try e.emitR(0x2F, rd, 2, RV_T0, rm, 0x03);
            try e.emitSlli(rd, rd, 32);
            try e.emitSrli(rd, rd, 32);
            return true;
        },
        .atomic_rmw8_add_u_mem, .atomic_rmw16_add_u_mem => {
            const is_byte = instr.kind == .atomic_rmw8_add_u_mem;
            try e.emitAdd(RV_T0, rn, RV_T1);
            try e.emitI(0x13, RV_T1, 7, RV_T0, 3); // andi t1, t0, 3
            try e.emitSlli(RV_T1, RV_T1, 3); // slli t1, t1, 3 -> bit shift
            try e.emitI(0x13, RV_T0, 7, RV_T0, @bitCast(@as(i12, -4))); // andi t0, t0, -4
            const loop_offset = e.code.items.len;
            try e.emitR(0x2F, RV_T5, 2, RV_T0, 0, 0x0B); // lr.w.aqrl t5, (t0)
            try e.emitR(0x33, enc_mod.RV_T6, 5, RV_T5, RV_T1, 0x00); // srl t6, t5, t1
            if (is_byte) {
                try e.emitI(0x13, enc_mod.RV_T6, 7, enc_mod.RV_T6, 0xFF);
            } else {
                try e.emitSlli(enc_mod.RV_T6, enc_mod.RV_T6, 48);
                try e.emitSrli(enc_mod.RV_T6, enc_mod.RV_T6, 48);
            }
            try e.emitR(0x33, enc_mod.RV_T6, 1, enc_mod.RV_T6, RV_T1, 0x00); // sll t6, t6, t1
            try e.emitSub(RV_T5, RV_T5, enc_mod.RV_T6);
            try e.emitR(0x33, enc_mod.RV_T6, 5, enc_mod.RV_T6, RV_T1, 0x00); // srl t6, t6, t1
            try e.emitAdd(enc_mod.RV_T6, enc_mod.RV_T6, rm);
            if (is_byte) {
                try e.emitI(0x13, enc_mod.RV_T6, 7, enc_mod.RV_T6, 0xFF);
            } else {
                try e.emitSlli(enc_mod.RV_T6, enc_mod.RV_T6, 48);
                try e.emitSrli(enc_mod.RV_T6, enc_mod.RV_T6, 48);
            }
            try e.emitR(0x33, enc_mod.RV_T6, 1, enc_mod.RV_T6, RV_T1, 0x00); // sll t6, t6, t1
            try e.emitR(0x33, enc_mod.RV_T6, 6, RV_T5, enc_mod.RV_T6, 0x00); // or t6, t5, t6
            try e.emitR(0x2F, RV_T5, 2, RV_T0, enc_mod.RV_T6, 0x0F); // sc.w.aqrl t5, t6, (t0)
            const rel: i13 = @intCast(@as(isize, @intCast(loop_offset)) - @as(isize, @intCast(e.code.items.len)));
            try e.emitB(0x63, 1, RV_T5, 0, rel); // bne t5, x0, loop_offset
            try e.emitR(0x33, enc_mod.RV_T6, 5, enc_mod.RV_T6, RV_T1, 0x00); // srl t6, t6, t1
            try e.emitSub(enc_mod.RV_T6, enc_mod.RV_T6, rm);
            if (is_byte) {
                try e.emitI(0x13, rd, 7, enc_mod.RV_T6, 0xFF);
            } else {
                try e.emitSlli(enc_mod.RV_T6, enc_mod.RV_T6, 48);
                try e.emitSrli(rd, enc_mod.RV_T6, 48);
            }
            return true;
        },
        .ud2 => {
            try e.emitWord(0x00000000);
            return true;
        },
        .oob_trap => {
            try emitJumpFn(e, @intFromPtr(&jit.triggerOobTrap));
            return true;
        },
        .div_zero_trap => {
            try emitJumpFn(e, @intFromPtr(&jit.triggerDivZeroTrap));
            return true;
        },
        .int_overflow_trap => {
            try emitJumpFn(e, @intFromPtr(&jit.triggerIntOverflowTrap));
            return true;
        },
        .call_direct => {
            const param_count = instr.imm;
            const gc_site = try emit_gc_eh.emitCallSitePushRiscV(e);
            try emitSaveCallerRegs(e);
            if (param_count >= 1) {
                if (isFpReg(instr.rn)) try emitFmvFromFp(e, RV_A1, fp5(instr.rn), true) else try loadSavedRegOrDirect(e, RV_A1, rn);
            }
            if (param_count >= 2) {
                if (isFpReg(instr.rm)) try emitFmvFromFp(e, RV_A2, fp5(instr.rm), true) else try loadSavedRegOrDirect(e, RV_A2, rm);
            }
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            if (param_count > 2) {
                const max_p = @min(@as(usize, @intCast(param_count)), 6);
                var pi: usize = 2;
                while (pi < max_p) : (pi += 1) {
                    const off: i64 = @intCast(@offsetOf(jit.JitContext, "extra_call_args") + pi * 8);
                    try e.emitLoadSignedOffset(@intCast(11 + pi), RV_A0, off, RV_T0, 3);
                }
            }
            try e.call_patches.append(.{
                .patch_pos = e.code.items.len,
                .target_func_idx = instr.jump_target,
            });
            try e.emitWord(0x000000EF);
            if (gc_site) |site_id| try emit_gc_eh.emitCallSitePopRiscV(e, site_id);
            try emitRestoreCallerRegs(e, if (instr.has_index) instr.rd else null);
            if (instr.op_size != 0) {
                try e.emitLoadSignedOffset(RV_T1, RV_FP, instr.mem_offset, RV_T0, 3);
                try e.emitLoadSignedOffset(RV_T0, RV_T1, @intCast(@offsetOf(jit.JitContext, "exception_pending")), RV_T2, 3);
                try e.emitCondJumpInverted(0, RV_T0, 0, 0xFFFFFFFE);
            }
            return true;
        },
        .call_indirect_ic => {
            const gc_site = try emit_gc_eh.emitCallSitePushRiscV(e);
            try emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try loadSavedRegOrDirect(e, RV_T5, rn);
            try e.emitSlli(RV_T5, RV_T5, 32);
            try e.emitSrli(RV_T5, RV_T5, 32);
            try emit_gc_eh.emitRiscV64PicResolveAndPrepareArgs(e, instr, false);
            try e.emitJalr(RV_RA, RV_T1, 0);
            if (gc_site) |site_id| try emit_gc_eh.emitCallSitePopRiscV(e, site_id);
            try emitRestoreCallerRegs(e, if ((instr.op_size & 1) == 1) instr.rd else null);
            if ((instr.op_size & 0x80) != 0) {
                try e.emitLoadSignedOffset(RV_T1, RV_FP, instr.mem_offset, RV_T0, 3);
                try e.emitLoadSignedOffset(RV_T0, RV_T1, @intCast(@offsetOf(jit.JitContext, "exception_pending")), RV_T2, 3);
                try e.emitCondJumpInverted(0, RV_T0, 0, 0xFFFFFFFE);
            }
            return true;
        },
        .simd_v128_const_helper => {
            try emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            const val: u128 = if (e.cfg) |c| c.simd_consts.items[@intCast(instr.imm)] else @intCast(@as(u64, @bitCast(instr.imm)));
            const low: u64 = @truncate(val);
            const high: u64 = @truncate(val >> 64);
            try e.emitLoadImm(RV_A1, @bitCast(low));
            try e.emitLoadImm(RV_A2, @bitCast(high));
            try emitCallFn(e, @intFromPtr(&jit.jit_v128_const));
            try emitRestoreCallerRegs(e, rd);
            return true;
        },
        .simd_v128_load_helper => {
            try emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try loadSavedRegOrDirect(e, RV_A1, rn);
            try e.emitLoadImm(RV_A2, instr.imm);
            try e.emitLoadImm(RV_A3, instr.op_size);
            try emitCallFn(e, @intFromPtr(&jit.jit_v128_load));
            try emitRestoreCallerRegs(e, rd);
            return true;
        },
        .simd_i8x16_add_helper, .simd_v128_and_helper, .simd_v128_or_helper, .simd_v128_xor_helper => {
            try emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try loadSavedRegOrDirect(e, RV_A1, rn);
            try loadSavedRegOrDirect(e, RV_A2, rm);
            const fn_addr: usize = switch (instr.kind) {
                .simd_i8x16_add_helper => @intFromPtr(&jit.jit_i8x16_add),
                .simd_v128_and_helper => @intFromPtr(&jit.jit_v128_and),
                .simd_v128_or_helper => @intFromPtr(&jit.jit_v128_or),
                .simd_v128_xor_helper => @intFromPtr(&jit.jit_v128_xor),
                else => unreachable,
            };
            try emitCallFn(e, fn_addr);
            try emitRestoreCallerRegs(e, rd);
            return true;
        },
        .simd_i8x16_shuffle_helper => {
            try emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try loadSavedRegOrDirect(e, RV_A1, rn);
            try loadSavedRegOrDirect(e, RV_A2, rm);
            const val: u128 = if (e.cfg) |c| c.simd_consts.items[@intCast(instr.imm)] else @intCast(@as(u64, @bitCast(instr.imm)));
            const low: u64 = @truncate(val);
            const high: u64 = @truncate(val >> 64);
            try e.emitLoadImm(RV_A3, @bitCast(low));
            try e.emitLoadImm(RV_A4, @bitCast(high));
            try emitCallFn(e, @intFromPtr(&jit.jit_i8x16_shuffle));
            try emitRestoreCallerRegs(e, rd);
            return true;
        },
        .simd_v128_not_helper => {
            try emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try loadSavedRegOrDirect(e, RV_A1, rn);
            try emitCallFn(e, @intFromPtr(&jit.jit_v128_not));
            try emitRestoreCallerRegs(e, rd);
            return true;
        },
        .deopt_trap => {
            // Snapshot both GPRs (0..248) and FPRs (256..504) for OSR state recovery.
            try e.emitAddi(RV_SP, RV_SP, @bitCast(@as(i12, -512)));
            try e.emitStoreSignedOffset(0, RV_SP, 0, RV_T0, 3);
            var r_idx: usize = 1;
            while (r_idx < 32) : (r_idx += 1) {
                try e.emitStoreSignedOffset(@intCast(r_idx), RV_SP, @intCast(r_idx * 8), RV_T0, 3);
            }
            var f_idx: usize = 0;
            while (f_idx < 32) : (f_idx += 1) {
                try e.emitFsd(@intCast(f_idx), RV_SP, @intCast(256 + f_idx * 8), RV_T0);
            }
            const wasm_pc: i64 = @intCast(instr.jump_target);
            try e.emitLoadImm(RV_A0, wasm_pc);
            try e.emitLoadImm(RV_A1, @intCast(e.func_idx));
            try e.emitAddi(RV_A2, RV_FP, 0);
            const n_locs: i64 = if (instr.imm > 0) @intCast(@min(instr.imm, 64)) else 0;
            try e.emitLoadImm(RV_A3, n_locs);
            try e.emitAddi(RV_A4, RV_SP, 0);
            try emitCallFn(e, @intFromPtr(&jit.jitDeoptArm64));
            try e.emitAddi(RV_SP, RV_SP, 512);
            try e.emitJmp(0xFFFFFFFE);

            var stack_map = jit.StackMap.init(e.allocator);
            errdefer stack_map.deinit();
            for (e.reg_map, 0..) |phys_reg, vreg_idx| {
                try stack_map.vreg_to_reg.put(@intCast(vreg_idx), phys_reg);
            }
            try e.deopt_metadata.append(.{
                .pc = instr.jump_target,
                .stack_map = stack_map,
            });
            return true;
        },
        else => return try emit_gc_eh.encodeRiscV64GcEh(e, instr),
    }
}
