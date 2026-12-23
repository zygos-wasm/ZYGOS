//! LoongArch64 Mach encoder: floating-point kinds, conversions,
//! and the caller-save machinery the call sequences use.
//!
//! Register values cross between the GP and FP banks through
//! the movgr2fr / movfr2gr instructions; a GP-resident float is
//! held as its bit pattern (an f32 in the low 32 bits). The FP
//! temporaries are f30 / f31, which the allocator banks leave
//! out (see reg_alloc.zig), so an operand staged there survives
//! exactly one instruction sequence. The caller-save area holds
//! every register a host call may clobber that can carry a
//! value: r4-r19 and f0-f23, 320 bytes, 16-byte aligned. The
//! call result is staged in LA_SCRATCH2 before the restore, as
//! on riscv64 (whose staging register is t6).

const std = @import("std");
const jit = @import("../../jit_impl.zig");
const enc_mod = @import("encoder.zig");
const ConvKind = @import("../arm64_conv_helpers.zig").ConvKind;

const MachInstr = jit.MachInstr;
const LoongArch64MachEncoder = enc_mod.LoongArch64MachEncoder;

const LA_ZERO = enc_mod.LA_ZERO;
const LA_SP = enc_mod.LA_SP;
const LA_A0 = enc_mod.LA_A0;
const LA_T0 = enc_mod.LA_SCRATCH;
const LA_T1 = enc_mod.LA_SCRATCH2;
const LA_T2: u8 = 1; // ra: sequence-local third scratch, as in emit_calls
const LA_FT0 = enc_mod.LA_FT0;
const LA_FT1 = enc_mod.LA_FT1;

pub fn isFpReg(r: u8) bool {
    return r >= 32;
}

/// Raw FPR number (0-31) of an encoded FP register.
pub fn fp5(r: u8) u8 {
    return r - 32;
}

/// Raw GPR number of an encoded GP register (identity: the
/// encoding is the hardware number).
pub fn reg5(r: u8) u8 {
    return r;
}

pub fn emitMovGrToFr(e: *LoongArch64MachEncoder, fd: u8, rgp: u8, is64: bool) !void {
    try e.emit2R(if (is64) @as(u32, 0x452A) else 0x4529, fd, rgp); // movgr2fr.d / .w
}

pub fn emitMovFrToGr(e: *LoongArch64MachEncoder, rd: u8, freg: u8, is64: bool) !void {
    try e.emit2R(if (is64) @as(u32, 0x452E) else 0x452D, rd, freg); // movfr2gr.d / .s
}

/// Bank-aware register move, the backend's mov_reg: same-bank
/// moves stay in the bank (an f32 move preserves the low 32
/// bits; the 32-bit GP form zero-extends, as on the other
/// backends), cross-bank moves go through movgr2fr / movfr2gr.
pub fn emitMovReg(e: *LoongArch64MachEncoder, rd: u8, rn: u8, op_size: u8) !void {
    if (isFpReg(rd)) {
        if (isFpReg(rn)) {
            if (fp5(rd) == fp5(rn)) return;
            try e.emit2R(if (op_size == 64) @as(u32, 0x4526) else 0x4525, fp5(rd), fp5(rn)); // fmov.d / fmov.s
        } else {
            try emitMovGrToFr(e, fp5(rd), rn, op_size == 64);
        }
    } else if (isFpReg(rn)) {
        if (op_size == 64) {
            try emitMovFrToGr(e, rd, fp5(rn), true);
        } else {
            try emitMovFrToGr(e, rd, fp5(rn), false);
        }
    } else {
        if (rd == rn) return;
        if (op_size == 64) {
            try e.emitAddiD(rd, rn, 0);
        } else {
            // The canonical i32 form in a 64-bit register is
            // sign-extended (the form the comparison constants
            // and the 32-bit ALU results already carry), so a
            // 32-bit move sign-extends.
            try e.emitSlliD(rd, rn, 32);
            try e.emitSraiD(rd, rd, 32);
        }
    }
}

/// Stages an operand in an FP register: an FP-resident operand
/// is used in place; a GP-resident operand (a bit pattern) is
/// moved into `tmp`.
fn loadFpOperand(e: *LoongArch64MachEncoder, src_raw: u8, is64: bool, tmp: u8) !u8 {
    if (isFpReg(src_raw)) return fp5(src_raw);
    try emitMovGrToFr(e, tmp, src_raw, is64);
    return tmp;
}

/// Delivers an FP result held in `freg` to the destination:
/// an FP destination takes an fmov, a GP destination takes
/// the bit pattern.
fn storeFpResult(e: *LoongArch64MachEncoder, dst_raw: u8, freg: u8, is64: bool) !void {
    if (isFpReg(dst_raw)) {
        if (fp5(dst_raw) != freg) try e.emit2R(if (is64) @as(u32, 0x4526) else 0x4525, fp5(dst_raw), freg);
    } else {
        try emitMovFrToGr(e, dst_raw, freg, is64);
    }
}

const caller_save_regs = [_]u8{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19 };
const caller_save_fregs = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23 };
const save_bytes: i32 = 320; // 16 GP + 24 FP slots, 16-byte aligned

pub fn emitSaveCallerRegs(e: *LoongArch64MachEncoder) !void {
    try e.emitAddiD(LA_SP, LA_SP, -save_bytes);
    for (caller_save_regs, 0..) |r, i| {
        try e.emitStoreSignedOffset(r, LA_SP, @intCast(i * 8), LA_T0, 8);
    }
    for (caller_save_fregs, 0..) |fr, i| {
        try e.emitFStoreSignedOffset(fr, LA_SP, @intCast(128 + i * 8), LA_T0);
    }
}

pub fn emitRestoreCallerRegs(e: *LoongArch64MachEncoder, dst_raw_opt: ?u8) !void {
    if (dst_raw_opt != null) try e.emitAddiD(LA_T1, LA_A0, 0);
    for (caller_save_regs, 0..) |r, i| {
        try e.emitLoadSignedOffset(r, LA_SP, @intCast(i * 8), LA_T0, 8);
    }
    for (caller_save_fregs, 0..) |fr, i| {
        try e.emitFLoadSignedOffset(fr, LA_SP, @intCast(128 + i * 8), LA_T0);
    }
    try e.emitAddiD(LA_SP, LA_SP, save_bytes);
    if (dst_raw_opt) |dst_raw| {
        if (isFpReg(dst_raw)) {
            try emitMovGrToFr(e, fp5(dst_raw), LA_T1, true);
        } else if (dst_raw != LA_T1) {
            try e.emitAddiD(dst_raw, LA_T1, 0);
        }
    }
}

fn savedStackSlotOffset(reg: u8) ?i64 {
    for (caller_save_regs, 0..) |r, i| {
        if (r == reg) return @intCast(i * 8);
    }
    return null;
}

/// Loads a register's pre-call value: from its caller-save slot
/// when the register was saved, directly when it was not (the
/// pipeline scratch registers are never saved and never hold a
/// value across a call sequence except as staged arguments).
pub fn loadSavedRegOrDirect(e: *LoongArch64MachEncoder, target_reg: u8, src_reg: u8) !void {
    if (savedStackSlotOffset(src_reg)) |off| {
        try e.emitLoadSignedOffset(target_reg, LA_SP, off, LA_T0, 8);
    } else {
        try e.emitAddiD(target_reg, src_reg, 0);
    }
}

/// Loads a call argument held in a raw register into an
/// argument register, converting from the FP bank where the
/// value lives there.
pub fn loadHelperArgRaw(e: *LoongArch64MachEncoder, dst: u8, raw_src: u8) !void {
    if (isFpReg(raw_src)) {
        try emitMovFrToGr(e, dst, fp5(raw_src), true);
    } else {
        try loadSavedRegOrDirect(e, dst, reg5(raw_src));
    }
}

pub fn encodeLoongArch64Fp(e: *LoongArch64MachEncoder, instr: MachInstr) !bool {
    const rd = instr.rd;
    const rn = instr.rn;
    const rm = instr.rm;
    switch (instr.kind) {
        .f32_add_gp, .f32_sub_gp, .f32_mul_gp, .f32_div_gp, .f64_add_gp, .f64_sub_gp, .f64_mul_gp, .f64_div_gp => {
            const is64 = instr.op_size == 64;
            const fa = try loadFpOperand(e, rn, is64, LA_FT0);
            const fb = try loadFpOperand(e, rm, is64, LA_FT1);
            const fd: u8 = if (isFpReg(rd)) fp5(rd) else LA_FT0;
            const op: u17 = switch (instr.kind) {
                .f32_add_gp => 0x201,
                .f64_add_gp => 0x202,
                .f32_sub_gp => 0x205,
                .f64_sub_gp => 0x206,
                .f32_mul_gp => 0x209,
                .f64_mul_gp => 0x20A,
                .f32_div_gp => 0x20D,
                .f64_div_gp => 0x20E,
                else => unreachable,
            };
            try e.emit3R(op, fd, fa, fb);
            if (!isFpReg(rd)) try emitMovFrToGr(e, rd, fd, is64);
        },
        .f_abs_gp, .f_neg_gp, .f_sqrt_gp => {
            const is64 = instr.op_size == 64;
            const fa = try loadFpOperand(e, rn, is64, LA_FT0);
            const fd: u8 = if (isFpReg(rd)) fp5(rd) else LA_FT0;
            const op: u32 = switch (instr.kind) {
                .f_abs_gp => if (is64) @as(u32, 0x4502) else 0x4501,
                .f_neg_gp => if (is64) @as(u32, 0x4506) else 0x4505,
                .f_sqrt_gp => if (is64) @as(u32, 0x4512) else 0x4511,
                else => unreachable,
            };
            try e.emit2R(op, fd, fa);
            if (!isFpReg(rd)) try emitMovFrToGr(e, rd, fd, is64);
        },
        .fcmp_gp => try emitFcmp(e, instr),
        .f_min_gp, .f_max_gp => try emitFMinMax(e, instr),
        .f_round_gp => try emitFRound(e, instr),
        .f_copysign_gp => try emitFCopysign(e, instr),
        .conv_op => try emitConvOp(e, instr),
        else => return false,
    }
    return true;
}

/// Float minimum / maximum. The hardware fmin / fmax follow
/// the IEEE minNum / maxNum rule and return the numeric
/// operand when the other is NaN; wasm instead propagates a
/// NaN. The sequence therefore tests the operands for
/// unordered (fcmp CUN) before the min/max overwrites the
/// second staging register, and replaces the result with the
/// canonical quiet NaN when the test fires. Signed zeros need
/// no fixup: minNum / maxNum already order -0 below +0, as
/// wasm requires.
fn emitFMinMax(e: *LoongArch64MachEncoder, instr: MachInstr) !void {
    const is64 = instr.op_size == 64;
    const fa = try loadFpOperand(e, instr.rn, is64, LA_FT0);
    const fb = try loadFpOperand(e, instr.rm, is64, LA_FT1);
    const size_bit: u32 = if (is64) 0x20 else 0x10;
    const cun_word: u32 = 0x0C000000 | ((size_bit | 4) << 16) | (@as(u32, fb) << 10) | (@as(u32, fa) << 5);
    try e.emitWord(cun_word); // fcmp.cun fcc0, fa, fb
    const op: u17 = switch (instr.kind) {
        .f_min_gp => if (is64) @as(u17, 0x216) else 0x215, // fmin.d / fmin.s
        .f_max_gp => if (is64) @as(u17, 0x212) else 0x211, // fmax.d / fmax.s
        else => unreachable,
    };
    try e.emit3R(op, LA_FT1, fa, fb);
    try e.emit2R(0x4537, LA_T0, 0); // movcf2gr LA_T0, fcc0
    try e.emit2RI12(0x0D, LA_T0, LA_T0, 1); // andi LA_T0, LA_T0, 1
    const skip_pos = e.code.items.len;
    try e.emitBranch16(0x16, LA_T0, LA_ZERO, 0); // beq LA_T0, zero, after (patched below)
    if (is64) {
        try e.emitLoadImm(LA_T1, @bitCast(@as(u64, 0x7FF8000000000000)));
    } else {
        try e.emitLoadImm(LA_T1, 0x7FC00000);
    }
    try emitMovGrToFr(e, LA_FT1, LA_T1, is64);
    const after: i64 = @intCast(e.code.items.len);
    try e.patchBranch16At(skip_pos, @intCast(after - @as(i64, @intCast(skip_pos))));
    try storeFpResult(e, instr.rd, LA_FT1, is64);
}

/// Float rounding (ceil / floor / trunc / nearest). Scalar
/// LoongArch has only frint, which rounds by the FCSR mode
/// field (bits 9:8, measured on the bench probe: 0 nearest
/// even, 1 toward zero, 2 toward +inf, 3 toward -inf), so the
/// sequence saves the FCSR, installs the mode the selector
/// encoded in the immediate, rounds into the second FP
/// temporary, and restores the saved FCSR whole (flags
/// included) before delivering the result.
fn emitFRound(e: *LoongArch64MachEncoder, instr: MachInstr) !void {
    const is64 = instr.op_size == 64;
    const fa = try loadFpOperand(e, instr.rn, is64, LA_FT0);
    try e.emit2R(0x4532, LA_T0, 0); // movfcsr2gr LA_T0, fcsr0
    try e.emitSrliD(LA_T1, LA_T0, 10);
    try e.emitSlliD(LA_T1, LA_T1, 10);
    try e.emit2RI12(0x0D, LA_T2, LA_T0, 0xFF); // andi LA_T2, LA_T0, 0xFF
    try e.emit3R(0x2A, LA_T1, LA_T1, LA_T2); // or
    if (instr.imm != 0) try e.emitOri(LA_T1, LA_T1, @intCast(instr.imm << 8));
    try e.emitWord(0x0114C000 | (@as(u32, LA_T1) << 5)); // movgr2fcsr fcsr0, LA_T1
    try e.emit2R(if (is64) @as(u32, 0x4792) else 0x4791, LA_FT1, fa); // frint.d / frint.s
    try e.emitWord(0x0114C000 | (@as(u32, LA_T0) << 5)); // movgr2fcsr fcsr0, LA_T0
    try storeFpResult(e, instr.rd, LA_FT1, is64);
}

/// Float copysign: the result is the magnitude of the first
/// operand with the sign bit of the second. The sequence works
/// on the bit patterns in the GP bank: the sign is isolated by
/// a shift pair, the magnitude by the complementary pair, and
/// the halves are or-ed back together. The 32-bit form first
/// zero-extends both patterns (movfr2gr.s sign-extends), then
/// keeps the low 31 bits as the magnitude.
fn emitFCopysign(e: *LoongArch64MachEncoder, instr: MachInstr) !void {
    const is64 = instr.op_size == 64;
    const fa = try loadFpOperand(e, instr.rn, is64, LA_FT0);
    const fb = try loadFpOperand(e, instr.rm, is64, LA_FT1);
    try emitMovFrToGr(e, LA_T0, fa, is64);
    try emitMovFrToGr(e, LA_T1, fb, is64);
    if (is64) {
        try e.emitSrliD(LA_T1, LA_T1, 63);
        try e.emitSlliD(LA_T1, LA_T1, 63);
        try e.emitSlliD(LA_T0, LA_T0, 1);
        try e.emitSrliD(LA_T0, LA_T0, 1);
    } else {
        try e.emitSlliD(LA_T0, LA_T0, 32);
        try e.emitSrliD(LA_T0, LA_T0, 32);
        try e.emitSlliD(LA_T1, LA_T1, 32);
        try e.emitSrliD(LA_T1, LA_T1, 32);
        try e.emitSrliD(LA_T1, LA_T1, 31);
        try e.emitSlliD(LA_T1, LA_T1, 31);
        try e.emitSlliD(LA_T0, LA_T0, 33);
        try e.emitSrliD(LA_T0, LA_T0, 33);
    }
    try e.emit3R(0x2A, LA_T0, LA_T0, LA_T1); // or
    if (isFpReg(instr.rd)) {
        try emitMovGrToFr(e, fp5(instr.rd), LA_T0, is64);
    } else if (instr.rd != LA_T0) {
        try e.emitAddiD(instr.rd, LA_T0, 0);
    }
}

/// Float comparison. The LoongArch fcmp writes a condition
/// code; the wasm conditions map onto its bitmask conditions
/// as: eq = CEQ, ne = not CEQ (the hardware CNE is false for
/// NaN operands, so wasm not-equal must be the negation of
/// CEQ), lt = CLT, le = CLE, gt = CLT swapped, ge = CLE
/// swapped. The code is read back through movcf2gr.
fn emitFcmp(e: *LoongArch64MachEncoder, instr: MachInstr) !void {
    const is64 = instr.op_size == 64;
    const fa = try loadFpOperand(e, instr.rn, is64, LA_FT0);
    const fb = try loadFpOperand(e, instr.rm, is64, LA_FT1);
    const cond: u32 = switch (instr.imm) {
        0 => 2, // eq: CEQ
        1 => 2, // ne: CEQ, negated below
        4 => 1, // lt: CLT
        9 => 3, // le: CLE
        12 => 1, // gt: CLT swapped
        10 => 3, // ge: CLE swapped
        else => return error.UnsupportedLoongArchInstruction,
    };
    const fj: u8 = if (instr.imm == 12 or instr.imm == 10) fb else fa;
    const fk: u8 = if (instr.imm == 12 or instr.imm == 10) fa else fb;
    const size_bit: u32 = if (is64) 0x20 else 0x10;
    const word: u32 = 0x0C000000 | ((size_bit | cond) << 16) | (@as(u32, fk) << 10) | (@as(u32, fj) << 5);
    try e.emitWord(word);
    const out: u8 = if (isFpReg(instr.rd)) LA_T0 else instr.rd;
    try e.emit2R(0x4537, out, 0); // movcf2gr out, fcc0
    try e.emit2RI12(0x0D, out, out, 1); // andi out, out, 1
    if (instr.imm == 1) try e.emit2RI12(0x0F, out, out, 1); // xori: ne = not eq
    if (isFpReg(instr.rd)) try emitMovGrToFr(e, fp5(instr.rd), out, true);
}

fn emitConvOp(e: *LoongArch64MachEncoder, instr: MachInstr) !void {
    const kind: ConvKind = @fromBackingInt(@intCast(@as(u8, @intCast(instr.imm & 0xFF))));
    const rd = instr.rd;
    const rn = instr.rn;
    switch (kind) {
        .wrap_i64 => {
            // The selector tags i64_extend_i32_u with op_size 64
            // (zero-extend) and the wrap / reinterpret forms with
            // op_size 32 (sign-extend of the low half, the .w
            // convention); bank crossings move the bit pattern.
            if (isFpReg(rn) and isFpReg(rd)) {
                if (fp5(rd) != fp5(rn)) try e.emit2R(if (instr.op_size == 64) @as(u32, 0x4526) else 0x4525, fp5(rd), fp5(rn));
            } else if (isFpReg(rn)) {
                try emitMovFrToGr(e, rd, fp5(rn), instr.op_size == 64);
            } else if (isFpReg(rd)) {
                try emitMovGrToFr(e, fp5(rd), rn, instr.op_size == 64);
            } else if (instr.op_size == 64) {
                try e.emitSlliD(rd, rn, 32);
                try e.emitSrliD(rd, rd, 32);
            } else {
                try e.emitAddiW(rd, rn, 0);
            }
        },
        .f32_from_i32_s, .f32_from_i32_u, .f64_from_i32_s, .f64_from_i32_u, .f32_from_i64_s, .f64_from_i64_s => {
            const dst_f64 = switch (kind) {
                .f64_from_i32_s, .f64_from_i32_u, .f64_from_i64_s => true,
                else => false,
            };
            const src_i64 = switch (kind) {
                .f32_from_i64_s, .f64_from_i64_s => true,
                else => false,
            };
            const src_unsigned = switch (kind) {
                .f32_from_i32_u, .f64_from_i32_u => true,
                else => false,
            };
            var src = rn;
            if (src_unsigned) {
                // ffint has no unsigned 32-bit form: zero-extend
                // into LA_T0 (or in place when already there) and
                // convert as a 64-bit value.
                if (src != LA_T0) {
                    try e.emitSlliD(LA_T0, src, 32);
                    try e.emitSrliD(LA_T0, LA_T0, 32);
                    src = LA_T0;
                } else {
                    try e.emitSlliD(LA_T0, LA_T0, 32);
                    try e.emitSrliD(LA_T0, LA_T0, 32);
                }
            }
            const fd: u8 = if (isFpReg(rd)) fp5(rd) else LA_FT0;
            const op: u32 = switch (kind) {
                .f32_from_i32_s => 0x4744, // ffint.s.w
                .f32_from_i32_u => 0x4746, // ffint.s.l (after zero-extension)
                .f64_from_i32_s => 0x4748, // ffint.d.w
                .f64_from_i32_u => 0x474A, // ffint.d.l (after zero-extension)
                .f32_from_i64_s => 0x4746, // ffint.s.l
                .f64_from_i64_s => 0x474A, // ffint.d.l
                else => unreachable,
            };
            const fa = try loadFpOperand(e, src, src_i64 or src_unsigned, LA_FT1);
            try e.emit2R(op, fd, fa);
            if (!isFpReg(rd)) try emitMovFrToGr(e, rd, fd, dst_f64);
        },
        .f64_promote_f32 => {
            const fa = try loadFpOperand(e, rn, false, LA_FT0);
            const fd: u8 = if (isFpReg(rd)) fp5(rd) else LA_FT0;
            try e.emit2R(0x4649, fd, fa); // fcvt.d.s
            if (!isFpReg(rd)) try emitMovFrToGr(e, rd, fd, true);
        },
        .f32_demote_f64 => {
            const fa = try loadFpOperand(e, rn, true, LA_FT0);
            const fd: u8 = if (isFpReg(rd)) fp5(rd) else LA_FT0;
            try e.emit2R(0x4646, fd, fa); // fcvt.s.d
            if (!isFpReg(rd)) try emitMovFrToGr(e, rd, fd, false);
        },
        .i32_trunc_f32_s, .i32_trunc_f64_s => {
            const is64 = kind == .i32_trunc_f64_s;
            const fa = try loadFpOperand(e, rn, is64, LA_FT1);
            // Clear the FCSR invalid flag (bit 20) so the check
            // below reports this conversion only, then convert
            // with truncation and trap when the flag is set
            // (overflow or NaN input).
            try e.emit2R(0x4532, LA_T0, 0); // movfcsr2gr LA_T0, fcsr0
            try e.emitLoadImm(LA_T1, -1048577); // ~0x100000
            try e.emit3R(0x29, LA_T0, LA_T0, LA_T1); // and
            try e.emitWord(0x0114C000 | (@as(u32, LA_T0) << 5)); // movgr2fcsr fcsr0, LA_T0
            try e.emit2R(if (is64) @as(u32, 0x46A2) else 0x46A1, LA_FT0, fa); // ftintrz.w.d / ftintrz.w.s
            try e.emit2R(0x4532, LA_T0, 0); // movfcsr2gr LA_T0, fcsr0
            try e.emitSrliD(LA_T0, LA_T0, 20);
            try e.emit2RI12(0x0D, LA_T0, LA_T0, 1); // andi
            const skip_pos = e.code.items.len;
            try e.emitBranch16(0x16, LA_T0, LA_ZERO, 0); // beq LA_T0, zero, after (patched below)
            try e.emitJumpFn(@intFromPtr(&jit.triggerIntOverflowTrap));
            const after: i64 = @intCast(e.code.items.len);
            try e.patchBranch16At(skip_pos, @intCast(after - @as(i64, @intCast(skip_pos))));
            if (isFpReg(rd)) {
                try emitMovFrToGr(e, LA_T0, LA_FT0, false);
                try emitMovGrToFr(e, fp5(rd), LA_T0, true);
            } else {
                try emitMovFrToGr(e, rd, LA_FT0, false);
            }
        },
        else => return error.UnsupportedLoongArchInstruction,
    }
}
