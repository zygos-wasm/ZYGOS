//! ssa/types.zig - SSA Intermediate Representation Core Data Structures
const std = @import("std");
const ir = @import("../ir.zig");

pub const SsaType = enum { i32, i64, f32, f64, v128, ref };

pub const SsaOpcode = enum {
    // Math
    add,
    sub,
    mul,
    div_s,
    div_u,
    // Mem
    load,
    store,
    // Control
    jump,
    branch,
    phi,
    ret,
    // Const
    constant,
    // Atomics / Concurrency
    fence,
    other,
};

pub const CompactIrOperand = struct {
    tag: u8 = 0,
    val: u128 = 0,
};

pub fn toCompact(op: ir.IrOperand) CompactIrOperand {
    return switch (op) {
        .none => .{ .tag = 0, .val = 0 },
        .vreg => |v| .{ .tag = 1, .val = v },
        .imm_i32 => |v| .{ .tag = 2, .val = @as(u128, @as(u64, @bitCast(@as(i64, v)))) },
        .imm_i64 => |v| .{ .tag = 3, .val = @as(u128, @as(u64, @bitCast(v))) },
        .imm_f32 => |v| .{ .tag = 4, .val = @as(u128, @as(u32, @bitCast(v))) },
        .imm_f64 => |v| .{ .tag = 5, .val = @as(u128, @as(u64, @bitCast(v))) },
        .imm_v128 => |v| .{ .tag = 6, .val = v },
        .local => |v| .{ .tag = 7, .val = v },
        .stack_slot => |v| .{ .tag = 8, .val = v },
    };
}

// The compact form stores the operand bit pattern (sign-extended to
// 128 bits for imm_i32, zero-extended for the rest), so the way back
// truncates to the operand width and bit-casts. A range-checked cast
// here would reject every negative immediate - the ref.null of the
// funcref and externref classes carries -1 as its imm_i64 operand.
pub fn fromCompact(cop: CompactIrOperand) ir.IrOperand {
    return switch (cop.tag) {
        1 => .{ .vreg = @intCast(cop.val) },
        2 => .{ .imm_i32 = @bitCast(@as(u32, @truncate(cop.val))) },
        3 => .{ .imm_i64 = @bitCast(@as(u64, @truncate(cop.val))) },
        4 => .{ .imm_f32 = @bitCast(@as(u32, @intCast(cop.val))) },
        5 => .{ .imm_f64 = @bitCast(@as(u64, @intCast(cop.val))) },
        6 => .{ .imm_v128 = cop.val },
        7 => .{ .local = @intCast(cop.val) },
        8 => .{ .stack_slot = @intCast(cop.val) },
        else => .none,
    };
}

pub const SsaValue = struct {
    id: u32,
    ty: SsaType,
};

pub const SsaInstruction = struct {
    op: SsaOpcode,
    dst: ?SsaValue = null,
    args: [3]?SsaValue = [_]?SsaValue{ null, null, null },

    // For constants
    imm: u64 = 0,

    original_op: ?ir.IrOpcode = null,
    orig_dst: CompactIrOperand = .{},
    orig_src1: CompactIrOperand = .{},
    orig_src2: CompactIrOperand = .{},
    orig_extra: u64 = 0,
    orig_alignment: u32 = 0,
    orig_wasm_pc: u32 = 0,
    orig_invert_cond: bool = false,
    orig_arg_start: u32 = 0,
    orig_arg_len: u16 = 0,
    orig_mem_idx: u16 = 0,
    escapes: bool = true,
};

pub const BasicBlock = struct {
    id: u32,
    allocator: std.mem.Allocator,
    instructions: std.ArrayList(SsaInstruction) = .empty,
    predecessors: std.ArrayList(*BasicBlock) = .empty,
    successors: std.ArrayList(*BasicBlock) = .empty,

    // Dominator tree
    idom: ?*BasicBlock = null,
    dom_children: std.ArrayList(*BasicBlock) = .empty,
    is_loop_header: bool = false,
    terminator: ir.BasicBlock.TerminatorKind = .fallthrough,
    wasm_pc: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, id: u32) BasicBlock {
        return .{
            .id = id,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *BasicBlock) void {
        self.instructions.deinit(self.allocator);
        self.predecessors.deinit(self.allocator);
        self.successors.deinit(self.allocator);
        self.dom_children.deinit(self.allocator);
    }
};
