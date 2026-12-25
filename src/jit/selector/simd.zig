const bounds_check = @import("../../vm/bounds_check.zig");
const jit = @import("../../jit_impl.zig");
const ArrayList = jit.ArrayList;
const IrInstr = jit.IrInstr;
const ControlFlowGraph = jit.ControlFlowGraph;

const scalar = @import("scalar.zig");
const x64_mem = @import("x64_mem.zig");
const mach = @import("mach.zig");
const simd_opt = @import("../simd_opt.zig");
const X64Reg = scalar.X64Reg;
const MachInstr = scalar.MachInstr;
const MachInstrKind = scalar.MachInstrKind;
const IrOtherTag = mach.IrOtherTag;
const resolveReg = scalar.resolveReg;
const resolveRegGeneric = scalar.resolveRegGeneric;

fn v128BinopToXmmKind(instr: IrInstr) ?struct { kind: MachInstrKind, lane_bits: u8 } {
    return switch (instr.op) {
        .simd_i8x16_add => .{ .kind = .v128_add, .lane_bits = 8 },
        .simd_v128_and => .{ .kind = .v128_and_xmm, .lane_bits = 0 },
        .simd_v128_or => .{ .kind = .v128_or_xmm, .lane_bits = 0 },
        .simd_v128_xor => .{ .kind = .v128_xor_xmm, .lane_bits = 0 },
        .other => switch (instr.alignment) {
            IrOtherTag.simd_i16x8_add => .{ .kind = .v128_add, .lane_bits = 16 },
            IrOtherTag.simd_i32x4_add => .{ .kind = .v128_add, .lane_bits = 32 },
            IrOtherTag.simd_i64x2_add => .{ .kind = .v128_add, .lane_bits = 64 },
            IrOtherTag.simd_i16x8_sub => .{ .kind = .v128_sub, .lane_bits = 16 },
            IrOtherTag.simd_i32x4_sub => .{ .kind = .v128_sub, .lane_bits = 32 },
            IrOtherTag.simd_i64x2_sub => .{ .kind = .v128_sub, .lane_bits = 64 },
            else => null,
        },
        else => null,
    };
}

fn isVregUsedAfter(items: []const IrInstr, vr: u16) bool {
    for (items) |ins| {
        if (ins.src1 == .vreg and ins.src1.vreg == vr) return true;
        if (ins.src2 == .vreg and ins.src2.vreg == vr) return true;
        if (ins.extra == @as(u64, vr) and switch (ins.op) {
            .select, .atomic_wait32, .memory_copy, .memory_fill, .f32_fma, .f64_fma, .simd_f32x4_fma, .array_set, .gc_array_set => true,
            else => false,
        }) return true;
    }
    return false;
}

/// Lowers f32x4.mul + f32x4.add pairs to packed FMA3 and chains of 2+ consecutive v128 arithmetic/bitwise ops in XMM registers.
pub fn trySelectSimdXmmChain(
    items: []const IrInstr,
    idx: usize,
    reg_map: []const u8,
    output: *ArrayList(MachInstr),
) !?usize {
    if (idx + 1 < items.len and
        items[idx].op == .other and items[idx].alignment == simd_opt.simd_f32x4_mul_tag and
        items[idx + 1].op == .other and items[idx + 1].alignment == simd_opt.simd_f32x4_add_tag and
        items[idx].dst == .vreg)
    {
        const mul_dst = items[idx].dst.vreg;
        if (!isVregUsedAfter(items[idx + 2 ..], mul_dst)) {
            const next_ins = items[idx + 1];
            const c_op: ?jit.IrOperand = if (next_ins.src1 == .vreg and next_ins.src1.vreg == mul_dst)
                next_ins.src2
            else if (next_ins.src2 == .vreg and next_ins.src2.vreg == mul_dst)
                next_ins.src1
            else
                null;
            if (c_op) |c| {
                if (c == .vreg and c.vreg != mul_dst) {
                    try output.append(.{
                        .kind = .relaxed_fma_helper,
                        .rd = resolveReg(next_ins.dst, reg_map),
                        .rn = resolveReg(items[idx].src1, reg_map),
                        .rm = resolveReg(items[idx].src2, reg_map),
                        .imm = resolveReg(c, reg_map),
                        .has_index = true,
                        .op_size = 128,
                    });
                    return 2;
                }
            }
        }
    }

    const first_info = v128BinopToXmmKind(items[idx]) orelse return null;
    if (items[idx].dst != .vreg or items[idx].src1 != .vreg or items[idx].src2 != .vreg) return null;
    if (idx + 1 >= items.len) return null;

    var chain_len: usize = 1;
    var cur_dst = items[idx].dst.vreg;
    while (idx + chain_len < items.len) {
        const next_ins = items[idx + chain_len];
        _ = v128BinopToXmmKind(next_ins) orelse break;
        if (next_ins.dst != .vreg or next_ins.src1 != .vreg or next_ins.src2 != .vreg) break;
        if (next_ins.src1.vreg != cur_dst) break;
        if (next_ins.src2.vreg == cur_dst) break;
        if (isVregUsedAfter(items[idx + chain_len + 1 ..], cur_dst)) break;
        cur_dst = next_ins.dst.vreg;
        chain_len += 1;
    }
    if (chain_len < 2) return null;

    try output.append(.{ .kind = .v128_load_xmm, .rd = 0, .rn = resolveReg(items[idx].src1, reg_map) });
    try output.append(.{ .kind = .v128_load_xmm, .rd = 1, .rn = resolveReg(items[idx].src2, reg_map) });
    try output.append(.{ .kind = first_info.kind, .rd = 0, .rn = 1, .op_size = first_info.lane_bits });

    var k: usize = 1;
    while (k < chain_len) : (k += 1) {
        const op_ins = items[idx + k];
        const info = v128BinopToXmmKind(op_ins).?;
        try output.append(.{ .kind = .v128_load_xmm, .rd = 1, .rn = resolveReg(op_ins.src2, reg_map) });
        try output.append(.{ .kind = info.kind, .rd = 0, .rn = 1, .op_size = info.lane_bits });
    }

    const last_dst = resolveReg(items[idx + chain_len - 1].dst, reg_map);
    try output.append(.{ .kind = .v128_store_pool_xmm, .rd = last_dst, .rn = 0 });
    return chain_len;
}

pub fn selectSimdAndAtomicWaitX64(
    instr: IrInstr,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    num_locals: u32,
    offset_rcx: i32,
    temp_label_counter: *u32,
    output: *ArrayList(MachInstr),
) !bool {
    // The two scalar-shaped cases read their first operand through
    // the destination scratch: the v128 load's address and the
    // trunc_sat source. (A spilled v128 operand never reaches this
    // point; the selector refuses the function before selection.)
    if (instr.op == .simd_v128_load) {
        try x64_mem.loadSpilledInto(output, instr.src1, reg_map, num_locals, x64_mem.DST_SCRATCH);
    }
    if (instr.op == .other and instr.alignment == IrOtherTag.trunc_sat) {
        try x64_mem.loadSpilledInto(output, instr.src1, reg_map, num_locals, x64_mem.DST_SCRATCH);
    }
    const handled = try selectSimdAndAtomicWaitX64Body(instr, cfg, reg_map, num_locals, offset_rcx, temp_label_counter, output);
    if (handled) {
        try x64_mem.storeIfSpilledX64(output, instr.dst, reg_map, num_locals, x64_mem.DST_SCRATCH);
    }
    return handled;
}

fn selectSimdAndAtomicWaitX64Body(
    instr: IrInstr,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    num_locals: u32,
    offset_rcx: i32,
    temp_label_counter: *u32,
    output: *ArrayList(MachInstr),
) !bool {
    switch (instr.op) {
        .simd_v128_load => {
            const mem_offs = mach.memoryContextOffsets(instr.mem_idx) orelse return false;
            const dst = resolveReg(instr.dst, reg_map);
            const is_imm_base = (instr.src1 != .vreg);
            if (is_imm_base) {
                const imm_val: i64 = switch (instr.src1) {
                    .imm_i32 => |v| v,
                    .imm_i64 => |v| v,
                    else => 0,
                };
                try output.append(.{
                    .kind = if (cfg.is_mem64) .mov_imm64 else .mov_imm,
                    .rd = @backingInt(X64Reg.r10),
                    .imm = imm_val,
                    .op_size = if (cfg.is_mem64) 64 else 32,
                });
            }
            const base = if (is_imm_base) @backingInt(X64Reg.r10) else resolveReg(instr.src1, reg_map);
            const offset = instr.extra;

            try output.append(.{
                .kind = .load_mem,
                .rd = @backingInt(X64Reg.r11),
                .rn = @backingInt(X64Reg.rbp),
                .mem_offset = offset_rcx,
                .op_size = 64,
            });

            const effective_index = @backingInt(X64Reg.r10);
            if (base != effective_index) {
                try output.append(.{
                    .kind = .mov_reg,
                    .rd = effective_index,
                    .rn = base,
                    .op_size = if (cfg.is_mem64) 64 else 32,
                });
            } else if (!cfg.is_mem64) {
                try output.append(.{
                    .kind = .mov_reg,
                    .rd = effective_index,
                    .rn = effective_index,
                    .op_size = 32,
                });
            }

            if (!instr.skip_bounds_check) {
                const access_size: u64 = 16;
                const total_constant_opt = @import("std").math.add(u64, offset, access_size) catch null;
                const force_software_check = (total_constant_opt == null) or (total_constant_opt.? > 2 * 1024 * 1024 * 1024) or cfg.is_mem64;

                if (bounds_check.getMode() == .software_explicit or force_software_check) {
                    const oob_label = temp_label_counter.*;
                    temp_label_counter.* += 1;
                    const done_label = temp_label_counter.*;
                    temp_label_counter.* += 1;

                    if (total_constant_opt == null or total_constant_opt.? > @import("std").math.maxInt(i64)) {
                        try output.append(.{
                            .kind = .jmp,
                            .jump_target = oob_label,
                        });
                    } else {
                        const total_constant = total_constant_opt.?;
                        try output.append(.{
                            .kind = .load_mem,
                            .rd = @backingInt(X64Reg.r9),
                            .rn = @backingInt(X64Reg.r11),
                            .mem_offset = mem_offs.size_off,
                            .op_size = 64,
                        });

                        try output.append(.{
                            .kind = .cmp_imm,
                            .rd = @backingInt(X64Reg.r9),
                            .imm = @intCast(total_constant),
                            .op_size = 64,
                        });

                        try output.append(.{
                            .kind = .jcc,
                            .jump_target = oob_label,
                            .imm = 0x82, // JB: trap unconditionally if memory_size < offset + 16
                        });

                        try output.append(.{
                            .kind = .sub_imm,
                            .rd = @backingInt(X64Reg.r9),
                            .imm = @intCast(total_constant),
                            .op_size = 64,
                        });

                        try output.append(.{
                            .kind = .cmp_reg,
                            .rd = effective_index,
                            .rm = @backingInt(X64Reg.r9),
                            .op_size = 64,
                        });

                        try output.append(.{
                            .kind = .jcc,
                            .jump_target = oob_label,
                            .imm = 0x87, // JA: trap if index > memory_size - (offset + 16)
                        });

                        try output.append(.{
                            .kind = .jmp,
                            .jump_target = done_label,
                        });
                    }

                    try output.append(.{
                        .kind = .label,
                        .jump_target = oob_label,
                    });

                    try output.append(.{
                        .kind = .oob_trap,
                    });

                    try output.append(.{
                        .kind = .label,
                        .jump_target = done_label,
                    });
                }

                // Spectre v1 / Memory64 protection for SIMD
                if (cfg.spectre_mitigation or cfg.is_mem64) {
                    try output.append(.{
                        .kind = .load_mem,
                        .rd = @backingInt(X64Reg.r9),
                        .rn = @backingInt(X64Reg.r11),
                        .mem_offset = mem_offs.size_off,
                        .op_size = 64,
                    });
                    if (total_constant_opt) |tc| {
                        if (tc > 1 and tc - 1 <= @import("std").math.maxInt(i32)) {
                            try output.append(.{
                                .kind = .sub_imm,
                                .rd = @backingInt(X64Reg.r9),
                                .imm = @intCast(tc - 1),
                                .op_size = 64,
                            });
                        }
                    }
                    try output.append(.{
                        .kind = .cmp_reg,
                        .rd = effective_index,
                        .rm = @backingInt(X64Reg.r9),
                        .op_size = 64,
                    });
                    try output.append(.{
                        .kind = .sbb_reg,
                        .rd = @backingInt(X64Reg.r9),
                        .rm = @backingInt(X64Reg.r9),
                        .op_size = 64,
                    });
                    try output.append(.{
                        .kind = .and_reg,
                        .rd = effective_index,
                        .rm = @backingInt(X64Reg.r9),
                        .op_size = 64,
                    });
                    try output.append(.{
                        .kind = .lfence,
                    });
                }
            }

            if (offset > @import("std").math.maxInt(i32)) return false;

            try output.append(.{
                .kind = .simd_v128_load_helper,
                .rd = dst,
                .rn = effective_index,
                .imm = @intCast(offset),
                .op_size = @intCast(instr.mem_idx),
            });
            return true;
        },
        .simd_v128_const => {
            const dst = resolveReg(instr.dst, reg_map);
            try output.append(.{
                .kind = .simd_v128_const_helper,
                .rd = dst,
                .imm = @intCast(instr.extra),
            });
            return true;
        },
        .simd_i8x16_add => {
            const dst = resolveReg(instr.dst, reg_map);
            const a = resolveReg(instr.src1, reg_map);
            const b = resolveReg(instr.src2, reg_map);
            try output.append(.{
                .kind = .simd_i8x16_add_helper,
                .rd = dst,
                .rn = a,
                .rm = b,
            });
            return true;
        },
        .simd_v128_and => {
            const dst = resolveReg(instr.dst, reg_map);
            const a = resolveReg(instr.src1, reg_map);
            const b = resolveReg(instr.src2, reg_map);
            try output.append(.{
                .kind = .simd_v128_and_helper,
                .rd = dst,
                .rn = a,
                .rm = b,
            });
            return true;
        },
        .simd_v128_or => {
            const dst = resolveReg(instr.dst, reg_map);
            const a = resolveReg(instr.src1, reg_map);
            const b = resolveReg(instr.src2, reg_map);
            try output.append(.{
                .kind = .simd_v128_or_helper,
                .rd = dst,
                .rn = a,
                .rm = b,
            });
            return true;
        },
        .simd_v128_xor => {
            const dst = resolveReg(instr.dst, reg_map);
            const a = resolveReg(instr.src1, reg_map);
            const b = resolveReg(instr.src2, reg_map);
            try output.append(.{
                .kind = .simd_v128_xor_helper,
                .rd = dst,
                .rn = a,
                .rm = b,
            });
            return true;
        },
        .simd_v128_not => {
            const dst = resolveReg(instr.dst, reg_map);
            const a = resolveReg(instr.src1, reg_map);
            try output.append(.{
                .kind = .simd_v128_not_helper,
                .rd = dst,
                .rn = a,
            });
            return true;
        },
        .simd_f32x4_fma => {
            const dst = resolveReg(instr.dst, reg_map);
            const a = resolveReg(instr.src1, reg_map);
            const b = resolveReg(instr.src2, reg_map);
            const c = resolveReg(.{ .vreg = @intCast(instr.extra) }, reg_map);
            try output.append(.{
                .kind = .relaxed_fma_helper,
                .rd = dst,
                .rn = a,
                .rm = b,
                .imm = c,
                .has_index = true,
                .op_size = 128,
            });
            return true;
        },
        .avx512_vpternlogd => {
            const dst = resolveReg(instr.dst, reg_map);
            const a = resolveReg(instr.src1, reg_map);
            const b = resolveReg(instr.src2, reg_map);
            const has_c = instr.alignment > 0;
            const c = if (has_c) resolveReg(.{ .vreg = @intCast(instr.alignment - 1) }, reg_map) else 0;
            try output.append(.{
                .kind = .avx512_vpternlogd_helper,
                .rd = dst,
                .rn = a,
                .rm = b,
                .op_size = c,
                .has_index = has_c,
                .imm = @intCast(instr.extra & 0xFF),
            });
            return true;
        },
        .avx512_vpopcntdq => {
            const dst = resolveReg(instr.dst, reg_map);
            const a = resolveReg(instr.src1, reg_map);
            const op_sz: u8 = if (instr.extra == 128) 128 else if (instr.extra == 64) 64 else 32;
            try output.append(.{
                .kind = .avx512_vpopcntdq_helper,
                .rd = dst,
                .rn = a,
                .op_size = op_sz,
                .imm = @intCast(instr.alignment),
            });
            return true;
        },
        .avx512_vpmaddwd => {
            const dst = resolveReg(instr.dst, reg_map);
            const a = resolveReg(instr.src1, reg_map);
            const b = resolveReg(instr.src2, reg_map);
            try output.append(.{
                .kind = .avx512_vpmaddwd_helper,
                .rd = dst,
                .rn = a,
                .rm = b,
            });
            return true;
        },
        .atomic_notify => {
            if (instr.src1 == .imm_i32) {
                try output.append(.{
                    .kind = .mov_imm,
                    .rd = @backingInt(X64Reg.r9),
                    .imm = instr.src1.imm_i32,
                    .op_size = 32,
                });
            } else if (instr.src1 == .imm_i64) {
                try output.append(.{
                    .kind = .mov_imm64,
                    .rd = @backingInt(X64Reg.r9),
                    .imm = instr.src1.imm_i64,
                    .op_size = 64,
                });
            }

            if (instr.src2 == .imm_i32) {
                try output.append(.{
                    .kind = .mov_imm,
                    .rd = @backingInt(X64Reg.r10),
                    .imm = instr.src2.imm_i32,
                    .op_size = 32,
                });
            } else if (instr.src2 == .imm_i64) {
                try output.append(.{
                    .kind = .mov_imm64,
                    .rd = @backingInt(X64Reg.r10),
                    .imm = instr.src2.imm_i64,
                    .op_size = 64,
                });
            }

            try x64_mem.loadSpilledInto(output, instr.src1, reg_map, num_locals, x64_mem.DST_SCRATCH);
            try x64_mem.loadSpilledInto(output, instr.src2, reg_map, num_locals, x64_mem.SRC1_SCRATCH);
            const dst = resolveReg(instr.dst, reg_map);
            const address = if (x64_mem.operandSpilled(instr.src1, reg_map)) x64_mem.DST_SCRATCH else resolveRegGeneric(instr.src1, reg_map, @backingInt(X64Reg.r9));
            const count = if (x64_mem.operandSpilled(instr.src2, reg_map)) x64_mem.SRC1_SCRATCH else resolveRegGeneric(instr.src2, reg_map, @backingInt(X64Reg.r10));
            try output.append(.{
                .kind = .atomic_notify_helper,
                .rd = dst,
                .rn = address,
                .rm = count,
                .imm = @intCast(instr.extra),
            });
            return true;
        },
        .atomic_wait32 => {
            if (instr.src1 == .imm_i32) {
                try output.append(.{
                    .kind = .mov_imm,
                    .rd = @backingInt(X64Reg.r9),
                    .imm = instr.src1.imm_i32,
                    .op_size = 32,
                });
            } else if (instr.src1 == .imm_i64) {
                try output.append(.{
                    .kind = .mov_imm64,
                    .rd = @backingInt(X64Reg.r9),
                    .imm = instr.src1.imm_i64,
                    .op_size = 64,
                });
            }

            if (instr.src2 == .imm_i32) {
                try output.append(.{
                    .kind = .mov_imm,
                    .rd = @backingInt(X64Reg.r10),
                    .imm = instr.src2.imm_i32,
                    .op_size = 32,
                });
            } else if (instr.src2 == .imm_i64) {
                try output.append(.{
                    .kind = .mov_imm64,
                    .rd = @backingInt(X64Reg.r10),
                    .imm = instr.src2.imm_i64,
                    .op_size = 64,
                });
            }

            try x64_mem.loadSpilledInto(output, instr.src1, reg_map, num_locals, x64_mem.DST_SCRATCH);
            try x64_mem.loadSpilledInto(output, instr.src2, reg_map, num_locals, x64_mem.SRC1_SCRATCH);
            if (instr.extra <= @import("std").math.maxInt(u16)) {
                try x64_mem.loadSpilledVregInto(output, @intCast(instr.extra), reg_map, num_locals, x64_mem.SRC2_SCRATCH);
            }
            const dst = resolveReg(instr.dst, reg_map);
            const address = if (x64_mem.operandSpilled(instr.src1, reg_map)) x64_mem.DST_SCRATCH else resolveRegGeneric(instr.src1, reg_map, @backingInt(X64Reg.r9));
            const expected = if (x64_mem.operandSpilled(instr.src2, reg_map)) x64_mem.SRC1_SCRATCH else resolveRegGeneric(instr.src2, reg_map, @backingInt(X64Reg.r10));
            const timeout = if (instr.extra <= @import("std").math.maxInt(u16) and x64_mem.vregSpilled(@intCast(instr.extra), reg_map))
                x64_mem.SRC2_SCRATCH
            else
                resolveReg(.{ .vreg = @intCast(instr.extra) }, reg_map);
            try output.append(.{
                .kind = .atomic_wait32_helper,
                .rd = dst,
                .rn = address,
                .rm = expected,
                .op_size = timeout,
                .imm = instr.alignment,
            });
            return true;
        },
        .other => {
            if (instr.alignment == IrOtherTag.trunc_sat and instr.extra <= 7) {
                const kind_u8: u8 = @intCast(instr.extra);
                const src_f64 = (kind_u8 == 2 or kind_u8 == 3 or kind_u8 == 6 or kind_u8 == 7);
                var rn = resolveReg(instr.src1, reg_map);
                if (instr.src1 != .vreg) {
                    rn = @backingInt(X64Reg.r10);
                    const imm_bits: i64 = switch (instr.src1) {
                        .imm_f32 => |f| @as(i64, @as(u32, @bitCast(f))),
                        .imm_f64 => |f| @bitCast(f),
                        .imm_i32 => |v| v,
                        .imm_i64 => |v| v,
                        else => 0,
                    };
                    try output.append(.{
                        .kind = if (src_f64) .mov_imm64 else .mov_imm,
                        .rd = rn,
                        .imm = imm_bits,
                        .op_size = if (src_f64) 64 else 32,
                    });
                }
                const dst = resolveReg(instr.dst, reg_map);
                try output.append(.{
                    .kind = .trunc_sat_op,
                    .rd = dst,
                    .rn = rn,
                    .imm = kind_u8,
                });
                return true;
            }
            if (instr.alignment == IrOtherTag.simd_i8x16_shuffle) {
                try output.append(.{
                    .kind = .simd_i8x16_shuffle_helper,
                    .rd = resolveReg(instr.dst, reg_map),
                    .rn = resolveReg(instr.src1, reg_map),
                    .rm = resolveReg(instr.src2, reg_map),
                    .imm = @intCast(instr.extra),
                });
                return true;
            }
            const helper_kind: MachInstrKind = switch (instr.alignment) {
                IrOtherTag.simd_i16x8_add => .simd_i16x8_add_helper,
                IrOtherTag.simd_i16x8_sub => .simd_i16x8_sub_helper,
                IrOtherTag.simd_i32x4_add => .simd_i32x4_add_helper,
                IrOtherTag.simd_i32x4_sub => .simd_i32x4_sub_helper,
                IrOtherTag.simd_i64x2_add => .simd_i64x2_add_helper,
                IrOtherTag.simd_i64x2_sub => .simd_i64x2_sub_helper,
                IrOtherTag.simd_i32x4_dot_i8x16_s => .simd_i32x4_dot_i8x16_s_helper,
                IrOtherTag.simd_i32x4_dot_i8x16_u => .simd_i32x4_dot_i8x16_u_helper,
                else => return false,
            };
            var mach_instr: MachInstr = .{
                .kind = helper_kind,
                .rd = resolveReg(instr.dst, reg_map),
                .rn = resolveReg(instr.src1, reg_map),
                .rm = resolveReg(instr.src2, reg_map),
            };
            if (helper_kind == .simd_i32x4_dot_i8x16_u_helper and instr.arg_len > 0) {
                // The add form's accumulator register rides the
                // same channel the emitter already reads.
                mach_instr.has_index = true;
                mach_instr.op_size = resolveReg(.{ .vreg = cfg.extra_args.items[instr.arg_start] }, reg_map);
            }
            try output.append(mach_instr);
            return true;
        },
        else => return false,
    }
}

pub fn promoteRelaxedSimdToNative(cfg: *ControlFlowGraph) usize {
    const cpu = @import("../../vm/cpu.zig");
    const has_fma = cpu.hasFeature(.fma);
    const has_neon = cpu.hasFeature(.neon);
    if (!has_fma and !has_neon) {
        return simd_opt.performAvx512Vectorization(cfg);
    }
    return simd_opt.optimizeSimdCfg(cfg);
}
