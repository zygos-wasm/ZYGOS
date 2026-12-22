const std = @import("std");
const jit = @import("../../jit_impl.zig");
const ArrayList = jit.ArrayList;
const IrInstr = jit.IrInstr;
const ControlFlowGraph = jit.ControlFlowGraph;

const scalar = @import("scalar.zig");
const rv_mem = @import("riscv64_mem.zig");
const MachInstr = scalar.MachInstr;

const RV_T0 = rv_mem.RV_T0;
const RV_T1 = rv_mem.RV_T1;
const RV_T2 = rv_mem.RV_T2;
const RV_A0 = rv_mem.RV_A0;
const resolveDstRiscV64 = rv_mem.resolveDstRiscV64;
const storeIfSpilled = rv_mem.storeIfSpilled;
const riscv64MaterializeOperand = rv_mem.riscv64MaterializeOperand;

fn emitStoreExtraArgs(
    output: *ArrayList(MachInstr),
    cfg: *const ControlFlowGraph,
    instr: IrInstr,
    reg_map: []const u8,
    num_locals: u32,
    ctx_slot: i32,
    start_idx: usize,
) !void {
    if (instr.arg_len == 0) return;
    const end_idx = @min(cfg.extra_args.items.len, @as(usize, instr.arg_start) + @as(usize, instr.arg_len));
    var slot_idx: usize = start_idx;
    for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
        const reg = try riscv64MaterializeOperand(output, .{ .vreg = ev }, reg_map, num_locals, RV_T0, 64);
        try output.append(.{
            .kind = .store_extra_arg,
            .rn = reg,
            .imm = @intCast(slot_idx),
            .mem_offset = ctx_slot,
        });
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

pub fn selectGcEhOrCallRiscV64(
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
            const param_count = if (callee_func_idx >= imported_funcs)
                directParamCount(cfg, imported_funcs, callee_func_idx)
            else
                0;
            if (callee_func_idx >= imported_funcs and param_count <= 6) {
                try emitStoreExtraArgs(output, cfg, instr, reg_map, num_locals, ctx_slot, 2);
                const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                const rn = if (instr.src1 != .none) try riscv64MaterializeOperand(output, instr.src1, reg_map, num_locals, RV_T1, 64) else 0;
                const rm = if (instr.src2 != .none) try riscv64MaterializeOperand(output, instr.src2, reg_map, num_locals, RV_T2, 64) else 0;
                try output.append(.{
                    .kind = .call_direct,
                    .rd = dst,
                    .rn = rn,
                    .rm = rm,
                    .has_index = (instr.dst != .none),
                    .imm = @intCast(param_count),
                    .mem_offset = ctx_slot,
                    .jump_target = @intCast(callee_func_idx),
                    .op_size = if (has_local_unwind) 0 else 1,
                });
                if (instr.dst != .none) try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            } else {
                try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
            }
            return true;
        },
        .return_call => {
            const callee_func_idx = instr.extra;
            const param_count = if (callee_func_idx >= imported_funcs)
                directParamCount(cfg, imported_funcs, callee_func_idx)
            else
                0;
            if (callee_func_idx >= imported_funcs and param_count <= 6) {
                try emitStoreExtraArgs(output, cfg, instr, reg_map, num_locals, ctx_slot, 2);
                const rn = if (instr.src1 != .none) try riscv64MaterializeOperand(output, instr.src1, reg_map, num_locals, RV_T1, 64) else 0;
                const rm = if (instr.src2 != .none) try riscv64MaterializeOperand(output, instr.src2, reg_map, num_locals, RV_T2, 64) else 0;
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
            const extra_cnt: u2 = @intCast(instr.arg_len);
            try emitStoreExtraArgs(output, cfg, instr, reg_map, num_locals, ctx_slot, 1);
            const idx = try riscv64MaterializeOperand(output, instr.src1, reg_map, num_locals, RV_T1, 32);
            const has_arg = instr.src2 != .none;
            const arg0 = if (has_arg) try riscv64MaterializeOperand(output, instr.src2, reg_map, num_locals, RV_T2, 64) else 0;
            const ic_index = try std.math.add(u32, ic_index_offset, instr.alignment);
            if (instr.op == .call_indirect) {
                const dst = if (instr.dst == .none) RV_A0 else resolveDstRiscV64(instr.dst, reg_map, RV_T2);
                const op_flags: u8 = (if (instr.dst != .none) @as(u8, 1) else 0) | (if (!has_local_unwind) @as(u8, 0x80) else 0);
                try output.append(.{
                    .kind = .call_indirect_ic,
                    .rd = dst,
                    .rn = idx,
                    .rm = arg0,
                    .has_index = has_arg,
                    .scale = extra_cnt,
                    .imm = @intCast(instr.extra),
                    .jump_target = ic_index,
                    .mem_offset = ctx_slot,
                    .op_size = op_flags,
                });
                if (instr.dst != .none) try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            } else {
                try output.append(.{
                    .kind = .tail_call_indirect_ic,
                    .rn = idx,
                    .rm = arg0,
                    .has_index = has_arg,
                    .scale = extra_cnt,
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
            const extra_cnt: u2 = @intCast(instr.arg_len);
            try emitStoreExtraArgs(output, cfg, instr, reg_map, num_locals, ctx_slot, 1);
            const ref_reg = try riscv64MaterializeOperand(output, instr.src1, reg_map, num_locals, RV_T1, 64);
            const has_arg = instr.src2 != .none;
            const arg0 = if (has_arg) try riscv64MaterializeOperand(output, instr.src2, reg_map, num_locals, RV_T2, 64) else 0;
            const ic_index = try std.math.add(u32, ic_index_offset, instr.alignment);
            if (instr.op == .call_ref) {
                const dst = if (instr.dst == .none) RV_A0 else resolveDstRiscV64(instr.dst, reg_map, RV_T2);
                const op_flags: u8 = (if (instr.dst != .none) @as(u8, 1) else 0) | (if (!has_local_unwind) @as(u8, 0x80) else 0);
                try output.append(.{
                    .kind = .call_ref_helper,
                    .rd = dst,
                    .rn = ref_reg,
                    .rm = arg0,
                    .has_index = has_arg,
                    .scale = extra_cnt,
                    .imm = @intCast(instr.extra),
                    .jump_target = ic_index,
                    .mem_offset = ctx_slot,
                    .op_size = op_flags,
                });
                if (instr.dst != .none) try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            } else {
                try output.append(.{
                    .kind = .tail_call_ref_helper,
                    .rn = ref_reg,
                    .rm = arg0,
                    .has_index = has_arg,
                    .scale = extra_cnt,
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
            const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
            try output.append(.{ .kind = .load_exception_param_helper, .rd = dst, .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
            try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            return true;
        },
        .store_exception_param => {
            const src = try riscv64MaterializeOperand(output, instr.src1, reg_map, num_locals, RV_T0, 64);
            try output.append(.{ .kind = .store_exception_param_helper, .rn = src, .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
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
            const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
            try output.append(.{ .kind = .check_exception_tag_helper, .rd = dst, .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
            try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            return true;
        },
        .check_exception_unwind => {
            try output.append(.{ .kind = .check_exception_unwind_helper, .jump_target = @intCast(instr.extra), .mem_offset = ctx_slot });
            return true;
        },
        .struct_new, .gc_struct_new => {
            try emitStoreExtraArgs(output, cfg, instr, reg_map, num_locals, ctx_slot, 2);
            const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
            const f0 = if (instr.src1 != .none) try riscv64MaterializeOperand(output, instr.src1, reg_map, num_locals, RV_T1, 64) else 0;
            const f1 = if (instr.src2 != .none) try riscv64MaterializeOperand(output, instr.src2, reg_map, num_locals, RV_T2, 64) else 0;
            const type_meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{
                .kind = if (instr.arg_len > 0) .gc_struct_new_many_helper else .gc_struct_new_helper,
                .rd = dst,
                .rn = f0,
                .rm = f1,
                .has_index = (instr.src1 != .none),
                .imm = @bitCast(type_meta),
                .mem_offset = ctx_slot,
                .op_size = if (instr.src2 != .none) 2 else if (instr.src1 != .none) 1 else 0,
            });
            try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            return true;
        },
        .struct_get, .gc_struct_get => {
            const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
            const obj = try riscv64MaterializeOperand(output, instr.src1, reg_map, num_locals, RV_T1, 64);
            const meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{ .kind = .gc_struct_get_helper, .rd = dst, .rn = obj, .imm = @bitCast(meta), .mem_offset = ctx_slot });
            try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            return true;
        },
        .global_get => {
            if (@import("mach.zig").globalAccessStaysDeopt(cfg, instr)) return false;
            const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
            try output.append(.{ .kind = .global_get_helper, .rd = dst, .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
            try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            return true;
        },
        .tls_base => {
            const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
            try output.append(.{ .kind = .tls_base_helper, .rd = dst, .mem_offset = ctx_slot });
            try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            return true;
        },
        .ref_func => {
            const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
            try output.append(.{ .kind = .ref_func_helper, .rd = dst, .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
            try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            return true;
        },
        .ref_as_non_null => {
            const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
            const val = try riscv64MaterializeOperand(output, instr.src1, reg_map, num_locals, RV_T1, 64);
            try output.append(.{ .kind = .ref_as_non_null_helper, .rd = dst, .rn = val, .imm = @bitCast(instr.extra), .mem_offset = ctx_slot });
            try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            return true;
        },
        .global_set => {
            if (@import("mach.zig").globalAccessStaysDeopt(cfg, instr)) return false;
            const val = try riscv64MaterializeOperand(output, instr.src1, reg_map, num_locals, RV_T1, 64);
            try output.append(.{ .kind = .global_set_helper, .rn = val, .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
            return true;
        },
        .struct_set, .gc_struct_set => {
            const obj = try riscv64MaterializeOperand(output, instr.src1, reg_map, num_locals, RV_T1, 64);
            const val = try riscv64MaterializeOperand(output, instr.src2, reg_map, num_locals, RV_T2, 64);
            const meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{ .kind = .gc_struct_set_helper, .rn = obj, .rm = val, .imm = @bitCast(meta), .mem_offset = ctx_slot });
            return true;
        },
        .array_new, .gc_array_new => {
            const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
            const init_r = if (instr.src1 != .none) try riscv64MaterializeOperand(output, instr.src1, reg_map, num_locals, RV_T1, 64) else 0;
            const len_r = try riscv64MaterializeOperand(output, instr.src2, reg_map, num_locals, RV_T2, 32);
            const meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{
                .kind = .gc_array_new_helper,
                .rd = dst,
                .rn = init_r,
                .rm = len_r,
                .has_index = (instr.src1 != .none),
                .imm = @bitCast(meta),
                .mem_offset = ctx_slot,
            });
            try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            return true;
        },
        .array_get, .gc_array_get => {
            const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
            const obj = try riscv64MaterializeOperand(output, instr.src1, reg_map, num_locals, RV_T1, 64);
            const idx = try riscv64MaterializeOperand(output, instr.src2, reg_map, num_locals, RV_T2, 32);
            const meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{ .kind = .gc_array_get_helper, .rd = dst, .rn = obj, .rm = idx, .imm = @bitCast(meta), .mem_offset = ctx_slot });
            try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            return true;
        },
        .array_set, .gc_array_set => {
            const obj = try riscv64MaterializeOperand(output, instr.src1, reg_map, num_locals, RV_T0, 64);
            const idx = try riscv64MaterializeOperand(output, instr.src2, reg_map, num_locals, RV_T1, 32);
            const val_r = try riscv64MaterializeOperand(output, .{ .vreg = @intCast(instr.extra) }, reg_map, num_locals, RV_T2, 64);
            try output.append(.{ .kind = .gc_array_set_helper, .rd = val_r, .rn = obj, .rm = idx, .jump_target = instr.alignment, .mem_offset = ctx_slot });
            return true;
        },
        .array_len => {
            const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
            const obj = try riscv64MaterializeOperand(output, instr.src1, reg_map, num_locals, RV_T1, 64);
            try output.append(.{ .kind = .gc_array_len_helper, .rd = dst, .rn = obj, .mem_offset = ctx_slot });
            try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            return true;
        },
        .ref_test, .ref_cast => {
            const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
            const ref_r = try riscv64MaterializeOperand(output, instr.src1, reg_map, num_locals, RV_T1, 64);
            const meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{
                .kind = if (instr.op == .ref_test) .gc_ref_test_helper else .gc_ref_cast_helper,
                .rd = dst,
                .rn = ref_r,
                .imm = @bitCast(meta),
                .mem_offset = ctx_slot,
            });
            try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            return true;
        },
        else => return false,
    }
}
