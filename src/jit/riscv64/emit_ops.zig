const std = @import("std");
const builtin = @import("builtin");
const jit = @import("../../jit_impl.zig");
const traps = @import("../../vm/traps.zig");
const enc_mod = @import("encoder.zig");
const emit_fp_simd = @import("emit_fp_simd.zig");
const emit_gc_eh = @import("emit_gc_eh.zig");

const MachInstr = jit.MachInstr;
const RiscV64Encoder = enc_mod.RiscV64Encoder;
const RV_RA = enc_mod.RV_RA;
const RV_T0 = enc_mod.RV_T0;
const RV_T1 = enc_mod.RV_T1;
const RV_T2 = enc_mod.RV_T2;
const RV_T5 = enc_mod.RV_T5;
const RV_T6 = enc_mod.RV_T6;

fn isFpReg(r: u8) bool {
    return r >= 32 and r < 64;
}

fn reg5(r: u8) u5 {
    return @intCast(r & 31);
}

fn fp5(r: u8) u5 {
    return @intCast((r - 32) & 31);
}

fn emitRotOp(e: *RiscV64Encoder, rd: u5, rn: u5, rm: u5, is_left: bool, is64: bool) !void {
    if (e.enable_zbb) {
        const opcode: u7 = if (is64) 0x33 else 0x3B;
        const funct3: u3 = if (is_left) 1 else 5;
        try e.emitR(opcode, rd, funct3, rn, rm, 0x30); // rol/rolw/ror/rorw
        return;
    }
    const mask: i12 = if (is64) 63 else 31;
    try e.emitAddi(RV_T5, rn, 0);
    try e.emitI(0x13, RV_T0, 7, rm, @bitCast(mask));
    try e.emitSub(RV_T1, 0, RV_T0);
    try e.emitI(0x13, RV_T1, 7, RV_T1, @bitCast(mask));
    if (is64) {
        if (is_left) {
            try e.emitR(0x33, RV_T2, 1, RV_T5, RV_T0, 0x00);
            try e.emitR(0x33, RV_T1, 5, RV_T5, RV_T1, 0x00);
        } else {
            try e.emitR(0x33, RV_T2, 5, RV_T5, RV_T0, 0x00);
            try e.emitR(0x33, RV_T1, 1, RV_T5, RV_T1, 0x00);
        }
        try e.emitR(0x33, rd, 6, RV_T2, RV_T1, 0x00);
    } else {
        if (is_left) {
            try e.emitR(0x3B, RV_T2, 1, RV_T5, RV_T0, 0x00);
            try e.emitR(0x3B, RV_T1, 5, RV_T5, RV_T1, 0x00);
        } else {
            try e.emitR(0x3B, RV_T2, 5, RV_T5, RV_T0, 0x00);
            try e.emitR(0x3B, RV_T1, 1, RV_T5, RV_T1, 0x00);
        }
        try e.emitR(0x33, rd, 6, RV_T2, RV_T1, 0x00);
        try e.emitAddiw(rd, rd, 0);
    }
}

fn emitClzCtz(e: *RiscV64Encoder, rd: u5, rn: u5, is_ctz: bool, is64: bool) !void {
    if (e.enable_zbb) {
        const opcode: u7 = if (is64) 0x13 else 0x1B;
        const imm12: u12 = if (is_ctz) 0x601 else 0x600;
        try e.emitI(opcode, rd, 1, rn, imm12); // clz/clzw/ctz/ctzw
        return;
    }

    const total_bits: u12 = if (is64) 64 else 32;
    if (is64) {
        try e.emitAddi(RV_T0, rn, 0);
    } else if (is_ctz) {
        try e.emitSlli(RV_T0, rn, 32);
        try e.emitSrli(RV_T0, RV_T0, 32);
    } else {
        try e.emitSlli(RV_T0, rn, 32);
    }

    try e.emitAddi(RV_T1, 0, total_bits);
    const beq_pos = e.code.items.len;
    try e.emitB(0x63, 0, RV_T0, 0, 0);
    try e.emitAddi(RV_T1, 0, 0);

    const shifts = if (is64) &[_]u6{ 32, 16, 8, 4, 2, 1 } else &[_]u6{ 16, 8, 4, 2, 1 };
    for (shifts) |shift| {
        if (is_ctz) {
            try e.emitSlli(RV_T2, RV_T0, @intCast(64 - @as(u7, shift)));
            const inner_bne_pos = e.code.items.len;
            try e.emitB(0x63, 1, RV_T2, 0, 0);
            try e.emitAddi(RV_T1, RV_T1, shift);
            try e.emitSrli(RV_T0, RV_T0, shift);
            const inner_skip = e.code.items.len - inner_bne_pos;
            std.mem.writeInt(u32, e.code.items[inner_bne_pos..][0..4], RiscV64Encoder.encodeB(0x63, 1, RV_T2, 0, @intCast(inner_skip)), .little);
        } else {
            try e.emitSrli(RV_T2, RV_T0, @intCast(64 - @as(u7, shift)));
            const inner_bne_pos = e.code.items.len;
            try e.emitB(0x63, 1, RV_T2, 0, 0);
            try e.emitAddi(RV_T1, RV_T1, shift);
            try e.emitSlli(RV_T0, RV_T0, shift);
            const inner_skip = e.code.items.len - inner_bne_pos;
            std.mem.writeInt(u32, e.code.items[inner_bne_pos..][0..4], RiscV64Encoder.encodeB(0x63, 1, RV_T2, 0, @intCast(inner_skip)), .little);
        }
    }

    const done_skip = e.code.items.len - beq_pos;
    std.mem.writeInt(u32, e.code.items[beq_pos..][0..4], RiscV64Encoder.encodeB(0x63, 0, RV_T0, 0, @intCast(done_skip)), .little);
    if (is64) {
        try e.emitAddi(rd, RV_T1, 0);
    } else {
        try e.emitAddiw(rd, RV_T1, 0);
    }
}

fn emitPopcnt(e: *RiscV64Encoder, rd: u5, rn: u5, is64: bool) !void {
    if (e.enable_zbb) {
        try e.emitI(if (is64) 0x13 else 0x1B, rd, 1, rn, 0x602); // cpop/cpopw
        return;
    }
    if (!is64) {
        try e.emitSlli(RV_T0, rn, 32);
        try e.emitSrli(RV_T0, RV_T0, 32);
    } else {
        try e.emitAddi(RV_T0, rn, 0);
    }
    try e.emitLoadImm(RV_T1, 0x5555555555555555);
    try e.emitSrli(RV_T2, RV_T0, 1);
    try e.emitR(0x33, RV_T2, 7, RV_T2, RV_T1, 0x00);
    try e.emitSub(RV_T0, RV_T0, RV_T2);

    try e.emitLoadImm(RV_T1, 0x3333333333333333);
    try e.emitSrli(RV_T2, RV_T0, 2);
    try e.emitR(0x33, RV_T2, 7, RV_T2, RV_T1, 0x00);
    try e.emitR(0x33, RV_T0, 7, RV_T0, RV_T1, 0x00);
    try e.emitAdd(RV_T0, RV_T0, RV_T2);

    try e.emitSrli(RV_T2, RV_T0, 4);
    try e.emitAdd(RV_T0, RV_T0, RV_T2);
    try e.emitLoadImm(RV_T1, 0x0F0F0F0F0F0F0F0F);
    try e.emitR(0x33, RV_T0, 7, RV_T0, RV_T1, 0x00);

    try e.emitLoadImm(RV_T1, 0x0101010101010101);
    try e.emitMul(RV_T0, RV_T0, RV_T1);
    try e.emitSrli(rd, RV_T0, 56);
}

fn emitSetCond(e: *RiscV64Encoder, instr: MachInstr) !void {
    const rd = reg5(instr.rd);
    switch (instr.kind) {
        .sete, .setne => {
            try e.emitSub(RV_T0, RV_T5, RV_T6);
            if (instr.kind == .sete) {
                try e.emitI(0x13, rd, 3, RV_T0, 1);
            } else {
                try e.emitR(0x33, rd, 3, 0, RV_T0, 0x00);
            }
        },
        .setl => try e.emitR(0x33, rd, 2, RV_T5, RV_T6, 0x00),
        .setg => try e.emitR(0x33, rd, 2, RV_T6, RV_T5, 0x00),
        .setle => {
            try e.emitR(0x33, rd, 2, RV_T6, RV_T5, 0x00);
            try e.emitI(0x13, rd, 4, rd, 1);
        },
        .setge => {
            try e.emitR(0x33, rd, 2, RV_T5, RV_T6, 0x00);
            try e.emitI(0x13, rd, 4, rd, 1);
        },
        .setb => try e.emitR(0x33, rd, 3, RV_T5, RV_T6, 0x00),
        .seta => try e.emitR(0x33, rd, 3, RV_T6, RV_T5, 0x00),
        .setbe => {
            try e.emitR(0x33, rd, 3, RV_T6, RV_T5, 0x00);
            try e.emitI(0x13, rd, 4, rd, 1);
        },
        .setae => {
            try e.emitR(0x33, rd, 3, RV_T5, RV_T6, 0x00);
            try e.emitI(0x13, rd, 4, rd, 1);
        },
        else => unreachable,
    }
}

fn emitJcc(e: *RiscV64Encoder, cond_code: i64, target_label: u32) !void {
    switch (cond_code) {
        0 => try e.emitCondJumpInverted(1, RV_T5, RV_T6, target_label),
        1 => try e.emitCondJumpInverted(0, RV_T5, RV_T6, target_label),
        2 => try e.emitCondJumpInverted(6, RV_T5, RV_T6, target_label),
        3 => try e.emitCondJumpInverted(7, RV_T5, RV_T6, target_label),
        8 => try e.emitCondJumpInverted(7, RV_T6, RV_T5, target_label),
        9 => try e.emitCondJumpInverted(6, RV_T6, RV_T5, target_label),
        10 => try e.emitCondJumpInverted(4, RV_T5, RV_T6, target_label),
        11 => try e.emitCondJumpInverted(5, RV_T5, RV_T6, target_label),
        12 => try e.emitCondJumpInverted(5, RV_T6, RV_T5, target_label),
        13 => try e.emitCondJumpInverted(4, RV_T6, RV_T5, target_label),
        else => try e.emitCondJumpInverted(0, RV_T5, RV_T6, target_label),
    }
}

fn emitSignZeroLoadOrStore(e: *RiscV64Encoder, instr: MachInstr) !void {
    const is64 = instr.op_size == 64;
    const rn = reg5(instr.rn);

    if (isFpReg(instr.rd) and (instr.kind == .load_mem or instr.kind == .store_mem)) {
        const fd = fp5(instr.rd);
        const funct3: u3 = if (is64) 3 else 2;
        if (instr.has_index) {
            const rm = reg5(instr.rm);
            try e.emitAdd(RV_T0, rn, rm);
            if (instr.kind == .load_mem) {
                try e.emitFpLoadSigned(fd, RV_T0, 0, RV_T1, funct3);
            } else {
                try e.emitFpStoreSigned(fd, RV_T0, 0, RV_T1, funct3);
            }
        } else {
            const eff_off: i64 = if (instr.mem_offset != 0) @as(i64, instr.mem_offset) else instr.imm;
            if (instr.kind == .load_mem) {
                try e.emitFpLoadSigned(fd, rn, eff_off, RV_T5, funct3);
            } else {
                try e.emitFpStoreSigned(fd, rn, eff_off, RV_T5, funct3);
            }
        }
        return;
    }

    const rd = reg5(instr.rd);
    if (instr.has_index) {
        const rm = reg5(instr.rm);
        try e.emitAdd(RV_T0, rn, rm);
        switch (instr.kind) {
            .load_mem => try e.emitLoadSignedOffset(rd, RV_T0, 0, RV_T5, if (is64) 3 else 6),
            .load_mem8_s => try e.emitLoadSignedOffset(rd, RV_T0, 0, RV_T5, 0),
            .load_mem8_u => try e.emitLoadSignedOffset(rd, RV_T0, 0, RV_T5, 4),
            .load_mem16_s => try e.emitLoadSignedOffset(rd, RV_T0, 0, RV_T5, 1),
            .load_mem16_u => try e.emitLoadSignedOffset(rd, RV_T0, 0, RV_T5, 5),
            .load_mem32_s => try e.emitLoadSignedOffset(rd, RV_T0, 0, RV_T5, 2),
            .load_mem32_u => try e.emitLoadSignedOffset(rd, RV_T0, 0, RV_T5, 6),
            .store_mem => try e.emitStoreSignedOffset(rd, RV_T0, 0, RV_T5, if (is64) 3 else 2),
            .store_mem8 => try e.emitStoreSignedOffset(rd, RV_T0, 0, RV_T5, 0),
            .store_mem16 => try e.emitStoreSignedOffset(rd, RV_T0, 0, RV_T5, 1),
            .store_mem32 => try e.emitStoreSignedOffset(rd, RV_T0, 0, RV_T5, 2),
            else => unreachable,
        }
        return;
    }

    const eff_off: i64 = if (instr.mem_offset != 0) @as(i64, instr.mem_offset) else instr.imm;
    const load_scratch: u5 = if (rd != rn) rd else RV_T5;
    switch (instr.kind) {
        .load_mem => try e.emitLoadSignedOffset(rd, rn, eff_off, load_scratch, if (is64) 3 else 6),
        .load_mem8_s => try e.emitLoadSignedOffset(rd, rn, eff_off, load_scratch, 0),
        .load_mem8_u => try e.emitLoadSignedOffset(rd, rn, eff_off, load_scratch, 4),
        .load_mem16_s => try e.emitLoadSignedOffset(rd, rn, eff_off, load_scratch, 1),
        .load_mem16_u => try e.emitLoadSignedOffset(rd, rn, eff_off, load_scratch, 5),
        .load_mem32_s => try e.emitLoadSignedOffset(rd, rn, eff_off, load_scratch, 2),
        .load_mem32_u => try e.emitLoadSignedOffset(rd, rn, eff_off, load_scratch, 6),
        .store_mem => try e.emitStoreSignedOffset(rd, rn, eff_off, RV_T5, if (is64) 3 else 2),
        .store_mem8 => try e.emitStoreSignedOffset(rd, rn, eff_off, RV_T5, 0),
        .store_mem16 => try e.emitStoreSignedOffset(rd, rn, eff_off, RV_T5, 1),
        .store_mem32 => try e.emitStoreSignedOffset(rd, rn, eff_off, RV_T5, 2),
        else => unreachable,
    }
}

pub fn encodeRiscV64Op(e: *RiscV64Encoder, instr: MachInstr) !void {
    if (try emit_fp_simd.encodeRiscV64FpSimdControl(e, instr)) return;

    const rd = reg5(instr.rd);
    const rn = reg5(instr.rn);
    const rm = reg5(instr.rm);
    const is64 = instr.op_size == 64;

    switch (instr.kind) {
        .label => {
            try e.label_offsets.put(instr.jump_target, e.code.items.len);
            // Basic-block labels carry the block index; internal
            // labels are allocated from 0x80000000 up and never reach
            // the increment (their counter lookup would miss anyway).
            // The increment goes after the label offset is recorded,
            // so branches and exception landings that target the
            // block pass through it, as on x86_64.
            if (instr.jump_target < 100000) try e.emitCoverageBlockEntry(instr.jump_target);
        },
        .mov_imm, .mov_imm64 => {
            const val: i64 = if (instr.kind == .mov_imm and !is64) @as(i32, @truncate(instr.imm)) else instr.imm;
            if (isFpReg(instr.rd)) {
                try e.emitLoadImm(RV_T0, val);
                try e.emitR(0x53, fp5(instr.rd), 0, RV_T0, 0, if (is64) 0x79 else 0x78);
            } else {
                try e.emitLoadImm(rd, val);
            }
        },
        .mov_reg => {
            if (isFpReg(instr.rd) and isFpReg(instr.rn)) {
                if (fp5(instr.rd) != fp5(instr.rn)) {
                    try e.emitR(0x53, fp5(instr.rd), 0, fp5(instr.rn), fp5(instr.rn), 0x11); // fsgnj.d
                }
            } else if (isFpReg(instr.rd)) {
                try e.emitR(0x53, fp5(instr.rd), 0, rn, 0, if (is64) 0x79 else 0x78);
            } else if (isFpReg(instr.rn)) {
                try e.emitR(0x53, rd, 0, fp5(instr.rn), 0, if (is64) 0x71 else 0x70);
                if (!is64) {
                    try e.emitSlli(rd, rd, 32);
                    try e.emitSrli(rd, rd, 32);
                }
            } else if (is64) {
                try e.emitAddi(rd, rn, 0);
            } else {
                try e.emitSlli(rd, rn, 32);
                try e.emitSrli(rd, rd, 32);
            }
        },
        .add_reg => if (is64) try e.emitAdd(rd, rn, rm) else try e.emitAddw(rd, rn, rm),
        .sub_reg => if (is64) try e.emitSub(rd, rn, rm) else try e.emitSubw(rd, rn, rm),
        .mul_reg => if (is64) try e.emitMul(rd, rn, rm) else try e.emitMulw(rd, rn, rm),
        .div_s_reg => try e.emitR(if (is64) 0x33 else 0x3B, rd, 4, rn, rm, 0x01),
        .div_u_reg => try e.emitR(if (is64) 0x33 else 0x3B, rd, 5, rn, rm, 0x01),
        .and_reg => try e.emitR(0x33, rd, 7, rn, rm, 0x00),
        .or_reg => try e.emitR(0x33, rd, 6, rn, rm, 0x00),
        .xor_reg => try e.emitR(0x33, rd, 4, rn, rm, 0x00),
        .shl_reg => try e.emitR(if (is64) 0x33 else 0x3B, rd, 1, rn, rm, 0x00),
        .shr_u_reg => try e.emitR(if (is64) 0x33 else 0x3B, rd, 5, rn, rm, 0x00),
        .shr_s_reg => try e.emitR(if (is64) 0x33 else 0x3B, rd, 5, rn, rm, 0x20),
        .rotl_reg => try emitRotOp(e, rd, rn, rm, true, is64),
        .rotr_reg => try emitRotOp(e, rd, rn, rm, false, is64),
        .clz_reg => try emitClzCtz(e, rd, rn, false, is64),
        .ctz_reg => try emitClzCtz(e, rd, rn, true, is64),
        .popcnt_reg => try emitPopcnt(e, rd, rn, is64),
        .msub_reg => {
            const ra: u5 = @intCast(@as(u32, @truncate(@as(u64, @bitCast(instr.imm)))) & 31);
            if (is64) {
                try e.emitMul(RV_T5, rn, rm);
                try e.emitSub(rd, ra, RV_T5);
            } else {
                try e.emitMulw(RV_T5, rn, rm);
                try e.emitSubw(rd, ra, RV_T5);
            }
        },
        .sxtb => {
            if (e.enable_zbb) {
                try e.emitI(0x13, rd, 1, rn, 0x604); // sext.b
                if (!is64) try e.emitAddiw(rd, rd, 0);
            } else {
                try e.emitSlli(rd, rn, 56);
                try e.emitSrai(rd, rd, 56);
                if (!is64) try e.emitAddiw(rd, rd, 0);
            }
        },
        .sxth => {
            if (e.enable_zbb) {
                try e.emitI(0x13, rd, 1, rn, 0x605); // sext.h
                if (!is64) try e.emitAddiw(rd, rd, 0);
            } else {
                try e.emitSlli(rd, rn, 48);
                try e.emitSrai(rd, rd, 48);
                if (!is64) try e.emitAddiw(rd, rd, 0);
            }
        },
        .sxtw => try e.emitAddiw(rd, rn, 0),
        .cmp_reg => {
            e.last_cmp_is_64 = is64;
            e.last_cmp_is_float = false;
            if (is64) {
                try e.emitAddi(RV_T5, rn, 0);
                try e.emitAddi(RV_T6, rm, 0);
            } else {
                try e.emitAddiw(RV_T5, rn, 0);
                try e.emitAddiw(RV_T6, rm, 0);
            }
        },
        .cmp_imm => {
            const reg = if (instr.rn != 0 or instr.rd == 0) rn else rd;
            e.last_cmp_is_64 = is64;
            e.last_cmp_is_float = false;
            if (is64) {
                try e.emitAddi(RV_T5, reg, 0);
                try e.emitLoadImm(RV_T6, instr.imm);
            } else {
                try e.emitAddiw(RV_T5, reg, 0);
                try e.emitLoadImm(RV_T6, @as(i32, @truncate(instr.imm)));
            }
        },
        .sete, .setne, .setl, .setle, .setg, .setge, .setb, .setbe, .seta, .setae => try emitSetCond(e, instr),
        .jmp => try e.emitJmp(instr.jump_target),
        .jcc => try emitJcc(e, instr.imm, instr.jump_target),
        .csel => {
            try e.emitAddi(RV_T0, rn, 0);
            try e.emitAddi(rd, rm, 0);
            const br_pos = e.code.items.len;
            const cond = instr.imm;
            const funct3: u3 = switch (cond) {
                0 => 1,
                9 => 6,
                12 => 5,
                10 => 4,
                else => 0,
            };
            const rs1_b: u5 = if (cond == 9 or cond == 12) RV_T6 else RV_T5;
            const rs2_b: u5 = if (cond == 4) 0 else if (cond == 9 or cond == 12) RV_T5 else RV_T6;
            try e.emitB(0x63, funct3, rs1_b, rs2_b, 0);
            try e.emitAddi(rd, RV_T0, 0);
            const skip = e.code.items.len - br_pos;
            std.mem.writeInt(u32, e.code.items[br_pos..][0..4], RiscV64Encoder.encodeB(0x63, funct3, rs1_b, rs2_b, @intCast(skip)), .little);
        },
        .csdb => {
            try e.emitR(0x33, RV_T5, 3, rm, rd, 0x00);
            try e.emitR(0x33, RV_T2, 3, rn, rm, 0x00);
            try e.emitR(0x33, RV_T2, 6, RV_T2, RV_T5, 0x00);
            try e.emitAddi(RV_T2, RV_T2, @bitCast(@as(i12, -1)));
            try e.emitR(0x33, rd, 7, rd, RV_T2, 0x00);
            try e.emitFenceRwRw();
        },
        .dmb_ish => {
            if (comptime builtin.single_threaded) {
                try e.emitNop();
            } else {
                try e.emitFenceRwRw();
            }
        },
        .load_mem,
        .load_mem8_s,
        .load_mem8_u,
        .load_mem16_s,
        .load_mem16_u,
        .load_mem32_s,
        .load_mem32_u,
        .store_mem,
        .store_mem8,
        .store_mem16,
        .store_mem32,
        => try emitSignZeroLoadOrStore(e, instr),
        .ret => try e.emitRet(),
        .nop => try e.emitNop(),
        .mark_dirty_page => try @import("emit_dirty_page.zig").emitRiscV64MarkDirtyPage(e, instr),
        .call_indirect_reg => {
            const gc_site = try emit_gc_eh.emitCallSitePushRiscV(e);
            try e.emitJalr(RV_RA, rn, 0);
            if (gc_site) |site_id| try emit_gc_eh.emitCallSitePopRiscV(e, site_id);
        },
        .epoch_check => {
            if (traps.getOrInitHardwareSafepointPage()) |page| {
                const page_addr = @intFromPtr(page);
                try e.emitLoadImm(RV_T0, @bitCast(@as(u64, page_addr)));
                try e.emitLw(0, RV_T0, 0);
            }
            // GC Phase 3.3: the GC safepoint poll rides on the
            // epoch check (entries and loop headers), as on
            // x86_64 (GC Phase 3.2).
            try emit_gc_eh.emitGcPollCheckRiscV(e);
        },
        else => return error.UnsupportedRiscV64Instruction,
    }
}
