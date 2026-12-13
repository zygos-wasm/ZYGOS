const std = @import("std");
const jit = @import("../../jit_impl.zig");
const scalar = @import("scalar.zig");

const ArrayList = jit.ArrayList;
const IrOperand = jit.IrOperand;
const IrInstr = jit.IrInstr;
const ControlFlowGraph = jit.ControlFlowGraph;
const MachInstr = scalar.MachInstr;

pub const RV_T0: u8 = 5;
pub const RV_T1: u8 = 6;
pub const RV_T2: u8 = 7;
pub const RV_FP: u8 = 8;
pub const RV_A0: u8 = 10;
pub const RV_SPILL_BASE: u8 = 0x80;

pub fn spillSlotOffset(num_locals: u32, phys_reg: u8) i32 {
    const slot_idx: u32 = @intCast(phys_reg - RV_SPILL_BASE);
    return -@as(i32, @intCast((num_locals + 2 + slot_idx) * 8));
}

pub fn resolveDstRiscV64(op: IrOperand, reg_map: []const u8, scratch: u8) u8 {
    return switch (op) {
        .vreg => |v| if (v < reg_map.len and reg_map[v] < RV_SPILL_BASE) reg_map[v] else scratch,
        else => scratch,
    };
}

pub fn storeIfSpilled(
    output: *ArrayList(MachInstr),
    dst_op: IrOperand,
    reg_map: []const u8,
    num_locals: u32,
    written_reg: u8,
) !void {
    if (dst_op != .vreg) return;
    const v = dst_op.vreg;
    if (v < reg_map.len and reg_map[v] >= RV_SPILL_BASE) {
        try output.append(.{
            .kind = .store_mem,
            .rd = written_reg,
            .rn = RV_FP,
            .mem_offset = spillSlotOffset(num_locals, reg_map[v]),
            .op_size = 64,
        });
    }
}

pub fn riscv64MaterializeOperand(
    output: *ArrayList(MachInstr),
    op: IrOperand,
    reg_map: []const u8,
    num_locals: u32,
    scratch: u8,
    op_size: u8,
) !u8 {
    switch (op) {
        .vreg => |v| {
            if (v >= reg_map.len) return scratch;
            const phys = reg_map[v];
            if (phys >= RV_SPILL_BASE) {
                try output.append(.{
                    .kind = .load_mem,
                    .rd = scratch,
                    .rn = RV_FP,
                    .mem_offset = spillSlotOffset(num_locals, phys),
                    .op_size = 64,
                });
                return scratch;
            }
            return phys;
        },
        .imm_i32 => |v| {
            try output.append(.{ .kind = .mov_imm, .rd = scratch, .imm = v, .op_size = op_size });
            return scratch;
        },
        .imm_i64 => |v| {
            try output.append(.{ .kind = .mov_imm64, .rd = scratch, .imm = v, .op_size = 64 });
            return scratch;
        },
        .imm_f32 => |v| {
            const bits: u32 = @bitCast(v);
            try output.append(.{ .kind = .mov_imm, .rd = scratch, .imm = @as(i32, @bitCast(bits)), .op_size = 32 });
            return scratch;
        },
        .imm_f64 => |v| {
            const bits: u64 = @bitCast(v);
            try output.append(.{ .kind = .mov_imm64, .rd = scratch, .imm = @bitCast(bits), .op_size = 64 });
            return scratch;
        },
        else => return scratch,
    }
}

/// Lowers linear memory loads, stores, and atomics with branchless Spectre v1 masking.
pub fn selectMemoryRiscV64(
    instr: IrInstr,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    num_locals: u32,
    temp_label_counter: *u32,
    output: *ArrayList(MachInstr),
) !bool {
    const is_load = switch (instr.op) {
        .i32_load, .i64_load, .f32_load, .f64_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u, .atomic_load, .atomic_load8_u, .atomic_load16_u, .atomic_load32_u => true,
        .i32_store, .i64_store, .f32_store, .f64_store, .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32, .atomic_store, .atomic_store8, .atomic_store16, .atomic_store32, .atomic_rmw_add, .atomic_rmw8_add_u, .atomic_rmw16_add_u, .atomic_rmw32_add_u => false,
        else => return false,
    };

    const is_rmw = switch (instr.op) {
        .atomic_rmw_add, .atomic_rmw8_add_u, .atomic_rmw16_add_u, .atomic_rmw32_add_u => true,
        else => false,
    };
    const atomic_bytes: i64 = switch (instr.alignment) {
        1, 2, 4, 8 => @intCast(instr.alignment),
        16, 32, 64 => @intCast(instr.alignment / 8),
        else => 4,
    };

    const access_bytes: i64 = switch (instr.op) {
        .i32_load8_s, .i32_load8_u, .i64_load8_s, .i64_load8_u, .i32_store8, .i64_store8, .atomic_load8_u, .atomic_store8, .atomic_rmw8_add_u => 1,
        .i32_load16_s, .i32_load16_u, .i64_load16_s, .i64_load16_u, .i32_store16, .i64_store16, .atomic_load16_u, .atomic_store16, .atomic_rmw16_add_u => 2,
        .i64_load, .i64_store, .f64_load, .f64_store => 8,
        .atomic_load, .atomic_store, .atomic_rmw_add => atomic_bytes,
        else => 4,
    };

    const oob_label = temp_label_counter.*;
    temp_label_counter.* += 1;
    const after_label = temp_label_counter.*;
    temp_label_counter.* += 1;

    const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
    const mem_offs = @import("mach.zig").memoryContextOffsets(instr.mem_idx) orelse {
        try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
        return true;
    };
    const mem_base_off: i32 = mem_offs.base_off;
    const mem_size_off: i32 = mem_offs.size_off;

    const addr_size: u8 = if (cfg.is_mem64) 64 else 32;
    const base_r = try riscv64MaterializeOperand(output, instr.src1, reg_map, num_locals, RV_T1, addr_size);
    if (base_r != RV_T1 or instr.src1 == .vreg) {
        try output.append(.{ .kind = .mov_reg, .rd = RV_T1, .rn = base_r, .op_size = addr_size });
    }

    if (instr.extra > 0) {
        try output.append(.{ .kind = .mov_reg, .rd = RV_T0, .rn = RV_T1, .op_size = 64 });
        try output.append(.{ .kind = .mov_imm64, .rd = RV_T2, .imm = @intCast(instr.extra), .op_size = 64 });
        try output.append(.{ .kind = .add_reg, .rd = RV_T1, .rn = RV_T1, .rm = RV_T2, .op_size = 64 });
        try output.append(.{ .kind = .cmp_reg, .rn = RV_T1, .rm = RV_T0, .op_size = 64 });
        try output.append(.{ .kind = .jcc, .imm = 3, .jump_target = oob_label });
    }

    try output.append(.{ .kind = .mov_imm64, .rd = RV_T2, .imm = access_bytes, .op_size = 64 });
    try output.append(.{ .kind = .add_reg, .rd = RV_T2, .rn = RV_T1, .rm = RV_T2, .op_size = 64 });
    try output.append(.{ .kind = .cmp_reg, .rn = RV_T2, .rm = RV_T1, .op_size = 64 });
    try output.append(.{ .kind = .jcc, .imm = 3, .jump_target = oob_label });

    try output.append(.{ .kind = .load_mem, .rd = RV_T0, .rn = RV_FP, .mem_offset = ctx_slot, .op_size = 64 });
    try output.append(.{ .kind = .load_mem, .rd = RV_T0, .rn = RV_T0, .mem_offset = mem_size_off, .op_size = 64 });
    try output.append(.{ .kind = .cmp_reg, .rn = RV_T2, .rm = RV_T0, .op_size = 64 });
    try output.append(.{ .kind = .jcc, .imm = 8, .jump_target = oob_label });

    try output.append(.{ .kind = .csdb, .rd = RV_T1, .rn = RV_T0, .rm = RV_T2, .op_size = 64 });

    try output.append(.{ .kind = .load_mem, .rd = RV_T0, .rn = RV_FP, .mem_offset = ctx_slot, .op_size = 64 });
    try output.append(.{ .kind = .load_mem, .rd = RV_T0, .rn = RV_T0, .mem_offset = mem_base_off, .op_size = 64 });

    if (is_load) {
        const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T2);
        const kind: scalar.MachInstrKind = switch (instr.op) {
            .i32_load, .i64_load, .f32_load, .f64_load => .load_mem,
            .i32_load8_s, .i64_load8_s => .load_mem8_s,
            .i32_load8_u, .i64_load8_u => .load_mem8_u,
            .i32_load16_s, .i64_load16_s => .load_mem16_s,
            .i32_load16_u, .i64_load16_u => .load_mem16_u,
            .i64_load32_s => .load_mem32_s,
            .i64_load32_u => .load_mem32_u,
            .atomic_load => .atomic_load_mem,
            .atomic_load8_u => .atomic_load_mem8_u,
            .atomic_load16_u => .atomic_load_mem16_u,
            .atomic_load32_u => .atomic_load_mem32_u,
            else => unreachable,
        };
        const op_sz: u8 = if (access_bytes == 8 or instr.op == .i64_load8_s or instr.op == .i64_load16_s or instr.op == .i64_load32_s) 64 else 32;
        try output.append(.{ .kind = kind, .rd = dst, .rn = RV_T0, .rm = RV_T1, .has_index = true, .op_size = op_sz });
        try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
    } else if (is_rmw) {
        const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T2);
        const val_sz: u8 = if (instr.op == .atomic_rmw_add and access_bytes == 8) 64 else 32;
        const val_reg = try riscv64MaterializeOperand(output, instr.src2, reg_map, num_locals, RV_T2, val_sz);
        const rmw_kind: scalar.MachInstrKind = switch (instr.op) {
            .atomic_rmw8_add_u => .atomic_rmw8_add_u_mem,
            .atomic_rmw16_add_u => .atomic_rmw16_add_u_mem,
            .atomic_rmw32_add_u => .atomic_rmw32_add_u_mem,
            else => .atomic_rmw_add_mem,
        };
        try output.append(.{
            .kind = rmw_kind,
            .rd = dst,
            .rn = RV_T0,
            .rm = val_reg,
            .has_index = true,
            .op_size = val_sz,
        });
        try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
    } else {
        const val_reg = try riscv64MaterializeOperand(output, instr.src2, reg_map, num_locals, RV_T2, if (access_bytes == 8) 64 else 32);
        const kind: scalar.MachInstrKind = switch (instr.op) {
            .i32_store, .i64_store, .f32_store, .f64_store => .store_mem,
            .i32_store8, .i64_store8 => .store_mem8,
            .i32_store16, .i64_store16 => .store_mem16,
            .i64_store32 => .store_mem32,
            .atomic_store => .atomic_store_mem,
            .atomic_store8 => .atomic_store_mem8,
            .atomic_store16 => .atomic_store_mem16,
            .atomic_store32 => .atomic_store_mem32,
            else => unreachable,
        };
        const op_sz: u8 = if (access_bytes == 8) 64 else 32;
        try output.append(.{ .kind = kind, .rd = val_reg, .rn = RV_T0, .rm = RV_T1, .has_index = true, .op_size = op_sz });
    }

    if (!is_load) {
        const dirty_bytes: u8 = if (is_rmw) @intCast(atomic_bytes) else @intCast(access_bytes);
        try output.append(.{
            .kind = .mark_dirty_page,
            .rn = RV_T1,
            .imm = @intCast(instr.mem_idx),
            .op_size = dirty_bytes,
            .mem_offset = ctx_slot,
        });
    }

    try output.append(.{ .kind = .jmp, .jump_target = after_label });
    try output.append(.{ .kind = .label, .jump_target = oob_label });
    try output.append(.{ .kind = .oob_trap });
    try output.append(.{ .kind = .label, .jump_target = after_label });
    return true;
}
