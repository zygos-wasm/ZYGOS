//! ssa/conversion.zig - CFG to SSA and SSA to CFG conversions
const std = @import("std");
const jit_ir = @import("../ir.zig");
const types = @import("types.zig");
const ir_mod = @import("ir.zig");
pub const SsaIr = ir_mod.SsaIr;
pub const SsaInstruction = types.SsaInstruction;
pub const CompactIrOperand = types.CompactIrOperand;
pub const toCompact = types.toCompact;
pub const fromCompact = types.fromCompact;
pub const SsaType = types.SsaType;
pub const SsaOpcode = types.SsaOpcode;
pub const SsaValue = types.SsaValue;
pub const BasicBlock = types.BasicBlock;

comptime {
    // Exhaustiveness guard: every field of IrInstr must be accounted for in
    // the toSsa/fromSsa round-trip so new metadata cannot silently reset to
    // its default value during optimization.
    const Mapping = struct {
        ir_field: []const u8,
        storage: enum { ssa_core, ssa_field, preserved_meta },
        target_field: []const u8,
    };
    const round_trip_fields = [_]Mapping{
        .{ .ir_field = "op", .storage = .ssa_core, .target_field = "op" },
        .{ .ir_field = "dst", .storage = .ssa_core, .target_field = "orig_dst" },
        .{ .ir_field = "src1", .storage = .ssa_core, .target_field = "orig_src1" },
        .{ .ir_field = "src2", .storage = .ssa_core, .target_field = "orig_src2" },
        .{ .ir_field = "extra", .storage = .ssa_field, .target_field = "orig_extra" },
        .{ .ir_field = "alignment", .storage = .ssa_field, .target_field = "orig_alignment" },
        .{ .ir_field = "wasm_pc", .storage = .ssa_field, .target_field = "orig_wasm_pc" },
        .{ .ir_field = "inlined_safepoint", .storage = .preserved_meta, .target_field = "inlined_safepoint" },
        .{ .ir_field = "skip_bounds_check", .storage = .preserved_meta, .target_field = "skip_bounds_check" },
        .{ .ir_field = "invert_cond", .storage = .ssa_field, .target_field = "orig_invert_cond" },
        .{ .ir_field = "sib_scale", .storage = .preserved_meta, .target_field = "sib_scale" },
        .{ .ir_field = "arg_start", .storage = .ssa_field, .target_field = "orig_arg_start" },
        .{ .ir_field = "arg_len", .storage = .ssa_field, .target_field = "orig_arg_len" },
        .{ .ir_field = "mem_idx", .storage = .ssa_field, .target_field = "orig_mem_idx" },
    };

    for (round_trip_fields) |m| {
        if (!@hasField(jit_ir.IrInstr, m.ir_field)) {
            @compileError("round_trip_fields references nonexistent IrInstr field '" ++ m.ir_field ++ "'");
        }
    }

    for (@typeInfo(jit_ir.IrInstr).@"struct".field_names) |field_name| {
        var matched = false;
        for (round_trip_fields) |m| {
            if (std.mem.eql(u8, field_name, m.ir_field)) {
                matched = true;
                switch (m.storage) {
                    .ssa_core, .ssa_field => {
                        if (!@hasField(SsaInstruction, m.target_field)) {
                            @compileError("SsaInstruction missing round-trip field '" ++ m.target_field ++ "' for IrInstr." ++ field_name);
                        }
                    },
                    .preserved_meta => {
                        if (!@hasField(ir_mod.PreservedMeta, m.target_field)) {
                            @compileError("PreservedMeta missing round-trip field '" ++ m.target_field ++ "' for IrInstr." ++ field_name);
                        }
                    },
                }
                break;
            }
        }
        if (!matched) {
            @compileError("IrInstr field '" ++ field_name ++ "' is not handled in ssa/conversion.zig toSsa/fromSsa round-trip");
        }
    }
}

fn hasExtraVreg(op: jit_ir.IrOpcode) bool {
    return switch (op) {
        .atomic_wait32, .select, .memory_copy, .memory_fill, .f32_fma, .f64_fma, .array_set, .gc_array_set => true,
        else => false,
    };
}

pub fn toSsa(allocator: std.mem.Allocator, cfg_opaque: *const anyopaque, num_locals: u32) !SsaIr {
    _ = num_locals;
    const cfg: *const jit_ir.ControlFlowGraph = @ptrCast(@alignCast(cfg_opaque));
    var ir = SsaIr.init(allocator);
    errdefer ir.deinit();

    if (cfg.extra_args.items.len > 0) {
        try ir.extra_args.appendSlice(allocator, cfg.extra_args.items);
    }

    // Map each block in cfg to basic blocks in ir
    for (cfg.blocks.items) |_| {
        _ = try ir.createBlock();
    }

    // For each block, populate predecessor and successor structures, and instructions
    for (cfg.blocks.items, 0..) |cfg_block, b_idx| {
        const ssa_block = ir.blocks.items[b_idx];
        ssa_block.is_loop_header = cfg_block.is_loop_header;
        ssa_block.terminator = cfg_block.terminator;
        ssa_block.wasm_pc = cfg_block.wasm_pc;

        // Successors (including extra_successors for br_table)
        for (cfg_block.successors) |succ| {
            if (succ) |s| {
                if (s < ir.blocks.items.len) {
                    try ssa_block.successors.append(allocator, ir.blocks.items[s]);
                }
            }
        }
        for (cfg_block.extra_successors.items) |s| {
            if (s < ir.blocks.items.len) {
                try ssa_block.successors.append(allocator, ir.blocks.items[s]);
            }
        }

        // Predecessors
        for (cfg_block.predecessors.items) |pred| {
            if (pred < ir.blocks.items.len) {
                try ssa_block.predecessors.append(allocator, ir.blocks.items[pred]);
            }
        }

        // Map instructions
        for (cfg_block.instructions.items) |instr| {
            const val_ty: SsaType = switch (instr.op) {
                .const_i64, .i64_add, .i64_sub, .i64_mul, .i64_div_s, .i64_div_u => .i64,
                .const_f32, .f32_add, .f32_sub, .f32_mul, .f32_div => .f32,
                .const_f64, .f64_add, .f64_sub, .f64_mul, .f64_div => .f64,
                else => .i32,
            };

            var op: SsaOpcode = .add;
            var dst: ?SsaValue = null;
            var args = [_]?SsaValue{ null, null, null };
            var imm: u64 = 0;

            if (instr.dst == .vreg) {
                dst = .{ .id = instr.dst.vreg, .ty = val_ty };
            }

            if (instr.src1 == .vreg) {
                args[0] = .{ .id = instr.src1.vreg, .ty = val_ty };
            } else if (instr.src1 == .imm_i32) {
                imm = @bitCast(@as(i64, instr.src1.imm_i32));
            } else if (instr.src1 == .imm_i64) {
                imm = @bitCast(instr.src1.imm_i64);
            }

            if (instr.src2 == .vreg) {
                args[1] = .{ .id = instr.src2.vreg, .ty = val_ty };
            }

            if (hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16)) {
                args[2] = .{ .id = @intCast(instr.extra), .ty = val_ty };
            }

            const both_vreg = (instr.src1 == .vreg and instr.src2 == .vreg);
            op = switch (instr.op) {
                .const_i32 => .constant,
                .const_i64 => .constant,
                .i32_add, .i64_add => if (both_vreg) .add else .other,
                .i32_sub, .i64_sub => if (both_vreg) .sub else .other,
                .i32_mul, .i64_mul => if (both_vreg) .mul else .other,
                .i32_div_s, .i64_div_s => if (both_vreg) .div_s else .other,
                .i32_div_u, .i64_div_u => if (both_vreg) .div_u else .other,
                .atomic_fence => .fence,
                else => .other,
            };

            const original_op: ?jit_ir.IrOpcode = if (op == .other) instr.op else null;
            const orig_dst = toCompact(instr.dst);
            const orig_src1 = toCompact(instr.src1);
            const orig_src2 = toCompact(instr.src2);
            const orig_extra: u64 = instr.extra;
            const orig_alignment: u32 = instr.alignment;
            const orig_wasm_pc: u32 = instr.wasm_pc;

            if (op == .constant) {
                if (instr.src1 == .imm_i32) {
                    imm = @bitCast(@as(i64, instr.src1.imm_i32));
                } else if (instr.src1 == .imm_i64) {
                    imm = @bitCast(instr.src1.imm_i64);
                } else {
                    imm = instr.extra;
                }
            }

            if (instr.inlined_safepoint != 0 or instr.skip_bounds_check or instr.sib_scale != 0) {
                try ir.preserved_meta.append(allocator, .{
                    .orig_wasm_pc = orig_wasm_pc,
                    .original_op = original_op,
                    .orig_dst = orig_dst,
                    .orig_extra = orig_extra,
                    .orig_alignment = orig_alignment,
                    .orig_mem_idx = instr.mem_idx,
                    .inlined_safepoint = instr.inlined_safepoint,
                    .skip_bounds_check = instr.skip_bounds_check,
                    .sib_scale = instr.sib_scale,
                });
            }

            try ssa_block.instructions.append(allocator, .{
                .op = op,
                .dst = dst,
                .args = args,
                .imm = imm,
                .original_op = original_op,
                .orig_dst = orig_dst,
                .orig_src1 = orig_src1,
                .orig_src2 = orig_src2,
                .orig_extra = orig_extra,
                .orig_alignment = orig_alignment,
                .orig_wasm_pc = orig_wasm_pc,
                .orig_invert_cond = instr.invert_cond,
                .orig_arg_start = instr.arg_start,
                .orig_arg_len = instr.arg_len,
                .orig_mem_idx = instr.mem_idx,
            });
        }
    }

    try ir.computeDominators();
    return ir;
}

pub fn fromSsa(allocator: std.mem.Allocator, ir: *SsaIr) !*anyopaque {
    if (ir.blocks.items.len == 0) {
        return error.EmptySsaGraph;
    }
    const cfg_ptr = try allocator.create(jit_ir.ControlFlowGraph);
    errdefer allocator.destroy(cfg_ptr);
    cfg_ptr.* = jit_ir.ControlFlowGraph.init(allocator);
    errdefer cfg_ptr.deinit();

    if (ir.extra_args.items.len > 0) {
        try cfg_ptr.extra_args.appendSlice(ir.extra_args.items);
    }

    const meta_used = try allocator.alloc(bool, ir.preserved_meta.items.len);
    defer allocator.free(meta_used);
    @memset(meta_used, false);

    // Create blocks in cfg matching blocks in ir
    for (ir.blocks.items) |_| {
        _ = try cfg_ptr.newBlock();
    }

    // Populate predecessors, successors, and instructions
    for (ir.blocks.items, 0..) |ssa_block, b_idx| {
        var cfg_block = &cfg_ptr.blocks.items[b_idx];
        cfg_block.is_loop_header = ssa_block.is_loop_header;
        cfg_block.terminator = ssa_block.terminator;
        cfg_block.wasm_pc = ssa_block.wasm_pc;

        // Predecessors
        for (ssa_block.predecessors.items) |pred| {
            try cfg_block.predecessors.append(pred.id);
        }

        // Successors (including extra_successors beyond 2)
        if (ssa_block.successors.items.len > 0) {
            cfg_block.successors[0] = ssa_block.successors.items[0].id;
        }
        if (ssa_block.successors.items.len > 1) {
            cfg_block.successors[1] = ssa_block.successors.items[1].id;
        }
        if (ssa_block.successors.items.len > 2) {
            for (ssa_block.successors.items[2..]) |es| {
                try cfg_block.extra_successors.append(es.id);
            }
        }

        // Map instructions back
        for (ssa_block.instructions.items) |inst| {
            var dst: jit_ir.IrOperand = .none;
            var src1: jit_ir.IrOperand = .none;
            var src2: jit_ir.IrOperand = .none;
            var extra: u64 = inst.orig_extra;
            const alignment: u32 = inst.orig_alignment;
            const wasm_pc: u32 = inst.orig_wasm_pc;

            if (inst.op == .other) {
                dst = fromCompact(inst.orig_dst);
                src1 = fromCompact(inst.orig_src1);
                src2 = fromCompact(inst.orig_src2);
                if (dst == .vreg and dst.vreg >= cfg_ptr.next_vreg) {
                    cfg_ptr.next_vreg = dst.vreg +| 1;
                }
            } else {
                const is_i64 = if (inst.dst) |d| d.ty == .i64 else false;
                if (inst.dst) |d| {
                    dst = .{ .vreg = @intCast(d.id) };
                    if (d.id >= cfg_ptr.next_vreg) {
                        cfg_ptr.next_vreg = @intCast(d.id + 1);
                    }
                }

                if (inst.args[0]) |a| {
                    src1 = .{ .vreg = @intCast(a.id) };
                } else if (inst.op == .constant) {
                    if (is_i64) {
                        src1 = .{ .imm_i64 = @bitCast(inst.imm) };
                    } else {
                        src1 = .{ .imm_i32 = @as(i32, @bitCast(@as(u32, @truncate(inst.imm)))) };
                    }
                    extra = inst.imm;
                }

                if (inst.args[1]) |a| {
                    src2 = .{ .vreg = @intCast(a.id) };
                }
            }

            const is_i64_op = if (inst.dst) |d| d.ty == .i64 else false;
            const op: jit_ir.IrOpcode = if (inst.op == .other)
                inst.original_op.?
            else switch (inst.op) {
                .constant => if (is_i64_op) .const_i64 else .const_i32,
                .add => if (is_i64_op) .i64_add else .i32_add,
                .sub => if (is_i64_op) .i64_sub else .i32_sub,
                .mul => if (is_i64_op) .i64_mul else .i32_mul,
                .div_s => if (is_i64_op) .i64_div_s else .i32_div_s,
                .div_u => if (is_i64_op) .i64_div_u else .i32_div_u,
                .fence => .atomic_fence,
                else => if (is_i64_op) .i64_add else .i32_add,
            };

            var inlined_safepoint: u64 = 0;
            var skip_bounds_check: bool = false;
            var sib_scale: u2 = 0;
            for (ir.preserved_meta.items, 0..) |pm, mi| {
                if (!meta_used[mi] and
                    pm.orig_wasm_pc == inst.orig_wasm_pc and
                    pm.original_op == inst.original_op and
                    pm.orig_dst.tag == inst.orig_dst.tag and
                    pm.orig_dst.val == inst.orig_dst.val and
                    pm.orig_extra == inst.orig_extra and
                    pm.orig_alignment == inst.orig_alignment and
                    pm.orig_mem_idx == inst.orig_mem_idx)
                {
                    meta_used[mi] = true;
                    inlined_safepoint = pm.inlined_safepoint;
                    skip_bounds_check = pm.skip_bounds_check;
                    sib_scale = pm.sib_scale;
                    break;
                }
            }

            try cfg_block.instructions.append(.{
                .op = op,
                .dst = dst,
                .src1 = src1,
                .src2 = src2,
                .extra = extra,
                .alignment = alignment,
                .wasm_pc = wasm_pc,
                .inlined_safepoint = inlined_safepoint,
                .skip_bounds_check = skip_bounds_check,
                .sib_scale = sib_scale,
                .invert_cond = inst.orig_invert_cond,
                .arg_start = inst.orig_arg_start,
                .arg_len = inst.orig_arg_len,
                .mem_idx = inst.orig_mem_idx,
            });
        }
    }

    return cfg_ptr;
}
