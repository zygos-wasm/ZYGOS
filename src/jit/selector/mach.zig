const std = @import("std");
const jit = @import("../../jit_impl.zig");
const gc_statepoints = @import("../gc_statepoints.zig");
const IrOperand = jit.IrOperand;
const GcRootLocation = gc_statepoints.GcRootLocation;

/// Reserved scratch registers for instruction encoding and arithmetic operations.
/// These registers must NOT be added to the allocatable register pool in reg_alloc.zig.
pub const JIT_SCRATCH_REG_1 = X64Reg.r10;
pub const JIT_SCRATCH_REG_2 = X64Reg.r11;

/// Physical x86_64 registers available for allocation.
pub const X64Reg = enum(u4) {
    rax = 0,
    rcx = 1,
    rdx = 2,
    rbx = 3,
    rsp = 4, // Reserved (stack pointer)
    rbp = 5, // Reserved (frame pointer)
    rsi = 6,
    rdi = 7,
    r8 = 8,
    r9 = 9,
    r10 = 10,
    r11 = 11,
    r12 = 12,
    r13 = 13,
    r14 = 14,
    r15 = 15,

    pub fn encoding(self: X64Reg) u4 {
        return @backingInt(self);
    }

    pub fn needsRex(self: X64Reg) bool {
        return @backingInt(self) >= 8;
    }
};

/// ARM64 registers (W0-W30, X0-X30).
pub const Arm64Reg = enum(u5) {
    x0 = 0,
    x1 = 1,
    x2 = 2,
    x3 = 3,
    x4 = 4,
    x5 = 5,
    x6 = 6,
    x7 = 7,
    x8 = 8,
    x9 = 9,
    x10 = 10,
    x11 = 11,
    x12 = 12,
    x13 = 13,
    x14 = 14,
    x15 = 15,
    x16 = 16,
    x17 = 17,
    x18 = 18,
    x19 = 19,
    x20 = 20,
    x21 = 21,
    x22 = 22,
    x23 = 23,
    x24 = 24,
    x25 = 25,
    x26 = 26,
    x27 = 27,
    x28 = 28,
    fp = 29, // Frame Pointer (x29)
    lr = 30, // Link Register (x30)
    // SP/ZR = 31, context-dependent

    pub fn encoding(self: Arm64Reg) u5 {
        return @backingInt(self);
    }
};

/// Native machine instructions emitted by the instruction selector.
pub const MachInstr = struct {
    kind: MachInstrKind,
    /// Physical registers involved
    rd: u8 = 0, // Destination
    rn: u8 = 0, // Source 1
    rm: u8 = 0, // Source 2
    /// True when rm encodes a SIB index register (distinguishes RAX index=0 from no-index)
    has_index: bool = false,
    /// Immediate value
    imm: i64 = 0,
    /// Memory offset
    mem_offset: i32 = 0,
    /// Jump label (destination block index)
    jump_target: u32 = 0,
    /// Operation size (32 or 64 bits)
    op_size: u8 = 64,
    /// SIB Scale multiplier (0=1x, 1=2x, 2=4x, 3=8x)
    scale: u2 = 0,
    /// Per-site GC root locations for safepoint kinds (GC Phase
    /// 3.2), stamped by the selector from the liveness map of the
    /// optimized tiers. Empty on every other instruction and on the
    /// baseline tier, where the encoder falls back to the
    /// function's shared root list.
    gc_roots: []const GcRootLocation = &.{},
};

pub const MachInstrKind = enum {
    // Integer arithmetic
    add_reg,
    sub_reg,
    mul_reg,
    div_s_reg,
    div_u_reg,
    and_reg,
    or_reg,
    xor_reg,
    shl_reg,
    shr_s_reg,
    shr_u_reg,
    rotl_reg,
    rotr_reg,
    clz_reg,
    ctz_reg,
    popcnt_reg,
    neg_reg,

    // Arithmetic with immediate
    add_imm,
    sub_imm,
    mov_imm,
    mov_imm64,

    // Mov between registers
    mov_reg,

    // Comparison
    cmp_reg,
    cmp_imm,
    cmp_eq,
    cmp_ne,
    cmp_lt_s,
    cmp_lt_u,
    cmp_gt_s,
    cmp_gt_u,
    test_reg,
    sbb_reg,

    // Conditional set
    sete,
    setne,
    setl,
    setg,
    setle,
    setge,
    setb,
    seta,
    setbe,
    setae,
    setp,
    setnp,

    // Memory
    load_mem,
    store_mem,
    load_mem8_s,
    load_mem8_u,
    load_mem16_s,
    load_mem16_u,
    load_mem32_s,
    load_mem32_u,
    store_mem8,
    store_mem16,
    store_mem32,
    lea,
    atomic_load_mem,
    atomic_load_mem8_u,
    atomic_load_mem16_u,
    atomic_load_mem32_u,
    atomic_store_mem,
    atomic_store_mem8,
    atomic_store_mem16,
    atomic_store_mem32,
    atomic_rmw_add_mem,
    atomic_rmw8_add_u_mem,
    atomic_rmw16_add_u_mem,
    atomic_rmw32_add_u_mem,

    // Stack
    push_reg,
    pop_reg,

    // Control flow
    jmp,
    jcc,
    call_direct,
    call_indirect_reg,
    call_indirect_ic,
    call_fast_host,
    ret,
    ud2,
    deopt_trap,
    oob_trap,
    div_zero_trap,
    int_overflow_trap,

    // Float (SSE/NEON)
    f_add,
    f_sub,
    f_mul,
    f_div,
    f_abs,
    f_neg,
    f_sqrt,
    f_copysign,
    f_mov,
    f_load,
    f_store,
    v128_add,
    v128_sub,
    v128_and_xmm,
    v128_or_xmm,
    v128_xor_xmm,
    v128_load_xmm,
    v128_store_pool_xmm,

    // Prologue/Epilogue
    prologue,
    epilogue,
    epoch_check,

    // Pseudo-instruction for labels
    label,

    // Nop
    nop,

    // Select (cmov)
    cmov_ne,
    cmov_e,

    // GP-based float instructions
    f32_add_gp,
    f32_sub_gp,
    f32_mul_gp,
    f32_div_gp,
    f64_add_gp,
    f64_sub_gp,
    f64_mul_gp,
    f64_div_gp,
    const_f32_gp,
    const_f64_gp,
    f_abs_gp,
    f_neg_gp,
    f_sqrt_gp,
    fcmp_gp,
    f_min_gp,
    f_max_gp,
    f_round_gp,
    f_copysign_gp,
    msub_reg,
    conv_op,

    simd_v128_load_helper,
    simd_v128_const_helper,
    simd_i8x16_add_helper,
    simd_i8x16_shuffle_helper,
    simd_i8x16_swizzle_helper,
    relaxed_swizzle_helper,
    relaxed_fma_helper,
    simd_i16x8_add_helper,
    simd_i16x8_sub_helper,
    simd_i32x4_add_helper,
    simd_i32x4_sub_helper,
    simd_i64x2_add_helper,
    simd_i64x2_sub_helper,
    simd_v128_and_helper,
    simd_v128_or_helper,
    simd_v128_xor_helper,
    simd_v128_not_helper,
    simd_i32x4_dot_i16x8_s_helper,
    simd_i32x4_dot_i8x16_s_helper,
    simd_i32x4_dot_i8x16_u_helper,
    atomic_wait32_helper,
    atomic_notify_helper,
    memory_copy_helper,
    memory_fill_helper,

    // Fast Math FMA3 & AVX-512 Helpers
    f32_fma_helper,
    f64_fma_helper,
    avx512_vpternlogd_helper,
    avx512_vpopcntdq_helper,
    avx512_vpmaddwd_helper,
    avx512_vpdpbusd_helper,
    trunc_sat_op,
    mark_dirty_page,
    wrpkru,
    rdpkru,
    throw_exception_helper,
    rethrow_exception_helper,
    load_exception_param_helper,
    store_exception_param_helper,
    try_begin_helper,
    try_end_helper,
    clear_exception_helper,
    check_exception_tag_helper,
    check_exception_unwind_helper,
    tail_call_direct,
    tail_call_indirect_ic,
    call_ref_helper,
    tail_call_ref_helper,
    store_extra_arg,
    gc_struct_new_helper,
    gc_struct_new_many_helper,
    gc_struct_get_helper,
    gc_struct_set_helper,
    gc_array_new_helper,
    gc_array_get_helper,
    gc_array_set_helper,
    gc_array_len_helper,
    gc_ref_test_helper,
    gc_ref_cast_helper,
    global_get_helper,
    global_set_helper,
    tls_base_helper,
    ref_func_helper,
    ref_as_non_null_helper,
    lfence,
    dmb_ish,
    csdb,
    isb,
    csel,
    movsx8,
    movsx16,
    movsxd,
    sxtb,
    sxth,
    sxtw,
    ucomiss_reg,
    sve_add_vec,
    sve_sdot,
    sve_udot,
    neon_sdot,
    neon_udot,
    wasmfx_cont_new,
    wasmfx_cont_bind,
    wasmfx_suspend,
    wasmfx_resume,
    wasmfx_switch,
};

/// Resolves the declared value type of a global in the CFG's module,
/// counting imported globals first (the module index space puts imports
/// before defined globals). Returns null when the module is unavailable
/// or the index is out of range.
pub fn globalValType(cfg: *const jit.ControlFlowGraph, idx: u32) ?@import("../../types.zig").ValType {
    const mod = cfg.module orelse return null;
    var imp_globals: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .global) {
            if (imp_globals == idx) return imp.desc.global.val_type;
            imp_globals += 1;
        }
    }
    if (idx >= imp_globals) {
        const local_idx = idx - imp_globals;
        if (local_idx < mod.globals.len) return mod.globals[local_idx].type.val_type;
    }
    return null;
}

/// True when a global access must stay on the deopt path: v128 values do
/// not fit in the single raw word the global helpers exchange, so v128
/// globals are not selected natively. The declared type comes from the
/// module when available; the vreg type is the fallback (it does not
/// survive the SSA round-trip, so it is only trusted when there is no
/// module to ask).
pub fn globalAccessStaysDeopt(cfg: *const jit.ControlFlowGraph, instr: jit.IrInstr) bool {
    const idx: u32 = @intCast(instr.extra);
    if (globalValType(cfg, idx)) |vt| return vt == .v128;
    const vreg = switch (instr.op) {
        .global_get => switch (instr.dst) {
            .vreg => |v| v,
            else => return false,
        },
        .global_set => switch (instr.src1) {
            .vreg => |v| v,
            else => return false,
        },
        else => return false,
    };
    return cfg.getVregType(vreg) == .v128;
}

pub const MemCtxOffsets = struct {
    base_off: i32,
    size_off: i32,
};

pub fn memoryContextOffsets(mem_idx: u16) ?MemCtxOffsets {
    if (mem_idx == 0) {
        return .{
            .base_off = @intCast(@offsetOf(jit.JitContext, "memory_base")),
            .size_off = @intCast(@offsetOf(jit.JitContext, "memory_size")),
        };
    }
    if (mem_idx < 16) {
        return .{
            .base_off = @intCast(@offsetOf(jit.JitContext, "memories_bases") + @as(usize, mem_idx) * @sizeOf(?[*]u8)),
            .size_off = @intCast(@offsetOf(jit.JitContext, "memories_sizes") + @as(usize, mem_idx) * @sizeOf(usize)),
        };
    }
    return null;
}

pub const IrOtherTag = struct {
    pub const trunc_sat: u32 = 0xFC00;
    pub const simd_i32x4_add: u32 = 0xFD00 | 0xAE;
    pub const simd_i32x4_sub: u32 = 0xFD00 | 0xB1;
    pub const simd_i16x8_add: u32 = 0xFD00 | 0x8E;
    pub const simd_i16x8_sub: u32 = 0xFD00 | 0x91;
    pub const simd_i64x2_add: u32 = 0xFD00 | 0xCE;
    pub const simd_i64x2_sub: u32 = 0xFD00 | 0xD1;
    pub const simd_i8x16_shuffle: u32 = 0xFD00 | 0x0D;
    pub const simd_i32x4_dot_i8x16_s: u32 = 0xFD00 | 0x112;
    pub const simd_i32x4_dot_i8x16_u: u32 = 0xFD00 | 0x113;
    pub const wasmfx_cont_new: u32 = 0xE000;
    pub const wasmfx_cont_bind: u32 = 0xE001;
    pub const wasmfx_suspend: u32 = 0xE002;
    pub const wasmfx_resume: u32 = 0xE003;
    pub const wasmfx_resume_throw: u32 = 0xE004;
    pub const wasmfx_resume_throw_ref: u32 = 0xE005;
    pub const wasmfx_switch: u32 = 0xE006;
};

pub const TruncSatKind = enum(u8) {
    i32_trunc_sat_f32_s = 0,
    i32_trunc_sat_f32_u = 1,
    i32_trunc_sat_f64_s = 2,
    i32_trunc_sat_f64_u = 3,
    i64_trunc_sat_f32_s = 4,
    i64_trunc_sat_f32_u = 5,
    i64_trunc_sat_f64_s = 6,
    i64_trunc_sat_f64_u = 7,
};

pub fn isSameOperand(op1: IrOperand, op2: IrOperand) bool {
    return switch (op1) {
        .vreg => |v1| switch (op2) {
            .vreg => |v2| v1 == v2,
            else => false,
        },
        .local => |l1| switch (op2) {
            .local => |l2| l1 == l2,
            else => false,
        },
        else => false,
    };
}

pub fn resolveReg(operand: IrOperand, reg_map: []const u8) u8 {
    return switch (operand) {
        .vreg => |v| if (v < reg_map.len) reg_map[v] else @backingInt(X64Reg.r11),
        .imm_i32 => @backingInt(X64Reg.r11),
        .imm_i64 => @backingInt(X64Reg.r11),
        .imm_f32 => @backingInt(X64Reg.r11),
        .imm_f64 => @backingInt(X64Reg.r11),
        else => @backingInt(X64Reg.r11),
    };
}

pub fn resolveRegGeneric(operand: IrOperand, reg_map: []const u8, fallback_reg: u8) u8 {
    return switch (operand) {
        .vreg => |v| if (v < reg_map.len) reg_map[v] else fallback_reg,
        .imm_i32 => fallback_reg,
        .imm_i64 => fallback_reg,
        .imm_f32 => fallback_reg,
        .imm_f64 => fallback_reg,
        else => fallback_reg,
    };
}
