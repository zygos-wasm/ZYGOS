const std = @import("std");
const pvk = @import("wasm_program_vk.zig");
const aw = @import("alu_witness.zig");
const schema = @import("trace_schema.zig");

pub const Fp = schema.Fp;

pub fn incU8(lookup_mult: *[schema.NUM_LOOKUP_MULT_COLS][]Fp, byte_val: u64) void {
    lookup_mult[schema.LookupMultCol.U8][@intCast(byte_val)].val += 1;
}

pub fn writeLimbBytes(
    cols: *[schema.NUM_EXEC_MAIN_COLS][]Fp,
    row: usize,
    base_col: usize,
    limbs: [4]u16,
    en: bool,
    lookup_mult: *[schema.NUM_LOOKUP_MULT_COLS][]Fp,
) void {
    for (0..4) |i| {
        const lo: u64 = limbs[i] & 0xFF;
        const hi: u64 = (limbs[i] >> 8) & 0xFF;
        cols[base_col + i * 2][row] = Fp.init(lo);
        cols[base_col + i * 2 + 1][row] = Fp.init(hi);
        if (en) {
            incU8(lookup_mult, lo);
            incU8(lookup_mult, hi);
        }
    }
}

pub fn encodeSignBytes(
    cols: *[schema.NUM_EXEC_MAIN_COLS][]Fp,
    r: usize,
    sign_col: usize,
    bytes_col: usize,
    top_limb: u16,
    en: bool,
    lookup_mult: *[schema.NUM_LOOKUP_MULT_COLS][]Fp,
) u8 {
    const sign: u8 = @intCast((top_limb >> 15) & 1);
    if (!en) return sign;
    cols[sign_col][r] = Fp.init(sign);
    const lo: u64 = top_limb & 0xFF;
    const r7: u64 = (top_limb >> 8) & 0x7F;
    cols[bytes_col][r] = Fp.init(lo);
    cols[bytes_col + 1][r] = Fp.init(r7);
    cols[bytes_col + 2][r] = Fp.init(r7 + 128);
    incU8(lookup_mult, lo);
    incU8(lookup_mult, r7);
    incU8(lookup_mult, r7 + 128);
    return sign;
}

fn populateDivWitness(
    cols: *[schema.NUM_EXEC_MAIN_COLS][]Fp,
    r: usize,
    ev: aw.CpuStepEvent,
    sub_op: u8,
    is_64: bool,
    is_signed: bool,
    sign_a: u8,
    sign_x: u8,
    lookup_mult: *[schema.NUM_LOOKUP_MULT_COLS][]Fp,
    k_lo: *[4]u16,
    k_hi: *[4]u8,
) void {
    const c = schema.CpuCol;
    const mask: u64 = if (is_64) 0xFFFF_FFFF_FFFF_FFFF else 0xFFFFFFFF;
    const xval = aw.u16LimbsToU64(ev.reads[1].limbs) & mask;
    const neg_a = is_signed and sign_a == 1;
    const neg_x = is_signed and sign_x == 1;
    const div_abs_x = aw.u64ToU16Limbs(if (neg_x) (0 -% xval) & mask else xval);
    for (0..4) |i| cols[c.ACC0 + i][r] = Fp.init(div_abs_x[i]);
    writeLimbBytes(cols, r, c.ACC_BYTES0, div_abs_x, true, lookup_mult);

    const c0_in: u64 = if (neg_x) (@as(u64, div_abs_x[0]) + (@as(u64, div_abs_x[1]) << 16) + ev.reads[1].limbs[0] + (@as(u64, ev.reads[1].limbs[1]) << 16)) >> 32 else 0;
    const c1_in: u64 = if (neg_x and is_64) (@as(u64, div_abs_x[2]) + (@as(u64, div_abs_x[3]) << 16) + ev.reads[1].limbs[2] + (@as(u64, ev.reads[1].limbs[3]) << 16) + c0_in) >> 32 else 0;
    cols[c.ALU_CARRY0][r] = Fp.init(c0_in);
    cols[c.ALU_CARRY0 + 1][r] = Fp.init(c1_in);
    const lim: usize = if (is_64) 4 else 2;
    var k: u64 = 0;
    k_lo.* = .{ 0, 0, 0, 0 };
    k_hi.* = .{ 0, 0, 0, 0 };
    for (0..lim) |col| {
        var sum: u64 = k + ev.alu_r[col];
        for (0..col + 1) |i| sum += @as(u64, ev.alu_q[i]) * @as(u64, div_abs_x[col - i]);
        k = if (neg_a) (sum + ev.reads[0].limbs[col]) >> 16 else (sum - ev.reads[0].limbs[col]) >> 16;
        k_lo[col] = @intCast(k & 0xFFFF);
        k_hi[col] = @intCast(k >> 16);
        cols[c.MUL_K_LO0 + col][r] = Fp.init(k_lo[col]);
        cols[c.MUL_K_HI0 + col][r] = Fp.init(k_hi[col]);
    }
    const neg_out = (sub_op < 2 and neg_a != neg_x) or (sub_op >= 2 and neg_a);
    const raw_l = if (sub_op >= 2) ev.alu_r else ev.alu_q;
    const c2_out: u64 = if (neg_out) (@as(u64, ev.dst[0]) + (@as(u64, ev.dst[1]) << 16) + raw_l[0] + (@as(u64, raw_l[1]) << 16)) >> 32 else 0;
    const c3_out: u64 = if (neg_out and is_64) (@as(u64, ev.dst[2]) + (@as(u64, ev.dst[3]) << 16) + raw_l[2] + (@as(u64, raw_l[3]) << 16) + c2_out) >> 32 else 0;
    cols[c.ALU_CARRY0 + 2][r] = Fp.init(c2_out);
    cols[c.ALU_CARRY0 + 3][r] = Fp.init(c3_out);
    const div_s_ovf = sub_op == 0 and sign_a == 1 and sign_x == 1;
    cols[c.EQ_FLAG][r] = if (neg_out) Fp.ONE else Fp.ZERO;
    cols[c.LT_FLAG][r] = if (div_s_ovf) Fp.ONE else Fp.ZERO;
    const top_q = if (is_64) ev.alu_q[3] else ev.alu_q[1];
    cols[c.INV_LO][r] = if (div_s_ovf) Fp.inv(Fp.sub(Fp.init(top_q), Fp.init(32768))) else Fp.ZERO;
}

fn populateShiftCarryWitness(
    cols: *[schema.NUM_EXEC_MAIN_COLS][]Fp,
    r: usize,
    ev: aw.CpuStepEvent,
    is_64: bool,
    is_signed: bool,
    sign_a: u8,
    k_lo: *[4]u16,
    k_hi: *[4]u8,
) void {
    const c = schema.CpuCol;
    const is_neg = is_signed and sign_a == 1;
    cols[c.LT_FLAG][r] = if (is_neg) Fp.ONE else Fp.ZERO;
    const p_limbs = [4]u16{
        @intCast(cols[c.POW2_P0][r].val),
        @intCast(cols[c.POW2_P1][r].val),
        @intCast(cols[c.POW2_P2][r].val),
        @intCast(cols[c.POW2_P3][r].val),
    };
    const lim: usize = if (is_64) 4 else 2;
    var k: u64 = 0;
    k_lo.* = .{ 0, 0, 0, 0 };
    k_hi.* = .{ 0, 0, 0, 0 };
    for (0..lim) |col| {
        const in_u: u64 = if (is_neg) 65535 - ev.reads[0].limbs[col] else ev.reads[0].limbs[col];
        var sum: u64 = k + ev.alu_r[col];
        for (0..col + 1) |i| sum += @as(u64, ev.alu_q[i]) * @as(u64, p_limbs[col - i]);
        k = (sum - in_u) >> 16;
        k_lo[col] = @intCast(k & 0xFFFF);
        k_hi[col] = @intCast(k >> 16);
        cols[c.MUL_K_LO0 + col][r] = Fp.init(k_lo[col]);
        cols[c.MUL_K_HI0 + col][r] = Fp.init(k_hi[col]);
    }
}

pub fn populateClassSpecificWitness(
    cols: *[schema.NUM_EXEC_MAIN_COLS][]Fp,
    r: usize,
    ev: aw.CpuStepEvent,
    rom: pvk.RomRow,
    op_cls: pvk.OpClass,
    sub_op: u8,
    is_64: bool,
    is_signed: bool,
    lookup_mult: *[schema.NUM_LOOKUP_MULT_COLS][]Fp,
) void {
    const c = schema.CpuCol;
    const is_exec = ev.micro_op == .exec;

    // EN_CMP_BYTES covers exec of mem_op, ctrl_branch, alu_divrem, alu_shift, alu_cmp, clz/ctz, and call_param.
    const is_cnt = is_exec and op_cls == .alu_conv and (sub_op == 5 or sub_op == 6);
    const en_cmp = (is_exec and (op_cls == .mem_op or op_cls == .ctrl_branch or op_cls == .alu_divrem or op_cls == .alu_shift or op_cls == .alu_cmp)) or is_cnt or (ev.micro_op == .call_param);
    var cmp_limbs = ev.cmp_diff;
    if (ev.micro_op == .call_param) {
        const callee_p: u32 = @intCast(rom[pvk.RomCol.CALLEE_PARAMS].val);
        const diff: u32 = if (ev.micro_idx < callee_p) callee_p - 1 - ev.micro_idx else ev.micro_idx - callee_p;
        cmp_limbs = aw.u64ToU16Limbs(diff);
        for (0..4) |i| cols[c.CMP_DIFF0 + i][r] = Fp.init(cmp_limbs[i]);
    }
    cols[c.EN_CMP_BYTES][r] = if (en_cmp) Fp.ONE else Fp.ZERO;
    writeLimbBytes(cols, r, c.CMP_BYTES0, cmp_limbs, en_cmp, lookup_mult);

    const en_qr = is_exec and (op_cls == .alu_divrem or op_cls == .alu_shift);
    cols[c.EN_Q_BYTES][r] = if (en_qr) Fp.ONE else Fp.ZERO;
    cols[c.EN_R_BYTES][r] = if (en_qr) Fp.ONE else Fp.ZERO;
    writeLimbBytes(cols, r, c.Q_BYTES0, ev.alu_q, en_qr, lookup_mult);
    writeLimbBytes(cols, r, c.R_BYTES0, ev.alu_r, en_qr, lookup_mult);

    const en_pow2 = (is_exec and op_cls == .alu_shift) or is_cnt;
    cols[c.EN_POW2][r] = if (en_pow2) Fp.ONE else Fp.ZERO;
    if (en_pow2) {
        const pl = aw.u64ToU16Limbs(@as(u64, 1) << @intCast(ev.pow2_s));
        for (0..4) |i| cols[c.POW2_P0 + i][r] = Fp.init(pl[i]);
        lookup_mult[schema.LookupMultCol.POW2][ev.pow2_s].val += 1;
    }

    const en_bit_lo = is_exec and op_cls == .alu_bit;
    cols[c.EN_BIT_LO][r] = if (en_bit_lo) Fp.ONE else Fp.ZERO;
    cols[c.EN_BIT_HI][r] = if (en_bit_lo and is_64) Fp.ONE else Fp.ZERO;

    const is_fin_load = (ev.micro_op == .load_limb) and (ev.micro_idx + 1 == ev.micro_limit);
    const en_sign_a = (is_exec and (op_cls == .alu_divrem or op_cls == .alu_shift or op_cls == .alu_cmp or (op_cls == .alu_conv and sub_op < 5))) or is_fin_load;
    cols[c.EN_SIGN_A][r] = if (en_sign_a) Fp.ONE else Fp.ZERO;
    var sign_a: u8 = 0;
    if (is_fin_load) {
        const sign_byte: u16 = if (sub_op == 6) ev.op0[0] else ev.op0[1];
        const low_byte: u16 = if (sub_op == 6) 0 else ev.op0[0];
        const top_load: u16 = low_byte | (sign_byte << 8);
        sign_a = encodeSignBytes(cols, r, c.SIGN_A, c.SIGN_BYTES0, top_load, true, lookup_mult);
    } else if (is_exec and op_cls == .alu_conv and sub_op == 3) {
        const limb0 = ev.reads[0].limbs[0];
        const b0: u16 = limb0 & 0xFF;
        const b1: u16 = (limb0 >> 8) & 0xFF;
        const swapped: u16 = b1 | (b0 << 8);
        sign_a = encodeSignBytes(cols, r, c.SIGN_A, c.SIGN_BYTES0, swapped, true, lookup_mult);
    } else if (is_exec and op_cls == .alu_conv and sub_op == 4) {
        sign_a = encodeSignBytes(cols, r, c.SIGN_A, c.SIGN_BYTES0, ev.reads[0].limbs[0], true, lookup_mult);
    } else {
        const top_a: u16 = if (is_64 and op_cls != .alu_conv) ev.reads[0].limbs[3] else ev.reads[0].limbs[1];
        sign_a = encodeSignBytes(cols, r, c.SIGN_A, c.SIGN_BYTES0, top_a, en_sign_a, lookup_mult);
    }

    const en_sign_x = is_exec and (op_cls == .alu_divrem or op_cls == .alu_cmp);
    cols[c.EN_SIGN_X][r] = if (en_sign_x) Fp.ONE else Fp.ZERO;
    const top_x: u16 = if (is_64) ev.reads[1].limbs[3] else ev.reads[1].limbs[1];
    const sign_x = encodeSignBytes(cols, r, c.SIGN_X, c.SIGN_BYTES0 + 3, top_x, en_sign_x, lookup_mult);

    cols[c.EN_SHIFT_BYTES][r] = if (en_pow2) Fp.ONE else Fp.ZERO;
    cols[c.EN_SHIFT_I32][r] = if (en_pow2 and !is_64) Fp.ONE else Fp.ZERO;
    if (en_pow2) {
        const blo: u64 = ev.reads[1].limbs[0] & 0xFF;
        const bhi: u64 = (ev.reads[1].limbs[0] >> 8) & 0xFF;
        cols[c.SHIFT_BYTES0][r] = Fp.init(blo);
        cols[c.SHIFT_BYTES0 + 1][r] = Fp.init(bhi);
        cols[c.SHIFT_BYTES0 + 2][r] = Fp.init(ev.shift_qtop);
        incU8(lookup_mult, blo);
        incU8(lookup_mult, bhi);
        incU8(lookup_mult, ev.shift_qtop);
        if (!is_64) {
            const bi32: u64 = @as(u64, ev.pow2_s) + 224;
            cols[c.SHIFT_BYTES0 + 3][r] = Fp.init(bi32);
            incU8(lookup_mult, bi32);
        }
        if (op_cls == .alu_shift and sub_op == 0) cols[c.LT_FLAG][r] = Fp.ZERO;
    }

    const is_ctz = is_exec and op_cls == .alu_conv and sub_op == 6;
    const en_acc = (is_exec and op_cls == .alu_divrem) or is_ctz or ev.micro_op == .store_limb or ev.micro_op == .mem_bulk or ev.micro_op == .pop_step;
    cols[c.EN_ACC_BYTES][r] = if (en_acc) Fp.ONE else Fp.ZERO;
    if (is_ctz or ev.micro_op == .store_limb or ev.micro_op == .mem_bulk or ev.micro_op == .pop_step) {
        writeLimbBytes(cols, r, c.ACC_BYTES0, ev.acc, true, lookup_mult);
    }
    var k_lo = ev.mul_k_lo;
    var k_hi = ev.mul_k_hi;
    if (is_exec and op_cls == .alu_divrem) populateDivWitness(cols, r, ev, sub_op, is_64, is_signed, sign_a, sign_x, lookup_mult, &k_lo, &k_hi);
    if (is_exec and op_cls == .alu_shift and (sub_op == 1 or sub_op == 2)) populateShiftCarryWitness(cols, r, ev, is_64, is_signed, sign_a, &k_lo, &k_hi);

    const is_mem_bulk_exec = is_exec and op_cls == .mem_op and (sub_op == 10 or sub_op == 11);
    const en_mul_k = (is_exec and (op_cls == .alu_mul or op_cls == .alu_divrem or op_cls == .alu_shift)) or is_cnt or is_mem_bulk_exec or (ev.micro_op == .pop_step);
    cols[c.EN_MUL_K][r] = if (en_mul_k) Fp.ONE else Fp.ZERO;
    writeLimbBytes(cols, r, c.MUL_K_BYTES0, k_lo, en_mul_k, lookup_mult);
    if (en_mul_k) {
        for (0..4) |i| incU8(lookup_mult, k_hi[i]);
    }
    if (ev.micro_op == .pop_step) {
        lookup_mult[schema.LookupMultCol.POPCNT][k_lo[0]].val += 1;
        lookup_mult[schema.LookupMultCol.POPCNT][k_lo[2]].val += 1;
    }

    populateModeHelpers(cols, r, ev, rom, op_cls, sub_op, is_64, is_signed, cmp_limbs);
}

fn populateModeHelpers(
    cols: *[schema.NUM_EXEC_MAIN_COLS][]Fp,
    r: usize,
    ev: aw.CpuStepEvent,
    rom: pvk.RomRow,
    op_cls: pvk.OpClass,
    sub_op: u8,
    is_64: bool,
    is_signed: bool,
    cmp_limbs: [4]u16,
) void {
    const c = schema.CpuCol;
    const is_exec = ev.micro_op == .exec;
    const is_func_exit = rom[pvk.RomCol.IS_FUNC_EXIT].val == 1;

    switch (op_cls) {
        .nop => {
            cols[c.ALU_Q0][r] = if (sub_op == 0x01) Fp.ONE else Fp.ZERO;
            cols[c.ALU_Q0 + 1][r] = if (sub_op == 0x02 or sub_op == 0x03) Fp.ONE else Fp.ZERO;
            cols[c.ALU_Q0 + 2][r] = if (sub_op == 0x0B) Fp.ONE else Fp.ZERO;
            const taken = sub_op == 0x0B;
            const caller_ret = taken and is_func_exit and !ev.halted_here;
            cols[c.IS_BRANCH_TAKEN][r] = if (taken) Fp.ONE else Fp.ZERO;
            cols[c.LT_FLAG][r] = if (caller_ret) Fp.ONE else Fp.ZERO;
            cols[c.ALU_R0 + 3][r] = if (taken and is_func_exit) Fp.ONE else Fp.ZERO;
            if (caller_ret) cols[c.INV_HI][r] = Fp.inv(Fp.init(ev.fp - 1));
        },
        .mem_op => {
            if (is_exec) {
                if (sub_op < 4) {
                    cols[c.ALU_Q0 + sub_op][r] = Fp.ONE;
                } else if (sub_op < 8) {
                    cols[c.ALU_R0 + (sub_op - 4)][r] = Fp.ONE;
                } else {
                    cols[c.ALU_CARRY0 + (sub_op - 8)][r] = Fp.ONE;
                }
                if (ev.micro_limit > 0) cols[c.INV_LO][r] = Fp.inv(Fp.init(ev.micro_limit));
            } else {
                if (ev.micro_op == .load_limb) cols[c.ALU_Q0 + ev.micro_idx][r] = Fp.ONE;
                if (ev.micro_op == .load_limb or ev.micro_op == .store_limb) {
                    const width_idx: usize = switch (sub_op) {
                        0, 2 => 0,
                        1, 3 => 1,
                        6, 8 => 2,
                        else => 3,
                    };
                    cols[c.ALU_R0 + width_idx][r] = Fp.ONE;
                }
                if (ev.micro_idx + 1 < ev.micro_limit) cols[c.INV_LO][r] = Fp.inv(Fp.init(ev.micro_limit - 1 - ev.micro_idx));
            }
        },
        .ctrl_branch => {
            const idx: usize = switch (sub_op) {
                0x04 => 0,
                0x05 => 1,
                0x0C => 2,
                0x0D => 3,
                else => 4,
            };
            if (idx < 4) cols[c.ALU_Q0 + idx][r] = Fp.ONE else cols[c.ALU_R0][r] = Fp.ONE;
            const taken = switch (sub_op) {
                0x04 => false,
                0x0D => ev.eq_flag == 0,
                else => true,
            };
            const has_pop = sub_op == 0x0D or sub_op == 0x0E;
            const caller_ret = taken and is_func_exit and !ev.halted_here;
            cols[c.IS_BRANCH_TAKEN][r] = if (taken) Fp.ONE else Fp.ZERO;
            cols[c.LT_FLAG][r] = if (caller_ret) Fp.ONE else Fp.ZERO;
            cols[c.ALU_R0 + 1][r] = if (has_pop and taken and !is_func_exit) Fp.ONE else Fp.ZERO;
            cols[c.ALU_R0 + 2][r] = if (has_pop and taken and is_func_exit) Fp.ONE else Fp.ZERO;
            cols[c.ALU_R0 + 3][r] = if (taken and is_func_exit) Fp.ONE else Fp.ZERO;
            if (caller_ret) cols[c.INV_HI][r] = Fp.inv(Fp.init(ev.fp - 1));
        },
        .ctrl_call => {
            const cq_idx: ?usize = switch (sub_op) {
                0x0F => 0,
                0x10 => 1,
                0x11 => 2,
                else => null,
            };
            if (cq_idx) |qi| {
                if (is_exec or (ev.micro_op == .call_param and qi == 2)) {
                    cols[c.ALU_Q0 + qi][r] = Fp.ONE;
                }
            }
            if (is_exec and sub_op == 0x0F) {
                const caller_ret = !ev.halted_here;
                cols[c.IS_BRANCH_TAKEN][r] = Fp.ONE;
                cols[c.LT_FLAG][r] = if (caller_ret) Fp.ONE else Fp.ZERO;
                cols[c.ALU_R0 + 3][r] = Fp.ONE;
                if (caller_ret) cols[c.INV_HI][r] = Fp.inv(Fp.init(ev.fp - 1));
            } else if (is_exec and ev.micro_limit > 0) {
                cols[c.INV_LO][r] = Fp.inv(Fp.init(ev.micro_limit));
            } else if (ev.micro_op == .call_param) {
                const callee_p = rom[pvk.RomCol.CALLEE_PARAMS].val;
                cols[c.EQ_FLAG][r] = if (ev.micro_idx < callee_p) Fp.ONE else Fp.ZERO;
                if (ev.micro_idx + 1 < ev.micro_limit) {
                    cols[c.INV_LO][r] = Fp.inv(Fp.init(ev.micro_limit - 1 - ev.micro_idx));
                }
            }
        },
        .alu_cmp => {
            const mode: usize = switch (sub_op) {
                0, 1 => 0,
                2 => 1,
                3, 4 => 2,
                5, 6 => 3,
                7, 8 => 4,
                else => 5,
            };
            if (mode < 4) cols[c.ALU_Q0 + mode][r] = Fp.ONE else cols[c.ALU_R0 + (mode - 4)][r] = Fp.ONE;
            const flip_bit: u16 = if (is_signed) 0x8000 else 0;
            const top_col: usize = if (is_64) 3 else 1;
            var ua = ev.reads[0].limbs;
            var ub = ev.reads[1].limbs;
            ua[top_col] ^= flip_bit;
            ub[top_col] ^= flip_bit;
            cols[c.MUL_K_LO0][r] = Fp.init(ua[top_col]);
            cols[c.MUL_K_LO0 + 1][r] = Fp.init(ub[top_col]);
            var cin: u64 = ev.lt_flag;
            const lim: usize = if (is_64) 4 else 2;
            for (0..4) |col| {
                if (col < lim) {
                    const left: u64 = if (ev.lt_flag == 1) ua[col] else ub[col];
                    const right: u64 = if (ev.lt_flag == 1) ub[col] else ua[col];
                    const cout = (cin + left + cmp_limbs[col] - right) >> 16;
                    cols[c.ALU_CARRY0 + col][r] = Fp.init(cout);
                    cin = cout;
                } else {
                    cols[c.ALU_CARRY0 + col][r] = Fp.ZERO;
                }
            }
            if (ev.eq_flag == 0 and ev.lt_flag == 0) {
                const s: u64 = @as(u64, cmp_limbs[0]) + cmp_limbs[1] + cmp_limbs[2] + cmp_limbs[3];
                cols[c.INV_NZ_X][r] = Fp.inv(Fp.init(s));
            }
        },
        .alu_shift => {
            cols[c.ALU_CARRY0][r] = if (sub_op == 0) Fp.ONE else Fp.ZERO;
            cols[c.ALU_CARRY0 + 1][r] = if (sub_op == 1 or sub_op == 2) Fp.ONE else Fp.ZERO;
            cols[c.ALU_CARRY0 + 2][r] = if (sub_op == 3 or sub_op == 4) Fp.ONE else Fp.ZERO;
            cols[c.ALU_CARRY0 + 3][r] = if (sub_op == 3) Fp.ONE else Fp.ZERO;
        },
        .alu_conv => if (is_exec) {
            if (sub_op < 4) cols[c.ALU_Q0 + sub_op][r] = Fp.ONE else cols[c.ALU_R0 + (sub_op - 4)][r] = Fp.ONE;
        },
        else => {},
    }
}
