const std = @import("std");
const jit = @import("../../jit_impl.zig");
const scalar = @import("scalar.zig");

const ArrayList = jit.ArrayList;
const IrOperand = jit.IrOperand;
const IrInstr = jit.IrInstr;
const MachInstr = scalar.MachInstr;

/// Register conventions shared by the LoongArch selector and the
/// frame code. The allocator bank for this architecture covers
/// every caller-saved register (r4-r20), so unlike the riscv64
/// selector, whose scratch registers sit outside its bank, this
/// selector has exactly one register it may clobber freely: r21,
/// reserved by the LP64D ABI and never allocated. Every helper
/// below is written against that single-scratch rule.
pub const LA_T0: u8 = 21;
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
/// register. With a single scratch register, a caller may
/// materialize at most one immediate per emitted instruction;
/// the selector's binary-operation case folds the two-immediate
/// form at selection time to uphold that rule.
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
