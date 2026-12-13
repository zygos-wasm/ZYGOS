const builtin = @import("builtin");
const std = @import("std");
const cpu = @import("../vm/cpu.zig");
const ir = @import("ir.zig");

const ControlFlowGraph = ir.ControlFlowGraph;
const IrOpcode = @import("../jit_impl.zig").IrOpcode;
const IrInstr = @import("../jit_impl.zig").IrInstr;

/// Advanced SIMD Vectorization & Instruction Lowering
pub const VectorizationOpportunity = struct {
    block_id: u32,
    start_instr: usize,
    scalar_chain_len: u32,
    suggested_simd_op: IrOpcode,
};

fn isSimdVectorOpcode(op: IrOpcode) bool {
    return switch (op) {
        .simd_v128_load,
        .simd_v128_const,
        .simd_i8x16_add,
        .simd_v128_and,
        .simd_v128_or,
        .simd_v128_xor,
        .simd_v128_not,
        .simd_f32x4_fma,
        .avx512_vpternlogd,
        .avx512_vpopcntdq,
        .avx512_vpmaddwd,
        .nop,
        => true,
        else => false,
    };
}

fn instrReadsVregInCfg(cfg: *const ControlFlowGraph, ins: IrInstr, vr: u16) bool {
    if (instrReadsVreg(ins, vr)) return true;
    if (ins.arg_len > 0 and @as(usize, ins.arg_start) + @as(usize, ins.arg_len) <= cfg.extra_args.items.len) {
        for (cfg.extra_args.items[ins.arg_start .. ins.arg_start + ins.arg_len]) |arg| {
            if (arg == vr) return true;
        }
    }
    return false;
}

fn instrReadsVreg(ins: IrInstr, vr: u16) bool {
    if (ins.src1 == .vreg and ins.src1.vreg == vr) return true;
    if (ins.src2 == .vreg and ins.src2.vreg == vr) return true;
    if (ins.extra == @as(u64, vr) and switch (ins.op) {
        .select, .f32_fma, .f64_fma, .simd_f32x4_fma, .atomic_wait32, .memory_copy, .memory_fill, .array_set, .gc_array_set => true,
        else => false,
    }) return true;
    if (ins.op == .avx512_vpternlogd and ins.alignment > 0 and ins.alignment - 1 == vr) return true;
    return false;
}

fn canVectorizeScalarChain(cfg: *const ControlFlowGraph, blk_id: usize, start: usize, lane_count: usize) bool {
    const blk = &cfg.blocks.items[blk_id];
    const instrs = blk.instructions.items;
    if (start + lane_count > instrs.len) return false;
    // Do not drop trailing values at an implicit/explicit block boundary or multi-block SSA CFG
    // unless a packed SIMD consumer actually consumes dst[0].
    if (cfg.blocks.items.len > 1 or blk.terminator != .fallthrough) {
        var has_simd_consumer = false;
        const dst0 = instrs[start].dst;
        if (dst0 == .vreg) {
            for (cfg.blocks.items) |b| {
                for (b.instructions.items) |ins| {
                    if (isSimdVectorOpcode(ins.op) and ins.op != .nop and instrReadsVregInCfg(cfg, ins, dst0.vreg)) {
                        has_simd_consumer = true;
                        break;
                    }
                }
            }
        }
        if (!has_simd_consumer) return false;
    }

    var dsts: [4]u16 = undefined;
    var srcs: [8]u16 = undefined;
    for (0..lane_count) |k| {
        const ins = instrs[start + k];
        if (ins.dst != .vreg or ins.src1 != .vreg or ins.src2 != .vreg) return false;
        dsts[k] = ins.dst.vreg;
        srcs[k * 2] = ins.src1.vreg;
        srcs[k * 2 + 1] = ins.src2.vreg;
    }

    for (0..lane_count) |k| {
        for (k + 1..lane_count) |m| {
            if (dsts[k] == dsts[m]) return false;
        }
        for (0..lane_count * 2) |s_idx| {
            if (srcs[s_idx] == dsts[k]) return false;
        }
    }

    for (cfg.blocks.items, 0..) |b, bid| {
        for (b.instructions.items, 0..) |other, idx| {
            if (bid == blk_id and idx >= start and idx < start + lane_count) continue;
            if (other.dst == .vreg and !isSimdVectorOpcode(other.op)) {
                for (0..lane_count * 2) |s_idx| {
                    if (other.dst.vreg == srcs[s_idx]) return false;
                }
            }
            if (!isSimdVectorOpcode(other.op)) {
                for (0..lane_count) |k| {
                    if (instrReadsVregInCfg(cfg, other, dsts[k])) return false;
                }
            }
        }
    }
    return true;
}

/// Detects independent scalar instruction chains and vectorizes them into SIMD operations in the CFG.
pub fn autoSuperVectorize(cfg: *ControlFlowGraph, out_opportunities: ?*std.ArrayList(VectorizationOpportunity)) usize {
    var vectorized: usize = 0;

    for (cfg.blocks.items, 0..) |*block, blk_id| {
        var blk_vectorized = false;
        var i: usize = 0;
        while (i < block.instructions.items.len) {
            const base_op = block.instructions.items[i].op;
            const simd_substitute = getSimdEquivalent(base_op) orelse {
                i += 1;
                continue;
            };

            var chain_len: u32 = 1;
            var j = i + 1;
            while (j < block.instructions.items.len and chain_len < 16) : (j += 1) {
                if (block.instructions.items[j].op == base_op) {
                    chain_len += 1;
                } else break;
            }

            if (chain_len >= 4) {
                if (out_opportunities) |ops| {
                    // VectorizationOpportunity.block_id is a u32 while blk_id is
                    // a slice index. Only record the opportunity when the index
                    // fits, so the cast below is total: a single function's CFG
                    // cannot approach that many blocks, and the guard removes
                    // the panic path instead of relying on that in practice.
                    if (blk_id <= std.math.maxInt(u32)) {
                        ops.append(cfg.allocator, .{
                            .block_id = @intCast(blk_id),
                            .start_instr = i,
                            .scalar_chain_len = chain_len,
                            .suggested_simd_op = simd_substitute,
                        }) catch {};
                    }
                }

                if (canVectorizeScalarChain(cfg, blk_id, i, 4)) {
                    block.instructions.items[i].op = simd_substitute;
                    for (1..4) |k| {
                        block.instructions.items[i + k].op = .nop;
                    }
                    blk_vectorized = true;
                    i += 4;
                    continue;
                }
            }
            i += 1;
        }
        if (blk_vectorized) vectorized += 1;
    }

    return vectorized;
}

fn getSimdEquivalent(op: IrOpcode) ?IrOpcode {
    return switch (op) {
        .i32_and => .simd_v128_and,
        .i32_or => .simd_v128_or,
        .i32_xor => .simd_v128_xor,
        .i64_and => .simd_v128_and,
        .i64_or => .simd_v128_or,
        .i64_xor => .simd_v128_xor,
        else => null,
    };
}

pub fn isAvx512Available() bool {
    return cpu.hasFeature(.avx512f);
}

pub fn isAvx512VpopcntdqAvailable() bool {
    if (builtin.cpu.arch != .x86_64 or !cpu.hasFeature(.avx512f)) return false;
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile (
        \\push %%rbx
        \\cpuid
        \\mov %%ebx, %%esi
        \\pop %%rbx
        : [eax] "={eax}" (eax),
          [ebx] "={esi}" (ebx),
          [ecx] "={ecx}" (ecx),
          [edx] "={edx}" (edx),
        : [leaf] "{eax}" (@as(u32, 7)),
          [sub] "{ecx}" (@as(u32, 0)),
    );
    return (ecx & (1 << 14)) != 0;
}

pub fn isAvx512VnniAvailable() bool {
    if (builtin.cpu.arch != .x86_64 or !cpu.hasFeature(.avx512f)) return false;
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile (
        \\push %%rbx
        \\cpuid
        \\mov %%ebx, %%esi
        \\pop %%rbx
        : [eax] "={eax}" (eax),
          [ebx] "={esi}" (ebx),
          [ecx] "={ecx}" (ecx),
          [edx] "={edx}" (edx),
        : [leaf] "{eax}" (@as(u32, 7)),
          [sub] "{ecx}" (@as(u32, 0)),
    );
    return (ecx & (1 << 11)) != 0;
}

pub fn isAvx2Available() bool {
    return cpu.hasFeature(.avx2);
}

fn uniformSplatLaneWidth(val: u128) ?u32 {
    inline for ([_]u8{ 1, 2, 4, 8, 16 }) |bw| {
        if (isUniformSplat(val, bw)) return bw;
    }
    return null;
}

fn isVregUsedOutsideRange(cfg: *const ControlFlowGraph, blk_id: usize, start_exclusive: usize, vr: u16) bool {
    for (cfg.blocks.items, 0..) |b, bid| {
        const from: usize = if (bid == blk_id) start_exclusive else 0;
        if (from >= b.instructions.items.len) continue;
        for (b.instructions.items[from..]) |ins| {
            if (instrReadsVreg(ins, vr)) return true;
        }
    }
    return false;
}

pub fn specializeVectorLanes(cfg: *ControlFlowGraph) usize {
    var specialized: usize = 0;

    for (cfg.blocks.items, 0..) |*block, blk_id| {
        var i: usize = 0;
        while (i < block.instructions.items.len) : (i += 1) {
            const instr = &block.instructions.items[i];

            if (instr.op == .simd_v128_const and instr.extra < cfg.simd_consts.items.len) {
                const val: u128 = cfg.simd_consts.items[instr.extra];
                if (uniformSplatLaneWidth(val)) |lane_width| {
                    var canonical_idx: u64 = instr.extra;
                    for (cfg.simd_consts.items[0..instr.extra], 0..) |prev_val, prev_idx| {
                        if (prev_val == val) {
                            canonical_idx = prev_idx;
                            break;
                        }
                    }
                    if (canonical_idx != instr.extra) {
                        instr.extra = canonical_idx;
                        specialized += 1;
                    }
                    if (instr.alignment != lane_width) {
                        instr.alignment = lane_width;
                        specialized += 1;
                    }

                    if ((val == 0 or val == std.math.maxInt(u128)) and
                        instr.dst == .vreg and
                        i + 1 < block.instructions.items.len)
                    {
                        const next = &block.instructions.items[i + 1];
                        const c_vreg = instr.dst.vreg;
                        const uses_const = (next.src1 == .vreg and next.src1.vreg == c_vreg) or
                            (next.src2 == .vreg and next.src2.vreg == c_vreg);
                        if (uses_const and !isVregUsedOutsideRange(cfg, blk_id, i + 2, c_vreg)) {
                            const other_op = if (next.src1 == .vreg and next.src1.vreg == c_vreg) next.src2 else next.src1;
                            if ((val == std.math.maxInt(u128) and next.op == .simd_v128_and) or
                                (val == 0 and (next.op == .simd_v128_or or next.op == .simd_v128_xor)))
                            {
                                instr.op = .nop;
                                next.op = .mov;
                                next.src1 = other_op;
                                next.src2 = .none;
                                specialized += 1;
                            } else if ((val == 0 and next.op == .simd_v128_and) or
                                (val == std.math.maxInt(u128) and next.op == .simd_v128_or))
                            {
                                const const_idx = instr.extra;
                                instr.op = .nop;
                                next.op = .simd_v128_const;
                                next.src1 = .none;
                                next.src2 = .none;
                                next.extra = const_idx;
                                next.alignment = lane_width;
                                specialized += 1;
                            }
                        }
                    }
                }
            }

            if (instr.op == .simd_v128_not and i + 1 < block.instructions.items.len) {
                const next = &block.instructions.items[i + 1];
                if (next.op == .simd_v128_and and instr.dst == .vreg and instr.src1 == .vreg) {
                    const not_dst = instr.dst.vreg;
                    const consumes_not = (next.src1 == .vreg and next.src1.vreg == not_dst) or
                        (next.src2 == .vreg and next.src2.vreg == not_dst);
                    if (consumes_not and !isVregUsedOutsideRange(cfg, blk_id, i + 2, not_dst)) {
                        const other_op = if (next.src1 == .vreg and next.src1.vreg == not_dst) next.src2 else next.src1;
                        if (other_op == .vreg) {
                            const negated_src = instr.src1;
                            instr.op = .nop;
                            next.op = .avx512_vpternlogd;
                            next.src1 = negated_src;
                            next.src2 = other_op;
                            next.extra = 0x0C; // (~A) & B
                            next.alignment = 0;
                            specialized += 1;
                        }
                    }
                }
            }
        }
    }

    return specialized;
}

pub const simd_f32x4_add_tag: u32 = 0xFD00 | 0xE4;
pub const simd_f32x4_mul_tag: u32 = 0xFD00 | 0xE6;

pub fn isVregUsedLater(instrs: []const IrInstr, vr: u16) bool {
    for (instrs) |other| {
        if (instrReadsVreg(other, vr)) return true;
    }
    return false;
}

fn extractFmaAddendVreg(next: IrInstr, mul_dst_vreg: u16) ?u16 {
    const c_op: ?@TypeOf(next.src1) = if (next.src1 == .vreg and next.src1.vreg == mul_dst_vreg)
        next.src2
    else if (next.src2 == .vreg and next.src2.vreg == mul_dst_vreg)
        next.src1
    else
        null;
    if (c_op) |c| {
        if (c == .vreg and c.vreg != mul_dst_vreg) return c.vreg;
    }
    return null;
}

/// Super-optimization pass that fuses sequential f32/f64/f32x4 multiplication and addition into FMA when intermediate is single-use.
pub fn performFmaSuperOptimization(cfg: anytype) usize {
    var fused_count: usize = 0;

    for (cfg.blocks.items) |*block| {
        var i: usize = 0;
        while (i + 1 < block.instructions.items.len) : (i += 1) {
            const current = block.instructions.items[i];
            const next = &block.instructions.items[i + 1];
            const target_fma: IrOpcode = if (current.op == .f32_mul and next.op == .f32_add)
                .f32_fma
            else if (current.op == .f64_mul and next.op == .f64_add)
                .f64_fma
            else if (current.op == .other and current.alignment == simd_f32x4_mul_tag and
                next.op == .other and next.alignment == simd_f32x4_add_tag)
                .simd_f32x4_fma
            else
                continue;

            const mul_dst_vreg = switch (current.dst) {
                .vreg => |vr| vr,
                else => continue,
            };
            if (isVregUsedLater(block.instructions.items[i + 2 ..], mul_dst_vreg)) continue;

            if (extractFmaAddendVreg(next.*, mul_dst_vreg)) |c_vreg| {
                block.instructions.items[i].op = .nop;
                next.op = target_fma;
                next.alignment = 0;
                next.src1 = current.src1;
                next.src2 = current.src2;
                next.extra = @as(u64, c_vreg);
                fused_count += 1;
            }
        }
    }

    return fused_count;
}

/// Runs full SIMD optimization pipeline: FMA3 fusion, AVX-512 VPTERNLOGD/VPOPCNTDQ lowering, and lane specialization.
pub fn optimizeSimdCfg(cfg: anytype) usize {
    return optimizeSimdCfgWithGate(cfg, null);
}

/// Gate-parameterized variant of optimizeSimdCfg: a non-null
/// `vpopcntdq_available` replaces the host CPU probe for the
/// VPOPCNTDQ lowering, so tests can drive that lowering on hosts
/// without AVX512-VPOPCNTDQ. Production passes null and probes.
pub fn optimizeSimdCfgWithGate(cfg: anytype, vpopcntdq_available: ?bool) usize {
    var total: usize = 0;
    total += performFmaSuperOptimization(cfg);
    total += performAvx512VectorizationWithGate(cfg, vpopcntdq_available);
    total += specializeVectorLanes(cfg);
    return total;
}

/// Operand width a scalar popcnt records in `extra` when it is
/// lowered to AVX512-VPOPCNTDQ, or null for any other opcode. The
/// instruction selector derives the emitted operand size from
/// `extra` (64 -> 64, anything else -> 32), so the lowering must
/// record the source width: without it, an i64 popcnt silently
/// counts only the low 32 bits of its operand.
pub fn popcntVpopcntdqWidth(op: IrOpcode) ?u64 {
    return switch (op) {
        .i32_popcnt => 32,
        .i64_popcnt => 64,
        else => null,
    };
}

/// Advanced AVX-512 Vectorization lowering pass (VPPOPCNTDQ, VPTERNLOGD).
pub fn performAvx512Vectorization(cfg: anytype) usize {
    return performAvx512VectorizationWithGate(cfg, null);
}

/// Gate-parameterized variant of performAvx512Vectorization: a
/// non-null `vpopcntdq_available` replaces the host CPU probe for
/// the popcnt lowering (see optimizeSimdCfgWithGate).
pub fn performAvx512VectorizationWithGate(cfg: anytype, vpopcntdq_available: ?bool) usize {
    var vectorized_count: usize = 0;

    for (cfg.blocks.items) |*block| {
        var i: usize = 0;
        while (i < block.instructions.items.len) : (i += 1) {
            const instr = &block.instructions.items[i];

            // 1. Bitwise 3-way logic lowering to VPTERNLOGD (truth table 0xCA for Bitwise Select)
            if (instr.op == .simd_v128_and and i + 2 < block.instructions.items.len) {
                const n1 = block.instructions.items[i + 1];
                const n2 = block.instructions.items[i + 2];
                const d0_ok = instr.dst == .vreg and !isVregUsedLater(block.instructions.items[i + 3 ..], instr.dst.vreg);
                const d1_ok = n1.dst == .vreg and !isVregUsedLater(block.instructions.items[i + 3 ..], n1.dst.vreg);
                if (d0_ok and d1_ok and n1.op == .simd_v128_not and i + 3 < block.instructions.items.len) {
                    const n3 = block.instructions.items[i + 3];
                    const d2_ok = n2.dst == .vreg and !isVregUsedLater(block.instructions.items[i + 4 ..], n2.dst.vreg);
                    if (d2_ok and n2.op == .simd_v128_and and n3.op == .simd_v128_or) {
                        const c_op: ?u16 = if (n2.src1 == .vreg and n2.src1.vreg == n1.dst.vreg and n2.src2 == .vreg)
                            n2.src2.vreg
                        else if (n2.src2 == .vreg and n2.src2.vreg == n1.dst.vreg and n2.src1 == .vreg)
                            n2.src1.vreg
                        else
                            null;
                        const or_links = (n3.src1 == .vreg and n3.src1.vreg == instr.dst.vreg and n3.src2 == .vreg and n3.src2.vreg == n2.dst.vreg) or
                            (n3.src2 == .vreg and n3.src2.vreg == instr.dst.vreg and n3.src1 == .vreg and n3.src1.vreg == n2.dst.vreg);
                        if (c_op != null and or_links) {
                            instr.op = .avx512_vpternlogd;
                            instr.dst = n3.dst;
                            instr.extra = 0xCA;
                            instr.alignment = @as(u32, c_op.?) + 1;
                            block.instructions.items[i + 1].op = .nop;
                            block.instructions.items[i + 2].op = .nop;
                            block.instructions.items[i + 3].op = .nop;
                            vectorized_count += 1;
                            continue;
                        }
                    }
                }
                const linked = d0_ok and d1_ok and n1.op == .simd_v128_not and n2.op == .simd_v128_or and
                    ((n2.src1 == .vreg and n2.src1.vreg == instr.dst.vreg and n2.src2 == .vreg and n2.src2.vreg == n1.dst.vreg) or
                        (n2.src2 == .vreg and n2.src2.vreg == instr.dst.vreg and n2.src1 == .vreg and n2.src1.vreg == n1.dst.vreg));
                if (linked) {
                    instr.op = .avx512_vpternlogd;
                    instr.dst = n2.dst;
                    instr.extra = 0xCA;
                    instr.alignment = 0;
                    block.instructions.items[i + 1].op = .nop;
                    block.instructions.items[i + 2].op = .nop;
                    vectorized_count += 1;
                }
            }

            // 2. Vector Population Count lowering to VPOPCNTDQ
            if (popcntVpopcntdqWidth(instr.op)) |width| {
                if (vpopcntdq_available orelse isAvx512VpopcntdqAvailable()) {
                    instr.extra = width;
                    instr.op = .avx512_vpopcntdq;
                    vectorized_count += 1;
                }
            }
        }
    }

    return vectorized_count;
}

fn isUniformSplat(val: u128, byte_width: u8) bool {
    if (byte_width == 0 or 16 % byte_width != 0) return false;
    const num_lanes = 16 / byte_width;
    // Bits per lane can be 128 (a single full-width lane), which is a valid
    // lane size but not a valid shift amount for a u128, so it is kept in a
    // u8. The shift amounts actually applied below are lane * lane_bits for
    // lane < num_lanes, whose maximum is 128 - lane_bits (<= 120), so they
    // always fit the u7 shift-amount type of a u128.
    const lane_bits: u8 = byte_width * 8;
    const mask: u128 = if (lane_bits >= 128)
        std.math.maxInt(u128)
    else
        (@as(u128, 1) << @as(u7, @intCast(lane_bits))) - 1;
    const first_lane: u128 = val & mask;
    var lane: usize = 1;
    while (lane < num_lanes) : (lane += 1) {
        const shift_amt: u7 = @intCast(lane * lane_bits);
        const this_lane = (val >> shift_amt) & mask;
        if (this_lane != first_lane) return false;
    }
    return true;
}

pub const ShufflePattern = enum { identity, reverse, splat, zero };

pub fn staticShuffleLowering(mask: [16]u8) ?ShufflePattern {
    var is_identity = true;
    var is_reverse = true;
    var is_splat = true;
    const first = mask[0];
    var is_zero = true;

    for (mask, 0..) |m, idx| {
        if (m != idx) is_identity = false;
        if (m != 15 - idx) is_reverse = false;
        if (m != first) is_splat = false;
        if (m != 0) is_zero = false;
    }
    if (is_identity) return .identity;
    if (is_reverse) return .reverse;
    if (is_zero) return .zero;
    if (is_splat) return .splat;
    return null;
}

pub fn buildPshufbMask(shuffle_mask: [16]u8) [16]u8 {
    var out: [16]u8 = undefined;
    for (&out, shuffle_mask) |*dst, src| {
        dst.* = if (src >= 16) 0x80 else src;
    }
    return out;
}

pub fn hasVnniOrDotProd() bool {
    return cpu.hasFeature(.dotprod) or cpu.hasFeature(.avx2);
}

pub fn hasVnni() bool {
    return isAvx512VnniAvailable();
}

pub fn lowerNonTrappingFloatToInt32(val: f32) i32 {
    if (std.math.isNan(val)) return 0;
    if (val >= @as(f32, @floatFromInt(std.math.maxInt(i32)))) return std.math.maxInt(i32);
    if (val <= @as(f32, @floatFromInt(std.math.minInt(i32)))) return std.math.minInt(i32);
    return @intFromFloat(val);
}

pub fn lowerNonTrappingFloatToUInt32(val: f32) u32 {
    if (std.math.isNan(val) or val <= 0.0) return 0;
    if (val >= @as(f32, @floatFromInt(std.math.maxInt(u32)))) return std.math.maxInt(u32);
    return @intFromFloat(val);
}

pub fn lowerNonTrappingFloatToInt64(val: f64) i64 {
    if (std.math.isNan(val)) return 0;
    if (val >= @as(f64, @floatFromInt(std.math.maxInt(i64)))) return std.math.maxInt(i64);
    if (val <= @as(f64, @floatFromInt(std.math.minInt(i64)))) return std.math.minInt(i64);
    return @intFromFloat(val);
}

pub fn lowerNonTrappingFloatToUInt64(val: f64) u64 {
    if (std.math.isNan(val) or val <= 0.0) return 0;
    if (val >= @as(f64, @floatFromInt(std.math.maxInt(u64)))) return std.math.maxInt(u64);
    return @intFromFloat(val);
}

test "staticShuffleLowering patterns" {
    const identity_mask = [16]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    try std.testing.expectEqual(@as(?ShufflePattern, .identity), staticShuffleLowering(identity_mask));

    const reverse_mask = [16]u8{ 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0 };
    try std.testing.expectEqual(@as(?ShufflePattern, .reverse), staticShuffleLowering(reverse_mask));

    const splat_mask = [16]u8{ 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3 };
    try std.testing.expectEqual(@as(?ShufflePattern, .splat), staticShuffleLowering(splat_mask));

    const zero_mask = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectEqual(@as(?ShufflePattern, .zero), staticShuffleLowering(zero_mask));

    const arbitrary = [16]u8{ 1, 3, 5, 7, 9, 11, 13, 15, 0, 2, 4, 6, 8, 10, 12, 14 };
    try std.testing.expectEqual(@as(?ShufflePattern, null), staticShuffleLowering(arbitrary));
}

test "non-trapping float to int" {
    try std.testing.expectEqual(@as(i32, 0), lowerNonTrappingFloatToInt32(std.math.nan(f32)));
    try std.testing.expectEqual(std.math.maxInt(i32), lowerNonTrappingFloatToInt32(1e20));
    try std.testing.expectEqual(std.math.minInt(i32), lowerNonTrappingFloatToInt32(-1e20));
    try std.testing.expectEqual(@as(i32, 42), lowerNonTrappingFloatToInt32(42.9));
}

test "isUniformSplat" {
    const all_ff: u128 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF;
    try std.testing.expect(isUniformSplat(all_ff, 1));

    const splat32: u128 = 0x0000000100000001_00000001_00000001;
    try std.testing.expect(isUniformSplat(splat32, 4));

    const mixed: u128 = 0x0102030401020304_0102030401020305;
    try std.testing.expect(!isUniformSplat(mixed, 4));
}

test "isUniformSplat covers every legitimate lane width" {
    // Width 1: all sixteen bytes equal.
    try std.testing.expect(isUniformSplat(0xABAB_ABAB_ABAB_ABAB_ABAB_ABAB_ABAB_ABAB, 1));
    try std.testing.expect(!isUniformSplat(0xABAB_ABAB_ABAB_ABAB_ABAB_ABAB_ABAB_ABAC, 1));

    // Width 2: eight equal 16-bit lanes.
    try std.testing.expect(isUniformSplat(0xBEEF_BEEF_BEEF_BEEF_BEEF_BEEF_BEEF_BEEF, 2));
    try std.testing.expect(!isUniformSplat(0xBEEF_BEEF_BEEF_BEEF_BEEF_BEEF_BEEF_BEEE, 2));

    // Width 4: four equal 32-bit lanes.
    try std.testing.expect(isUniformSplat(0xDEAD_BEEF_DEAD_BEEF_DEAD_BEEF_DEAD_BEEF, 4));
    try std.testing.expect(!isUniformSplat(0xDEAD_BEEF_DEAD_BEEF_DEAD_BEEF_DEAD_BEEE, 4));

    // Width 8: two equal 64-bit lanes.
    try std.testing.expect(isUniformSplat(0x0123_4567_89AB_CDEF_0123_4567_89AB_CDEF, 8));
    try std.testing.expect(!isUniformSplat(0x0123_4567_89AB_CDEF_0123_4567_89AB_CDEE, 8));

    // Width 16: a single full-width lane is trivially uniform. This is the
    // width whose bit count (128) does not fit the u7 shift-amount type.
    try std.testing.expect(isUniformSplat(0x0123_4567_89AB_CDEF_FEDC_BA98_7654_3210, 16));
    try std.testing.expect(isUniformSplat(0, 16));
    try std.testing.expect(isUniformSplat(std.math.maxInt(u128), 16));

    // Widths that do not divide the 128-bit vector are rejected.
    try std.testing.expect(!isUniformSplat(0, 0));
    try std.testing.expect(!isUniformSplat(0, 3));
    try std.testing.expect(!isUniformSplat(0, 32));
}

test "autoSuperVectorize records opportunities with fitting block ids" {
    const allocator = std.testing.allocator;
    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var blk = ir.BasicBlock.init(allocator, 0);
    // Four independent i32.and instructions form a vectorizable scalar chain.
    const dsts = [4]u16{ 10, 11, 12, 13 };
    const srcs = [4][2]u16{ .{ 1, 2 }, .{ 3, 4 }, .{ 5, 6 }, .{ 7, 8 } };
    for (0..4) |k| {
        try blk.instructions.append(.{
            .op = .i32_and,
            .dst = .{ .vreg = dsts[k] },
            .src1 = .{ .vreg = srcs[k][0] },
            .src2 = .{ .vreg = srcs[k][1] },
        });
    }
    try cfg.blocks.append(blk);

    var opportunities = std.ArrayList(VectorizationOpportunity).empty;
    defer opportunities.deinit(allocator);

    const vectorized = autoSuperVectorize(&cfg, &opportunities);
    try std.testing.expectEqual(@as(usize, 1), vectorized);
    try std.testing.expectEqual(@as(usize, 1), opportunities.items.len);
    try std.testing.expectEqual(@as(u32, 0), opportunities.items[0].block_id);
    try std.testing.expectEqual(@as(u32, 4), opportunities.items[0].scalar_chain_len);
    try std.testing.expectEqual(IrOpcode.simd_v128_and, cfg.blocks.items[0].instructions.items[0].op);
}

test "uniformSplatLaneWidth reaches the full-width lane" {
    // Not uniform at widths 1, 2, 4 or 8, so the scan must reach width 16
    // instead of failing on the shift amount.
    const scattered: u128 = 0x0102_0304_0506_0708_090A_0B0C_0D0E_0F10;
    try std.testing.expectEqual(@as(?u32, 16), uniformSplatLaneWidth(scattered));

    // Equal 64-bit halves: the smallest uniform width is 8.
    const halves: u128 = 0x0102_0304_0506_0708_0102_0304_0506_0708;
    try std.testing.expectEqual(@as(?u32, 8), uniformSplatLaneWidth(halves));
}
