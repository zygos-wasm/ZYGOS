const std = @import("std");
const jit = @import("../../jit_impl.zig");
const scalar = @import("scalar.zig");
const mach = @import("mach.zig");

const ArrayList = jit.ArrayList;
const IrOperand = jit.IrOperand;
const IrInstr = jit.IrInstr;
const ControlFlowGraph = jit.ControlFlowGraph;
const MachInstr = scalar.MachInstr;

/// Register conventions shared by the LoongArch selector and the
/// frame code. Two registers are reserved as pipeline scratch:
/// r21 (LA_T0), reserved by the LP64D ABI, and r20 (LA_T1), which
/// the allocator bank in reg_alloc.zig deliberately leaves out so
/// selector sequences can stage a second operand, address or value
/// without reloading. A third scratch, r1 (LA_T2), is usable only
/// inside a straight-line sequence that contains no call: the
/// prologue saved the return address to the frame and the
/// epilogue reloads it from there, so the register itself is dead
/// between calls. r22 (LA_FP) is the frame pointer and r4 (LA_A0)
/// carries the *JitContext pointer on entry. No virtual register
/// is ever assigned to a scratch register, and no compiled
/// sequence lets a value live in one across two instructions.
pub const LA_T0: u8 = 21;
pub const LA_T1: u8 = 20;
pub const LA_T2: u8 = 1;
pub const LA_FP: u8 = 22;
pub const LA_A0: u8 = 4;
pub const LA_SPILL_BASE: u8 = 0x80;

pub fn spillSlotOffset(num_locals: u32, phys_reg: u8) i32 {
    const slot_idx: u32 = @intCast(phys_reg - LA_SPILL_BASE);
    return -@as(i32, @intCast((num_locals + 2 + slot_idx) * 8));
}

pub fn resolveDstLoongArch64(op: IrOperand, reg_map: []const u8, scratch: u8) u8 {
    return switch (op) {
        .vreg => |v| if (v < reg_map.len and reg_map[v] < LA_SPILL_BASE) reg_map[v] else scratch,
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
    if (v < reg_map.len and reg_map[v] >= LA_SPILL_BASE) {
        try output.append(.{
            .kind = .store_mem,
            .rd = written_reg,
            .rn = LA_FP,
            .mem_offset = spillSlotOffset(num_locals, reg_map[v]),
            .op_size = 64,
        });
    }
}

/// Materializes an IR operand in a physical register: a vreg
/// resolves through the register map (reloading from its spill
/// slot when spilled), an immediate is loaded into the scratch
/// register. The caller picks the scratch; with LA_T0 and LA_T1
/// a binary operation can stage one immediate per side, and the
/// selector folds the two-immediate arithmetic forms at
/// selection time where a single register would have to serve
/// both sides of a checked sequence (division).
pub fn loongArch64MaterializeOperand(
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
            if (phys >= LA_SPILL_BASE) {
                try output.append(.{
                    .kind = .load_mem,
                    .rd = scratch,
                    .rn = LA_FP,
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

/// Selects memory loads and stores, mirroring the riscv64
/// selector's bounds-check shape: the effective address is
/// wrap-checked together with the static offset, the access end
/// is compared against the memory size, and the address is
/// masked through a csdb so the access below it is
/// speculation-safe even where a check was elided upstream. At
/// the access instruction the masked address is in LA_T1 and the
/// memory base in LA_T0; the encoder forms the effective address
/// in LA_T1, so a store value staged in LA_T2 (or held in its
/// own register) survives the access. Atomic memory operations
/// are not handled here; the caller refuses them by name.
pub fn selectMemoryLoongArch64(
    instr: IrInstr,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    num_locals: u32,
    temp_label_counter: *u32,
    output: *ArrayList(MachInstr),
) !bool {
    const is_load = switch (instr.op) {
        .i32_load, .i64_load, .f32_load, .f64_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u => true,
        .i32_store, .i64_store, .f32_store, .f64_store, .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32 => false,
        else => return false,
    };

    const access_bytes: i64 = switch (instr.op) {
        .i32_load8_s, .i32_load8_u, .i64_load8_s, .i64_load8_u, .i32_store8, .i64_store8 => 1,
        .i32_load16_s, .i32_load16_u, .i64_load16_s, .i64_load16_u, .i32_store16, .i64_store16 => 2,
        .i64_load, .i64_store, .f64_load, .f64_store => 8,
        else => 4,
    };

    const mem_offs = mach.memoryContextOffsets(instr.mem_idx) orelse return error.UnsupportedLoongArchOp;
    const mem_base_off: i32 = mem_offs.base_off;
    const mem_size_off: i32 = mem_offs.size_off;

    const oob_label = temp_label_counter.*;
    temp_label_counter.* += 1;
    const after_label = temp_label_counter.*;
    temp_label_counter.* += 1;

    const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
    const addr_size: u8 = if (cfg.is_mem64) 64 else 32;

    // Effective address into LA_T1.
    const base_r = try loongArch64MaterializeOperand(output, instr.src1, reg_map, num_locals, LA_T1, addr_size);
    if (base_r != LA_T1 or instr.src1 == .vreg) {
        try output.append(.{ .kind = .mov_reg, .rd = LA_T1, .rn = base_r, .op_size = addr_size });
    }

    // Wrap check for the static offset: the summed address must
    // not wrap below the address itself.
    if (instr.extra > 0) {
        try output.append(.{ .kind = .mov_reg, .rd = LA_T0, .rn = LA_T1, .op_size = 64 });
        try output.append(.{ .kind = .mov_imm64, .rd = LA_T2, .imm = @intCast(instr.extra), .op_size = 64 });
        try output.append(.{ .kind = .add_reg, .rd = LA_T1, .rn = LA_T1, .rm = LA_T2, .op_size = 64 });
        try output.append(.{ .kind = .cmp_reg, .rn = LA_T1, .rm = LA_T0, .op_size = 64 });
        try output.append(.{ .kind = .jcc, .imm = 3, .jump_target = oob_label });
    }

    // End-of-access check: end = addr + access_bytes must not
    // wrap and must not exceed the memory size.
    try output.append(.{ .kind = .mov_imm64, .rd = LA_T2, .imm = access_bytes, .op_size = 64 });
    try output.append(.{ .kind = .add_reg, .rd = LA_T2, .rn = LA_T1, .rm = LA_T2, .op_size = 64 });
    try output.append(.{ .kind = .cmp_reg, .rn = LA_T2, .rm = LA_T1, .op_size = 64 });
    try output.append(.{ .kind = .jcc, .imm = 3, .jump_target = oob_label });

    try output.append(.{ .kind = .load_mem, .rd = LA_T0, .rn = LA_FP, .mem_offset = ctx_slot, .op_size = 64 });
    try output.append(.{ .kind = .load_mem, .rd = LA_T0, .rn = LA_T0, .mem_offset = mem_size_off, .op_size = 64 });
    try output.append(.{ .kind = .cmp_reg, .rn = LA_T2, .rm = LA_T0, .op_size = 64 });
    try output.append(.{ .kind = .jcc, .imm = 8, .jump_target = oob_label });

    // Spectre mask: rd = addr, rn = size, rm = end; the encoder
    // keeps the address only when the access end is in bounds.
    try output.append(.{ .kind = .csdb, .rd = LA_T1, .rn = LA_T0, .rm = LA_T2, .op_size = 64 });

    // Memory base into LA_T0.
    try output.append(.{ .kind = .load_mem, .rd = LA_T0, .rn = LA_FP, .mem_offset = ctx_slot, .op_size = 64 });
    try output.append(.{ .kind = .load_mem, .rd = LA_T0, .rn = LA_T0, .mem_offset = mem_base_off, .op_size = 64 });

    if (is_load) {
        const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
        const kind: scalar.MachInstrKind = switch (instr.op) {
            .i32_load, .i64_load, .f32_load, .f64_load => .load_mem,
            .i32_load8_s, .i64_load8_s => .load_mem8_s,
            .i32_load8_u, .i64_load8_u => .load_mem8_u,
            .i32_load16_s, .i64_load16_s => .load_mem16_s,
            .i32_load16_u, .i64_load16_u => .load_mem16_u,
            .i64_load32_s => .load_mem32_s,
            .i64_load32_u => .load_mem32_u,
            else => unreachable,
        };
        const op_sz: u8 = if (access_bytes == 8 or instr.op == .i64_load8_s or instr.op == .i64_load16_s or instr.op == .i64_load32_s) 64 else 32;
        try output.append(.{ .kind = kind, .rd = dst, .rn = LA_T0, .rm = LA_T1, .has_index = true, .op_size = op_sz });
        try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
    } else {
        const val_reg = try loongArch64MaterializeOperand(output, instr.src2, reg_map, num_locals, LA_T2, if (access_bytes == 8) 64 else 32);
        const kind: scalar.MachInstrKind = switch (instr.op) {
            .i32_store, .i64_store, .f32_store, .f64_store => .store_mem,
            .i32_store8, .i64_store8 => .store_mem8,
            .i32_store16, .i64_store16 => .store_mem16,
            .i64_store32 => .store_mem32,
            else => unreachable,
        };
        const op_sz: u8 = if (access_bytes == 8) 64 else 32;
        try output.append(.{ .kind = kind, .rd = val_reg, .rn = LA_T0, .rm = LA_T1, .has_index = true, .op_size = op_sz });
        // The store encoder copies the guest address to LA_T2
        // before summing base + address in LA_T1 (the sum would
        // destroy the address the marker needs).
        try output.append(.{
            .kind = .mark_dirty_page,
            .rn = LA_T2,
            .imm = @intCast(instr.mem_idx),
            .op_size = @intCast(access_bytes),
            .mem_offset = ctx_slot,
        });
    }

    try output.append(.{ .kind = .jmp, .jump_target = after_label });
    try output.append(.{ .kind = .label, .jump_target = oob_label });
    try output.append(.{ .kind = .oob_trap });
    try output.append(.{ .kind = .label, .jump_target = after_label });
    return true;
}
