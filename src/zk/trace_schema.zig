const std = @import("std");
const gl = @import("goldilocks.zig");
const pvk = @import("wasm_program_vk.zig");

pub const Fp = gl.Fp;
pub const Fp2 = gl.Fp2;

pub const BUS_ROM: u64 = 1;
pub const BUS_MEMORY: u64 = 2;
pub const BUS_ALUBIT: u64 = 3;
pub const BUS_LOOKUP_U8: u64 = 4;
pub const BUS_LOOKUP_AND: u64 = 5;
pub const BUS_LOOKUP_OR: u64 = 6;
pub const BUS_LOOKUP_XOR: u64 = 7;
pub const BUS_LOOKUP_POW2: u64 = 8;
pub const BUS_LOOKUP_POP8: u64 = 9;

pub const LOOKUP_DOMAIN_LEN: usize = 256;
pub const FRI_BLOWUP: usize = 16;
pub const NUM_OP_CLASSES: usize = 15;
pub const NUM_MICRO_OPS: usize = 4;

pub const NUM_CPU_COLS: usize = 212;
pub const CpuCol = struct {
    pub const SEL_REAL: usize = 0;
    pub const MICRO_OP: usize = 1;
    pub const MICRO_IDX: usize = 2;
    pub const MICRO_LIMIT: usize = 3;
    pub const CLK: usize = 4;
    pub const PC: usize = 5;
    pub const SP: usize = 6;
    pub const FP: usize = 7;
    pub const BD: usize = 8;
    pub const MEM_PAGES: usize = 9;
    pub const EA: usize = 10;
    pub const OUT0: usize = 11;
    pub const OUT1: usize = 12;
    pub const OUT2: usize = 13;
    pub const OUT3: usize = 14;
    pub const ACC0: usize = 15;
    pub const ACC1: usize = 16;
    pub const ACC2: usize = 17;
    pub const ACC3: usize = 18;
    pub const HALTED_HERE: usize = 19;

    pub const CASE_IDX: usize = 20;
    pub const OPCODE: usize = 21;
    pub const OP_CLASS: usize = 22;
    pub const SUB_OP: usize = 23;
    pub const IS_64: usize = 24;
    pub const IS_SIGNED: usize = 25;
    pub const IMM0: usize = 26;
    pub const IMM1: usize = 27;
    pub const IMM2: usize = 28;
    pub const IMM3: usize = 29;
    pub const FALLTHROUGH_PC: usize = 30;
    pub const TARGET_PC: usize = 31;
    pub const TARGET_DEPTH: usize = 32;
    pub const ARITY: usize = 33;
    pub const CALLEE_PARAMS: usize = 34;
    pub const CALLEE_LOCALS: usize = 35;
    pub const IS_FUNC_EXIT: usize = 36;

    pub const DST0: usize = 37;
    pub const DST1: usize = 38;
    pub const DST2: usize = 39;
    pub const DST3: usize = 40;

    pub const R0_EN: usize = 41;
    pub const R1_EN: usize = 48;
    pub const R2_EN: usize = 55;
    pub const R3_EN: usize = 62;
    pub const W0_EN: usize = 69;
    pub const W1_EN: usize = 76;

    pub const ALU_Q0: usize = 83;
    pub const ALU_R0: usize = 87;
    pub const CMP_DIFF0: usize = 91;
    pub const MUL_K_LO0: usize = 95;
    pub const MUL_K_HI0: usize = 99;
    pub const ALU_CARRY0: usize = 103;
    pub const EQ_FLAG: usize = 107;
    pub const LT_FLAG: usize = 108;
    pub const SIGN_A: usize = 109;
    pub const SIGN_X: usize = 110;
    pub const POW2_S: usize = 111;
    pub const SHIFT_QTOP: usize = 112;
    pub const IS_DEFAULT_BR: usize = 113;
    pub const INV_LO: usize = 114;
    pub const INV_HI: usize = 115;
    pub const INV_NZ_X: usize = 116;

    pub const DST_BYTES0: usize = 117;
    pub const CMP_BYTES0: usize = 125;
    pub const Q_BYTES0: usize = 133;
    pub const R_BYTES0: usize = 141;
    pub const MUL_K_BYTES0: usize = 149;
    pub const SIGN_BYTES0: usize = 157;
    pub const SHIFT_BYTES0: usize = 163;
    pub const ACC_BYTES0: usize = 167;

    pub const SEL_CLS0: usize = 175;
    pub const SEL_MICRO0: usize = 190;
    pub const EN_POW2: usize = 194;
    pub const EN_BIT_LO: usize = 195;
    pub const EN_BIT_HI: usize = 196;
    pub const EN_CMP_BYTES: usize = 197;
    pub const EN_Q_BYTES: usize = 198;
    pub const EN_R_BYTES: usize = 199;
    pub const EN_MUL_K: usize = 200;
    pub const EN_SIGN_A: usize = 201;
    pub const EN_SIGN_X: usize = 202;
    pub const EN_SHIFT_BYTES: usize = 203;
    pub const EN_SHIFT_I32: usize = 204;
    pub const EN_ACC_BYTES: usize = 205;
    pub const IS_BRANCH_TAKEN: usize = 206;
    pub const IS_FINAL_MICRO: usize = 207;
    pub const POW2_P0: usize = 208;
    pub const POW2_P1: usize = 209;
    pub const POW2_P2: usize = 210;
    pub const POW2_P3: usize = 211;

    pub fn readPort(idx: usize) PortCols {
        return portAt(R0_EN + idx * 7);
    }

    pub fn writePort(idx: usize) PortCols {
        return portAt(W0_EN + idx * 7);
    }
};

pub const PortCols = struct {
    en: usize,
    space: usize,
    addr: usize,
    l0: usize,
    l1: usize,
    l2: usize,
    l3: usize,
};

fn portAt(base: usize) PortCols {
    return .{
        .en = base,
        .space = base + 1,
        .addr = base + 2,
        .l0 = base + 3,
        .l1 = base + 4,
        .l2 = base + 5,
        .l3 = base + 6,
    };
}

pub const NUM_MEM_COLS: usize = 18;
pub const MemCol = struct {
    pub const SEL: usize = 0;
    pub const SPACE: usize = 1;
    pub const ADDR: usize = 2;
    pub const MCLK: usize = 3;
    pub const IS_WRITE: usize = 4;
    pub const L0: usize = 5;
    pub const L1: usize = 6;
    pub const L2: usize = 7;
    pub const L3: usize = 8;
    pub const EQ_SPACE: usize = 9;
    pub const EQ_ADDR: usize = 10;
    pub const DIFF_L0: usize = 11;
    pub const DIFF_L1: usize = 12;
    pub const DIFF_B0: usize = 13;
    pub const DIFF_B1: usize = 14;
    pub const DIFF_B2: usize = 15;
    pub const DIFF_B3: usize = 16;
    pub const IS_NEW_READ: usize = 17;
};

pub const NUM_BIT_COLS: usize = 18;
pub const BitCol = struct {
    pub const SEL: usize = 0;
    pub const MULT: usize = 1;
    pub const SUB_OP: usize = 2;
    pub const A: usize = 3;
    pub const B: usize = 4;
    pub const D: usize = 5;
    pub const AN0: usize = 6;
    pub const BN0: usize = 10;
    pub const RN0: usize = 14;
};

pub const NUM_ROM_MULT_COLS: usize = 1;
pub const NUM_LOOKUP_CONST_COLS: usize = 12;
pub const LookupConstCol = struct {
    pub const K: usize = 0;
    pub const A4: usize = 1;
    pub const B4: usize = 2;
    pub const AND4: usize = 3;
    pub const OR4: usize = 4;
    pub const XOR4: usize = 5;
    pub const POW2_SEL: usize = 6;
    pub const POW2_L0: usize = 7;
    pub const POW2_L1: usize = 8;
    pub const POW2_L2: usize = 9;
    pub const POW2_L3: usize = 10;
    pub const POPCNT8: usize = 11;
};

pub const NUM_LOOKUP_MULT_COLS: usize = 6;
pub const LookupMultCol = struct {
    pub const U8: usize = 0;
    pub const AND: usize = 1;
    pub const OR: usize = 2;
    pub const XOR: usize = 3;
    pub const POW2: usize = 4;
    pub const POPCNT: usize = 5;
};

pub const NUM_EXEC_MAIN_COLS: usize = NUM_CPU_COLS + NUM_MEM_COLS + NUM_BIT_COLS;
pub const NUM_CPU_AUX_COLS: usize = 19;
pub const NUM_MEM_AUX_COLS: usize = 2;
pub const NUM_BIT_AUX_COLS: usize = 2;
pub const NUM_EXEC_AUX_COLS: usize = NUM_CPU_AUX_COLS + NUM_MEM_AUX_COLS + NUM_BIT_AUX_COLS;
pub const NUM_ROM_AUX_COLS: usize = 1;
pub const NUM_INIT_AUX_COLS: usize = 1;
pub const NUM_LOOKUP_AUX_COLS: usize = 2;

pub const LookupTableData = struct {
    cols: [NUM_LOOKUP_CONST_COLS][]Fp,
    root: gl.Hash,

    pub fn build(allocator: std.mem.Allocator) !LookupTableData {
        var cols: [NUM_LOOKUP_CONST_COLS][]Fp = undefined;
        var ldes: [NUM_LOOKUP_CONST_COLS][]Fp = undefined;
        var built_c: usize = 0;
        var built_l: usize = 0;
        errdefer {
            for (cols[0..built_c]) |c| allocator.free(c);
            for (ldes[0..built_l]) |l| allocator.free(l);
        }
        for (0..NUM_LOOKUP_CONST_COLS) |ci| {
            cols[ci] = try allocator.alloc(Fp, LOOKUP_DOMAIN_LEN);
            built_c += 1;
        }
        for (0..LOOKUP_DOMAIN_LEN) |k| {
            const a4: u64 = k & 0x0F;
            const b4: u64 = (k >> 4) & 0x0F;
            cols[LookupConstCol.K][k] = Fp.init(k);
            cols[LookupConstCol.A4][k] = Fp.init(a4);
            cols[LookupConstCol.B4][k] = Fp.init(b4);
            cols[LookupConstCol.AND4][k] = Fp.init(a4 & b4);
            cols[LookupConstCol.OR4][k] = Fp.init(a4 | b4);
            cols[LookupConstCol.XOR4][k] = Fp.init(a4 ^ b4);
            const p_sel = k < 64;
            cols[LookupConstCol.POW2_SEL][k] = if (p_sel) Fp.ONE else Fp.ZERO;
            const pv: u64 = if (p_sel) @as(u64, 1) << @intCast(k) else 0;
            const pl = pvk.u64ToLimbs(pv);
            cols[LookupConstCol.POW2_L0][k] = pl[0];
            cols[LookupConstCol.POW2_L1][k] = pl[1];
            cols[LookupConstCol.POW2_L2][k] = pl[2];
            cols[LookupConstCol.POW2_L3][k] = pl[3];
            cols[LookupConstCol.POPCNT8][k] = Fp.init(@popCount(@as(u8, @intCast(k))));
        }
        const shift = Fp.init(gl.GENERATOR);
        for (0..NUM_LOOKUP_CONST_COLS) |ci| {
            ldes[ci] = try gl.extendCosetLde(allocator, cols[ci], FRI_BLOWUP, shift);
            built_l += 1;
        }
        defer for (ldes) |l| allocator.free(l);
        var tree = try gl.MerkleTree.buildPairedFromRowSlices(allocator, &ldes, LOOKUP_DOMAIN_LEN * FRI_BLOWUP);
        defer tree.deinit(allocator);
        return .{ .cols = cols, .root = tree.root() };
    }

    pub fn deinit(self: *LookupTableData, allocator: std.mem.Allocator) void {
        for (self.cols) |c| allocator.free(c);
    }
};

pub fn fingerprintTuple(alpha: Fp2, items: []const Fp2) Fp2 {
    var acc = Fp2.ZERO;
    var i = items.len;
    while (i > 0) {
        i -= 1;
        acc = Fp2.add(Fp2.mul(acc, alpha), items[i]);
    }
    return acc;
}

pub fn evalMemTuple(alpha: Fp2, space: Fp2, addr: Fp2, mclk: Fp2, is_write: Fp2, l0: Fp2, l1: Fp2, l2: Fp2, l3: Fp2) Fp2 {
    return fingerprintTuple(alpha, &.{ Fp2.fromFp(Fp.init(BUS_MEMORY)), space, addr, mclk, is_write, l0, l1, l2, l3 });
}

pub fn evalRomTuple(alpha: Fp2, fields: [19]Fp2) Fp2 {
    var buf: [20]Fp2 = undefined;
    buf[0] = Fp2.fromFp(Fp.init(BUS_ROM));
    @memcpy(buf[1..], &fields);
    return fingerprintTuple(alpha, &buf);
}

pub fn evalBitTuple(alpha: Fp2, sub_op: Fp2, a: Fp2, b: Fp2, d: Fp2) Fp2 {
    return fingerprintTuple(alpha, &.{ Fp2.fromFp(Fp.init(BUS_ALUBIT)), sub_op, a, b, d });
}

pub fn evalU8Tuple(alpha: Fp2, byte_val: Fp2) Fp2 {
    return Fp2.add(Fp2.fromFp(Fp.init(BUS_LOOKUP_U8)), Fp2.mul(alpha, byte_val));
}

pub fn evalNibTuple(alpha: Fp2, bus_id: Fp2, a4: Fp2, b4: Fp2, r4: Fp2) Fp2 {
    return fingerprintTuple(alpha, &.{ bus_id, a4, b4, r4 });
}

pub fn evalPow2Tuple(alpha: Fp2, s: Fp2, p0: Fp2, p1: Fp2, p2: Fp2, p3: Fp2) Fp2 {
    return fingerprintTuple(alpha, &.{ Fp2.fromFp(Fp.init(BUS_LOOKUP_POW2)), s, p0, p1, p2, p3 });
}

pub fn evalPop8Tuple(alpha: Fp2, byte_val: Fp2, pop_val: Fp2) Fp2 {
    return fingerprintTuple(alpha, &.{ Fp2.fromFp(Fp.init(BUS_LOOKUP_POP8)), byte_val, pop_val });
}

test "lookup table constant root is deterministic and tuple fingerprint avoids bus collisions" {
    const alloc = std.testing.allocator;
    var t1 = try LookupTableData.build(alloc);
    defer t1.deinit(alloc);
    var t2 = try LookupTableData.build(alloc);
    defer t2.deinit(alloc);
    try std.testing.expectEqualSlices(u8, &t1.root, &t2.root);
    try std.testing.expectEqual(@as(u64, 1), t1.cols[LookupConstCol.POW2_L1][16].val);

    const alpha = Fp2.init(Fp.init(17), Fp.init(29));
    const u8_t = evalU8Tuple(alpha, Fp2.fromFp(Fp.init(42)));
    const mem_t = evalMemTuple(alpha, Fp2.fromFp(Fp.init(42)), Fp2.ZERO, Fp2.ZERO, Fp2.ZERO, Fp2.ZERO, Fp2.ZERO, Fp2.ZERO, Fp2.ZERO);
    try std.testing.expect(!u8_t.eql(mem_t));
}
