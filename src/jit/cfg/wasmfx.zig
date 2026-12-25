const std = @import("std");
const decoder_pkg = @import("../../decoder.zig");
const types = @import("../../types.zig");
const ir = @import("../ir.zig");

const Decoder = decoder_pkg.Decoder;
const ControlFlowGraph = ir.ControlFlowGraph;
const ArrayList = ir.ArrayList;
const IrOtherTag = @import("../selector/mach.zig").IrOtherTag;
const module_pkg = @import("../../module.zig");

const FuncType = types.FuncType;
const FuncBody = module_pkg.FuncBody;

fn getFuncSigByTypeIdx(cfg: *const ControlFlowGraph, type_idx: u32) ?types.FuncType {
    const mod = cfg.module orelse return null;
    if (type_idx >= mod.types.len) return null;
    return switch (mod.types[type_idx].def) {
        .func => |f| f,
        else => null,
    };
}

fn getTagSigByIdx(cfg: *const ControlFlowGraph, tag_idx: u32) ?types.FuncType {
    const mod = cfg.module orelse return null;
    if (tag_idx >= mod.tags.len) return null;
    return getFuncSigByTypeIdx(cfg, mod.tags[tag_idx].type.type_idx);
}

const ExtraArgRange = struct { start: u32, len: u16 };

fn popReverseExtraArgs(cfg: *ControlFlowGraph, vstack: *ArrayList(u16), count: usize) !ExtraArgRange {
    const start: u32 = @intCast(cfg.extra_args.items.len);
    const n = @min(count, vstack.items.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        try cfg.extra_args.append(vstack.items[vstack.items.len - n + i]);
    }
    vstack.shrinkRetainingCapacity(vstack.items.len - n);
    return .{ .start = start, .len = @intCast(n) };
}

/// Lowers WasmFX continuation opcodes (`0xE0..0xE6`) into tagged `.other` IR nodes.
pub fn emitWasmFxOp(
    cfg: *ControlFlowGraph,
    current_block: u32,
    vstack: *ArrayList(u16),
    dec: *Decoder,
    byte: u8,
) !void {
    switch (byte) {
        0xE0 => { // cont.new $ct
            const ct = try dec.readVarUint(u32);
            const fn_ref: ir.IrOperand = if (vstack.items.len > 0) .{ .vreg = vstack.pop().? } else .none;
            const dst = try cfg.allocVreg();
            var bb = cfg.getBlock(current_block);
            try bb.addInstr(.{
                .op = .other,
                .dst = .{ .vreg = dst },
                .src1 = fn_ref,
                .alignment = IrOtherTag.wasmfx_cont_new,
                .extra = ct,
            });
            try cfg.setVregType(dst, .i64);
            try vstack.append(dst);
        },
        0xE1 => { // cont.bind $ct $ct'
            const ct = try dec.readVarUint(u32);
            const ct_prime = try dec.readVarUint(u32);
            var bound_count: usize = 0;
            if (getFuncSigByTypeIdx(cfg, ct)) |sig| {
                if (getFuncSigByTypeIdx(cfg, ct_prime)) |sig_p| {
                    if (sig.params.len >= sig_p.params.len) bound_count = sig.params.len - sig_p.params.len;
                }
            }
            const extra = try popReverseExtraArgs(cfg, vstack, bound_count);
            const cont_ref: ir.IrOperand = if (vstack.items.len > 0) .{ .vreg = vstack.pop().? } else .none;
            const dst = try cfg.allocVreg();
            var bb = cfg.getBlock(current_block);
            try bb.addInstr(.{
                .op = .other,
                .dst = .{ .vreg = dst },
                .src1 = cont_ref,
                .alignment = IrOtherTag.wasmfx_cont_bind,
                .extra = @as(u64, ct) | (@as(u64, ct_prime) << 32),
                .arg_start = extra.start,
                .arg_len = extra.len,
            });
            try cfg.setVregType(dst, .i64);
            try vstack.append(dst);
        },
        0xE2 => { // suspend $t
            const tag_idx = try dec.readVarUint(u32);
            const sig_opt = getTagSigByIdx(cfg, tag_idx);
            const p_len: usize = if (sig_opt) |s| s.params.len else @min(vstack.items.len, 1);
            const first_arg: ir.IrOperand = if (p_len > 0 and vstack.items.len >= p_len)
                .{ .vreg = vstack.items[vstack.items.len - p_len] }
            else
                .none;
            const extra: ExtraArgRange = if (p_len > 1) try popReverseExtraArgs(cfg, vstack, p_len - 1) else .{ .start = 0, .len = 0 };
            if (p_len > 0 and vstack.items.len > 0) _ = vstack.pop();
            const r_len: usize = if (sig_opt) |s| s.results.len else 0;
            const dst: ir.IrOperand = if (r_len > 0) .{ .vreg = try cfg.allocVreg() } else .none;
            var bb = cfg.getBlock(current_block);
            try bb.addInstr(.{
                .op = .other,
                .dst = dst,
                .src1 = first_arg,
                .alignment = IrOtherTag.wasmfx_suspend,
                .extra = tag_idx,
                .arg_start = extra.start,
                .arg_len = extra.len,
            });
            if (dst == .vreg) {
                try cfg.setVregType(dst.vreg, sig_opt.?.results[0]);
                try vstack.append(dst.vreg);
                var ri: usize = 1;
                while (ri < r_len) : (ri += 1) {
                    const rv = try cfg.allocVreg();
                    try cfg.setVregType(rv, sig_opt.?.results[ri]);
                    try vstack.append(rv);
                }
            }
        },
        0xE3, 0xE4, 0xE5 => { // resume, resume_throw, resume_throw_ref
            const ct = try dec.readVarUint(u32);
            const tag_opt: ?u32 = if (byte == 0xE4) try dec.readVarUint(u32) else null;
            const num_handlers = try dec.readVarUint(u32);
            var hi: u32 = 0;
            while (hi < num_handlers) : (hi += 1) {
                const kind = try dec.readByte();
                _ = try dec.readVarUint(u32);
                if (kind == 0x00) _ = try dec.readVarUint(u32);
            }
            const cont_ref: ir.IrOperand = if (vstack.items.len > 0) .{ .vreg = vstack.pop().? } else .none;
            const sig_opt = getFuncSigByTypeIdx(cfg, ct);
            const sig_p_len: usize = if (sig_opt) |s| s.params.len else 0;
            const tag_p_len: usize = if (tag_opt) |ti| (if (getTagSigByIdx(cfg, ti)) |ts| ts.params.len else 0) else 0;
            const extra = try popReverseExtraArgs(cfg, vstack, sig_p_len + tag_p_len);
            const r_len: usize = if (sig_opt) |s| s.results.len else 1;
            const dst = try cfg.allocVreg();
            var bb = cfg.getBlock(current_block);
            try bb.addInstr(.{
                .op = .other,
                .dst = .{ .vreg = dst },
                .src1 = cont_ref,
                .alignment = IrOtherTag.wasmfx_resume + (byte - 0xE3),
                .extra = ct,
                .arg_start = extra.start,
                .arg_len = extra.len,
            });
            if (sig_opt) |s| {
                if (s.results.len > 0) {
                    try cfg.setVregType(dst, s.results[0]);
                    try vstack.append(dst);
                    var ri: usize = 1;
                    while (ri < r_len) : (ri += 1) {
                        const rv = try cfg.allocVreg();
                        try cfg.setVregType(rv, s.results[ri]);
                        try vstack.append(rv);
                    }
                }
            } else {
                try cfg.setVregType(dst, .i64);
                try vstack.append(dst);
            }
        },
        0xE6 => { // switch $ct1 $t
            const ct = try dec.readVarUint(u32);
            const tag_idx = try dec.readVarUint(u32);
            const cont_ref: ir.IrOperand = if (vstack.items.len > 0) .{ .vreg = vstack.pop().? } else .none;
            const tag_opt = getTagSigByIdx(cfg, tag_idx);
            const p_len: usize = if (tag_opt) |ts| ts.params.len else 0;
            const extra = try popReverseExtraArgs(cfg, vstack, p_len);
            const r_len: usize = if (tag_opt) |ts| ts.results.len else 0;
            const dst: ir.IrOperand = if (r_len > 0) .{ .vreg = try cfg.allocVreg() } else .none;
            var bb = cfg.getBlock(current_block);
            try bb.addInstr(.{
                .op = .other,
                .dst = dst,
                .src1 = cont_ref,
                .alignment = IrOtherTag.wasmfx_switch,
                .extra = @as(u64, ct) | (@as(u64, tag_idx) << 32),
                .arg_start = extra.start,
                .arg_len = extra.len,
            });
            if (dst == .vreg) {
                try cfg.setVregType(dst.vreg, tag_opt.?.results[0]);
                try vstack.append(dst.vreg);
                var ri: usize = 1;
                while (ri < r_len) : (ri += 1) {
                    const rv = try cfg.allocVreg();
                    try cfg.setVregType(rv, tag_opt.?.results[ri]);
                    try vstack.append(rv);
                }
            }
        },
        else => return error.UnsupportedOpcode,
    }
}
