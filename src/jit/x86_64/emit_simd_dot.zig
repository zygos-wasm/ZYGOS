const jit = @import("../../jit_impl.zig");
const cpu = @import("../../vm/cpu.zig");
const MachInstr = jit.MachInstr;
const X64Reg = jit.X64Reg;
const X64Encoder = @import("encoder.zig").X64Encoder;
const emit_simd = @import("emit_simd.zig");

/// Native lowering of the two relaxed dot products, split out of
/// emit_simd.zig, which sits at the section 8 file-size ceiling
/// (the same split as emit_simd_shuffle.zig). Both forms are
/// composed from the widening multiply-add because no single
/// instruction computes them with both operands signed: the
/// pairwise form sums signed products into wrapping i16 lanes,
/// the four-lane form sums them in i32 and adds the accumulator
/// the selector resolved into op_size. Operands load from their
/// pool slots into xmm1/xmm2, the accumulator into xmm0, and the
/// result lands in a fresh pool slot whose address is returned
/// in rax, the idiom of the sibling vector helpers.
pub fn encodeRelaxedDotHelpers(self: *X64Encoder, instr: MachInstr) !bool {
    switch (instr.kind) {
        .simd_i32x4_dot_i8x16_s_helper => try emitRelaxedDotI16x8Helper(self, instr),
        .simd_i32x4_dot_i8x16_u_helper => try emitRelaxedDotI32x4AddHelper(self, instr),
        else => return false,
    }
    return true;
}

fn emitRelaxedDotI16x8Helper(self: *X64Encoder, instr: MachInstr) !void {
    // i16x8.relaxed_dot_i8x16_i7x16_s: pairwise products of two
    // signed byte vectors, summed into wrapping i16 lanes. Both
    // widenings are signed; each product fits an i16 exactly and
    // the pairwise sum wraps by the operation's definition.
    const use_avx = cpu.hasFeature(.avx);
    if (use_avx) {
        try emit_simd.emitVex128Mem(self, 0x6F, 1, instr.rn);
        try emit_simd.emitVex128Mem(self, 0x6F, 2, instr.rm);
    } else {
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 1, instr.rn, 0, false);
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 2, instr.rm, 0, false);
    }
    if (cpu.hasFeature(.sse4_1)) {
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x20, 0xD9 }); // pmovsxbw xmm3, xmm1
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x73, 0xD9, 0x08 }); // psrldq xmm1, 8
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x20, 0xE1 }); // pmovsxbw xmm4, xmm1
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x20, 0xEA }); // pmovsxbw xmm5, xmm2
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x73, 0xDA, 0x08 }); // psrldq xmm2, 8
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x20, 0xF2 }); // pmovsxbw xmm6, xmm2
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xD5, 0xDD }); // pmullw xmm3, xmm5
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xD5, 0xE6 }); // pmullw xmm4, xmm6
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x01, 0xDC }); // phaddw xmm3, xmm4
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6F, 0xC3 }); // movdqa xmm0, xmm3
    } else {
        // SSE2: widen both operands with the sign-mask interleave
        // and take exact i32 pairwise sums with pmaddwd, then
        // pack. packssdw saturates, and the only lane value it
        // can saturate here is 32768 (a pair of -128 * -128
        // products), which must wrap to -32768; those lanes are
        // matched in i32 before the pack and blended back in.
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6F, 0xD9 }); // movdqa xmm3, xmm1
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xEF, 0xE4 }); // pxor xmm4, xmm4
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x64, 0xE1 }); // pcmpgtb xmm4, xmm1 (a sign mask)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x60, 0xDC }); // punpcklbw xmm3, xmm4 (a lo)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x68, 0xCC }); // punpckhbw xmm1, xmm4 (a hi)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6F, 0xF2 }); // movdqa xmm6, xmm2
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xEF, 0xED }); // pxor xmm5, xmm5
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x64, 0xEA }); // pcmpgtb xmm5, xmm2 (b sign mask)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x60, 0xF5 }); // punpcklbw xmm6, xmm5 (b lo)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x68, 0xD5 }); // punpckhbw xmm2, xmm5 (b hi)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xF5, 0xDE }); // pmaddwd xmm3, xmm6 (pair sums 0..3)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xF5, 0xCA }); // pmaddwd xmm1, xmm2 (pair sums 4..7)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6F, 0xE3 }); // movdqa xmm4, xmm3
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6F, 0xE9 }); // movdqa xmm5, xmm1
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x76, 0xF6 }); // pcmpeqd xmm6, xmm6 (all ones)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x72, 0xD6, 0x10 }); // psrld xmm6, 16
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x71, 0xD6, 0x0F }); // psrlw xmm6, 15 (i32 lanes of 1)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x72, 0xF6, 0x0F }); // pslld xmm6, 15 (32768)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x76, 0xE6 }); // pcmpeqd xmm4, xmm6
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x76, 0xEE }); // pcmpeqd xmm5, xmm6
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6B, 0xD9 }); // packssdw xmm3, xmm1
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6B, 0xE5 }); // packssdw xmm4, xmm5 (wrap-lane mask)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6F, 0xF4 }); // movdqa xmm6, xmm4
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xDF, 0xF3 }); // pandn xmm6, xmm3
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x71, 0xF4, 0x0F }); // psllw xmm4, 15 (0x8000 in masked lanes)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xEB, 0xF4 }); // por xmm6, xmm4
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6F, 0xC6 }); // movdqa xmm0, xmm6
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
}

fn emitRelaxedDotI32x4AddHelper(self: *X64Encoder, instr: MachInstr) !void {
    // i32x4.relaxed_dot_i8x16_i7x16_add_s: groups of four
    // signed-by-signed products summed in i32, plus the
    // accumulator the selector resolved into op_size. No single
    // instruction computes this form with both operands signed,
    // so it is composed from the widening multiply-add; the
    // pairwise i32 sums are exact (each group totals at most
    // 4 * 16384) and the final add wraps in i32.
    const use_avx = cpu.hasFeature(.avx);
    if (use_avx) {
        try emit_simd.emitVex128Mem(self, 0x6F, 1, instr.rn);
        try emit_simd.emitVex128Mem(self, 0x6F, 2, instr.rm);
        if (instr.has_index) {
            try emit_simd.emitVex128Mem(self, 0x6F, 0, instr.op_size);
        } else {
            try self.emitSlice(&[_]u8{ 0xC5, 0xF9, 0xEF, 0xC0 }); // vpxor xmm0, xmm0, xmm0
        }
    } else {
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 1, instr.rn, 0, false);
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 2, instr.rm, 0, false);
        if (instr.has_index) {
            try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 0, instr.op_size, 0, false);
        } else {
            try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xEF, 0xC0 }); // pxor xmm0, xmm0
        }
    }
    if (cpu.hasFeature(.sse4_1)) {
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x20, 0xD9 }); // pmovsxbw xmm3, xmm1
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x73, 0xD9, 0x08 }); // psrldq xmm1, 8
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x20, 0xE1 }); // pmovsxbw xmm4, xmm1
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x20, 0xEA }); // pmovsxbw xmm5, xmm2
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x73, 0xDA, 0x08 }); // psrldq xmm2, 8
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x20, 0xF2 }); // pmovsxbw xmm6, xmm2
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xF5, 0xDD }); // pmaddwd xmm3, xmm5 (pair sums 0..3)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xF5, 0xE6 }); // pmaddwd xmm4, xmm6 (pair sums 4..7)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x02, 0xDB }); // phaddd xmm3, xmm3 (group sums 0,1)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x02, 0xE4 }); // phaddd xmm4, xmm4 (group sums 2,3)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6C, 0xDC }); // punpcklqdq xmm3, xmm4
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xFE, 0xC3 }); // paddd xmm0, xmm3
    } else {
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6F, 0xD9 }); // movdqa xmm3, xmm1
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xEF, 0xE4 }); // pxor xmm4, xmm4
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x64, 0xE1 }); // pcmpgtb xmm4, xmm1 (a sign mask)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x60, 0xDC }); // punpcklbw xmm3, xmm4 (a lo)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x68, 0xCC }); // punpckhbw xmm1, xmm4 (a hi)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6F, 0xF2 }); // movdqa xmm6, xmm2
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xEF, 0xED }); // pxor xmm5, xmm5
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x64, 0xEA }); // pcmpgtb xmm5, xmm2 (b sign mask)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x60, 0xF5 }); // punpcklbw xmm6, xmm5 (b lo)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x68, 0xD5 }); // punpckhbw xmm2, xmm5 (b hi)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xF5, 0xDE }); // pmaddwd xmm3, xmm6 (pair sums 0..3)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xF5, 0xCA }); // pmaddwd xmm1, xmm2 (pair sums 4..7)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x70, 0xE3, 0x88 }); // pshufd xmm4, xmm3, [0, 2, 0, 2]
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x70, 0xDB, 0xDD }); // pshufd xmm3, xmm3, [1, 3, 1, 3]
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xFE, 0xDC }); // paddd xmm3, xmm4 (group sums 0,1)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x70, 0xE1, 0x88 }); // pshufd xmm4, xmm1, [0, 2, 0, 2]
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x70, 0xC9, 0xDD }); // pshufd xmm1, xmm1, [1, 3, 1, 3]
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xFE, 0xCC }); // paddd xmm1, xmm4 (group sums 2,3)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6C, 0xD9 }); // punpcklqdq xmm3, xmm1
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xFE, 0xC3 }); // paddd xmm0, xmm3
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
}
