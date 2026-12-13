const dec = @import("wasm_decoder.zig");
const schema = @import("trace_schema.zig");
const alu = @import("air_cpu_alu.zig");

const C = schema.CpuCol;
const R0 = C.readPort(0);
const R1 = C.readPort(1);
const R2 = C.readPort(2);
const R3 = C.readPort(3);
const W0 = C.writePort(0);
const W1 = C.writePort(1);

const FieldOps = alu.FieldOps;
const cAt = alu.cAt;
const assertPort = alu.assertPort;
const assertPortDisabled = alu.assertPortDisabled;
const assertLimbsEq = alu.assertLimbsEq;
const readPortLimbs = alu.readPortLimbs;
const readCol4 = alu.readCol4;

fn assertTransState(comptime F: type, f: anytype, gate: F, nxt: anytype, pc: F, sp: F, fp: F) void {
    f.addTrans(gate.mul(cAt(nxt, C.PC).sub(pc)));
    f.addTrans(gate.mul(cAt(nxt, C.SP).sub(sp)));
    f.addTrans(gate.mul(cAt(nxt, C.FP).sub(fp)));
}

fn assertCallerRet(
    comptime F: type,
    f: anytype,
    gate: F,
    cur: anytype,
    nxt: anytype,
    fp: F,
    arity: F,
    ret_port: ?schema.PortCols,
    cs0: schema.PortCols,
    cs1: schema.PortCols,
) void {
    const Ops = FieldOps(F);
    assertPort(F, f, gate, cur, cs0, dec.SPACE_CALL_STACK, Ops.scale(fp, 2));
    assertPort(F, f, gate, cur, cs1, dec.SPACE_CALL_STACK, Ops.scale(fp, 2).add(Ops.ONE));
    const ret_pc = cAt(cur, cs0.l0).add(Ops.scale(cAt(cur, cs0.l0 + 1), 65536));
    const ret_sp = cAt(cur, cs0.l0 + 2).add(Ops.scale(cAt(cur, cs0.l0 + 3), 65536));
    f.addSame(gate.mul(cAt(cur, cs1.l0 + 1).sub(arity)));
    if (ret_port) |rp| {
        assertPort(F, f, gate, cur, W0, dec.SPACE_STACK, ret_sp);
        assertLimbsEq(F, f, gate, readPortLimbs(F, cur, W0), readPortLimbs(F, cur, rp));
    } else {
        assertPortDisabled(F, f, gate, cur, W0);
    }
    assertTransState(F, f, gate, nxt, ret_pc, ret_sp.add(arity), fp.sub(Ops.ONE));
    f.addTrans(gate.mul(cAt(nxt, C.BD).sub(cAt(cur, cs1.l0))));
}

fn assertLocalBrLayout(
    comptime F: type,
    f: anytype,
    gate: F,
    cur: anytype,
    nxt: anytype,
    fp: F,
    sp: F,
    arity: F,
    tgt_pc: F,
    tgt_dp: F,
    blk_port: schema.PortCols,
    val_port: schema.PortCols,
) void {
    const Ops = FieldOps(F);
    assertPort(F, f, gate, cur, blk_port, dec.SPACE_BLOCK_STACK, Ops.scale(fp, dec.MAX_BLOCK_DEPTH).add(cAt(cur, C.IMM1)));
    const blk_sp = cAt(cur, blk_port.l0).add(Ops.scale(cAt(cur, blk_port.l0 + 1), 65536));
    assertPort(F, f, gate.mul(arity), cur, val_port, dec.SPACE_STACK, sp.sub(Ops.ONE));
    assertPortDisabled(F, f, gate.mul(Ops.ONE.sub(arity)), cur, val_port);
    assertPort(F, f, gate.mul(arity), cur, W0, dec.SPACE_STACK, blk_sp);
    assertLimbsEq(F, f, gate.mul(arity), readPortLimbs(F, cur, W0), readPortLimbs(F, cur, val_port));
    assertLimbsEq(F, f, gate.mul(arity), readCol4(F, cur, C.DST0), readPortLimbs(F, cur, val_port));
    assertPortDisabled(F, f, gate.mul(Ops.ONE.sub(arity)), cur, W0);
    assertTransState(F, f, gate, nxt, tgt_pc, blk_sp.add(arity), fp);
    f.addTrans(gate.mul(cAt(nxt, C.BD).sub(tgt_dp)));
}

/// Evaluates algebraic AIR constraints for control-flow and call/return instructions (classes 0, 6, 7).
pub fn evalBranchAndCall(comptime F: type, f: anytype, cur: anytype, nxt: anytype) void {
    const Ops = FieldOps(F);
    const is_exec = cAt(cur, C.SEL_MICRO0);
    const c7 = cAt(cur, C.SEL_CLS0 + 7);
    const is_cp = c7.mul(cAt(cur, C.SEL_MICRO0 + 1));
    const sp = cAt(cur, C.SP);
    const fp = cAt(cur, C.FP);
    const bd = cAt(cur, C.BD);
    const fall = cAt(cur, C.FALLTHROUGH_PC);
    const tgt_pc = cAt(cur, C.TARGET_PC);
    const tgt_dp = cAt(cur, C.TARGET_DEPTH);
    const arity = cAt(cur, C.ARITY);
    const sub = cAt(cur, C.SUB_OP);
    const is_exit = cAt(cur, C.IS_FUNC_EXIT);
    const taken = cAt(cur, C.IS_BRANCH_TAKEN);
    const halted = cAt(cur, C.HALTED_HERE);
    const g0 = cAt(cur, C.SEL_CLS0);
    const g6 = cAt(cur, C.SEL_CLS0 + 6);
    const c067 = g0.add(g6).add(c7);
    const lrp1 = cAt(cur, C.ALU_R0 + 1);
    const xrp1 = cAt(cur, C.ALU_R0 + 2);
    const fexit = cAt(cur, C.ALU_R0 + 3);
    f.addSame(c067.mul(lrp1).mul(Ops.ONE.sub(lrp1)));
    f.addSame(c067.mul(xrp1).mul(Ops.ONE.sub(xrp1)));
    f.addSame(c067.mul(fexit).mul(Ops.ONE.sub(fexit)));

    // Class 0: nop (0x01), block/loop (0x02/0x03), end (0x0B)
    const nq0 = cAt(cur, C.ALU_Q0);
    const nq1 = cAt(cur, C.ALU_Q0 + 1);
    const nq2 = cAt(cur, C.ALU_Q0 + 2);
    f.addSame(g0.mul(nq0).mul(Ops.ONE.sub(nq0)));
    f.addSame(g0.mul(nq1).mul(Ops.ONE.sub(nq1)));
    f.addSame(g0.mul(nq2).mul(Ops.ONE.sub(nq2)));
    f.addSame(g0.mul(nq0.add(nq1).add(nq2).sub(Ops.ONE)));
    f.addSame(g0.mul(nq0).mul(sub.sub(Ops.fromU64(0x01))));
    f.addSame(g0.mul(nq1).mul(sub.sub(Ops.fromU64(0x02))).mul(sub.sub(Ops.fromU64(0x03))));
    f.addSame(g0.mul(nq2).mul(sub.sub(Ops.fromU64(0x0B))));
    f.addSame(g0.mul(cAt(cur, C.MICRO_LIMIT)));
    f.addSame(g0.mul(taken.sub(nq2)));
    f.addSame(g0.mul(lrp1));
    f.addSame(g0.mul(xrp1));
    f.addSame(g0.mul(fexit.sub(nq2.mul(is_exit))));

    const g0_nop = g0.mul(nq0);
    assertPortDisabled(F, f, g0_nop, cur, R0);
    assertPortDisabled(F, f, g0_nop, cur, W0);
    f.addSame(g0_nop.mul(halted));
    assertTransState(F, f, g0_nop, nxt, fall, sp, fp);
    f.addTrans(g0_nop.mul(cAt(nxt, C.BD).sub(bd)));

    const g0_blk = g0.mul(nq1);
    const blk_addr_push = Ops.scale(fp, dec.MAX_BLOCK_DEPTH).add(bd.add(Ops.ONE));
    f.addSame(g0_blk.mul(halted));
    assertPortDisabled(F, f, g0_blk, cur, R0);
    assertPort(F, f, g0_blk, cur, W0, dec.SPACE_BLOCK_STACK, blk_addr_push);
    f.addSame(g0_blk.mul(cAt(cur, W0.l0).add(Ops.scale(cAt(cur, W0.l0 + 1), 65536)).sub(sp)));
    f.addSame(g0_blk.mul(cAt(cur, W0.l0 + 2)));
    f.addSame(g0_blk.mul(cAt(cur, W0.l0 + 3)));
    assertLimbsEq(F, f, g0_blk, readCol4(F, cur, C.DST0), readPortLimbs(F, cur, W0));
    assertTransState(F, f, g0_blk, nxt, fall, sp, fp);
    f.addTrans(g0_blk.mul(cAt(nxt, C.BD).sub(bd.add(Ops.ONE))));

    const g0_end = g0.mul(nq2);
    const g0_end_stay = g0_end.mul(Ops.ONE.sub(is_exit));
    f.addSame(g0_end_stay.mul(halted));
    assertLocalBrLayout(F, f, g0_end_stay, cur, nxt, fp, sp, arity, fall, tgt_dp, R0, R1);

    // Class 6: ctrl_branch (0x04=if, 0x05=else, 0x0C=br, 0x0D=br_if, 0x0E=br_table)
    const bq = [_]F{ cAt(cur, C.ALU_Q0), cAt(cur, C.ALU_Q0 + 1), cAt(cur, C.ALU_Q0 + 2), cAt(cur, C.ALU_Q0 + 3), cAt(cur, C.ALU_R0) };
    const b_codes = [_]u64{ 0x04, 0x05, 0x0C, 0x0D, 0x0E };
    var bsum = Ops.ZERO;
    for (bq, 0..) |b, bi| {
        f.addSame(g6.mul(b).mul(Ops.ONE.sub(b)));
        bsum = bsum.add(b);
        f.addSame(g6.mul(b).mul(sub.sub(Ops.fromU64(b_codes[bi]))));
    }
    f.addSame(g6.mul(bsum.sub(Ops.ONE)));
    f.addSame(g6.mul(cAt(cur, C.MICRO_LIMIT)));

    const g6_if = g6.mul(bq[0]);
    const cond = cAt(cur, R0.l0).add(Ops.scale(cAt(cur, R0.l0 + 1), 65536));
    const eq = cAt(cur, C.EQ_FLAG);
    const has_else = cAt(cur, C.IMM0);
    f.addSame(g6_if.mul(halted));
    f.addSame(g6_if.mul(taken));
    f.addSame(g6_if.mul(has_else).mul(Ops.ONE.sub(has_else)));
    assertPort(F, f, g6_if, cur, R0, dec.SPACE_STACK, sp.sub(Ops.ONE));
    f.addSame(g6_if.mul(eq).mul(cond));
    f.addSame(g6_if.mul(Ops.ONE.sub(eq)).mul(cond.mul(cAt(cur, C.INV_LO)).sub(Ops.ONE)));
    const sp_after_if = sp.sub(Ops.ONE);
    const skip_blk = eq.mul(Ops.ONE.sub(has_else));
    const push_blk = Ops.ONE.sub(skip_blk);
    assertPort(F, f, g6_if.mul(push_blk), cur, W0, dec.SPACE_BLOCK_STACK, blk_addr_push);
    assertPortDisabled(F, f, g6_if.mul(skip_blk), cur, W0);
    f.addSame(g6_if.mul(push_blk).mul(cAt(cur, W0.l0).add(Ops.scale(cAt(cur, W0.l0 + 1), 65536)).sub(sp_after_if)));
    f.addSame(g6_if.mul(push_blk).mul(cAt(cur, W0.l0 + 2)));
    f.addSame(g6_if.mul(push_blk).mul(cAt(cur, W0.l0 + 3)));
    assertLimbsEq(F, f, g6_if.mul(push_blk), readCol4(F, cur, C.DST0), readPortLimbs(F, cur, W0));
    assertTransState(F, f, g6_if, nxt, fall.mul(Ops.ONE.sub(eq)).add(tgt_pc.mul(eq)), sp_after_if, fp);
    f.addTrans(g6_if.mul(cAt(nxt, C.BD).sub(bd.add(push_blk))));

    const g6_else = g6.mul(bq[1]);
    const g6_br = g6.mul(bq[2]);
    const g6_brif = g6.mul(bq[3]);
    const g6_brt = g6.mul(bq[4]);
    f.addSame(g6_else.mul(taken.sub(Ops.ONE)));
    f.addSame(g6_else.mul(is_exit));
    f.addSame(g6_br.mul(taken.sub(Ops.ONE)));
    f.addSame(g6_brt.mul(taken.sub(Ops.ONE)));
    f.addSame(g6_brif.mul(eq).mul(cond));
    f.addSame(g6_brif.mul(Ops.ONE.sub(eq)).mul(cond.mul(cAt(cur, C.INV_LO)).sub(Ops.ONE)));
    f.addSame(g6_brif.mul(taken.sub(Ops.ONE.sub(eq))));
    assertPort(F, f, g6_brif.add(g6_brt), cur, R0, dec.SPACE_STACK, sp.sub(Ops.ONE));

    const idx32 = cAt(cur, R0.l0).add(Ops.scale(cAt(cur, R0.l0 + 1), 65536));
    const tbl_max = cAt(cur, C.IMM0);
    const is_def = cAt(cur, C.IS_DEFAULT_BR);
    const cmp32 = cAt(cur, C.CMP_DIFF0).add(Ops.scale(cAt(cur, C.CMP_DIFF0 + 1), 65536));
    f.addSame(g6_brt.mul(Ops.ONE.sub(is_def)).mul(idx32.add(Ops.ONE).add(cmp32).sub(tbl_max)));
    f.addSame(g6_brt.mul(is_def).mul(tbl_max.add(cmp32).sub(idx32)));
    f.addSame(g6_brt.mul(cAt(cur, C.CMP_DIFF0 + 2)));
    f.addSame(g6_brt.mul(cAt(cur, C.CMP_DIFF0 + 3)));
    f.addSame(g6_brt.mul(cAt(cur, C.CASE_IDX).sub(idx32.mul(Ops.ONE.sub(is_def)).add(tbl_max.mul(is_def)))));

    const brif_not = g6_brif.mul(eq);
    f.addSame(brif_not.mul(halted));
    assertPortDisabled(F, f, brif_not, cur, W0);
    assertTransState(F, f, brif_not, nxt, fall, sp.sub(Ops.ONE), fp);
    f.addTrans(brif_not.mul(cAt(nxt, C.BD).sub(bd)));

    f.addSame(g6.mul(lrp1.sub(bq[3].add(bq[4]).mul(taken).mul(Ops.ONE.sub(is_exit)))));
    f.addSame(g6.mul(xrp1.sub(bq[3].add(bq[4]).mul(taken).mul(is_exit))));
    f.addSame(g6.mul(fexit.sub(taken.mul(is_exit))));

    const g6_local_rp0 = g6.mul(bq[1].add(bq[2])).mul(Ops.ONE.sub(is_exit));
    f.addSame(g6_local_rp0.mul(halted));
    assertLocalBrLayout(F, f, g6_local_rp0, cur, nxt, fp, sp, arity, tgt_pc, tgt_dp, R0, R1);

    const g6_local_rp1 = g6.mul(lrp1);
    f.addSame(g6_local_rp1.mul(halted));
    assertLocalBrLayout(F, f, g6_local_rp1, cur, nxt, fp, sp.sub(Ops.ONE), arity, tgt_pc, tgt_dp, R1, R2);

    // Class 7: ctrl_call (0x0F=return, 0x10=call, 0x11=call_indirect)
    const g7 = is_exec.mul(c7);
    const cq = [_]F{ cAt(cur, C.ALU_Q0), cAt(cur, C.ALU_Q0 + 1), cAt(cur, C.ALU_Q0 + 2) };
    for (cq) |b| f.addSame(g7.mul(b).mul(Ops.ONE.sub(b)));
    f.addSame(g7.mul(cq[0].add(cq[1]).add(cq[2]).sub(Ops.ONE)));
    f.addSame(g7.mul(sub.sub(Ops.scale(cq[0], 0x0F).add(Ops.scale(cq[1], 0x10)).add(Ops.scale(cq[2], 0x11)))));
    const g7_ret = g7.mul(cq[0]);
    const g7_call = g7.mul(cq[1].add(cq[2]));
    const g7_ind = g7.mul(cq[2]);
    f.addSame(c7.mul(lrp1));
    f.addSame(c7.mul(xrp1));
    f.addSame(c7.mul(fexit).sub(g7_ret));
    f.addSame(g7_ret.mul(taken.sub(Ops.ONE)));
    f.addSame(g7_ret.mul(cAt(cur, C.MICRO_LIMIT)));

    const g_fexit = c067.mul(fexit);
    const caller_ret = c067.mul(cAt(cur, C.LT_FLAG));
    f.addSame(c067.mul(cAt(cur, C.LT_FLAG).sub(fexit.mul(Ops.ONE.sub(halted)))));
    f.addSame(halted.mul(fp.sub(Ops.ONE)));
    f.addSame(caller_ret.mul(fp.sub(Ops.ONE).mul(cAt(cur, C.INV_HI)).sub(Ops.ONE)));

    assertPort(F, f, g_fexit.mul(Ops.ONE.sub(xrp1)).mul(arity), cur, R0, dec.SPACE_STACK, sp.sub(Ops.ONE));
    assertPort(F, f, g_fexit.mul(xrp1).mul(arity), cur, R1, dec.SPACE_STACK, sp.sub(Ops.fromU64(2)));
    assertLimbsEq(F, f, g_fexit.mul(Ops.ONE.sub(xrp1)).mul(arity), readCol4(F, cur, C.DST0), readPortLimbs(F, cur, R0));
    assertLimbsEq(F, f, g_fexit.mul(xrp1).mul(arity), readCol4(F, cur, C.DST0), readPortLimbs(F, cur, R1));
    assertPortDisabled(F, f, halted, cur, W0);
    assertPortDisabled(F, f, halted.mul(Ops.ONE.sub(xrp1)).mul(Ops.ONE.sub(arity)), cur, R0);
    assertPortDisabled(F, f, halted.mul(Ops.ONE.sub(xrp1.mul(arity))), cur, R1);
    assertPortDisabled(F, f, halted, cur, R2);
    assertPortDisabled(F, f, halted, cur, R3);
    for (0..4) |i| {
        f.addSame(halted.mul(Ops.ONE.sub(xrp1)).mul(cAt(cur, C.OUT0 + i).sub(arity.mul(cAt(cur, R0.l0 + i)))));
        f.addSame(halted.mul(xrp1).mul(cAt(cur, C.OUT0 + i).sub(arity.mul(cAt(cur, R1.l0 + i)))));
    }
    assertCallerRet(F, f, caller_ret.mul(Ops.ONE.sub(xrp1)).mul(Ops.ONE.sub(arity)), cur, nxt, fp, arity, null, R0, R1);
    assertCallerRet(F, f, caller_ret.mul(Ops.ONE.sub(xrp1)).mul(arity), cur, nxt, fp, arity, R0, R1, R2);
    assertCallerRet(F, f, caller_ret.mul(xrp1).mul(Ops.ONE.sub(arity)), cur, nxt, fp, arity, null, R1, R2);
    assertCallerRet(F, f, caller_ret.mul(xrp1).mul(arity), cur, nxt, fp, arity, R1, R2, R3);
    assertPortDisabled(F, f, caller_ret.mul(Ops.ONE.sub(xrp1)).mul(Ops.ONE.sub(arity)), cur, R2);
    assertPortDisabled(F, f, caller_ret.mul(Ops.ONE.sub(xrp1.mul(arity))), cur, R3);

    f.addSame(g7_call.mul(halted));
    const c_params = cAt(cur, C.CALLEE_PARAMS);
    const g7_dir = g7.mul(cq[1]);
    f.addSame(g7_dir.mul(cAt(cur, C.MICRO_LIMIT).sub(cAt(cur, C.CALLEE_LOCALS))));
    const next_fp = fp.add(Ops.ONE);
    const caller_sp_after = sp.sub(c_params).sub(cq[2]);
    assertPortDisabled(F, f, g7_dir, cur, R0);
    assertPortDisabled(F, f, g7_dir, cur, R1);
    f.addSame(g7_dir.mul(cAt(cur, C.CASE_IDX)));
    assertPort(F, f, g7_ind, cur, R0, dec.SPACE_STACK, sp.sub(Ops.ONE));
    const elem32 = cAt(cur, R0.l0).add(Ops.scale(cAt(cur, R0.l0 + 1), 65536));
    f.addSame(g7_ind.mul(cAt(cur, R0.l0 + 2)));
    f.addSame(g7_ind.mul(cAt(cur, R0.l0 + 3)));
    assertPort(F, f, g7_ind, cur, R1, dec.SPACE_TABLE, elem32);
    const acc_pc = cAt(cur, C.ACC0).add(Ops.scale(cAt(cur, C.ACC1), 65536));
    f.addSame(g7_ind.mul(cAt(cur, C.ACC0).sub(cAt(cur, R1.l0))));
    f.addSame(g7_ind.mul(cAt(cur, C.ACC1).sub(cAt(cur, R1.l0 + 1))));
    f.addSame(g7_ind.mul(cAt(cur, C.MICRO_LIMIT).sub(cAt(cur, R1.l0 + 2))));
    f.addSame(g7_ind.mul(cAt(cur, C.IMM0).add(Ops.ONE).sub(cAt(cur, R1.l0 + 3))));
    const cont_ind = c7.mul(cq[2]).mul(Ops.ONE.sub(cAt(cur, C.IS_FINAL_MICRO)));
    f.addTrans(cont_ind.mul(cAt(nxt, C.ACC0).sub(cAt(cur, C.ACC0))));
    f.addTrans(cont_ind.mul(cAt(nxt, C.ACC1).sub(cAt(cur, C.ACC1))));
    assertPortDisabled(F, f, is_cp, cur, R1);
    assertPort(F, f, g7_call, cur, W0, dec.SPACE_CALL_STACK, Ops.scale(next_fp, 2));
    assertPort(F, f, g7_call, cur, W1, dec.SPACE_CALL_STACK, Ops.scale(next_fp, 2).add(Ops.ONE));
    f.addSame(g7_call.mul(cAt(cur, W0.l0).add(Ops.scale(cAt(cur, W0.l0 + 1), 65536)).sub(fall)));
    f.addSame(g7_call.mul(cAt(cur, W0.l0 + 2).add(Ops.scale(cAt(cur, W0.l0 + 3), 65536)).sub(caller_sp_after)));
    f.addSame(g7_call.mul(cAt(cur, W1.l0).sub(bd)));
    f.addSame(g7_call.mul(cAt(cur, W1.l0 + 1).sub(arity)));
    f.addSame(g7_call.mul(cAt(cur, W1.l0 + 2)));
    f.addSame(g7_call.mul(cAt(cur, W1.l0 + 3)));
    assertLimbsEq(F, f, g7_call, readCol4(F, cur, C.DST0), readPortLimbs(F, cur, W0));

    const is_fin = cAt(cur, C.IS_FINAL_MICRO);
    f.addTrans(g7_call.mul(is_fin).mul(cAt(nxt, C.SP).sub(caller_sp_after)));
    f.addTrans(g7_call.mul(is_fin).mul(cAt(nxt, C.FP).sub(next_fp)));
    f.addTrans(g7_dir.mul(is_fin).mul(cAt(nxt, C.PC).sub(tgt_pc)));
    f.addTrans(g7_ind.mul(is_fin).mul(cAt(nxt, C.PC).sub(acc_pc)));
    f.addTrans(g7_call.mul(is_fin).mul(cAt(nxt, C.BD)));
    f.addTrans(g7_call.mul(Ops.ONE.sub(is_fin)).mul(cAt(nxt, C.SEL_MICRO0 + 1).sub(Ops.ONE)));
    f.addTrans(g7_call.mul(Ops.ONE.sub(is_fin)).mul(cAt(nxt, C.FP).sub(fp)));
    f.addTrans(g7_call.mul(Ops.ONE.sub(is_fin)).mul(cAt(nxt, C.SP).sub(sp)));

    const cp_is_param = cAt(cur, C.EQ_FLAG);
    const midx = cAt(cur, C.MICRO_IDX);
    const cmp0 = cAt(cur, C.CMP_DIFF0);
    f.addSame(is_cp.mul(halted));
    f.addSame(is_cp.mul(cq[2]).mul(Ops.ONE.sub(cq[2])));
    f.addSame(is_cp.mul(sub.sub(Ops.fromU64(0x10).add(cq[2]))));
    f.addSame(is_cp.mul(cp_is_param).mul(midx.add(Ops.ONE).add(cmp0).sub(c_params)));
    f.addSame(is_cp.mul(Ops.ONE.sub(cp_is_param)).mul(c_params.add(cmp0).sub(midx)));
    for (1..4) |i| f.addSame(is_cp.mul(cAt(cur, C.CMP_DIFF0 + i)));
    assertPort(F, f, is_cp.mul(cp_is_param), cur, R0, dec.SPACE_STACK, caller_sp_after.add(midx));
    assertPortDisabled(F, f, is_cp.mul(Ops.ONE.sub(cp_is_param)), cur, R0);
    assertPort(F, f, is_cp, cur, W0, dec.SPACE_LOCAL, Ops.scale(next_fp, dec.MAX_LOCALS_PER_FUNC).add(midx));
    for (0..4) |i| f.addSame(is_cp.mul(cAt(cur, W0.l0 + i).sub(cp_is_param.mul(cAt(cur, R0.l0 + i)))));
    assertLimbsEq(F, f, is_cp, readCol4(F, cur, C.DST0), readPortLimbs(F, cur, W0));
    f.addTrans(is_cp.mul(is_fin).mul(cAt(nxt, C.SP).sub(caller_sp_after)));
    f.addTrans(is_cp.mul(is_fin).mul(cAt(nxt, C.FP).sub(next_fp)));
    f.addTrans(is_cp.mul(Ops.ONE.sub(cq[2])).mul(is_fin).mul(cAt(nxt, C.PC).sub(tgt_pc)));
    f.addTrans(is_cp.mul(cq[2]).mul(is_fin).mul(cAt(nxt, C.PC).sub(acc_pc)));
    f.addTrans(is_cp.mul(is_fin).mul(cAt(nxt, C.BD)));
}
