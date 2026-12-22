//! Scalar operation emission for the AOT AArch64 backend:
//! integer and floating-point arithmetic, comparisons,
//! conversions, memory accesses and globals. Split from
//! emit_arm64.zig -- which holds the encoder plumbing, the
//! control-flow compiler and module assembly -- for the same
//! reason the x86_64 backend splits compiler.zig and
//! emit_ops.zig: the per-file line ceiling. Instruction words
//! the JIT encoder has no method for are assembled from the
//! ARM ARM field layout and were verified by Capstone
//! disassembly, as recorded in emit_arm64.zig.

const std = @import("std");
const core = @import("emit_arm64.zig");
const module = @import("../module.zig");
const types = @import("../types.zig");

const Arm64Encoder = core.Arm64Encoder;
const reg_acc = core.reg_acc;
const reg_rhs = core.reg_rhs;
const reg_scr = core.reg_scr;
const reg_vmctx = core.reg_vmctx;
const off_mem_base = core.off_mem_base;
const off_mem_size = core.off_mem_size;
const off_globals = core.off_globals;
const off_grow_fn = core.off_grow_fn;
const off_tls_base = core.off_tls_base;
const emitPush = core.emitPush;
const emitPop = core.emitPop;
const patchB26 = core.patchB26;
const patchImm19 = core.patchImm19;
const emitB = core.emitB;
const emitBCond = core.emitBCond;
const emitCbz = core.emitCbz;
const emitTrapBlock = core.emitTrapBlock;

// Register data-processing helpers the JIT encoder has no method
// for, assembled from the ARM ARM field layout (logical ops are the
// shifted-register forms with a zero shift; MUL is MADD with the
// addend tied to the zero register). Verified by Capstone
// disassembly.
fn emitDpReg(enc: *Arm64Encoder, base: u32, rd: u5, rn: u5, rm: u5, is64: bool) !void {
    const sf: u32 = if (is64) 0x8000_0000 else 0;
    try enc.emitWord(sf | base | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rd));
}
fn emitMulReg(enc: *Arm64Encoder, rd: u5, rn: u5, rm: u5, is64: bool) !void {
    try emitDpReg(enc, 0x1B00_7C00, rd, rn, rm, is64); // MADD rd, rn, rm, XZR
}
fn emitAndReg(enc: *Arm64Encoder, rd: u5, rn: u5, rm: u5, is64: bool) !void {
    try emitDpReg(enc, 0x0A00_0000, rd, rn, rm, is64); // AND rd, rn, rm
}
fn emitOrrReg(enc: *Arm64Encoder, rd: u5, rn: u5, rm: u5, is64: bool) !void {
    try emitDpReg(enc, 0x2A00_0000, rd, rn, rm, is64); // ORR rd, rn, rm
}
fn emitEorReg(enc: *Arm64Encoder, rd: u5, rn: u5, rm: u5, is64: bool) !void {
    try emitDpReg(enc, 0x4A00_0000, rd, rn, rm, is64); // EOR rd, rn, rm
}
fn emitLslv(enc: *Arm64Encoder, rd: u5, rn: u5, rm: u5, is64: bool) !void {
    try emitDpReg(enc, 0x1AC0_2000, rd, rn, rm, is64); // LSLV rd, rn, rm
}
fn emitLsrv(enc: *Arm64Encoder, rd: u5, rn: u5, rm: u5, is64: bool) !void {
    try emitDpReg(enc, 0x1AC0_2400, rd, rn, rm, is64); // LSRV rd, rn, rm
}
fn emitAsrv(enc: *Arm64Encoder, rd: u5, rn: u5, rm: u5, is64: bool) !void {
    try emitDpReg(enc, 0x1AC0_2800, rd, rn, rm, is64); // ASRV rd, rn, rm
}

// --- Integer arithmetic ---

const IntBinKind = enum { add, sub, mul, and_, or_, xor, shl, shr_s, shr_u, rotl, rotr };

pub fn emitIntBinOp(enc: *Arm64Encoder, kind: IntBinKind, is64: bool) !void {
    try emitPop(enc, reg_rhs);
    try emitPop(enc, reg_acc);
    switch (kind) {
        .add => try enc.emitAddReg(reg_acc, reg_acc, reg_rhs, is64),
        .sub => try enc.emitSubReg(reg_acc, reg_acc, reg_rhs, is64),
        .mul => try emitMulReg(enc, reg_acc, reg_acc, reg_rhs, is64),
        .and_ => try emitAndReg(enc, reg_acc, reg_acc, reg_rhs, is64),
        .or_ => try emitOrrReg(enc, reg_acc, reg_acc, reg_rhs, is64),
        .xor => try emitEorReg(enc, reg_acc, reg_acc, reg_rhs, is64),
        .shl => try emitLslv(enc, reg_acc, reg_acc, reg_rhs, is64),
        .shr_s => try emitAsrv(enc, reg_acc, reg_acc, reg_rhs, is64),
        .shr_u => try emitLsrv(enc, reg_acc, reg_acc, reg_rhs, is64),
        .rotl => {
            // ROTL(x, n) = RORV(x, -n mod width): negate the count in
            // a scratch register, then rotate right by it.
            const sf: u32 = if (is64) 1 else 0;
            try enc.emitWord((sf << 31) | 0x4B00_03E0 | (@as(u32, reg_rhs) << 16) | reg_scr); // NEG scr, rhs
            try enc.emitWord((sf << 31) | 0x1AC0_2C00 | (@as(u32, reg_scr) << 16) | (@as(u32, reg_acc) << 5) | reg_acc); // RORV acc, acc, scr
        },
        .rotr => {
            const sf: u32 = if (is64) 1 else 0;
            try enc.emitWord((sf << 31) | 0x1AC0_2C00 | (@as(u32, reg_rhs) << 16) | (@as(u32, reg_acc) << 5) | reg_acc); // RORV acc, acc, rhs
        },
    }
    if (!is64) try enc.emitMovReg(reg_acc, reg_acc, false); // zero-extend i32 results
    try emitPush(enc, reg_acc);
}

const DivRemKind = enum { div_s, div_u, rem_s, rem_u };

// Division traps mirror the interpreter exactly: divisor zero traps
// for all four ops; signed overflow (min / -1) traps for div_s and
// yields 0 for rem_s, which the saturating SDIV already produces, so
// rem_s only needs the zero check (the x86_64 emitter checks both
// because IDIV raises on overflow).
pub fn emitDivRem(enc: *Arm64Encoder, kind: DivRemKind, is64: bool) !void {
    try emitPop(enc, reg_rhs);
    try emitPop(enc, reg_acc);
    var patches: [2]usize = undefined;
    var n: usize = 0;
    patches[n] = try emitCbz(enc, reg_rhs, is64);
    n += 1;
    if (kind == .div_s) {
        if (is64) {
            try enc.emitMovImm(reg_scr, std.math.minInt(i64), true);
        } else {
            try enc.emitMovImm(reg_scr, std.math.minInt(i32), false);
        }
        try enc.emitCmpReg(reg_acc, reg_scr, is64);
        const not_min = try emitBCond(enc, 1); // B.NE past the -1 test
        try enc.emitMovImm(reg_scr, -1, is64);
        try enc.emitCmpReg(reg_rhs, reg_scr, is64);
        patches[n] = try emitBCond(enc, 0); // B.EQ trap
        n += 1;
        try patchImm19(enc, not_min, enc.code.items.len);
    }
    const skip_patch = try emitB(enc);
    try emitTrapBlock(enc, patches[0..n], skip_patch);
    const sf: u32 = if (is64) 1 else 0;
    switch (kind) {
        .div_s => try enc.emitWord((sf << 31) | 0x1AC0_0C00 | (@as(u32, reg_rhs) << 16) | (@as(u32, reg_acc) << 5) | reg_acc), // SDIV
        .div_u => try enc.emitWord((sf << 31) | 0x1AC0_0800 | (@as(u32, reg_rhs) << 16) | (@as(u32, reg_acc) << 5) | reg_acc), // UDIV
        .rem_s, .rem_u => {
            const div_base: u32 = if (kind == .rem_s) 0x1AC0_0C00 else 0x1AC0_0800;
            try enc.emitWord((sf << 31) | div_base | (@as(u32, reg_rhs) << 16) | (@as(u32, reg_acc) << 5) | reg_scr); // DIV scr, acc, rhs
            // MSUB rd, rn, rm, ra computes ra - rn*rm: the remainder
            // is dividend - quotient*divisor.
            try enc.emitWord((sf << 31) | 0x1B00_8000 | (@as(u32, reg_rhs) << 16) | (@as(u32, reg_acc) << 10) | (@as(u32, reg_scr) << 5) | reg_acc); // MSUB acc, scr, rhs, acc
        },
    }
    // The 32-bit forms compute in W registers, whose writes
    // zero-extend: the slot holds exactly the wasm i32 value.
    try emitPush(enc, reg_acc);
}

pub fn emitIntUnOp(enc: *Arm64Encoder, opcode: u8, is64: bool) !void {
    try emitPop(enc, reg_acc);
    switch (opcode) {
        0x67, 0x79 => { // clz
            const base: u32 = if (is64) 0xDAC0_1000 else 0x5AC0_1000;
            try enc.emitWord(base | (@as(u32, reg_acc) << 5) | reg_acc); // CLZ acc, acc
        },
        0x68, 0x7A => { // ctz = CLZ(RBIT(x))
            const rbit: u32 = if (is64) 0xDAC0_0000 else 0x5AC0_0000;
            const clz: u32 = if (is64) 0xDAC0_1000 else 0x5AC0_1000;
            try enc.emitWord(rbit | (@as(u32, reg_acc) << 5) | reg_acc); // RBIT acc, acc
            try enc.emitWord(clz | (@as(u32, reg_acc) << 5) | reg_acc); // CLZ acc, acc
        },
        0x69, 0x7B => { // popcnt, the JIT selector's own sequence
            if (is64) {
                try enc.emitWord(0x9E67_0000); // FMOV D0, X0
            } else {
                try enc.emitWord(0x1E27_0000); // FMOV S0, W0
            }
            try enc.emitWord(0x0E20_5800); // CNT V0.8B, V0.8B
            try enc.emitWord(0x0E31_B800); // ADDV B0, V0.8B
            try enc.emitWord(0x0E01_3C00 | @as(u32, reg_acc)); // UMOV Wacc, V0.B[0]
        },
        else => unreachable,
    }
    try emitPush(enc, reg_acc);
}

// Integer comparisons: CMP + CSET with the condition code selected by
// the caller. The encoder's .cmp_* encode arms are not used (their
// immediate field is wrong; see the audit notes) -- CMP via
// emitCmpReg and a hand-assembled CSET carry the semantics.
pub fn emitIntCmp(enc: *Arm64Encoder, cond: u32, is64: bool) !void {
    try emitPop(enc, reg_rhs);
    try emitPop(enc, reg_acc);
    try enc.emitCmpReg(reg_acc, reg_rhs, is64);
    try enc.emitWord(0x9A9F_07E0 | ((cond ^ 1) << 12) | reg_acc); // CSET Xacc, inv(cond)
    try emitPush(enc, reg_acc);
}

pub fn emitEqz(enc: *Arm64Encoder, is64: bool) !void {
    try emitPop(enc, reg_acc);
    const cmp_base: u32 = if (is64) 0xF100_001F else 0x7100_001F;
    try enc.emitWord(cmp_base | (@as(u32, reg_acc) << 5)); // CMP acc, #0
    try enc.emitWord(0x9A9F_07E0 | (@as(u32, 1) << 12) | @as(u32, reg_acc)); // CSET Xacc, EQ (cond field holds EQ^1)
    try emitPush(enc, reg_acc);
}

pub fn emitSignExtend(enc: *Arm64Encoder, opcode: u8) !void {
    try emitPop(enc, reg_acc);
    const word: u32 = switch (opcode) {
        0xC0 => 0x1300_1C00, // SXTB W0, W0
        0xC1 => 0x1300_3C00, // SXTH W0, W0
        0xC2 => 0x9340_1C00, // SXTB X0, W0
        0xC3 => 0x9340_3C00, // SXTH X0, W0
        0xC4 => 0x9340_7C00, // SXTW X0, W0
        else => unreachable,
    };
    try enc.emitWord(word | (@as(u32, reg_acc) << 5) | reg_acc);
    try emitPush(enc, reg_acc);
}

// --- Float ops ---

// Move a slot's bits into FP register fp (0 is the working register).
fn fmovToFp(enc: *Arm64Encoder, fp: u32, gp: u5, is64: bool) !void {
    if (is64) {
        try enc.emitWord(0x9E67_0000 | (@as(u32, gp) << 5) | fp); // FMOV Dd, Xn
    } else {
        try enc.emitWord(0x1E27_0000 | (@as(u32, gp) << 5) | fp); // FMOV Sd, Wn
    }
}

fn fmovFromFp(enc: *Arm64Encoder, gp: u5, fp: u32, is64: bool) !void {
    if (is64) {
        try enc.emitWord(0x9E66_0000 | (fp << 5) | @as(u32, gp)); // FMOV Xn, Dn
    } else {
        try enc.emitWord(0x1E26_0000 | (fp << 5) | @as(u32, gp)); // FMOV Wn, Sd
    }
}

// Canonicalise the value in FP0: any NaN becomes the canonical quiet
// NaN, everything else passes through. FCMP against itself sets VS
// exactly when the operand is NaN (NZCV = 0011), and B.VC skips the
// replacement otherwise.
fn emitCanonicalize(enc: *Arm64Encoder, is64: bool) !void {
    if (is64) {
        try enc.emitWord(0x1E60_2000); // FCMP D0, D0
    } else {
        try enc.emitWord(0x1E20_2000); // FCMP S0, S0
    }
    const ok_patch = try emitBCond(enc, 7); // B.VC
    if (is64) {
        try enc.emitMovImm(reg_scr, @as(i64, @bitCast(@as(u64, 0x7FF8_0000_0000_0000))), true);
        try fmovToFp(enc, 0, reg_scr, true);
    } else {
        try enc.emitMovImm(reg_scr, 0x7FC0_0000, false);
        try fmovToFp(enc, 0, reg_scr, false);
    }
    try patchImm19(enc, ok_patch, enc.code.items.len);
}

const FpBinKind = enum { add, sub, mul, div, min, max };

pub fn emitFpBinOp(enc: *Arm64Encoder, kind: FpBinKind, is64: bool) !void {
    try emitPop(enc, reg_rhs);
    try emitPop(enc, reg_acc);
    try fmovToFp(enc, 0, reg_acc, is64);
    try fmovToFp(enc, 1, reg_rhs, is64);
    const ty: u32 = if (is64) 1 else 0;
    switch (kind) {
        .add => try enc.emitWord(0x1E20_2800 | (ty << 22) | (1 << 16)), // FADD D0, D0, D1
        .sub => try enc.emitWord(0x1E20_3800 | (ty << 22) | (1 << 16)), // FSUB
        .mul => try enc.emitWord(0x1E20_0800 | (ty << 22) | (1 << 16)), // FMUL
        .div => try enc.emitWord(0x1E20_1800 | (ty << 22) | (1 << 16)), // FDIV
        .min, .max => {
            // wasm min/max propagate a canonical NaN when either
            // operand is NaN; FMIN/FMAX return the non-NaN operand
            // instead, so the NaN case is diverted first.
            if (is64) {
                try enc.emitWord(0x1E60_2000 | (1 << 16)); // FCMP D0, D1
            } else {
                try enc.emitWord(0x1E20_2000 | (1 << 16)); // FCMP S0, S1
            }
            const ok_patch = try emitBCond(enc, 7); // B.VC: neither is NaN
            if (is64) {
                try enc.emitMovImm(reg_scr, @as(i64, @bitCast(@as(u64, 0x7FF8_0000_0000_0000))), true);
                try fmovToFp(enc, 0, reg_scr, true);
            } else {
                try enc.emitMovImm(reg_scr, 0x7FC0_0000, false);
                try fmovToFp(enc, 0, reg_scr, false);
            }
            const done_patch = try emitB(enc);
            try patchImm19(enc, ok_patch, enc.code.items.len);
            const base: u32 = if (kind == .min) 0x1E20_5800 else 0x1E20_4800;
            try enc.emitWord(base | (ty << 22) | (1 << 16)); // FMIN/FMAX D0, D0, D1
            try patchB26(enc, done_patch, enc.code.items.len);
            try fmovFromFp(enc, reg_acc, 0, is64);
            try emitPush(enc, reg_acc);
            return;
        },
    }
    try emitCanonicalize(enc, is64);
    try fmovFromFp(enc, reg_acc, 0, is64);
    try emitPush(enc, reg_acc);
}

const FpUnKind = enum { abs, neg, ceil, floor, trunc, nearest, sqrt };

pub fn emitFpUnOp(enc: *Arm64Encoder, kind: FpUnKind, is64: bool) !void {
    // abs and neg are pure bit operations on the slot; the rounding
    // and root ops go through the FP unit and canonicalise NaNs.
    switch (kind) {
        .abs => {
            try emitPop(enc, reg_acc);
            if (is64) {
                try enc.emitMovImm(reg_scr, @as(i64, 0x7FFF_FFFF_FFFF_FFFF), true);
                try emitAndReg(enc, reg_acc, reg_acc, reg_scr, true);
            } else {
                try enc.emitMovImm(reg_scr, 0x7FFF_FFFF, false);
                try emitAndReg(enc, reg_acc, reg_acc, reg_scr, false);
            }
            try emitPush(enc, reg_acc);
            return;
        },
        .neg => {
            try emitPop(enc, reg_acc);
            if (is64) {
                try enc.emitMovImm(reg_scr, @as(i64, @bitCast(@as(u64, 0x8000_0000_0000_0000))), true);
                try emitEorReg(enc, reg_acc, reg_acc, reg_scr, true);
            } else {
                try enc.emitMovImm(reg_scr, @as(i64, 0x8000_0000), false);
                try emitEorReg(enc, reg_acc, reg_acc, reg_scr, false);
            }
            try emitPush(enc, reg_acc);
            return;
        },
        else => {},
    }
    try emitPop(enc, reg_acc);
    try fmovToFp(enc, 0, reg_acc, is64);
    const ty: u32 = if (is64) 1 else 0;
    const base: u32 = switch (kind) {
        .ceil => 0x1E24_C000, // FRINTP
        .floor => 0x1E25_4000, // FRINTM
        .trunc => 0x1E25_C000, // FRINTZ
        .nearest => 0x1E27_C000, // FRINTI (current mode is nearest-even)
        .sqrt => 0x1E21_C000, // FSQRT
        else => unreachable,
    };
    try enc.emitWord(base | (ty << 22)); // OP D0, D0
    try emitCanonicalize(enc, is64);
    try fmovFromFp(enc, reg_acc, 0, is64);
    try emitPush(enc, reg_acc);
}

// Float comparisons: FCMP + CSET. Condition map after FCMP (NZCV is
// the unsigned-style flag set): eq=EQ, ne=NE, lt=MI, gt=GT, le=LS
// (unordered sets C=1, Z=0, so LE would miss NaN; LS catches it),
// ge=GE. The caller passes the code.
pub fn emitFpCmp(enc: *Arm64Encoder, cond: u32, is64: bool) !void {
    try emitPop(enc, reg_rhs);
    try emitPop(enc, reg_acc);
    try fmovToFp(enc, 0, reg_acc, is64);
    try fmovToFp(enc, 1, reg_rhs, is64);
    if (is64) {
        try enc.emitWord(0x1E60_2000 | (1 << 16)); // FCMP D0, D1
    } else {
        try enc.emitWord(0x1E20_2000 | (1 << 16)); // FCMP S0, S1
    }
    try enc.emitWord(0x9A9F_07E0 | ((cond ^ 1) << 12) | reg_acc); // CSET Xacc, inv(cond)
    try emitPush(enc, reg_acc);
}

// copysign with the IEEE semantics the interpreter implements
// (magnitude of the first operand, sign of the second). The JIT
// encoder's .f_copysign word is a separate unit's defect and is not
// used here; this is the BIC/AND/ORR composition on the raw bits.
pub fn emitCopysign(enc: *Arm64Encoder, is64: bool) !void {
    try emitPop(enc, reg_rhs);
    try emitPop(enc, reg_acc);
    if (is64) {
        try enc.emitMovImm(reg_scr, @as(i64, @bitCast(@as(u64, 0x8000_0000_0000_0000))), true);
        try enc.emitWord(0x8A20_0000 | (@as(u32, reg_scr) << 16) | (@as(u32, reg_acc) << 5) | reg_acc); // BIC acc, acc, scr (clear sign)
        try enc.emitMovImm(reg_scr, @as(i64, @bitCast(@as(u64, 0x8000_0000_0000_0000))), true);
        try emitAndReg(enc, reg_rhs, reg_rhs, reg_scr, true);
        try emitOrrReg(enc, reg_acc, reg_acc, reg_rhs, true);
    } else {
        try enc.emitMovImm(reg_scr, @as(i64, 0x8000_0000), false);
        try enc.emitWord(0x0A20_0000 | (@as(u32, reg_scr) << 16) | (@as(u32, reg_acc) << 5) | reg_acc); // BIC Wacc, Wacc, Wscr
        try enc.emitMovImm(reg_scr, @as(i64, 0x8000_0000), false);
        try emitAndReg(enc, reg_rhs, reg_rhs, reg_scr, false);
        try emitOrrReg(enc, reg_acc, reg_acc, reg_rhs, false);
    }
    try emitPush(enc, reg_acc);
}

// --- Conversions ---

// Trapping float-to-int truncation. AArch64 FCVTZS/FCVTZU saturate
// instead of trapping, so the interpreter's checks run explicitly on
// the FRINTZ-rounded value, in the float domain: NaN traps (FCMP
// against itself sets VS), and the truncated value must satisfy
// min <= t < max with the exact power-of-two bounds of the target
// type. Only then does FCVTZ convert, and its saturation can no
// longer trigger.
pub fn emitTrunc(enc: *Arm64Encoder, dst64: bool, src64: bool, signed: bool) !void {
    try emitPop(enc, reg_acc);
    try fmovToFp(enc, 0, reg_acc, src64);
    if (!src64) try enc.emitWord(0x1E22_C000); // FCVT D0, S0 (widen for the checks)
    try enc.emitWord(0x1E65_C000); // FRINTZ D0, D0
    var patches: [3]usize = undefined;
    var n: usize = 0;
    try enc.emitWord(0x1E60_2000); // FCMP D0, D0
    patches[n] = try emitBCond(enc, 6); // B.VS trap (NaN)
    n += 1;
    const hi_bits: u64 = switch (@as(u8, @intFromBool(dst64)) * 2 + @as(u8, @intFromBool(signed))) {
        3 => 0x43E0_0000_0000_0000, // 2^63
        2 => 0x43F0_0000_0000_0000, // 2^64
        1 => 0x41E0_0000_0000_0000, // 2^31
        0 => 0x41F0_0000_0000_0000, // 2^32
        else => unreachable,
    };
    try enc.emitMovImm(reg_scr, @as(i64, @bitCast(hi_bits)), true);
    try fmovToFp(enc, 1, reg_scr, true);
    try enc.emitWord(0x1E60_2000 | (1 << 16)); // FCMP D0, D1
    patches[n] = try emitBCond(enc, 10); // B.GE trap (t >= max)
    n += 1;
    if (signed) {
        const lo_bits: u64 = if (dst64) 0xC3E0_0000_0000_0000 else 0xC1E0_0000_0000_0000; // -2^63 / -2^31
        try enc.emitMovImm(reg_scr, @as(i64, @bitCast(lo_bits)), true);
        try fmovToFp(enc, 1, reg_scr, true);
        try enc.emitWord(0x1E60_2000 | (1 << 16)); // FCMP D0, D1
        patches[n] = try emitBCond(enc, 4); // B.MI trap (t < min)
        n += 1;
    } else {
        try enc.emitMovImm(reg_scr, 0, true);
        try fmovToFp(enc, 1, reg_scr, true);
        try enc.emitWord(0x1E60_2000 | (1 << 16)); // FCMP D0, D1
        patches[n] = try emitBCond(enc, 4); // B.MI trap (t < 0; -0.0 compares equal)
        n += 1;
    }
    const word: u32 = switch (@as(u8, @intFromBool(dst64)) * 2 + @as(u8, @intFromBool(signed))) {
        3 => 0x9E78_0000, // FCVTZS X0, D0
        2 => 0x9E79_0000, // FCVTZU X0, D0
        1 => 0x1E78_0000, // FCVTZS W0, D0
        0 => 0x1E79_0000, // FCVTZU W0, D0
        else => unreachable,
    };
    // The FCVTZ words read D0 either way: an f32 source was widened
    // into D0 above, and an f64 source already sits there.
    const skip_patch = try emitB(enc);
    try emitTrapBlock(enc, patches[0..n], skip_patch);
    try enc.emitWord(word);
    try emitPush(enc, reg_acc);
}

// Saturating truncation: NaN becomes 0 (checked explicitly, since
// FCVTZ's own NaN result is 0 only by the architecture's default --
// the explicit check keeps the semantics derived, not assumed), and
// FCVTZ saturates to the target range natively.
pub fn emitTruncSat(enc: *Arm64Encoder, dst64: bool, src64: bool, signed: bool) !void {
    try emitPop(enc, reg_acc);
    try fmovToFp(enc, 0, reg_acc, src64);
    if (src64) {
        try enc.emitWord(0x1E60_2000); // FCMP D0, D0
    } else {
        try enc.emitWord(0x1E20_2000); // FCMP S0, S0
    }
    const ok_patch = try emitBCond(enc, 7); // B.VC: not NaN
    try enc.emitMovImm(reg_acc, 0, true);
    const done_patch = try emitB(enc);
    try patchImm19(enc, ok_patch, enc.code.items.len);
    // FCVTZS/FCVTZU with sf = integer size (bit 31) and type = float
    // size (bit 22) over the W/S base words; the D forms and the
    // X,D / W,D words were Capstone-verified, the S forms follow by
    // the same field layout.
    const base: u32 = if (signed) 0x1E38_0000 else 0x1E39_0000;
    const sat_word: u32 = base |
        (if (dst64) @as(u32, 0x8000_0000) else 0) |
        (if (src64) @as(u32, 0x0040_0000) else 0);
    try enc.emitWord(sat_word); // FCVTZ writes the integer result into X0/W0 directly
    try patchB26(enc, done_patch, enc.code.items.len);
    try emitPush(enc, reg_acc);
}

pub fn emitConvert(enc: *Arm64Encoder, dst64: bool, src64: bool, signed: bool) !void {
    try emitPop(enc, reg_acc);
    const word: u32 = switch ((@as(u8, @intFromBool(dst64)) << 3) | (@as(u8, @intFromBool(src64)) << 2) | (@as(u8, @intFromBool(signed)) << 1)) {
        0b1110 => 0x9E62_0000, // SCVTF D0, X0
        0b1100 => 0x9E63_0000, // UCVTF D0, X0
        0b1010 => 0x1E62_0000, // SCVTF D0, W0
        0b1000 => 0x1E63_0000, // UCVTF D0, W0
        0b0110 => 0x9E22_0000, // SCVTF S0, X0
        0b0100 => 0x9E23_0000, // UCVTF S0, X0
        0b0010 => 0x1E22_0000, // SCVTF S0, W0
        0b0000 => 0x1E23_0000, // UCVTF S0, W0
        else => unreachable,
    };
    try enc.emitWord(word);
    try fmovFromFp(enc, reg_acc, 0, dst64);
    try emitPush(enc, reg_acc);
}

pub fn emitDemote(enc: *Arm64Encoder) !void {
    try emitPop(enc, reg_acc);
    try fmovToFp(enc, 0, reg_acc, true);
    try enc.emitWord(0x1E62_4000); // FCVT S0, D0
    try emitCanonicalize(enc, false);
    try fmovFromFp(enc, reg_acc, 0, false);
    try emitPush(enc, reg_acc);
}

pub fn emitPromote(enc: *Arm64Encoder) !void {
    try emitPop(enc, reg_acc);
    try fmovToFp(enc, 0, reg_acc, false);
    try enc.emitWord(0x1E22_C000); // FCVT D0, S0
    try emitCanonicalize(enc, true);
    try fmovFromFp(enc, reg_acc, 0, true);
    try emitPush(enc, reg_acc);
}

// --- Memory ---
// The bounds-check sequence of the x86_64 emitter's
// emitAddressWithOffset: zero-extend the address, add the static
// offset with a carry trap, add the access size with a carry trap,
// refuse a null base, and trap when the end passes the memory size.
// The effective address is left in X0.

fn emitAddrCheck(enc: *Arm64Encoder, offset: u64, size: u64) !void {
    try emitPop(enc, reg_acc);
    try enc.emitMovReg(reg_acc, reg_acc, false); // zero-extend the address
    var patches: [4]usize = undefined;
    var n: usize = 0;
    if (offset != 0) {
        try enc.emitMovImm(reg_rhs, @intCast(offset), true);
        try enc.emitWord(0xAB01_0000); // ADDS X0, X0, X1
        patches[n] = try emitBCond(enc, 2); // B.CS trap
        n += 1;
    }
    if (size <= 4095) {
        try enc.emitWord(0xB100_0000 | (@as(u32, @intCast(size)) << 10) | reg_rhs); // ADDS X1, X0, #size
    } else {
        try enc.emitMovImm(reg_rhs, @intCast(size), true);
        try enc.emitWord(0xAB01_0001); // ADDS X1, X0, X1
    }
    patches[n] = try emitBCond(enc, 2); // B.CS trap
    n += 1;
    try enc.emitLdrOffset(reg_scr, reg_vmctx, off_mem_base, true);
    patches[n] = try emitCbz(enc, reg_scr, true); // null base traps
    n += 1;
    try enc.emitLdrOffset(3, reg_vmctx, off_mem_size, true);
    try enc.emitCmpReg(reg_rhs, 3, true);
    patches[n] = try emitBCond(enc, 8); // B.HI trap
    n += 1;
    try enc.emitAddReg(reg_acc, reg_acc, reg_scr, true);
    const done_patch = try emitB(enc);
    try emitTrapBlock(enc, patches[0..n], done_patch);
}

pub fn emitLoad(enc: *Arm64Encoder, op: u8, offset: u64) !void {
    const size: u64 = switch (op) {
        0x28, 0x2A, 0x34, 0x35 => 4,
        0x29, 0x2B => 8,
        0x2C, 0x2D, 0x30, 0x31 => 1,
        0x2E, 0x2F, 0x32, 0x33 => 2,
        else => unreachable,
    };
    try emitAddrCheck(enc, offset, size);
    switch (op) {
        0x28, 0x2A, 0x35 => try enc.emitLdrOffset(reg_acc, reg_acc, 0, false),
        0x29, 0x2B => try enc.emitLdrOffset(reg_acc, reg_acc, 0, true),
        0x2C => try enc.emitWord(0x39C0_0000), // LDRSB W0, [X0]
        0x2D, 0x31 => try enc.emitWord(0x3940_0000), // LDRB W0, [X0]
        0x2E => try enc.emitWord(0x79C0_0000), // LDRSH W0, [X0]
        0x2F, 0x33 => try enc.emitWord(0x7940_0000), // LDRH W0, [X0]
        0x30 => try enc.emitWord(0x3980_0000), // LDRSB X0, [X0]
        0x32 => try enc.emitWord(0x7980_0000), // LDRSH X0, [X0]
        0x34 => try enc.emitWord(0xB980_0000), // LDRSW X0, [X0]
        else => unreachable,
    }
    try emitPush(enc, reg_acc);
}

pub fn emitStore(enc: *Arm64Encoder, op: u8, offset: u64) !void {
    const size: u64 = switch (op) {
        0x36, 0x38, 0x3E => 4,
        0x37, 0x39 => 8,
        0x3A, 0x3C => 1,
        0x3B, 0x3D => 2,
        else => unreachable,
    };
    // The value rides in X4: the address check uses X0..X3 as scratch.
    const reg_val: u5 = 4;
    try emitPop(enc, reg_val);
    try emitAddrCheck(enc, offset, size);
    switch (op) {
        0x36, 0x38, 0x3E => try enc.emitStrOffset(reg_val, reg_acc, 0, false),
        0x37, 0x39 => try enc.emitStrOffset(reg_val, reg_acc, 0, true),
        0x3A, 0x3C => try enc.emitStrbOffset(reg_val, reg_acc, 0),
        0x3B, 0x3D => try enc.emitStrhOffset(reg_val, reg_acc, 0),
        else => unreachable,
    }
}

pub fn emitMemorySize(enc: *Arm64Encoder) !void {
    try enc.emitLdrOffset(reg_acc, reg_vmctx, off_mem_size, true);
    try enc.emitWord(0xD350_FC00); // LSR X0, X0, #16
    try emitPush(enc, reg_acc);
}

pub fn emitMemoryGrow(enc: *Arm64Encoder) !void {
    try emitPop(enc, reg_rhs); // delta in W1
    const fast_patch = try emitCbz(enc, reg_rhs, false); // delta == 0: report current size
    try enc.emitLdrOffset(16, reg_vmctx, off_grow_fn, true);
    const fail_patch = try emitCbz(enc, 16, true); // no grow helper: -1
    try enc.emitMovReg(reg_acc, reg_vmctx, true);
    try enc.emitBlr(16); // grow(vmctx, delta) -> old pages or -1
    try enc.emitWord(0x9340_7C00); // SXTW X0, W0
    const done1 = try emitB(enc);
    try patchImm19(enc, fast_patch, enc.code.items.len);
    try enc.emitLdrOffset(reg_acc, reg_vmctx, off_mem_size, true);
    try enc.emitWord(0xD350_FC00); // LSR X0, X0, #16
    const done2 = try emitB(enc);
    try patchImm19(enc, fail_patch, enc.code.items.len);
    try enc.emitMovImm(reg_acc, -1, true);
    const done_pos = enc.code.items.len;
    try patchB26(enc, done1, done_pos);
    try patchB26(enc, done2, done_pos);
    try emitPush(enc, reg_acc);
}

pub fn emitTlsBase(enc: *Arm64Encoder) !void {
    // The read resolves through the context's helper pointer, the
    // indirection memory.grow uses: the helper reads the calling
    // thread's registered block from the store bound into the
    // context, falling back to the static base. A null pointer -- a
    // hand-built context that never bound one -- reads 0, the value
    // an unbound context has.
    try enc.emitLdrOffset(16, reg_vmctx, off_tls_base, true);
    const zero_patch = try emitCbz(enc, 16, true);
    try enc.emitMovReg(reg_acc, reg_vmctx, true);
    try enc.emitBlr(16); // tls_base(vmctx) -> base
    const done_patch = try emitB(enc);
    try patchImm19(enc, zero_patch, enc.code.items.len);
    try enc.emitMovImm(reg_acc, 0, true);
    try patchB26(enc, done_patch, enc.code.items.len);
    try emitPush(enc, reg_acc);
}

// --- Globals ---
// Slots are the VmContext's i64 array in the production
// representation (the valueToRawU64 conversion the JIT path fills
// them with): i32 sign-extended to 64 bits, f32 bits zero-extended,
// i64 and f64 raw. Reads narrow back to the declared type; writes
// store the full slot in that representation.

fn globalType(mod: *const module.Module, idx: usize) !types.ValType {
    var rest = idx;
    for (mod.imports) |imp| {
        if (imp.desc == .global) {
            if (rest == 0) return imp.desc.global.val_type;
            rest -= 1;
        }
    }
    if (rest >= mod.globals.len) return error.InvalidGlobalIndex;
    return mod.globals[rest].type.val_type;
}

fn emitGlobalAddr(enc: *Arm64Encoder, idx: usize) !void {
    try enc.emitLdrOffset(reg_rhs, reg_vmctx, off_globals, true);
    const null_patch = try emitCbz(enc, reg_rhs, true);
    const done_patch = try emitB(enc);
    try emitTrapBlock(enc, &.{null_patch}, done_patch);
    _ = idx;
}

pub fn emitGlobalGet(enc: *Arm64Encoder, mod: *const module.Module, idx: usize) !void {
    const vt = try globalType(mod, idx);
    const is64 = vt == .i64 or vt == .f64;
    try emitGlobalAddr(enc, idx);
    const byte_off = std.math.mul(i64, @intCast(idx), 8) catch return error.InvalidGlobalIndex;
    try enc.emitLoadSignedOffset(reg_acc, reg_rhs, byte_off, is64);
    try emitPush(enc, reg_acc);
}

pub fn emitGlobalSet(enc: *Arm64Encoder, mod: *const module.Module, idx: usize) !void {
    const vt = try globalType(mod, idx);
    try emitPop(enc, reg_acc);
    try emitGlobalAddr(enc, idx);
    if (vt == .i32) {
        // The stack holds the i32 zero-extended; the slot holds it
        // sign-extended (see the section comment).
        try enc.emitWord(0x9340_7C00 | (@as(u32, reg_acc) << 5) | @as(u32, reg_acc)); // SXTW acc, acc
    }
    const byte_off = std.math.mul(i64, @intCast(idx), 8) catch return error.InvalidGlobalIndex;
    try enc.emitStoreSignedOffset(reg_acc, reg_rhs, byte_off, true);
}
