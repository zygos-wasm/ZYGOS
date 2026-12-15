//! riscv64 emission of the ref.test / ref.cast helper calls,
//! sliced out of emit_gc_eh.zig (which had reached the
//! file-size ceiling): the fast path answers the heap operand
//! class inline and sends every other operand class to the
//! runtime helper.

const gc_mod = @import("../../gc.zig");
const jit = @import("../../jit_impl.zig");
const ir = @import("../ir.zig");
const enc_mod = @import("encoder.zig");
const emit_fp = @import("emit_fp_simd.zig");
const emit_gc_eh = @import("emit_gc_eh.zig");

const MachInstr = jit.MachInstr;
const RiscV64Encoder = enc_mod.RiscV64Encoder;
const RV_T0 = enc_mod.RV_T0;
const RV_T1 = enc_mod.RV_T1;
const RV_T2 = enc_mod.RV_T2;
const RV_FP = enc_mod.RV_FP;
const RV_A0 = enc_mod.RV_A0;
const RV_A1 = enc_mod.RV_A1;
const RV_A2 = enc_mod.RV_A2;

const patchBranchWord = emit_gc_eh.patchBranchWord;
const patchJumpWord = emit_gc_eh.patchJumpWord;
const loadHelperArgRaw = emit_gc_eh.loadHelperArgRaw;

pub fn encodeRiscV64GcRefTestCast(e: *RiscV64Encoder, instr: MachInstr) !bool {
    switch (instr.kind) {
        .gc_ref_test_helper => {
            const meta: u64 = @bitCast(instr.imm);
            const target_ht: u32 = @truncate(meta);
            const is_nullable = ((meta >> 32) & 1) != 0;
            const target_is_abstract = ((meta >> 33) & 1) != 0;
            // Which targets the inline path may answer. The func and
            // extern hierarchies read raw 0 as a value (their null
            // is -1), so they bypass the heap-shaped header entirely
            // and go to the helper whole. The marked classes the
            // segment walk cannot see (cont, exn, i31, and the
            // bottoms) keep the null header and then go to the
            // helper as well. Only marked any/eq/struct/array and
            // concrete indexes are classified inline, and only
            // under the abstract mark: an unmarked word is a
            // concrete index even when its value equals an abstract
            // byte. The operand class in the meta gates the same
            // way: a func, extern, or i31 operand goes to the
            // helper whole (the walk would read its raw as a GC
            // id, and the header would read an i31 raw 0 as a
            // null), and a cont operand keeps the null header
            // (0 is its null) and then goes to the helper.
            const op_class = ir.castOperandClassOf(meta);
            const helper_class = (target_is_abstract and
                (target_ht == 0x70 or target_ht == 0x73 or target_ht == 0x6F or target_ht == 0x72)) or
                op_class == ir.cast_operand_class_i31 or
                op_class == ir.cast_operand_class_func or
                op_class == ir.cast_operand_class_extern;
            const slow_class = (target_is_abstract and
                (target_ht == 0x68 or target_ht == 0x69 or target_ht == 0x6C or
                    target_ht == 0x71 or target_ht == 0x74)) or
                op_class == ir.cast_operand_class_cont;
            try e.emitAddi(RV_T0, emit_fp.reg5(instr.rn), 0);
            const p_neg = e.code.items.len;
            try e.emitWord(0); // blt t0, x0, slow (the helper owns the negative raws)
            var p_to_slow: ?usize = null;
            var p_null_done: ?usize = null;
            var p_hit_write: ?usize = null;
            var p_big: ?usize = null;
            var p_null_segs: ?usize = null;
            var p_null_seg0: ?usize = null;
            var p_unk_kind: ?usize = null;
            var p_null_item: ?usize = null;
            var p_subtype_fallback: ?usize = null;
            if (helper_class) {
                p_to_slow = e.code.items.len;
                try e.emitWord(0); // jal x0, slow
            } else {
                const p_nonzero = e.code.items.len;
                try e.emitWord(0); // bne t0, x0, not_null
                try e.emitAddi(RV_T2, 0, if (is_nullable) 1 else 0);
                p_null_done = e.code.items.len;
                try e.emitWord(0); // jal x0, write_res
                patchBranchWord(e, p_nonzero, 1, RV_T0, 0);
                if (slow_class) {
                    p_to_slow = e.code.items.len;
                    try e.emitWord(0); // jal x0, slow
                } else {
                    try e.emitLoadImm(RV_T1, 65536);
                    p_big = e.code.items.len;
                    try e.emitWord(0); // bgeu t0, t1, slow
                    try e.emitLoadSignedOffset(RV_T1, RV_FP, instr.mem_offset, RV_T2, 3);
                    const segs_off: i64 = @intCast(@offsetOf(jit.JitContext, "gc_segments_ptr"));
                    try e.emitLoadSignedOffset(RV_T1, RV_T1, segs_off, RV_T2, 3);
                    p_null_segs = e.code.items.len;
                    try e.emitWord(0);
                    try e.emitLoadSignedOffset(RV_T1, RV_T1, 0, RV_T2, 3);
                    p_null_seg0 = e.code.items.len;
                    try e.emitWord(0);
                    try e.emitSlli(RV_T0, RV_T0, 3);
                    try e.emitAdd(RV_T0, RV_T1, RV_T0);
                    try e.emitLoadSignedOffset(RV_T1, RV_T0, 0, RV_T2, 3); // item
                    p_null_item = e.code.items.len;
                    try e.emitWord(0);
                    const kind_off: i64 = @intCast(@offsetOf(gc_mod.HeapItem, "fast_kind"));
                    try e.emitLoadSignedOffset(RV_T0, RV_T1, kind_off, RV_T2, 4); // lbu fast_kind
                    p_unk_kind = e.code.items.len;
                    try e.emitWord(0); // beq t0, x0, slow

                    if (target_is_abstract and (target_ht == 0x6E or target_ht == 0x6D)) {
                        try e.emitAddi(RV_T2, 0, 1);
                    } else if (target_is_abstract and (target_ht == 0x6B or target_ht == 0x6A)) {
                        const want_kind: i64 = if (target_ht == 0x6B) 1 else 2;
                        try e.emitAddi(RV_T2, RV_T0, @bitCast(@as(i12, @intCast(-want_kind))));
                        // sltiu rd, rs1, 1 -> (rs1 == 0) ? 1 : 0
                        try e.emitI(0x13, RV_T2, 3, RV_T2, 1);
                    } else {
                        const tid_off: i64 = @intCast(@offsetOf(gc_mod.HeapItem, "fast_type_idx"));
                        try e.emitLoadSignedOffset(RV_T0, RV_T1, tid_off, RV_T2, 6); // lwu fast_type_idx
                        try e.emitLoadImm(RV_T1, @intCast(target_ht));
                        p_subtype_fallback = e.code.items.len;
                        try e.emitWord(0); // bne t0, t1, slow (verify WasmGC subtype hierarchy)
                        try e.emitAddi(RV_T2, 0, 1);
                    }
                }
                p_hit_write = e.code.items.len;
                try e.emitWord(0); // jal x0, write_res
                if (p_null_item) |p_ni| {
                    patchBranchWord(e, p_ni, 0, RV_T1, 0);
                    try e.emitAddi(RV_T2, 0, 0);
                }
            }
            // write_res
            if (p_null_done) |p_nd| patchJumpWord(e, p_nd);
            if (p_hit_write) |p_hw| patchJumpWord(e, p_hw);
            if (!helper_class) {
                if (emit_fp.isFpReg(instr.rd)) {
                    try emit_fp.emitFmvToFp(e, emit_fp.fp5(instr.rd), RV_T2, true);
                } else {
                    try e.emitAddi(emit_fp.reg5(instr.rd), RV_T2, 0);
                }
            }
            const p_done = e.code.items.len;
            try e.emitWord(0); // jal x0, done

            // slow path: the helper classifies
            patchBranchWord(e, p_neg, 4, RV_T0, 0); // blt t0, x0
            if (p_to_slow) |p_ts| patchJumpWord(e, p_ts);
            if (p_big) |p_b| patchBranchWord(e, p_b, 7, RV_T0, RV_T1); // bgeu
            if (p_null_segs) |p_ns| patchBranchWord(e, p_ns, 0, RV_T1, 0);
            if (p_null_seg0) |p_ns0| patchBranchWord(e, p_ns0, 0, RV_T1, 0);
            if (p_unk_kind) |p_uk| patchBranchWord(e, p_uk, 0, RV_T0, 0);
            if (p_subtype_fallback) |p_sub| patchBranchWord(e, p_sub, 1, RV_T0, RV_T1);
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try e.emitLoadImm(RV_A1, instr.imm);
            try loadHelperArgRaw(e, RV_A2, instr.rn);
            try emit_fp.emitCallFn(e, @intFromPtr(&jit.jit_gc_ref_test));
            try emit_fp.emitRestoreCallerRegs(e, instr.rd);
            patchJumpWord(e, p_done);
            return true;
        },
        .gc_ref_cast_helper => {
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try e.emitLoadImm(RV_A1, instr.imm);
            try loadHelperArgRaw(e, RV_A2, instr.rn);
            const fn_addr: usize = if (instr.kind == .gc_ref_test_helper)
                @intFromPtr(&jit.jit_gc_ref_test)
            else
                @intFromPtr(&jit.jit_gc_ref_cast);
            try emit_fp.emitCallFn(e, fn_addr);
            try emit_fp.emitRestoreCallerRegs(e, instr.rd);
            return true;
        },
        else => return false,
    }
}
