const std = @import("std");
const jit = @import("../../jit_impl.zig");
const scalar = @import("scalar.zig");
const mach = @import("mach.zig");
const la_mem = @import("loongarch64_mem.zig");

const ArrayList = jit.ArrayList;
const IrInstr = jit.IrInstr;
const ControlFlowGraph = jit.ControlFlowGraph;
const MachInstr = scalar.MachInstr;

const LA_T0 = la_mem.LA_T0;
const LA_T1 = la_mem.LA_T1;
const LA_A0 = la_mem.LA_A0;
const resolveDstLoongArch64 = la_mem.resolveDstLoongArch64;
const storeIfSpilled = la_mem.storeIfSpilled;
const loongArch64MaterializeOperand = la_mem.loongArch64MaterializeOperand;

/// Stages the extended-arity arguments of a call into the
/// context's extra_call_args slots, starting at slot `start_idx`
/// (2 for direct calls, whose first two arguments travel in
/// rn/rm; 1 for indirect calls, whose first argument travels in
/// rm). Mirrors the riscv64 selector's helper of the same name.
fn emitStoreExtraArgsLoongArch64(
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
        const reg = try loongArch64MaterializeOperand(output, .{ .vreg = ev }, reg_map, num_locals, LA_T0, 64);
        try output.append(.{
            .kind = .store_extra_arg,
            .rn = reg,
            .imm = @intCast(slot_idx),
            .mem_offset = ctx_slot,
        });
        slot_idx += 1;
    }
}

/// Parameter count of a defined callee, resolved through the
/// module's type table, as on riscv64.
fn directParamCountLoongArch64(cfg: *const ControlFlowGraph, imported_funcs: u32, callee_func_idx: u64) usize {
    const mod = cfg.module orelse return 0;
    const f_idx = callee_func_idx - imported_funcs;
    if (f_idx >= mod.functions.len) return 0;
    const type_idx = mod.functions[f_idx];
    if (type_idx < mod.types.len and mod.types[type_idx].def == .func) {
        return mod.types[type_idx].def.func.params.len;
    }
    return 0;
}

/// LoongArch64 selection for calls and the runtime-helper
/// instructions (global_get, global_set, tls_base), mirroring
/// the riscv64 GC/EH selector's shapes. The one structural
/// difference: where riscv64 compiles a deopt trap for a call it
/// cannot make (an imported callee, more than six parameters, a
/// tail call, a call_ref), this selector refuses with
/// error.UnsupportedLoongArchOp, because the LoongArch deopt
/// path is not wired; the compile driver then falls back to the
/// interpreter for the whole function, which is the sound
/// outcome. Returns true when the instruction was handled.
pub fn selectCallsLoongArch64(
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
                directParamCountLoongArch64(cfg, imported_funcs, callee_func_idx)
            else
                0;
            if (callee_func_idx < imported_funcs or param_count > 6) {
                return error.UnsupportedLoongArchOp;
            }
            try emitStoreExtraArgsLoongArch64(output, cfg, instr, reg_map, num_locals, ctx_slot, 2);
            const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
            const rn = if (instr.src1 != .none) try loongArch64MaterializeOperand(output, instr.src1, reg_map, num_locals, LA_T0, 64) else 0;
            const rm = if (instr.src2 != .none) try loongArch64MaterializeOperand(output, instr.src2, reg_map, num_locals, LA_T1, 64) else 0;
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
            return true;
        },
        .call_indirect => {
            if (instr.arg_len > 3) return error.UnsupportedLoongArchOp;
            const extra_cnt: u2 = @intCast(instr.arg_len);
            try emitStoreExtraArgsLoongArch64(output, cfg, instr, reg_map, num_locals, ctx_slot, 1);
            const idx = try loongArch64MaterializeOperand(output, instr.src1, reg_map, num_locals, LA_T0, 32);
            const has_arg = instr.src2 != .none;
            const arg0 = if (has_arg) try loongArch64MaterializeOperand(output, instr.src2, reg_map, num_locals, LA_T1, 64) else 0;
            const ic_index = try std.math.add(u32, ic_index_offset, instr.alignment);
            const dst = if (instr.dst == .none) LA_A0 else resolveDstLoongArch64(instr.dst, reg_map, LA_T1);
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
            return true;
        },
        .global_get => {
            if (mach.globalAccessStaysDeopt(cfg, instr)) return false;
            const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
            try output.append(.{ .kind = .global_get_helper, .rd = dst, .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
            try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            return true;
        },
        .tls_base => {
            const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
            try output.append(.{ .kind = .tls_base_helper, .rd = dst, .mem_offset = ctx_slot });
            try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
            return true;
        },
        .global_set => {
            if (mach.globalAccessStaysDeopt(cfg, instr)) return false;
            const val = try loongArch64MaterializeOperand(output, instr.src1, reg_map, num_locals, LA_T0, 64);
            try output.append(.{ .kind = .global_set_helper, .rn = val, .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
            return true;
        },
        else => return false,
    }
}
