const std = @import("std");
const gc_mod = @import("../../gc.zig");
const jit = @import("../../jit_impl.zig");
const gc_sp = @import("../gc_statepoints.zig");
const runtime_helpers = @import("../runtime_helpers.zig");
const enc_mod = @import("encoder.zig");
const emit_fp = @import("emit_fp_simd.zig");
const emit_call_ref_pic = @import("emit_call_ref_pic.zig");
const unwind = @import("../unwind.zig");

const MachInstr = jit.MachInstr;
const RiscV64Encoder = enc_mod.RiscV64Encoder;
const RV_T0 = enc_mod.RV_T0;
const RV_T1 = enc_mod.RV_T1;
const RV_T2 = enc_mod.RV_T2;
const RV_FP = enc_mod.RV_FP;
const RV_A0 = enc_mod.RV_A0;
const RV_A1 = enc_mod.RV_A1;
const RV_A2 = enc_mod.RV_A2;
const RV_A3 = enc_mod.RV_A3;
const RV_A4 = enc_mod.RV_A4;
const RV_RA = enc_mod.RV_RA;
const RV_T3: u5 = 28;
const RV_T4: u5 = 29;
const RV_T5: u5 = 30;
const RV_T6: u5 = 31;
const RV_SP = enc_mod.RV_SP;

fn patchBranchWord(e: *RiscV64Encoder, patch_pos: usize, funct3: u3, rs1: u5, rs2: u5) void {
    const delta: i64 = @as(i64, @intCast(e.code.items.len)) - @as(i64, @intCast(patch_pos));
    const w = RiscV64Encoder.encodeB(0x63, funct3, rs1, rs2, @intCast(delta));
    std.mem.writeInt(u32, e.code.items[patch_pos..][0..4], w, .little);
}

fn patchJumpWord(e: *RiscV64Encoder, patch_pos: usize) void {
    const diff: i64 = @as(i64, @intCast(e.code.items.len)) - @as(i64, @intCast(patch_pos));
    const uimm: u32 = @bitCast(@as(i32, @intCast(diff)));
    const w: u32 = (((uimm >> 20) & 1) << 31) |
        (((uimm >> 1) & 0x3FF) << 21) |
        (((uimm >> 11) & 1) << 20) |
        (((uimm >> 12) & 0xFF) << 12) | 0x6F;
    std.mem.writeInt(u32, e.code.items[patch_pos..][0..4], w, .little);
}

fn emitPicLookupSlots(
    e: *RiscV64Encoder,
    ctx_reg: u5,
    idx32_reg: u5,
    expected_type_idx: u32,
    ic_index: u32,
    hit_jumps: *[4]usize,
) ![2]usize {
    const cache_ptr_off: i64 = @intCast(@offsetOf(jit.JitContext, "inline_cache_ptr"));
    const cache_len_off: i64 = @intCast(@offsetOf(jit.JitContext, "inline_cache_len"));
    try e.emitLoadSignedOffset(RV_T2, ctx_reg, cache_ptr_off, RV_T0, 3);
    const p_null_cache = e.code.items.len;
    try e.emitWord(0); // beq t2, x0, slow_path
    try e.emitLoadSignedOffset(RV_T0, ctx_reg, cache_len_off, RV_T1, 3);
    try e.emitLoadImm(RV_T1, @intCast(ic_index));
    const p_oob_cache = e.code.items.len;
    try e.emitWord(0); // bgeu t1, t0, slow_path

    const entry_off: i64 = @intCast(@as(u64, ic_index) * @sizeOf(jit.InlineCacheEntry));
    if (entry_off != 0) {
        try e.emitLoadImm(RV_T0, entry_off);
        try e.emitAdd(RV_T2, RV_T2, RV_T0);
    }
    try e.emitLoadImm(RV_T6, @as(i64, expected_type_idx));

    inline for (0..4) |slot_i| {
        const base: i64 = @intCast(slot_i * @sizeOf(jit.InlineCacheTarget));
        try e.emitLoadSignedOffset(RV_T0, RV_T2, base + 0, RV_T1, 6); // lwu callee_idx
        const p_idx_ne = e.code.items.len;
        try e.emitWord(0);
        try e.emitLoadSignedOffset(RV_T0, RV_T2, base + 16, RV_T1, 6); // lwu type_idx
        const p_type_ne = e.code.items.len;
        try e.emitWord(0);
        try e.emitLoadSignedOffset(RV_T1, RV_T2, base + 8, RV_T0, 3); // ld callee_ptr
        const p_ptr_zero = e.code.items.len;
        try e.emitWord(0);
        hit_jumps[slot_i] = e.code.items.len;
        try e.emitWord(0); // jal x0, hit_ready

        patchBranchWord(e, p_idx_ne, 1, RV_T0, idx32_reg); // bne
        patchBranchWord(e, p_type_ne, 1, RV_T0, RV_T6); // bne
        patchBranchWord(e, p_ptr_zero, 0, RV_T1, 0); // beq t1, x0
    }
    return .{ p_null_cache, p_oob_cache };
}

/// Emits 4-slot RISC-V 64 Polymorphic Inline Cache (PIC) lookup + slow-path miss fallback.
/// Expects `ctx_reg` (`RV_A0`) to hold `*JitContext` and `idx32_reg` (`RV_T5`) to hold zero-extended `u32` table index.
/// Ends with resolved target pointer in `RV_T1`, `*JitContext` in `RV_A0`, and `RV_A1..RV_A4` populated with call args.
pub fn emitRiscV64PicResolveAndPrepareArgs(e: *RiscV64Encoder, instr: MachInstr, is_tail: bool) !void {
    const expected_type_idx: u32 = @truncate(@as(u64, @bitCast(instr.imm)));
    var hit_jumps: [4]usize = undefined;
    const guards = try emitPicLookupSlots(e, RV_A0, RV_T5, expected_type_idx, instr.jump_target, &hit_jumps);

    // Slow path (PIC miss)
    patchBranchWord(e, guards[0], 0, RV_T2, 0); // beq
    patchBranchWord(e, guards[1], 7, RV_T1, RV_T0); // bgeu
    if (instr.has_index) {
        if (is_tail) {
            const arg0_off: i64 = @intCast(@offsetOf(jit.JitContext, "indirect_arg0"));
            try e.emitStoreSignedOffset(RV_T4, RV_A0, arg0_off, RV_T0, 3);
        } else {
            try loadHelperArgRaw(e, RV_T1, instr.rm);
            const arg0_off: i64 = @intCast(@offsetOf(jit.JitContext, "indirect_arg0"));
            try e.emitStoreSignedOffset(RV_T1, RV_A0, arg0_off, RV_T0, 3);
        }
    }
    const type_and_ic: u64 = (@as(u64, expected_type_idx) << 32) | instr.jump_target;
    try e.emitLoadImm(RV_A1, @bitCast(type_and_ic));
    try e.emitAddiw(RV_A2, RV_T5, 0);
    try e.emitAddi(RV_A3, 0, 0);
    try emit_fp.emitCallFn(e, @intFromPtr(&jit.jitCallIndirectSlowPathHelper));
    try e.emitAddi(RV_T1, RV_A0, 0);
    try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
    if (instr.has_index) {
        const arg0_off: i64 = @intCast(@offsetOf(jit.JitContext, "indirect_arg0"));
        try e.emitLoadSignedOffset(RV_A1, RV_A0, arg0_off, RV_T0, 3);
    }
    const p_slow_done = e.code.items.len;
    try e.emitWord(0); // jal x0, args_ready

    // Hit path joins here
    for (hit_jumps) |hj| patchJumpWord(e, hj);
    if (instr.has_index) {
        if (is_tail) {
            try e.emitAddi(RV_A1, RV_T4, 0);
        } else {
            try loadHelperArgRaw(e, RV_A1, instr.rm);
        }
    }
    patchJumpWord(e, p_slow_done);
    if (instr.has_index and instr.scale > 0) {
        var si: usize = 1;
        while (si <= instr.scale) : (si += 1) {
            const off: i64 = @intCast(@offsetOf(jit.JitContext, "extra_call_args") + si * 8);
            try e.emitLoadSignedOffset(@intCast(11 + si), RV_A0, off, RV_T0, 3);
        }
    }
}

fn moveRawArgReg(e: *RiscV64Encoder, dst: u5, raw_src: u8) !void {
    if (emit_fp.isFpReg(raw_src)) {
        try emit_fp.emitFmvFromFp(e, dst, emit_fp.fp5(raw_src), true);
    } else {
        try e.emitAddi(dst, emit_fp.reg5(raw_src), 0);
    }
}

fn loadHelperArgRaw(e: *RiscV64Encoder, dst: u5, raw_src: u8) !void {
    if (emit_fp.isFpReg(raw_src)) {
        try emit_fp.emitFmvFromFp(e, dst, emit_fp.fp5(raw_src), true);
    } else {
        try emit_fp.loadSavedRegOrDirect(e, dst, emit_fp.reg5(raw_src));
    }
}

/// Saves the temporary registers (t0-t3) the GC publication
/// sequences below use, on a 32-byte stack block; the matching
/// restore is emitGcScratchRestoreRiscV. As a pair the two are
/// stack-neutral and preserve every register they touch, so a
/// sequence can wrap any call site, whatever the site holds live
/// in those registers (GC Phase 3.3). The sequences never write
/// s0 and never emit a call, so ra is untouched; every position is
/// tracked in bytes, so the mix of 2- and 4-byte instructions the
/// RVC-enabled encoder produces needs no alignment assumption.
fn emitGcScratchSaveRiscV(e: *RiscV64Encoder) !void {
    try e.emitAddi(RV_SP, RV_SP, @bitCast(@as(i12, -32)));
    try e.emitStoreSignedOffset(RV_T0, RV_SP, 0, RV_T6, 3);
    try e.emitStoreSignedOffset(RV_T1, RV_SP, 8, RV_T6, 3);
    try e.emitStoreSignedOffset(RV_T2, RV_SP, 16, RV_T6, 3);
    try e.emitStoreSignedOffset(RV_T3, RV_SP, 24, RV_T6, 3);
}

fn emitGcScratchRestoreRiscV(e: *RiscV64Encoder) !void {
    try e.emitLoadSignedOffset(RV_T0, RV_SP, 0, RV_T6, 3);
    try e.emitLoadSignedOffset(RV_T1, RV_SP, 8, RV_T6, 3);
    try e.emitLoadSignedOffset(RV_T2, RV_SP, 16, RV_T6, 3);
    try e.emitLoadSignedOffset(RV_T3, RV_SP, 24, RV_T6, 3);
    try e.emitAddi(RV_SP, RV_SP, 32);
}

/// Emits the GC statepoint mailbox stores for an allocation helper
/// call site (GC Phase 3.3, mirroring the x86_64 baseline of GC
/// Phase 2): the JitContext receives this site's statepoint id and
/// the current frame pointer, so the helper can publish the live
/// frame to the collector. The context pointer is already in a0 at
/// this point of the helper call sequence and t0/t1 are scratch;
/// the mailbox is written before the argument registers are
/// loaded. Functions with no heap-typed local emit nothing. (The
/// riscv64 prologue always builds a frame, so there is no leaf
/// case.)
fn emitStatepointMailboxRiscV(e: *RiscV64Encoder) !void {
    if (e.gc_root_count == 0) return;
    const id = gc_sp.nextStatepointId();
    try e.gc_statepoints.append(.{ .id = id, .code_offset = @intCast(e.code.items.len), .roots = &.{} });
    try e.emitStoreSignedOffset(RV_FP, RV_A0, @intCast(@offsetOf(jit.JitContext, "gc_frame_ptr")), RV_T0, 3); // sd s0, gc_frame_ptr(a0)
    try e.emitLoadImm(RV_T0, @intCast(id));
    try e.emitStoreSignedOffset(RV_T0, RV_A0, @intCast(@offsetOf(jit.JitContext, "gc_statepoint_id")), RV_T1, 3); // sd t0, gc_statepoint_id(a0)
}

/// Publishes the current frame on the JitContext frame stack before
/// a call, so a collection fired inside the callee walks this frame
/// as a suspended caller (GC Phase 3.3, mirroring the x86_64
/// publication stack of GC Phase 3.1). Returns the site id for the
/// matching emitCallSitePopRiscV, or null when this function
/// publishes nothing (no heap-typed local).
pub fn emitCallSitePushRiscV(e: *RiscV64Encoder) !?u64 {
    if (e.gc_root_count == 0) return null;
    const id = gc_sp.nextStatepointId();
    try e.gc_statepoints.append(.{ .id = id, .code_offset = @intCast(e.code.items.len), .roots = &.{} });
    const stack_off: i64 = @intCast(@offsetOf(jit.JitContext, "gc_frame_stack"));
    const depth_off: i64 = @intCast(@offsetOf(jit.JitContext, "gc_frame_depth"));
    const stack_cap: i64 = @intCast((@offsetOf(jit.JitContext, "gc_frame_depth") - @offsetOf(jit.JitContext, "gc_frame_stack")) / @sizeOf(gc_sp.GcFrameSlot));
    try emitGcScratchSaveRiscV(e);
    try e.emitLoadSignedOffset(RV_T0, RV_FP, e.ctx_stack_offset, RV_T1, 3); // ld t0, ctx_stack_offset(s0)
    // Depth address in t1, depth value in t2.
    try e.emitLoadImm(RV_T1, depth_off);
    try e.emitAdd(RV_T1, RV_T0, RV_T1);
    try e.emitLoadSignedOffset(RV_T2, RV_T1, 0, RV_T3, 2); // lw t2, 0(t1)
    try e.emitLoadImm(RV_T3, stack_cap);
    const full_pos = e.code.items.len;
    try e.emitWord(0); // bgeu t2, t3, done (patched below)
    // Slot address: t1 = ctx + gc_frame_stack + depth * 16.
    try e.emitSlli(RV_T2, RV_T2, 4);
    try e.emitLoadImm(RV_T1, stack_off);
    try e.emitAdd(RV_T1, RV_T0, RV_T1);
    try e.emitAdd(RV_T1, RV_T1, RV_T2);
    try e.emitStoreSignedOffset(RV_FP, RV_T1, 8, RV_T3, 3); // sd s0, 8(t1) (frame pointer)
    try e.emitLoadImm(RV_T2, @intCast(id));
    try e.emitStoreSignedOffset(RV_T2, RV_T1, 0, RV_T3, 3); // sd t2, 0(t1) (statepoint id)
    // depth += 1, through a fresh address (t1 holds the slot now).
    try e.emitLoadImm(RV_T1, depth_off);
    try e.emitAdd(RV_T1, RV_T0, RV_T1);
    try e.emitLoadSignedOffset(RV_T2, RV_T1, 0, RV_T3, 2); // lw t2, 0(t1)
    try e.emitAddiw(RV_T2, RV_T2, 1);
    try e.emitStoreSignedOffset(RV_T2, RV_T1, 0, RV_T3, 2); // sw t2, 0(t1)
    patchBranchWord(e, full_pos, 7, RV_T2, RV_T3); // bgeu t2, t3
    try emitGcScratchRestoreRiscV(e);
    return id;
}

/// Removes the frame emitCallSitePushRiscV published for site `id`
/// after the call returns (GC Phase 3.3). The pop only fires when
/// the stack top is exactly this site's pair, mirroring the x86_64
/// baseline: a frame published by an inner call that trapped or
/// longjmp'd past its own pop is left for the next matching pop,
/// never popped by the wrong site. a0 (the call result) is never
/// touched.
pub fn emitCallSitePopRiscV(e: *RiscV64Encoder, id: u64) !void {
    const stack_off: i64 = @intCast(@offsetOf(jit.JitContext, "gc_frame_stack"));
    const depth_off: i64 = @intCast(@offsetOf(jit.JitContext, "gc_frame_depth"));
    try emitGcScratchSaveRiscV(e);
    try e.emitLoadSignedOffset(RV_T0, RV_FP, e.ctx_stack_offset, RV_T1, 3); // ld t0, ctx_stack_offset(s0)
    // Depth address in t1 (kept), depth value in t2.
    try e.emitLoadImm(RV_T1, depth_off);
    try e.emitAdd(RV_T1, RV_T0, RV_T1);
    try e.emitLoadSignedOffset(RV_T2, RV_T1, 0, RV_T3, 2); // lw t2, 0(t1)
    const empty_pos = e.code.items.len;
    try e.emitWord(0); // beq t2, x0, done (patched below)
    try e.emitAddiw(RV_T2, RV_T2, @bitCast(@as(i12, -1))); // top index
    // Slot address: t3 = ctx + gc_frame_stack + top * 16.
    try e.emitSlli(RV_T2, RV_T2, 4);
    try e.emitLoadImm(RV_T3, stack_off);
    try e.emitAdd(RV_T3, RV_T0, RV_T3);
    try e.emitAdd(RV_T3, RV_T3, RV_T2);
    try e.emitLoadSignedOffset(RV_T2, RV_T3, 8, RV_T0, 3); // ld t2, 8(t3) (published frame pointer)
    const fp_pos = e.code.items.len;
    try e.emitWord(0); // bne t2, s0, done (patched below)
    try e.emitLoadSignedOffset(RV_T2, RV_T3, 0, RV_T0, 3); // ld t2, 0(t3) (published statepoint id)
    try e.emitLoadImm(RV_T3, @intCast(id));
    const id_pos = e.code.items.len;
    try e.emitWord(0); // bne t2, t3, done (patched below)
    // Top matches: depth -= 1, through the address kept in t1.
    try e.emitLoadSignedOffset(RV_T2, RV_T1, 0, RV_T3, 2); // lw t2, 0(t1)
    try e.emitAddiw(RV_T2, RV_T2, @bitCast(@as(i12, -1)));
    try e.emitStoreSignedOffset(RV_T2, RV_T1, 0, RV_T3, 2); // sw t2, 0(t1)
    patchBranchWord(e, empty_pos, 0, RV_T2, 0); // beq t2, x0
    patchBranchWord(e, fp_pos, 1, RV_T2, RV_FP); // bne t2, s0
    patchBranchWord(e, id_pos, 1, RV_T2, RV_T3); // bne t2, t3
    try emitGcScratchRestoreRiscV(e);
}

/// Emits the GC safepoint poll (GC Phase 3.3). The selector places
/// an epoch_check at every function entry and loop header; this
/// check rides on it, as on x86_64 (GC Phase 3.2). The fast path
/// reads the heap's stop-the-world pause word through the context
/// in t0. When the word is set, the caller-saved registers are
/// saved, jit_gc_safepoint_poll is called with the context (it
/// parks this thread until the collection resumes the world) and
/// the registers are restored. The riscv64 prologue always builds
/// a frame, so the context slot always exists here.
pub fn emitGcPollCheckRiscV(e: *RiscV64Encoder) !void {
    const JitContext = jit.JitContext;
    const StoreT = @typeInfo(@FieldType(JitContext, "store")).pointer.child;
    const HeapT = @FieldType(StoreT, "gc_heap");
    const StwT = @FieldType(HeapT, "stw_sync");
    const pause_off: i64 = @intCast(@offsetOf(StoreT, "gc_heap") + @offsetOf(HeapT, "stw_sync") + @offsetOf(StwT, "pause_word"));
    try e.emitLoadSignedOffset(RV_T0, RV_FP, e.ctx_stack_offset, RV_T1, 3); // ld t0, ctx_stack_offset(s0)
    try e.emitLoadSignedOffset(RV_T0, RV_T0, @intCast(@offsetOf(JitContext, "store")), RV_T1, 3); // ld t0, 0(t0) (the Store)
    try e.emitLoadSignedOffset(RV_T0, RV_T0, pause_off, RV_T1, 2); // lw t0, pause_word(t0)
    const zero_pos = e.code.items.len;
    try e.emitWord(0); // beq t0, x0, done (patched below)
    // Slow path: park this thread until the collection finishes.
    try emit_fp.emitSaveCallerRegs(e);
    try e.emitLoadSignedOffset(RV_A0, RV_FP, e.ctx_stack_offset, RV_T0, 3); // ld a0, ctx_stack_offset(s0)
    try emit_fp.emitCallFn(e, @intFromPtr(&runtime_helpers.jit_gc_safepoint_poll));
    try emit_fp.emitRestoreCallerRegs(e, null);
    patchBranchWord(e, zero_pos, 0, RV_T0, 0); // beq t0, x0
}

/// Emits RISC-V 64 native tail calls, exception handling, `call_ref`, and WasmGC ops.
pub fn encodeRiscV64GcEh(e: *RiscV64Encoder, instr: MachInstr) !bool {
    switch (instr.kind) {
        .store_extra_arg => {
            try e.emitLoadSignedOffset(RV_T1, RV_FP, instr.mem_offset, RV_T0, 3);
            const off: i64 = @intCast(@offsetOf(jit.JitContext, "extra_call_args") + @as(usize, @intCast(instr.imm)) * 8);
            if (emit_fp.isFpReg(instr.rn)) {
                try emit_fp.emitFmvFromFp(e, RV_T2, emit_fp.fp5(instr.rn), true);
                try e.emitStoreSignedOffset(RV_T2, RV_T1, off, RV_T0, 3);
            } else {
                try e.emitStoreSignedOffset(emit_fp.reg5(instr.rn), RV_T1, off, RV_T0, 3);
            }
            return true;
        },
        .tail_call_direct => {
            const param_count = instr.imm;
            if (param_count >= 1) try moveRawArgReg(e, RV_T3, instr.rn);
            if (param_count >= 2) try moveRawArgReg(e, RV_T4, instr.rm);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            if (param_count > 2) {
                const max_p = @min(@as(usize, @intCast(param_count)), 6);
                var pi: usize = 2;
                while (pi < max_p) : (pi += 1) {
                    const off: i64 = @intCast(@offsetOf(jit.JitContext, "extra_call_args") + pi * 8);
                    try e.emitLoadSignedOffset(@intCast(11 + pi), RV_A0, off, RV_T0, 3);
                }
            }
            if (param_count >= 1) try e.emitAddi(RV_A1, RV_T3, 0);
            if (param_count >= 2) try e.emitAddi(RV_A2, RV_T4, 0);
            try unwind.emitFramePopOnlyRiscV64(e);
            try e.call_patches.append(.{
                .patch_pos = e.code.items.len,
                .target_func_idx = instr.jump_target,
            });
            try e.emitWord(0x0000006F); // jal x0, target (patched by linker)
            return true;
        },
        .tail_call_indirect_ic => {
            const gc_site = try emitCallSitePushRiscV(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try e.emitSlli(RV_T5, emit_fp.reg5(instr.rn), 32);
            try e.emitSrli(RV_T5, RV_T5, 32);
            if (instr.has_index) try moveRawArgReg(e, RV_T4, instr.rm);
            try emitRiscV64PicResolveAndPrepareArgs(e, instr, true);
            if (gc_site) |site_id| try emitCallSitePopRiscV(e, site_id);
            try unwind.emitFramePopOnlyRiscV64(e);
            try e.emitJalr(0, RV_T1, 0);
            return true;
        },
        .call_ref_helper => {
            const gc_site = try emitCallSitePushRiscV(e);
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            if (instr.has_index) {
                try loadHelperArgRaw(e, RV_T1, instr.rm);
                const arg0_off: i64 = @intCast(@offsetOf(jit.JitContext, "indirect_arg0"));
                try e.emitStoreSignedOffset(RV_T1, RV_A0, arg0_off, RV_T0, 3);
            }
            try loadHelperArgRaw(e, RV_T5, instr.rn);
            const pic_hit_patch = try emit_call_ref_pic.emitCallRefPicCheckRiscV(e, instr.jump_target);
            const pic_type: u32 = @truncate(@as(u64, @bitCast(instr.imm)));
            const pic_type_and_ic: u64 = (@as(u64, pic_type) << 32) | instr.jump_target;
            try e.emitLoadImm(RV_A1, @bitCast(pic_type_and_ic));
            try loadHelperArgRaw(e, RV_A2, instr.rn);
            try emit_fp.emitCallFn(e, @intFromPtr(&jit.jitCallRefSlowPathHelperIc));
            try e.emitAddi(RV_T1, RV_A0, 0);
            emit_call_ref_pic.patchPicJump(e, pic_hit_patch);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            if (instr.has_index) {
                try loadHelperArgRaw(e, RV_A1, instr.rm);
                var si: usize = 1;
                while (si <= instr.scale) : (si += 1) {
                    const off: i64 = @intCast(@offsetOf(jit.JitContext, "extra_call_args") + si * 8);
                    try e.emitLoadSignedOffset(@intCast(11 + si), RV_A0, off, RV_T0, 3);
                }
            }
            try e.emitJalr(RV_RA, RV_T1, 0);
            if (gc_site) |site_id| try emitCallSitePopRiscV(e, site_id);
            try emit_fp.emitRestoreCallerRegs(e, if ((instr.op_size & 1) == 1) instr.rd else null);
            if ((instr.op_size & 0x80) != 0) {
                try e.emitLoadSignedOffset(RV_T1, RV_FP, instr.mem_offset, RV_T0, 3);
                try e.emitLoadSignedOffset(RV_T0, RV_T1, @intCast(@offsetOf(jit.JitContext, "exception_pending")), RV_T2, 3);
                try e.emitCondJumpInverted(0, RV_T0, 0, 0xFFFFFFFE);
            }
            return true;
        },
        .tail_call_ref_helper => {
            const gc_site = try emitCallSitePushRiscV(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try e.emitAddi(RV_T3, emit_fp.reg5(instr.rn), 0);
            if (instr.has_index) {
                try moveRawArgReg(e, RV_T4, instr.rm);
                const arg0_off: i64 = @intCast(@offsetOf(jit.JitContext, "indirect_arg0"));
                try e.emitStoreSignedOffset(RV_T4, RV_A0, arg0_off, RV_T0, 3);
            }
            try e.emitAddi(RV_T5, RV_T3, 0);
            const pic_hit_patch = try emit_call_ref_pic.emitCallRefPicCheckRiscV(e, instr.jump_target);
            const pic_type: u32 = @truncate(@as(u64, @bitCast(instr.imm)));
            const pic_type_and_ic: u64 = (@as(u64, pic_type) << 32) | instr.jump_target;
            try e.emitLoadImm(RV_A1, @bitCast(pic_type_and_ic));
            try e.emitAddi(RV_A2, RV_T5, 0);
            try emit_fp.emitCallFn(e, @intFromPtr(&jit.jitCallRefSlowPathHelperIc));
            try e.emitAddi(RV_T1, RV_A0, 0);
            emit_call_ref_pic.patchPicJump(e, pic_hit_patch);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            if (instr.has_index) {
                const arg0_off: i64 = @intCast(@offsetOf(jit.JitContext, "indirect_arg0"));
                try e.emitLoadSignedOffset(RV_A1, RV_A0, arg0_off, RV_T0, 3);
                var si: usize = 1;
                while (si <= instr.scale) : (si += 1) {
                    const off: i64 = @intCast(@offsetOf(jit.JitContext, "extra_call_args") + si * 8);
                    try e.emitLoadSignedOffset(@intCast(11 + si), RV_A0, off, RV_T0, 3);
                }
            }
            if (gc_site) |site_id| try emitCallSitePopRiscV(e, site_id);
            try unwind.emitFramePopOnlyRiscV64(e);
            try e.emitJalr(0, RV_T1, 0);
            return true;
        },
        .throw_exception_helper => {
            if (instr.jump_target != 0) {
                try e.emitLoadSignedOffset(RV_T1, RV_FP, instr.mem_offset, RV_T0, 3);
                try e.emitLoadImm(RV_T0, instr.imm);
                try e.emitStoreSignedOffset(RV_T0, RV_T1, @intCast(@offsetOf(jit.JitContext, "active_exception_tag")), RV_T2, 3);
                try e.emitJmp(instr.jump_target - 1);
            } else {
                try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
                try e.emitLoadImm(RV_A1, instr.imm);
                try emit_fp.emitCallFn(e, @intFromPtr(&jit.jit_throw_exception));
                try e.emitJmp(0xFFFFFFFE);
            }
            return true;
        },
        .rethrow_exception_helper => {
            if (instr.jump_target != 0) {
                try e.emitLoadSignedOffset(RV_T1, RV_FP, instr.mem_offset, RV_T0, 3);
                try e.emitAddi(RV_T0, 0, 1);
                try e.emitStoreSignedOffset(RV_T0, RV_T1, @intCast(@offsetOf(jit.JitContext, "exception_pending")), RV_T2, 3);
                try e.emitJmp(instr.jump_target - 1);
            } else {
                try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
                try e.emitLoadSignedOffset(RV_A1, RV_A0, @intCast(@offsetOf(jit.JitContext, "active_exception_tag")), RV_T0, 3);
                try emit_fp.emitCallFn(e, @intFromPtr(&jit.jit_throw_exception));
                try e.emitJmp(0xFFFFFFFE);
            }
            return true;
        },
        .try_begin_helper, .try_end_helper => {
            try e.emitLoadSignedOffset(RV_T1, RV_FP, instr.mem_offset, RV_T0, 3);
            const td_off: i64 = @intCast(@offsetOf(jit.JitContext, "try_depth"));
            try e.emitLoadSignedOffset(RV_T0, RV_T1, td_off, RV_T2, 2);
            const delta: i12 = if (instr.kind == .try_begin_helper) 1 else -1;
            try e.emitAddiw(RV_T0, RV_T0, @bitCast(delta));
            try e.emitStoreSignedOffset(RV_T0, RV_T1, td_off, RV_T2, 2);
            return true;
        },
        .clear_exception_helper => {
            try e.emitLoadSignedOffset(RV_T1, RV_FP, instr.mem_offset, RV_T0, 3);
            try e.emitStoreSignedOffset(0, RV_T1, @intCast(@offsetOf(jit.JitContext, "exception_pending")), RV_T0, 3);
            return true;
        },
        .check_exception_tag_helper => {
            try e.emitLoadSignedOffset(RV_T1, RV_FP, instr.mem_offset, RV_T0, 3);
            try e.emitLoadSignedOffset(RV_T0, RV_T1, @intCast(@offsetOf(jit.JitContext, "active_exception_tag")), RV_T2, 3);
            try e.emitLoadImm(RV_T1, instr.imm);
            try e.emitSub(RV_T0, RV_T0, RV_T1);
            const dst = if (emit_fp.isFpReg(instr.rd)) RV_T2 else emit_fp.reg5(instr.rd);
            try e.emitI(0x13, dst, 3, RV_T0, 1); // sltiu dst, t0, 1
            if (emit_fp.isFpReg(instr.rd)) try emit_fp.emitFmvToFp(e, emit_fp.fp5(instr.rd), dst, false);
            return true;
        },
        .check_exception_unwind_helper => {
            try e.emitLoadSignedOffset(RV_T1, RV_FP, instr.mem_offset, RV_T0, 3);
            try e.emitLoadSignedOffset(RV_T0, RV_T1, @intCast(@offsetOf(jit.JitContext, "exception_pending")), RV_T2, 3);
            try e.emitCondJumpInverted(0, RV_T0, 0, instr.jump_target);
            return true;
        },
        .load_exception_param_helper => {
            const off: i64 = @intCast(@offsetOf(jit.JitContext, "caught_exception_vals") + @as(usize, @intCast(instr.imm)) * 8);
            try e.emitLoadSignedOffset(RV_T1, RV_FP, instr.mem_offset, RV_T0, 3);
            if (emit_fp.isFpReg(instr.rd)) {
                try e.emitLoadSignedOffset(RV_T0, RV_T1, off, RV_T2, 3);
                try emit_fp.emitFmvToFp(e, emit_fp.fp5(instr.rd), RV_T0, true);
            } else {
                try e.emitLoadSignedOffset(emit_fp.reg5(instr.rd), RV_T1, off, RV_T2, 3);
            }
            return true;
        },
        .store_exception_param_helper => {
            const off: i64 = @intCast(@offsetOf(jit.JitContext, "caught_exception_vals") + @as(usize, @intCast(instr.imm)) * 8);
            try e.emitLoadSignedOffset(RV_T1, RV_FP, instr.mem_offset, RV_T0, 3);
            if (emit_fp.isFpReg(instr.rn)) {
                try emit_fp.emitFmvFromFp(e, RV_T0, emit_fp.fp5(instr.rn), true);
                try e.emitStoreSignedOffset(RV_T0, RV_T1, off, RV_T2, 3);
            } else {
                try e.emitStoreSignedOffset(emit_fp.reg5(instr.rn), RV_T1, off, RV_T2, 3);
            }
            return true;
        },
        .gc_struct_new_helper, .gc_struct_new_many_helper => {
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try emitStatepointMailboxRiscV(e);
            try e.emitLoadImm(RV_A1, instr.imm);
            if (instr.has_index) try loadHelperArgRaw(e, RV_A2, instr.rn) else try e.emitAddi(RV_A2, 0, 0);
            if (instr.op_size >= 2) try loadHelperArgRaw(e, RV_A3, instr.rm) else try e.emitAddi(RV_A3, 0, 0);
            const fn_addr: usize = if (instr.kind == .gc_struct_new_many_helper)
                @intFromPtr(&jit.jit_gc_struct_new_many)
            else
                @intFromPtr(&jit.jit_gc_struct_new);
            try emit_fp.emitCallFn(e, fn_addr);
            try emit_fp.emitRestoreCallerRegs(e, instr.rd);
            return true;
        },
        .gc_struct_get_helper => {
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try e.emitLoadImm(RV_A1, instr.imm);
            try loadHelperArgRaw(e, RV_A2, instr.rn);
            try emit_fp.emitCallFn(e, @intFromPtr(&jit.jit_gc_struct_get));
            try emit_fp.emitRestoreCallerRegs(e, instr.rd);
            return true;
        },
        .global_get_helper => {
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try e.emitLoadImm(RV_A1, instr.imm);
            try emit_fp.emitCallFn(e, @intFromPtr(&jit.jit_global_get));
            try emit_fp.emitRestoreCallerRegs(e, instr.rd);
            return true;
        },
        .global_set_helper => {
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try e.emitLoadImm(RV_A1, instr.imm);
            try loadHelperArgRaw(e, RV_A2, instr.rn);
            try emit_fp.emitCallFn(e, @intFromPtr(&jit.jit_global_set));
            try emit_fp.emitRestoreCallerRegs(e, null);
            return true;
        },
        .ref_func_helper => {
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try e.emitLoadImm(RV_A1, instr.imm);
            try emit_fp.emitCallFn(e, @intFromPtr(&jit.jit_ref_func));
            try emit_fp.emitRestoreCallerRegs(e, instr.rd);
            return true;
        },
        .ref_as_non_null_helper => {
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try loadHelperArgRaw(e, RV_A1, instr.rn);
            try e.emitLoadImm(RV_A2, instr.imm);
            try emit_fp.emitCallFn(e, @intFromPtr(&jit.jit_ref_as_non_null));
            try emit_fp.emitRestoreCallerRegs(e, instr.rd);
            return true;
        },
        .gc_struct_set_helper => {
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try e.emitLoadImm(RV_A1, instr.imm);
            try loadHelperArgRaw(e, RV_A2, instr.rn);
            try loadHelperArgRaw(e, RV_A3, instr.rm);
            try emit_fp.emitCallFn(e, @intFromPtr(&jit.jit_gc_struct_set));
            try emit_fp.emitRestoreCallerRegs(e, null);
            return true;
        },
        .gc_array_new_helper => {
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try emitStatepointMailboxRiscV(e);
            try e.emitLoadImm(RV_A1, instr.imm);
            if (instr.has_index) try loadHelperArgRaw(e, RV_A2, instr.rn) else try e.emitAddi(RV_A2, 0, 0);
            try loadHelperArgRaw(e, RV_A3, instr.rm);
            try emit_fp.emitCallFn(e, @intFromPtr(&jit.jit_gc_array_new));
            try emit_fp.emitRestoreCallerRegs(e, instr.rd);
            return true;
        },
        .gc_array_get_helper => {
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try e.emitLoadImm(RV_A1, instr.imm);
            try loadHelperArgRaw(e, RV_A2, instr.rn);
            try loadHelperArgRaw(e, RV_A3, instr.rm);
            try emit_fp.emitCallFn(e, @intFromPtr(&jit.jit_gc_array_get));
            try emit_fp.emitRestoreCallerRegs(e, instr.rd);
            return true;
        },
        .gc_array_set_helper => {
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try e.emitLoadImm(RV_A1, @intCast(instr.jump_target));
            try loadHelperArgRaw(e, RV_A2, instr.rn);
            try loadHelperArgRaw(e, RV_A3, instr.rm);
            try loadHelperArgRaw(e, RV_A4, instr.rd);
            try emit_fp.emitCallFn(e, @intFromPtr(&jit.jit_gc_array_set));
            try emit_fp.emitRestoreCallerRegs(e, null);
            return true;
        },
        .gc_array_len_helper => {
            try e.emitAddi(RV_T0, emit_fp.reg5(instr.rn), 0);
            const p_le_zero = e.code.items.len;
            try e.emitWord(0); // bge x0, t0, slow
            try e.emitLoadImm(RV_T1, 65536);
            const p_big = e.code.items.len;
            try e.emitWord(0); // bgeu t0, t1, slow
            try e.emitLoadSignedOffset(RV_T1, RV_FP, instr.mem_offset, RV_T2, 3);
            const segs_off: i64 = @intCast(@offsetOf(jit.JitContext, "gc_segments_ptr"));
            try e.emitLoadSignedOffset(RV_T1, RV_T1, segs_off, RV_T2, 3);
            const p_null_segs = e.code.items.len;
            try e.emitWord(0); // beq t1, x0, slow
            try e.emitLoadSignedOffset(RV_T1, RV_T1, 0, RV_T2, 3); // segments[0]
            const p_null_seg0 = e.code.items.len;
            try e.emitWord(0); // beq t1, x0, slow
            try e.emitSlli(RV_T0, RV_T0, 3);
            try e.emitAdd(RV_T0, RV_T1, RV_T0);
            try e.emitLoadSignedOffset(RV_T1, RV_T0, 0, RV_T2, 3); // item
            const p_null_item = e.code.items.len;
            try e.emitWord(0); // beq t1, x0, slow
            const kind_off: i64 = @intCast(@offsetOf(gc_mod.HeapItem, "fast_kind"));
            try e.emitLoadSignedOffset(RV_T0, RV_T1, kind_off, RV_T2, 4); // lbu fast_kind
            try e.emitAddi(RV_T2, 0, 2);
            const p_not_arr = e.code.items.len;
            try e.emitWord(0); // bne t0, t2, slow
            const len_off: i64 = @intCast(@offsetOf(gc_mod.HeapItem, "fast_len"));
            try e.emitLoadSignedOffset(RV_T0, RV_T1, len_off, RV_T2, 2); // lw fast_len
            if (emit_fp.isFpReg(instr.rd)) {
                try emit_fp.emitFmvToFp(e, emit_fp.fp5(instr.rd), RV_T0, true);
            } else {
                try e.emitAddi(emit_fp.reg5(instr.rd), RV_T0, 0);
            }
            const p_done = e.code.items.len;
            try e.emitWord(0); // jal x0, done

            patchBranchWord(e, p_le_zero, 5, 0, RV_T0); // bge x0, t0
            patchBranchWord(e, p_big, 7, RV_T0, RV_T1); // bgeu t0, t1
            patchBranchWord(e, p_null_segs, 0, RV_T1, 0);
            patchBranchWord(e, p_null_seg0, 0, RV_T1, 0);
            patchBranchWord(e, p_null_item, 0, RV_T1, 0);
            patchBranchWord(e, p_not_arr, 1, RV_T0, RV_T2);

            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(RV_A0, RV_FP, instr.mem_offset, RV_T0, 3);
            try loadHelperArgRaw(e, RV_A1, instr.rn);
            try emit_fp.emitCallFn(e, @intFromPtr(&jit.jit_gc_array_len));
            try emit_fp.emitRestoreCallerRegs(e, instr.rd);
            patchJumpWord(e, p_done);
            return true;
        },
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
            // byte.
            const helper_class = target_is_abstract and
                (target_ht == 0x70 or target_ht == 0x73 or target_ht == 0x6F or target_ht == 0x72);
            const slow_class = target_is_abstract and
                (target_ht == 0x68 or target_ht == 0x69 or target_ht == 0x6C or
                    target_ht == 0x71 or target_ht == 0x74);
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
