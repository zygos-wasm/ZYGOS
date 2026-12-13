const std = @import("std");
const jit = @import("../../jit_impl.zig");
const enc_mod = @import("encoder.zig");

const MachInstr = jit.MachInstr;
const RiscV64Encoder = enc_mod.RiscV64Encoder;
const RV_FP = enc_mod.RV_FP;
const RV_T0 = enc_mod.RV_T0;
const RV_T1 = enc_mod.RV_T1;
const RV_T2 = enc_mod.RV_T2;
const RV_T5 = enc_mod.RV_T5;

/// Native RISC-V Vector 1.0 (RVV) inline emitters for 128-bit Wasm v128 operations.
pub fn encodeRiscV64RvvSimd(e: *RiscV64Encoder, instr: MachInstr) !bool {
    if (!e.enable_rvv) return false;
    const rd: u5 = @intCast(instr.rd & 31);
    const rn: u5 = @intCast(instr.rn & 31);
    const rm: u5 = @intCast(instr.rm & 31);

    switch (instr.kind) {
        .simd_i8x16_add_helper, .simd_v128_and_helper, .simd_v128_or_helper, .simd_v128_xor_helper, .simd_v128_not_helper => {},
        else => return false,
    }

    // Load vector inputs BEFORE mutating temporaries (rn/rm may come from t1/t2 on spill).
    // vsetivli zero, 16, e8, m1, ta, ma => 0xCC087057
    try e.emitWord(0xCC087057);
    // vle8.v v1, (rn)
    try e.emitWord(0x02000007 | (@as(u32, rn) << 15) | (1 << 7));

    if (instr.kind == .simd_v128_not_helper) {
        // vxor.vi v3, v1, -1 (imm5 = 31)
        const vxor_vi: u32 = (0x0B << 26) | (1 << 25) | (1 << 20) | (31 << 15) | (3 << 12) | (3 << 7) | 0x57;
        try e.emitWord(vxor_vi);
    } else {
        // vle8.v v2, (rm)
        try e.emitWord(0x02000007 | (@as(u32, rm) << 15) | (2 << 7));
        const funct6: u32 = switch (instr.kind) {
            .simd_i8x16_add_helper => 0x00, // vadd.vv
            .simd_v128_and_helper => 0x09, // vand.vv
            .simd_v128_or_helper => 0x0A, // vor.vv
            .simd_v128_xor_helper => 0x0B, // vxor.vv
            else => unreachable,
        };
        const op_vv: u32 = (funct6 << 26) | (1 << 25) | (1 << 20) | (2 << 15) | (0 << 12) | (3 << 7) | 0x57;
        try e.emitWord(op_vv);
    }

    // Allocate slot &ctx.simd_pool[ctx.simd_index] into t0 using t5 as large-offset scratch.
    const simd_idx_off: i64 = @intCast(@offsetOf(jit.JitContext, "simd_index"));
    const simd_pool_off: i64 = @intCast(@offsetOf(jit.JitContext, "simd_pool"));
    try e.emitLoadSignedOffset(RV_T0, RV_FP, instr.mem_offset, RV_T5, 3);
    try e.emitLoadSignedOffset(RV_T1, RV_T0, simd_idx_off, RV_T5, 3);
    try e.emitAddi(RV_T2, RV_T1, 1);
    try e.emitI(0x13, RV_T2, 7, RV_T2, 1023);
    try e.emitStoreSignedOffset(RV_T2, RV_T0, simd_idx_off, RV_T5, 3);
    try e.emitSlli(RV_T1, RV_T1, 4);
    try e.emitLoadImm(RV_T2, simd_pool_off);
    try e.emitAdd(RV_T0, RV_T0, RV_T2);
    try e.emitAdd(RV_T0, RV_T0, RV_T1);

    // vse8.v v3, (t0)
    try e.emitWord(0x02000027 | (@as(u32, RV_T0) << 15) | (3 << 7));
    try e.emitAddi(rd, RV_T0, 0);
    return true;
}
