//! LoongArch64 Mach encoder: direct and indirect calls, the
//! runtime-helper calls for globals and the TLS base, GC
//! call-site publication and the safepoint poll, mirroring the
//! riscv64 sequences in emit_fp_simd.zig / emit_gc_eh.zig.
//!
//! The callee convention is the shared one: a0 holds the
//! *JitContext and the wasm arguments follow in a1..a6, with the
//! arguments past the second staged by the selector in the
//! context's extra_call_args slots. A direct call is emitted as
//! a call_patches entry plus a `bl` placeholder the linker
//! resolves; an indirect call resolves through the four-slot
//! polymorphic inline cache, falling back to the slow-path
//! helper on a miss. Every call is wrapped in the GC call-site
//! publication pair when the function carries heap-typed locals,
//! and the exception-pending check after the restore jumps to
//! the shared unwind label through a long branch.

const std = @import("std");
const jit = @import("../../jit_impl.zig");
const gc_sp = @import("../gc_statepoints.zig");
const runtime_helpers = @import("../runtime_helpers.zig");
const enc_mod = @import("encoder.zig");
const emit_fp = @import("emit_fp.zig");

const MachInstr = jit.MachInstr;
const LoongArch64MachEncoder = enc_mod.LoongArch64MachEncoder;
const JitContext = jit.JitContext;

const LA_ZERO = enc_mod.LA_ZERO;
const LA_SP = enc_mod.LA_SP;
const LA_FP = enc_mod.LA_FP;
const LA_RA = enc_mod.LA_RA;
const LA_T0 = enc_mod.LA_SCRATCH;
const LA_T1 = enc_mod.LA_SCRATCH2;
const LA_A0: u8 = 4;
const LA_T2: u8 = 1; // ra, dead in straight-line sequence bodies
const LA_A1: u8 = 5;
const LA_A2: u8 = 6;
const LA_A3: u8 = 7;

/// Long conditional jump to a Mach label: an inverted imm16
/// branch skips over an unconditional `b` carried by the
/// encoder's jump patches. `skip_op` is the branch opcode that
/// SKIPS the jump (the inverse of the taken condition).
fn emitCondJumpToLabel(e: *LoongArch64MachEncoder, skip_op: u6, rj: u8, rk: u8, label: u32) !void {
    try e.emitBranch16(skip_op, rj, rk, 8);
    try e.jump_patches.append(.{ .patch_pos = e.code.items.len, .target_label = label });
    try e.emitWord(0x14 << 26); // b (offset written by resolveJumps)
}

fn emitExceptionCheck(e: *LoongArch64MachEncoder, instr: MachInstr) !void {
    try e.emitLoadSignedOffset(LA_T1, LA_FP, instr.mem_offset, LA_T0, 8);
    try e.emitLoadSignedOffset(LA_T0, LA_T1, @intCast(@offsetOf(JitContext, "exception_pending")), LA_T2, 8);
    // Skip the unwind jump when nothing is pending.
    try emitCondJumpToLabel(e, 0x16, LA_T0, LA_ZERO, 0xFFFFFFFE); // beq pending, zero, +8
}

// ----------------------------------------------------------------
// GC call-site publication (mirrors emitCallSitePushRiscV /
// emitCallSitePopRiscV in riscv64/emit_gc_eh.zig).
// ----------------------------------------------------------------

fn emitGcScratchSave(e: *LoongArch64MachEncoder) !void {
    try e.emitAddiD(LA_SP, LA_SP, -32);
    try e.emitStoreSignedOffset(LA_T0, LA_SP, 0, LA_T1, 8);
    try e.emitStoreSignedOffset(LA_T1, LA_SP, 8, LA_T0, 8);
    try e.emitStoreSignedOffset(LA_RA, LA_SP, 16, LA_T0, 8);
    try e.emitStoreSignedOffset(LA_A0, LA_SP, 24, LA_T0, 8);
}

fn emitGcScratchRestore(e: *LoongArch64MachEncoder) !void {
    try e.emitLoadSignedOffset(LA_T0, LA_SP, 0, LA_T1, 8);
    try e.emitLoadSignedOffset(LA_T1, LA_SP, 8, LA_T0, 8);
    try e.emitLoadSignedOffset(LA_RA, LA_SP, 16, LA_T0, 8);
    try e.emitLoadSignedOffset(LA_A0, LA_SP, 24, LA_T0, 8);
    try e.emitAddiD(LA_SP, LA_SP, 32);
}

/// Publishes the current frame on the JitContext frame stack
/// before a call; returns the site id for the matching pop, or
/// null when this function publishes nothing.
pub fn emitCallSitePushLoongArch64(e: *LoongArch64MachEncoder) !?u64 {
    if (e.gc_root_count == 0) return null;
    const id = gc_sp.nextStatepointId();
    try e.gc_statepoints.append(.{ .id = id, .code_offset = @intCast(e.code.items.len), .roots = &.{} });
    const stack_off: i64 = @intCast(@offsetOf(JitContext, "gc_frame_stack"));
    const depth_off: i64 = @intCast(@offsetOf(JitContext, "gc_frame_depth"));
    const stack_cap: i64 = @intCast((@offsetOf(JitContext, "gc_frame_depth") - @offsetOf(JitContext, "gc_frame_stack")) / @sizeOf(gc_sp.GcFrameSlot));
    try emitGcScratchSave(e);
    try e.emitLoadSignedOffset(LA_T0, LA_FP, e.ctx_stack_offset, LA_T1, 8); // ctx
    try e.emitLoadImm(LA_T1, depth_off);
    try e.emitAddD(LA_T1, LA_T0, LA_T1); // &depth
    try e.emitLoadSignedOffset(LA_RA, LA_T1, 0, LA_T0, 4); // depth value
    try e.emitLoadImm(LA_T0, stack_cap);
    const full_pos = e.code.items.len;
    try e.emitBranch16(0x1B, LA_RA, LA_T0, 0); // bgeu depth, cap, done (patched below)
    try e.emitSlliD(LA_RA, LA_RA, 4); // depth * 16
    // LA_T0 held stack_cap for the guard; reload the context.
    try e.emitLoadSignedOffset(LA_T0, LA_FP, e.ctx_stack_offset, LA_T1, 8); // ctx again
    try e.emitLoadImm(LA_T1, stack_off);
    try e.emitAddD(LA_T1, LA_T0, LA_T1);
    try e.emitAddD(LA_T1, LA_T1, LA_RA); // slot address
    try e.emitStoreSignedOffset(LA_FP, LA_T1, 8, LA_T0, 8); // frame pointer
    try e.emitLoadImm(LA_RA, @intCast(id));
    try e.emitStoreSignedOffset(LA_RA, LA_T1, 0, LA_T0, 8); // statepoint id
    try e.emitLoadImm(LA_T1, depth_off);
    try e.emitAddD(LA_T1, LA_T0, LA_T1); // &depth
    try e.emitLoadSignedOffset(LA_RA, LA_T1, 0, LA_T0, 4);
    try e.emitAddiD(LA_RA, LA_RA, 1);
    try e.emitStoreSignedOffset(LA_RA, LA_T1, 0, LA_T0, 4); // depth += 1
    try e.patchBranch16At(full_pos, @intCast(@as(i64, @intCast(e.code.items.len)) - @as(i64, @intCast(full_pos))));
    try emitGcScratchRestore(e);
    return id;
}

/// Removes the frame the push published for site `id`; the pop
/// only fires when the stack top is exactly this site's pair.
pub fn emitCallSitePopLoongArch64(e: *LoongArch64MachEncoder, id: u64) !void {
    const stack_off: i64 = @intCast(@offsetOf(JitContext, "gc_frame_stack"));
    const depth_off: i64 = @intCast(@offsetOf(JitContext, "gc_frame_depth"));
    try emitGcScratchSave(e);
    try e.emitLoadSignedOffset(LA_T0, LA_FP, e.ctx_stack_offset, LA_T1, 8); // ctx
    try e.emitLoadImm(LA_T1, depth_off);
    try e.emitAddD(LA_T1, LA_T0, LA_T1); // &depth (kept in LA_T1)
    try e.emitLoadSignedOffset(LA_RA, LA_T1, 0, LA_T0, 4); // depth value
    var done_patches: [3]usize = undefined;
    done_patches[0] = e.code.items.len;
    try e.emitBranch16(0x16, LA_RA, LA_ZERO, 0); // beq depth, zero, done
    try e.emitAddiD(LA_RA, LA_RA, -1); // top index
    try e.emitSlliD(LA_RA, LA_RA, 4);
    try e.emitLoadImm(LA_A0, stack_off);
    try e.emitAddD(LA_A0, LA_T0, LA_A0);
    try e.emitAddD(LA_A0, LA_A0, LA_RA); // slot address
    try e.emitLoadSignedOffset(LA_RA, LA_A0, 8, LA_T0, 8); // published frame pointer
    done_patches[1] = e.code.items.len;
    try e.emitBranch16(0x17, LA_RA, LA_FP, 0); // bne fp, ours, done
    try e.emitLoadSignedOffset(LA_RA, LA_A0, 0, LA_T0, 8); // published id
    try e.emitLoadImm(LA_A0, @intCast(id));
    done_patches[2] = e.code.items.len;
    try e.emitBranch16(0x17, LA_RA, LA_A0, 0); // bne id, ours, done
    try e.emitLoadSignedOffset(LA_RA, LA_T1, 0, LA_T0, 4);
    try e.emitAddiD(LA_RA, LA_RA, -1);
    try e.emitStoreSignedOffset(LA_RA, LA_T1, 0, LA_T0, 4); // depth -= 1
    const done_pos: i64 = @intCast(e.code.items.len);
    for (done_patches) |pos| {
        try e.patchBranch16At(pos, @intCast(done_pos - @as(i64, @intCast(pos))));
    }
    try emitGcScratchRestore(e);
}

/// The GC safepoint poll, riding on the epoch_check the selector
/// places at function entries and loop headers (mirrors
/// emitGcPollCheckRiscV). The fast path reads the heap's
/// stop-the-world pause word through the context; when it is
/// set, the caller-saved registers are saved and the runtime
/// helper parks this thread until the collection resumes.
pub fn emitGcPollLoongArch64(e: *LoongArch64MachEncoder) !void {
    const StoreT = @typeInfo(@FieldType(JitContext, "store")).pointer.child;
    const HeapT = @FieldType(StoreT, "gc_heap");
    const StwT = @FieldType(HeapT, "stw_sync");
    const pause_off: i64 = @intCast(@offsetOf(StoreT, "gc_heap") + @offsetOf(HeapT, "stw_sync") + @offsetOf(StwT, "pause_word"));
    try e.emitLoadSignedOffset(LA_T0, LA_FP, e.ctx_stack_offset, LA_T1, 8);
    try e.emitLoadSignedOffset(LA_T0, LA_T0, @intCast(@offsetOf(JitContext, "store")), LA_T1, 8);
    try e.emitLoadSignedOffset(LA_T0, LA_T0, pause_off, LA_T1, 4);
    const zero_pos = e.code.items.len;
    try e.emitBranch16(0x16, LA_T0, LA_ZERO, 0); // beq pause, zero, done (patched below)
    try emit_fp.emitSaveCallerRegs(e);
    try e.emitLoadSignedOffset(LA_A0, LA_FP, e.ctx_stack_offset, LA_T0, 8);
    try e.emitCallFn(@intFromPtr(&runtime_helpers.jit_gc_safepoint_poll));
    try emit_fp.emitRestoreCallerRegs(e, null);
    try e.patchBranch16At(zero_pos, @intCast(@as(i64, @intCast(e.code.items.len)) - @as(i64, @intCast(zero_pos))));
}

// ----------------------------------------------------------------
// Indirect-call PIC (mirrors emitPicLookupSlots +
// emitRiscV64PicResolveAndPrepareArgs in riscv64/emit_gc_eh.zig).
// Register roles: a0 = ctx, LA_T0 = zero-extended table index,
// LA_A2 = cache entry cursor, LA_A1 = compare temp, LA_A3 =
// expected type, LA_T1 = resolved target.
// ----------------------------------------------------------------

fn emitPicResolveLoongArch64(e: *LoongArch64MachEncoder, instr: MachInstr) !void {
    const expected_type_idx: u32 = @truncate(@as(u64, @bitCast(instr.imm)));
    const ic_index: u32 = instr.jump_target;
    const cache_ptr_off: i64 = @intCast(@offsetOf(JitContext, "inline_cache_ptr"));
    const cache_len_off: i64 = @intCast(@offsetOf(JitContext, "inline_cache_len"));
    const entry_size: i64 = @intCast(@sizeOf(jit.InlineCacheEntry));
    const slot_size: i64 = @intCast(@sizeOf(jit.InlineCacheTarget));

    try e.emitLoadSignedOffset(LA_A2, LA_A0, cache_ptr_off, LA_A1, 8);
    const p_null = e.code.items.len;
    try e.emitBranch16(0x16, LA_A2, LA_ZERO, 0); // beq cache, zero, slow
    try e.emitLoadSignedOffset(LA_A1, LA_A0, cache_len_off, LA_A2, 8);
    try e.emitLoadImm(LA_T1, @intCast(ic_index));
    const p_oob = e.code.items.len;
    try e.emitBranch16(0x1B, LA_T1, LA_A1, 0); // bgeu ic_index, len, slow
    const entry_off: i64 = @as(i64, @intCast(ic_index)) * entry_size;
    if (entry_off != 0) {
        try e.emitLoadImm(LA_T1, entry_off);
        try e.emitAddD(LA_A2, LA_A2, LA_T1);
    }
    try e.emitLoadImm(LA_A3, @as(i64, expected_type_idx));

    var hit_jumps: [4]usize = undefined;
    inline for (0..4) |slot_i| {
        const base: i64 = @as(i64, @intCast(slot_i)) * slot_size;
        try e.emit2RI12(0xAA, LA_A1, LA_A2, @intCast(base + 0)); // ld.wu callee_idx
        const p_idx_ne = e.code.items.len;
        try e.emitBranch16(0x17, LA_A1, LA_T0, 0); // bne idx, ours, next
        try e.emit2RI12(0xAA, LA_A1, LA_A2, @intCast(base + 16)); // ld.wu type_idx
        const p_type_ne = e.code.items.len;
        try e.emitBranch16(0x17, LA_A1, LA_A3, 0); // bne type, ours, next
        try e.emitLoadSignedOffset(LA_T1, LA_A2, base + 8, LA_A1, 8); // callee_ptr
        const p_ptr_zero = e.code.items.len;
        try e.emitBranch16(0x16, LA_T1, LA_ZERO, 0); // beq ptr, zero, next
        hit_jumps[slot_i] = e.code.items.len;
        try e.emitWord(0x14 << 26); // b hit_ready (patched below)
        const next_pos: i64 = @intCast(e.code.items.len);
        try e.patchBranch16At(p_idx_ne, @intCast(next_pos - @as(i64, @intCast(p_idx_ne))));
        try e.patchBranch16At(p_type_ne, @intCast(next_pos - @as(i64, @intCast(p_type_ne))));
        try e.patchBranch16At(p_ptr_zero, @intCast(next_pos - @as(i64, @intCast(p_ptr_zero))));
    }

    // Slow path: guards land here.
    const slow_pos: i64 = @intCast(e.code.items.len);
    try e.patchBranch16At(p_null, @intCast(slow_pos - @as(i64, @intCast(p_null))));
    try e.patchBranch16At(p_oob, @intCast(slow_pos - @as(i64, @intCast(p_oob))));
    if (instr.has_index) {
        try emit_fp.loadHelperArgRaw(e, LA_A1, instr.rm);
        const arg0_off: i64 = @intCast(@offsetOf(JitContext, "indirect_arg0"));
        try e.emitStoreSignedOffset(LA_A1, LA_A0, arg0_off, LA_T1, 8);
    }
    const type_and_ic: u64 = (@as(u64, expected_type_idx) << 32) | @as(u64, ic_index);
    try e.emitLoadImm(LA_A1, @bitCast(type_and_ic));
    try e.emitAddiD(LA_A2, LA_T0, 0); // idx (already zero-extended)
    try e.emitAddiD(LA_A3, LA_ZERO, 0);
    try e.emitCallFn(@intFromPtr(&jit.jitCallIndirectSlowPathHelper));
    try e.emitAddiD(LA_T1, LA_A0, 0); // target = helper result
    try e.emitLoadSignedOffset(LA_A0, LA_FP, instr.mem_offset, LA_T0, 8); // ctx again
    if (instr.has_index) {
        const arg0_off: i64 = @intCast(@offsetOf(JitContext, "indirect_arg0"));
        try e.emitLoadSignedOffset(LA_A1, LA_A0, arg0_off, LA_T0, 8);
    }
    const p_slow_done = e.code.items.len;
    try e.emitWord(0x14 << 26); // b args_ready (patched below)

    const hit_pos: i64 = @intCast(e.code.items.len);
    for (hit_jumps) |hj| try e.patchBAt(hj, @intCast(hit_pos - @as(i64, @intCast(hj))));
    if (instr.has_index) {
        try emit_fp.loadHelperArgRaw(e, LA_A1, instr.rm);
    }
    const ready_pos: i64 = @intCast(e.code.items.len);
    try e.patchBAt(p_slow_done, @intCast(ready_pos - @as(i64, @intCast(p_slow_done))));
    if (instr.has_index and instr.scale > 0) {
        var si: usize = 1;
        while (si <= instr.scale) : (si += 1) {
            const off: i64 = @intCast(@offsetOf(JitContext, "extra_call_args") + si * 8);
            try e.emitLoadSignedOffset(@intCast(LA_A1 + si), LA_A0, off, LA_T0, 8);
        }
    }
}

// ----------------------------------------------------------------
// Call and helper kinds.
// ----------------------------------------------------------------

pub fn encodeLoongArch64Calls(e: *LoongArch64MachEncoder, instr: MachInstr) !bool {
    const rd = instr.rd;
    const rn = instr.rn;
    const rm = instr.rm;
    switch (instr.kind) {
        .store_extra_arg => {
            try e.emitLoadSignedOffset(LA_T1, LA_FP, instr.mem_offset, LA_T0, 8);
            const off: i64 = @intCast(@offsetOf(JitContext, "extra_call_args") + @as(usize, @intCast(instr.imm)) * 8);
            if (emit_fp.isFpReg(rn)) {
                try emit_fp.emitMovFrToGr(e, LA_T0, emit_fp.fp5(rn), true);
                try e.emitStoreSignedOffset(LA_T0, LA_T1, off, LA_T2, 8);
            } else {
                try e.emitStoreSignedOffset(rn, LA_T1, off, LA_T0, 8);
            }
        },
        .call_direct => {
            const param_count = instr.imm;
            const gc_site = try emitCallSitePushLoongArch64(e);
            try emit_fp.emitSaveCallerRegs(e);
            if (param_count >= 1) try emit_fp.loadSavedRegOrDirect(e, LA_A1, rn);
            if (param_count >= 2) try emit_fp.loadSavedRegOrDirect(e, LA_A2, rm);
            try e.emitLoadSignedOffset(LA_A0, LA_FP, instr.mem_offset, LA_T0, 8);
            if (param_count > 2) {
                const max_p = @min(@as(usize, @intCast(param_count)), 6);
                var pi: usize = 2;
                while (pi < max_p) : (pi += 1) {
                    const off: i64 = @intCast(@offsetOf(JitContext, "extra_call_args") + pi * 8);
                    try e.emitLoadSignedOffset(@intCast(LA_A1 + pi), LA_A0, off, LA_T0, 8);
                }
            }
            try e.call_patches.append(.{ .patch_pos = e.code.items.len, .target_func_idx = instr.jump_target });
            try e.emitWord(0x15 << 26); // bl placeholder (linker resolves)
            if (gc_site) |site_id| try emitCallSitePopLoongArch64(e, site_id);
            try emit_fp.emitRestoreCallerRegs(e, if (instr.has_index) rd else null);
            if (instr.op_size != 0) try emitExceptionCheck(e, instr);
        },
        .call_indirect_ic => {
            const gc_site = try emitCallSitePushLoongArch64(e);
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(LA_A0, LA_FP, instr.mem_offset, LA_T0, 8);
            try emit_fp.loadSavedRegOrDirect(e, LA_T0, rn); // table index
            try e.emitSlliD(LA_T0, LA_T0, 32);
            try e.emitSrliD(LA_T0, LA_T0, 32); // zero-extend
            try emitPicResolveLoongArch64(e, instr);
            try e.emitJirl(LA_RA, LA_T1, 0);
            if (gc_site) |site_id| try emitCallSitePopLoongArch64(e, site_id);
            try emit_fp.emitRestoreCallerRegs(e, if ((instr.op_size & 1) == 1) rd else null);
            if ((instr.op_size & 0x80) != 0) try emitExceptionCheck(e, instr);
        },
        .global_get_helper => {
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(LA_A0, LA_FP, instr.mem_offset, LA_T0, 8);
            try e.emitLoadImm(LA_A1, instr.imm);
            try e.emitCallFn(@intFromPtr(&jit.jit_global_get));
            try emit_fp.emitRestoreCallerRegs(e, rd);
        },
        .tls_base_helper => {
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(LA_A0, LA_FP, instr.mem_offset, LA_T0, 8);
            try e.emitCallFn(@intFromPtr(&jit.jit_tls_base));
            try emit_fp.emitRestoreCallerRegs(e, rd);
        },
        .global_set_helper => {
            try emit_fp.emitSaveCallerRegs(e);
            try e.emitLoadSignedOffset(LA_A0, LA_FP, instr.mem_offset, LA_T0, 8);
            try e.emitLoadImm(LA_A1, instr.imm);
            try emit_fp.loadHelperArgRaw(e, LA_A2, rn);
            try e.emitCallFn(@intFromPtr(&jit.jit_global_set));
            try emit_fp.emitRestoreCallerRegs(e, null);
        },
        else => return false,
    }
    return true;
}
