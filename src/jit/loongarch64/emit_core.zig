//! LoongArch64 Mach encoder: the scalar core kinds (integer
//! arithmetic, moves, comparisons, conditional branches, traps).
//!
//! Comparisons follow the shared Mach shape: cmp_reg / cmp_imm
//! record the operand pair on the encoder, and the setcc kinds,
//! jcc and csel consume the record. The selector always emits a
//! consumer immediately after its comparison, so the recorded
//! registers are still live at the consumer. jcc uses the
//! condition codes of the riscv64 backend (0 eq, 1 ne, 2 ge_u,
//! 3 lt_u, 8 gt_u, 9 le_u, 10 ge_s, 11 lt_s, 12 gt_s, 13 le_s)
//! and the same long-branch form: an inverted short branch over
//! an unconditional `b`, which keeps every target in range by
//! construction. csel is the branchy form the riscv64 encoder
//! uses, with bank-aware moves.

const std = @import("std");
const jit = @import("../../jit_impl.zig");
const enc_mod = @import("encoder.zig");
const emit_fp = @import("emit_fp.zig");

const MachInstr = jit.MachInstr;
const LoongArch64MachEncoder = enc_mod.LoongArch64MachEncoder;

const LA_ZERO = enc_mod.LA_ZERO;
const LA_T0 = enc_mod.LA_SCRATCH;
const LA_T1 = enc_mod.LA_SCRATCH2;

/// Branch opcodes (op field at bit 26).
const B_EQ: u6 = 0x16;
const B_NE: u6 = 0x17;
const B_LT: u6 = 0x18;
const B_GE: u6 = 0x19;
const B_LTU: u6 = 0x1A;
const B_GEU: u6 = 0x1B;

fn invertBranchOp(op: u6) u6 {
    return switch (op) {
        B_EQ => B_NE,
        B_NE => B_EQ,
        B_LT => B_GE,
        B_GE => B_LT,
        B_LTU => B_GEU,
        B_GEU => B_LTU,
        else => unreachable,
    };
}

/// Emits a conditional jump to a label in the long form: the
/// inverted condition branches over an unconditional `b` whose
/// patch resolveJumps fills in.
fn emitCondJumpLong(e: *LoongArch64MachEncoder, op: u6, rj: u8, rd: u8, target_label: u32) !void {
    try e.emitBranch16(invertBranchOp(op), rj, rd, 8);
    try e.jump_patches.append(.{ .patch_pos = e.code.items.len, .target_label = target_label });
    try e.emitWord(0);
}

/// The recorded comparison pair, normalized for a 32-bit
/// unsigned consumer: values are zero-extended into LA_T0 /
/// LA_T1. The selector stages comparison operands in real
/// registers, LA_T0 or LA_T1 only, so the copy order below
/// never clobbers an operand before it is copied.
fn normalizedPair(e: *LoongArch64MachEncoder, unsigned: bool) !struct { a: u8, b: u8 } {
    const a = e.cmp_rn;
    const b = if (e.cmp_is_imm) LA_ZERO else e.cmp_rm;
    if (e.cmp_size != 32) return .{ .a = a, .b = b };
    if (unsigned) {
        if (a != LA_T0) {
            try e.emitSlliD(LA_T0, a, 32);
            try e.emitSrliD(LA_T0, LA_T0, 32);
        }
        if (b != LA_T1) {
            try e.emitSlliD(LA_T1, b, 32);
            try e.emitSrliD(LA_T1, LA_T1, 32);
        }
        return .{ .a = LA_T0, .b = LA_T1 };
    }
    // Signed 32-bit consumers read the sign-extended form the
    // .w convention already maintains; nothing to normalize.
    return .{ .a = a, .b = b };
}

const SetCond = enum { eq, ne, lt_s, gt_s, le_s, ge_s, lt_u, gt_u, le_u, ge_u };

fn emitSetcc(e: *LoongArch64MachEncoder, rd: u8, cond: SetCond) !void {
    if (!e.cmp_valid) return error.UnsupportedLoongArchInstruction;
    if (e.cmp_is_imm and e.cmp_imm_val != 0) {
        // The selector only records a zero immediate for setcc
        // consumers (eqz and integer comparisons against a
        // materialized register pair); anything else is refused.
        return error.UnsupportedLoongArchInstruction;
    }
    const unsigned = switch (cond) {
        .lt_u, .gt_u, .le_u, .ge_u => true,
        else => false,
    };
    const pair = try normalizedPair(e, unsigned);
    const a = pair.a;
    const b = pair.b;
    switch (cond) {
        .eq => {
            try e.emitSubD(rd, a, b);
            try e.emit2RI12(0x09, rd, rd, 1); // sltui rd, rd, 1
        },
        .ne => {
            try e.emitSubD(rd, a, b);
            try e.emit3R(0x25, rd, LA_ZERO, rd); // sltu rd, zero, rd
        },
        .lt_s => try e.emit3R(0x24, rd, a, b), // slt
        .gt_s => try e.emit3R(0x24, rd, b, a),
        .le_s => {
            try e.emit3R(0x24, rd, b, a);
            try e.emit2RI12(0x0F, rd, rd, 1); // xori rd, rd, 1
        },
        .ge_s => {
            try e.emit3R(0x24, rd, a, b);
            try e.emit2RI12(0x0F, rd, rd, 1);
        },
        .lt_u => try e.emit3R(0x25, rd, a, b), // sltu
        .gt_u => try e.emit3R(0x25, rd, b, a),
        .le_u => {
            try e.emit3R(0x25, rd, b, a);
            try e.emit2RI12(0x0F, rd, rd, 1);
        },
        .ge_u => {
            try e.emit3R(0x25, rd, a, b);
            try e.emit2RI12(0x0F, rd, rd, 1);
        },
    }
}

fn emitJcc(e: *LoongArch64MachEncoder, instr: MachInstr) !void {
    if (!e.cmp_valid) return error.UnsupportedLoongArchInstruction;
    const target = instr.jump_target;
    if (e.cmp_is_imm and e.cmp_imm_val != 0) {
        // Immediate comparisons other than against zero: the
        // selector materializes those into a register pair, so
        // the only forms recorded are eq / ne / lt_u against a
        // small positive immediate, expanded here through
        // LA_T0 (or LA_T1 when the operand itself sits there).
        const a = e.cmp_rn;
        const tmp: u8 = if (a == LA_T0) LA_T1 else LA_T0;
        const imm: i32 = @intCast(e.cmp_imm_val);
        switch (instr.imm) {
            0, 1 => {
                try e.emit2RI12(0x0F, tmp, a, imm); // xori tmp, a, imm
                const op: u6 = if (instr.imm == 0) B_EQ else B_NE;
                try emitCondJumpLong(e, op, tmp, LA_ZERO, target);
            },
            3 => {
                try e.emit2RI12(0x09, tmp, a, imm); // sltui tmp, a, imm
                try emitCondJumpLong(e, B_NE, tmp, LA_ZERO, target);
            },
            else => return error.UnsupportedLoongArchInstruction,
        }
        return;
    }
    const unsigned = switch (instr.imm) {
        2, 3, 8, 9 => true,
        else => false,
    };
    const pair = try normalizedPair(e, unsigned);
    const a = pair.a;
    const b = pair.b;
    switch (instr.imm) {
        0 => try emitCondJumpLong(e, B_EQ, a, b, target),
        1 => try emitCondJumpLong(e, B_NE, a, b, target),
        2 => try emitCondJumpLong(e, B_GEU, a, b, target),
        3 => try emitCondJumpLong(e, B_LTU, a, b, target),
        8 => try emitCondJumpLong(e, B_LTU, b, a, target),
        9 => try emitCondJumpLong(e, B_GEU, b, a, target),
        10 => try emitCondJumpLong(e, B_GE, a, b, target),
        11 => try emitCondJumpLong(e, B_LT, a, b, target),
        12 => try emitCondJumpLong(e, B_LT, b, a, target),
        13 => try emitCondJumpLong(e, B_GE, b, a, target),
        else => return error.UnsupportedLoongArchInstruction,
    }
}

/// Branchy select on the recorded zero comparison, with
/// bank-aware moves (the value registers may sit in either
/// bank; the encoder moves between banks where they differ).
fn emitCsel(e: *LoongArch64MachEncoder, instr: MachInstr) !void {
    if (!e.cmp_valid or !e.cmp_is_imm or e.cmp_imm_val != 0) {
        return error.UnsupportedLoongArchInstruction;
    }
    const cond_reg = e.cmp_rn;
    // Layout: [branch over the true move when the condition does
    // not select rn] [mov rd, rn] [b +8] [mov rd, rm].
    const branch_op: u6 = if (instr.imm == 1) B_EQ else B_NE;
    try e.emitBranch16(branch_op, cond_reg, LA_ZERO, 12);
    try emit_fp.emitMovReg(e, instr.rd, instr.rn, 64);
    const b_pos = e.code.items.len;
    try e.emitWord(0x50000000); // b, patched below
    try emit_fp.emitMovReg(e, instr.rd, instr.rm, 64);
    try e.patchBAt(b_pos, 8);
}

pub fn encodeLoongArch64Core(e: *LoongArch64MachEncoder, instr: MachInstr) !bool {
    const rd = instr.rd;
    const rn = instr.rn;
    const rm = instr.rm;
    switch (instr.kind) {
        .mov_imm, .mov_imm64 => try e.emitLoadImm(rd, instr.imm),
        .mov_reg => try emit_fp.emitMovReg(e, rd, rn, instr.op_size),
        .add_reg => if (instr.op_size == 64) try e.emitAddD(rd, rn, rm) else try e.emitAddW(rd, rn, rm),
        .sub_reg => if (instr.op_size == 64) try e.emitSubD(rd, rn, rm) else try e.emitSubW(rd, rn, rm),
        .mul_reg => try e.emit3R(if (instr.op_size == 64) 0x3B else 0x38, rd, rn, rm),
        .div_s_reg => try e.emit3R(if (instr.op_size == 64) 0x44 else 0x40, rd, rn, rm),
        .div_u_reg => try e.emit3R(if (instr.op_size == 64) 0x46 else 0x42, rd, rn, rm),
        .and_reg => try e.emit3R(0x29, rd, rn, rm),
        .or_reg => try e.emit3R(0x2A, rd, rn, rm),
        .xor_reg => try e.emit3R(0x2B, rd, rn, rm),
        .shl_reg => try e.emit3R(if (instr.op_size == 64) 0x31 else 0x2E, rd, rn, rm),
        .shr_s_reg => try e.emit3R(if (instr.op_size == 64) 0x33 else 0x30, rd, rn, rm),
        .shr_u_reg => try e.emit3R(if (instr.op_size == 64) 0x32 else 0x2F, rd, rn, rm),
        .rotr_reg => try e.emit3R(if (instr.op_size == 64) 0x37 else 0x36, rd, rn, rm),
        .rotl_reg => return error.UnsupportedLoongArchInstruction, // selector emits neg + rotr
        .neg_reg => if (instr.op_size == 64) try e.emitSubD(rd, LA_ZERO, rn) else try e.emitSubW(rd, LA_ZERO, rn),
        .clz_reg => try e.emit2R(if (instr.op_size == 64) @as(u32, 0x09) else 0x05, rd, rn),
        .ctz_reg => try e.emit2R(if (instr.op_size == 64) @as(u32, 0x0B) else 0x07, rd, rn),
        .popcnt_reg => try emitPopcnt(e, instr),
        .msub_reg => {
            const dividend_reg: u8 = @intCast(instr.imm);
            if (instr.op_size == 64) {
                try e.emit3R(0x3B, rd, rn, rm); // mul.d
                try e.emitSubD(rd, dividend_reg, rd);
            } else {
                try e.emit3R(0x38, rd, rn, rm); // mul.w
                try e.emitSubW(rd, dividend_reg, rd);
            }
        },
        .add_imm => {
            if (instr.imm < -2048 or instr.imm > 2047) return error.UnsupportedLoongArchInstruction;
            try e.emitAddiD(rd, rn, @intCast(instr.imm));
        },
        .sub_imm => {
            if (instr.imm < -2047 or instr.imm > 2048) return error.UnsupportedLoongArchInstruction;
            try e.emitAddiD(rd, rn, @intCast(-instr.imm));
        },
        .cmp_reg => {
            e.cmp_rn = rn;
            e.cmp_rm = rm;
            e.cmp_is_imm = false;
            e.cmp_imm_val = 0;
            e.cmp_size = instr.op_size;
            e.cmp_valid = true;
        },
        .cmp_imm => {
            if (instr.imm < 0 or instr.imm > 2047) return error.UnsupportedLoongArchInstruction;
            e.cmp_rn = rn;
            e.cmp_rm = LA_ZERO;
            e.cmp_is_imm = true;
            e.cmp_imm_val = instr.imm;
            e.cmp_size = instr.op_size;
            e.cmp_valid = true;
        },
        .sete => try emitSetcc(e, rd, .eq),
        .setne => try emitSetcc(e, rd, .ne),
        .setl => try emitSetcc(e, rd, .lt_s),
        .setg => try emitSetcc(e, rd, .gt_s),
        .setle => try emitSetcc(e, rd, .le_s),
        .setge => try emitSetcc(e, rd, .ge_s),
        .setb => try emitSetcc(e, rd, .lt_u),
        .seta => try emitSetcc(e, rd, .gt_u),
        .setbe => try emitSetcc(e, rd, .le_u),
        .setae => try emitSetcc(e, rd, .ge_u),
        .jcc => try emitJcc(e, instr),
        .csel => try emitCsel(e, instr),
        .sxtb => try e.emit2R(0x17, rd, rn), // ext.w.b
        .sxth => try e.emit2R(0x16, rd, rn), // ext.w.h
        .sxtw => try e.emitAddiW(rd, rn, 0),
        .jmp => {
            try e.jump_patches.append(.{ .patch_pos = e.code.items.len, .target_label = instr.jump_target });
            try e.emitWord(0);
        },
        .ret => try e.emitRet(),
        .nop => try e.emitWord(0x03400000),
        .ud2 => try e.emitWord(0x002A0000),
        .oob_trap => try e.emitJumpFn(@intFromPtr(&jit.triggerOobTrap)),
        .div_zero_trap => try e.emitJumpFn(@intFromPtr(&jit.triggerDivZeroTrap)),
        .int_overflow_trap => try e.emitJumpFn(@intFromPtr(&jit.triggerIntOverflowTrap)),
        .deopt_trap => return error.UnsupportedLoongArchInstruction,
        else => return false,
    }
    return true;
}

/// Population count. The LA64 base instruction set has no
/// scalar popcount, so the count is the standard SWAR reduction
/// finished by a multiply, staged through LA_T0 / LA_T1. The
/// 32-bit form first zero-extends the operand, because the
/// register may carry a sign-extended i32 whose high bits are
/// not part of the value.
fn emitPopcnt(e: *LoongArch64MachEncoder, instr: MachInstr) !void {
    const rd = instr.rd;
    const rn = instr.rn;
    if (instr.op_size == 32) {
        try e.emitSlliD(rd, rn, 32);
        try e.emitSrliD(rd, rd, 32);
    } else if (rd != rn) {
        try e.emitAddiD(rd, rn, 0);
    }
    try e.emitLoadImm(LA_T0, 0x5555555555555555);
    try e.emitSrliD(LA_T1, rd, 1);
    try e.emit3R(0x29, LA_T1, LA_T1, LA_T0); // and
    try e.emitSubD(rd, rd, LA_T1);
    try e.emitLoadImm(LA_T0, 0x3333333333333333);
    try e.emit3R(0x29, LA_T1, rd, LA_T0); // and
    try e.emitSrliD(rd, rd, 2);
    try e.emit3R(0x29, rd, rd, LA_T0); // and
    try e.emitAddD(rd, rd, LA_T1);
    try e.emitSrliD(LA_T1, rd, 4);
    try e.emitAddD(rd, rd, LA_T1);
    try e.emitLoadImm(LA_T0, 0x0F0F0F0F0F0F0F0F);
    try e.emit3R(0x29, rd, rd, LA_T0); // and
    try e.emitLoadImm(LA_T0, 0x0101010101010101);
    try e.emit3R(0x3B, rd, rd, LA_T0); // mul.d
    try e.emitSrliD(rd, rd, 56);
}
