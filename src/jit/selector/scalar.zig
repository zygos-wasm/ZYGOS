const std = @import("std");
const jit = @import("../../jit_impl.zig");
const ArrayList = jit.ArrayList;
const IrOperand = jit.IrOperand;
const IrInstr = jit.IrInstr;

pub const mach = @import("mach.zig");
pub const x64_mem = @import("x64_mem.zig");
pub const JIT_SCRATCH_REG_1 = mach.JIT_SCRATCH_REG_1;
pub const JIT_SCRATCH_REG_2 = mach.JIT_SCRATCH_REG_2;
pub const JIT_SCRATCH_REG_3 = X64Reg.r9;
pub const X64Reg = mach.X64Reg;
pub const Arm64Reg = mach.Arm64Reg;
pub const MachInstr = mach.MachInstr;
pub const MachInstrKind = mach.MachInstrKind;
pub const isSameOperand = mach.isSameOperand;
pub const resolveRegGeneric = mach.resolveRegGeneric;

/// Resolves a destination operand. A spilled vreg resolves to the
/// destination scratch r9; the selector loads spilled sources into
/// their scratches before the instruction and stores r9 back into
/// the destination's slot after it (see x64_mem.zig).
pub fn resolveReg(operand: IrOperand, reg_map: []const u8) u8 {
    const raw = mach.resolveReg(operand, reg_map);
    return if (x64_mem.isSpillTag(raw)) x64_mem.DST_SCRATCH else raw;
}

pub fn resolveSrc1Reg(operand: IrOperand, reg_map: []const u8) u8 {
    return switch (operand) {
        .vreg => |v| if (v < reg_map.len and !x64_mem.isSpillTag(reg_map[v])) reg_map[v] else @backingInt(X64Reg.r10),
        else => @backingInt(X64Reg.r10),
    };
}

pub fn resolveSrc2Reg(operand: IrOperand, reg_map: []const u8) u8 {
    return switch (operand) {
        .vreg => |v| if (v < reg_map.len and !x64_mem.isSpillTag(reg_map[v])) reg_map[v] else @backingInt(X64Reg.r11),
        else => @backingInt(X64Reg.r11),
    };
}

fn emitTwoOpX64(
    output: *ArrayList(MachInstr),
    kind: MachInstrKind,
    dst: u8,
    rn: u8,
    rm: u8,
    op_size: u8,
) !void {
    var actual_rm = rm;
    if (dst == actual_rm and dst != rn) {
        const scratch = @backingInt(JIT_SCRATCH_REG_3);
        try output.append(.{ .kind = .mov_reg, .rd = scratch, .rn = actual_rm, .op_size = op_size });
        actual_rm = scratch;
    }
    if (dst != rn) {
        try output.append(.{ .kind = .mov_reg, .rd = dst, .rn = rn, .op_size = op_size });
    }
    try output.append(.{ .kind = kind, .rd = dst, .rn = dst, .rm = actual_rm, .op_size = op_size });
}

/// Fuses comparison followed by branch_if into a direct native Jcc instruction.
pub fn tryFuseBranchX64(
    instr: IrInstr,
    next_instr: IrInstr,
    reg_map: []const u8,
    num_locals: u32,
    output: *ArrayList(MachInstr),
) !bool {
    if (next_instr.op != .branch_if or !isSameOperand(instr.dst, next_instr.src1)) {
        return false;
    }

    // A spilled comparison result has no register home: keep the
    // unfused path, which materializes it through its slot.
    if (x64_mem.operandSpilled(instr.dst, reg_map)) return false;
    try x64_mem.loadSpilledInto(output, instr.src1, reg_map, num_locals, x64_mem.SRC1_SCRATCH);
    try x64_mem.loadSpilledInto(output, instr.src2, reg_map, num_locals, x64_mem.SRC2_SCRATCH);

    // Only fuse when operands are already in registers (or handle immediates cleanly after checks)
    if (instr.src1 != .vreg and instr.src1 != .imm_i32 and instr.src1 != .imm_i64) return false;
    if (instr.op != .i32_eqz and instr.op != .i64_eqz and
        instr.src2 != .vreg and instr.src2 != .imm_i32 and instr.src2 != .imm_i64) return false;

    const is_float_cmp = switch (instr.op) {
        .f32_lt, .f32_gt, .f32_le, .f32_ge, .f64_lt, .f64_gt, .f64_le, .f64_ge => true,
        else => false,
    };
    if (is_float_cmp and (instr.src1 != .vreg or instr.src2 != .vreg)) return false;

    var fused_jcc_imm: ?i64 = null;
    switch (instr.op) {
        .i32_eqz => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            try output.append(.{ .kind = .cmp_imm, .rd = rn, .imm = 0, .op_size = 32 });
            fused_jcc_imm = 0x84; // JZ / JE
        },
        .i32_eq => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 32 });
            fused_jcc_imm = 0x84; // JE
        },
        .i32_ne => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 32 });
            fused_jcc_imm = 0x85; // JNE
        },
        .i32_lt_s => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 32 });
            fused_jcc_imm = 0x8C; // JL
        },
        .i32_gt_s => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 32 });
            fused_jcc_imm = 0x8F; // JG
        },
        .i32_le_s => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 32 });
            fused_jcc_imm = 0x8E; // JLE
        },
        .i32_ge_s => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 32 });
            fused_jcc_imm = 0x8D; // JGE
        },
        .i32_lt_u => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 32 });
            fused_jcc_imm = 0x82; // JB
        },
        .i32_gt_u => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 32 });
            fused_jcc_imm = 0x87; // JA
        },
        .i32_le_u => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 32 });
            fused_jcc_imm = 0x86; // JBE
        },
        .i32_ge_u => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 32 });
            fused_jcc_imm = 0x83; // JAE
        },
        .i64_eqz => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            try output.append(.{ .kind = .cmp_imm, .rd = rn, .imm = 0, .op_size = 64 });
            fused_jcc_imm = 0x84; // JZ / JE
        },
        .i64_eq => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 64 });
            fused_jcc_imm = 0x84; // JE
        },
        .i64_ne => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 64 });
            fused_jcc_imm = 0x85; // JNE
        },
        .i64_lt_s => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 64 });
            fused_jcc_imm = 0x8C; // JL
        },
        .i64_gt_s => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 64 });
            fused_jcc_imm = 0x8F; // JG
        },
        .i64_le_s => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 64 });
            fused_jcc_imm = 0x8E; // JLE
        },
        .i64_ge_s => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 64 });
            fused_jcc_imm = 0x8D; // JGE
        },
        .i64_lt_u => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 64 });
            fused_jcc_imm = 0x82; // JB
        },
        .i64_gt_u => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 64 });
            fused_jcc_imm = 0x87; // JA
        },
        .i64_le_u => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 64 });
            fused_jcc_imm = 0x86; // JBE
        },
        .i64_ge_u => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = 64 });
            fused_jcc_imm = 0x83; // JAE
        },
        // Swap operands for lt/le so JA/JAE naturally evaluate false on NaN (PF=1, CF=1, ZF=1)
        .f32_lt, .f64_lt => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .ucomiss_reg, .rd = rm, .rm = rn, .op_size = if (instr.op == .f32_lt) 32 else 64 });
            fused_jcc_imm = 0x87; // JA on swapped operands (b > a => a < b)
        },
        .f32_gt, .f64_gt => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .ucomiss_reg, .rd = rn, .rm = rm, .op_size = if (instr.op == .f32_gt) 32 else 64 });
            fused_jcc_imm = 0x87; // JA
        },
        .f32_le, .f64_le => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .ucomiss_reg, .rd = rm, .rm = rn, .op_size = if (instr.op == .f32_le) 32 else 64 });
            fused_jcc_imm = 0x83; // JAE on swapped operands (b >= a => a <= b)
        },
        .f32_ge, .f64_ge => {
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try output.append(.{ .kind = .ucomiss_reg, .rd = rn, .rm = rm, .op_size = if (instr.op == .f32_ge) 32 else 64 });
            fused_jcc_imm = 0x83; // JAE
        },
        else => {},
    }

    if (fused_jcc_imm) |jcc_imm| {
        const final_jcc = if (next_instr.invert_cond) (jcc_imm ^ 1) else jcc_imm;
        try output.append(.{ .kind = .jcc, .jump_target = @intCast(next_instr.extra), .imm = final_jcc });
        return true;
    }
    return false;
}

pub fn selectScalarX64(
    instr: IrInstr,
    reg_map: []const u8,
    num_locals: u32,
    output: *ArrayList(MachInstr),
) !bool {
    // Scalar FMA reads a third operand from `extra` and stages all
    // four values in registers for the helper; a spilled operand
    // keeps the honest deopt path instead.
    if (instr.op == .f32_fma or instr.op == .f64_fma) {
        if (x64_mem.operandSpilled(instr.dst, reg_map) or
            x64_mem.operandSpilled(instr.src1, reg_map) or
            x64_mem.operandSpilled(instr.src2, reg_map) or
            (instr.extra <= std.math.maxInt(u16) and x64_mem.vregSpilled(@intCast(instr.extra), reg_map)))
        {
            return false;
        }
    }
    try x64_mem.loadSpilledInto(output, instr.src1, reg_map, num_locals, x64_mem.SRC1_SCRATCH);
    try x64_mem.loadSpilledInto(output, instr.src2, reg_map, num_locals, x64_mem.SRC2_SCRATCH);
    // The select condition rides in `extra`; stage it in the
    // destination scratch before the body resolves its sources
    // (the body's own r9 use comes after the condition test).
    if (instr.op == .select and instr.extra <= std.math.maxInt(u16)) {
        try x64_mem.loadSpilledVregInto(output, @intCast(instr.extra), reg_map, num_locals, x64_mem.DST_SCRATCH);
    }
    const handled = try selectScalarX64Body(instr, reg_map, output);
    if (handled) {
        try x64_mem.storeIfSpilledX64(output, instr.dst, reg_map, num_locals, x64_mem.DST_SCRATCH);
    }
    return handled;
}

fn selectScalarX64Body(
    instr: IrInstr,
    reg_map: []const u8,
    output: *ArrayList(MachInstr),
) !bool {
    switch (instr.op) {
        .const_i32 => {
            const dst = resolveReg(instr.dst, reg_map);
            try output.append(.{
                .kind = .mov_imm,
                .rd = dst,
                .imm = instr.src1.imm_i32,
                .op_size = 32,
            });
            return true;
        },
        .const_i64, .ref_null => {
            const dst = resolveReg(instr.dst, reg_map);
            try output.append(.{
                .kind = .mov_imm64,
                .rd = dst,
                .imm = instr.src1.imm_i64,
                .op_size = 64,
            });
            return true;
        },
        .const_f32 => {
            const dst = resolveReg(instr.dst, reg_map);
            const bits: u32 = switch (instr.src1) {
                .imm_f32 => |f| @bitCast(f),
                .imm_i32 => |v| @bitCast(v),
                else => 0,
            };
            try output.append(.{
                .kind = .const_f32_gp,
                .rd = dst,
                .imm = @as(i64, bits),
                .op_size = 32,
            });
            return true;
        },
        .const_f64 => {
            const dst = resolveReg(instr.dst, reg_map);
            const bits: i64 = switch (instr.src1) {
                .imm_f64 => |f| @bitCast(f),
                .imm_i64 => |v| v,
                else => @bitCast(instr.extra),
            };
            try output.append(.{
                .kind = .const_f64_gp,
                .rd = dst,
                .imm = bits,
                .op_size = 64,
            });
            return true;
        },
        .mov => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            try output.append(.{ .kind = .mov_reg, .rd = dst, .rn = rn, .op_size = 64 });
            return true;
        },
        .load_local => {
            const dst = resolveReg(instr.dst, reg_map);
            const local_idx = instr.src1.local;
            const neg_off = -@as(i32, @intCast(try std.math.mul(u32, try std.math.add(u32, local_idx, 1), 8)));
            try output.append(.{
                .kind = .load_mem,
                .rd = dst,
                .rn = @backingInt(X64Reg.rbp),
                .mem_offset = neg_off,
                .op_size = 64,
            });
            return true;
        },
        .store_local => {
            const local_idx = instr.dst.local;
            const src = resolveSrc1Reg(instr.src1, reg_map);
            const neg_off = -@as(i32, @intCast(try std.math.mul(u32, try std.math.add(u32, local_idx, 1), 8)));
            try output.append(.{
                .kind = .store_mem,
                .rd = src,
                .rn = @backingInt(X64Reg.rbp),
                .mem_offset = neg_off,
                .op_size = 64,
            });
            return true;
        },
        .i32_add, .i64_add => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try emitTwoOpX64(output, .add_reg, dst, rn, rm, if (instr.op == .i32_add) 32 else 64);
            return true;
        },
        .i32_sub, .i64_sub => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try emitTwoOpX64(output, .sub_reg, dst, rn, rm, if (instr.op == .i32_sub) 32 else 64);
            return true;
        },
        .i32_mul, .i64_mul => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try emitTwoOpX64(output, .mul_reg, dst, rn, rm, if (instr.op == .i32_mul) 32 else 64);
            return true;
        },
        .i32_div_s, .i32_div_u, .i64_div_s, .i64_div_u, .i32_rem_s, .i32_rem_u, .i64_rem_s, .i64_rem_u => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            const is64 = (instr.op == .i64_div_s or instr.op == .i64_div_u or instr.op == .i64_rem_s or instr.op == .i64_rem_u);
            const is_signed = (instr.op == .i32_div_s or instr.op == .i64_div_s or instr.op == .i32_rem_s or instr.op == .i64_rem_s);
            const is_rem = (instr.op == .i32_rem_s or instr.op == .i32_rem_u or instr.op == .i64_rem_s or instr.op == .i64_rem_u);
            try output.append(.{
                .kind = if (is_signed) .div_s_reg else .div_u_reg,
                .rd = dst,
                .rn = rn,
                .rm = rm,
                .has_index = is_rem,
                .op_size = if (is64) 64 else 32,
            });
            return true;
        },
        .i32_and, .i64_and => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try emitTwoOpX64(output, .and_reg, dst, rn, rm, if (instr.op == .i32_and) 32 else 64);
            return true;
        },
        .i32_or, .i64_or => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try emitTwoOpX64(output, .or_reg, dst, rn, rm, if (instr.op == .i32_or) 32 else 64);
            return true;
        },
        .i32_xor, .i64_xor => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try emitTwoOpX64(output, .xor_reg, dst, rn, rm, if (instr.op == .i32_xor) 32 else 64);
            return true;
        },
        .i32_shl, .i64_shl => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try emitTwoOpX64(output, .shl_reg, dst, rn, rm, if (instr.op == .i32_shl) 32 else 64);
            return true;
        },
        .i32_shr_s, .i64_shr_s => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try emitTwoOpX64(output, .shr_s_reg, dst, rn, rm, if (instr.op == .i32_shr_s) 32 else 64);
            return true;
        },
        .i32_shr_u, .i64_shr_u => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try emitTwoOpX64(output, .shr_u_reg, dst, rn, rm, if (instr.op == .i32_shr_u) 32 else 64);
            return true;
        },
        .i32_rotl, .i64_rotl => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try emitTwoOpX64(output, .rotl_reg, dst, rn, rm, if (instr.op == .i32_rotl) 32 else 64);
            return true;
        },
        .i32_rotr, .i64_rotr => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            try emitTwoOpX64(output, .rotr_reg, dst, rn, rm, if (instr.op == .i32_rotr) 32 else 64);
            return true;
        },
        .i32_clz, .i64_clz => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            try output.append(.{ .kind = .clz_reg, .rd = dst, .rn = rn, .op_size = if (instr.op == .i32_clz) 32 else 64 });
            return true;
        },
        .i32_ctz, .i64_ctz => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            try output.append(.{ .kind = .ctz_reg, .rd = dst, .rn = rn, .op_size = if (instr.op == .i32_ctz) 32 else 64 });
            return true;
        },
        .i32_popcnt, .i64_popcnt => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            try output.append(.{ .kind = .popcnt_reg, .rd = dst, .rn = rn, .op_size = if (instr.op == .i32_popcnt) 32 else 64 });
            return true;
        },
        .i32_eqz, .i64_eqz => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            try output.append(.{ .kind = .cmp_imm, .rd = rn, .imm = 0, .op_size = if (instr.op == .i64_eqz) 64 else 32 });
            try output.append(.{ .kind = .sete, .rd = dst });
            return true;
        },
        .i32_eq,
        .i32_ne,
        .i32_lt_s,
        .i32_gt_s,
        .i32_le_s,
        .i32_ge_s,
        .i32_lt_u,
        .i32_gt_u,
        .i32_le_u,
        .i32_ge_u,
        .i64_eq,
        .i64_ne,
        .i64_lt_s,
        .i64_gt_s,
        .i64_le_s,
        .i64_ge_s,
        .i64_lt_u,
        .i64_gt_u,
        .i64_le_u,
        .i64_ge_u,
        => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            const is64 = switch (instr.op) {
                .i64_eq, .i64_ne, .i64_lt_s, .i64_gt_s, .i64_le_s, .i64_ge_s, .i64_lt_u, .i64_gt_u, .i64_le_u, .i64_ge_u => true,
                else => false,
            };
            const set_kind: MachInstrKind = switch (instr.op) {
                .i32_eq, .i64_eq => .sete,
                .i32_ne, .i64_ne => .setne,
                .i32_lt_s, .i64_lt_s => .setl,
                .i32_gt_s, .i64_gt_s => .setg,
                .i32_le_s, .i64_le_s => .setle,
                .i32_ge_s, .i64_ge_s => .setge,
                .i32_lt_u, .i64_lt_u => .setb,
                .i32_gt_u, .i64_gt_u => .seta,
                .i32_le_u, .i64_le_u => .setbe,
                .i32_ge_u, .i64_ge_u => .setae,
                else => unreachable,
            };
            try output.append(.{ .kind = .cmp_reg, .rd = rn, .rm = rm, .op_size = if (is64) 64 else 32 });
            try output.append(.{ .kind = set_kind, .rd = dst });
            return true;
        },
        .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge, .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            const is64 = switch (instr.op) {
                .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge => true,
                else => false,
            };
            const op_size: u8 = if (is64) 64 else 32;
            switch (instr.op) {
                .f32_lt, .f64_lt => {
                    try output.append(.{ .kind = .ucomiss_reg, .rd = rm, .rm = rn, .op_size = op_size });
                    try output.append(.{ .kind = .seta, .rd = dst });
                },
                .f32_gt, .f64_gt => {
                    try output.append(.{ .kind = .ucomiss_reg, .rd = rn, .rm = rm, .op_size = op_size });
                    try output.append(.{ .kind = .seta, .rd = dst });
                },
                .f32_le, .f64_le => {
                    try output.append(.{ .kind = .ucomiss_reg, .rd = rm, .rm = rn, .op_size = op_size });
                    try output.append(.{ .kind = .setae, .rd = dst });
                },
                .f32_ge, .f64_ge => {
                    try output.append(.{ .kind = .ucomiss_reg, .rd = rn, .rm = rm, .op_size = op_size });
                    try output.append(.{ .kind = .setae, .rd = dst });
                },
                .f32_eq, .f64_eq => {
                    const scratch = if (dst == x64_mem.DST_SCRATCH) x64_mem.SRC1_SCRATCH else @backingInt(JIT_SCRATCH_REG_3);
                    try output.append(.{ .kind = .ucomiss_reg, .rd = rn, .rm = rm, .op_size = op_size });
                    try output.append(.{ .kind = .sete, .rd = dst });
                    try output.append(.{ .kind = .setnp, .rd = scratch });
                    try output.append(.{ .kind = .and_reg, .rd = dst, .rn = dst, .rm = scratch, .op_size = 32 });
                },
                .f32_ne, .f64_ne => {
                    const scratch = if (dst == x64_mem.DST_SCRATCH) x64_mem.SRC1_SCRATCH else @backingInt(JIT_SCRATCH_REG_3);
                    try output.append(.{ .kind = .ucomiss_reg, .rd = rn, .rm = rm, .op_size = op_size });
                    try output.append(.{ .kind = .setne, .rd = dst });
                    try output.append(.{ .kind = .setp, .rd = scratch });
                    try output.append(.{ .kind = .or_reg, .rd = dst, .rn = dst, .rm = scratch, .op_size = 32 });
                },
                else => unreachable,
            }
            return true;
        },
        .jump => {
            const target: u32 = if (instr.extra == 0 and instr.src1 == .imm_i32 and instr.src1.imm_i32 >= 0)
                @intCast(instr.src1.imm_i32)
            else
                @intCast(instr.extra);
            try output.append(.{ .kind = .jmp, .jump_target = target });
            return true;
        },
        .branch_if => {
            const cond = resolveSrc1Reg(instr.src1, reg_map);
            try output.append(.{ .kind = .test_reg, .rd = cond, .rm = cond, .op_size = 32 });
            const jcc_code: i64 = if (instr.invert_cond) 0x84 else 0x85; // JZ vs JNZ
            try output.append(.{ .kind = .jcc, .jump_target = @intCast(instr.extra), .imm = jcc_code });
            return true;
        },
        .ret => {
            if (instr.src1 != .none) {
                const src = resolveSrc1Reg(instr.src1, reg_map);
                if (src != @backingInt(X64Reg.rax)) {
                    try output.append(.{ .kind = .mov_reg, .rd = @backingInt(X64Reg.rax), .rn = src });
                }
            }
            try output.append(.{ .kind = .jmp, .jump_target = 0xFFFFFFFE });
            return true;
        },
        .unreachable_trap => {
            try output.append(.{ .kind = .ud2 });
            return true;
        },
        .select => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            if (instr.extra < reg_map.len) {
                const raw_cond = reg_map[@intCast(instr.extra)];
                const cond_reg = if (x64_mem.isSpillTag(raw_cond)) x64_mem.DST_SCRATCH else raw_cond;
                try output.append(.{ .kind = .test_reg, .rd = cond_reg, .rm = cond_reg, .op_size = 32 });
            } else {
                return false;
            }
            const src2_safe = if (dst == rm and dst != rn) blk: {
                const scratch = @backingInt(JIT_SCRATCH_REG_3);
                try output.append(.{ .kind = .mov_reg, .rd = scratch, .rn = rm, .op_size = 64 });
                break :blk scratch;
            } else rm;
            if (dst != rn) {
                try output.append(.{ .kind = .mov_reg, .rd = dst, .rn = rn, .op_size = 64 });
            }
            try output.append(.{ .kind = .cmov_e, .rd = dst, .rn = src2_safe, .op_size = 64 });
            return true;
        },
        .i32_extend8_s => {
            const dst = resolveReg(instr.dst, reg_map);
            const src = resolveSrc1Reg(instr.src1, reg_map);
            try output.append(.{ .kind = .movsx8, .rd = dst, .rn = src, .op_size = 32 });
            return true;
        },
        .i32_extend16_s => {
            const dst = resolveReg(instr.dst, reg_map);
            const src = resolveSrc1Reg(instr.src1, reg_map);
            try output.append(.{ .kind = .movsx16, .rd = dst, .rn = src, .op_size = 32 });
            return true;
        },
        .i64_extend8_s => {
            const dst = resolveReg(instr.dst, reg_map);
            const src = resolveSrc1Reg(instr.src1, reg_map);
            try output.append(.{ .kind = .movsx8, .rd = dst, .rn = src, .op_size = 64 });
            return true;
        },
        .i64_extend16_s => {
            const dst = resolveReg(instr.dst, reg_map);
            const src = resolveSrc1Reg(instr.src1, reg_map);
            try output.append(.{ .kind = .movsx16, .rd = dst, .rn = src, .op_size = 64 });
            return true;
        },
        .i64_extend32_s, .i64_extend_i32_s => {
            const dst = resolveReg(instr.dst, reg_map);
            const src = resolveSrc1Reg(instr.src1, reg_map);
            try output.append(.{ .kind = .movsxd, .rd = dst, .rn = src, .op_size = 64 });
            return true;
        },
        .i64_extend_i32_u, .i32_wrap_i64 => {
            const dst = resolveReg(instr.dst, reg_map);
            const src = resolveSrc1Reg(instr.src1, reg_map);
            try output.append(.{ .kind = .mov_reg, .rd = dst, .rn = src, .op_size = 32 });
            return true;
        },
        .i32_reinterpret_f32, .f32_reinterpret_i32 => {
            const dst = resolveReg(instr.dst, reg_map);
            const src = resolveSrc1Reg(instr.src1, reg_map);
            try output.append(.{ .kind = .mov_reg, .rd = dst, .rn = src, .op_size = 32 });
            return true;
        },
        .i64_reinterpret_f64, .f64_reinterpret_i64 => {
            const dst = resolveReg(instr.dst, reg_map);
            const src = resolveSrc1Reg(instr.src1, reg_map);
            try output.append(.{ .kind = .mov_reg, .rd = dst, .rn = src, .op_size = 64 });
            return true;
        },
        .f32_convert_i32_s, .f32_convert_i32_u, .f64_convert_i32_s, .f64_convert_i32_u, .f32_convert_i64_s, .f64_convert_i64_s, .f64_promote_f32, .f32_demote_f64, .i32_trunc_f32_s, .i32_trunc_f64_s => {
            const dst = resolveReg(instr.dst, reg_map);
            const src = resolveSrc1Reg(instr.src1, reg_map);
            const ck: i64 = switch (instr.op) {
                .f32_convert_i32_s => 1,
                .f32_convert_i32_u => 2,
                .f64_convert_i32_s => 3,
                .f64_convert_i32_u => 4,
                .f32_convert_i64_s => 5,
                .f64_convert_i64_s => 7,
                .f64_promote_f32 => 9,
                .f32_demote_f64 => 10,
                .i32_trunc_f32_s => 11,
                .i32_trunc_f64_s => 13,
                else => unreachable,
            };
            try output.append(.{ .kind = .conv_op, .rd = dst, .rn = src, .imm = ck });
            return true;
        },
        .nop => {
            try output.append(.{ .kind = .nop });
            return true;
        },
        .f32_add,
        .f32_sub,
        .f32_mul,
        .f32_div,
        .f64_add,
        .f64_sub,
        .f64_mul,
        .f64_div,
        => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            const kind: MachInstrKind = switch (instr.op) {
                .f32_add => .f32_add_gp,
                .f32_sub => .f32_sub_gp,
                .f32_mul => .f32_mul_gp,
                .f32_div => .f32_div_gp,
                .f64_add => .f64_add_gp,
                .f64_sub => .f64_sub_gp,
                .f64_mul => .f64_mul_gp,
                .f64_div => .f64_div_gp,
                else => unreachable,
            };
            const op_size: u8 = switch (instr.op) {
                .f64_add, .f64_sub, .f64_mul, .f64_div => 64,
                else => 32,
            };
            try output.append(.{ .kind = kind, .rd = dst, .rn = rn, .rm = rm, .op_size = op_size });
            return true;
        },
        .f32_abs, .f32_neg, .f32_sqrt, .f64_abs, .f64_neg, .f64_sqrt => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const kind: MachInstrKind = switch (instr.op) {
                .f32_abs, .f64_abs => .f_abs_gp,
                .f32_neg, .f64_neg => .f_neg_gp,
                .f32_sqrt, .f64_sqrt => .f_sqrt_gp,
                else => unreachable,
            };
            const op_size: u8 = switch (instr.op) {
                .f64_abs, .f64_neg, .f64_sqrt => 64,
                else => 32,
            };
            try output.append(.{ .kind = kind, .rd = dst, .rn = rn, .op_size = op_size });
            return true;
        },
        .f32_fma, .f64_fma => {
            const dst = resolveReg(instr.dst, reg_map);
            const rn = resolveSrc1Reg(instr.src1, reg_map);
            const rm = resolveSrc2Reg(instr.src2, reg_map);
            const rc = resolveReg(.{ .vreg = @intCast(instr.extra) }, reg_map);
            const is64 = (instr.op == .f64_fma);
            try output.append(.{
                .kind = if (is64) .f64_fma_helper else .f32_fma_helper,
                .rd = dst,
                .rn = rn,
                .rm = rm,
                .imm = rc,
                .op_size = if (is64) 64 else 32,
            });
            return true;
        },
        else => return false,
    }
}
