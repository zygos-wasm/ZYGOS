const std = @import("std");
const types = @import("../../types.zig");
const decoder_pkg = @import("../../decoder.zig");
const ir = @import("../ir.zig");
const eh_try = @import("eh_try.zig");
const blocks = @import("blocks.zig");

const FuncType = types.FuncType;
const Decoder = decoder_pkg.Decoder;
const IrOperand = ir.IrOperand;
const ControlFlowGraph = ir.ControlFlowGraph;
const ArrayList = ir.ArrayList;
const ControlEntry = blocks.ControlEntry;

fn resolveCallSigByFuncIdx(mod: *const @import("../../module.zig").Module, func_idx: u32) ?FuncType {
    var func_import_count: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) {
            if (func_import_count == func_idx) {
                const type_idx = imp.desc.func;
                if (type_idx < mod.types.len and mod.types[type_idx].def == .func) {
                    return mod.types[type_idx].def.func;
                }
                return null;
            }
            func_import_count += 1;
        }
    }
    if (func_idx >= func_import_count) {
        const local_idx = func_idx - func_import_count;
        if (local_idx < mod.functions.len) {
            const type_idx = mod.functions[local_idx];
            if (type_idx < mod.types.len and mod.types[type_idx].def == .func) {
                return mod.types[type_idx].def.func;
            }
        }
    }
    return null;
}

fn popCallArgs(
    cfg: *ControlFlowGraph,
    vstack: *ArrayList(u16),
    param_count: usize,
    max_params: usize,
    src1: *IrOperand,
    src2: *IrOperand,
    arg_start: *u32,
    arg_len: *u16,
) !bool {
    if (param_count > max_params or vstack.items.len < param_count) return false;
    src1.* = .none;
    src2.* = .none;
    arg_start.* = 0;
    arg_len.* = 0;
    if (param_count == 0) return true;
    var tmp_args: [8]u16 = undefined;
    var idx = param_count;
    while (idx > 0) {
        idx -= 1;
        tmp_args[idx] = vstack.pop().?;
    }
    src1.* = .{ .vreg = tmp_args[0] };
    if (param_count >= 2) {
        src2.* = .{ .vreg = tmp_args[1] };
    }
    if (param_count > 2) {
        arg_start.* = try cfg.appendExtraArgs(tmp_args[2..param_count]);
        arg_len.* = @intCast(param_count - 2);
    }
    return true;
}

fn popIndirectArgs(
    cfg: *ControlFlowGraph,
    vstack: *ArrayList(u16),
    param_count: usize,
    max_params: usize,
    target_vreg: *u16,
    src2: *IrOperand,
    arg_start: *u32,
    arg_len: *u16,
) !bool {
    if (param_count > max_params or vstack.items.len < 1 + param_count) return false;
    target_vreg.* = vstack.pop().?;
    src2.* = .none;
    arg_start.* = 0;
    arg_len.* = 0;
    if (param_count == 0) return true;
    var tmp_args: [6]u16 = undefined;
    var idx = param_count;
    while (idx > 0) {
        idx -= 1;
        tmp_args[idx] = vstack.pop().?;
    }
    src2.* = .{ .vreg = tmp_args[0] };
    if (param_count > 1) {
        arg_start.* = try cfg.appendExtraArgs(tmp_args[1..param_count]);
        arg_len.* = @intCast(param_count - 1);
    }
    return true;
}

pub fn emitCallOpcode(
    op: u8,
    cfg: *ControlFlowGraph,
    dec: *Decoder,
    vstack: *ArrayList(u16),
    control_stack: *ArrayList(ControlEntry),
    current_block: *u32,
) !void {
    switch (op) {
        0x10 => { // call
            const func_idx = try dec.readVarUint(u32);
            const mod = cfg.module orelse return error.UnsupportedOpcode;
            const sig = resolveCallSigByFuncIdx(mod, func_idx) orelse return error.UnsupportedOpcode;
            const param_count = sig.params.len;
            const result_count = sig.results.len;
            const has_result = result_count > 0;

            var src1: IrOperand = .none;
            var src2: IrOperand = .none;
            var arg_start: u32 = 0;
            var arg_len: u16 = 0;
            if (result_count > 1 or !(try popCallArgs(cfg, vstack, param_count, 6, &src1, &src2, &arg_start, &arg_len))) {
                return error.UnsupportedOpcode;
            }

            const dst = if (has_result) try cfg.allocVreg() else 0;
            var bb = cfg.getBlock(current_block.*);
            try bb.addInstr(.{
                .op = .call,
                .dst = if (has_result) .{ .vreg = dst } else .none,
                .src1 = src1,
                .src2 = src2,
                .extra = func_idx,
                .arg_start = arg_start,
                .arg_len = arg_len,
            });
            if (has_result) {
                try cfg.setVregType(dst, sig.results[0]);
                try vstack.append(dst);
            }
            try eh_try.attachCallUnwindEdge(cfg, current_block, control_stack);
        },
        0x11 => { // call_indirect
            const type_idx = try dec.readVarUint(u32);
            const table_idx = try dec.readVarUint(u32);
            if (table_idx != 0) return error.UnsupportedOpcode;
            const mod = cfg.module orelse return error.UnsupportedOpcode;
            if (type_idx >= mod.types.len or mod.types[type_idx].def != .func) {
                return error.UnsupportedOpcode;
            }
            const sig = mod.types[type_idx].def.func;
            const param_count = sig.params.len;
            const result_count = sig.results.len;
            const has_result = result_count > 0;
            var idx_v: u16 = 0;
            var src2: IrOperand = .none;
            var arg_start: u32 = 0;
            var arg_len: u16 = 0;
            if (result_count > 1 or !(try popIndirectArgs(cfg, vstack, param_count, 4, &idx_v, &src2, &arg_start, &arg_len))) {
                return error.UnsupportedOpcode;
            }
            const dst = if (has_result) try cfg.allocVreg() else 0;
            var bb = cfg.getBlock(current_block.*);
            const ic_index = cfg.call_indirect_count;
            cfg.call_indirect_count += 1;
            try bb.addInstr(.{
                .op = .call_indirect,
                .dst = if (has_result) .{ .vreg = dst } else .none,
                .src1 = .{ .vreg = idx_v },
                .src2 = src2,
                .extra = type_idx,
                .alignment = ic_index,
                .arg_start = arg_start,
                .arg_len = arg_len,
            });
            if (has_result) {
                try cfg.setVregType(dst, sig.results[0]);
                try vstack.append(dst);
            }
            try eh_try.attachCallUnwindEdge(cfg, current_block, control_stack);
        },
        0x12 => { // return_call
            const func_idx = try dec.readVarUint(u32);
            const mod = cfg.module orelse return error.UnsupportedOpcode;
            const sig = resolveCallSigByFuncIdx(mod, func_idx) orelse return error.UnsupportedOpcode;
            var src1: IrOperand = .none;
            var src2: IrOperand = .none;
            var arg_start: u32 = 0;
            var arg_len: u16 = 0;
            if (sig.results.len > 1 or !(try popCallArgs(cfg, vstack, sig.params.len, 6, &src1, &src2, &arg_start, &arg_len))) {
                return error.UnsupportedOpcode;
            }
            var bb = cfg.getBlock(current_block.*);
            try bb.addInstr(.{
                .op = .return_call,
                .src1 = src1,
                .src2 = src2,
                .extra = func_idx,
                .arg_start = arg_start,
                .arg_len = arg_len,
            });
            bb.terminator = .ret;
            current_block.* = try cfg.newBlock();
        },
        0x13 => { // return_call_indirect
            const type_idx = try dec.readVarUint(u32);
            const table_idx = try dec.readVarUint(u32);
            if (table_idx != 0) return error.UnsupportedOpcode;
            const mod = cfg.module orelse return error.UnsupportedOpcode;
            if (type_idx >= mod.types.len or mod.types[type_idx].def != .func) {
                return error.UnsupportedOpcode;
            }
            const sig = mod.types[type_idx].def.func;
            var idx_v: u16 = 0;
            var src2: IrOperand = .none;
            var arg_start: u32 = 0;
            var arg_len: u16 = 0;
            if (sig.results.len > 1 or !(try popIndirectArgs(cfg, vstack, sig.params.len, 4, &idx_v, &src2, &arg_start, &arg_len))) {
                return error.UnsupportedOpcode;
            }
            var bb = cfg.getBlock(current_block.*);
            const ic_index = cfg.call_indirect_count;
            cfg.call_indirect_count += 1;
            try bb.addInstr(.{
                .op = .return_call_indirect,
                .src1 = .{ .vreg = idx_v },
                .src2 = src2,
                .extra = type_idx,
                .alignment = ic_index,
                .arg_start = arg_start,
                .arg_len = arg_len,
            });
            bb.terminator = .ret;
            current_block.* = try cfg.newBlock();
        },
        0x14 => { // call_ref
            const type_idx = try dec.readVarUint(u32);
            const mod = cfg.module orelse return error.UnsupportedOpcode;
            if (type_idx >= mod.types.len or mod.types[type_idx].def != .func) {
                return error.UnsupportedOpcode;
            }
            const sig = mod.types[type_idx].def.func;
            const has_result = sig.results.len > 0;
            var ref_idx: u16 = 0;
            var src2: IrOperand = .none;
            var arg_start: u32 = 0;
            var arg_len: u16 = 0;
            if (sig.results.len > 1 or !(try popIndirectArgs(cfg, vstack, sig.params.len, 4, &ref_idx, &src2, &arg_start, &arg_len))) {
                return error.UnsupportedOpcode;
            }
            const dst = if (has_result) try cfg.allocVreg() else 0;
            var bb = cfg.getBlock(current_block.*);
            const ic_index = cfg.call_indirect_count;
            cfg.call_indirect_count += 1;
            try bb.addInstr(.{
                .op = .call_ref,
                .dst = if (has_result) .{ .vreg = dst } else .none,
                .src1 = .{ .vreg = ref_idx },
                .src2 = src2,
                .extra = type_idx,
                .alignment = ic_index,
                .arg_start = arg_start,
                .arg_len = arg_len,
            });
            if (has_result) {
                try cfg.setVregType(dst, sig.results[0]);
                try vstack.append(dst);
            }
            try eh_try.attachCallUnwindEdge(cfg, current_block, control_stack);
        },
        0x15 => { // return_call_ref
            const type_idx = try dec.readVarUint(u32);
            const mod = cfg.module orelse return error.UnsupportedOpcode;
            if (type_idx >= mod.types.len or mod.types[type_idx].def != .func) {
                return error.UnsupportedOpcode;
            }
            const sig = mod.types[type_idx].def.func;
            var ref_idx: u16 = 0;
            var src2: IrOperand = .none;
            var arg_start: u32 = 0;
            var arg_len: u16 = 0;
            if (sig.results.len > 1 or !(try popIndirectArgs(cfg, vstack, sig.params.len, 4, &ref_idx, &src2, &arg_start, &arg_len))) {
                return error.UnsupportedOpcode;
            }
            var bb = cfg.getBlock(current_block.*);
            const ic_index = cfg.call_indirect_count;
            cfg.call_indirect_count += 1;
            try bb.addInstr(.{
                .op = .return_call_ref,
                .src1 = .{ .vreg = ref_idx },
                .src2 = src2,
                .extra = type_idx,
                .alignment = ic_index,
                .arg_start = arg_start,
                .arg_len = arg_len,
            });
            bb.terminator = .ret;
            current_block.* = try cfg.newBlock();
        },
        else => unreachable,
    }
}
