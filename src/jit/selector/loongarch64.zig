const std = @import("std");
const jit = @import("../../jit_impl.zig");
const ArrayList = jit.ArrayList;
const IrInstr = jit.IrInstr;
const ControlFlowGraph = jit.ControlFlowGraph;

const scalar = @import("scalar.zig");
const la_mem = @import("loongarch64_mem.zig");
const MachInstr = scalar.MachInstr;

const LA_T0 = la_mem.LA_T0;
const LA_FP = la_mem.LA_FP;
const LA_A0 = la_mem.LA_A0;
const resolveDstLoongArch64 = la_mem.resolveDstLoongArch64;
const storeIfSpilled = la_mem.storeIfSpilled;
const loongArch64MaterializeOperand = la_mem.loongArch64MaterializeOperand;

/// LoongArch 64-bit Mach instruction selection: the founding
/// subset of the backend. Frame access (locals), integer
/// constants, i32/i64 add and subtract, moves, returns, and the
/// structural kinds the shared pipeline emits around them (block
/// labels, epoch checks, unconditional jumps, nop, unreachable)
/// are selected; every other IR operation is refused with
/// error.UnsupportedLoongArchOp, which the compile driver turns
/// into a per-function interpreter fallback. Nothing is silently
/// dropped and nothing is approximated: the two hand-rolled
/// LoongArch pipelines discarded unknown operations without a
/// word, and the production path must never inherit that
/// behavior.
///
/// Two scope boundaries are enforced here, by name:
/// - Spilled allocations are refused with
///   error.UnsupportedLoongArchSpill. The production driver
///   already refuses spills before selection; this guard keeps
///   the selector sound under every entry point, because the
///   single scratch register (see loongarch64_mem.zig) cannot
///   reload a spilled operand while another operand of the same
///   instruction also needs materializing. The frame layout
///   already reserves the spill area, so lifting the guard is a
///   matter of widening this selector, not of new frame design.
/// - Control flow beyond straight-line code (branches, loops),
///   memory operations, calls, and the GC/EH surface are the
///   follow-up unit's widening; their IR operations refuse here.
pub fn selectInstructionsLoongArch64(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    imported_funcs: u32,
    num_locals: u32,
    ic_index_offset: u32,
) !ArrayList(MachInstr) {
    _ = imported_funcs;
    _ = ic_index_offset;

    for (reg_map) |phys| {
        if (phys >= la_mem.LA_SPILL_BASE) return error.UnsupportedLoongArchSpill;
    }

    var output = ArrayList(MachInstr).init(allocator);
    errdefer output.deinit();

    const use_custom_order = cfg.block_layout_order.items.len == cfg.blocks.items.len;
    const total_blocks = cfg.blocks.items.len;
    for (0..total_blocks) |order_idx| {
        const bb_idx: usize = if (use_custom_order) cfg.block_layout_order.items[order_idx] else order_idx;
        const bb = cfg.blocks.items[bb_idx];
        try output.append(.{ .kind = .label, .jump_target = @intCast(bb_idx) });

        if (bb_idx == 0 or bb.is_loop_header) {
            try output.append(.{ .kind = .epoch_check });
        }

        for (bb.instructions.items) |instr| {
            switch (instr.op) {
                .const_i32 => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    try output.append(.{ .kind = .mov_imm, .rd = dst, .imm = instr.src1.imm_i32, .op_size = 32 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .const_i64, .ref_null => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    try output.append(.{ .kind = .mov_imm64, .rd = dst, .imm = instr.src1.imm_i64, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .load_local => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const local_idx = instr.src1.local;
                    try output.append(.{
                        .kind = .load_mem,
                        .rd = dst,
                        .rn = LA_FP,
                        .mem_offset = -@as(i32, @intCast((local_idx + 1) * 8)),
                        .op_size = 64,
                    });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .store_local => {
                    const local_idx = instr.dst.local;
                    const src = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 64);
                    try output.append(.{
                        .kind = .store_mem,
                        .rd = src,
                        .rn = LA_FP,
                        .mem_offset = -@as(i32, @intCast((local_idx + 1) * 8)),
                        .op_size = 64,
                    });
                },
                .i32_add, .i64_add, .i32_sub, .i64_sub => {
                    try selectAddSub(&output, instr, reg_map, num_locals);
                },
                .mov => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const src = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 64);
                    if (dst != src) try output.append(.{ .kind = .mov_reg, .rd = dst, .rn = src, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .nop => try output.append(.{ .kind = .nop }),
                .jump => {
                    const target: u32 = if (instr.extra == 0 and instr.src1 == .imm_i32 and instr.src1.imm_i32 >= 0)
                        @intCast(instr.src1.imm_i32)
                    else
                        @intCast(instr.extra);
                    try output.append(.{ .kind = .jmp, .jump_target = target });
                },
                .unreachable_trap => try output.append(.{ .kind = .ud2 }),
                .ret => {
                    if (instr.src1 != .none) {
                        const src = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_A0, 64);
                        if (src != LA_A0) try output.append(.{ .kind = .mov_reg, .rd = LA_A0, .rn = src, .op_size = 64 });
                    }
                    try output.append(.{ .kind = .jmp, .jump_target = 0xFFFFFFFE });
                },
                else => return error.UnsupportedLoongArchOp,
            }
        }
        const next_idx: u32 = if (order_idx + 1 < total_blocks)
            (if (use_custom_order) cfg.block_layout_order.items[order_idx + 1] else @as(u32, @intCast(order_idx + 1)))
        else
            std.math.maxInt(u32);
        switch (bb.terminator) {
            .jump, .fallthrough => {
                if (bb.successors[0]) |target| {
                    if (target != next_idx) try output.append(.{ .kind = .jmp, .jump_target = target });
                }
            },
            .branch => {
                if (bb.successors[1]) |target_false| {
                    if (target_false != next_idx) try output.append(.{ .kind = .jmp, .jump_target = target_false });
                }
            },
            else => {},
        }
    }
    return output;
}

/// i32/i64 add and subtract. When both operands are immediates
/// the result is folded at selection time: the backend has a
/// single scratch register, so materializing two immediates for
/// one instruction would clobber the first with the second.
fn selectAddSub(
    output: *ArrayList(MachInstr),
    instr: IrInstr,
    reg_map: []const u8,
    num_locals: u32,
) !void {
    const is64 = instr.op == .i64_add or instr.op == .i64_sub;
    const op_size: u8 = if (is64) 64 else 32;
    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
    if (instr.src1 == .imm_i32 or instr.src1 == .imm_i64) {
        if (instr.src2 == .imm_i32 or instr.src2 == .imm_i64) {
            const a: i64 = if (instr.src1 == .imm_i32) instr.src1.imm_i32 else instr.src1.imm_i64;
            const b: i64 = if (instr.src2 == .imm_i32) instr.src2.imm_i32 else instr.src2.imm_i64;
            const folded: i64 = if (instr.op == .i32_add or instr.op == .i64_add)
                a +% b
            else
                a -% b;
            if (is64) {
                try output.append(.{ .kind = .mov_imm64, .rd = dst, .imm = folded, .op_size = 64 });
            } else {
                const folded32: i32 = @truncate(folded);
                try output.append(.{ .kind = .mov_imm, .rd = dst, .imm = folded32, .op_size = 32 });
            }
            try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            return;
        }
    }
    const rn = try loongArch64MaterializeOperand(output, instr.src1, reg_map, num_locals, LA_T0, op_size);
    const rm = try loongArch64MaterializeOperand(output, instr.src2, reg_map, num_locals, LA_T0, op_size);
    const kind: scalar.MachInstrKind = if (instr.op == .i32_add or instr.op == .i64_add) .add_reg else .sub_reg;
    try output.append(.{ .kind = kind, .rd = dst, .rn = rn, .rm = rm, .op_size = op_size });
    try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
}
