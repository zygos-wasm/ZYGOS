const std = @import("std");
const jit = @import("../../jit_impl.zig");
const vm = @import("../../vm.zig");
const enc_mod = @import("encoder.zig");

const MachInstr = jit.MachInstr;
const RiscV64Encoder = enc_mod.RiscV64Encoder;
const RV_SP = enc_mod.RV_SP;
const RV_FP = enc_mod.RV_FP;
const RV_T0 = enc_mod.RV_T0;
const RV_T1 = enc_mod.RV_T1;
const RV_T2 = enc_mod.RV_T2;
const RV_T5 = enc_mod.RV_T5;
const RV_T6 = enc_mod.RV_T6;

const DirtyPageBitset = @import("../../vm/dirty_pages.zig").DirtyPageBitset;

fn emitAmoOrDAqrl(e: *RiscV64Encoder, rd: u5, rs2: u5, rs1: u5) !void {
    // RV64A AMOOR.D.AQRL: opcode=0x2F, funct3=0b011 (D), funct7=(0b01000 << 2) | 0b11 = 0x23
    try e.emitR(0x2F, rd, 0b011, rs1, rs2, 0x23);
}

fn emitAmoAddWAqrl(e: *RiscV64Encoder, rd: u5, rs2: u5, rs1: u5) !void {
    // RV64A AMOADD.W.AQRL: opcode=0x2F, funct3=0b010 (W), funct7=(0b00000 << 2) | 0b11 = 0x03
    try e.emitR(0x2F, rd, 0b010, rs1, rs2, 0x03);
}

fn patchBranchHere(e: *RiscV64Encoder, br_idx: usize, funct3: u3, rs1: u5, rs2: u5) void {
    const delta: i64 = @as(i64, @intCast(e.code.items.len)) - @as(i64, @intCast(br_idx));
    const word = RiscV64Encoder.encodeB(0x63, funct3, rs1, rs2, @intCast(delta));
    std.mem.writeInt(u32, e.code.items[br_idx..][0..4], word, .little);
}

/// Atomically sets `page_reg` in a DirtyPageBitset anchored at `base_reg` using RV64A AMOOR.D.AQRL.
/// Scratch clobbered: RV_T1, RV_T5, RV_T6. Preserves `base_reg` and `page_reg`.
fn emitRiscV64BitsetMarkWord(
    e: *RiscV64Encoder,
    base_reg: u5,
    page_reg: u5,
    words_off: i64,
    count_off: i64,
) !void {
    try e.emitLoadImm(RV_T1, words_off);
    try e.emitAdd(RV_T1, base_reg, RV_T1); // t1 = &base.words[0]
    try e.emitSrli(RV_T6, page_reg, 6);
    try e.emitSlli(RV_T6, RV_T6, 3);
    try e.emitAdd(RV_T1, RV_T1, RV_T6); // t1 = &words[word_idx]

    try e.emitI(0x13, RV_T6, 7, page_reg, 63); // andi t6, page, 63
    try e.emitI(0x13, RV_T5, 0, 0, 1); // addi t5, zero, 1
    try e.emitR(0x33, RV_T6, 1, RV_T5, RV_T6, 0x00); // sll t6, t5, t6 (bit_mask)

    try emitAmoOrDAqrl(e, RV_T5, RV_T6, RV_T1); // amoor.d.aqrl t5, t6, (t1) -> t5 = old_word
    const skip_cnt_br = e.code.items.len;
    try e.emitB(0x63, 1, RV_T5, 0, 0); // bne t5, zero, done (word already had a dirty bit)

    try e.emitLoadImm(RV_T1, count_off);
    try e.emitAdd(RV_T1, base_reg, RV_T1);
    try e.emitI(0x13, RV_T6, 0, 0, 1); // addi t6, zero, 1
    try emitAmoAddWAqrl(e, 0, RV_T6, RV_T1); // amoadd.w.aqrl zero, t6, (t1)

    patchBranchHere(e, skip_cnt_br, 1, RV_T5, 0);
}

fn emitMarkPageForTarget(
    e: *RiscV64Encoder,
    base_reg: u5,
    start_page_reg: u5,
    end_page_stack_off: i64,
    store_bytes: i64,
    words_off: i64,
    count_off: i64,
) !void {
    try emitRiscV64BitsetMarkWord(e, base_reg, start_page_reg, words_off, count_off);
    if (store_bytes > 1) {
        try e.emitLoadSignedOffset(RV_T2, RV_SP, end_page_stack_off, RV_T5, 3);
        const beq_br = e.code.items.len;
        try e.emitB(0x63, 0, RV_T2, start_page_reg, 0); // beq t2, start_page, done
        try e.emitLoadImm(RV_T6, 65536);
        const bgeu_br = e.code.items.len;
        try e.emitB(0x63, 7, RV_T2, RV_T6, 0); // bgeu t2, 65536, done
        try emitRiscV64BitsetMarkWord(e, base_reg, RV_T2, words_off, count_off);
        patchBranchHere(e, beq_br, 0, RV_T2, start_page_reg);
        patchBranchHere(e, bgeu_br, 7, RV_T2, RV_T6);
    }
}

/// Emits native RV64A dirty-page tracking for Store.dirty_bitset and MemoryInstance.dirty_bitset.
/// Expects `instr.rn` = masked linear byte address, `instr.imm` = mem_idx, `instr.op_size` = store_bytes,
/// and `instr.mem_offset` = frame offset holding `*JitContext`.
pub fn emitRiscV64MarkDirtyPage(e: *RiscV64Encoder, instr: MachInstr) !void {
    const store_words_off: i64 = @intCast(@offsetOf(vm.Store, "dirty_bitset") + @offsetOf(DirtyPageBitset, "words"));
    const store_cnt_off: i64 = @intCast(@offsetOf(vm.Store, "dirty_bitset") + @offsetOf(DirtyPageBitset, "dirty_word_count"));
    const mem_words_off: i64 = @intCast(@offsetOf(vm.MemoryInstance, "dirty_bitset") + @offsetOf(DirtyPageBitset, "words"));
    const mem_cnt_off: i64 = @intCast(@offsetOf(vm.MemoryInstance, "dirty_bitset") + @offsetOf(DirtyPageBitset, "dirty_word_count"));
    const mem_idx: u32 = @truncate(@as(u64, @bitCast(instr.imm)));
    const store_bytes: i64 = if (instr.op_size > 1) @intCast(instr.op_size) else 1;
    const addr_reg: u5 = @intCast(instr.rn & 31);

    // Reserve 16-byte stack frame: [SP+0] = end_page, [SP+8] = Store*.
    try e.emitAddi(RV_SP, RV_SP, @bitCast(@as(i12, -16)));
    try e.emitSrli(RV_T2, addr_reg, 16); // start_page in t2

    if (store_bytes > 1) {
        try e.emitLoadImm(RV_T5, store_bytes - 1);
        try e.emitAdd(RV_T5, addr_reg, RV_T5);
        try e.emitSrli(RV_T5, RV_T5, 16);
        try e.emitStoreSignedOffset(RV_T5, RV_SP, 0, RV_T6, 3);
    }

    try e.emitLoadImm(RV_T6, 65536);
    const oob_br = e.code.items.len;
    try e.emitB(0x63, 7, RV_T2, RV_T6, 0); // bgeu t2, 65536, done

    try e.emitLoadSignedOffset(RV_T0, RV_FP, instr.mem_offset, RV_T5, 3); // JitContext*
    try e.emitLoadSignedOffset(RV_T0, RV_T0, @intCast(@offsetOf(jit.JitContext, "store")), RV_T5, 3); // Store*
    const null_store_br = e.code.items.len;
    try e.emitB(0x63, 0, RV_T0, 0, 0); // beq t0, zero, done
    try e.emitStoreSignedOffset(RV_T0, RV_SP, 8, RV_T5, 3); // save Store*

    // Preserve start_page across Store marking? Note emitMarkPageForTarget clobbers RV_T2 when reading end_page!
    // Save start_page temporarily in Store[0] scratch not needed — keep start_page in RV_T2 only if store_bytes <= 1;
    // when store_bytes > 1 reload start_page from linear address? No, linear address was in RV_T1! Keep start_page in t2
    // and only load end_page into t6? Wait: emitRiscV64BitsetMarkWord clobbers t1,t5,t6 -> save start_page or handle single/multi cleanly.
    try e.emitStoreSignedOffset(RV_T2, RV_SP, 8, RV_T5, 3); // temporarily? No, reload Store* instead:
    // Use [SP+8] for start_page and reload Store* from JitContext when needed!
    try emitRiscV64BitsetMarkWord(e, RV_T0, RV_T2, store_words_off, store_cnt_off);
    if (store_bytes > 1) {
        try e.emitLoadSignedOffset(RV_T5, RV_SP, 0, RV_T6, 3); // end_page
        const beq_s = e.code.items.len;
        try e.emitB(0x63, 0, RV_T5, RV_T2, 0); // beq end_page, start_page, skip_end_store
        try e.emitLoadImm(RV_T6, 65536);
        const bgeu_s = e.code.items.len;
        try e.emitB(0x63, 7, RV_T5, RV_T6, 0); // bgeu end_page, 65536, skip_end_store
        // Save start_page at [SP+8] and mark Store end_page
        try e.emitStoreSignedOffset(RV_T2, RV_SP, 8, RV_T6, 3);
        try e.emitAddi(RV_T2, RV_T5, 0); // t2 = end_page (safe page_reg)
        try emitRiscV64BitsetMarkWord(e, RV_T0, RV_T2, store_words_off, store_cnt_off);
        try e.emitLoadSignedOffset(RV_T2, RV_SP, 8, RV_T6, 3); // restore start_page into t2
        patchBranchHere(e, beq_s, 0, RV_T5, RV_T2);
        patchBranchHere(e, bgeu_s, 7, RV_T5, RV_T6);
    }

    // Resolve Store.active_instance -> mem_addrs[mem_idx] -> Store.mems.items[mem_addr]
    // Reload JitContext* -> Store* in RV_T0 cleanly
    try e.emitLoadSignedOffset(RV_T0, RV_FP, instr.mem_offset, RV_T5, 3);
    try e.emitLoadSignedOffset(RV_T0, RV_T0, @intCast(@offsetOf(jit.JitContext, "store")), RV_T5, 3);
    try e.emitLoadSignedOffset(RV_T5, RV_T0, @intCast(@offsetOf(vm.Store, "active_instance")), RV_T6, 3);
    const null_inst_br = e.code.items.len;
    try e.emitB(0x63, 0, RV_T5, 0, 0); // beq t5, zero, done

    const mem_addrs_ptr_off: i64 = @intCast(@offsetOf(vm.Instance, "mem_addrs"));
    const mem_addrs_len_off: i64 = @intCast(@offsetOf(vm.Instance, "mem_addrs") + @sizeOf(usize));
    try e.emitLoadSignedOffset(RV_T6, RV_T5, mem_addrs_len_off, RV_T1, 3);
    try e.emitLoadImm(RV_T1, @intCast(mem_idx));
    const oob_ma_br = e.code.items.len;
    try e.emitB(0x63, 7, RV_T1, RV_T6, 0); // bgeu mem_idx, mem_addrs.len, done

    try e.emitLoadSignedOffset(RV_T5, RV_T5, mem_addrs_ptr_off, RV_T6, 3); // mem_addrs.ptr
    try e.emitSlli(RV_T1, RV_T1, 2);
    try e.emitAdd(RV_T5, RV_T5, RV_T1);
    try e.emitLw(RV_T5, RV_T5, 0); // u32 mem_addr zero-extended to 64 on RV64? Use lw+zext mask or lwu!
    // Emit zero-extend 32->64 via slli+srli 32 so even RV64 sign-extended lw handles >2GB cleanly
    try e.emitSlli(RV_T5, RV_T5, 32);
    try e.emitSrli(RV_T5, RV_T5, 32);

    const mems_ptr_off: i64 = @intCast(@offsetOf(vm.Store, "mems") + @offsetOf(@FieldType(vm.Store, "mems"), "items"));
    const mems_len_off: i64 = @intCast(@offsetOf(vm.Store, "mems") + @offsetOf(@FieldType(vm.Store, "mems"), "items") + @sizeOf(usize));
    try e.emitLoadSignedOffset(RV_T6, RV_T0, mems_len_off, RV_T1, 3);
    const oob_ms_br = e.code.items.len;
    try e.emitB(0x63, 7, RV_T5, RV_T6, 0); // bgeu mem_addr, mems.len, done

    try e.emitLoadSignedOffset(RV_T0, RV_T0, mems_ptr_off, RV_T1, 3); // mems.items.ptr
    try e.emitLoadImm(RV_T6, @intCast(@sizeOf(vm.MemoryInstance)));
    try e.emitMul(RV_T5, RV_T5, RV_T6);
    try e.emitAdd(RV_T0, RV_T0, RV_T5); // t0 = &Store.mems.items[mem_addr]

    try emitRiscV64BitsetMarkWord(e, RV_T0, RV_T2, mem_words_off, mem_cnt_off);
    if (store_bytes > 1) {
        try e.emitLoadSignedOffset(RV_T5, RV_SP, 0, RV_T6, 3);
        const beq_m = e.code.items.len;
        try e.emitB(0x63, 0, RV_T5, RV_T2, 0);
        try e.emitLoadImm(RV_T6, 65536);
        const bgeu_m = e.code.items.len;
        try e.emitB(0x63, 7, RV_T5, RV_T6, 0);
        try e.emitAddi(RV_T2, RV_T5, 0);
        try emitRiscV64BitsetMarkWord(e, RV_T0, RV_T2, mem_words_off, mem_cnt_off);
        patchBranchHere(e, beq_m, 0, RV_T5, RV_T2);
        patchBranchHere(e, bgeu_m, 7, RV_T5, RV_T6);
    }

    patchBranchHere(e, oob_br, 7, RV_T2, RV_T6);
    patchBranchHere(e, null_store_br, 0, RV_T0, 0);
    patchBranchHere(e, null_inst_br, 0, RV_T5, 0);
    patchBranchHere(e, oob_ma_br, 7, RV_T1, RV_T6);
    patchBranchHere(e, oob_ms_br, 7, RV_T5, RV_T6);

    try e.emitAddi(RV_SP, RV_SP, 16);
}
