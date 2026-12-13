const std = @import("std");
const gl = @import("goldilocks.zig");
const dec = @import("wasm_decoder.zig");
const pvk = @import("wasm_program_vk.zig");
const schema = @import("trace_schema.zig");
const vm = @import("wasm_trace_vm.zig");
const tt = @import("trace_table.zig");
const aw = @import("alu_witness.zig");
const alu = @import("air_cpu_alu.zig");
const ctrl = @import("air_cpu_ctrl.zig");
const mem = @import("air_cpu_mem.zig");

pub const Fp = schema.Fp;
pub const Fp2 = gl.Fp2;
const C = schema.CpuCol;
const R0 = C.readPort(0);
const R1 = C.readPort(1);
const R2 = C.readPort(2);
const W0 = C.writePort(0);
const W1 = C.writePort(1);

pub const FieldOps = alu.FieldOps;
pub const FailKind = alu.FailKind;
pub const ConstraintFailure = alu.ConstraintFailure;
pub const ConstraintFolder = alu.ConstraintFolder;
pub const ArrayRowView = alu.ArrayRowView;
const cAt = alu.cAt;
const checkBinary = alu.checkBinary;
const assertPort = alu.assertPort;
const assertPortDisabled = alu.assertPortDisabled;
const assertLimbsEq = alu.assertLimbsEq;
const readPortLimbs = alu.readPortLimbs;
const readCol4 = alu.readCol4;
const assertTransState = alu.assertTransState;

pub const PublicBoundaryInputs = struct {
    entry_pc: u64,
    init_pages: u64,
    max_pages: u64,
    expected_output: [4]Fp,
    exec_domain_len: usize,
    rom_domain_len: usize,
    init_domain_len: usize,
    lookup_domain_len: usize,
};

fn checkPortInactive(comptime F: type, f: anytype, cur: anytype, p: schema.PortCols) void {
    const Ops = FieldOps(F);
    const inv = Ops.ONE.sub(cAt(cur, p.en));
    f.addSame(inv.mul(cAt(cur, p.space)));
    f.addSame(inv.mul(cAt(cur, p.addr)));
    for (0..4) |i| f.addSame(inv.mul(cAt(cur, p.l0 + i)));
}

fn checkByteRecomp(comptime F: type, f: anytype, en: F, cur: anytype, val_base: usize, bytes_base: usize) void {
    const Ops = FieldOps(F);
    for (0..4) |i| {
        const rec = cAt(cur, bytes_base + i * 2).add(Ops.scale(cAt(cur, bytes_base + i * 2 + 1), 256));
        f.addSame(en.mul(cAt(cur, val_base + i).sub(rec)));
    }
}

pub fn evalCpuBoundaryConstraints(comptime F: type, f: anytype, cur: anytype, pub_in: PublicBoundaryInputs) void {
    const Ops = FieldOps(F);
    f.addB0(cAt(cur, C.SEL_REAL).sub(Ops.ONE));
    f.addB0(cAt(cur, C.CLK).sub(Ops.ONE));
    f.addB0(cAt(cur, C.PC).sub(Ops.fromU64(pub_in.entry_pc)));
    f.addB0(cAt(cur, C.SP));
    f.addB0(cAt(cur, C.FP).sub(Ops.ONE));
    f.addB0(cAt(cur, C.BD));
    f.addB0(cAt(cur, C.MEM_PAGES).sub(Ops.fromU64(pub_in.init_pages)));
    f.addB0(cAt(cur, C.SEL_MICRO0).sub(Ops.ONE));
    f.addB0(cAt(cur, C.MICRO_IDX));

    f.addBlast(cAt(cur, C.SEL_REAL).mul(Ops.ONE.sub(cAt(cur, C.HALTED_HERE))));
    for (0..4) |i| f.addBlast(cAt(cur, C.OUT0 + i).sub(Ops.fromFp(pub_in.expected_output[i])));
}

pub fn evalCpuRowConstraints(comptime F: type, f: anytype, cur: anytype, nxt: anytype, pub_in: PublicBoundaryInputs) void {
    evalStructuralAndMicro(F, f, cur, nxt);
    evalMemLocalGlobalConst(F, f, cur, nxt, pub_in);
    ctrl.evalBranchAndCall(F, f, cur, nxt);
    alu.evalAluAddMulBitConv(F, f, cur, nxt);
    alu.evalAluDivShiftCmp(F, f, cur, nxt);
}

fn evalStructuralAndMicro(comptime F: type, f: anytype, cur: anytype, nxt: anytype) void {
    const Ops = FieldOps(F);
    const bool_cols = [_]usize{
        C.SEL_REAL,     C.HALTED_HERE,     C.IS_64,          C.IS_SIGNED,
        C.IS_FUNC_EXIT, C.IS_BRANCH_TAKEN, C.IS_FINAL_MICRO, C.EQ_FLAG,
        C.LT_FLAG,      C.SIGN_A,          C.SIGN_X,         C.IS_DEFAULT_BR,
        C.R0_EN,        C.R1_EN,           C.R2_EN,          C.R3_EN,
        C.W0_EN,        C.W1_EN,           C.EN_POW2,        C.EN_BIT_LO,
        C.EN_BIT_HI,    C.EN_CMP_BYTES,    C.EN_Q_BYTES,     C.EN_R_BYTES,
        C.EN_MUL_K,     C.EN_SIGN_A,       C.EN_SIGN_X,      C.EN_SHIFT_BYTES,
        C.EN_SHIFT_I32, C.EN_ACC_BYTES,
    };
    for (bool_cols) |col| checkBinary(F, f, cAt(cur, col));
    for (0..schema.NUM_OP_CLASSES) |i| checkBinary(F, f, cAt(cur, C.SEL_CLS0 + i));
    for (0..schema.NUM_MICRO_OPS) |i| checkBinary(F, f, cAt(cur, C.SEL_MICRO0 + i));

    const sel = cAt(cur, C.SEL_REAL);
    var cls_sum = Ops.ZERO;
    var cls_w = Ops.ZERO;
    for (0..schema.NUM_OP_CLASSES) |i| {
        const s = cAt(cur, C.SEL_CLS0 + i);
        cls_sum = cls_sum.add(s);
        cls_w = cls_w.add(Ops.scale(s, i));
    }
    f.addSame(cls_sum.sub(sel));
    f.addSame(cAt(cur, C.OP_CLASS).sub(cls_w));

    var mop_sum = Ops.ZERO;
    var mop_w = Ops.ZERO;
    for (0..schema.NUM_MICRO_OPS) |i| {
        const s = cAt(cur, C.SEL_MICRO0 + i);
        mop_sum = mop_sum.add(s);
        mop_w = mop_w.add(Ops.scale(s, i));
    }
    f.addSame(mop_sum.sub(sel));
    f.addSame(cAt(cur, C.MICRO_OP).sub(mop_w));

    const not_sel = Ops.ONE.sub(sel);
    f.addSame(not_sel.mul(cAt(cur, C.HALTED_HERE)));
    f.addSame(not_sel.mul(cAt(cur, C.IS_BRANCH_TAKEN)));
    f.addSame(not_sel.mul(cAt(cur, C.IS_FINAL_MICRO)));
    for (0..4) |pi| {
        const p = C.readPort(pi);
        f.addSame(not_sel.mul(cAt(cur, p.en)));
        checkPortInactive(F, f, cur, p);
    }
    for (0..2) |pi| {
        const p = C.writePort(pi);
        f.addSame(not_sel.mul(cAt(cur, p.en)));
        checkPortInactive(F, f, cur, p);
    }

    const is_exec = cAt(cur, C.SEL_MICRO0);
    const is_m1 = cAt(cur, C.SEL_MICRO0 + 1);
    const is_m2 = cAt(cur, C.SEL_MICRO0 + 2);
    const is_m3 = cAt(cur, C.SEL_MICRO0 + 3);
    const c5 = cAt(cur, C.SEL_CLS0 + 5);
    const c6 = cAt(cur, C.SEL_CLS0 + 6);
    const c7 = cAt(cur, C.SEL_CLS0 + 7);
    const w1_allowed = is_exec.mul(c7).mul(Ops.ONE.sub(cAt(cur, C.ALU_Q0))).add(is_m3);
    f.addSame(sel.sub(w1_allowed).mul(cAt(cur, W1.en)));
    const c9 = cAt(cur, C.SEL_CLS0 + 9);
    const c10 = cAt(cur, C.SEL_CLS0 + 10);
    const c11 = cAt(cur, C.SEL_CLS0 + 11);
    const c12 = cAt(cur, C.SEL_CLS0 + 12);
    const c13 = cAt(cur, C.SEL_CLS0 + 13);
    const c14 = cAt(cur, C.SEL_CLS0 + 14);
    const is_64 = cAt(cur, C.IS_64);
    const is_call_param = c7.mul(is_m1);
    const is_mem_bulk = c5.mul(is_m1);
    const is_load_limb = c5.mul(is_m2);
    const is_pop_step = c14.mul(is_m2);
    const is_store_limb = is_m3;
    const is_cnt_conv = c14.mul(cAt(cur, C.ALU_R0 + 1).add(cAt(cur, C.ALU_R0 + 2)));
    const is_ctz_conv = c14.mul(cAt(cur, C.ALU_R0 + 2));
    const is_mem_bulk_exec = is_exec.mul(c5).mul(cAt(cur, C.ALU_CARRY0 + 2).add(cAt(cur, C.ALU_CARRY0 + 3)));

    // mem_op (class 5) uses m1..m3; ctrl_call (class 7) uses m1; alu_conv (class 14) uses m2.
    f.addSame((sel.sub(is_exec)).mul(sel.sub(c5).sub(c7).sub(c14)));
    f.addSame(is_m1.mul(Ops.ONE.sub(c5).sub(c7)));
    f.addSame(is_m2.mul(Ops.ONE.sub(c5).sub(c14)));
    f.addSame(is_m3.mul(Ops.ONE.sub(c5)));

    f.addSame(cAt(cur, C.EN_CMP_BYTES).sub(is_exec.mul(c5.add(c6).add(c10).add(c12).add(c13)).add(is_cnt_conv).add(is_call_param)));
    f.addSame(cAt(cur, C.EN_Q_BYTES).sub(is_exec.mul(c10.add(c12))));
    f.addSame(cAt(cur, C.EN_R_BYTES).sub(cAt(cur, C.EN_Q_BYTES)));
    f.addSame(cAt(cur, C.EN_POW2).sub(c12.add(is_cnt_conv)));
    f.addSame(cAt(cur, C.EN_BIT_LO).sub(c11));
    f.addSame(cAt(cur, C.EN_BIT_HI).sub(c11.mul(is_64)));
    const is_fin_load = is_load_limb.mul(cAt(cur, C.IS_FINAL_MICRO));
    const is_std_conv = c14.mul(is_exec.sub(cAt(cur, C.ALU_R0 + 1)).sub(cAt(cur, C.ALU_R0 + 2)).sub(cAt(cur, C.ALU_R0 + 3)));
    f.addSame(cAt(cur, C.EN_SIGN_A).sub(c10.add(c12).add(c13).add(is_std_conv).add(is_fin_load)));
    f.addSame(cAt(cur, C.EN_SIGN_X).sub(c10.add(c13)));
    f.addSame(cAt(cur, C.EN_SHIFT_BYTES).sub(cAt(cur, C.EN_POW2)));
    f.addSame(cAt(cur, C.EN_SHIFT_I32).sub(cAt(cur, C.EN_SHIFT_BYTES).mul(Ops.ONE.sub(is_64))));
    f.addSame(cAt(cur, C.EN_ACC_BYTES).sub(c10.add(is_store_limb).add(is_ctz_conv).add(is_mem_bulk).add(is_pop_step)));
    f.addSame(cAt(cur, C.EN_MUL_K).sub(c9.add(c10).add(c12).add(is_cnt_conv).add(is_mem_bulk_exec).add(is_pop_step)));

    checkByteRecomp(F, f, sel, cur, C.DST0, C.DST_BYTES0);
    checkByteRecomp(F, f, cAt(cur, C.EN_CMP_BYTES), cur, C.CMP_DIFF0, C.CMP_BYTES0);
    checkByteRecomp(F, f, cAt(cur, C.EN_Q_BYTES), cur, C.ALU_Q0, C.Q_BYTES0);
    checkByteRecomp(F, f, cAt(cur, C.EN_R_BYTES), cur, C.ALU_R0, C.R_BYTES0);
    checkByteRecomp(F, f, cAt(cur, C.EN_MUL_K), cur, C.MUL_K_LO0, C.MUL_K_BYTES0);
    checkByteRecomp(F, f, cAt(cur, C.EN_ACC_BYTES), cur, C.ACC0, C.ACC_BYTES0);

    // Bijective 15-bit sign extraction: top_limb = b_lo + 256*r7 + 32768*sign with r7 + 128 in U8.
    const en_sa = cAt(cur, C.EN_SIGN_A);
    const en_sa_std = c10.add(c12).add(c13);
    const use_hi_a = is_64;
    const top_a = cAt(cur, R0.l0 + 1).add(use_hi_a.mul(cAt(cur, R0.l0 + 3).sub(cAt(cur, R0.l0 + 1))));
    const sign_a_rec = cAt(cur, C.SIGN_BYTES0).add(Ops.scale(cAt(cur, C.SIGN_BYTES0 + 1), 256)).add(Ops.scale(cAt(cur, C.SIGN_A), 32768));
    f.addSame(en_sa_std.mul(top_a.sub(sign_a_rec)));
    f.addSame(en_sa.mul(cAt(cur, C.SIGN_BYTES0 + 2).sub(cAt(cur, C.SIGN_BYTES0 + 1)).sub(Ops.fromU64(128))));

    const en_sx = cAt(cur, C.EN_SIGN_X);
    const top_x = cAt(cur, R1.l0 + 1).add(is_64.mul(cAt(cur, R1.l0 + 3).sub(cAt(cur, R1.l0 + 1))));
    const sign_x_rec = cAt(cur, C.SIGN_BYTES0 + 3).add(Ops.scale(cAt(cur, C.SIGN_BYTES0 + 4), 256)).add(Ops.scale(cAt(cur, C.SIGN_X), 32768));
    f.addSame(en_sx.mul(top_x.sub(sign_x_rec)));
    f.addSame(en_sx.mul(cAt(cur, C.SIGN_BYTES0 + 5).sub(cAt(cur, C.SIGN_BYTES0 + 4)).sub(Ops.fromU64(128))));

    const mlimit = cAt(cur, C.MICRO_LIMIT);
    const midx = cAt(cur, C.MICRO_IDX);
    const is_final = cAt(cur, C.IS_FINAL_MICRO);
    f.addSame(is_exec.mul(midx));
    f.addSame(is_exec.mul(is_final).mul(mlimit));
    f.addSame(is_exec.mul(Ops.ONE.sub(is_final)).mul(mlimit.mul(cAt(cur, C.INV_LO)).sub(Ops.ONE)));
    const non_exec = sel.sub(is_exec);
    const rem_micro = mlimit.sub(Ops.ONE).sub(midx);
    f.addSame(non_exec.mul(is_final).mul(rem_micro));
    f.addSame(non_exec.mul(Ops.ONE.sub(is_final)).mul(rem_micro.mul(cAt(cur, C.INV_LO)).sub(Ops.ONE)));
    f.addSame(non_exec.mul(cAt(cur, C.HALTED_HERE)));

    const n_sel = cAt(nxt, C.SEL_REAL);
    const c067 = cAt(cur, C.SEL_CLS0).add(cAt(cur, C.SEL_CLS0 + 6)).add(cAt(cur, C.SEL_CLS0 + 7));
    f.addSame(Ops.ONE.sub(c067).mul(cAt(cur, C.HALTED_HERE)));
    f.addTrans(n_sel.mul(not_sel));
    f.addTrans(sel.mul(n_sel.sub(Ops.ONE.sub(cAt(cur, C.HALTED_HERE)))));
    f.addTrans(n_sel.mul(Ops.ONE.sub(c067)).mul(cAt(nxt, C.BD).sub(cAt(cur, C.BD))));
    f.addTrans(n_sel.mul(Ops.ONE.sub(cAt(cur, C.SEL_CLS0 + 5))).mul(cAt(nxt, C.MEM_PAGES).sub(cAt(cur, C.MEM_PAGES))));
    for (0..4) |i| f.addTrans(Ops.ONE.sub(n_sel).mul(cAt(nxt, C.OUT0 + i).sub(cAt(cur, C.OUT0 + i))));

    f.addTrans(n_sel.mul(cAt(nxt, C.CLK).sub(cAt(cur, C.CLK)).sub(Ops.ONE)));
    f.addTrans(n_sel.mul(is_final).mul(cAt(nxt, C.SEL_MICRO0).sub(Ops.ONE)));
    f.addTrans(n_sel.mul(is_final.add(is_exec)).mul(cAt(nxt, C.MICRO_IDX)));

    const cont_micro = n_sel.mul(Ops.ONE.sub(is_final));
    f.addTrans(n_sel.mul(non_exec).mul(Ops.ONE.sub(is_final)).mul(cAt(nxt, C.MICRO_IDX).sub(midx).sub(Ops.ONE)));
    for ([_]usize{ C.PC, C.CASE_IDX, C.BD, C.MEM_PAGES, C.MICRO_LIMIT, C.OP_CLASS, C.SUB_OP, C.IS_64, C.IS_SIGNED }) |col| {
        f.addTrans(cont_micro.mul(cAt(nxt, col).sub(cAt(cur, col))));
    }
    const cont_ls = is_load_limb.add(is_store_limb).mul(Ops.ONE.sub(is_final));
    for ([_]usize{ C.MICRO_OP, C.SP, C.FP }) |col| f.addTrans(cont_ls.mul(cAt(nxt, col).sub(cAt(cur, col))));
    const cont_cp = is_call_param.mul(Ops.ONE.sub(is_final));
    f.addTrans(cont_cp.mul(cAt(nxt, C.SEL_MICRO0 + 1).sub(Ops.ONE)));
    f.addTrans(cont_cp.mul(cAt(nxt, C.SP).sub(cAt(cur, C.SP))));
    f.addTrans(cont_cp.mul(cAt(nxt, C.FP).sub(cAt(cur, C.FP))));
    f.addSame(is_call_param.mul(cAt(cur, C.EA)));
}

fn evalMemLocalGlobalConst(comptime F: type, f: anytype, cur: anytype, nxt: anytype, pub_in: PublicBoundaryInputs) void {
    const Ops = FieldOps(F);
    const sp = cAt(cur, C.SP);
    const fp = cAt(cur, C.FP);
    const fall = cAt(cur, C.FALLTHROUGH_PC);
    const sub = cAt(cur, C.SUB_OP);
    const is_64 = cAt(cur, C.IS_64);
    const sp_m1 = sp.sub(Ops.ONE);

    // Class 1: const_op
    const g1 = cAt(cur, C.SEL_CLS0 + 1);
    f.addSame(g1.mul(cAt(cur, C.HALTED_HERE)));
    f.addSame(g1.mul(cAt(cur, C.MICRO_LIMIT)));
    f.addSame(g1.mul(sub.sub(is_64)));
    assertPortDisabled(F, f, g1, cur, R0);
    assertPort(F, f, g1, cur, W0, dec.SPACE_STACK, sp);
    f.addSame(g1.mul(cAt(cur, W0.l0).sub(cAt(cur, C.IMM0))));
    f.addSame(g1.mul(cAt(cur, W0.l0 + 1).sub(cAt(cur, C.IMM1))));
    f.addSame(g1.mul(Ops.ONE.sub(is_64)).mul(cAt(cur, W0.l0 + 2)));
    f.addSame(g1.mul(Ops.ONE.sub(is_64)).mul(cAt(cur, W0.l0 + 3)));
    f.addSame(g1.mul(is_64).mul(cAt(cur, W0.l0 + 2).sub(cAt(cur, C.IMM2))));
    f.addSame(g1.mul(is_64).mul(cAt(cur, W0.l0 + 3).sub(cAt(cur, C.IMM3))));
    assertLimbsEq(F, f, g1, readCol4(F, cur, C.DST0), readPortLimbs(F, cur, W0));
    assertTransState(F, f, g1, nxt, fall, sp.add(Ops.ONE), fp);

    // Class 2: local_op (0=get, 1=set, 2=tee)
    const g2 = cAt(cur, C.SEL_CLS0 + 2);
    f.addSame(g2.mul(cAt(cur, C.HALTED_HERE)));
    f.addSame(g2.mul(cAt(cur, C.MICRO_LIMIT)));
    f.addSame(g2.mul(sub).mul(sub.sub(Ops.ONE)).mul(sub.sub(Ops.fromU64(2))));
    const is_lget = sub.sub(Ops.ONE).mul(sub.sub(Ops.fromU64(2))).mul(Ops.INV2);
    const is_lset = sub.mul(Ops.fromU64(2).sub(sub));
    const is_ltee = sub.mul(sub.sub(Ops.ONE)).mul(Ops.INV2);
    const local_addr = Ops.scale(fp, dec.MAX_LOCALS_PER_FUNC).add(cAt(cur, C.IMM0));
    assertPort(F, f, g2.mul(is_lget), cur, R0, dec.SPACE_LOCAL, local_addr);
    assertPort(F, f, g2.mul(is_lget), cur, W0, dec.SPACE_STACK, sp);
    assertPort(F, f, g2.mul(is_lset.add(is_ltee)), cur, R0, dec.SPACE_STACK, sp_m1);
    assertPort(F, f, g2.mul(is_lset.add(is_ltee)), cur, W0, dec.SPACE_LOCAL, local_addr);
    assertLimbsEq(F, f, g2, readPortLimbs(F, cur, W0), readPortLimbs(F, cur, R0));
    assertLimbsEq(F, f, g2, readCol4(F, cur, C.DST0), readPortLimbs(F, cur, W0));
    assertTransState(F, f, g2, nxt, fall, sp.add(is_lget).sub(is_lset), fp);

    // Class 3: global_op (0=get, 1=set)
    const g3 = cAt(cur, C.SEL_CLS0 + 3);
    f.addSame(g3.mul(cAt(cur, C.HALTED_HERE)));
    f.addSame(g3.mul(cAt(cur, C.MICRO_LIMIT)));
    f.addSame(g3.mul(sub).mul(Ops.ONE.sub(sub)));
    assertPort(F, f, g3.mul(Ops.ONE.sub(sub)), cur, R0, dec.SPACE_GLOBAL, cAt(cur, C.IMM0));
    assertPort(F, f, g3.mul(Ops.ONE.sub(sub)), cur, W0, dec.SPACE_STACK, sp);
    assertPort(F, f, g3.mul(sub), cur, R0, dec.SPACE_STACK, sp_m1);
    assertPort(F, f, g3.mul(sub), cur, W0, dec.SPACE_GLOBAL, cAt(cur, C.IMM0));
    assertLimbsEq(F, f, g3, readPortLimbs(F, cur, W0), readPortLimbs(F, cur, R0));
    assertLimbsEq(F, f, g3, readCol4(F, cur, C.DST0), readPortLimbs(F, cur, W0));
    assertTransState(F, f, g3, nxt, fall, sp.add(Ops.ONE.sub(Ops.scale(sub, 2))), fp);

    // Class 4: stack_op (0=drop, 1=select)
    const g4 = cAt(cur, C.SEL_CLS0 + 4);
    f.addSame(g4.mul(cAt(cur, C.HALTED_HERE)));
    f.addSame(g4.mul(cAt(cur, C.MICRO_LIMIT)));
    f.addSame(g4.mul(sub).mul(Ops.ONE.sub(sub)));
    const g4_sel = g4.mul(sub);
    assertPort(F, f, g4.mul(Ops.ONE.sub(sub)), cur, R0, dec.SPACE_STACK, sp_m1);
    assertPortDisabled(F, f, g4.mul(Ops.ONE.sub(sub)), cur, W0);
    assertPort(F, f, g4_sel, cur, R0, dec.SPACE_STACK, sp.sub(Ops.fromU64(3)));
    assertPort(F, f, g4_sel, cur, R1, dec.SPACE_STACK, sp.sub(Ops.fromU64(2)));
    assertPort(F, f, g4_sel, cur, R2, dec.SPACE_STACK, sp_m1);
    assertPort(F, f, g4_sel, cur, W0, dec.SPACE_STACK, sp.sub(Ops.fromU64(3)));
    const sel_cond = cAt(cur, R2.l0).add(Ops.scale(cAt(cur, R2.l0 + 1), 65536));
    const sel_eq = cAt(cur, C.EQ_FLAG);
    f.addSame(g4_sel.mul(sel_eq).mul(sel_cond));
    f.addSame(g4_sel.mul(Ops.ONE.sub(sel_eq)).mul(sel_cond.mul(cAt(cur, C.INV_LO)).sub(Ops.ONE)));
    for (0..4) |i| f.addSame(g4_sel.mul(cAt(cur, W0.l0 + i).sub(cAt(cur, R0.l0 + i).mul(Ops.ONE.sub(sel_eq)).add(cAt(cur, R1.l0 + i).mul(sel_eq)))));
    assertLimbsEq(F, f, g4_sel, readCol4(F, cur, C.DST0), readPortLimbs(F, cur, W0));
    assertTransState(F, f, g4, nxt, fall, sp.sub(Ops.ONE).sub(sub), fp);

    mem.evalMemoryOps(F, f, cur, nxt, pub_in.max_pages);
}

fn evalAllRowsForTest(prog: *const pvk.PreparedProgram, exec: *const vm.WasmExecutionTrace, tr: *const tt.MultiChipTrace) ?struct { row: usize, fail: ConstraintFailure } {
    const pub_in: PublicBoundaryInputs = .{
        .entry_pc = exec.export_info.entry_pc,
        .init_pages = prog.vk.init_pages,
        .max_pages = prog.vk.max_pages,
        .expected_output = blk: {
            const l = aw.u64ToU16Limbs(exec.output_u64);
            break :blk .{ Fp.init(l[0]), Fp.init(l[1]), Fp.init(l[2]), Fp.init(l[3]) };
        },
        .exec_domain_len = tr.exec_domain_len,
        .rom_domain_len = tr.rom_domain_len,
        .init_domain_len = tr.init_mem_domain_len,
        .lookup_domain_len = tr.lookup_domain_len,
    };
    const Folder = ConstraintFolder(Fp, true);
    const n = tr.exec_domain_len;
    const cols: []const []const Fp = &tr.exec_cols;

    var bf = Folder.init(Fp2.ONE);
    evalCpuBoundaryConstraints(Fp, &bf, ArrayRowView{ .cols = cols, .row = 0 }, pub_in);
    if (bf.first_fail) |fail| if (fail.kind == .b0) return .{ .row = 0, .fail = fail };
    var bl = Folder.init(Fp2.ONE);
    evalCpuBoundaryConstraints(Fp, &bl, ArrayRowView{ .cols = cols, .row = n - 1 }, pub_in);
    if (bl.first_fail) |fail| if (fail.kind == .blast) return .{ .row = n - 1, .fail = fail };
    for (0..n) |r| {
        var rf = Folder.init(Fp2.ONE);
        const cur = ArrayRowView{ .cols = cols, .row = r };
        const nxt = ArrayRowView{ .cols = cols, .row = (r + 1) % n };
        evalCpuRowConstraints(Fp, &rf, cur, nxt, pub_in);
        if (rf.first_fail) |fail| {
            if (fail.kind == .same or (fail.kind == .trans and r + 1 < n)) return .{ .row = r, .fail = fail };
        }
    }
    return null;
}

fn checkValidProgramTrace(alloc: std.mem.Allocator, wasm: []const u8, fn_name: []const u8, args: []const i64) !void {
    var prog = try pvk.PreparedProgram.compile(alloc, wasm);
    defer prog.deinit();
    var exec = try vm.TraceVm.executeExport(alloc, &prog, fn_name, args);
    defer exec.deinit();
    var tr = try tt.MultiChipTrace.build(alloc, &prog, &exec);
    defer tr.deinit();
    if (evalAllRowsForTest(&prog, &exec, &tr) != null) return error.ConstraintCheckFailed;
}

const complex_test_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x0A, 0x02, 0x60, 0x01, 0x7F, 0x01, 0x7F, 0x60, 0x00, 0x01, 0x7E,
    0x03, 0x03, 0x02, 0x00, 0x01, 0x05, 0x04, 0x01, 0x01, 0x01, 0x04, 0x06, 0x06, 0x01, 0x7F, 0x01, 0x41, 0x05, 0x0B, 0x07,
    0x07, 0x01, 0x03, 'r',  'u',  'n',  0x00, 0x00, 0x0A, 0x33, 0x02, 0x2C, 0x00, 0x41, 0x20, 0x20, 0x00, 0x36, 0x02, 0x00,
    0x41, 0x20, 0x28, 0x02, 0x00, 0x41, 0x02, 0x76, 0x41, 0x03, 0x71, 0x23, 0x00, 0x6A, 0x10, 0x01, 0xA7, 0x6A, 0x41, 0x7D,
    0x6D, 0x02, 0x40, 0x20, 0x00, 0x0E, 0x01, 0x00, 0x00, 0x0B, 0x41, 0x01, 0x40, 0x00, 0x1A, 0x0B, 0x04, 0x00, 0x42, 0x11,
    0x0B,
};

const fib_test_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03, 'f',  'i',  'b',  0x00, 0x00, 0x0A, 0x33, 0x01,
    0x31, 0x01, 0x03, 0x7F, 0x41, 0x00, 0x21, 0x01, 0x41, 0x01, 0x21, 0x02, 0x02, 0x40, 0x03, 0x40,
    0x20, 0x00, 0x45, 0x0D, 0x01, 0x20, 0x01, 0x20, 0x02, 0x6A, 0x21, 0x03, 0x20, 0x02, 0x21, 0x01,
    0x20, 0x03, 0x21, 0x02, 0x20, 0x00, 0x41, 0x01, 0x6B, 0x21, 0x00, 0x0C, 0x00, 0x0B, 0x0B, 0x20,
    0x01, 0x0B,
};

const multi_call_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x0C, 0x02, 0x60, 0x02, 0x7E, 0x7E, 0x01, 0x7E, 0x60, 0x01, 0x7F, 0x01, 0x7E,
    0x03, 0x03, 0x02, 0x00, 0x01, 0x05, 0x04, 0x01, 0x01, 0x01, 0x02, 0x07, 0x06, 0x01, 0x02, 'g',  'o',  0x00, 0x01, 0x0A, 0x57, 0x02,
    0x23, 0x01, 0x01, 0x7E, 0x20, 0x00, 0x20, 0x01, 0x7E, 0x21, 0x02, 0x20, 0x02, 0x42, 0x05, 0x7F, 0x20, 0x02, 0x42, 0x03, 0x81, 0x7C,
    0x20, 0x00, 0x42, 0x01, 0x87, 0x7C, 0x20, 0x01, 0x42, 0x02, 0x86, 0x7C, 0x0F, 0x0B, 0x31, 0x00, 0x41, 0x10, 0x42, 0x79, 0x42, 0x03,
    0x10, 0x00, 0x37, 0x03, 0x00, 0x41, 0x10, 0x29, 0x03, 0x00, 0x42, 0x0A, 0x42, 0x14, 0x20, 0x00, 0x1B, 0x7C, 0x3F, 0x00, 0x1A, 0x41,
    0x05, 0x40, 0x00, 0x1A, 0x02, 0x40, 0x41, 0x09, 0x0E, 0x01, 0x00, 0x00, 0x0B, 0x20, 0x00, 0x04, 0x40, 0x01, 0x0B, 0x0B,
};

const adv_test_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7E, 0x01, 0x7E,
    0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x07, 0x05, 0x01, 0x01, 'a',  0x00, 0x00,
    0x0C, 0x01, 0x01, 0x0A, 0x7C, 0x01, 0x7A, 0x01, 0x01, 0x7F, 0x41, 0x00, 0x41, 0x2A, 0x41, 0x04,
    0xFC, 0x0B, 0x00, 0x41, 0x01, 0x41, 0x35, 0x3A, 0x00, 0x00, 0x41, 0x02, 0x41, 0x00, 0x41, 0x03,
    0xFC, 0x0A, 0x00, 0x00, 0x41, 0x00, 0x41, 0x02, 0x41, 0x02, 0xFC, 0x0A, 0x00, 0x00, 0x41, 0x00,
    0x41, 0x00, 0x41, 0x00, 0xFC, 0x0A, 0x00, 0x00, 0x41, 0x00, 0x41, 0x00, 0x41, 0x00, 0xFC, 0x0B,
    0x00, 0x41, 0x02, 0x28, 0x02, 0x00, 0x41, 0x07, 0x77, 0x41, 0x00, 0x78, 0x41, 0x23, 0x78, 0x22,
    0x01, 0x67, 0x20, 0x01, 0x68, 0x6A, 0x20, 0x01, 0x69, 0x6A, 0x41, 0x00, 0x67, 0x41, 0x00, 0x68,
    0x6A, 0x41, 0x00, 0x69, 0x6A, 0x6A, 0xAD, 0x20, 0x00, 0x42, 0x0D, 0x89, 0x42, 0xC0, 0x00, 0x8A,
    0x42, 0xC3, 0x00, 0x8A, 0x22, 0x00, 0x79, 0x20, 0x00, 0x7A, 0x7C, 0x20, 0x00, 0x7B, 0x7C, 0x7C,
    0x0B, 0x0B, 0x07, 0x01, 0x00, 0x41, 0x10, 0x0B, 0x01, 0x77,
};

test "cpu air validates complex, fib, call/locals, i64, mem.grow, and br_table traces" {
    const alloc = std.testing.allocator;
    try checkValidProgramTrace(alloc, &complex_test_wasm, "run", &.{16});
    try checkValidProgramTrace(alloc, &fib_test_wasm, "fib", &.{10});
    try checkValidProgramTrace(alloc, &multi_call_wasm, "go", &.{0});
    try checkValidProgramTrace(alloc, &multi_call_wasm, "go", &.{1});
    try checkValidProgramTrace(alloc, &adv_test_wasm, "a", &.{0});
    try checkValidProgramTrace(alloc, &adv_test_wasm, "a", &.{@bitCast(@as(u64, 0x8001_0001_0000_0008))});
}

test "cpu air constraints have polynomial degree at most 5" {
    const alloc = std.testing.allocator;
    const n_cols = schema.NUM_EXEC_MAIN_COLS;
    const a_cur = try alloc.alloc(Fp2, n_cols);
    defer alloc.free(a_cur);
    const b_cur = try alloc.alloc(Fp2, n_cols);
    defer alloc.free(b_cur);
    const a_nxt = try alloc.alloc(Fp2, n_cols);
    defer alloc.free(a_nxt);
    const b_nxt = try alloc.alloc(Fp2, n_cols);
    defer alloc.free(b_nxt);
    const pt_cur = try alloc.alloc(Fp2, n_cols);
    defer alloc.free(pt_cur);
    const pt_nxt = try alloc.alloc(Fp2, n_cols);
    defer alloc.free(pt_nxt);

    var prng = std.Random.DefaultPrng.init(0x9E3779B97F4A7C15);
    const rng = prng.random();
    for (0..n_cols) |i| {
        a_cur[i] = .{ .c0 = Fp.init(rng.int(u64)), .c1 = Fp.init(rng.int(u64)) };
        b_cur[i] = .{ .c0 = Fp.init(rng.int(u64)), .c1 = Fp.init(rng.int(u64)) };
        a_nxt[i] = .{ .c0 = Fp.init(rng.int(u64)), .c1 = Fp.init(rng.int(u64)) };
        b_nxt[i] = .{ .c0 = Fp.init(rng.int(u64)), .c1 = Fp.init(rng.int(u64)) };
    }

    const LineView = struct {
        vals: []const Fp2,
        pub inline fn at(self: @This(), col: usize) Fp2 {
            return self.vals[col];
        }
    };
    const weights = [_]struct { neg: bool, c: u64 }{
        .{ .neg = false, .c = 1 }, .{ .neg = true, .c = 6 },   .{ .neg = false, .c = 15 },
        .{ .neg = true, .c = 20 }, .{ .neg = false, .c = 15 }, .{ .neg = true, .c = 6 },
        .{ .neg = false, .c = 1 },
    };
    const pub_in: PublicBoundaryInputs = .{
        .entry_pc = 1,
        .init_pages = 1,
        .max_pages = 4,
        .expected_output = .{ Fp.init(7), Fp.init(9), Fp.init(11), Fp.init(13) },
        .exec_domain_len = 64,
        .rom_domain_len = 32,
        .init_domain_len = 16,
        .lookup_domain_len = 65536,
    };
    const DiffProbe = struct {
        diffs: []Fp2,
        weight: Fp2,
        next_id: usize = 0,
        pub inline fn addSame(self: *@This(), v: Fp2) void {
            self.rec(v);
        }
        pub inline fn addTrans(self: *@This(), v: Fp2) void {
            self.rec(v);
        }
        pub inline fn addB0(self: *@This(), v: Fp2) void {
            self.rec(v);
        }
        pub inline fn addBlast(self: *@This(), v: Fp2) void {
            self.rec(v);
        }
        fn rec(self: *@This(), v: Fp2) void {
            self.diffs[self.next_id] = self.diffs[self.next_id].add(v.mul(self.weight));
            self.next_id += 1;
        }
    };
    const diffs = try alloc.alloc(Fp2, 2048);
    defer alloc.free(diffs);
    @memset(diffs, Fp2.ZERO);

    var total_constraints: usize = 0;
    for (0..7) |t_idx| {
        const tf = Fp.init(t_idx);
        for (0..n_cols) |i| {
            pt_cur[i] = a_cur[i].add(b_cur[i].mulFp(tf));
            pt_nxt[i] = a_nxt[i].add(b_nxt[i].mulFp(tf));
        }
        const wf = Fp.init(weights[t_idx].c);
        const w = Fp2{ .c0 = if (weights[t_idx].neg) wf.neg() else wf, .c1 = Fp.ZERO };
        var probe = DiffProbe{ .diffs = diffs, .weight = w };
        evalCpuBoundaryConstraints(Fp2, &probe, LineView{ .vals = pt_cur }, pub_in);
        evalCpuRowConstraints(Fp2, &probe, LineView{ .vals = pt_cur }, LineView{ .vals = pt_nxt }, pub_in);
        total_constraints = probe.next_id;
    }
    try std.testing.expect(total_constraints > 100);
    for (0..total_constraints) |cid| try std.testing.expect(FieldOps(Fp2).isZero(diffs[cid]));
}

test "cpu air rejects adversarial witness mutations" {
    const alloc = std.testing.allocator;
    var prog = try pvk.PreparedProgram.compile(alloc, &multi_call_wasm);
    defer prog.deinit();
    var exec = try vm.TraceVm.executeExport(alloc, &prog, "go", &.{0});
    defer exec.deinit();
    var tr = try tt.MultiChipTrace.build(alloc, &prog, &exec);
    defer tr.deinit();
    try std.testing.expect(evalAllRowsForTest(&prog, &exec, &tr) == null);

    var r_mul: ?usize = null;
    var r_cp: ?usize = null;
    var r_halt: ?usize = null;
    for (0..tr.exec_domain_len) |r| {
        if (tr.exec_cols[C.OP_CLASS][r].val == 9) r_mul = r;
        if (tr.exec_cols[C.SEL_MICRO0 + 1][r].val == 1) r_cp = r;
        if (tr.exec_cols[C.HALTED_HERE][r].val == 1) r_halt = r;
    }
    const mutations = [_]struct { row: usize, col: usize, delta: u64 }{
        .{ .row = r_mul.?, .col = C.DST0, .delta = 1 },
        .{ .row = r_mul.?, .col = C.MUL_K_LO0, .delta = 1 },
        .{ .row = r_mul.?, .col = C.PC, .delta = 1 },
        .{ .row = r_mul.?, .col = C.SP, .delta = 1 },
        .{ .row = r_cp.?, .col = C.MICRO_IDX, .delta = 1 },
        .{ .row = r_mul.?, .col = C.MEM_PAGES, .delta = 1 },
        .{ .row = r_halt.?, .col = C.OUT0, .delta = 1 },
        .{ .row = r_halt.?, .col = C.FP, .delta = 1 },
    };
    for (mutations) |m| {
        const orig = tr.exec_cols[m.col][m.row];
        tr.exec_cols[m.col][m.row] = orig.add(Fp.init(m.delta));
        try std.testing.expect(evalAllRowsForTest(&prog, &exec, &tr) != null);
        tr.exec_cols[m.col][m.row] = orig;
    }

    // Attack 9: INT_MIN / -2 INV_LO tampering and forged INT_MIN / -1 signed overflow witness.
    const div_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 'd',  0x00, 0x00, 0x0A, 0x0D, 0x01, 0x0B,
        0x00, 0x41, 0x80, 0x80, 0x80, 0x80, 0x78, 0x41, 0x7E, 0x6D, 0x0B,
    };
    var dprog = try pvk.PreparedProgram.compile(alloc, &div_wasm);
    defer dprog.deinit();
    var dexec = try vm.TraceVm.executeExport(alloc, &dprog, "d", &.{});
    defer dexec.deinit();
    var dtr = try tt.MultiChipTrace.build(alloc, &dprog, &dexec);
    defer dtr.deinit();
    for (0..dtr.exec_domain_len) |r| {
        if (dtr.exec_cols[C.OP_CLASS][r].val == 10) {
            const orig_inv = dtr.exec_cols[C.INV_LO][r];
            dtr.exec_cols[C.INV_LO][r] = orig_inv.add(Fp.ONE);
            try std.testing.expect(evalAllRowsForTest(&dprog, &dexec, &dtr) != null);
            dtr.exec_cols[C.INV_LO][r] = orig_inv;

            // Forge INT_MIN / -1 witness: divisor = 0xFFFFFFFF (abs=1), q = 0x80000000, rem = 0.
            dtr.exec_cols[C.readPort(1).l0][r] = Fp.init(0xFFFF);
            dtr.exec_cols[C.readPort(1).l0 + 1][r] = Fp.init(0xFFFF);
            dtr.exec_cols[C.ACC0][r] = Fp.ONE;
            dtr.exec_cols[C.ACC0 + 1][r] = Fp.ZERO;
            dtr.exec_cols[C.ALU_Q0][r] = Fp.ZERO;
            dtr.exec_cols[C.ALU_Q0 + 1][r] = Fp.init(0x8000);
            dtr.exec_cols[C.ALU_R0][r] = Fp.ZERO;
            dtr.exec_cols[C.ALU_R0 + 1][r] = Fp.ZERO;
            dtr.exec_cols[C.DST0][r] = Fp.ZERO;
            dtr.exec_cols[C.DST0 + 1][r] = Fp.init(0x8000);
            dtr.exec_cols[C.ALU_CARRY0][r] = Fp.ONE;
            dtr.exec_cols[C.ALU_CARRY0 + 2][r] = Fp.ONE;
            dtr.exec_cols[C.MUL_K_LO0][r] = Fp.ZERO;
            dtr.exec_cols[C.MUL_K_LO0 + 1][r] = Fp.ONE;
            dtr.exec_cols[C.INV_LO][r] = Fp.ONE;
            try std.testing.expect(evalAllRowsForTest(&dprog, &dexec, &dtr) != null);
            break;
        }
    }
}
