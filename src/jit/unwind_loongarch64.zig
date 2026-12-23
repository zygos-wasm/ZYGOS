const std = @import("std");
const jit = @import("../jit_impl.zig");
const enc_mod = @import("loongarch64/encoder.zig");

const LoongArch64MachEncoder = enc_mod.LoongArch64MachEncoder;
const LA_ZERO = enc_mod.LA_ZERO;
const LA_RA = enc_mod.LA_RA;
const LA_SP = enc_mod.LA_SP;
const LA_A0 = enc_mod.LA_A0;
const LA_A1 = enc_mod.LA_A1;
const LA_FP = enc_mod.LA_FP;
const LA_SCRATCH = enc_mod.LA_SCRATCH;

/// Frame setup for LoongArch Mach-compiled functions, on the
/// shared JIT frame convention: fp is r22, locals live at
/// -(idx+1)*8(fp), the *JitContext slot sits at
/// -(num_locals+1)*8(fp), spill slots follow, and the
/// callee-saved area is at the bottom of the frame, addressed
/// from sp. Callee-saved registers here are s0-s8 (r23-r31) and
/// fs0-fs7 (f24-f31): 17 registers, 136 bytes, rounded up to a
/// 16-byte-aligned 144-byte area (the riscv64 area is 192 bytes
/// for its 23 registers).
const callee_save_bytes: i32 = 144;
const callee_gpr_count: u32 = 9;
const callee_fpr_count: u32 = 8;
const LA_S0: u8 = 23;
const LA_FS0: u8 = 24;
/// Value temporary for the parameter save. At that point no
/// virtual register is live yet (parameters are being written to
/// their memory slots), so any caller-saved register is safe; the
/// offset scratch stays LA_SCRATCH, which never aliases it.
const LA_PARAM_TMP: u8 = 20;

pub fn emitPrologueLoongArch64(encoder: *LoongArch64MachEncoder, num_locals: u32) !void {
    try emitPrologueLoongArch64WithSpills(encoder, num_locals, 0);
}

pub fn emitPrologueLoongArch64WithSpills(encoder: *LoongArch64MachEncoder, num_locals: u32, num_spill_slots: u32) !void {
    // Stack-limit check before the frame exists, on the context
    // pointer in a0, mirroring the other backends: a stack
    // pointer below the recorded limit transfers control to the
    // stack-overflow handler, which never returns.
    const stack_limit_off: i64 = @intCast(@offsetOf(jit.JitContext, "stack_limit"));
    try encoder.emitLoadSignedOffset(LA_SCRATCH, LA_A0, stack_limit_off, LA_SCRATCH, 8);
    const branch_pos = encoder.code.items.len;
    try encoder.emitBgeu(LA_SP, LA_SCRATCH, 0);
    try encoder.emitLoadImm(LA_SCRATCH, @intCast(@intFromPtr(&jit.triggerStackOverflow)));
    try encoder.emitJirl(LA_ZERO, LA_SCRATCH, 0);
    const after_trap: i64 = @intCast(encoder.code.items.len);
    try encoder.patchBranch16At(branch_pos, @intCast(after_trap - @as(i64, @intCast(branch_pos))));

    // Push the return address and the caller's frame pointer,
    // then set fp to the frame base.
    try encoder.emitAddiD(LA_SP, LA_SP, -16);
    try encoder.emitStD(LA_RA, LA_SP, 8);
    try encoder.emitStD(LA_FP, LA_SP, 0);
    try encoder.emitAddiD(LA_FP, LA_SP, 0);

    const frame_slots: u64 = @as(u64, num_locals) + 1 + @as(u64, num_spill_slots);
    const locals_bytes: i32 = @intCast(((frame_slots + 1) & ~@as(u64, 1)) * 8);
    const total_frame: i32 = locals_bytes + callee_save_bytes;
    if (total_frame <= 2047) {
        try encoder.emitAddiD(LA_SP, LA_SP, -total_frame);
    } else {
        try encoder.emitLoadImm(LA_SCRATCH, total_frame);
        try encoder.emitSubD(LA_SP, LA_SP, LA_SCRATCH);
    }

    // Save the callee-saved registers at the bottom of the frame.
    for (0..callee_gpr_count) |i| {
        const off: i32 = @intCast(i * 8);
        try encoder.emitStoreSignedOffset(LA_S0 + @as(u8, @intCast(i)), LA_SP, off, LA_SCRATCH, 8);
    }
    for (0..callee_fpr_count) |i| {
        const off: i32 = @intCast((callee_gpr_count + i) * 8);
        try encoder.emitFStoreSignedOffset(LA_FS0 + @as(u8, @intCast(i)), LA_SP, off, LA_SCRATCH);
    }

    // Record and fill the *JitContext slot.
    encoder.ctx_stack_offset = -@as(i32, @intCast((num_locals + 1) * 8));
    try encoder.emitStoreSignedOffset(LA_A0, LA_FP, encoder.ctx_stack_offset, LA_SCRATCH, 8);
}

/// Writes the incoming parameters into their local slots, on the
/// shared convention: the context pointer occupies a0 and the
/// wasm parameters follow in a1-a7, with the rest on the caller's
/// stack at 16+(idx-7)*8(fp). Non-parameter locals are zeroed.
pub fn emitLoongArch64ParamSave(encoder: *LoongArch64MachEncoder, num_locals: u32, num_params: u32) !void {
    var idx: u32 = 0;
    while (idx < num_locals) : (idx += 1) {
        const slot_off: i32 = -@as(i32, @intCast((idx + 1) * 8));
        if (idx < num_params) {
            if (idx < 7) {
                try encoder.emitStoreSignedOffset(LA_A1 + @as(u8, @intCast(idx)), LA_FP, slot_off, LA_SCRATCH, 8);
            } else {
                const stack_off: i64 = 16 + @as(i64, @intCast((idx - 7) * 8));
                try encoder.emitLoadSignedOffset(LA_PARAM_TMP, LA_FP, stack_off, LA_SCRATCH, 8);
                try encoder.emitStoreSignedOffset(LA_PARAM_TMP, LA_FP, slot_off, LA_SCRATCH, 8);
            }
        } else {
            try encoder.emitStoreSignedOffset(LA_ZERO, LA_FP, slot_off, LA_SCRATCH, 8);
        }
    }
}

pub fn emitEpilogueLoongArch64(encoder: *LoongArch64MachEncoder) !void {
    // Restore the callee-saved registers from the bottom of the
    // frame (sp still points there; the body never moves it).
    for (0..callee_fpr_count) |i| {
        const off: i32 = @intCast((callee_gpr_count + i) * 8);
        try encoder.emitFLoadSignedOffset(LA_FS0 + @as(u8, @intCast(i)), LA_SP, off, LA_SCRATCH);
    }
    for (0..callee_gpr_count) |i| {
        const off: i32 = @intCast(i * 8);
        try encoder.emitLoadSignedOffset(LA_S0 + @as(u8, @intCast(i)), LA_SP, off, LA_SCRATCH, 8);
    }

    // Tear the frame down and return to the caller.
    try encoder.emitAddiD(LA_SP, LA_FP, 0);
    try encoder.emitLdD(LA_RA, LA_SP, 8);
    try encoder.emitLdD(LA_FP, LA_SP, 0);
    try encoder.emitAddiD(LA_SP, LA_SP, 16);
    try encoder.emitRet();
}
