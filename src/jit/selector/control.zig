const std = @import("std");
const builtin = @import("builtin");
const module_pkg = @import("../../module.zig");
const Module = module_pkg.Module;

const jit = @import("../../jit_impl.zig");
const ArrayList = jit.ArrayList;
const IrInstr = jit.IrInstr;
const ControlFlowGraph = jit.ControlFlowGraph;

const scalar = @import("scalar.zig");
const x64_mem = @import("x64_mem.zig");
const control_gc = @import("control_gc.zig");
const memory = @import("memory.zig");
const simd = @import("simd.zig");
const peephole = @import("../peephole_superoptimizer.zig");
const x64_helpers = @import("x64_helpers.zig");
const gc_liveness = @import("../gc_liveness.zig");

const X64Reg = scalar.X64Reg;
const MachInstr = scalar.MachInstr;
const resolveReg = scalar.resolveReg;
const resolveRegGeneric = scalar.resolveRegGeneric;

pub fn isPurePrimitiveImport(module: *const Module, func_idx: u32) bool {
    var func_import_count: u32 = 0;
    for (module.imports) |imp| {
        if (imp.desc == .func) {
            if (func_import_count == func_idx) {
                const type_idx = imp.desc.func;
                if (type_idx >= module.types.len) return false;
                const sig = switch (module.types[type_idx].def) {
                    .func => |f| f,
                    else => return false,
                };
                for (sig.params) |p| {
                    switch (p) {
                        .i32, .i64 => {},
                        else => return false,
                    }
                }
                if (sig.results.len > 1) return false;
                if (sig.results.len == 1) {
                    switch (sig.results[0]) {
                        .i32, .i64 => {},
                        else => return false,
                    }
                }
                return sig.params.len <= 2;
            }
            func_import_count += 1;
        }
    }
    return false;
}

fn x64DirectParamCount(cfg: *const ControlFlowGraph, imported_funcs: u32, callee_func_idx: u64) usize {
    if (cfg.module) |mod| {
        const func_idx_in_module = callee_func_idx - imported_funcs;
        if (func_idx_in_module < mod.functions.len) {
            const type_idx = mod.functions[func_idx_in_module];
            if (type_idx < mod.types.len and mod.types[type_idx].def == .func) {
                return mod.types[type_idx].def.func.params.len;
            }
        }
    }
    return 0;
}

const x64MaterializeReg = control_gc.x64MaterializeReg;

fn emitStoreExtraArgsX64(output: *ArrayList(MachInstr), cfg: *const ControlFlowGraph, instr: IrInstr, reg_map: []const u8, num_locals: u32, start_slot: usize) !void {
    if (instr.arg_len == 0) return;
    const end_idx = @min(cfg.extra_args.items.len, @as(usize, instr.arg_start) + @as(usize, instr.arg_len));
    var slot_idx: usize = start_slot;
    for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
        try x64_mem.loadSpilledVregInto(output, ev, reg_map, num_locals, x64_mem.DST_SCRATCH);
        try output.append(.{ .kind = .store_extra_arg, .rn = resolveReg(.{ .vreg = ev }, reg_map), .imm = @intCast(slot_idx) });
        slot_idx += 1;
    }
}

pub fn selectControlAndCallX64(
    instr: IrInstr,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    imported_funcs: u32,
    num_locals: u32,
    ic_index_offset: u32,
    output: *ArrayList(MachInstr),
) !bool {
    return selectControlAndCallX64WithUnwind(instr, cfg, reg_map, imported_funcs, num_locals, ic_index_offset, false, output);
}

pub fn selectControlAndCallX64WithUnwind(
    instr: IrInstr,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    imported_funcs: u32,
    num_locals: u32,
    ic_index_offset: u32,
    has_local_unwind: bool,
    output: *ArrayList(MachInstr),
) !bool {
    // Spill materialization for the call/GC/EH family. The first
    // source is read through r10 by most cases and through r9 by a
    // few (exception parameter store), so a spilled first source is
    // loaded into both; the second source rides in r11. The array
    // operand of array_set rides in `extra` and resolves to r9, so
    // it is loaded last. A spilled destination leaves in r9 and is
    // stored back after the body (helper encodings write their
    // result register last, and the exception check preserves r9).
    try x64_mem.loadSpilledInto(output, instr.src1, reg_map, num_locals, x64_mem.SRC1_SCRATCH);
    try x64_mem.loadSpilledInto(output, instr.src2, reg_map, num_locals, x64_mem.SRC2_SCRATCH);
    try x64_mem.loadSpilledInto(output, instr.src1, reg_map, num_locals, x64_mem.DST_SCRATCH);
    if ((instr.op == .array_set or instr.op == .gc_array_set) and instr.extra <= std.math.maxInt(u16)) {
        try x64_mem.loadSpilledVregInto(output, @intCast(instr.extra), reg_map, num_locals, x64_mem.DST_SCRATCH);
    }
    const handled = try selectControlAndCallX64Body(instr, cfg, reg_map, imported_funcs, num_locals, ic_index_offset, has_local_unwind, output);
    if (handled) {
        try x64_mem.storeIfSpilledX64(output, instr.dst, reg_map, num_locals, x64_mem.DST_SCRATCH);
    }
    return handled;
}

fn selectControlAndCallX64Body(
    instr: IrInstr,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    imported_funcs: u32,
    num_locals: u32,
    ic_index_offset: u32,
    has_local_unwind: bool,
    output: *ArrayList(MachInstr),
) !bool {
    switch (instr.op) {
        .call => {
            const callee_func_idx = instr.extra;
            const dst = resolveReg(instr.dst, reg_map);
            const has_ret = (instr.dst != .none);
            if (callee_func_idx < imported_funcs) {
                var is_fast = false;
                var param_count: usize = 0;
                if (cfg.module) |mod| {
                    if (isPurePrimitiveImport(mod, @intCast(callee_func_idx))) {
                        var func_import_count: u32 = 0;
                        for (mod.imports) |imp| {
                            if (imp.desc == .func) {
                                if (func_import_count == callee_func_idx) {
                                    const type_idx = imp.desc.func;
                                    param_count = if (mod.types[type_idx].def == .func) mod.types[type_idx].def.func.params.len else 0;
                                    break;
                                }
                                func_import_count += 1;
                            }
                        }
                        if (param_count == 0 and instr.src1 == .none and instr.src2 == .none) {
                            is_fast = true;
                        } else if (param_count == 1 and instr.src1 != .none and instr.src2 == .none) {
                            is_fast = true;
                        } else if (param_count == 2 and instr.src1 != .none and instr.src2 != .none) {
                            is_fast = true;
                        }
                    }
                }
                if (is_fast) {
                    try materializeImmOperand(output, @backingInt(X64Reg.r10), instr.src1);
                    try materializeImmOperand(output, @backingInt(X64Reg.r11), instr.src2);
                    try output.append(.{
                        .kind = .call_fast_host,
                        .rd = dst,
                        .rn = if (instr.src1 != .none) scalar.resolveSrc1Reg(instr.src1, reg_map) else 0,
                        .rm = if (instr.src2 != .none) scalar.resolveSrc2Reg(instr.src2, reg_map) else 0,
                        .jump_target = @intCast(callee_func_idx),
                        .imm = @intCast(param_count),
                    });
                    if (has_ret and dst != @backingInt(X64Reg.rax)) {
                        try output.append(.{ .kind = .mov_reg, .rd = dst, .rn = @backingInt(X64Reg.rax) });
                    }
                    if (!has_local_unwind) try output.append(.{ .kind = .check_exception_unwind_helper, .jump_target = 0xFFFFFFFE });
                } else {
                    try output.append(.{
                        .kind = .deopt_trap,
                        .jump_target = instr.wasm_pc,
                        .imm = @intCast(num_locals),
                    });
                }
            } else {
                const param_count = x64DirectParamCount(cfg, imported_funcs, callee_func_idx);
                if (param_count > 6) {
                    try output.append(.{
                        .kind = .deopt_trap,
                        .jump_target = instr.wasm_pc,
                        .imm = @intCast(num_locals),
                    });
                    return true;
                }
                try emitStoreExtraArgsX64(output, cfg, instr, reg_map, num_locals, 2);
                try materializeImmOperand(output, @backingInt(X64Reg.r10), instr.src1);
                try materializeImmOperand(output, @backingInt(X64Reg.r11), instr.src2);
                try output.append(.{
                    .kind = .call_direct,
                    .rd = dst,
                    .rn = if (instr.src1 != .none) scalar.resolveSrc1Reg(instr.src1, reg_map) else 0,
                    .rm = if (instr.src2 != .none) scalar.resolveSrc2Reg(instr.src2, reg_map) else 0,
                    .jump_target = @intCast(callee_func_idx),
                    .imm = @intCast(param_count),
                });
                if (has_ret and dst != @backingInt(X64Reg.rax)) {
                    try output.append(.{ .kind = .mov_reg, .rd = dst, .rn = @backingInt(X64Reg.rax) });
                }
                if (!has_local_unwind) try output.append(.{ .kind = .check_exception_unwind_helper, .jump_target = 0xFFFFFFFE });
            }
            return true;
        },
        .return_call => {
            const callee_func_idx = instr.extra;
            const param_count = if (callee_func_idx >= imported_funcs) x64DirectParamCount(cfg, imported_funcs, callee_func_idx) else 99;
            const max_reg_tail: usize = if (builtin.os.tag == .windows) 3 else 5;
            if (callee_func_idx >= imported_funcs and param_count <= max_reg_tail) {
                try emitStoreExtraArgsX64(output, cfg, instr, reg_map, num_locals, 2);
                try materializeImmOperand(output, @backingInt(X64Reg.r10), instr.src1);
                try materializeImmOperand(output, @backingInt(X64Reg.r11), instr.src2);
                try output.append(.{
                    .kind = .tail_call_direct,
                    .rn = if (instr.src1 != .none) scalar.resolveSrc1Reg(instr.src1, reg_map) else 0,
                    .rm = if (instr.src2 != .none) scalar.resolveSrc2Reg(instr.src2, reg_map) else 0,
                    .jump_target = @intCast(callee_func_idx),
                    .imm = @intCast(param_count),
                });
            } else {
                try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
            }
            return true;
        },
        .return_call_indirect => {
            const total_params: usize = (if (instr.src2 != .none) @as(usize, 1) else 0) + instr.arg_len;
            const max_reg_tail: usize = if (builtin.os.tag == .windows) 3 else 4;
            if (total_params > max_reg_tail or instr.arg_len > 3) {
                try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
                return true;
            }
            try emitStoreExtraArgsX64(output, cfg, instr, reg_map, num_locals, 1);
            try materializeImmOperand(output, @backingInt(X64Reg.r10), instr.src1);
            try materializeImmOperand(output, @backingInt(X64Reg.r11), instr.src2);
            const ic_index = try std.math.add(u32, ic_index_offset, instr.alignment);
            try output.append(.{
                .kind = .tail_call_indirect_ic,
                .rn = scalar.resolveSrc1Reg(instr.src1, reg_map),
                .rm = if (instr.src2 != .none) scalar.resolveSrc2Reg(instr.src2, reg_map) else 0,
                .has_index = (instr.src2 != .none),
                .scale = @intCast(instr.arg_len),
                .imm = @intCast(instr.extra),
                .jump_target = ic_index,
            });
            return true;
        },
        .call_ref, .return_call_ref => {
            const is_tail = (instr.op == .return_call_ref);
            const total_params: usize = (if (instr.src2 != .none) @as(usize, 1) else 0) + instr.arg_len;
            const max_reg_tail: usize = if (builtin.os.tag == .windows) 3 else 4;
            if (instr.arg_len > 3 or (is_tail and total_params > max_reg_tail)) {
                try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
                return true;
            }
            try emitStoreExtraArgsX64(output, cfg, instr, reg_map, num_locals, 1);
            try materializeImmOperand(output, @backingInt(X64Reg.r10), instr.src1);
            try materializeImmOperand(output, @backingInt(X64Reg.r11), instr.src2);
            const dst = if (instr.dst == .none) @backingInt(X64Reg.rax) else resolveReg(instr.dst, reg_map);
            try output.append(.{
                .kind = if (is_tail) .tail_call_ref_helper else .call_ref_helper,
                .jump_target = try std.math.add(u32, ic_index_offset, instr.alignment),
                .rd = dst,
                .rn = scalar.resolveSrc1Reg(instr.src1, reg_map),
                .rm = if (instr.src2 != .none) scalar.resolveSrc2Reg(instr.src2, reg_map) else 0,
                .has_index = (instr.src2 != .none),
                .scale = @intCast(instr.arg_len),
                .imm = @intCast(instr.extra),
                .op_size = if (!is_tail and instr.dst != .none) 1 else 0,
            });
            if (!is_tail and !has_local_unwind) try output.append(.{ .kind = .check_exception_unwind_helper, .jump_target = 0xFFFFFFFE });
            return true;
        },
        .struct_new, .gc_struct_new => {
            try emitStoreExtraArgsX64(output, cfg, instr, reg_map, num_locals, 2);
            try materializeImmOperand(output, @backingInt(X64Reg.r10), instr.src1);
            try materializeImmOperand(output, @backingInt(X64Reg.r11), instr.src2);
            const type_meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{
                .kind = if (instr.arg_len > 0) .gc_struct_new_many_helper else .gc_struct_new_helper,
                .rd = resolveReg(instr.dst, reg_map),
                .rn = if (instr.src1 != .none) x64MaterializeReg(instr.src1, reg_map, true) else 0,
                .rm = if (instr.src2 != .none) x64MaterializeReg(instr.src2, reg_map, false) else 0,
                .has_index = (instr.src1 != .none),
                .imm = @bitCast(type_meta),
                .op_size = if (instr.src2 != .none) 2 else if (instr.src1 != .none) 1 else 0,
            });
            return true;
        },
        .struct_get, .gc_struct_get => {
            const meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{ .kind = .gc_struct_get_helper, .rd = resolveReg(instr.dst, reg_map), .rn = x64MaterializeReg(instr.src1, reg_map, true), .imm = @bitCast(meta) });
            return true;
        },
        .struct_set, .gc_struct_set => {
            const meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{ .kind = .gc_struct_set_helper, .rn = x64MaterializeReg(instr.src1, reg_map, true), .rm = x64MaterializeReg(instr.src2, reg_map, false), .imm = @bitCast(meta) });
            return true;
        },
        .array_new, .gc_array_new => {
            const meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{
                .kind = .gc_array_new_helper,
                .rd = resolveReg(instr.dst, reg_map),
                .rn = if (instr.src1 != .none) x64MaterializeReg(instr.src1, reg_map, true) else 0,
                .rm = x64MaterializeReg(instr.src2, reg_map, false),
                .has_index = (instr.src1 != .none),
                .imm = @bitCast(meta),
            });
            return true;
        },
        .array_get, .gc_array_get => {
            const meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{ .kind = .gc_array_get_helper, .rd = resolveReg(instr.dst, reg_map), .rn = x64MaterializeReg(instr.src1, reg_map, true), .rm = x64MaterializeReg(instr.src2, reg_map, false), .imm = @bitCast(meta) });
            return true;
        },
        .array_set, .gc_array_set => {
            try output.append(.{
                .kind = .gc_array_set_helper,
                .rd = resolveReg(.{ .vreg = @intCast(instr.extra) }, reg_map),
                .rn = x64MaterializeReg(instr.src1, reg_map, true),
                .rm = x64MaterializeReg(instr.src2, reg_map, false),
                .jump_target = instr.alignment,
            });
            return true;
        },
        .array_len => {
            try output.append(.{ .kind = .gc_array_len_helper, .rd = resolveReg(instr.dst, reg_map), .rn = x64MaterializeReg(instr.src1, reg_map, true) });
            return true;
        },
        .global_get => {
            if (@import("mach.zig").globalAccessStaysDeopt(cfg, instr)) return false;
            try output.append(.{ .kind = .global_get_helper, .rd = resolveReg(instr.dst, reg_map), .imm = @intCast(instr.extra) });
            return true;
        },
        .tls_base => {
            try output.append(.{ .kind = .tls_base_helper, .rd = resolveReg(instr.dst, reg_map) });
            return true;
        },
        .global_set => {
            if (@import("mach.zig").globalAccessStaysDeopt(cfg, instr)) return false;
            try output.append(.{ .kind = .global_set_helper, .rn = x64MaterializeReg(instr.src1, reg_map, true), .imm = @intCast(instr.extra) });
            return true;
        },
        .ref_func => {
            try output.append(.{ .kind = .ref_func_helper, .rd = resolveReg(instr.dst, reg_map), .imm = @intCast(instr.extra) });
            return true;
        },
        .ref_as_non_null => {
            try output.append(.{ .kind = .ref_as_non_null_helper, .rd = resolveReg(instr.dst, reg_map), .rn = x64MaterializeReg(instr.src1, reg_map, true), .imm = @bitCast(instr.extra) });
            return true;
        },
        .ref_test, .ref_cast => {
            const meta: u64 = instr.extra | (@as(u64, instr.alignment) << 32);
            try output.append(.{
                .kind = if (instr.op == .ref_test) .gc_ref_test_helper else .gc_ref_cast_helper,
                .rd = resolveReg(instr.dst, reg_map),
                .rn = x64MaterializeReg(instr.src1, reg_map, true),
                .imm = @bitCast(meta),
            });
            return true;
        },
        .br_table => {
            try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
            return true;
        },
        .throw_exception => {
            try output.append(.{ .kind = .throw_exception_helper, .imm = @intCast(instr.extra), .jump_target = instr.alignment });
            return true;
        },
        .rethrow_exception => {
            try output.append(.{ .kind = .rethrow_exception_helper, .imm = @intCast(instr.extra), .jump_target = instr.alignment });
            return true;
        },
        .try_begin => {
            try output.append(.{ .kind = .try_begin_helper });
            return true;
        },
        .try_end => {
            try output.append(.{ .kind = .try_end_helper });
            return true;
        },
        .clear_exception => {
            try output.append(.{ .kind = .clear_exception_helper });
            return true;
        },
        .check_exception_tag => {
            try output.append(.{ .kind = .check_exception_tag_helper, .rd = resolveReg(instr.dst, reg_map), .imm = @intCast(instr.extra) });
            return true;
        },
        .check_exception_unwind => {
            try output.append(.{ .kind = .check_exception_unwind_helper, .jump_target = @intCast(instr.extra) });
            return true;
        },
        .load_exception_param => {
            const dst = resolveReg(instr.dst, reg_map);
            try output.append(.{
                .kind = .load_exception_param_helper,
                .rd = dst,
                .imm = @intCast(instr.extra),
            });
            return true;
        },
        .store_exception_param => {
            const src = resolveReg(instr.src1, reg_map);
            try output.append(.{
                .kind = .store_exception_param_helper,
                .rn = src,
                .imm = @intCast(instr.extra),
            });
            return true;
        },
        .call_indirect => {
            if (instr.arg_len > 3) {
                try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
                return true;
            }
            if (instr.arg_len > 0) {
                const end_idx = @min(cfg.extra_args.items.len, @as(usize, instr.arg_start) + @as(usize, instr.arg_len));
                var slot_idx: usize = 1;
                for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
                    try x64_mem.loadSpilledVregInto(output, ev, reg_map, num_locals, x64_mem.DST_SCRATCH);
                    try output.append(.{
                        .kind = .store_extra_arg,
                        .rn = resolveReg(.{ .vreg = ev }, reg_map),
                        .imm = @intCast(slot_idx),
                    });
                    slot_idx += 1;
                }
            }
            try materializeImmOperand(output, @backingInt(X64Reg.r10), instr.src1);
            try materializeImmOperand(output, @backingInt(X64Reg.r11), instr.src2);
            const dst = if (instr.dst == .none) @backingInt(X64Reg.rax) else resolveReg(instr.dst, reg_map);
            const idx = scalar.resolveSrc1Reg(instr.src1, reg_map);
            const has_arg = instr.src2 != .none;
            const arg0 = if (has_arg) scalar.resolveSrc2Reg(instr.src2, reg_map) else 0;
            const type_idx = instr.extra;
            const wasm_pc = instr.wasm_pc;
            const ic_index = try std.math.add(u32, ic_index_offset, instr.alignment);

            try output.append(.{
                .kind = .call_indirect_ic,
                .rd = dst,
                .rn = idx,
                .rm = arg0,
                .has_index = has_arg,
                .scale = @intCast(instr.arg_len),
                .imm = @intCast(type_idx),
                .jump_target = ic_index,
                .mem_offset = @bitCast(wasm_pc),
                .op_size = @intCast(@min(num_locals, 255)),
            });
            if (!has_local_unwind) try output.append(.{ .kind = .check_exception_unwind_helper, .jump_target = 0xFFFFFFFE });
            return true;
        },
        .other => return control_gc.selectWasmfxX64(instr, cfg, reg_map, output),
        else => return false,
    }
}

pub const computeCalleeSavedRegsX64 = x64_helpers.computeCalleeSavedRegsX64;

fn hasCustomImmHandling(op: jit.IrOpcode) bool {
    return switch (op) {
        .const_i32, .const_i64, .const_f32, .const_f64, .atomic_wait32, .atomic_notify, .i32_load, .i64_load, .f32_load, .f64_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u, .i32_store, .i64_store, .f32_store, .f64_store, .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32, .atomic_load, .atomic_load8_u, .atomic_load16_u, .atomic_load32_u, .atomic_store, .atomic_store8, .atomic_store16, .atomic_store32, .atomic_rmw_add, .atomic_rmw8_add_u, .atomic_rmw16_add_u, .atomic_rmw32_add_u, .simd_v128_load, .call, .return_call, .call_indirect, .return_call_indirect, .call_ref, .return_call_ref, .struct_new, .gc_struct_new => true,
        else => false,
    };
}

fn materializeImmOperand(output: *ArrayList(MachInstr), rd: u8, operand: jit.IrOperand) !void {
    switch (operand) {
        .imm_i32 => |v| try output.append(.{ .kind = .mov_imm, .rd = rd, .imm = v, .op_size = 32 }),
        .imm_i64 => |v| try output.append(.{ .kind = .mov_imm64, .rd = rd, .imm = v, .op_size = 64 }),
        .imm_f32 => |f| try output.append(.{ .kind = .mov_imm, .rd = rd, .imm = @as(i64, @as(u32, @bitCast(f))), .op_size = 32 }),
        .imm_f64 => |f| try output.append(.{ .kind = .mov_imm64, .rd = rd, .imm = @bitCast(f), .op_size = 64 }),
        else => {},
    }
}

const tryFuseCiscWindowX64 = x64_helpers.tryFuseCiscWindowX64;

/// A CFG instruction whose machine instructions were just
/// selected, waiting to have its per-site GC roots stamped (GC
/// Phase 3.2). Selection is one pass with many early continues, so
/// the stamp for an instruction is applied when the NEXT
/// instruction starts (or the block ends): `start` is the output
/// length before the instruction was selected.
const PendingSite = struct {
    bb: u32,
    idx: usize,
    start: usize,
};

fn stampSiteRoots(output: *ArrayList(MachInstr), site_roots: ?*const gc_liveness.SiteRootMap, pending: ?PendingSite) void {
    const p = pending orelse return;
    const map = site_roots orelse return;
    const roots = map.get(p.bb, p.idx) orelse return;
    for (output.items[p.start..]) |*mi| {
        switch (mi.kind) {
            .gc_struct_new_helper, .gc_struct_new_many_helper, .gc_array_new_helper => mi.gc_roots = roots.alloc,
            .call_direct, .call_indirect_ic, .call_indirect_reg, .tail_call_direct, .tail_call_indirect_ic, .call_ref_helper, .tail_call_ref_helper => mi.gc_roots = roots.call,
            else => {},
        }
    }
}

/// Selects machine instructions from IR instructions for x86_64.
pub fn selectInstructionsX64(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    imported_funcs: u32,
    num_locals: u32,
    ic_index_offset: u32,
    func_idx: u32,
) !ArrayList(MachInstr) {
    return selectInstructionsX64WithRoots(allocator, cfg, reg_map, imported_funcs, num_locals, ic_index_offset, func_idx, null);
}

/// Selection with per-site GC roots (GC Phase 3.2): when
/// `site_roots` is given (the optimized tiers), the safepoint
/// machine instructions are stamped with the root list the
/// liveness map computed for their CFG instruction.
pub fn selectInstructionsX64WithRoots(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    imported_funcs: u32,
    num_locals: u32,
    ic_index_offset: u32,
    func_idx: u32,
    site_roots: ?*const gc_liveness.SiteRootMap,
) !ArrayList(MachInstr) {
    if (try x64_mem.spillsV128Vreg(allocator, cfg, reg_map)) {
        return error.RegisterSpillRequired;
    }
    var output = ArrayList(MachInstr).init(allocator);
    errdefer output.deinit();
    var temp_label_counter: u32 = 100000;

    var callee_saved_used = ArrayList(u8).init(allocator);
    defer callee_saved_used.deinit();
    try computeCalleeSavedRegsX64(cfg, reg_map, false, &callee_saved_used);
    const offset_rcx = jit.jitContextStackOffset(num_locals, callee_saved_used.items.len);

    const use_custom_order = cfg.block_layout_order.items.len == cfg.blocks.items.len;
    const total_blocks = cfg.blocks.items.len;
    var pending_site: ?PendingSite = null;
    for (0..total_blocks) |order_idx| {
        const bb_idx: usize = if (use_custom_order) cfg.block_layout_order.items[order_idx] else order_idx;
        const bb = cfg.blocks.items[bb_idx];
        try output.append(.{
            .kind = .label,
            .jump_target = @intCast(bb_idx),
        });

        if (bb_idx == 0 or bb.is_loop_header) {
            try output.append(.{
                .kind = .epoch_check,
            });
        }

        var saw_store = false;
        var i: usize = 0;
        while (i < bb.instructions.items.len) {
            stampSiteRoots(&output, site_roots, pending_site);
            pending_site = .{ .bb = @intCast(bb_idx), .idx = i, .start = output.items.len };
            const instr = bb.instructions.items[i];
            if (instr.op == .jump and i + 1 == bb.instructions.items.len and bb.terminator == .jump and bb.successors[0] != null) {
                i += 1;
                continue;
            }

            if (try tryFuseCiscWindowX64(bb.instructions.items, i, cfg, reg_map, num_locals, offset_rcx, func_idx, &temp_label_counter, &saw_store, &output)) |consumed| {
                i += consumed;
                continue;
            }
            if (try simd.trySelectSimdXmmChain(bb.instructions.items, i, reg_map, &output)) |consumed| {
                i += consumed;
                continue;
            }

            if (use_custom_order and i + 1 < bb.instructions.items.len and
                (instr.op == .f32_mul or instr.op == .f64_mul) and
                !x64_mem.operandSpilled(instr.dst, reg_map) and
                !x64_mem.operandSpilled(instr.src1, reg_map) and
                !x64_mem.operandSpilled(instr.src2, reg_map) and
                !x64_mem.operandSpilled(bb.instructions.items[i + 1].dst, reg_map) and
                !x64_mem.operandSpilled(bb.instructions.items[i + 1].src1, reg_map) and
                !x64_mem.operandSpilled(bb.instructions.items[i + 1].src2, reg_map))
            {
                const is64 = (instr.op == .f64_mul);
                const add_op: jit.IrOpcode = if (is64) .f64_add else .f32_add;
                const next_fma = bb.instructions.items[i + 1];
                if (next_fma.op == add_op and instr.dst == .vreg) {
                    const mul_dst = instr.dst.vreg;
                    const simd_opt = @import("../simd_opt.zig");
                    if (!simd_opt.isVregUsedLater(bb.instructions.items[i + 2 ..], mul_dst)) {
                        const c_op: ?jit.IrOperand = if (next_fma.src1 == .vreg and next_fma.src1.vreg == mul_dst)
                            next_fma.src2
                        else if (next_fma.src2 == .vreg and next_fma.src2.vreg == mul_dst)
                            next_fma.src1
                        else
                            null;
                        if (c_op) |c| {
                            if (c == .vreg and c.vreg != mul_dst) {
                                try materializeImmOperand(&output, @backingInt(X64Reg.r10), instr.src1);
                                try materializeImmOperand(&output, @backingInt(X64Reg.r11), instr.src2);
                                const dst_reg = resolveReg(next_fma.dst, reg_map);
                                const rn_reg = scalar.resolveSrc1Reg(instr.src1, reg_map);
                                const rm_reg = scalar.resolveSrc2Reg(instr.src2, reg_map);
                                const rc_reg = resolveReg(c, reg_map);
                                try output.append(.{
                                    .kind = if (is64) .f64_fma_helper else .f32_fma_helper,
                                    .rd = dst_reg,
                                    .rn = rn_reg,
                                    .rm = rm_reg,
                                    .imm = rc_reg,
                                    .op_size = if (is64) 64 else 32,
                                });
                                i += 2;
                                continue;
                            }
                        }
                    }
                }
            }

            if (!hasCustomImmHandling(instr.op)) {
                try materializeImmOperand(&output, @backingInt(X64Reg.r10), instr.src1);
                try materializeImmOperand(&output, @backingInt(X64Reg.r11), instr.src2);
            }

            if (i + 1 < bb.instructions.items.len) {
                const next_instr = bb.instructions.items[i + 1];
                if (try scalar.tryFuseBranchX64(instr, next_instr, reg_map, num_locals, &output)) {
                    if (cfg.module != null and output.items.len > 0 and output.items[output.items.len - 1].kind == .jcc) {
                        output.items[output.items.len - 1].has_index = true;
                        output.items[output.items.len - 1].mem_offset = @bitCast(bb.id);
                        output.items[output.items.len - 1].scale = if (next_instr.invert_cond) 1 else 0;
                    }
                    i += 2;
                    continue;
                }
            }

            if (instr.op == .unreachable_trap and cfg.module != null and instr.wasm_pc != 0) {
                try output.append(.{
                    .kind = .load_mem,
                    .rd = @backingInt(X64Reg.r11),
                    .rn = @backingInt(X64Reg.rbp),
                    .mem_offset = offset_rcx,
                    .op_size = 64,
                });
                try output.append(.{
                    .kind = .mov_imm64,
                    .rd = @backingInt(X64Reg.r10),
                    .imm = @intCast(instr.wasm_pc),
                    .op_size = 64,
                });
                try output.append(.{
                    .kind = .store_mem,
                    .rd = @backingInt(X64Reg.r10),
                    .rn = @backingInt(X64Reg.r11),
                    .mem_offset = @intCast(@offsetOf(jit.JitContext, "deopt_pc")),
                    .op_size = 64,
                });
            }

            if (try scalar.selectScalarX64(instr, reg_map, num_locals, &output)) {
                if (instr.op == .branch_if and cfg.module != null and output.items.len > 0 and output.items[output.items.len - 1].kind == .jcc) {
                    output.items[output.items.len - 1].has_index = true;
                    output.items[output.items.len - 1].mem_offset = @bitCast(bb.id);
                    output.items[output.items.len - 1].scale = if (instr.invert_cond) 1 else 0;
                }
                i += 1;
                continue;
            }
            const is_load = peephole.isScalarMemOp(instr.op) and !peephole.isScalarMemStore(instr.op);
            const is_store = peephole.isScalarMemStore(instr.op);
            if (cfg.spectre_mitigation and saw_store and (is_load or instr.op == .simd_v128_load) and instr.skip_bounds_check) {
                try output.append(.{ .kind = .lfence });
            }
            if (try memory.selectMemoryX64(instr, cfg, reg_map, num_locals, offset_rcx, func_idx, &temp_label_counter, &output)) {
                if (is_store) saw_store = true;
                i += 1;
                continue;
            }
            if (try simd.selectSimdAndAtomicWaitX64(instr, cfg, reg_map, num_locals, offset_rcx, &temp_label_counter, &output)) {
                i += 1;
                continue;
            }
            const has_unwind = (i + 1 < bb.instructions.items.len and bb.instructions.items[i + 1].op == .check_exception_unwind);
            if (try selectControlAndCallX64WithUnwind(instr, cfg, reg_map, imported_funcs, num_locals, ic_index_offset, has_unwind, &output)) {
                i += 1;
                continue;
            }

            // Unmapped opcode natively in JIT: execute controlled deoptimization (deopt_trap)
            try output.append(.{
                .kind = .deopt_trap,
                .jump_target = instr.wasm_pc,
                .imm = @intCast(num_locals),
            });
            i += 1;
        }
        stampSiteRoots(&output, site_roots, pending_site);
        pending_site = null;
        const next_idx: u32 = if (order_idx + 1 < total_blocks)
            (if (use_custom_order) cfg.block_layout_order.items[order_idx + 1] else @as(u32, @intCast(order_idx + 1)))
        else
            std.math.maxInt(u32);
        switch (bb.terminator) {
            .jump, .fallthrough => {
                if (bb.successors[0]) |target| {
                    if (target != next_idx) {
                        try output.append(.{
                            .kind = .jmp,
                            .jump_target = target,
                        });
                    }
                }
            },
            .branch => {
                if (bb.successors[1]) |target_false| {
                    if (target_false != next_idx) {
                        try output.append(.{
                            .kind = .jmp,
                            .jump_target = target_false,
                        });
                    }
                }
            },
            else => {},
        }
    }

    return output;
}

pub const selectInstructionsArm64 = @import("arm64.zig").selectInstructionsArm64;

pub const selectInstructionsRiscV64 = @import("riscv64.zig").selectInstructionsRiscV64;
pub const selectInstructionsLoongArch64 = @import("loongarch64.zig").selectInstructionsLoongArch64;
