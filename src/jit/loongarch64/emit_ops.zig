//! LoongArch64 Mach encoder: memory kinds, the Spectre mask,
//! fences and dirty-page tracking.
//!
//! Indexed accesses (has_index) follow the selector's staging
//! contract: rn holds the memory base and rm the masked guest
//! address; the effective address is formed in LA_SCRATCH2.
//! Frame accesses (no index) are base + mem_offset, the
//! founding subset's form, with the Mach op_size (bits) mapped
//! onto the encoder's byte sizes (an i64 local therefore loads
//! and stores a full doubleword). A value held in the FP bank
//! loads and stores through the FP load/store instructions, so
//! its bit pattern crosses intact.

const std = @import("std");
const jit = @import("../../jit_impl.zig");
const vm = @import("../../vm.zig");
const enc_mod = @import("encoder.zig");
const emit_fp = @import("emit_fp.zig");

const MachInstr = jit.MachInstr;
const LoongArch64MachEncoder = enc_mod.LoongArch64MachEncoder;
const DirtyPageBitset = @import("../../vm/dirty_pages.zig").DirtyPageBitset;

const LA_ZERO = enc_mod.LA_ZERO;
const LA_SP = enc_mod.LA_SP;
const LA_FP = enc_mod.LA_FP;
const LA_RA = enc_mod.LA_RA;
const LA_T0 = enc_mod.LA_SCRATCH;
const LA_T1 = enc_mod.LA_SCRATCH2;
const LA_A0: u8 = 4;
const LA_A1: u8 = 5;
const LA_A2: u8 = 6;
const LA_A3: u8 = 7;

fn sizeBytes(op_size: u8) u8 {
    return if (op_size == 64) 8 else 4;
}

pub fn encodeLoongArch64Ops(e: *LoongArch64MachEncoder, instr: MachInstr) !bool {
    const rd = instr.rd;
    const rn = instr.rn;
    const rm = instr.rm;
    switch (instr.kind) {
        .load_mem => {
            if (instr.has_index) {
                try e.emitAddD(LA_T1, rn, rm);
                if (emit_fp.isFpReg(rd)) {
                    if (instr.op_size == 64) {
                        try e.emitFldD(emit_fp.fp5(rd), LA_T1, 0);
                    } else {
                        try e.emit2RI12(0xAC, emit_fp.fp5(rd), LA_T1, 0); // fld.s
                    }
                } else if (instr.op_size == 64) {
                    try e.emitLdD(rd, LA_T1, 0);
                } else {
                    try e.emitLdW(rd, LA_T1, 0);
                }
            } else if (emit_fp.isFpReg(rd)) {
                if (instr.op_size == 64) {
                    try e.emitFLoadSignedOffset(emit_fp.fp5(rd), rn, instr.mem_offset, LA_T0);
                } else {
                    if (instr.mem_offset < -2048 or instr.mem_offset > 2047) return error.UnsupportedLoongArchInstruction;
                    try e.emit2RI12(0xAC, emit_fp.fp5(rd), rn, instr.mem_offset); // fld.s
                }
            } else {
                try e.emitLoadSignedOffset(rd, rn, instr.mem_offset, LA_T0, sizeBytes(instr.op_size));
            }
        },
        .store_mem => {
            if (instr.has_index) {
                try e.emitAddiD(LA_RA, rm, 0); // guest address aside for mark_dirty_page
                try e.emitAddD(LA_T1, rn, rm);
                if (emit_fp.isFpReg(rd)) {
                    if (instr.op_size == 64) {
                        try e.emitFstD(emit_fp.fp5(rd), LA_T1, 0);
                    } else {
                        try e.emit2RI12(0xAD, emit_fp.fp5(rd), LA_T1, 0); // fst.s
                    }
                } else if (instr.op_size == 64) {
                    try e.emitStD(rd, LA_T1, 0);
                } else {
                    try e.emitStW(rd, LA_T1, 0);
                }
            } else if (emit_fp.isFpReg(rd)) {
                if (instr.op_size == 64) {
                    try e.emitFStoreSignedOffset(emit_fp.fp5(rd), rn, instr.mem_offset, LA_T0);
                } else {
                    if (instr.mem_offset < -2048 or instr.mem_offset > 2047) return error.UnsupportedLoongArchInstruction;
                    try e.emit2RI12(0xAD, emit_fp.fp5(rd), rn, instr.mem_offset); // fst.s
                }
            } else {
                const scratch: u8 = if (rd == LA_T0) LA_T1 else LA_T0;
                try e.emitStoreSignedOffset(rd, rn, instr.mem_offset, scratch, sizeBytes(instr.op_size));
            }
        },
        .load_mem8_s, .load_mem8_u, .load_mem16_s, .load_mem16_u, .load_mem32_s, .load_mem32_u => {
            if (!instr.has_index) return error.UnsupportedLoongArchInstruction;
            try e.emitAddD(LA_T1, rn, rm);
            const op: u10 = switch (instr.kind) {
                .load_mem8_s => 0xA0, // ld.b
                .load_mem8_u => 0xA8, // ld.bu
                .load_mem16_s => 0xA1, // ld.h
                .load_mem16_u => 0xA9, // ld.hu
                .load_mem32_s => 0xA2, // ld.w
                .load_mem32_u => 0xAA, // ld.wu
                else => unreachable,
            };
            if (emit_fp.isFpReg(rd)) {
                try e.emit2RI12(op, LA_T0, LA_T1, 0);
                try emit_fp.emitMovGrToFr(e, emit_fp.fp5(rd), LA_T0, true);
            } else {
                try e.emit2RI12(op, rd, LA_T1, 0);
            }
        },
        .store_mem8, .store_mem16, .store_mem32 => {
            if (!instr.has_index) return error.UnsupportedLoongArchInstruction;
            try e.emitAddiD(LA_RA, rm, 0); // guest address aside for mark_dirty_page
            try e.emitAddD(LA_T1, rn, rm);
            const op: u10 = switch (instr.kind) {
                .store_mem8 => 0xA4, // st.b
                .store_mem16 => 0xA5, // st.h
                .store_mem32 => 0xA6, // st.w
                else => unreachable,
            };
            if (emit_fp.isFpReg(rd)) {
                try emit_fp.emitMovFrToGr(e, LA_T0, emit_fp.fp5(rd), false);
                try e.emit2RI12(op, LA_T0, LA_T1, 0);
            } else {
                try e.emit2RI12(op, rd, LA_T1, 0);
            }
        },
        .csdb => {
            // rd = addr, rn = size, rm = end: the address is kept
            // only when the access end is in bounds and did not
            // wrap. The mask is built in rn / rm, whose values
            // are dead once the two comparisons are taken.
            try e.emit3R(0x25, rn, rn, rm); // sltu rn, rn, rm (size <u end)
            try e.emit3R(0x25, rm, rm, rd); // sltu rm, rm, rd (end <u addr)
            try e.emit3R(0x2A, rm, rm, rn); // or
            try e.emitAddiD(rm, rm, -1);
            try e.emit3R(0x29, rd, rd, rm); // and
        },
        .dmb_ish => try e.emitWord(0x38720000), // dbar 0
        .mark_dirty_page => try emitMarkDirtyPage(e, instr),
        else => return false,
    }
    return true;
}

/// Sets one page in a DirtyPageBitset anchored at `base_reg`,
/// incrementing the set-word count only when the word was
/// previously clear.
fn emitBitsetMarkWord(e: *LoongArch64MachEncoder, base_reg: u8, page_reg: u8, words_off: i64, count_off: i64) !void {
    try e.emitLoadImm(LA_A1, words_off);
    try e.emitAddD(LA_A0, base_reg, LA_A1); // &words[0]
    try e.emitSrliD(LA_A1, page_reg, 6); // word index
    try e.emitSlliD(LA_A1, LA_A1, 3);
    try e.emitAddD(LA_A0, LA_A0, LA_A1); // &words[word_idx]
    try e.emit2RI12(0x0D, LA_A1, page_reg, 63); // andi: bit index
    try e.emitAddiD(LA_T1, LA_ZERO, 1);
    try e.emit3R(0x31, LA_T1, LA_T1, LA_A1); // sll.d: bit mask
    // Set the bit through an ll.d/sc.d retry loop, incrementing
    // the set-word count through an ll.w/sc.w loop only when the
    // word was previously clear. The AMO forms fault under the
    // user-mode emulator this code is proven on; ll/sc executes
    // there and on hardware and is the portable atomic
    // read-modify-write. Temps: LA_T1, LA_A0, LA_A1, LA_A3.
    // Preserves base_reg and page_reg.
    const set_loop = e.code.items.len;
    try e.emitLlD(LA_A1, LA_A0, 0); // old word
    try e.emit3R(0x2A, LA_A3, LA_A1, LA_T1); // or: new word
    try e.emitScD(LA_A3, LA_A0, 0); // success flag in LA_A3
    try e.emitBranch16(0x16, LA_A3, LA_ZERO, @intCast(@as(i64, @intCast(set_loop)) - @as(i64, @intCast(e.code.items.len)))); // beq flag, zero, retry
    const skip_pos = e.code.items.len;
    try e.emitBranch16(0x17, LA_A1, LA_ZERO, 0); // bne old, zero, done (patched below)
    try e.emitLoadImm(LA_A1, count_off);
    try e.emitAddD(LA_A0, base_reg, LA_A1); // &dirty_word_count
    try e.emitAddiD(LA_T1, LA_ZERO, 1);
    const cnt_loop = e.code.items.len;
    try e.emitLlW(LA_A1, LA_A0, 0); // old count
    try e.emit2RI12(0x0A, LA_A3, LA_A1, 1); // addi.w: new count
    try e.emitScW(LA_A3, LA_A0, 0); // success flag in LA_A3
    try e.emitBranch16(0x16, LA_A3, LA_ZERO, @intCast(@as(i64, @intCast(cnt_loop)) - @as(i64, @intCast(e.code.items.len)))); // beq flag, zero, retry
    try e.patchBranch16At(skip_pos, @intCast(@as(i64, @intCast(e.code.items.len)) - @as(i64, @intCast(skip_pos))));
}

/// Emits dirty-page tracking for the Store and MemoryInstance
/// bitsets, mirroring the riscv64 sequence. Expects instr.rn =
/// masked linear byte address, instr.imm = mem_idx,
/// instr.op_size = store size in bytes and instr.mem_offset =
/// frame offset holding the *JitContext. The working registers
/// (LA_T0, LA_T1, ra, a0-a2) are saved on a 64-byte stack block
/// together with the end page, so the sequence preserves every
/// register it touches; ra's slot in the block is dead by the
/// frame convention (the prologue saved the live copy), and the
/// register doubles as the start-page holder inside.
fn emitMarkDirtyPage(e: *LoongArch64MachEncoder, instr: MachInstr) !void {
    const store_words_off: i64 = @intCast(@offsetOf(vm.Store, "dirty_bitset") + @offsetOf(DirtyPageBitset, "words"));
    const store_cnt_off: i64 = @intCast(@offsetOf(vm.Store, "dirty_bitset") + @offsetOf(DirtyPageBitset, "dirty_word_count"));
    const mem_words_off: i64 = @intCast(@offsetOf(vm.MemoryInstance, "dirty_bitset") + @offsetOf(DirtyPageBitset, "words"));
    const mem_cnt_off: i64 = @intCast(@offsetOf(vm.MemoryInstance, "dirty_bitset") + @offsetOf(DirtyPageBitset, "dirty_word_count"));
    const mem_idx: u32 = @truncate(@as(u64, @bitCast(instr.imm)));
    const store_bytes: i64 = if (instr.op_size > 1) @intCast(instr.op_size) else 1;
    const addr_reg = instr.rn;
    const page_reg = LA_RA;

    const work_regs = [_]u8{ LA_T0, LA_T1, LA_RA, LA_A0, LA_A1, LA_A2, LA_A3 };
    try e.emitAddiD(LA_SP, LA_SP, -80);
    for (work_regs, 0..) |r, i| {
        try e.emitStoreSignedOffset(r, LA_SP, @intCast(i * 8), LA_T0, 8);
    }
    // End page onto the stack first: the page register may be
    // the address register itself, and the shift below destroys
    // the address it is computed from.
    if (store_bytes > 1) {
        try e.emitAddiD(LA_T0, addr_reg, @intCast(store_bytes - 1));
        try e.emitSrliD(LA_T0, LA_T0, 16);
        try e.emitStoreSignedOffset(LA_T0, LA_SP, 64, LA_T1, 8);
    }
    try e.emitSrliD(page_reg, addr_reg, 16);

    var done_patches: [8]usize = undefined;
    var done_count: usize = 0;

    try e.emitLoadImm(LA_T0, 65536);
    done_patches[done_count] = e.code.items.len;
    done_count += 1;
    try e.emitBranch16(0x1B, page_reg, LA_T0, 0); // bgeu page, 65536, done

    // Store bitset.
    try e.emitLoadSignedOffset(LA_T0, LA_FP, instr.mem_offset, LA_T1, 8);
    try e.emitLoadSignedOffset(LA_T0, LA_T0, @intCast(@offsetOf(jit.JitContext, "store")), LA_T1, 8);
    done_patches[done_count] = e.code.items.len;
    done_count += 1;
    try e.emitBranch16(0x16, LA_T0, LA_ZERO, 0); // beq store, zero, done
    try emitBitsetMarkWord(e, LA_T0, page_reg, store_words_off, store_cnt_off);
    if (store_bytes > 1) {
        try e.emitLoadSignedOffset(LA_A2, LA_SP, 64, LA_T1, 8);
        const skip1 = e.code.items.len;
        try e.emitBranch16(0x16, LA_A2, page_reg, 0); // beq end, start, skip
        try e.emitLoadImm(LA_T1, 65536);
        const skip2 = e.code.items.len;
        try e.emitBranch16(0x1B, LA_A2, LA_T1, 0); // bgeu end, 65536, skip
        try emitBitsetMarkWord(e, LA_T0, LA_A2, store_words_off, store_cnt_off);
        const here: i64 = @intCast(e.code.items.len);
        try e.patchBranch16At(skip1, @intCast(here - @as(i64, @intCast(skip1))));
        try e.patchBranch16At(skip2, @intCast(here - @as(i64, @intCast(skip2))));
    }

    // MemoryInstance bitset.
    try e.emitLoadSignedOffset(LA_T0, LA_FP, instr.mem_offset, LA_T1, 8);
    try e.emitLoadSignedOffset(LA_T0, LA_T0, @intCast(@offsetOf(jit.JitContext, "store")), LA_T1, 8);
    try e.emitLoadSignedOffset(LA_A2, LA_T0, @intCast(@offsetOf(vm.Store, "active_instance")), LA_T1, 8);
    done_patches[done_count] = e.code.items.len;
    done_count += 1;
    try e.emitBranch16(0x16, LA_A2, LA_ZERO, 0); // beq instance, zero, done

    const mem_addrs_ptr_off: i64 = @intCast(@offsetOf(vm.Instance, "mem_addrs"));
    const mem_addrs_len_off: i64 = @intCast(@offsetOf(vm.Instance, "mem_addrs") + @sizeOf(usize));
    try e.emitLoadSignedOffset(LA_A1, LA_A2, mem_addrs_len_off, LA_T1, 8);
    try e.emitLoadImm(LA_T1, @intCast(mem_idx));
    done_patches[done_count] = e.code.items.len;
    done_count += 1;
    try e.emitBranch16(0x1B, LA_T1, LA_A1, 0); // bgeu mem_idx, len, done

    try e.emitLoadSignedOffset(LA_A2, LA_A2, mem_addrs_ptr_off, LA_T1, 8);
    try e.emitSlliD(LA_T1, LA_T1, 2);
    try e.emitAddD(LA_A2, LA_A2, LA_T1);
    try e.emitLdW(LA_A2, LA_A2, 0); // u32 mem_addr, sign-extended by ld.w
    try e.emitSlliD(LA_A2, LA_A2, 32);
    try e.emitSrliD(LA_A2, LA_A2, 32); // zero-extend

    const mems_ptr_off: i64 = @intCast(@offsetOf(vm.Store, "mems") + @offsetOf(@FieldType(vm.Store, "mems"), "items"));
    const mems_len_off: i64 = @intCast(@offsetOf(vm.Store, "mems") + @offsetOf(@FieldType(vm.Store, "mems"), "items") + @sizeOf(usize));
    try e.emitLoadSignedOffset(LA_A1, LA_T0, mems_len_off, LA_T1, 8);
    done_patches[done_count] = e.code.items.len;
    done_count += 1;
    try e.emitBranch16(0x1B, LA_A2, LA_A1, 0); // bgeu mem_addr, mems.len, done

    try e.emitLoadSignedOffset(LA_T0, LA_T0, mems_ptr_off, LA_T1, 8);
    try e.emitLoadImm(LA_T1, @intCast(@sizeOf(vm.MemoryInstance)));
    try e.emit3R(0x3B, LA_A2, LA_A2, LA_T1); // mul.d
    try e.emitAddD(LA_T0, LA_T0, LA_A2); // &mems.items[mem_addr]

    try emitBitsetMarkWord(e, LA_T0, page_reg, mem_words_off, mem_cnt_off);
    if (store_bytes > 1) {
        try e.emitLoadSignedOffset(LA_A2, LA_SP, 64, LA_T1, 8);
        const skip1 = e.code.items.len;
        try e.emitBranch16(0x16, LA_A2, page_reg, 0);
        try e.emitLoadImm(LA_T1, 65536);
        const skip2 = e.code.items.len;
        try e.emitBranch16(0x1B, LA_A2, LA_T1, 0);
        try emitBitsetMarkWord(e, LA_T0, LA_A2, mem_words_off, mem_cnt_off);
        const here: i64 = @intCast(e.code.items.len);
        try e.patchBranch16At(skip1, @intCast(here - @as(i64, @intCast(skip1))));
        try e.patchBranch16At(skip2, @intCast(here - @as(i64, @intCast(skip2))));
    }

    const done_pos: i64 = @intCast(e.code.items.len);
    for (done_patches[0..done_count]) |pos| {
        try e.patchBranch16At(pos, @intCast(done_pos - @as(i64, @intCast(pos))));
    }
    for (work_regs, 0..) |r, i| {
        try e.emitLoadSignedOffset(r, LA_SP, @intCast(i * 8), LA_T0, 8);
    }
    try e.emitAddiD(LA_SP, LA_SP, 80);
}
