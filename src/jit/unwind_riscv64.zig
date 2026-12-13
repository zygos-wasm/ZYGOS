const std = @import("std");
const jit = @import("../jit_impl.zig");

const RiscV64Encoder = jit.RiscV64Encoder;
const triggerStackOverflow = jit.triggerStackOverflow;

const riscv64_callee_regs = [_]u5{ 9, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27 };
const riscv64_callee_fregs = [_]u5{ 8, 9, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27 };

/// Emits JIT function prologue for RISC-V 64-bit matching the ARM64 frame layout:
/// s0 = sp after pushing [old_s0, ra], negative offsets -(idx+1)*8(s0) hold locals,
/// -(num_locals+1)*8(s0) holds *JitContext, -(num_locals+2+slot)*8(s0) hold spill slots,
/// and 0(sp)..184(sp) preserve s1..s11 and fs0..fs11.
pub fn emitPrologueRiscV64(encoder: *RiscV64Encoder, num_locals: u32) !void {
    return emitPrologueRiscV64WithSpills(encoder, num_locals, 0);
}

pub fn emitPrologueRiscV64WithSpills(encoder: *RiscV64Encoder, num_locals: u32, num_spills: u32) !void {
    const stack_limit_offset: i64 = @intCast(@offsetOf(jit.JitContext, "stack_limit"));
    try encoder.emitLoadSignedOffset(5, 10, stack_limit_offset, 6, 3); // ld t0, stack_limit(a0)

    const bgeu_pos = encoder.code.items.len;
    try encoder.emitB(0x63, 7, 2, 5, 0); // bgeu sp, t0, skip (patched below)
    const trap_addr: i64 = @bitCast(@as(u64, @intFromPtr(&triggerStackOverflow)));
    try encoder.emitLoadImm(6, trap_addr);
    try encoder.emitJalr(0, 6, 0);

    const skip_off = encoder.code.items.len - bgeu_pos;
    const bgeu_word = encodeRiscVBWord(0x63, 7, 2, 5, @intCast(skip_off));
    std.mem.writeInt(u32, encoder.code.items[bgeu_pos..][0..4], bgeu_word, .little);

    // Push caller frame pointer and return address; set s0 = sp so negative slots never collide with ra
    try encoder.emitAddi(2, 2, @bitCast(@as(i12, -16)));
    try encoder.emitStoreSignedOffset(8, 2, 0, 5, 3); // sd s0, 0(sp)
    try encoder.emitStoreSignedOffset(1, 2, 8, 5, 3); // sd ra, 8(sp)
    try encoder.emitAddi(8, 2, 0); // mv s0, sp

    const locals_bytes = std.mem.alignForward(u32, (num_locals + 1 + num_spills) * 8, 16);
    const callee_save_bytes: u32 = 192; // 11 GPRs (88B->96B) + 12 FPRs (96B) = 192B (16B-aligned)
    const frame_bytes: u32 = locals_bytes + callee_save_bytes;
    if (frame_bytes <= 2048) {
        const neg: i12 = @intCast(-@as(i32, @intCast(frame_bytes)));
        try encoder.emitAddi(2, 2, @bitCast(neg));
    } else {
        try encoder.emitLoadImm(5, @intCast(frame_bytes));
        try encoder.emitSub(2, 2, 5);
    }

    for (riscv64_callee_regs, 0..) |reg, idx| {
        try encoder.emitStoreSignedOffset(reg, 2, @intCast(idx * 8), 5, 3);
    }
    for (riscv64_callee_fregs, 0..) |freg, idx| {
        try encoder.emitFsd(freg, 2, @intCast(96 + idx * 8), 5);
    }

    const ctx_slot: i64 = -@as(i64, @intCast((num_locals + 1) * 8));
    // GC Phase 3.3: the GC emission sequences read the context
    // pointer through this offset; the prologue is its single source.
    encoder.ctx_stack_offset = @intCast(ctx_slot);
    try encoder.emitStoreSignedOffset(10, 8, ctx_slot, 5, 3);
}

/// Saves LP64D incoming arguments (a1..a7 and stack args) and zeros non-parameter locals.
pub fn emitRiscV64ParamSave(encoder: *RiscV64Encoder, num_locals: u32, num_params: u32) !void {
    const bound = @min(num_locals, num_params);
    var idx: u32 = 0;
    while (idx < bound) : (idx += 1) {
        const local_offset: i64 = -@as(i64, @intCast((idx + 1) * 8));
        if (idx < 7) {
            const arg_reg: u5 = @intCast(11 + idx);
            try encoder.emitStoreSignedOffset(arg_reg, 8, local_offset, 5, 3);
        } else {
            const caller_off: i64 = 16 + @as(i64, @intCast((idx - 7) * 8));
            try encoder.emitLoadSignedOffset(5, 8, caller_off, 6, 3);
            try encoder.emitStoreSignedOffset(5, 8, local_offset, 6, 3);
        }
    }
    while (idx < num_locals) : (idx += 1) {
        const local_offset: i64 = -@as(i64, @intCast((idx + 1) * 8));
        try encoder.emitStoreSignedOffset(0, 8, local_offset, 5, 3);
    }
}

/// Restores callee-saved registers and tears down the RISC-V 64 frame without returning.
pub fn emitFramePopOnlyRiscV64(encoder: *RiscV64Encoder) !void {
    for (riscv64_callee_regs, 0..) |reg, idx| {
        try encoder.emitLoadSignedOffset(reg, 2, @intCast(idx * 8), 5, 3);
    }
    for (riscv64_callee_fregs, 0..) |freg, idx| {
        try encoder.emitFld(freg, 2, @intCast(96 + idx * 8), 5);
    }
    try encoder.emitAddi(2, 8, 0); // mv sp, s0
    try encoder.emitLoadSignedOffset(1, 2, 8, 5, 3); // ld ra, 8(sp)
    try encoder.emitLoadSignedOffset(8, 2, 0, 5, 3); // ld s0, 0(sp)
    try encoder.emitAddi(2, 2, 16);
}

/// Generates JIT function epilogue for RISC-V 64-bit.
pub fn emitEpilogueRiscV64(encoder: *RiscV64Encoder) !void {
    try emitFramePopOnlyRiscV64(encoder);
    try encoder.emitRet();
    if (encoder.enable_rvc and (encoder.code.items.len & 2) != 0) {
        try encoder.emitHalf(0x0001); // keep function end 4-byte aligned
    }
}

fn encodeRiscVBWord(opcode: u7, funct3: u3, rs1: u5, rs2: u5, imm_bytes: i32) u32 {
    const uimm: u32 = @bitCast(imm_bytes);
    const imm12 = (uimm >> 12) & 1;
    const imm10_5 = (uimm >> 5) & 0x3F;
    const imm4_1 = (uimm >> 1) & 0xF;
    const imm11 = (uimm >> 11) & 1;
    return @as(u32, opcode) |
        (imm11 << 7) |
        (imm4_1 << 8) |
        (@as(u32, funct3) << 12) |
        (@as(u32, rs1) << 15) |
        (@as(u32, rs2) << 20) |
        (imm10_5 << 25) |
        (imm12 << 31);
}
