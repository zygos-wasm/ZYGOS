const std = @import("std");
const builtin = @import("builtin");
const ir = @import("ir.zig");

pub const PeepholePattern = struct {
    target: []const u8,
    replacement: []const u8,
    name: []const u8,
};

fn isVregUsedInSlice(instrs: []const ir.IrInstr, vreg: u16) bool {
    for (instrs) |ins| {
        if (ins.src1 == .vreg and ins.src1.vreg == vreg) return true;
        if (ins.src2 == .vreg and ins.src2.vreg == vreg) return true;
        if (ins.extra == @as(u64, vreg) and switch (ins.op) {
            .select, .atomic_wait32, .memory_copy, .memory_fill, .f32_fma, .f64_fma, .array_set, .gc_array_set => true,
            else => false,
        }) return true;
    }
    return false;
}

pub fn shiftOrMulToSibScale(op: ir.IrOpcode, imm_val: i64) ?u2 {
    return switch (op) {
        .i32_shl, .i64_shl => switch (imm_val) {
            0 => 0,
            1 => 1,
            2 => 2,
            3 => 3,
            else => null,
        },
        .i32_mul, .i64_mul => switch (imm_val) {
            1 => 0,
            2 => 1,
            4 => 2,
            8 => 3,
            else => null,
        },
        else => null,
    };
}

pub fn isScalarMemOp(op: ir.IrOpcode) bool {
    return switch (op) {
        .i32_load, .i64_load, .f32_load, .f64_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u, .i32_store, .i64_store, .f32_store, .f64_store, .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32 => true,
        else => false,
    };
}

pub fn isScalarMemStore(op: ir.IrOpcode) bool {
    return switch (op) {
        .i32_store, .i64_store, .f32_store, .f64_store, .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32 => true,
        else => false,
    };
}

pub const ScaledMatch = struct {
    idx_vreg: u16,
    scale: u2,
    c_vreg: u16,
    dst_vreg: u16,
    is64: bool,
};

pub const LocalGetConstPair = struct {
    consumed: usize,
    local_idx: u32,
    imm_val: i32,
    local_dst: u16,
    const_dst: u16,
    is64: bool,
};

fn extractConstI32(ins: ir.IrInstr) ?i32 {
    if (ins.op != .const_i32 and ins.op != .const_i64) return null;
    if (ins.dst != .vreg) return null;
    const val: i64 = switch (ins.src1) {
        .imm_i32 => |v| v,
        .imm_i64 => |v| v,
        else => return null,
    };
    if (val < std.math.minInt(i32) or val > std.math.maxInt(i32)) return null;
    return @intCast(val);
}

pub fn matchLocalGetConstPair(items: []const ir.IrInstr, idx: usize) ?LocalGetConstPair {
    if (idx + 1 >= items.len) return null;
    const l_ins = items[idx];
    const c_ins = items[idx + 1];
    if (l_ins.op != .load_local or l_ins.dst != .vreg or l_ins.src1 != .local) return null;
    const imm_val = extractConstI32(c_ins) orelse return null;
    return .{
        .consumed = 2,
        .local_idx = l_ins.src1.local,
        .imm_val = imm_val,
        .local_dst = l_ins.dst.vreg,
        .const_dst = c_ins.dst.vreg,
        .is64 = (c_ins.op == .const_i64),
    };
}

pub fn matchScaledExpr(c_ins: ir.IrInstr, s_ins: ir.IrInstr) ?ScaledMatch {
    if (c_ins.op != .const_i32 and c_ins.op != .const_i64) return null;
    if (c_ins.dst != .vreg or s_ins.dst != .vreg) return null;
    const is64 = (s_ins.op == .i64_shl or s_ins.op == .i64_mul);
    if ((c_ins.op == .const_i64) != is64) return null;
    const c_val: i64 = switch (c_ins.src1) {
        .imm_i32 => |v| v,
        .imm_i64 => |v| v,
        else => return null,
    };
    const scale = shiftOrMulToSibScale(s_ins.op, c_val) orelse return null;
    const c_vreg = c_ins.dst.vreg;
    const idx_vreg: u16 = if (s_ins.src1 == .vreg and s_ins.src2 == .vreg and s_ins.src2.vreg == c_vreg)
        s_ins.src1.vreg
    else if ((s_ins.op == .i32_mul or s_ins.op == .i64_mul) and s_ins.src1 == .vreg and s_ins.src1.vreg == c_vreg and s_ins.src2 == .vreg)
        s_ins.src2.vreg
    else
        return null;
    return .{ .idx_vreg = idx_vreg, .scale = scale, .c_vreg = c_vreg, .dst_vreg = s_ins.dst.vreg, .is64 = is64 };
}

pub const CiscWindowMatch = union(enum) {
    sib_mem: struct { consumed: usize, mem_idx: usize, base_vreg: ?u16, idx_vreg: u16, scale: u2, imm_disp: i32, local_idx: ?u32 },
    sib_lea: struct { consumed: usize, dst_vreg: u16, base_vreg: u16, idx_vreg: u16, scale: u2, is64: bool },
};

fn matchScaledMemWithPrefix(
    items: []const ir.IrInstr,
    start_idx: usize,
    sc_idx: usize,
    local_idx: ?u32,
    local_dst: ?u16,
    is_mem64: bool,
) ?CiscWindowMatch {
    if (sc_idx + 1 >= items.len) return null;
    const sc = matchScaledExpr(items[sc_idx], items[sc_idx + 1]) orelse return null;
    if (local_dst) |ld| {
        if (sc.idx_vreg != ld) return null;
    }
    const add_op: ir.IrOpcode = if (sc.is64) .i64_add else .i32_add;

    // 1. scaled + base + C + mem  OR  scaled + C + base + mem  OR  scaled + (base + C) + mem
    if (sc_idx + 5 < items.len) {
        const ins2 = items[sc_idx + 2];
        const ins3 = items[sc_idx + 3];
        const ins4 = items[sc_idx + 4];
        const mem_ins = items[sc_idx + 5];
        const mem_ok = isScalarMemOp(mem_ins.op) and mem_ins.sib_scale == 0 and mem_ins.src1 == .vreg;
        const rest = items[sc_idx + 6 ..];
        const ld_unused = if (local_dst) |ld| !isVregUsedInSlice(rest, ld) else true;

        if (mem_ok and ld_unused and
            ins2.op == add_op and ins2.dst == .vreg and
            ins4.op == add_op and ins4.dst == .vreg and mem_ins.src1.vreg == ins4.dst.vreg)
        {
            if (extractConstI32(ins3)) |c2_val| {
                const base_vreg: ?u16 = if (ins2.src1 == .vreg and ins2.src2 == .vreg and ins2.src2.vreg == sc.dst_vreg)
                    ins2.src1.vreg
                else if (ins2.src1 == .vreg and ins2.src1.vreg == sc.dst_vreg and ins2.src2 == .vreg)
                    ins2.src2.vreg
                else
                    null;
                const add2_match = (ins4.src1 == .vreg and ins4.src2 == .vreg and
                    ((ins4.src1.vreg == ins2.dst.vreg and ins4.src2.vreg == ins3.dst.vreg) or
                        (ins4.src2.vreg == ins2.dst.vreg and ins4.src1.vreg == ins3.dst.vreg)));
                if (base_vreg != null and add2_match and
                    !isVregUsedInSlice(rest, sc.c_vreg) and !isVregUsedInSlice(rest, sc.dst_vreg) and
                    !isVregUsedInSlice(rest, ins2.dst.vreg) and !isVregUsedInSlice(rest, ins3.dst.vreg) and !isVregUsedInSlice(rest, ins4.dst.vreg))
                {
                    return .{ .sib_mem = .{
                        .consumed = (sc_idx + 6) - start_idx,
                        .mem_idx = sc_idx + 5,
                        .base_vreg = base_vreg,
                        .idx_vreg = if (local_idx != null) 0 else sc.idx_vreg,
                        .scale = sc.scale,
                        .imm_disp = c2_val,
                        .local_idx = local_idx,
                    } };
                }
            }
        }

        if (mem_ok and ld_unused and ins3.op == add_op and ins3.dst == .vreg and
            ins4.op == add_op and ins4.dst == .vreg and mem_ins.src1.vreg == ins4.dst.vreg)
        {
            if (extractConstI32(ins2)) |c2_val| {
                // Case A: ins3 = add(scaled, C), ins4 = add(ins3, base)
                const add_sc_c = (ins3.src1 == .vreg and ins3.src2 == .vreg and
                    ((ins3.src1.vreg == sc.dst_vreg and ins3.src2.vreg == ins2.dst.vreg) or
                        (ins3.src2.vreg == sc.dst_vreg and ins3.src1.vreg == ins2.dst.vreg)));
                if (add_sc_c) {
                    const base_vreg: ?u16 = if (ins4.src1 == .vreg and ins4.src2 == .vreg and ins4.src1.vreg == ins3.dst.vreg)
                        ins4.src2.vreg
                    else if (ins4.src1 == .vreg and ins4.src2 == .vreg and ins4.src2.vreg == ins3.dst.vreg)
                        ins4.src1.vreg
                    else
                        null;
                    if (base_vreg != null and
                        !isVregUsedInSlice(rest, sc.c_vreg) and !isVregUsedInSlice(rest, sc.dst_vreg) and
                        !isVregUsedInSlice(rest, ins2.dst.vreg) and !isVregUsedInSlice(rest, ins3.dst.vreg) and !isVregUsedInSlice(rest, ins4.dst.vreg))
                    {
                        return .{ .sib_mem = .{
                            .consumed = (sc_idx + 6) - start_idx,
                            .mem_idx = sc_idx + 5,
                            .base_vreg = base_vreg,
                            .idx_vreg = if (local_idx != null) 0 else sc.idx_vreg,
                            .scale = sc.scale,
                            .imm_disp = c2_val,
                            .local_idx = local_idx,
                        } };
                    }
                }
                // Case B: ins3 = add(base, C), ins4 = add(scaled, ins3)
                const add_base_c_vreg: ?u16 = if (ins3.src1 == .vreg and ins3.src2 == .vreg and ins3.src2.vreg == ins2.dst.vreg)
                    ins3.src1.vreg
                else if (ins3.src1 == .vreg and ins3.src2 == .vreg and ins3.src1.vreg == ins2.dst.vreg)
                    ins3.src2.vreg
                else
                    null;
                const add_sc_basec = (ins4.src1 == .vreg and ins4.src2 == .vreg and
                    ((ins4.src1.vreg == sc.dst_vreg and ins4.src2.vreg == ins3.dst.vreg) or
                        (ins4.src2.vreg == sc.dst_vreg and ins4.src1.vreg == ins3.dst.vreg)));
                if (add_base_c_vreg != null and add_sc_basec and
                    !isVregUsedInSlice(rest, sc.c_vreg) and !isVregUsedInSlice(rest, sc.dst_vreg) and
                    !isVregUsedInSlice(rest, ins2.dst.vreg) and !isVregUsedInSlice(rest, ins3.dst.vreg) and !isVregUsedInSlice(rest, ins4.dst.vreg))
                {
                    return .{ .sib_mem = .{
                        .consumed = (sc_idx + 6) - start_idx,
                        .mem_idx = sc_idx + 5,
                        .base_vreg = add_base_c_vreg,
                        .idx_vreg = if (local_idx != null) 0 else sc.idx_vreg,
                        .scale = sc.scale,
                        .imm_disp = c2_val,
                        .local_idx = local_idx,
                    } };
                }
                // Case C: ins2 = const(C), ins3 = add(base, scaled), ins4 = add(ins3, C)
                const add_base_sc_vreg: ?u16 = if (ins3.src1 == .vreg and ins3.src2 == .vreg and ins3.src2.vreg == sc.dst_vreg)
                    ins3.src1.vreg
                else if (ins3.src1 == .vreg and ins3.src2 == .vreg and ins3.src1.vreg == sc.dst_vreg)
                    ins3.src2.vreg
                else
                    null;
                const add_sum_c = (ins4.src1 == .vreg and ins4.src2 == .vreg and
                    ((ins4.src1.vreg == ins3.dst.vreg and ins4.src2.vreg == ins2.dst.vreg) or
                        (ins4.src2.vreg == ins3.dst.vreg and ins4.src1.vreg == ins2.dst.vreg)));
                if (add_base_sc_vreg != null and add_sum_c and
                    !isVregUsedInSlice(rest, sc.c_vreg) and !isVregUsedInSlice(rest, sc.dst_vreg) and
                    !isVregUsedInSlice(rest, ins2.dst.vreg) and !isVregUsedInSlice(rest, ins3.dst.vreg) and !isVregUsedInSlice(rest, ins4.dst.vreg))
                {
                    return .{ .sib_mem = .{
                        .consumed = (sc_idx + 6) - start_idx,
                        .mem_idx = sc_idx + 5,
                        .base_vreg = add_base_sc_vreg,
                        .idx_vreg = if (local_idx != null) 0 else sc.idx_vreg,
                        .scale = sc.scale,
                        .imm_disp = c2_val,
                        .local_idx = local_idx,
                    } };
                }
            }
        }
    }

    // 2. scaled + C + mem (no base)
    if (sc_idx + 4 < items.len) {
        const mem_ins = items[sc_idx + 4];
        if (extractConstI32(items[sc_idx + 2])) |c2_val| {
            const c2_vreg = items[sc_idx + 2].dst.vreg;
            const add_nb = items[sc_idx + 3];
            const add_nb_ok = (add_nb.op == add_op) and add_nb.dst == .vreg;
            const add_nb_match = (add_nb.src1 == .vreg and add_nb.src2 == .vreg and
                ((add_nb.src1.vreg == sc.dst_vreg and add_nb.src2.vreg == c2_vreg) or
                    (add_nb.src2.vreg == sc.dst_vreg and add_nb.src1.vreg == c2_vreg)));
            const rest = items[sc_idx + 5 ..];
            const ld_unused = if (local_dst) |ld| !isVregUsedInSlice(rest, ld) else true;
            if (add_nb_ok and add_nb_match and isScalarMemOp(mem_ins.op) and mem_ins.sib_scale == 0 and mem_ins.src1 == .vreg and mem_ins.src1.vreg == add_nb.dst.vreg and
                (is_mem64 or mem_ins.skip_bounds_check or sc.scale == 0) and ld_unused and
                !isVregUsedInSlice(rest, sc.c_vreg) and !isVregUsedInSlice(rest, sc.dst_vreg) and
                !isVregUsedInSlice(rest, c2_vreg) and !isVregUsedInSlice(rest, add_nb.dst.vreg))
            {
                return .{ .sib_mem = .{
                    .consumed = (sc_idx + 5) - start_idx,
                    .mem_idx = sc_idx + 4,
                    .base_vreg = null,
                    .idx_vreg = if (local_idx != null) 0 else sc.idx_vreg,
                    .scale = sc.scale,
                    .imm_disp = c2_val,
                    .local_idx = local_idx,
                } };
            }
        }
    }

    // 3. scaled + base + mem
    if (sc_idx + 3 < items.len) {
        const add_ins = items[sc_idx + 2];
        const mem_ins = items[sc_idx + 3];
        const add_ok = (add_ins.op == add_op) and add_ins.dst == .vreg;
        if (add_ok and isScalarMemOp(mem_ins.op) and mem_ins.sib_scale == 0 and mem_ins.src1 == .vreg and mem_ins.src1.vreg == add_ins.dst.vreg) {
            const base_vreg: ?u16 = if (add_ins.src1 == .vreg and add_ins.src2 == .vreg and add_ins.src2.vreg == sc.dst_vreg)
                add_ins.src1.vreg
            else if (add_ins.src1 == .vreg and add_ins.src1.vreg == sc.dst_vreg and add_ins.src2 == .vreg)
                add_ins.src2.vreg
            else
                null;
            const rest = items[sc_idx + 4 ..];
            const ld_unused = if (local_dst) |ld| !isVregUsedInSlice(rest, ld) else true;
            if (base_vreg) |bv| {
                if (ld_unused and !isVregUsedInSlice(rest, sc.c_vreg) and !isVregUsedInSlice(rest, sc.dst_vreg) and !isVregUsedInSlice(rest, add_ins.dst.vreg)) {
                    return .{ .sib_mem = .{
                        .consumed = (sc_idx + 4) - start_idx,
                        .mem_idx = sc_idx + 3,
                        .base_vreg = bv,
                        .idx_vreg = if (local_idx != null) 0 else sc.idx_vreg,
                        .scale = sc.scale,
                        .imm_disp = 0,
                        .local_idx = local_idx,
                    } };
                }
            }
        }
    }

    // 4. scaled + mem (no base, no disp)
    if (sc_idx + 2 < items.len) {
        const mem_ins = items[sc_idx + 2];
        const rest = items[sc_idx + 3 ..];
        const ld_unused = if (local_dst) |ld| !isVregUsedInSlice(rest, ld) else true;
        if (isScalarMemOp(mem_ins.op) and mem_ins.sib_scale == 0 and mem_ins.src1 == .vreg and mem_ins.src1.vreg == sc.dst_vreg and
            (is_mem64 or mem_ins.skip_bounds_check or sc.scale == 0) and ld_unused and
            !isVregUsedInSlice(rest, sc.c_vreg) and !isVregUsedInSlice(rest, sc.dst_vreg))
        {
            return .{ .sib_mem = .{
                .consumed = (sc_idx + 3) - start_idx,
                .mem_idx = sc_idx + 2,
                .base_vreg = null,
                .idx_vreg = if (local_idx != null) 0 else sc.idx_vreg,
                .scale = sc.scale,
                .imm_disp = 0,
                .local_idx = local_idx,
            } };
        }
    }

    return null;
}

pub fn matchCiscWindow(items: []const ir.IrInstr, idx: usize, is_mem64: bool) ?CiscWindowMatch {
    const addr_add_op: ir.IrOpcode = if (is_mem64) .i64_add else .i32_add;

    // 0. load_local(X) followed by scaled addressing chain
    if (idx + 3 < items.len and items[idx].op == .load_local and items[idx].dst == .vreg and items[idx].src1 == .local) {
        if (matchScaledMemWithPrefix(items, idx, idx + 1, items[idx].src1.local, items[idx].dst.vreg, is_mem64)) |m| {
            return m;
        }
    }

    // 1. (base + C) + (idx * scale) + mem: const(C), add1(base, C), const(scale), shl/mul(idx, scale), add2(sum1, scaled), mem
    if (idx + 5 < items.len) {
        if (extractConstI32(items[idx])) |c_val| {
            const c_ins = items[idx];
            const add1 = items[idx + 1];
            const add2 = items[idx + 4];
            const mem_ins = items[idx + 5];
            if (matchScaledExpr(items[idx + 2], items[idx + 3])) |sc| {
                const expected_add: ir.IrOpcode = if (sc.is64) .i64_add else .i32_add;
                if (add1.op == expected_add and add1.dst == .vreg and add2.op == expected_add and add2.dst == .vreg and
                    isScalarMemOp(mem_ins.op) and mem_ins.sib_scale == 0 and mem_ins.src1 == .vreg and mem_ins.src1.vreg == add2.dst.vreg)
                {
                    const base_vreg: ?u16 = if (add1.src1 == .vreg and add1.src2 == .vreg and add1.src2.vreg == c_ins.dst.vreg)
                        add1.src1.vreg
                    else if (add1.src1 == .vreg and add1.src2 == .vreg and add1.src1.vreg == c_ins.dst.vreg)
                        add1.src2.vreg
                    else
                        null;
                    const add2_ok = (add2.src1 == .vreg and add2.src2 == .vreg and
                        ((add2.src1.vreg == add1.dst.vreg and add2.src2.vreg == sc.dst_vreg) or
                            (add2.src2.vreg == add1.dst.vreg and add2.src1.vreg == sc.dst_vreg)));
                    const rest = items[idx + 6 ..];
                    if (base_vreg != null and add2_ok and
                        !isVregUsedInSlice(rest, c_ins.dst.vreg) and !isVregUsedInSlice(rest, add1.dst.vreg) and
                        !isVregUsedInSlice(rest, sc.c_vreg) and !isVregUsedInSlice(rest, sc.dst_vreg) and !isVregUsedInSlice(rest, add2.dst.vreg))
                    {
                        return .{ .sib_mem = .{
                            .consumed = 6,
                            .mem_idx = idx + 5,
                            .base_vreg = base_vreg,
                            .idx_vreg = sc.idx_vreg,
                            .scale = sc.scale,
                            .imm_disp = c_val,
                            .local_idx = null,
                        } };
                    }
                }
            }
        }
    }

    // 2. Scaled addressing chains starting at idx (idx already in vreg)
    if (matchScaledMemWithPrefix(items, idx, idx, null, null, is_mem64)) |m| {
        return m;
    }

    // 3. load_local(X) + const(C) + add + mem
    if (idx + 3 < items.len) {
        if (matchLocalGetConstPair(items, idx)) |lgc| {
            const add_ins = items[idx + 2];
            const mem_ins = items[idx + 3];
            if ((add_ins.op == .i32_add or add_ins.op == .i64_add) and add_ins.dst == .vreg and
                isScalarMemOp(mem_ins.op) and mem_ins.sib_scale == 0 and mem_ins.src1 == .vreg and mem_ins.src1.vreg == add_ins.dst.vreg)
            {
                const base_match = (add_ins.src1 == .vreg and add_ins.src2 == .vreg and
                    ((add_ins.src1.vreg == lgc.local_dst and add_ins.src2.vreg == lgc.const_dst) or
                        (add_ins.src2.vreg == lgc.local_dst and add_ins.src1.vreg == lgc.const_dst)));
                const rest = items[idx + 4 ..];
                if (base_match and
                    !isVregUsedInSlice(rest, lgc.local_dst) and !isVregUsedInSlice(rest, lgc.const_dst) and !isVregUsedInSlice(rest, add_ins.dst.vreg))
                {
                    return .{ .sib_mem = .{ .consumed = 4, .mem_idx = idx + 3, .base_vreg = null, .idx_vreg = 0, .scale = 0, .imm_disp = lgc.imm_val, .local_idx = lgc.local_idx } };
                }
            }
        }

        // 4. Unscaled base + idx + C + mem (idx and base already in vregs)
        const ins0 = items[idx];
        const ins1 = items[idx + 1];
        const ins2 = items[idx + 2];
        const mem_ins = items[idx + 3];
        if (isScalarMemOp(mem_ins.op) and mem_ins.sib_scale == 0 and mem_ins.src1 == .vreg and
            ins2.op == addr_add_op and ins2.dst == .vreg and ins2.src1 == .vreg and ins2.src2 == .vreg and
            mem_ins.src1.vreg == ins2.dst.vreg)
        {
            const rest = items[idx + 4 ..];
            // 4a: add1(base, idx), const(C), add2(sum, C), mem
            if (ins0.op == addr_add_op and ins0.dst == .vreg and ins0.src1 == .vreg and ins0.src2 == .vreg) {
                if (extractConstI32(ins1)) |c_val| {
                    const add2_ok = (ins2.src1.vreg == ins0.dst.vreg and ins2.src2.vreg == ins1.dst.vreg) or
                        (ins2.src2.vreg == ins0.dst.vreg and ins2.src1.vreg == ins1.dst.vreg);
                    if (add2_ok and !isVregUsedInSlice(rest, ins0.dst.vreg) and !isVregUsedInSlice(rest, ins1.dst.vreg) and !isVregUsedInSlice(rest, ins2.dst.vreg)) {
                        return .{ .sib_mem = .{ .consumed = 4, .mem_idx = idx + 3, .base_vreg = ins0.src1.vreg, .idx_vreg = ins0.src2.vreg, .scale = 0, .imm_disp = c_val, .local_idx = null } };
                    }
                }
            }
            // 4b: const(C), add1(base, C), add2(sum, idx), mem
            if (extractConstI32(ins0)) |c_val| {
                if (ins1.op == addr_add_op and ins1.dst == .vreg and ins1.src1 == .vreg and ins1.src2 == .vreg) {
                    const base_vreg: ?u16 = if (ins1.src2.vreg == ins0.dst.vreg)
                        ins1.src1.vreg
                    else if (ins1.src1.vreg == ins0.dst.vreg)
                        ins1.src2.vreg
                    else
                        null;
                    const idx_vreg: ?u16 = if (ins2.src1.vreg == ins1.dst.vreg)
                        ins2.src2.vreg
                    else if (ins2.src2.vreg == ins1.dst.vreg)
                        ins2.src1.vreg
                    else
                        null;
                    if (base_vreg != null and idx_vreg != null and
                        !isVregUsedInSlice(rest, ins0.dst.vreg) and !isVregUsedInSlice(rest, ins1.dst.vreg) and !isVregUsedInSlice(rest, ins2.dst.vreg))
                    {
                        return .{ .sib_mem = .{ .consumed = 4, .mem_idx = idx + 3, .base_vreg = base_vreg, .idx_vreg = idx_vreg.?, .scale = 0, .imm_disp = c_val, .local_idx = null } };
                    }
                }
            }
        }
    }

    // 5. 3-instruction patterns: const(C) + add(idx_vreg, C) + mem, OR scaled + add -> sib_lea
    if (idx + 2 < items.len) {
        if (extractConstI32(items[idx])) |c_val| {
            const c_ins = items[idx];
            const add_ins = items[idx + 1];
            const mem_ins = items[idx + 2];
            if (add_ins.op == addr_add_op and add_ins.dst == .vreg and add_ins.src1 == .vreg and add_ins.src2 == .vreg and
                isScalarMemOp(mem_ins.op) and mem_ins.sib_scale == 0 and mem_ins.src1 == .vreg and mem_ins.src1.vreg == add_ins.dst.vreg)
            {
                const idx_vreg: ?u16 = if (add_ins.src2.vreg == c_ins.dst.vreg)
                    add_ins.src1.vreg
                else if (add_ins.src1.vreg == c_ins.dst.vreg)
                    add_ins.src2.vreg
                else
                    null;
                const rest = items[idx + 3 ..];
                if (idx_vreg != null and
                    !isVregUsedInSlice(rest, c_ins.dst.vreg) and !isVregUsedInSlice(rest, add_ins.dst.vreg))
                {
                    return .{ .sib_mem = .{ .consumed = 3, .mem_idx = idx + 2, .base_vreg = null, .idx_vreg = idx_vreg.?, .scale = 0, .imm_disp = c_val, .local_idx = null } };
                }
            }
        }

        if (matchScaledExpr(items[idx], items[idx + 1])) |sc| {
            const add_ins = items[idx + 2];
            const rest = items[idx + 3 ..];
            const add_ok = (add_ins.op == (if (sc.is64) ir.IrOpcode.i64_add else ir.IrOpcode.i32_add)) and add_ins.dst == .vreg;
            if (add_ok and !isVregUsedInSlice(rest, sc.c_vreg) and !isVregUsedInSlice(rest, sc.dst_vreg)) {
                const base_vreg: ?u16 = if (add_ins.src1 == .vreg and add_ins.src2 == .vreg and add_ins.src2.vreg == sc.dst_vreg)
                    add_ins.src1.vreg
                else if (add_ins.src1 == .vreg and add_ins.src1.vreg == sc.dst_vreg and add_ins.src2 == .vreg)
                    add_ins.src2.vreg
                else
                    null;
                if (base_vreg) |bv| {
                    return .{ .sib_lea = .{ .consumed = 3, .dst_vreg = add_ins.dst.vreg, .base_vreg = bv, .idx_vreg = sc.idx_vreg, .scale = sc.scale, .is64 = sc.is64 } };
                }
            }
        }
    }

    // 6. 2-instruction pattern: add(base_vreg, idx_vreg) + mem
    if (idx + 1 < items.len) {
        const add_ins = items[idx];
        const mem_ins = items[idx + 1];
        const rest = items[idx + 2 ..];
        if (add_ins.op == addr_add_op and add_ins.dst == .vreg and add_ins.src1 == .vreg and add_ins.src2 == .vreg and
            isScalarMemOp(mem_ins.op) and mem_ins.sib_scale == 0 and mem_ins.src1 == .vreg and mem_ins.src1.vreg == add_ins.dst.vreg and
            !isVregUsedInSlice(rest, add_ins.dst.vreg))
        {
            return .{ .sib_mem = .{ .consumed = 2, .mem_idx = idx + 1, .base_vreg = add_ins.src1.vreg, .idx_vreg = add_ins.src2.vreg, .scale = 0, .imm_disp = 0, .local_idx = null } };
        }
    }
    return null;
}

/// Fuses CFG IR patterns into CISC SIB-scaled memory operations when intermediate vregs are single-use.
pub fn fuseCfgSibPatterns(cfg: *ir.ControlFlowGraph) usize {
    var fused: usize = 0;
    for (cfg.blocks.items) |*bb| {
        const items = bb.instructions.items;
        var i: usize = 0;
        while (i + 2 < items.len) : (i += 1) {
            const c_ins = items[i];
            if (c_ins.op != .const_i32 and c_ins.op != .const_i64) continue;
            if (c_ins.dst != .vreg) continue;
            const c_vreg = c_ins.dst.vreg;
            const c_val: i64 = switch (c_ins.src1) {
                .imm_i32 => |v| v,
                .imm_i64 => |v| v,
                else => continue,
            };

            const s_ins = items[i + 1];
            const m_ins = items[i + 2];
            if (!isScalarMemOp(m_ins.op)) continue;
            if (s_ins.dst != .vreg or m_ins.src1 != .vreg or m_ins.src1.vreg != s_ins.dst.vreg) continue;
            if (isVregUsedInSlice(items[i + 3 ..], c_vreg) or isVregUsedInSlice(items[i + 3 ..], s_ins.dst.vreg)) continue;

            const scale = shiftOrMulToSibScale(s_ins.op, c_val) orelse continue;
            const idx_op: ir.IrOperand = if (s_ins.src1 == .vreg and s_ins.src2 == .vreg and s_ins.src2.vreg == c_vreg)
                s_ins.src1
            else if ((s_ins.op == .i32_mul or s_ins.op == .i64_mul) and s_ins.src1 == .vreg and s_ins.src1.vreg == c_vreg and s_ins.src2 == .vreg)
                s_ins.src2
            else
                continue;

            if (scale != 0 and !cfg.is_mem64 and !m_ins.skip_bounds_check) continue;
            items[i].op = .nop;
            items[i + 1].op = .nop;
            items[i + 2].src1 = idx_op;
            items[i + 2].sib_scale = scale;
            fused += 1;
        }
    }
    return fused;
}

/// Peephole Superoptimizer:
/// Industrial machine code instruction fusion and peephole optimization engine.
pub const PeepholeSuperoptimizer = struct {
    allocator: std.mem.Allocator,
    total_fusions: usize = 0,

    pub fn init(allocator: std.mem.Allocator) PeepholeSuperoptimizer {
        return .{
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *PeepholeSuperoptimizer) void {
        _ = self;
    }

    /// Performs superoptimization passes over raw native machine code buffers.
    /// Returns the total number of instruction fusions or redundant instruction eliminations executed.
    fn isProtectedSpan(start: usize, len: usize, protected_offsets: []const usize) bool {
        for (protected_offsets) |p| {
            if (p > start and p < start + len) return true;
        }
        return false;
    }

    pub fn superoptimizeBuffer(self: *PeepholeSuperoptimizer, code: []u8) usize {
        return self.superoptimizeBufferProtected(code, 0, &.{});
    }

    /// Performs superoptimization over raw machine code while protecting jump targets and relocation patches.
    pub fn superoptimizeBufferProtected(
        self: *PeepholeSuperoptimizer,
        code: []u8,
        start_offset: usize,
        protected_offsets: []const usize,
    ) usize {
        var local_fused: usize = 0;
        if (code.len < 2 or start_offset >= code.len) return 0;

        var i: usize = start_offset;
        while (i < code.len - 1) {
            // Pattern 1: Redundant pop rax; push rax -> NOP elimination
            if (!isProtectedSpan(i, 2, protected_offsets) and code[i] == 0x58 and code[i + 1] == 0x50) {
                code[i] = 0x90; // NOP
                code[i + 1] = 0x90; // NOP
                local_fused += 1;
                i += 2;
                continue;
            }

            // Pattern 2: Redundant push rax; pop rax -> NOP elimination
            if (!isProtectedSpan(i, 2, protected_offsets) and code[i] == 0x50 and code[i + 1] == 0x58) {
                code[i] = 0x90; // NOP
                code[i + 1] = 0x90; // NOP
                local_fused += 1;
                i += 2;
                continue;
            }

            // Pattern 3: i32.add direct sequence: pop rcx; pop rax; add eax, ecx; push rax
            // Fused into: pop rcx; add [rsp], ecx; nop
            if (i + 5 <= code.len and !isProtectedSpan(i, 5, protected_offsets) and code[i] == 0x59 and code[i + 1] == 0x58 and code[i + 2] == 0x01 and code[i + 3] == 0xC8 and code[i + 4] == 0x50) {
                code[i] = 0x59; // pop rcx
                code[i + 1] = 0x01; // add dword ptr [rsp], ecx
                code[i + 2] = 0x0C; // ModRM: [rsp] SIB
                code[i + 3] = 0x24; // SIB: rsp
                code[i + 4] = 0x90; // NOP alignment pad
                local_fused += 1;
                i += 5;
                continue;
            }

            // Pattern 4: Redundant mov r64, r64 (0x48 0x89 ModRM where mod=11 and reg==rm)
            if (i + 3 <= code.len and !isProtectedSpan(i, 3, protected_offsets) and code[i] == 0x48 and code[i + 1] == 0x89) {
                const modrm = code[i + 2];
                const mod = (modrm >> 6) & 0x03;
                const reg = (modrm >> 3) & 0x07;
                const rm = modrm & 0x07;
                if (mod == 0x03 and reg == rm) {
                    code[i] = 0x90;
                    code[i + 1] = 0x90;
                    code[i + 2] = 0x90;
                    local_fused += 1;
                    i += 3;
                    continue;
                }
            }

            // Pattern 5: SETcc + TEST r, r + JNZ rel32 -> NOP + Jcc rel32
            if (i + 11 <= code.len and !isProtectedSpan(i, 11, protected_offsets) and code[i] == 0x0F and code[i + 1] >= 0x90 and code[i + 1] <= 0x9F) {
                const set_cc_opcode = code[i + 1];
                const set_modrm = code[i + 2];
                const test_modrm = code[i + 4];
                const set_reg = set_modrm & 0x07;
                const test_reg_ok = ((set_modrm >> 6) == 3) and ((test_modrm >> 6) == 3) and
                    ((test_modrm & 0x07) == set_reg) and (((test_modrm >> 3) & 0x07) == set_reg);
                const cond_cc = set_cc_opcode - 0x90;
                if (test_reg_ok and code[i + 3] == 0x85 and code[i + 5] == 0x0F and code[i + 6] == 0x85) {
                    code[i + 6] = 0x80 + cond_cc;
                    code[i] = 0x90;
                    code[i + 1] = 0x90;
                    code[i + 2] = 0x90;
                    code[i + 3] = 0x90;
                    code[i + 4] = 0x90;
                    local_fused += 1;
                    i += 11;
                    continue;
                }
            }

            // Pattern 6: shl r64, 1/2/3 (48 C1 /4 imm8) + add r64, r64 (48 01 /r) -> lea r64, [base + idx*scale] + nops
            if (i + 7 <= code.len and !isProtectedSpan(i, 7, protected_offsets) and
                (code[i] == 0x48 or code[i] == 0x49) and code[i + 1] == 0xC1 and
                (code[i + 2] >= 0xE0 and code[i + 2] <= 0xE7) and
                (code[i + 3] >= 1 and code[i + 3] <= 3) and
                (code[i + 4] == 0x48 or code[i + 4] == 0x4C) and code[i + 5] == 0x01 and
                ((code[i + 6] >> 6) & 0x03) == 0x03)
            {
                const idx_low: u3 = @intCast(code[i + 2] & 7);
                const idx_ext: u4 = if ((code[i] & 0x01) != 0) @as(u4, 8) | idx_low else idx_low;
                const dst_low: u3 = @intCast(code[i + 6] & 7);
                const dst_ext: u4 = if ((code[i + 4] & 0x01) != 0) @as(u4, 8) | dst_low else dst_low;
                const base_low: u3 = @intCast((code[i + 6] >> 3) & 7);
                const base_ext: u4 = if ((code[i + 4] & 0x04) != 0) @as(u4, 8) | base_low else base_low;
                const next_op: u8 = if (i + 7 < code.len) code[i + 7] else 0xC3;
                const next_safe = (next_op == 0xC3 or next_op == 0x90 or next_op == 0xE9 or next_op == 0xEB or next_op == 0x89 or next_op == 0x8B or next_op == 0x8D);
                if (next_safe and idx_ext == dst_ext and idx_ext != 4 and base_low != 5) {
                    const scale_bits: u8 = @intCast(code[i + 3]);
                    const rex: u8 = 0x48 |
                        (if (dst_ext >= 8) @as(u8, 0x04) else 0) |
                        (if (idx_ext >= 8) @as(u8, 0x02) else 0) |
                        (if (base_ext >= 8) @as(u8, 0x01) else 0);
                    code[i] = rex;
                    code[i + 1] = 0x8D;
                    code[i + 2] = (@as(u8, dst_low) << 3) | 0x04;
                    code[i + 3] = (scale_bits << 6) | (@as(u8, idx_low) << 3) | base_low;
                    code[i + 4] = 0x90;
                    code[i + 5] = 0x90;
                    code[i + 6] = 0x90;
                    local_fused += 1;
                    i += 7;
                    continue;
                }
            }

            const step = decodeX64InsnLen(code[i..]) orelse break;
            i += step;
        }

        self.total_fusions += local_fused;
        return local_fused;
    }

    fn decodeX64InsnLen(bytes: []const u8) ?usize {
        if (bytes.len == 0) return null;
        var pos: usize = 0;
        var rex: u8 = 0;
        while (pos < bytes.len) {
            const b = bytes[pos];
            if (b == 0x66 or b == 0xF2 or b == 0xF3 or b == 0xF0) {
                pos += 1;
            } else if (b >= 0x40 and b <= 0x4F) {
                rex = b;
                pos += 1;
            } else break;
        }
        if (pos >= bytes.len) return null;
        const op = bytes[pos];
        pos += 1;
        switch (op) {
            0x90, 0xC3, 0xCC, 0x99, 0x50...0x5F => return pos,
            0x6A => return if (pos + 1 <= bytes.len) pos + 1 else null,
            0x68 => return if (pos + 4 <= bytes.len) pos + 4 else null,
            0xB8...0xBF => {
                const imm_sz: usize = if ((rex & 0x08) != 0) 8 else 4;
                return if (pos + imm_sz <= bytes.len) pos + imm_sz else null;
            },
            0xE8, 0xE9 => return if (pos + 4 <= bytes.len) pos + 4 else null,
            0xEB, 0x70...0x7F => return if (pos + 1 <= bytes.len) pos + 1 else null,
            0x0F => {
                if (pos >= bytes.len) return null;
                const op2 = bytes[pos];
                pos += 1;
                if (op2 >= 0x80 and op2 <= 0x8F) return if (pos + 4 <= bytes.len) pos + 4 else null;
                return switch (op2) {
                    0x0B, 0x31 => pos,
                    0x01 => if (pos < bytes.len and bytes[pos] >= 0xC0) pos + 1 else modrmLen(bytes, pos, 0),
                    0x1E, 0x28...0x2F, 0x40...0x4F, 0x50...0x6F, 0x74...0x7F, 0x90...0x9F, 0xAB, 0xAE, 0xAF, 0xB6...0xB9, 0xBB...0xBF, 0xD0...0xFF => modrmLen(bytes, pos, 0),
                    0xBA, 0x70...0x73 => modrmLen(bytes, pos, 1),
                    else => null,
                };
            },
            0x00...0x03, 0x08...0x0B, 0x10...0x13, 0x18...0x1B, 0x20...0x23, 0x28...0x2B, 0x30...0x33, 0x38...0x3B, 0x63, 0x85, 0x88...0x8D, 0xD3, 0xFF => return modrmLen(bytes, pos, 0),
            0x6B, 0x83, 0xC0, 0xC1, 0xC6 => return modrmLen(bytes, pos, 1),
            0x69, 0x81, 0xC7 => return modrmLen(bytes, pos, 4),
            0xF6, 0xF7 => {
                if (pos >= bytes.len) return null;
                const reg_op = (bytes[pos] >> 3) & 7;
                const imm_b: usize = if (reg_op <= 1) (if (op == 0xF6) 1 else 4) else 0;
                return modrmLen(bytes, pos, imm_b);
            },
            else => return null,
        }
    }

    fn modrmLen(bytes: []const u8, modrm_pos: usize, imm_bytes: usize) ?usize {
        if (modrm_pos >= bytes.len) return null;
        const modrm = bytes[modrm_pos];
        const mod = (modrm >> 6) & 3;
        const rm = modrm & 7;
        var pos = modrm_pos + 1;
        if (mod != 3 and rm == 4) {
            if (pos >= bytes.len) return null;
            const sib = bytes[pos];
            pos += 1;
            if (mod == 0 and (sib & 7) == 5) pos += 4;
        } else if (mod == 0 and rm == 5) {
            pos += 4;
        }
        if (mod == 1) pos += 1 else if (mod == 2) pos += 4;
        pos += imm_bytes;
        return if (pos <= bytes.len) pos else null;
    }
};
