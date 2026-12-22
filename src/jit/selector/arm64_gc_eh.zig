const std = @import("std");
const jit = @import("../../jit_impl.zig");
const ArrayList = jit.ArrayList;
const IrOperand = jit.IrOperand;
const IrInstr = jit.IrInstr;
const ControlFlowGraph = jit.ControlFlowGraph;

const scalar = @import("scalar.zig");
const MachInstr = scalar.MachInstr;
const resolveRegGeneric = scalar.resolveRegGeneric;

fn matOp(output: *ArrayList(MachInstr), op: IrOperand, reg_map: []const u8, scratch: u8, op_size: u8) !u8 {
    switch (op) {
        .vreg => |v| return if (v < reg_map.len) reg_map[v] else scratch,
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

fn emitStoreExtraArgsArm64(
    output: *ArrayList(MachInstr),
    cfg: *const ControlFlowGraph,
    instr: IrInstr,
    reg_map: []const u8,
    ctx_slot: i32,
    start_idx: usize,
) !void {
    if (instr.arg_len == 0) return;
    const end_idx = @min(cfg.extra_args.items.len, @as(usize, instr.arg_start) + @as(usize, instr.arg_len));
    var slot_idx: usize = start_idx;
    for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
        const reg = try matOp(output, .{ .vreg = ev }, reg_map, 13, 64);
        try output.append(.{ .kind = .store_extra_arg, .rn = reg, .imm = @intCast(slot_idx), .mem_offset = ctx_slot });
        slot_idx += 1;
    }
}

fn directParamCount(cfg: *const ControlFlowGraph, imported_funcs: u32, callee_func_idx: u64) usize {
    const mod = cfg.module orelse return 0;
    const f_idx = callee_func_idx - imported_funcs;
    if (f_idx >= mod.functions.len) return 0;
    const type_idx = mod.functions[f_idx];
    if (type_idx < mod.types.len and mod.types[type_idx].def == .func) {
        return mod.types[type_idx].def.func.params.len;
    }
    return 0;
}

pub fn selectGcEhOrCallArm64(
    instr: IrInstr,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    imported_funcs: u32,
    num_locals: u32,
    ic_index_offset: u32,
    has_local_unwind: bool,
    output: *ArrayList(MachInstr),
) !bool {
    const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
    switch (instr.op) {
        .call => {
            const callee_func_idx = instr.extra;
            const param_count = if (callee_func_idx >= imported_funcs) directParamCount(cfg, imported_funcs, callee_func_idx) else 0;
            if (callee_func_idx >= imported_funcs and param_count <= 6) {
                try emitStoreExtraArgsArm64(output, cfg, instr, reg_map, ctx_slot, 2);
                const dst = resolveRegGeneric(instr.dst, reg_map, 0);
                const rn = if (instr.src1 != .none) try matOp(output, instr.src1, reg_map, 14, 64) else 0;
                const rm = if (instr.src2 != .none) try matOp(output, instr.src2, reg_map, 15, 64) else 0;
                try output.append(.{
                    .kind = .call_direct,
                    .rd = dst,
                    .rn = rn,
                    .rm = rm,
                    .has_index = (instr.dst != .none),
                    .imm = @intCast(param_count),
                    .mem_offset = ctx_slot,
                    .jump_target = @intCast(callee_func_idx),
                });
                if (!has_local_unwind) try output.append(.{ .kind = .check_exception_unwind_helper, .jump_target = 0xFFFFFFFE, .mem_offset = ctx_slot });
            } else {
                try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
            }
            return true;
        },
        .return_call => {
            const callee_func_idx = instr.extra;
            const param_count = if (callee_func_idx >= imported_funcs) directParamCount(cfg, imported_funcs, callee_func_idx) else 0;
            if (callee_func_idx >= imported_funcs and param_count <= 6) {
                try emitStoreExtraArgsArm64(output, cfg, instr, reg_map, ctx_slot, 2);
                const rn = if (instr.src1 != .none) try matOp(output, instr.src1, reg_map, 14, 64) else 0;
                const rm = if (instr.src2 != .none) try matOp(output, instr.src2, reg_map, 15, 64) else 0;
                try output.append(.{
                    .kind = .tail_call_direct,
                    .rn = rn,
                    .rm = rm,
                    .imm = @intCast(param_count),
                    .mem_offset = ctx_slot,
                    .jump_target = @intCast(callee_func_idx),
                });
            } else {
                try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
            }
            return true;
        },
        .call_indirect, .return_call_indirect => {
            if (instr.arg_len > 3) {
                try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
                return true;
            }
            try emitStoreExtraArgsArm64(output, cfg, instr, reg_map, ctx_slot, 1);
            const idx = try matOp(output, instr.src1, reg_map, 14, 32);
            const has_arg = instr.src2 != .none;
            const arg0 = if (has_arg) try matOp(output, instr.src2, reg_map, 15, 64) else 0;
            const ic_index = try std.math.add(u32, ic_index_offset, instr.alignment);
            if (instr.op == .call_indirect) {
                const dst = if (instr.dst == .none) 0 else resolveRegGeneric(instr.dst, reg_map, 0);
                try output.append(.{
                    .kind = .call_indirect_ic,
                    .rd = dst,
                    .rn = idx,
                    .rm = arg0,
                    .has_index = has_arg,
                    .scale = @intCast(@min(instr.arg_len, 3)),
                    .imm = @intCast(instr.extra),
                    .jump_target = ic_index,
                    .mem_offset = ctx_slot,
                    .op_size = if (instr.dst != .none) 1 else 0,
                });
                if (!has_local_unwind) try output.append(.{ .kind = .check_exception_unwind_helper, .jump_target = 0xFFFFFFFE, .mem_offset = ctx_slot });
            } else {
                try output.append(.{
                    .kind = .tail_call_indirect_ic,
                    .rn = idx,
                    .rm = arg0,
                    .has_index = has_arg,
                    .scale = @intCast(@min(instr.arg_len, 3)),
                    .imm = @intCast(instr.extra),
                    .jump_target = ic_index,
                    .mem_offset = ctx_slot,
                });
            }
            return true;
        },
        .call_ref, .return_call_ref => {
            if (instr.arg_len > 3) {
                try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
                return true;
            }
            try emitStoreExtraArgsArm64(output, cfg, instr, reg_map, ctx_slot, 1);
            const ref_reg = try matOp(output, instr.src1, reg_map, 14, 64);
            const has_arg = instr.src2 != .none;
            const arg0 = if (has_arg) try matOp(output, instr.src2, reg_map, 15, 64) else 0;
            const ic_index = try std.math.add(u32, ic_index_offset, instr.alignment);
            if (instr.op == .call_ref) {
                const dst = if (instr.dst == .none) 0 else resolveRegGeneric(instr.dst, reg_map, 0);
                try output.append(.{
                    .kind = .call_ref_helper,
                    .rd = dst,
                    .rn = ref_reg,
                    .rm = arg0,
                    .has_index = has_arg,
                    .scale = @intCast(@min(instr.arg_len, 3)),
                    .imm = @intCast(instr.extra),
                    .jump_target = ic_index,
                    .mem_offset = ctx_slot,
                    .op_size = if (instr.dst != .none) 1 else 0,
                });
                if (!has_local_unwind) try output.append(.{ .kind = .check_exception_unwind_helper, .jump_target = 0xFFFFFFFE, .mem_offset = ctx_slot });
            } else {
                try output.append(.{
                    .kind = .tail_call_ref_helper,
                    .rn = ref_reg,
                    .rm = arg0,
                    .has_index = has_arg,
                    .scale = @intCast(@min(instr.arg_len, 3)),
                    .imm = @intCast(instr.extra),
                    .jump_target = ic_index,
                    .mem_offset = ctx_slot,
                });
            }
            return true;
        },
        .throw_exception => {
            try output.append(.{ .kind = .throw_exception_helper, .imm = @intCast(instr.extra), .mem_offset = ctx_slot, .jump_target = instr.alignment });
            return true;
        },
        .rethrow_exception => {
            try output.append(.{ .kind = .rethrow_exception_helper, .imm = @intCast(instr.extra), .mem_offset = ctx_slot, .jump_target = instr.alignment });
            return true;
        },
        .load_exception_param => {
            try output.append(.{ .kind = .load_exception_param_helper, .rd = resolveRegGeneric(instr.dst, reg_map, 0), .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
            return true;
        },
        .store_exception_param => {
            try output.append(.{ .kind = .store_exception_param_helper, .rn = try matOp(output, instr.src1, reg_map, 14, 64), .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
            return true;
        },
        .try_begin => {
            try output.append(.{ .kind = .try_begin_helper, .mem_offset = ctx_slot });
            return true;
        },
        .try_end => {
            try output.append(.{ .kind = .try_end_helper, .mem_offset = ctx_slot });
            return true;
        },
        .clear_exception => {
            try output.append(.{ .kind = .clear_exception_helper, .mem_offset = ctx_slot });
            return true;
        },
        .check_exception_tag => {
            try output.append(.{ .kind = .check_exception_tag_helper, .rd = resolveRegGeneric(instr.dst, reg_map, 0), .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
            return true;
        },
        .check_exception_unwind => {
            try output.append(.{ .kind = .check_exception_unwind_helper, .jump_target = @intCast(instr.extra), .mem_offset = ctx_slot });
            return true;
        },
        .struct_new, .gc_struct_new => {
            try emitStoreExtraArgsArm64(output, cfg, instr, reg_map, ctx_slot, 2);
            const f0 = if (instr.src1 != .none) try matOp(output, instr.src1, reg_map, 14, 64) else 0;
            const f1 = if (instr.src2 != .none) try matOp(output, instr.src2, reg_map, 15, 64) else 0;
            const type_meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{
                .kind = if (instr.arg_len > 0) .gc_struct_new_many_helper else .gc_struct_new_helper,
                .rd = resolveRegGeneric(instr.dst, reg_map, 0),
                .rn = f0,
                .rm = f1,
                .has_index = (instr.src1 != .none),
                .imm = @bitCast(type_meta),
                .mem_offset = ctx_slot,
                .op_size = if (instr.src2 != .none) 2 else if (instr.src1 != .none) 1 else 0,
            });
            return true;
        },
        .struct_get, .gc_struct_get => {
            const meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{ .kind = .gc_struct_get_helper, .rd = resolveRegGeneric(instr.dst, reg_map, 0), .rn = try matOp(output, instr.src1, reg_map, 14, 64), .imm = @bitCast(meta), .mem_offset = ctx_slot });
            return true;
        },
        .struct_set, .gc_struct_set => {
            const meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{ .kind = .gc_struct_set_helper, .rn = try matOp(output, instr.src1, reg_map, 14, 64), .rm = try matOp(output, instr.src2, reg_map, 15, 64), .imm = @bitCast(meta), .mem_offset = ctx_slot });
            return true;
        },
        .array_new, .gc_array_new => {
            const meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{
                .kind = .gc_array_new_helper,
                .rd = resolveRegGeneric(instr.dst, reg_map, 0),
                .rn = if (instr.src1 != .none) try matOp(output, instr.src1, reg_map, 14, 64) else 0,
                .rm = try matOp(output, instr.src2, reg_map, 15, 32),
                .has_index = (instr.src1 != .none),
                .imm = @bitCast(meta),
                .mem_offset = ctx_slot,
            });
            return true;
        },
        .array_get, .gc_array_get => {
            const meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{ .kind = .gc_array_get_helper, .rd = resolveRegGeneric(instr.dst, reg_map, 0), .rn = try matOp(output, instr.src1, reg_map, 14, 64), .rm = try matOp(output, instr.src2, reg_map, 15, 32), .imm = @bitCast(meta), .mem_offset = ctx_slot });
            return true;
        },
        .array_set, .gc_array_set => {
            try output.append(.{
                .kind = .gc_array_set_helper,
                .rd = try matOp(output, .{ .vreg = @intCast(instr.extra) }, reg_map, 13, 64),
                .rn = try matOp(output, instr.src1, reg_map, 14, 64),
                .rm = try matOp(output, instr.src2, reg_map, 15, 32),
                .jump_target = instr.alignment,
                .mem_offset = ctx_slot,
            });
            return true;
        },
        .array_len => {
            try output.append(.{ .kind = .gc_array_len_helper, .rd = resolveRegGeneric(instr.dst, reg_map, 0), .rn = try matOp(output, instr.src1, reg_map, 14, 64), .mem_offset = ctx_slot });
            return true;
        },
        .global_get => {
            if (@import("mach.zig").globalAccessStaysDeopt(cfg, instr)) return false;
            try output.append(.{ .kind = .global_get_helper, .rd = resolveRegGeneric(instr.dst, reg_map, 0), .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
            return true;
        },
        .tls_base => {
            try output.append(.{ .kind = .tls_base_helper, .rd = resolveRegGeneric(instr.dst, reg_map, 0), .mem_offset = ctx_slot });
            return true;
        },
        .ref_func => {
            try output.append(.{ .kind = .ref_func_helper, .rd = resolveRegGeneric(instr.dst, reg_map, 0), .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
            return true;
        },
        .ref_as_non_null => {
            try output.append(.{ .kind = .ref_as_non_null_helper, .rd = resolveRegGeneric(instr.dst, reg_map, 0), .rn = try matOp(output, instr.src1, reg_map, 14, 64), .imm = @bitCast(instr.extra), .mem_offset = ctx_slot });
            return true;
        },
        .global_set => {
            if (@import("mach.zig").globalAccessStaysDeopt(cfg, instr)) return false;
            try output.append(.{ .kind = .global_set_helper, .rn = try matOp(output, instr.src1, reg_map, 14, 64), .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
            return true;
        },
        .ref_test, .ref_cast => {
            const meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{
                .kind = if (instr.op == .ref_test) .gc_ref_test_helper else .gc_ref_cast_helper,
                .rd = resolveRegGeneric(instr.dst, reg_map, 0),
                .rn = try matOp(output, instr.src1, reg_map, 14, 64),
                .imm = @bitCast(meta),
                .mem_offset = ctx_slot,
            });
            return true;
        },
        else => return false,
    }
}
