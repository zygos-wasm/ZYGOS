//! LoongArch64 Mach encoder: the SIMD kinds, executed natively
//! with LSX. The v128 representation is the shared one of the
//! non-x86 backends: a value is a general-purpose register (or
//! an FP-bank register holding the same bits) with a pointer
//! into the context's rotating simd_pool, and every operation
//! consumes pointers and produces the pointer of a fresh pool
//! slot -- the exact contract of the runtime helpers in
//! runtime_helpers.zig, which the riscv64 encoder calls and
//! this one replaces with native sequences, the way the riscv64
//! RVV path intercepts the same kinds when the vector unit is
//! present.
//!
//! Register discipline: the operand pointers are staged out of
//! the FP bank when they live there, the vectors travel through
//! vr30 / vr31 (the encoder's FP scratch pair, never allocated),
//! and the address arithmetic uses LA_T0 / LA_T1 / LA_T2, the
//! backend's sequence-local scratches. No sequence here makes a
//! call, so nothing needs the caller-save area; a value held in
//! vr30 / vr31 never survives past the sequence that produced
//! it. The result pointer is delivered to the destination
//! register in whichever bank the allocator chose.

const jit = @import("../../jit_impl.zig");
const enc_mod = @import("encoder.zig");
const emit_fp = @import("emit_fp.zig");

const MachInstr = jit.MachInstr;
const LoongArch64MachEncoder = enc_mod.LoongArch64MachEncoder;
const JitContext = jit.JitContext;

const LA_ZERO = enc_mod.LA_ZERO;
const LA_SP = enc_mod.LA_SP;
const LA_FP = enc_mod.LA_FP;
const LA_T0 = enc_mod.LA_SCRATCH;
const LA_T1 = enc_mod.LA_SCRATCH2;
const LA_T2: u8 = 1; // ra: sequence-local third scratch, as in emit_calls
const LA_VT0 = enc_mod.LA_FT0; // vr30
const LA_VT1 = enc_mod.LA_FT1; // vr31

/// vld vd, rj, imm12 (LSX load, opcode field 0x0B0 at bit 22).
fn emitVld(e: *LoongArch64MachEncoder, vd: u8, rj: u8, offset: i32) !void {
    const uimm: u32 = @bitCast(offset);
    try e.emitWord(@as(u32, vd) |
        (@as(u32, rj) << 5) |
        ((uimm & 0xFFF) << 10) |
        (@as(u32, 0x0B0) << 22));
}

/// vst vs, rj, imm12 (LSX store, opcode field 0x0B1 at bit 22).
fn emitVst(e: *LoongArch64MachEncoder, vs: u8, rj: u8, offset: i32) !void {
    const uimm: u32 = @bitCast(offset);
    try e.emitWord(@as(u32, vs) |
        (@as(u32, rj) << 5) |
        ((uimm & 0xFFF) << 10) |
        (@as(u32, 0x0B1) << 22));
}

/// The pool-slot allocation of the runtime helpers, inline:
/// reads simd_index, advances it modulo 1024 and returns the
/// address of the claimed slot in LA_T2. The advanced counter is
/// stored before the slot address is computed, because the
/// store's out-of-range path materializes the field offset in
/// LA_T0; the claimed index is then recovered from the advanced
/// counter, which is exact because the counter only ever holds
/// values in [0, 1024) (it starts at 0 and every writer advances
/// it modulo 1024).
fn emitAllocSimdSlot(e: *LoongArch64MachEncoder, mem_offset: i32) !void {
    const idx_off: i64 = @intCast(@offsetOf(JitContext, "simd_index"));
    const pool_off: i64 = @intCast(@offsetOf(JitContext, "simd_pool"));
    try e.emitLoadSignedOffset(LA_T2, LA_FP, mem_offset, LA_T0, 8); // ctx
    try e.emitLoadSignedOffset(LA_T0, LA_T2, idx_off, LA_T1, 8); // idx
    try e.emitAddiD(LA_T1, LA_T0, 1);
    try e.emit2RI12(0x00D, LA_T1, LA_T1, 1023); // andi: (idx + 1) & 1023
    try e.emitStoreSignedOffset(LA_T1, LA_T2, idx_off, LA_T0, 8); // simd_index = advanced
    try e.emitAddiD(LA_T0, LA_T1, 1023);
    try e.emit2RI12(0x00D, LA_T0, LA_T0, 1023); // andi: idx recovered
    try e.emitSlliD(LA_T0, LA_T0, 4); // idx * 16
    try e.emitLoadImm(LA_T1, pool_off);
    try e.emitAddD(LA_T2, LA_T2, LA_T1);
    try e.emitAddD(LA_T2, LA_T2, LA_T0); // slot address in LA_T2
}

/// Stages a v128 operand pointer into a GP register: an FP-bank
/// operand moves through movfr2gr.d into the given scratch, a
/// GP operand is used in place.
fn stagePtr(e: *LoongArch64MachEncoder, raw: u8, scratch: u8) !u8 {
    if (emit_fp.isFpReg(raw)) {
        try emit_fp.emitMovFrToGr(e, scratch, emit_fp.fp5(raw), true);
        return scratch;
    }
    return raw;
}

/// Delivers the result pointer held in LA_T2 to the destination
/// register, in whichever bank the allocator chose for it.
fn deliverPtr(e: *LoongArch64MachEncoder, rd: u8) !void {
    if (emit_fp.isFpReg(rd)) {
        try emit_fp.emitMovGrToFr(e, emit_fp.fp5(rd), LA_T2, true);
    } else if (rd != LA_T2) {
        try e.emitAddiD(rd, LA_T2, 0);
    }
}

/// One native binary vector operation: load both operand
/// vectors, apply the LSX operation, claim a pool slot, store
/// the result vector into it and deliver its pointer. The op17
/// values are the three-vector LSX opcode fields (bits [31:15])
/// of the LoongArch64Encoder table in codegen_loongarch64.zig.
fn emitVectorBinop(e: *LoongArch64MachEncoder, instr: MachInstr, op17: u17) !void {
    const a = try stagePtr(e, instr.rn, LA_T0);
    const b = try stagePtr(e, instr.rm, LA_T1);
    try emitVld(e, LA_VT0, a, 0);
    try emitVld(e, LA_VT1, b, 0);
    try e.emit3R(op17, LA_VT0, LA_VT0, LA_VT1);
    try emitAllocSimdSlot(e, instr.mem_offset);
    try emitVst(e, LA_VT0, LA_T2, 0);
    try deliverPtr(e, instr.rd);
}

/// ld.bu rd, rj, imm12 (unsigned byte load, opcode field
/// 0x0A8 at bit 22).
fn emitLdBu(e: *LoongArch64MachEncoder, rd: u8, rj: u8, offset: i32) !void {
    const uimm: u32 = @bitCast(offset);
    try e.emitWord(@as(u32, rd) |
        (@as(u32, rj) << 5) |
        ((uimm & 0xFFF) << 10) |
        (@as(u32, 0x0A8) << 22));
}

/// st.b rs, rj, imm12 (byte store, opcode field 0x0A4 at
/// bit 22; the low field is the source register).
fn emitStB(e: *LoongArch64MachEncoder, rs: u8, rj: u8, offset: i32) !void {
    const uimm: u32 = @bitCast(offset);
    try e.emitWord(@as(u32, rs) |
        (@as(u32, rj) << 5) |
        ((uimm & 0xFFF) << 10) |
        (@as(u32, 0x0A4) << 22));
}

/// i8x16.shuffle: the lane mask is a CFG constant, so the
/// selection is specialized at emission time -- each result
/// byte is copied with a byte load/store pair from the operand
/// the mask names. The single-instruction form, vshuf.b, takes
/// its index space from the concatenation of its two source
/// registers (bench-proven), but it needs the mask and both
/// sources live in vector registers at once and this backend
/// reserves only the vr30/vr31 scratch pair; the scalar gather
/// keeps the no-call contract of this file and touches no
/// vector register. The result slot is claimed first (its
/// address stays in LA_T2); the first operand is staged next
/// and its lanes are copied with the byte temporary in the
/// scratch the staging did not take; the second operand is
/// staged last, when the first operand's pointer is dead, so
/// its lanes can use the other scratch as the temporary.
fn emitVectorShuffle(e: *LoongArch64MachEncoder, instr: MachInstr) !void {
    const lanes: [16]u8 = @bitCast(if (e.cfg) |c|
        c.simd_consts.items[@intCast(instr.imm)]
    else
        @as(u128, @intCast(@as(u64, @bitCast(instr.imm)))));
    try emitAllocSimdSlot(e, instr.mem_offset);
    const a = try stagePtr(e, instr.rn, LA_T0);
    const tmp_a: u8 = if (a == LA_T0) LA_T1 else LA_T0;
    for (0..16) |i| {
        const lane = lanes[i];
        if (lane < 16) {
            try emitLdBu(e, tmp_a, a, @intCast(lane));
            try emitStB(e, tmp_a, LA_T2, @intCast(i));
        }
    }
    const b = try stagePtr(e, instr.rm, LA_T1);
    const tmp_b: u8 = if (b == LA_T1) LA_T0 else LA_T1;
    for (0..16) |i| {
        const lane = lanes[i];
        if (lane >= 16) {
            try emitLdBu(e, tmp_b, b, @intCast(lane - 16));
            try emitStB(e, tmp_b, LA_T2, @intCast(i));
        }
    }
    try deliverPtr(e, instr.rd);
}

/// The dot products share one staged shape. The result slot
/// is claimed first and its address stays in LA_T2; the
/// widening multiplies vmulwev / vmulwod compute the
/// even-lane and odd-lane products of the two operands,
/// widened to the result element. The even products park in
/// the result slot while the odd products are computed, and
/// a final add combines them: the pairwise forms add at the
/// product width with wrapping, exactly the interpreter's
/// arithmetic, and the four-lane form first runs vhaddw.w.h
/// on each product vector (vd.w[i] = vj.h[2i] + vk.h[2i+1],
/// exact in 32 bits) and then adds with vadd.w, so no
/// intermediate wraps at 16 bits. Only the two scratch
/// vector registers are live at any point.
fn emitVectorDot(e: *LoongArch64MachEncoder, instr: MachInstr, ev_op: u17, od_op: u17, add_op: u17, group4: bool) !void {
    try emitAllocSimdSlot(e, instr.mem_offset);
    const a = try stagePtr(e, instr.rn, LA_T0);
    const b = try stagePtr(e, instr.rm, LA_T1);
    try emitVld(e, LA_VT0, a, 0);
    try emitVld(e, LA_VT1, b, 0);
    try e.emit3R(ev_op, LA_VT0, LA_VT0, LA_VT1);
    try emitVst(e, LA_VT0, LA_T2, 0);
    try emitVld(e, LA_VT0, a, 0);
    try e.emit3R(od_op, LA_VT0, LA_VT0, LA_VT1);
    if (group4) {
        try e.emit3R(0x0E0A9, LA_VT0, LA_VT0, LA_VT0); // vhaddw.w.h
        try emitVld(e, LA_VT1, LA_T2, 0);
        try e.emit3R(0x0E0A9, LA_VT1, LA_VT1, LA_VT1); // vhaddw.w.h
    } else {
        try emitVld(e, LA_VT1, LA_T2, 0);
    }
    try e.emit3R(add_op, LA_VT0, LA_VT1, LA_VT0);
    if (group4 and instr.has_index) {
        // The add form's accumulator: one more vector add of the
        // third operand, whose pointer the selector resolved
        // into op_size.
        const c = try stagePtr(e, instr.op_size, LA_T1);
        try emitVld(e, LA_VT1, c, 0);
        try e.emit3R(add_op, LA_VT0, LA_VT0, LA_VT1);
    }
    try emitVst(e, LA_VT0, LA_T2, 0);
    try deliverPtr(e, instr.rd);
}

/// v128.const: the constant's two halves are stored into a
/// fresh pool slot. With no CFG at hand (hand-built encodings in
/// tests) the immediate itself is the low half, mirroring the
/// riscv64 encoder's fallback.
fn emitVectorConst(e: *LoongArch64MachEncoder, instr: MachInstr) !void {
    const val: u128 = if (e.cfg) |c|
        c.simd_consts.items[@intCast(instr.imm)]
    else
        @intCast(@as(u64, @bitCast(instr.imm)));
    try emitAllocSimdSlot(e, instr.mem_offset);
    try e.emitLoadImm(LA_T0, @bitCast(@as(u64, @truncate(val))));
    try e.emitStD(LA_T0, LA_T2, 0);
    try e.emitLoadImm(LA_T0, @bitCast(@as(u64, @truncate(val >> 64))));
    try e.emitStD(LA_T0, LA_T2, 8);
    try deliverPtr(e, instr.rd);
}

/// v128.load: the bounds discipline of jit_v128_load, inline --
/// both address additions are wrap-checked, the memory base must
/// be present and the end of the 16-byte access must fit the
/// recorded memory size; every failure transfers to the shared
/// out-of-bounds trap, and all checks run before the vector
/// load touches memory.
fn emitVectorLoad(e: *LoongArch64MachEncoder, instr: MachInstr) !void {
    const mem_offs = @import("../selector/mach.zig").memoryContextOffsets(@intCast(instr.op_size)) orelse return error.UnsupportedInstruction;
    const base_off: i64 = mem_offs.base_off;
    const size_off: i64 = mem_offs.size_off;
    var trap_patches: [4]usize = undefined;
    var trap_count: usize = 0;

    const base = try stagePtr(e, instr.rn, LA_T1);
    try e.emitLoadImm(LA_T0, instr.imm);
    try e.emitAddD(LA_T0, base, LA_T0); // total address
    trap_patches[trap_count] = e.code.items.len;
    trap_count += 1;
    try e.emitBranch16(0x1A, LA_T0, base, 0); // bltu total, base, trap (wrap)
    // The total address is parked on the stack while the end
    // address and the context fields cycle through the two
    // remaining scratches; the slot is released before the
    // vector load, and a trap abandons it (the trap path never
    // returns, so the stack pointer needs no repair there).
    try e.emitAddiD(LA_SP, LA_SP, -16);
    try e.emitStD(LA_T0, LA_SP, 0);
    try e.emitLoadSignedOffset(LA_T2, LA_FP, instr.mem_offset, LA_T0, 8); // ctx
    try e.emitLdD(LA_T0, LA_SP, 0);
    try e.emitAddiD(LA_T0, LA_T0, 16); // end address
    try e.emitLdD(LA_T1, LA_SP, 0); // total address again
    trap_patches[trap_count] = e.code.items.len;
    trap_count += 1;
    try e.emitBranch16(0x1A, LA_T0, LA_T1, 0); // bltu end, total, trap (wrap)
    try e.emitLdD(LA_T1, LA_T2, @intCast(size_off)); // memory_size
    trap_patches[trap_count] = e.code.items.len;
    trap_count += 1;
    try e.emitBranch16(0x1A, LA_T1, LA_T0, 0); // bltu size, end, trap
    try e.emitLdD(LA_T1, LA_T2, @intCast(base_off)); // memory_base
    trap_patches[trap_count] = e.code.items.len;
    trap_count += 1;
    try e.emitBranch16(0x16, LA_T1, LA_ZERO, 0); // beq base, zero, trap
    try e.emitLdD(LA_T0, LA_SP, 0); // total address
    try e.emitAddD(LA_T1, LA_T1, LA_T0); // source address
    try e.emitAddiD(LA_SP, LA_SP, 16);
    try emitVld(e, LA_VT0, LA_T1, 0);
    try emitAllocSimdSlot(e, instr.mem_offset);
    try emitVst(e, LA_VT0, LA_T2, 0);
    try deliverPtr(e, instr.rd);

    // The trap tail sits right behind the sequence; the
    // success path branches over it.
    const skip_pos = e.code.items.len;
    try e.emitWord(0x14 << 26); // b (patched below)
    const trap_pos: i64 = @intCast(e.code.items.len);
    for (trap_patches[0..trap_count]) |pos| {
        try e.patchBranch16At(pos, @intCast(trap_pos - @as(i64, @intCast(pos))));
    }
    try e.emitJumpFn(@intFromPtr(&jit.triggerOobTrap));
    try e.patchBAt(skip_pos, @intCast(@as(i64, @intCast(e.code.items.len)) - @as(i64, @intCast(skip_pos))));
}

pub fn encodeLoongArch64Simd(e: *LoongArch64MachEncoder, instr: MachInstr) !bool {
    switch (instr.kind) {
        .simd_i8x16_add_helper => try emitVectorBinop(e, instr, 0x0E014), // vadd.b
        .simd_i16x8_add_helper => try emitVectorBinop(e, instr, 0x0E015), // vadd.h
        .simd_i32x4_add_helper => try emitVectorBinop(e, instr, 0x0E016), // vadd.w
        .simd_i64x2_add_helper => try emitVectorBinop(e, instr, 0x0E017), // vadd.d
        .simd_i16x8_sub_helper => try emitVectorBinop(e, instr, 0x0E019), // vsub.h
        .simd_i32x4_sub_helper => try emitVectorBinop(e, instr, 0x0E01A), // vsub.w
        .simd_i64x2_sub_helper => try emitVectorBinop(e, instr, 0x0E01B), // vsub.d
        .simd_v128_and_helper => try emitVectorBinop(e, instr, 0x0E24C), // vand.v
        .simd_v128_or_helper => try emitVectorBinop(e, instr, 0x0E24D), // vor.v
        .simd_v128_xor_helper => try emitVectorBinop(e, instr, 0x0E24E), // vxor.v
        .simd_v128_not_helper => {
            const a = try stagePtr(e, instr.rn, LA_T0);
            try emitVld(e, LA_VT0, a, 0);
            try e.emit3R(0x0E24F, LA_VT0, LA_VT0, LA_VT0); // vnor.v with both inputs the operand
            try emitAllocSimdSlot(e, instr.mem_offset);
            try emitVst(e, LA_VT0, LA_T2, 0);
            try deliverPtr(e, instr.rd);
        },
        .simd_i32x4_dot_i16x8_s_helper => try emitVectorDot(e, instr, 0x0E121, 0x0E125, 0x0E016, false), // vmulwev.w.h, vmulwod.w.h, vadd.w
        .simd_i32x4_dot_i8x16_s_helper => try emitVectorDot(e, instr, 0x0E120, 0x0E124, 0x0E015, false), // vmulwev.h.b, vmulwod.h.b, vadd.h
        .simd_i32x4_dot_i8x16_u_helper => try emitVectorDot(e, instr, 0x0E120, 0x0E124, 0x0E016, true), // vmulwev.h.b, vmulwod.h.b, vhaddw.w.h, vadd.w
        .simd_i8x16_shuffle_helper => try emitVectorShuffle(e, instr),
        .simd_v128_const_helper => try emitVectorConst(e, instr),
        .simd_v128_load_helper => try emitVectorLoad(e, instr),
        else => return false,
    }
    return true;
}
