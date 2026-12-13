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
const assertTransState = alu.assertTransState;

pub fn evalMemoryOps(comptime F: type, f: anytype, cur: anytype, nxt: anytype, max_pages: u64) void {
    const Ops = FieldOps(F);
    const is_exec = cAt(cur, C.SEL_MICRO0);
    const c5 = cAt(cur, C.SEL_CLS0 + 5);
    const is_m2 = cAt(cur, C.SEL_MICRO0 + 2);
    const is_mem_bulk = c5.mul(cAt(cur, C.SEL_MICRO0 + 1));
    const is_load_limb = c5.mul(is_m2);
    const is_store_limb = cAt(cur, C.SEL_MICRO0 + 3);
    const g5 = is_exec.mul(c5);
    const sub = cAt(cur, C.SUB_OP);
    const sp = cAt(cur, C.SP);
    const fp = cAt(cur, C.FP);
    const pages = cAt(cur, C.MEM_PAGES);
    const fall = cAt(cur, C.FALLTHROUGH_PC);
    const is_fin = cAt(cur, C.IS_FINAL_MICRO);
    f.addSame(c5.mul(cAt(cur, C.HALTED_HERE)));

    const m = [_]F{
        cAt(cur, C.ALU_Q0),     cAt(cur, C.ALU_Q0 + 1),     cAt(cur, C.ALU_Q0 + 2),     cAt(cur, C.ALU_Q0 + 3),
        cAt(cur, C.ALU_R0),     cAt(cur, C.ALU_R0 + 1),     cAt(cur, C.ALU_R0 + 2),     cAt(cur, C.ALU_R0 + 3),
        cAt(cur, C.ALU_CARRY0), cAt(cur, C.ALU_CARRY0 + 1), cAt(cur, C.ALU_CARRY0 + 2), cAt(cur, C.ALU_CARRY0 + 3),
    };
    f.addSame(c5.sub(g5).mul(m[10]));
    f.addSame(c5.sub(g5).mul(m[11]));
    var msum = Ops.ZERO;
    var mw = Ops.ZERO;
    for (m, 0..) |b, mi| {
        f.addSame(g5.mul(b).mul(Ops.ONE.sub(b)));
        msum = msum.add(b);
        mw = mw.add(Ops.scale(b, mi));
    }
    f.addSame(g5.mul(msum.sub(Ops.ONE)));
    f.addSame(g5.mul(sub.sub(mw)));

    const m_ld = m[0].add(m[1]).add(m[6]).add(m[7]);
    const m_st = m[2].add(m[3]).add(m[8]).add(m[9]);
    const g5_ld = g5.mul(m_ld);
    const g5_st = g5.mul(m_st);
    const g5_ls = g5_ld.add(g5_st);
    const g5_sz = g5.mul(m[4]);
    const g5_gr = g5.mul(m[5]);
    const g5_copy = c5.mul(m[10]);
    const g5_fill = c5.mul(m[11]);
    const g5_bulk = g5_copy.add(g5_fill);

    f.addSame(g5.mul(m[1].add(m[3])).mul(Ops.ONE.sub(cAt(cur, C.IS_64))));
    f.addSame(g5.mul(m[4].add(m[5]).add(m[1]).add(m[2]).add(m[3]).add(m[8]).add(m[9]).add(m[10]).add(m[11])).mul(cAt(cur, C.IS_SIGNED)));
    f.addSame(g5.mul(m[10].add(m[11])).mul(cAt(cur, C.IS_64)));
    f.addSame(g5.mul(m[0]).mul(Ops.ONE.sub(cAt(cur, C.IS_64))).mul(cAt(cur, C.IS_SIGNED)));

    assertPort(F, f, g5_ld, cur, R0, dec.SPACE_STACK, sp.sub(Ops.ONE));
    assertPort(F, f, g5_st, cur, R0, dec.SPACE_STACK, sp.sub(Ops.fromU64(2)));
    assertPort(F, f, g5_st, cur, R1, dec.SPACE_STACK, sp.sub(Ops.ONE));
    assertPortDisabled(F, f, g5_ls, cur, W0);

    const off = cAt(cur, C.IMM0).add(Ops.scale(cAt(cur, C.IMM1), 65536));
    const ea_val = cAt(cur, R0.l0).add(Ops.scale(cAt(cur, R0.l0 + 1), 65536)).add(off);
    f.addSame(g5_ls.mul(cAt(cur, C.EA)));

    const size_bytes = m[6].add(m[8]).add(Ops.scale(m[7].add(m[9]), 2)).add(Ops.scale(m[0].add(m[2]), 4)).add(Ops.scale(m[1].add(m[3]), 8));
    const num_limbs = m[6].add(m[7]).add(m[8]).add(m[9]).add(Ops.scale(m[0].add(m[2]), 2)).add(Ops.scale(m[1].add(m[3]), 4));
    const cmp32 = cAt(cur, C.CMP_DIFF0).add(Ops.scale(cAt(cur, C.CMP_DIFF0 + 1), 65536));
    f.addSame(g5_ls.mul(ea_val.add(size_bytes).add(cmp32).sub(Ops.scale(pages, 65536))));
    f.addSame(g5_ls.mul(cAt(cur, C.CMP_DIFF0 + 2)));
    f.addSame(g5_ls.mul(cAt(cur, C.CMP_DIFF0 + 3)));
    f.addSame(g5_ls.mul(cAt(cur, C.MICRO_LIMIT).sub(num_limbs)));
    f.addSame(g5_ls.mul(is_fin));

    f.addTrans(g5_ld.mul(cAt(nxt, C.SEL_MICRO0 + 2).sub(Ops.ONE)));
    assertTransState(F, f, g5_ld, nxt, cAt(cur, C.PC), sp.sub(Ops.ONE), fp);
    f.addTrans(g5_st.mul(cAt(nxt, C.SEL_MICRO0 + 3).sub(Ops.ONE)));
    assertTransState(F, f, g5_st, nxt, cAt(cur, C.PC), sp.sub(Ops.fromU64(2)), fp);
    f.addTrans(g5_ls.mul(cAt(nxt, C.EA).sub(ea_val)));
    f.addTrans(g5_ls.mul(cAt(nxt, C.MEM_PAGES).sub(pages)));
    for (0..4) |i| {
        f.addTrans(g5_ld.mul(cAt(nxt, C.ACC0 + i)));
        f.addTrans(g5_st.mul(cAt(nxt, C.ACC0 + i).sub(cAt(cur, R1.l0 + i))));
    }

    f.addSame(g5_sz.mul(cAt(cur, C.MICRO_LIMIT)));
    assertPortDisabled(F, f, g5_sz, cur, R0);
    assertPort(F, f, g5_sz, cur, W0, dec.SPACE_STACK, sp);
    f.addSame(g5_sz.mul(cAt(cur, W0.l0).sub(pages)));
    for (1..4) |i| f.addSame(g5_sz.mul(cAt(cur, W0.l0 + i)));
    assertLimbsEq(F, f, g5_sz, readCol4(F, cur, C.DST0), readPortLimbs(F, cur, W0));
    assertTransState(F, f, g5_sz, nxt, fall, sp.add(Ops.ONE), fp);
    f.addTrans(g5_sz.mul(cAt(nxt, C.MEM_PAGES).sub(pages)));

    f.addSame(g5_gr.mul(cAt(cur, C.MICRO_LIMIT)));
    assertPort(F, f, g5_gr, cur, R0, dec.SPACE_STACK, sp.sub(Ops.ONE));
    assertPort(F, f, g5_gr, cur, W0, dec.SPACE_STACK, sp.sub(Ops.ONE));
    const delta = cAt(cur, R0.l0).add(Ops.scale(cAt(cur, R0.l0 + 1), 65536));
    const gr_ok = cAt(cur, C.LT_FLAG);
    const gr_fail = Ops.ONE.sub(gr_ok);
    const max_p = Ops.fromU64(max_pages);
    f.addSame(g5_gr.mul(gr_ok).mul(pages.add(delta).add(cmp32).sub(max_p)));
    f.addSame(g5_gr.mul(gr_fail).mul(max_p.add(Ops.ONE).add(cmp32).sub(pages.add(delta))));
    f.addSame(g5_gr.mul(cAt(cur, C.CMP_DIFF0 + 2)));
    f.addSame(g5_gr.mul(cAt(cur, C.CMP_DIFF0 + 3)));
    f.addSame(g5_gr.mul(cAt(cur, W0.l0).sub(gr_ok.mul(pages).add(gr_fail.mul(Ops.fromU64(0xFFFF))))));
    f.addSame(g5_gr.mul(cAt(cur, W0.l0 + 1).sub(gr_fail.mul(Ops.fromU64(0xFFFF)))));
    f.addSame(g5_gr.mul(cAt(cur, W0.l0 + 2)));
    f.addSame(g5_gr.mul(cAt(cur, W0.l0 + 3)));
    assertLimbsEq(F, f, g5_gr, readCol4(F, cur, C.DST0), readPortLimbs(F, cur, W0));
    f.addTrans(g5_gr.mul(cAt(nxt, C.MEM_PAGES).sub(pages.add(gr_ok.mul(delta)))));
    assertTransState(F, f, g5_gr, nxt, fall, sp, fp);

    // memory.copy (m[10]) and memory.fill (m[11]) exec row and mem_bulk micro-steps.
    assertPort(F, f, g5_bulk, cur, R0, dec.SPACE_STACK, sp.sub(Ops.fromU64(3)));
    assertPort(F, f, g5_bulk, cur, R1, dec.SPACE_STACK, sp.sub(Ops.fromU64(2)));
    assertPort(F, f, g5_bulk, cur, R2, dec.SPACE_STACK, sp.sub(Ops.ONE));
    assertPortDisabled(F, f, g5_bulk, cur, R3);
    assertPortDisabled(F, f, g5_bulk, cur, W0);
    assertPortDisabled(F, f, g5_bulk, cur, W1);
    f.addSame(g5_bulk.mul(cAt(cur, C.EA)));
    const d32 = cAt(cur, R0.l0).add(Ops.scale(cAt(cur, R0.l0 + 1), 65536));
    const s32 = cAt(cur, R1.l0).add(Ops.scale(cAt(cur, R1.l0 + 1), 65536));
    const n32 = cAt(cur, R2.l0).add(Ops.scale(cAt(cur, R2.l0 + 1), 65536));
    const mem_lim = Ops.scale(pages, 65536);
    f.addSame(g5_bulk.mul(cAt(cur, C.MICRO_LIMIT).sub(n32)));
    f.addSame(g5_bulk.mul(d32.add(n32).add(cmp32).sub(mem_lim)));
    const k01 = cAt(cur, C.MUL_K_LO0).add(Ops.scale(cAt(cur, C.MUL_K_LO0 + 1), 65536));
    f.addSame(g5_copy.mul(s32.add(n32).add(k01).sub(mem_lim)));
    f.addSame(g5_copy.mul(cAt(cur, C.MUL_K_LO0 + 2)));
    f.addSame(g5_copy.mul(cAt(cur, C.MUL_K_LO0 + 3)));
    f.addSame(g5_fill.mul(cAt(cur, C.MUL_K_LO0).add(Ops.scale(cAt(cur, C.MUL_K_LO0 + 1), 256)).sub(cAt(cur, R1.l0))));
    f.addSame(g5_fill.mul(cAt(cur, C.MUL_K_LO0).add(cAt(cur, C.MUL_K_LO0 + 2)).sub(Ops.fromU64(255))));
    f.addSame(g5_fill.mul(cAt(cur, C.MUL_K_LO0 + 3)));
    f.addSame(g5_fill.mul(cAt(cur, C.CMP_DIFF0 + 2)));
    f.addSame(g5_fill.mul(cAt(cur, C.CMP_DIFF0 + 3)));
    const is_bwd = cAt(cur, C.LT_FLAG);
    f.addSame(g5_bulk.mul(is_bwd).mul(Ops.ONE.sub(is_bwd)));
    f.addSame(g5_fill.mul(is_bwd));
    const cmp23 = cAt(cur, C.CMP_DIFF0 + 2).add(Ops.scale(cAt(cur, C.CMP_DIFF0 + 3), 65536));
    f.addSame(g5_copy.mul(Ops.ONE.sub(is_bwd)).mul(s32.sub(d32).sub(cmp23)));
    f.addSame(g5_copy.mul(is_bwd).mul(d32.sub(s32).sub(Ops.ONE).sub(cmp23)));

    const not_fin = Ops.ONE.sub(is_fin);
    const bulk_cont = g5_bulk.mul(not_fin);
    f.addTrans(bulk_cont.mul(cAt(nxt, C.SEL_MICRO0 + 1).sub(Ops.ONE)));
    assertTransState(F, f, bulk_cont, nxt, cAt(cur, C.PC), sp.sub(Ops.fromU64(3)), fp);
    f.addTrans(bulk_cont.mul(cAt(nxt, C.MEM_PAGES).sub(pages)));
    f.addTrans(bulk_cont.mul(cAt(nxt, C.ACC0 + 2).sub(is_bwd)));
    f.addTrans(bulk_cont.mul(cAt(nxt, C.ACC0 + 3).sub(m[11])));
    const nxt_acc32 = cAt(nxt, C.ACC0).add(Ops.scale(cAt(nxt, C.ACC0 + 1), 65536));
    f.addTrans(g5_fill.mul(not_fin).mul(cAt(nxt, C.EA).sub(d32)));
    f.addTrans(g5_fill.mul(not_fin).mul(cAt(nxt, C.ACC0).sub(cAt(cur, C.MUL_K_LO0))));
    f.addTrans(g5_fill.mul(not_fin).mul(cAt(nxt, C.ACC0 + 1)));
    f.addTrans(g5_copy.mul(not_fin).mul(Ops.ONE.sub(is_bwd)).mul(cAt(nxt, C.EA).sub(d32)));
    f.addTrans(g5_copy.mul(not_fin).mul(is_bwd).mul(cAt(nxt, C.EA).sub(d32.add(n32).sub(Ops.ONE))));
    f.addTrans(g5_copy.mul(not_fin).mul(Ops.ONE.sub(is_bwd)).mul(nxt_acc32.sub(s32)));
    f.addTrans(g5_copy.mul(not_fin).mul(is_bwd).mul(nxt_acc32.sub(s32.add(n32).sub(Ops.ONE))));
    assertTransState(F, f, g5_bulk.mul(is_fin), nxt, fall, sp.sub(Ops.fromU64(3)), fp);
    f.addTrans(g5_bulk.mul(is_fin).mul(cAt(nxt, C.MEM_PAGES).sub(pages)));

    f.addSame(is_mem_bulk.mul(cAt(cur, C.HALTED_HERE)));
    const b_fill = cAt(cur, C.ACC0 + 3);
    const b_bwd = cAt(cur, C.ACC0 + 2);
    f.addSame(is_mem_bulk.mul(b_fill).mul(Ops.ONE.sub(b_fill)));
    f.addSame(is_mem_bulk.mul(b_bwd).mul(Ops.ONE.sub(b_bwd)));
    f.addSame(is_mem_bulk.mul(b_fill).mul(b_bwd));
    f.addSame(is_mem_bulk.mul(sub.sub(Ops.fromU64(10).add(b_fill))));
    const mb_acc32 = cAt(cur, C.ACC0).add(Ops.scale(cAt(cur, C.ACC0 + 1), 65536));
    assertPort(F, f, is_mem_bulk.mul(Ops.ONE.sub(b_fill)), cur, R0, dec.SPACE_RAM, mb_acc32);
    assertPortDisabled(F, f, is_mem_bulk.mul(b_fill), cur, R0);
    for (1..4) |i| f.addSame(is_mem_bulk.mul(Ops.ONE.sub(b_fill)).mul(cAt(cur, R0.l0 + i)));
    assertPort(F, f, is_mem_bulk, cur, W0, dec.SPACE_RAM, cAt(cur, C.EA));
    f.addSame(is_mem_bulk.mul(Ops.ONE.sub(b_fill)).mul(cAt(cur, W0.l0).sub(cAt(cur, R0.l0))));
    f.addSame(is_mem_bulk.mul(b_fill).mul(cAt(cur, W0.l0).sub(cAt(cur, C.ACC0))));
    for (1..4) |i| f.addSame(is_mem_bulk.mul(cAt(cur, W0.l0 + i)));
    assertPortDisabled(F, f, is_mem_bulk, cur, R1);
    assertPortDisabled(F, f, is_mem_bulk, cur, R2);
    assertPortDisabled(F, f, is_mem_bulk, cur, R3);
    assertPortDisabled(F, f, is_mem_bulk, cur, W1);
    for (0..4) |i| f.addSame(is_mem_bulk.mul(cAt(cur, C.DST0 + i)));
    const mb_cont = is_mem_bulk.mul(not_fin);
    const step_dir = Ops.ONE.sub(Ops.scale(b_bwd, 2));
    f.addTrans(mb_cont.mul(cAt(nxt, C.SEL_MICRO0 + 1).sub(Ops.ONE)));
    f.addTrans(mb_cont.mul(cAt(nxt, C.MICRO_OP).sub(Ops.ONE)));
    f.addTrans(mb_cont.mul(cAt(nxt, C.SP).sub(sp)));
    f.addTrans(mb_cont.mul(cAt(nxt, C.FP).sub(fp)));
    f.addTrans(mb_cont.mul(cAt(nxt, C.EA).sub(cAt(cur, C.EA).add(step_dir))));
    f.addTrans(mb_cont.mul(Ops.ONE.sub(b_fill)).mul(nxt_acc32.sub(mb_acc32.add(step_dir))));
    f.addTrans(mb_cont.mul(b_fill).mul(cAt(nxt, C.ACC0).sub(cAt(cur, C.ACC0))));
    f.addTrans(mb_cont.mul(b_fill).mul(cAt(nxt, C.ACC0 + 1)));
    f.addTrans(mb_cont.mul(cAt(nxt, C.ACC0 + 2).sub(b_bwd)));
    f.addTrans(mb_cont.mul(cAt(nxt, C.ACC0 + 3).sub(b_fill)));
    f.addTrans(is_mem_bulk.mul(cAt(nxt, C.MEM_PAGES).sub(pages)));
    assertTransState(F, f, is_mem_bulk.mul(is_fin), nxt, fall, sp, fp);

    // load_limb & store_limb operate on 1 or 2 RAM bytes per step, plus optional sign extension on completion.
    const is_ls_limb = is_load_limb.add(is_store_limb);
    const rw = [_]F{ cAt(cur, C.ALU_R0), cAt(cur, C.ALU_R0 + 1), cAt(cur, C.ALU_R0 + 2), cAt(cur, C.ALU_R0 + 3) };
    var rw_sum = Ops.ZERO;
    for (rw) |b| {
        f.addSame(is_ls_limb.mul(b).mul(Ops.ONE.sub(b)));
        rw_sum = rw_sum.add(b);
    }
    f.addSame(is_ls_limb.mul(rw_sum.sub(Ops.ONE)));
    const sub_base = Ops.scale(is_store_limb, 2);
    f.addSame(is_ls_limb.mul(sub.sub(sub_base.add(rw[1]).add(Ops.scale(rw[2], 6)).add(Ops.scale(rw[3], 7)))));
    const is_w1 = rw[2];
    const is_w2 = rw[3];

    const ram_addr = cAt(cur, C.EA);
    assertPort(F, f, is_load_limb, cur, R0, dec.SPACE_RAM, ram_addr);
    assertPort(F, f, is_load_limb.mul(Ops.ONE.sub(is_w1)), cur, R1, dec.SPACE_RAM, ram_addr.add(Ops.ONE));
    assertPortDisabled(F, f, is_load_limb.mul(is_w1), cur, R1);
    f.addSame(is_load_limb.mul(is_w1).mul(cAt(cur, R1.l0)));
    var lsel_sum = Ops.ZERO;
    var lsel_w = Ops.ZERO;
    var lsel: [4]F = undefined;
    for (0..4) |li| {
        lsel[li] = cAt(cur, C.ALU_Q0 + li);
        f.addSame(is_load_limb.mul(lsel[li]).mul(Ops.ONE.sub(lsel[li])));
        lsel_sum = lsel_sum.add(lsel[li]);
        lsel_w = lsel_w.add(Ops.scale(lsel[li], li));
    }
    f.addSame(is_load_limb.mul(lsel_sum.sub(Ops.ONE)));
    f.addSame(is_load_limb.mul(lsel_w.sub(cAt(cur, C.MICRO_IDX))));
    const low_b = Ops.ONE.sub(is_w1).mul(cAt(cur, R0.l0));
    const sign_b = is_w1.mul(cAt(cur, R0.l0)).add(Ops.ONE.sub(is_w1).mul(cAt(cur, R1.l0)));
    f.addSame(is_load_limb.mul(is_fin).mul(cAt(cur, C.SIGN_BYTES0).sub(low_b)));
    f.addSame(is_load_limb.mul(is_fin).mul(sign_b.sub(cAt(cur, C.SIGN_BYTES0 + 1).add(Ops.scale(cAt(cur, C.SIGN_A), 128)))));

    const loaded_limb = cAt(cur, R0.l0).add(Ops.scale(cAt(cur, R1.l0), 256));
    var base_acc: [4]F = undefined;
    for (0..4) |k| base_acc[k] = cAt(cur, C.ACC0 + k).add(loaded_limb.mul(lsel[k]));
    const ext_s = cAt(cur, C.IS_SIGNED).mul(cAt(cur, C.SIGN_A));
    const ext_terms = [4]F{
        Ops.scale(is_w1.mul(ext_s), 0xFF00),
        Ops.scale(is_w1.add(is_w2).mul(ext_s), 0xFFFF),
        Ops.scale(cAt(cur, C.IS_64).mul(ext_s), 0xFFFF),
        Ops.scale(cAt(cur, C.IS_64).mul(ext_s), 0xFFFF),
    };
    const is_fin_load_m2 = is_m2.mul(cAt(cur, C.EN_SIGN_A));
    for (0..4) |k| {
        f.addTrans(is_load_limb.mul(not_fin).mul(cAt(nxt, C.ACC0 + k).sub(base_acc[k])));
        const w_eq = is_load_limb.mul(is_fin).mul(cAt(cur, W0.l0 + k).sub(base_acc[k])).sub(is_fin_load_m2.mul(ext_terms[k]));
        const d_eq = is_load_limb.mul(is_fin).mul(cAt(cur, C.DST0 + k).sub(base_acc[k])).sub(is_fin_load_m2.mul(ext_terms[k]));
        f.addSame(w_eq);
        f.addSame(d_eq);
    }
    assertPort(F, f, is_load_limb.mul(is_fin), cur, W0, dec.SPACE_STACK, sp);
    assertPortDisabled(F, f, is_load_limb.mul(not_fin), cur, W0);
    assertTransState(F, f, is_load_limb.mul(is_fin), nxt, fall, sp.add(Ops.ONE), fp);

    assertPortDisabled(F, f, is_store_limb, cur, R0);
    assertPort(F, f, is_store_limb, cur, W0, dec.SPACE_RAM, ram_addr);
    assertPort(F, f, is_store_limb.mul(Ops.ONE.sub(is_w1)), cur, W1, dec.SPACE_RAM, ram_addr.add(Ops.ONE));
    assertPortDisabled(F, f, is_store_limb.mul(is_w1), cur, W1);
    f.addSame(is_store_limb.mul(cAt(cur, C.DST0).sub(cAt(cur, C.ACC0))));
    for (1..4) |i| f.addSame(is_store_limb.mul(cAt(cur, C.DST0 + i)));
    f.addSame(is_store_limb.mul(cAt(cur, W0.l0).sub(cAt(cur, C.ACC_BYTES0))));
    for (1..4) |i| f.addSame(is_store_limb.mul(cAt(cur, W0.l0 + i)));
    f.addSame(is_store_limb.mul(Ops.ONE.sub(is_w1)).mul(cAt(cur, W1.l0).sub(cAt(cur, C.ACC_BYTES0 + 1))));
    for (1..4) |i| f.addSame(is_store_limb.mul(Ops.ONE.sub(is_w1)).mul(cAt(cur, W1.l0 + i)));
    const cont_st = is_store_limb.mul(not_fin);
    for (0..3) |ki| f.addTrans(cont_st.mul(cAt(nxt, C.ACC0 + ki).sub(cAt(cur, C.ACC0 + ki + 1))));
    f.addTrans(cont_st.mul(cAt(nxt, C.ACC0 + 3)));
    f.addTrans(is_ls_limb.mul(cAt(nxt, C.MEM_PAGES).sub(pages)));
    f.addTrans(is_ls_limb.mul(not_fin).mul(cAt(nxt, C.EA).sub(ram_addr).sub(Ops.fromU64(2))));
    assertTransState(F, f, is_store_limb.mul(is_fin), nxt, fall, sp, fp);
}
