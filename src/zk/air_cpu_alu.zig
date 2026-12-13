const std = @import("std");
const gl = @import("goldilocks.zig");
const dec = @import("wasm_decoder.zig");
const schema = @import("trace_schema.zig");

pub const Fp = schema.Fp;
pub const Fp2 = gl.Fp2;
const C = schema.CpuCol;
const R0 = C.readPort(0);
const R1 = C.readPort(1);
const R2 = C.readPort(2);
const R3 = C.readPort(3);
const W0 = C.writePort(0);
const W1 = C.writePort(1);

const INV2_FP: Fp = Fp.inv(Fp.init(2));
const INV65536_FP: Fp = Fp.inv(Fp.init(65536));

pub fn FieldOps(comptime F: type) type {
    comptime {
        if (F != Fp and F != Fp2) @compileError("Constraint field must be Fp or Fp2");
    }
    return struct {
        pub const ZERO: F = if (F == Fp) Fp.ZERO else Fp2.ZERO;
        pub const ONE: F = if (F == Fp) Fp.ONE else Fp2.ONE;
        pub const INV2: F = if (F == Fp) INV2_FP else Fp2{ .c0 = INV2_FP, .c1 = Fp.ZERO };
        pub const INV65536: F = if (F == Fp) INV65536_FP else Fp2{ .c0 = INV65536_FP, .c1 = Fp.ZERO };

        pub inline fn fromU64(v: u64) F {
            return if (F == Fp) Fp.init(v) else Fp2{ .c0 = Fp.init(v), .c1 = Fp.ZERO };
        }
        pub inline fn fromFp(v: Fp) F {
            return if (F == Fp) v else Fp2{ .c0 = v, .c1 = Fp.ZERO };
        }
        pub inline fn scale(a: F, k: u64) F {
            return if (F == Fp) a.mul(Fp.init(k)) else a.mulFp(Fp.init(k));
        }
        pub inline fn isZero(a: F) bool {
            return if (F == Fp) a.val == 0 else (a.c0.val == 0 and a.c1.val == 0);
        }
    };
}

pub const FailKind = enum { same, trans, b0, blast };

pub const ConstraintFailure = struct {
    kind: FailKind,
    id: u16,
    val: Fp2,
};

/// Accumulates randomized constraint linear combinations into the four divisor buckets
/// (`same` over all rows, `trans` over 0..N-2, `b0` at row 0, `blast` at row N-1).
pub fn ConstraintFolder(comptime F: type, comptime track_idx: bool) type {
    const Ops = FieldOps(F);
    return struct {
        const Self = @This();
        alpha: Fp2,
        cur_alpha: Fp2,
        acc_same: F,
        acc_trans: F,
        acc_b0: F,
        acc_blast: F,
        next_id: u16,
        first_fail: ?ConstraintFailure,

        pub fn init(alpha: Fp2) Self {
            return .{
                .alpha = alpha,
                .cur_alpha = Fp2.ONE,
                .acc_same = Ops.ZERO,
                .acc_trans = Ops.ZERO,
                .acc_b0 = Ops.ZERO,
                .acc_blast = Ops.ZERO,
                .next_id = 0,
                .first_fail = null,
            };
        }

        inline fn record(self: *Self, kind: FailKind, acc: *F, val: F) void {
            const id = self.next_id;
            self.next_id +%= 1;
            if (track_idx) {
                if (!Ops.isZero(val) and self.first_fail == null) {
                    self.first_fail = .{
                        .kind = kind,
                        .id = id,
                        .val = if (F == Fp) Fp2{ .c0 = val, .c1 = Fp.ZERO } else val,
                    };
                }
            }
            if (F == Fp2) {
                acc.* = acc.add(val.mul(self.cur_alpha));
                self.cur_alpha = self.cur_alpha.mul(self.alpha);
            } else {
                acc.* = acc.add(val);
            }
        }

        pub inline fn addSame(self: *Self, val: F) void {
            self.record(.same, &self.acc_same, val);
        }
        pub inline fn addTrans(self: *Self, val: F) void {
            self.record(.trans, &self.acc_trans, val);
        }
        pub inline fn addB0(self: *Self, val: F) void {
            self.record(.b0, &self.acc_b0, val);
        }
        pub inline fn addBlast(self: *Self, val: F) void {
            self.record(.blast, &self.acc_blast, val);
        }
    };
}

pub const ArrayRowView = struct {
    cols: []const []const Fp,
    row: usize,

    pub inline fn at(self: ArrayRowView, col: usize) Fp {
        return self.cols[col][self.row];
    }
};

pub inline fn cAt(cur: anytype, col: usize) @TypeOf(cur.at(0)) {
    return cur.at(col);
}

pub fn checkBinary(comptime F: type, f: anytype, x: F) void {
    const Ops = FieldOps(F);
    f.addSame(x.mul(Ops.ONE.sub(x)));
}

pub fn assertPort(comptime F: type, f: anytype, gate: F, cur: anytype, p: schema.PortCols, space_val: u64, addr: F) void {
    const Ops = FieldOps(F);
    f.addSame(gate.mul(cAt(cur, p.en).sub(Ops.ONE)));
    f.addSame(gate.mul(cAt(cur, p.space).sub(Ops.fromU64(space_val))));
    f.addSame(gate.mul(cAt(cur, p.addr).sub(addr)));
}

pub fn assertPortDisabled(comptime F: type, f: anytype, gate: F, cur: anytype, p: schema.PortCols) void {
    f.addSame(gate.mul(cAt(cur, p.en)));
}

pub fn assertLimbsEq(comptime F: type, f: anytype, gate: F, a: [4]F, b: [4]F) void {
    for (0..4) |i| f.addSame(gate.mul(a[i].sub(b[i])));
}

pub fn readPortLimbs(comptime F: type, cur: anytype, p: schema.PortCols) [4]F {
    return .{ cAt(cur, p.l0), cAt(cur, p.l1), cAt(cur, p.l2), cAt(cur, p.l3) };
}

pub fn readCol4(comptime F: type, cur: anytype, base: usize) [4]F {
    return .{ cAt(cur, base), cAt(cur, base + 1), cAt(cur, base + 2), cAt(cur, base + 3) };
}

fn assertTwoStackOperands(comptime F: type, f: anytype, gate: F, cur: anytype, nxt: anytype) void {
    const Ops = FieldOps(F);
    const sp = cAt(cur, C.SP);
    const fp = cAt(cur, C.FP);
    const fall = cAt(cur, C.FALLTHROUGH_PC);
    f.addSame(gate.mul(cAt(cur, C.MICRO_LIMIT)));
    f.addSame(gate.mul(cAt(cur, C.HALTED_HERE)));
    assertPort(F, f, gate, cur, R0, dec.SPACE_STACK, sp.sub(Ops.fromU64(2)));
    assertPort(F, f, gate, cur, R1, dec.SPACE_STACK, sp.sub(Ops.ONE));
    assertPort(F, f, gate, cur, W0, dec.SPACE_STACK, sp.sub(Ops.fromU64(2)));
    assertLimbsEq(F, f, gate, readPortLimbs(F, cur, W0), readCol4(F, cur, C.DST0));
    f.addTrans(gate.mul(cAt(nxt, C.SP).sub(sp.sub(Ops.ONE))));
    f.addTrans(gate.mul(cAt(nxt, C.PC).sub(fall)));
    f.addTrans(gate.mul(cAt(nxt, C.FP).sub(fp)));
}

pub fn assertTransState(comptime F: type, f: anytype, gate: F, nxt: anytype, pc: F, sp: F, fp: F) void {
    f.addTrans(gate.mul(cAt(nxt, C.PC).sub(pc)));
    f.addTrans(gate.mul(cAt(nxt, C.SP).sub(sp)));
    f.addTrans(gate.mul(cAt(nxt, C.FP).sub(fp)));
}

fn assertCarryLessThan(comptime F: type, f: anytype, gate: F, is_64: F, diff: [4]F, rhs: [4]F, bound: [4]F) void {
    const Ops = FieldOps(F);
    var c_prev = Ops.ONE;
    for (0..4) |i| {
        const c_i = diff[i].add(rhs[i]).add(c_prev).sub(bound[i]).mul(Ops.INV65536);
        const active = if (i < 2) gate else gate.mul(is_64);
        f.addSame(active.mul(c_i).mul(c_i.sub(Ops.ONE)));
        if (i == 1) f.addSame(gate.mul(Ops.ONE.sub(is_64)).mul(c_i));
        if (i == 3) f.addSame(gate.mul(is_64).mul(c_i));
        c_prev = c_i;
    }
}

pub fn evalAluAddMulBitConv(comptime F: type, f: anytype, cur: anytype, nxt: anytype) void {
    const Ops = FieldOps(F);
    const sp = cAt(cur, C.SP);
    const fp = cAt(cur, C.FP);
    const fall = cAt(cur, C.FALLTHROUGH_PC);
    const sub = cAt(cur, C.SUB_OP);
    const is_64 = cAt(cur, C.IS_64);
    const r0 = readPortLimbs(F, cur, C.readPort(0));
    const r1 = readPortLimbs(F, cur, C.readPort(1));
    const w0 = readPortLimbs(F, cur, C.writePort(0));
    const dst = readCol4(F, cur, C.DST0);

    const g8 = cAt(cur, C.SEL_CLS0 + 8);
    assertTwoStackOperands(F, f, g8, cur, nxt);
    f.addSame(g8.mul(sub).mul(Ops.ONE.sub(sub)));
    var c_prev = Ops.ZERO;
    for (0..4) |i| {
        const ci = cAt(cur, C.ALU_CARRY0 + i);
        f.addSame(g8.mul(ci).mul(Ops.ONE.sub(ci)));
        const active = if (i < 2) g8 else g8.mul(is_64);
        f.addSame(active.mul(Ops.ONE.sub(sub)).mul(r0[i].add(r1[i]).add(c_prev).sub(dst[i]).sub(Ops.scale(ci, 65536))));
        f.addSame(active.mul(sub).mul(dst[i].add(r1[i]).add(c_prev).sub(r0[i]).sub(Ops.scale(ci, 65536))));
        if (i >= 2) f.addSame(g8.mul(Ops.ONE.sub(is_64)).mul(dst[i]));
        c_prev = ci;
    }

    const g9 = cAt(cur, C.SEL_CLS0 + 9);
    assertTwoStackOperands(F, f, g9, cur, nxt);
    f.addSame(g9.mul(sub));
    var prev_k = Ops.ZERO;
    for (0..4) |col| {
        var prod = prev_k;
        for (0..col + 1) |i| prod = prod.add(r0[i].mul(r1[col - i]));
        const k_col = cAt(cur, C.MUL_K_LO0 + col).add(Ops.scale(cAt(cur, C.MUL_K_HI0 + col), 65536));
        const active = if (col < 2) g9 else g9.mul(is_64);
        f.addSame(active.mul(prod.sub(dst[col]).sub(Ops.scale(k_col, 65536))));
        if (col >= 2) f.addSame(g9.mul(Ops.ONE.sub(is_64)).mul(dst[col]));
        prev_k = k_col;
    }

    const g11 = cAt(cur, C.SEL_CLS0 + 11);
    assertTwoStackOperands(F, f, g11, cur, nxt);
    f.addSame(g11.mul(sub).mul(sub.sub(Ops.ONE)).mul(sub.sub(Ops.fromU64(2))));
    f.addSame(g11.mul(Ops.ONE.sub(is_64)).mul(dst[2]));
    f.addSame(g11.mul(Ops.ONE.sub(is_64)).mul(dst[3]));

    // Class 14: alu_conv (0..4=wrap/extend, 5=clz, 6=ctz, 7=popcnt + pop_step)
    const c14 = cAt(cur, C.SEL_CLS0 + 14);
    const is_exec14 = cAt(cur, C.SEL_MICRO0);
    const g14_exec = is_exec14.mul(c14);
    const g14_pop_step = c14.mul(cAt(cur, C.SEL_MICRO0 + 2));
    const is_fin14 = cAt(cur, C.IS_FINAL_MICRO);
    f.addSame(g14_exec.mul(cAt(cur, C.HALTED_HERE)));
    const cv = [_]F{
        cAt(cur, C.ALU_Q0), cAt(cur, C.ALU_Q0 + 1), cAt(cur, C.ALU_Q0 + 2), cAt(cur, C.ALU_Q0 + 3),
        cAt(cur, C.ALU_R0), cAt(cur, C.ALU_R0 + 1), cAt(cur, C.ALU_R0 + 2), cAt(cur, C.ALU_R0 + 3),
    };
    var cv_sum = Ops.ZERO;
    var cv_w = Ops.ZERO;
    for (cv, 0..) |b, ci| {
        f.addSame(g14_exec.mul(b).mul(Ops.ONE.sub(b)));
        f.addSame(g14_pop_step.mul(b));
        cv_sum = cv_sum.add(b);
        cv_w = cv_w.add(Ops.scale(b, ci));
    }
    f.addSame(g14_exec.mul(cv_sum.sub(Ops.ONE)));
    f.addSame(g14_exec.mul(sub.sub(cv_w)));
    f.addSame(g14_exec.mul(cv[0]).mul(is_64));
    f.addSame(g14_exec.mul(cv[1].add(cv[2])).mul(Ops.ONE.sub(is_64)));
    f.addSame(g14_exec.mul(cv[0].add(cv[2]).add(cv[5]).add(cv[6]).add(cv[7])).mul(cAt(cur, C.IS_SIGNED)));
    f.addSame(g14_exec.mul(cv[1].add(cv[3]).add(cv[4])).mul(Ops.ONE.sub(cAt(cur, C.IS_SIGNED))));
    f.addSame(g14_exec.mul(Ops.ONE.sub(cv[7])).mul(cAt(cur, C.MICRO_LIMIT)));
    f.addSame(g14_exec.mul(cv[7]).mul(cAt(cur, C.MICRO_LIMIT).sub(Ops.fromU64(2).add(Ops.scale(is_64, 2)))));

    assertPort(F, f, g14_exec, cur, R0, dec.SPACE_STACK, sp.sub(Ops.ONE));
    assertPortDisabled(F, f, g14_exec, cur, R1);
    assertPortDisabled(F, f, g14_exec, cur, R2);
    assertPortDisabled(F, f, g14_exec, cur, R3);
    assertPortDisabled(F, f, g14_exec, cur, W1);

    const g14_std = c14.mul(cv[0].add(cv[1]).add(cv[2]).add(cv[3]).add(cv[4]));
    assertPort(F, f, g14_std, cur, W0, dec.SPACE_STACK, sp.sub(Ops.ONE));
    const sa14 = cAt(cur, C.SIGN_A);
    const sb0 = cAt(cur, C.SIGN_BYTES0);
    const sb1_full = cAt(cur, C.SIGN_BYTES0 + 1).add(Ops.scale(sa14, 128));
    const std_rec = sb0.add(Ops.scale(sb1_full, 256));
    f.addSame(c14.mul(cv[0].add(cv[1]).add(cv[2])).mul(r0[1].sub(std_rec)));
    f.addSame(c14.mul(cv[4]).mul(r0[0].sub(std_rec)));
    f.addSame(c14.mul(cv[3]).mul(r0[0].sub(sb1_full.add(Ops.scale(sb0, 256)))));

    const dst0_ex8 = sb1_full.add(Ops.scale(sa14, 0xFF00));
    f.addSame(g14_std.mul(Ops.ONE.sub(cv[3])).mul(dst[0].sub(r0[0])));
    f.addSame(c14.mul(cv[3]).mul(dst[0].sub(dst0_ex8)));
    f.addSame(c14.mul(cv[0].add(cv[1]).add(cv[2])).mul(dst[1].sub(r0[1])));
    f.addSame(c14.mul(cv[3].add(cv[4])).mul(dst[1].sub(Ops.scale(sa14, 0xFFFF))));
    const hi_signed = cv[1].add(is_64.mul(cv[3].add(cv[4])));
    const ext_hi = Ops.scale(hi_signed.mul(sa14), 0xFFFF);
    f.addSame(g14_std.mul(dst[2]).sub(c14.mul(ext_hi)));
    f.addSame(g14_std.mul(dst[3]).sub(c14.mul(ext_hi)));
    assertLimbsEq(F, f, g14_std, w0, dst);
    assertTransState(F, f, g14_std, nxt, fall, sp, fp);

    // Bit counting: clz (cv[5]) & ctz (cv[6])
    const g14_cnt = c14.mul(cv[5].add(cv[6]));
    const is_zero14 = cAt(cur, C.EQ_FLAG);
    const nz14 = Ops.ONE.sub(is_zero14);
    const wcnt = Ops.fromU64(32).add(Ops.scale(is_64, 32));
    f.addSame(g14_cnt.mul(is_zero14).mul(nz14));
    f.addSame(g14_cnt.mul(Ops.ONE.sub(is_64)).mul(cAt(cur, C.INV_HI)));
    f.addSame(g14_cnt.mul(is_64).mul(cAt(cur, C.INV_HI).sub(r0[2].add(r0[3]))));
    const sum_nz = r0[0].add(r0[1]).add(cAt(cur, C.INV_HI));
    f.addSame(g14_cnt.mul(is_zero14).mul(r0[0].add(r0[1])));
    f.addSame(g14_cnt.mul(is_zero14).mul(is_64).mul(r0[2].add(r0[3])));
    f.addSame(g14_cnt.mul(nz14).mul(sum_nz.mul(cAt(cur, C.INV_LO)).sub(Ops.ONE)));
    assertPort(F, f, g14_cnt, cur, W0, dec.SPACE_STACK, sp.sub(Ops.ONE));
    assertLimbsEq(F, f, g14_cnt, w0, dst);
    for (1..4) |i| f.addSame(g14_cnt.mul(dst[i]));
    f.addSame(g14_cnt.mul(is_zero14).mul(dst[0].sub(wcnt)));
    f.addSame(g14_cnt.mul(is_zero14).mul(cAt(cur, C.POW2_S)));
    f.addSame(g14_cnt.mul(cAt(cur, C.SHIFT_BYTES0)));
    f.addSame(g14_cnt.mul(cAt(cur, C.SHIFT_BYTES0 + 1)));
    f.addSame(g14_cnt.mul(cAt(cur, C.SHIFT_BYTES0 + 2)));
    f.addSame(g14_cnt.mul(cAt(cur, C.SHIFT_QTOP)));
    assertTransState(F, f, g14_cnt, nxt, fall, sp, fp);

    const p2_c14 = readCol4(F, cur, C.POW2_P0);
    const diff14 = readCol4(F, cur, C.CMP_DIFF0);
    const g14_clz = c14.mul(cv[5]);
    const c0_14 = cAt(cur, C.ALU_CARRY0);
    const c1_14 = cAt(cur, C.ALU_CARRY0 + 1);
    f.addSame(g14_clz.mul(c0_14).mul(Ops.ONE.sub(c0_14)));
    f.addSame(g14_clz.mul(c1_14).mul(Ops.ONE.sub(c1_14)));
    const p2_14_lo = p2_c14[0].add(Ops.scale(p2_c14[1], 65536));
    const p2_14_hi = p2_c14[2].add(Ops.scale(p2_c14[3], 65536));
    const a_14_lo = r0[0].add(Ops.scale(r0[1], 65536));
    const a_14_hi = r0[2].add(Ops.scale(r0[3], 65536));
    const d_14_lo = diff14[0].add(Ops.scale(diff14[1], 65536));
    const d_14_hi = diff14[2].add(Ops.scale(diff14[3], 65536));
    const rk_lo = cAt(cur, C.MUL_K_LO0).add(Ops.scale(cAt(cur, C.MUL_K_LO0 + 1), 65536));
    const rk_hi = cAt(cur, C.MUL_K_LO0 + 2).add(Ops.scale(cAt(cur, C.MUL_K_LO0 + 3), 65536));
    f.addSame(g14_clz.mul(nz14).mul(p2_14_lo.add(d_14_lo).sub(a_14_lo).sub(Ops.scale(c0_14, 1 << 32))));
    f.addSame(g14_clz.mul(nz14).mul(d_14_lo.add(rk_lo).add(Ops.ONE).sub(p2_14_lo).sub(Ops.scale(c1_14, 1 << 32))));
    f.addSame(g14_clz.mul(nz14).mul(Ops.ONE.sub(is_64)).mul(c0_14));
    f.addSame(g14_clz.mul(nz14).mul(Ops.ONE.sub(is_64)).mul(c1_14));
    f.addSame(g14_clz.mul(nz14).mul(Ops.ONE.sub(is_64)).mul(diff14[2]));
    f.addSame(g14_clz.mul(nz14).mul(Ops.ONE.sub(is_64)).mul(diff14[3]));
    f.addSame(g14_clz.mul(nz14).mul(Ops.ONE.sub(is_64)).mul(cAt(cur, C.MUL_K_LO0 + 2)));
    f.addSame(g14_clz.mul(nz14).mul(Ops.ONE.sub(is_64)).mul(cAt(cur, C.MUL_K_LO0 + 3)));
    f.addSame(g14_clz.mul(nz14).mul(is_64).mul(p2_14_hi.add(d_14_hi).add(c0_14).sub(a_14_hi)));
    f.addSame(g14_clz.mul(nz14).mul(is_64).mul(d_14_hi.add(rk_hi).add(c1_14).sub(p2_14_hi)));
    f.addSame(g14_clz.mul(nz14).mul(dst[0].sub(wcnt.sub(Ops.ONE).sub(cAt(cur, C.POW2_S)))));

    const g14_ctz = c14.mul(cv[6]);
    const acc14 = readCol4(F, cur, C.ACC0);
    f.addSame(g14_ctz.mul(nz14).mul(acc14[0].sub(Ops.ONE.add(Ops.scale(diff14[0], 2)))));
    for (0..4) |i| f.addSame(g14_ctz.mul(is_zero14).mul(acc14[i]));
    f.addSame(g14_ctz.mul(Ops.ONE.sub(is_64)).mul(acc14[2]));
    f.addSame(g14_ctz.mul(Ops.ONE.sub(is_64)).mul(acc14[3]));
    f.addSame(g14_ctz.mul(nz14).mul(dst[0].sub(cAt(cur, C.POW2_S))));
    var prev_ck = Ops.ZERO;
    for (0..4) |col| {
        var prod = prev_ck;
        for (0..col + 1) |i| prod = prod.add(acc14[i].mul(p2_c14[col - i]));
        const k_col = cAt(cur, C.MUL_K_LO0 + col).add(Ops.scale(cAt(cur, C.MUL_K_HI0 + col), 65536));
        const active = if (col < 2) g14_ctz else g14_ctz.mul(is_64);
        const r0_exp = if (col < 2) r0[col] else is_64.mul(r0[col]);
        f.addSame(active.mul(prod.sub(r0_exp).sub(Ops.scale(k_col, 65536))));
        if (col == 1) f.addSame(g14_ctz.mul(Ops.ONE.sub(is_64)).mul(k_col));
        if (col == 3) f.addSame(g14_ctz.mul(is_64).mul(k_col));
        prev_ck = k_col;
    }
    for (0..4) |i| {
        for (0..4) |j| {
            if (i + j >= 4) f.addSame(g14_ctz.mul(acc14[i].mul(p2_c14[j]))) else if (i + j >= 2) f.addSame(g14_ctz.mul(Ops.ONE.sub(is_64)).mul(acc14[i].mul(p2_c14[j])));
        }
    }

    // Bit counting: popcnt exec (cv[7]) -> pop_step micro-rows
    const g14_pop_exec = c14.mul(cv[7]);
    assertPortDisabled(F, f, g14_pop_exec, cur, W0);
    f.addTrans(g14_pop_exec.mul(cAt(nxt, C.SEL_MICRO0 + 2).sub(Ops.ONE)));
    f.addTrans(g14_pop_exec.mul(cAt(nxt, C.MICRO_OP).sub(Ops.fromU64(2))));
    assertTransState(F, f, g14_pop_exec, nxt, cAt(cur, C.PC), sp, fp);
    f.addTrans(g14_pop_exec.mul(cAt(nxt, C.ACC0).sub(r0[0])));
    f.addTrans(g14_pop_exec.mul(cAt(nxt, C.ACC0 + 1).sub(r0[1])));
    f.addTrans(g14_pop_exec.mul(cAt(nxt, C.ACC0 + 2).sub(is_64.mul(r0[2]))));
    f.addTrans(g14_pop_exec.mul(cAt(nxt, C.ACC0 + 3).sub(is_64.mul(r0[3]))));
    f.addTrans(g14_pop_exec.mul(cAt(nxt, C.CMP_DIFF0)));

    f.addSame(g14_pop_step.mul(cAt(cur, C.HALTED_HERE)));
    f.addSame(g14_pop_step.mul(sub.sub(Ops.fromU64(7))));
    f.addSame(g14_pop_step.mul(cAt(cur, C.IS_SIGNED)));
    f.addSame(g14_pop_step.mul(cAt(cur, C.EA)));
    assertPortDisabled(F, f, g14_pop_step, cur, R0);
    assertPortDisabled(F, f, g14_pop_step, cur, R1);
    assertPortDisabled(F, f, g14_pop_step, cur, R2);
    assertPortDisabled(F, f, g14_pop_step, cur, R3);
    assertPortDisabled(F, f, g14_pop_step, cur, W1);
    f.addSame(g14_pop_step.mul(cAt(cur, C.MUL_K_LO0).add(Ops.scale(cAt(cur, C.MUL_K_LO0 + 2), 256)).sub(acc14[0])));
    const sum_pop_next = diff14[0].add(cAt(cur, C.MUL_K_LO0 + 1)).add(cAt(cur, C.MUL_K_LO0 + 3));
    const cont_p = g14_pop_step.mul(Ops.ONE.sub(is_fin14));
    assertPortDisabled(F, f, cont_p, cur, W0);
    for (0..4) |i| f.addSame(cont_p.mul(dst[i]));
    f.addTrans(cont_p.mul(cAt(nxt, C.SEL_MICRO0 + 2).sub(Ops.ONE)));
    f.addTrans(cont_p.mul(cAt(nxt, C.MICRO_OP).sub(Ops.fromU64(2))));
    f.addTrans(cont_p.mul(cAt(nxt, C.SP).sub(sp)));
    f.addTrans(cont_p.mul(cAt(nxt, C.FP).sub(fp)));
    for (0..3) |ki| f.addTrans(cont_p.mul(cAt(nxt, C.ACC0 + ki).sub(acc14[ki + 1])));
    f.addTrans(cont_p.mul(cAt(nxt, C.ACC0 + 3)));
    f.addTrans(cont_p.mul(cAt(nxt, C.CMP_DIFF0).sub(sum_pop_next)));
    const fin_p = g14_pop_step.mul(is_fin14);
    assertPort(F, f, fin_p, cur, W0, dec.SPACE_STACK, sp.sub(Ops.ONE));
    f.addSame(fin_p.mul(w0[0].sub(sum_pop_next)));
    for (1..4) |i| f.addSame(fin_p.mul(w0[i]));
    assertLimbsEq(F, f, fin_p, dst, w0);
    assertTransState(F, f, fin_p, nxt, fall, sp, fp);
}

pub fn evalAluDivShiftCmp(comptime F: type, f: anytype, cur: anytype, nxt: anytype) void {
    const Ops = FieldOps(F);
    const sp = cAt(cur, C.SP);
    const fp = cAt(cur, C.FP);
    const fall = cAt(cur, C.FALLTHROUGH_PC);
    const is_64 = cAt(cur, C.IS_64);
    const is_signed = cAt(cur, C.IS_SIGNED);
    const sub = cAt(cur, C.SUB_OP);
    const r0 = readPortLimbs(F, cur, C.readPort(0));
    const r1 = readPortLimbs(F, cur, C.readPort(1));
    const q = readCol4(F, cur, C.ALU_Q0);
    const rem = readCol4(F, cur, C.ALU_R0);
    const diff = readCol4(F, cur, C.CMP_DIFF0);
    const acc = readCol4(F, cur, C.ACC0);
    const dst = readCol4(F, cur, C.DST0);
    const sa = cAt(cur, C.SIGN_A);
    const sx = cAt(cur, C.SIGN_X);

    // Class 10: alu_divrem
    const g10 = cAt(cur, C.SEL_CLS0 + 10);
    assertTwoStackOperands(F, f, g10, cur, nxt);
    const is_rem = sub.add(is_signed).sub(Ops.ONE).mul(Ops.INV2);
    f.addSame(g10.mul(is_rem).mul(Ops.ONE.sub(is_rem)));
    const neg_x = is_signed.mul(sx);
    const neg_a = is_signed.mul(sa);

    const c0 = cAt(cur, C.ALU_CARRY0);
    const c1 = cAt(cur, C.ALU_CARRY0 + 1);
    const c2 = cAt(cur, C.ALU_CARRY0 + 2);
    const c3 = cAt(cur, C.ALU_CARRY0 + 3);
    for ([_]F{ c0, c1, c2, c3 }) |ci| f.addSame(g10.mul(ci).mul(Ops.ONE.sub(ci)));
    const acc_lo = acc[0].add(Ops.scale(acc[1], 65536));
    const acc_hi = acc[2].add(Ops.scale(acc[3], 65536));
    const r1_lo = r1[0].add(Ops.scale(r1[1], 65536));
    const r1_hi = r1[2].add(Ops.scale(r1[3], 65536));
    f.addSame(g10.mul(Ops.ONE.sub(neg_x)).mul(acc_lo.sub(r1_lo)));
    f.addSame(g10.mul(neg_x).mul(acc_lo.add(r1_lo).sub(Ops.scale(c0, 1 << 32))));
    f.addSame(g10.mul(is_64).mul(Ops.ONE.sub(neg_x)).mul(acc_hi.sub(r1_hi)));
    f.addSame(g10.mul(is_64).mul(neg_x).mul(acc_hi.add(r1_hi).add(c0).sub(Ops.scale(c1, 1 << 32))));
    for (2..4) |i| {
        inline for (.{ acc[i], q[i], rem[i], diff[i], dst[i] }) |col_v| {
            f.addSame(g10.mul(Ops.ONE.sub(is_64)).mul(col_v));
        }
    }
    const acc_sum = acc[0].add(acc[1]).add(acc[2]).add(acc[3]);
    f.addSame(g10.mul(acc_sum.mul(cAt(cur, C.INV_NZ_X)).sub(Ops.ONE)));
    assertCarryLessThan(F, f, g10, is_64, diff, rem, acc);

    var prev_dk = Ops.ZERO;
    for (0..4) |col| {
        var prod = prev_dk.add(rem[col]);
        for (0..col + 1) |i| prod = prod.add(q[i].mul(acc[col - i]));
        const k_col = cAt(cur, C.MUL_K_LO0 + col).add(Ops.scale(cAt(cur, C.MUL_K_HI0 + col), 65536));
        const r0_signed = Ops.scale(neg_a, 2).sub(Ops.ONE).mul(r0[col]);
        const active = if (col < 2) g10 else g10.mul(is_64);
        f.addSame(active.mul(prod.add(r0_signed).sub(Ops.scale(k_col, 65536))));
        if (col == 1) f.addSame(g10.mul(Ops.ONE.sub(is_64)).mul(k_col.sub(neg_a)));
        if (col == 3) f.addSame(g10.mul(is_64).mul(k_col.sub(neg_a)));
        prev_dk = k_col;
    }
    for (0..4) |i| {
        for (0..4) |j| {
            if (i + j >= 4) f.addSame(g10.mul(q[i].mul(acc[j]))) else if (i + j >= 2) f.addSame(g10.mul(Ops.ONE.sub(is_64)).mul(q[i].mul(acc[j])));
        }
    }

    f.addSame(g10.mul(cAt(cur, C.LT_FLAG).sub(Ops.ONE.sub(is_rem).mul(is_signed).mul(sa).mul(sx))));
    const top_q = q[1].add(is_64.mul(q[3].sub(q[1])));
    f.addSame(g10.mul(cAt(cur, C.LT_FLAG)).mul(top_q.sub(Ops.fromU64(32768)).mul(cAt(cur, C.INV_LO)).sub(Ops.ONE)));
    const xor_s = sa.add(sx).sub(Ops.scale(sa.mul(sx), 2));
    f.addSame(g10.mul(cAt(cur, C.EQ_FLAG).sub(is_signed.mul(Ops.ONE.sub(is_rem).mul(xor_s).add(is_rem.mul(sa))))));
    const q_lo = q[0].add(Ops.scale(q[1], 65536));
    const q_hi = q[2].add(Ops.scale(q[3], 65536));
    const rem_lo = rem[0].add(Ops.scale(rem[1], 65536));
    const rem_hi = rem[2].add(Ops.scale(rem[3], 65536));
    const raw_lo = q_lo.add(is_rem.mul(rem_lo.sub(q_lo)));
    const raw_hi = q_hi.add(is_rem.mul(rem_hi.sub(q_hi)));
    const dst_lo = dst[0].add(Ops.scale(dst[1], 65536));
    const dst_hi = dst[2].add(Ops.scale(dst[3], 65536));
    const eq10 = cAt(cur, C.EQ_FLAG);
    f.addSame(g10.mul(Ops.ONE.sub(eq10)).mul(dst_lo.sub(raw_lo)));
    f.addSame(g10.mul(is_64).mul(Ops.ONE.sub(eq10)).mul(dst_hi.sub(raw_hi)));
    f.addSame(g10.mul(eq10).mul(dst_lo.add(raw_lo).sub(Ops.scale(c2, 1 << 32))));
    f.addSame(g10.mul(is_64).mul(eq10).mul(dst_hi.add(raw_hi).add(c2).sub(Ops.scale(c3, 1 << 32))));

    // Class 12: alu_shift (0=shl, 1/unsigned=shr_u, 2/signed=shr_s, 3=rotl, 4=rotr)
    const g12 = cAt(cur, C.SEL_CLS0 + 12);
    assertTwoStackOperands(F, f, g12, cur, nxt);
    const c_shl = cAt(cur, C.ALU_CARRY0);
    const c_shr = cAt(cur, C.ALU_CARRY0 + 1);
    const c_rot = cAt(cur, C.ALU_CARRY0 + 2);
    const is_rotl = cAt(cur, C.ALU_CARRY0 + 3);
    for ([_]F{ c_shl, c_shr, c_rot, is_rotl }) |b| f.addSame(g12.mul(b).mul(Ops.ONE.sub(b)));
    f.addSame(g12.mul(c_shl.add(c_shr).add(c_rot).sub(Ops.ONE)));
    f.addSame(g12.mul(c_shl).mul(sub));
    f.addSame(g12.mul(c_shl).mul(is_signed));
    f.addSame(g12.mul(c_shr).mul(sub.add(is_signed).sub(Ops.fromU64(2))));
    f.addSame(g12.mul(c_rot).mul(sub.add(is_rotl).sub(Ops.fromU64(4))));
    f.addSame(g12.mul(c_rot).mul(is_signed));
    f.addSame(g12.mul(Ops.ONE.sub(c_rot)).mul(is_rotl));

    f.addSame(g12.mul(cAt(cur, C.SHIFT_BYTES0).add(Ops.scale(cAt(cur, C.SHIFT_BYTES0 + 1), 256)).sub(r1[0])));
    f.addSame(g12.mul(cAt(cur, C.SHIFT_BYTES0 + 2).sub(cAt(cur, C.SHIFT_QTOP))));
    const wshift = Ops.fromU64(32).add(Ops.scale(is_64, 32));
    f.addSame(g12.mul(Ops.ONE.sub(c_rot)).mul(cAt(cur, C.SHIFT_BYTES0).sub(cAt(cur, C.SHIFT_QTOP).mul(wshift).add(cAt(cur, C.POW2_S)))));
    f.addSame(cAt(cur, C.EN_SHIFT_I32).mul(cAt(cur, C.SHIFT_BYTES0 + 3).sub(cAt(cur, C.POW2_S)).sub(Ops.fromU64(224))));
    f.addSame(g12.mul(Ops.ONE.sub(c_shr)).mul(cAt(cur, C.LT_FLAG)));
    f.addSame(g12.mul(c_shr).mul(cAt(cur, C.LT_FLAG).sub(is_signed.mul(sa))));

    const p2 = readCol4(F, cur, C.POW2_P0);
    const g12_shl = g12.mul(c_shl);
    const g12_shr = g12.mul(c_shr);
    const g12_rot = g12.mul(c_rot);
    var prev_slk = Ops.ZERO;
    for (0..4) |col| {
        var prod = prev_slk;
        for (0..col + 1) |i| prod = prod.add(r0[i].mul(p2[col - i]));
        const k_col = cAt(cur, C.MUL_K_LO0 + col).add(Ops.scale(cAt(cur, C.MUL_K_HI0 + col), 65536));
        const active = if (col < 2) g12_shl else g12_shl.mul(is_64);
        f.addSame(active.mul(prod.sub(dst[col]).sub(Ops.scale(k_col, 65536))));
        if (col >= 2) f.addSame(g12.mul(Ops.ONE.sub(is_64)).mul(dst[col]));
        prev_slk = k_col;
    }
    var prev_srk = Ops.ZERO;
    for (0..4) |col| {
        var prod = prev_srk.add(rem[col]);
        for (0..col + 1) |i| prod = prod.add(q[i].mul(p2[col - i]));
        const k_col = cAt(cur, C.MUL_K_LO0 + col).add(Ops.scale(cAt(cur, C.MUL_K_HI0 + col), 65536));
        const in_u = r0[col].add(cAt(cur, C.LT_FLAG).mul(Ops.fromU64(65535).sub(Ops.scale(r0[col], 2))));
        const active = if (col < 2) g12_shr else g12_shr.mul(is_64);
        f.addSame(active.mul(prod.sub(in_u).sub(Ops.scale(k_col, 65536))));
        if (col == 1) f.addSame(g12_shr.mul(Ops.ONE.sub(is_64)).mul(k_col));
        if (col == 3) f.addSame(g12_shr.mul(is_64).mul(k_col));
        const d_exp = q[col].add(cAt(cur, C.LT_FLAG).mul(Ops.fromU64(65535).sub(Ops.scale(q[col], 2))));
        f.addSame(active.mul(dst[col].sub(d_exp)));
        prev_srk = k_col;
    }
    assertCarryLessThan(F, f, g12_shr, is_64, diff, rem, p2);
    for (0..4) |i| {
        for (0..4) |j| {
            if (i + j >= 4) f.addSame(g12_shr.mul(q[i].mul(p2[j]))) else if (i + j >= 2) f.addSame(g12_shr.mul(Ops.ONE.sub(is_64)).mul(q[i].mul(p2[j])));
        }
    }

    const eq12 = cAt(cur, C.EQ_FLAG);
    const p2s12 = cAt(cur, C.POW2_S);
    f.addSame(g12_rot.mul(eq12).mul(Ops.ONE.sub(eq12)));
    f.addSame(g12_rot.mul(p2s12).mul(eq12));
    f.addSame(g12_rot.mul(p2s12.mul(cAt(cur, C.INV_LO)).sub(Ops.ONE.sub(eq12))));
    f.addSame(g12_rot.mul(Ops.ONE.sub(is_rotl)).mul(cAt(cur, C.SHIFT_BYTES0).sub(cAt(cur, C.SHIFT_QTOP).mul(wshift).add(p2s12))));
    f.addSame(g12_rot.mul(is_rotl).mul(cAt(cur, C.SHIFT_BYTES0).add(p2s12).sub(cAt(cur, C.SHIFT_QTOP).mul(wshift)).sub(Ops.ONE.sub(eq12).mul(wshift))));
    for (2..4) |i| {
        f.addSame(g12_rot.mul(Ops.ONE.sub(is_64)).mul(rem[i]));
        f.addSame(g12_rot.mul(Ops.ONE.sub(is_64)).mul(diff[i]));
    }
    for (0..3) |i| f.addSame(g12_rot.mul(Ops.ONE.sub(is_64)).mul(q[i]));
    f.addSame(g12_rot.mul(Ops.ONE.sub(is_64)).mul(cAt(cur, C.MUL_K_LO0 + 3)));
    f.addSame(g12_rot.mul(q[3]));
    for (0..4) |i| f.addSame(g12_rot.mul(cAt(cur, C.MUL_K_HI0 + i)));
    assertCarryLessThan(F, f, g12_rot, is_64, diff, rem, p2);
    var prev_rotk = Ops.ZERO;
    for (0..7) |col| {
        var prod = prev_rotk;
        if (col < 4) prod = prod.add(rem[col]);
        for (0..4) |i| {
            if (col >= i and col - i < 4) prod = prod.add(dst[i].mul(p2[col - i]));
        }
        const k_col = if (col < 4) cAt(cur, C.MUL_K_LO0 + col) else q[col - 4];
        const exp = if (col < 2) r0[col] else if (col < 4) is_64.mul(r0[col]).add(Ops.ONE.sub(is_64).mul(rem[col - 2])) else rem[col - 4];
        const active = if (col < 4) g12_rot else g12_rot.mul(is_64);
        f.addSame(active.mul(prod.sub(exp).sub(Ops.scale(k_col, 65536))));
        prev_rotk = k_col;
    }
    f.addSame(g12_rot.mul(is_64).mul(prev_rotk.sub(rem[3])));

    // Class 13: alu_cmp
    const g13 = cAt(cur, C.SEL_CLS0 + 13);
    f.addSame(g13.mul(cAt(cur, C.HALTED_HERE)));
    f.addSame(g13.mul(cAt(cur, C.MICRO_LIMIT)));
    const cm = [_]F{ cAt(cur, C.ALU_Q0), cAt(cur, C.ALU_Q0 + 1), cAt(cur, C.ALU_Q0 + 2), cAt(cur, C.ALU_Q0 + 3), cAt(cur, C.ALU_R0), cAt(cur, C.ALU_R0 + 1) };
    var cms = Ops.ZERO;
    for (cm) |b| {
        f.addSame(g13.mul(b).mul(Ops.ONE.sub(b)));
        cms = cms.add(b);
    }
    f.addSame(g13.mul(cms.sub(Ops.ONE)));

    const is_eqz = cm[0].mul(Ops.ONE.sub(cAt(cur, C.R1_EN)));
    f.addSame(g13.mul(is_eqz).mul(sub));
    f.addSame(g13.mul(Ops.ONE.sub(cm[0])).mul(cAt(cur, C.R1_EN).sub(Ops.ONE)));
    const mode_target = cm[0].mul(cAt(cur, C.R1_EN))
        .add(Ops.scale(cm[1], 2))
        .add(Ops.scale(cm[2], 4))
        .add(Ops.scale(cm[3], 6))
        .add(Ops.scale(cm[4], 8))
        .add(Ops.scale(cm[5], 10));
    f.addSame(g13.mul(sub.add(is_signed).sub(mode_target)));
    f.addSame(g13.mul(Ops.ONE.sub(is_64)).mul(diff[2]));
    f.addSame(g13.mul(Ops.ONE.sub(is_64)).mul(diff[3]));
    assertPort(F, f, g13.mul(is_eqz), cur, R0, dec.SPACE_STACK, sp.sub(Ops.ONE));
    assertPortDisabled(F, f, g13.mul(is_eqz), cur, R1);
    assertPort(F, f, g13.mul(is_eqz), cur, W0, dec.SPACE_STACK, sp.sub(Ops.ONE));
    assertPort(F, f, g13.mul(Ops.ONE.sub(is_eqz)), cur, R0, dec.SPACE_STACK, sp.sub(Ops.fromU64(2)));
    assertPort(F, f, g13.mul(Ops.ONE.sub(is_eqz)), cur, R1, dec.SPACE_STACK, sp.sub(Ops.ONE));
    assertPort(F, f, g13.mul(Ops.ONE.sub(is_eqz)), cur, W0, dec.SPACE_STACK, sp.sub(Ops.fromU64(2)));
    f.addTrans(g13.mul(cAt(nxt, C.SP).sub(sp.sub(Ops.ONE.sub(is_eqz)))));
    f.addTrans(g13.mul(cAt(nxt, C.PC).sub(fall)));
    f.addTrans(g13.mul(cAt(nxt, C.FP).sub(fp)));

    const top_ua_exp = (r0[1].add(is_64.mul(r0[3].sub(r0[1])))).add(is_signed.mul(Ops.fromU64(32768)).mul(Ops.ONE.sub(Ops.scale(sa, 2))));
    const top_ub_exp = (r1[1].add(is_64.mul(r1[3].sub(r1[1])))).add(is_signed.mul(Ops.fromU64(32768)).mul(Ops.ONE.sub(Ops.scale(sx, 2))));
    f.addSame(g13.mul(cAt(cur, C.MUL_K_LO0).sub(top_ua_exp)));
    f.addSame(g13.mul(cAt(cur, C.MUL_K_LO0 + 1).sub(top_ub_exp)));

    const eq_f = cAt(cur, C.EQ_FLAG);
    const lt_f = cAt(cur, C.LT_FLAG);
    f.addSame(g13.mul(eq_f).mul(lt_f));
    const diff_sum = diff[0].add(diff[1]).add(diff[2]).add(diff[3]);
    f.addSame(g13.mul(Ops.ONE.sub(eq_f)).mul(Ops.ONE.sub(lt_f)).mul(diff_sum.mul(cAt(cur, C.INV_NZ_X)).sub(Ops.ONE)));

    var cin = lt_f;
    for (0..4) |col| {
        const cout = cAt(cur, C.ALU_CARRY0 + col);
        f.addSame(g13.mul(cout).mul(Ops.ONE.sub(cout)));
        const ua_c = if (col == 1) r0[1].add(Ops.ONE.sub(is_64).mul(cAt(cur, C.MUL_K_LO0).sub(r0[1]))) else if (col == 3) cAt(cur, C.MUL_K_LO0) else r0[col];
        const ub_c = if (col == 1) r1[1].add(Ops.ONE.sub(is_64).mul(cAt(cur, C.MUL_K_LO0 + 1).sub(r1[1]))) else if (col == 3) cAt(cur, C.MUL_K_LO0 + 1) else r1[col];
        const left = ub_c.add(lt_f.mul(ua_c.sub(ub_c)));
        const right = ua_c.add(lt_f.mul(ub_c.sub(ua_c)));
        const active = if (col < 2) g13 else g13.mul(is_64);
        f.addSame(active.mul(eq_f).mul(ua_c.sub(ub_c)));
        f.addSame(active.mul(eq_f).mul(diff[col]));
        f.addSame(active.mul(Ops.ONE.sub(eq_f)).mul(cin.add(left).add(diff[col]).sub(right).sub(Ops.scale(cout, 65536))));
        if (col == 1) f.addSame(g13.mul(Ops.ONE.sub(is_64)).mul(cout));
        if (col == 3) f.addSame(g13.mul(is_64).mul(cout));
        cin = cout;
    }

    const res_bit = cm[0].mul(eq_f).add(cm[1].mul(Ops.ONE.sub(eq_f))).add(cm[2].mul(lt_f))
        .add(cm[3].mul(Ops.ONE.sub(eq_f).sub(lt_f))).add(cm[4].mul(eq_f.add(lt_f))).add(cm[5].mul(Ops.ONE.sub(lt_f)));
    f.addSame(g13.mul(dst[0].sub(res_bit)));
    for (1..4) |i| f.addSame(g13.mul(dst[i]));
    assertLimbsEq(F, f, g13, readPortLimbs(F, cur, C.writePort(0)), dst);
}
