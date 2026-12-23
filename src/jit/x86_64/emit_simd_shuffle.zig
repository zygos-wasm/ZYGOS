const std = @import("std");
const jit = @import("../../jit_impl.zig");
const cpu = @import("../../vm/cpu.zig");
const simd_opt = @import("../simd_opt.zig");
const MachInstr = jit.MachInstr;
const X64Reg = jit.X64Reg;
const X64Encoder = @import("encoder.zig").X64Encoder;
const emit_simd = @import("emit_simd.zig");

/// Native lowering of i8x16.shuffle (two PSHUFB passes ORed
/// together), split out of emit_simd.zig, which sits at the section
/// 8 file-size ceiling. The lane mask is a CFG constant: pass A
/// shuffles the first operand with the mask built by
/// simd_opt.buildPshufbMask (lanes of the second operand become
/// 0x80, which PSHUFB turns into zero bytes); pass B shuffles the
/// second operand with the mask derived from the lanes shifted
/// down by 16 (lanes of the first operand become 0xFF before the
/// same builder runs, so they also zero out). The OR of the two
/// passes is the shuffled vector. Follows the operand and pool
/// idiom of the sibling vector helpers in emit_simd.zig: operands
/// load into xmm0/xmm1, mask vectors are materialized into fresh
/// pool slots and loaded into xmm2/xmm3, the result lands in a
/// fresh pool slot whose address is returned in rax. Without AVX
/// the legacy SSE encodings are used, which requires SSSE3; a host
/// with neither refuses the instruction, which the caller turns
/// into the existing whole-function fallback.
pub fn encodeShuffleHelper(self: *X64Encoder, instr: MachInstr) !bool {
    if (instr.kind != .simd_i8x16_shuffle_helper) return false;
    const use_avx = cpu.hasFeature(.avx);
    if (!use_avx and !cpu.hasFeature(.ssse3)) return error.UnsupportedInstruction;

    const lanes: [16]u8 = @bitCast(self.cfg.?.simd_consts.items[@intCast(instr.imm)]);
    const mask_a = simd_opt.buildPshufbMask(lanes);
    var shifted: [16]u8 = undefined;
    for (&shifted, lanes) |*dst, lane| {
        dst.* = if (lane >= 16) lane - 16 else 0xFF;
    }
    const mask_b = simd_opt.buildPshufbMask(shifted);

    if (use_avx) {
        try emit_simd.emitVex128Mem(self, 0x6F, 0, instr.rn);
        try emit_simd.emitVex128Mem(self, 0x6F, 1, instr.rm);
    } else {
        // The legacy loads go through rax: emitMemOp emits any
        // REX byte ahead of the F3 prefix, which corrupts the
        // encoding when the operand register needs REX.B (r8 and
        // up); with rax as the base no REX is needed and the
        // prefix leads, as the encoding requires.
        try self.emitMovRegReg(@backingInt(X64Reg.rax), instr.rn, 64);
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 0, @backingInt(X64Reg.rax), 0, false);
        try self.emitMovRegReg(@backingInt(X64Reg.rax), instr.rm, 64);
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 1, @backingInt(X64Reg.rax), 0, false);
    }

    try emitMaskSlot(self, mask_a);
    if (use_avx) {
        try emit_simd.emitVex128Mem(self, 0x6F, 2, @backingInt(X64Reg.rax));
    } else {
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 2, @backingInt(X64Reg.rax), 0, false);
    }
    try emitMaskSlot(self, mask_b);
    if (use_avx) {
        try emit_simd.emitVex128Mem(self, 0x6F, 3, @backingInt(X64Reg.rax));
    } else {
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 3, @backingInt(X64Reg.rax), 0, false);
    }

    if (use_avx) {
        try self.emitSlice(&[_]u8{ 0xC4, 0xE2, 0x79, 0x00, 0xC2 }); // vpshufb xmm0, xmm0, xmm2
        try self.emitSlice(&[_]u8{ 0xC4, 0xE2, 0x71, 0x00, 0xCB }); // vpshufb xmm1, xmm1, xmm3
        try self.emitSlice(&[_]u8{ 0xC5, 0xF9, 0xEB, 0xC1 }); // vpor xmm0, xmm0, xmm1
    } else {
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x00, 0xC2 }); // pshufb xmm0, xmm2
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x00, 0xCB }); // pshufb xmm1, xmm3
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xEB, 0xC1 }); // por xmm0, xmm1
    }

    try emit_simd.emitAllocSimdPoolSlot(self);
    if (use_avx) {
        try emit_simd.emitVex128Mem(self, 0x7F, 0, @backingInt(X64Reg.rax));
    } else {
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x7F }, 0, @backingInt(X64Reg.rax), 0, false);
    }
    if (instr.rd != @backingInt(X64Reg.rax)) {
        try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
    }
    return true;
}

/// Claims a fresh pool slot and writes the 16 mask bytes into it,
/// in the movimm-plus-store idiom of the v128.const helper; the
/// slot address is left in rax.
fn emitMaskSlot(self: *X64Encoder, mask: [16]u8) !void {
    try emit_simd.emitAllocSimdPoolSlot(self);
    const val: u128 = @bitCast(mask);
    const low: u64 = @truncate(val);
    const high: u64 = @truncate(val >> 64);
    try self.emitMovImm(@backingInt(X64Reg.r10), @bitCast(low), 64);
    try self.emitMovImm(@backingInt(X64Reg.r11), @bitCast(high), 64);
    try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rax), 0, true);
    try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r11), @backingInt(X64Reg.rax), 8, true);
}
