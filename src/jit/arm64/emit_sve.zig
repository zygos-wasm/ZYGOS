const std = @import("std");

/// SVE Element Width Specifier
pub const SveElemSize = enum(u2) {
    b = 0,
    h = 1,
    s = 2,
    d = 3,
};

/// SVE Predicate Initialization Pattern Specifier
pub const SvePredPattern = enum(u5) {
    pow2 = 0,
    vl1 = 1,
    vl2 = 2,
    vl3 = 3,
    vl4 = 4,
    vl5 = 5,
    vl6 = 6,
    vl7 = 7,
    vl8 = 8,
    vl16 = 9,
    vl32 = 10,
    vl64 = 11,
    vl128 = 12,
    vl256 = 13,
    mul4 = 29,
    mul3 = 30,
    all = 31,
};

/// SVE Vector Move: ORR Zd.D, Zn.D, Zn.D
pub fn emitSveMov(encoder: anytype, zd: u5, zn: u5) !void {
    const word: u32 = 0x04603000 | (@as(u32, zn) << 16) | (@as(u32, zn) << 5) | @as(u32, zd);
    try encoder.emitWord(word);
}

/// SVE Predicated Vector Add: ADD Zdn.T, Pg/M, Zdn.T, Zm.T (pg: P0-P7)
pub fn emitSveAddPred(encoder: anytype, size: SveElemSize, zdn: u5, pg: u3, zm: u5) !void {
    const word: u32 = 0x04000000 |
        (@as(u32, @backingInt(size)) << 22) |
        (@as(u32, pg) << 10) |
        (@as(u32, zm) << 5) |
        @as(u32, zdn);
    try encoder.emitWord(word);
}

/// SVE Unpredicated Vector Add: ADD Zd.T, Zn.T, Zm.T
pub fn emitSveAddUnpred(encoder: anytype, size: SveElemSize, zd: u5, zn: u5, zm: u5) !void {
    const word: u32 = 0x04200000 |
        (@as(u32, @backingInt(size)) << 22) |
        (@as(u32, zm) << 16) |
        (@as(u32, zn) << 5) |
        @as(u32, zd);
    try encoder.emitWord(word);
}

/// SVE Predicated Vector Multiply: MUL Zdn.T, Pg/M, Zdn.T, Zm.T (pg: P0-P7)
pub fn emitSveMulPred(encoder: anytype, size: SveElemSize, zdn: u5, pg: u3, zm: u5) !void {
    const word: u32 = 0x04100000 |
        (@as(u32, @backingInt(size)) << 22) |
        (@as(u32, pg) << 10) |
        (@as(u32, zm) << 5) |
        @as(u32, zdn);
    try encoder.emitWord(word);
}

/// SVE Predicate Initialize: PTRUE Pd.T, pattern (pd: P0-P15)
pub fn emitSvePtrue(encoder: anytype, size: SveElemSize, pd: u4, pattern: SvePredPattern) !void {
    const word: u32 = 0x2518E000 |
        (@as(u32, @backingInt(size)) << 22) |
        (@as(u32, @backingInt(pattern)) << 5) |
        @as(u32, pd);
    try encoder.emitWord(word);
}

/// SVE Scalar While Less-Than Predicate Loop Control: WHILELT Pd.T, Rn, Rm (pd: P0-P15)
pub fn emitSveWhilelt(encoder: anytype, size: SveElemSize, pd: u4, rn: u5, rm: u5, is64: bool) !void {
    const word: u32 = 0x25200400 |
        (@as(u32, @backingInt(size)) << 22) |
        (@as(u32, rm) << 16) |
        (@as(u32, if (is64) 1 else 0) << 12) |
        (@as(u32, rn) << 5) |
        @as(u32, pd);
    try encoder.emitWord(word);
}

/// ARMv8.2-A NEON Signed Dot Product: SDOT Vd.4S, Vn.16B, Vm.16B
pub fn emitNeonSdot(encoder: anytype, rd: u5, rn: u5, rm: u5) !void {
    const word: u32 = 0x4E809400 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rd);
    try encoder.emitWord(word);
}

/// ARMv8.2-A NEON Unsigned Dot Product: UDOT Vd.4S, Vn.16B, Vm.16B
pub fn emitNeonUdot(encoder: anytype, rd: u5, rn: u5, rm: u5) !void {
    const word: u32 = 0x6E809400 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rd);
    try encoder.emitWord(word);
}

/// ARM64 SVE Signed Dot Product: SDOT Zd.S, Zn.B, Zm.B
pub fn emitSveSdot(encoder: anytype, zd: u5, zn: u5, zm: u5) !void {
    const word: u32 = 0x44800000 | (@as(u32, zm) << 16) | (@as(u32, zn) << 5) | @as(u32, zd);
    try encoder.emitWord(word);
}

/// ARM64 SVE Unsigned Dot Product: UDOT Zd.S, Zn.B, Zm.B
pub fn emitSveUdot(encoder: anytype, zd: u5, zn: u5, zm: u5) !void {
    const word: u32 = 0x44800400 | (@as(u32, zm) << 16) | (@as(u32, zn) << 5) | @as(u32, zd);
    try encoder.emitWord(word);
}

/// ARMv9 SME/SME2 Streaming Mode & ZA Storage State Toggle Specifier
pub const SmeMode = enum { all, sm, za };

/// ARMv9 SME `SMSTART` (all=0xD503477F, sm=0xD503437F, za=0xD503457F)
pub fn emitSmstart(encoder: anytype, mode: SmeMode) !void {
    const word: u32 = switch (mode) {
        .all => 0xD503477F,
        .sm => 0xD503437F,
        .za => 0xD503457F,
    };
    try encoder.emitWord(word);
}

/// ARMv9 SME `SMSTOP` (all=0xD503467F, sm=0xD503427F, za=0xD503447F)
pub fn emitSmstop(encoder: anytype, mode: SmeMode) !void {
    const word: u32 = switch (mode) {
        .all => 0xD503467F,
        .sm => 0xD503427F,
        .za => 0xD503447F,
    };
    try encoder.emitWord(word);
}

/// ARMv9 SME `ZERO {mask}` (`0xFF` zeros all ZA matrix tiles: `0xC00800FF`)
pub fn emitSmeZeroZa(encoder: anytype, tile_mask: u8) !void {
    try encoder.emitWord(0xC0080000 | @as(u32, tile_mask));
}

/// ARMv9 SME FP32 Matrix Outer Product & Accumulate: `FMOPA ZAda.S, Pn/M, Pm/M, Zn.S, Zm.S`
pub fn emitSmeFmopa(encoder: anytype, zda: u2, pn: u3, pm: u3, zn: u5, zm: u5) !void {
    const word: u32 = 0x80800000 |
        (@as(u32, zm) << 16) |
        (@as(u32, pm) << 13) |
        (@as(u32, pn) << 10) |
        (@as(u32, zn) << 5) |
        @as(u32, zda);
    try encoder.emitWord(word);
}

/// ARMv9 SME2 1-bit Binary Neural Net Outer Product & Accumulate: `BMOPA ZAda.S, Pn/M, Pm/M, Zn.S, Zm.S`
pub fn emitSme2Bmopa(encoder: anytype, zda: u2, pn: u3, pm: u3, zn: u5, zm: u5) !void {
    const word: u32 = 0x80800008 |
        (@as(u32, zm) << 16) |
        (@as(u32, pm) << 13) |
        (@as(u32, pn) << 10) |
        (@as(u32, zn) << 5) |
        @as(u32, zda);
    try encoder.emitWord(word);
}

/// ARMv9 SME Move ZA 32-bit Tile Slice to SVE Vector: `MOVA Zd.S, Pg/M, ZAn{H/V}.S[W{12+rv}, imm]`
pub fn emitSmeMovaTileToVec(encoder: anytype, zd: u5, pg: u3, vertical: bool, rv: u2, zan: u2, imm: u2) !void {
    const word: u32 = 0xC0820000 |
        (@as(u32, @intFromBool(vertical)) << 15) |
        (@as(u32, rv) << 13) |
        (@as(u32, pg) << 10) |
        (@as(u32, zan) << 7) |
        (@as(u32, imm) << 5) |
        @as(u32, zd);
    try encoder.emitWord(word);
}

/// ARMv9 SME Move SVE Vector to ZA 32-bit Tile Slice: `MOVA ZAn{H/V}.S[W{12+rv}, imm], Pg/M, Zn.S`
pub fn emitSmeMovaVecToTile(encoder: anytype, zan: u2, vertical: bool, rv: u2, imm: u2, pg: u3, zn: u5) !void {
    const word: u32 = 0xC0800000 |
        (@as(u32, @intFromBool(vertical)) << 15) |
        (@as(u32, rv) << 13) |
        (@as(u32, pg) << 10) |
        (@as(u32, zn) << 5) |
        (@as(u32, zan) << 2) |
        @as(u32, imm);
    try encoder.emitWord(word);
}
