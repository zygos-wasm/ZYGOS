const std = @import("std");
const types = @import("../../types.zig");
const decoder_pkg = @import("../../decoder.zig");
const ir = @import("../ir.zig");
const eh_try = @import("eh_try.zig");
const calls = @import("calls.zig");

const FuncType = types.FuncType;
const Decoder = decoder_pkg.Decoder;
const IrOperand = ir.IrOperand;
const ControlFlowGraph = ir.ControlFlowGraph;
const ArrayList = ir.ArrayList;

pub const TryCatchClause = struct {
    tag_idx: u32 = 0,
    handler_block: u32 = 0,
};

pub const ControlEntry = struct {
    kind: enum { block, loop, @"if" },
    target_block: u32,
    merge_block: u32,
    else_block: u32 = 0,
    stack_depth: usize,
    result_vreg: ?u16 = null,
    result_type: ?types.ValType = null,
    wasm_pc: usize = 0,
    opcode: u8 = 0x02,
    arity: u32 = 0,
    in_try_body: bool = false,
    try_start_block: u32 = 0,
    try_end_block: u32 = 0,
    catch_dispatch_block: u32 = 0,
    catch_all_block: u32 = 0,
    catch_clauses: std.ArrayListUnmanaged(TryCatchClause) = .empty,

    pub fn deinit(self: *ControlEntry, allocator: std.mem.Allocator) void {
        self.catch_clauses.deinit(allocator);
    }
};

fn valTypeFromByte(bt: u8) ?types.ValType {
    return switch (bt) {
        0x7F => .i32,
        0x7E => .i64,
        0x7D => .f32,
        0x7C => .f64,
        0x7B => .v128,
        0x70 => .funcref,
        0x6F => .externref,
        else => null,
    };
}

const BlockSigInfo = struct {
    result_vreg: ?u16 = null,
    result_type: ?types.ValType = null,
    param_arity: u32 = 0,
    result_arity: u32 = 0,
};

fn readBlockSigInfo(cfg: *ControlFlowGraph, dec: *Decoder) !BlockSigInfo {
    const bt = try dec.readByte();
    if (bt == 0x40) return .{};
    if (bt >= 0x6A and bt <= 0x7F) {
        const rv = try cfg.allocVreg();
        const ty = valTypeFromByte(bt) orelse .i32;
        try cfg.setVregType(rv, ty);
        return .{ .result_vreg = rv, .result_type = ty, .result_arity = 1 };
    }
    dec.pos -= 1;
    const type_s33 = try dec.readVarInt(i64);
    if (type_s33 < 0) return error.UnsupportedOpcode;
    const mod = cfg.module orelse return error.UnsupportedOpcode;
    const tidx: usize = @intCast(type_s33);
    if (tidx >= mod.types.len or mod.types[tidx].def != .func) return error.UnsupportedOpcode;
    const ft = mod.types[tidx].def.func;
    if (ft.params.len > 0 or ft.results.len > 1) return error.UnsupportedOpcode;
    if (ft.results.len == 1) {
        const rv = try cfg.allocVreg();
        try cfg.setVregType(rv, ft.results[0]);
        return .{ .result_vreg = rv, .result_type = ft.results[0], .param_arity = @intCast(ft.params.len), .result_arity = 1 };
    }
    return .{ .param_arity = @intCast(ft.params.len), .result_arity = 0 };
}

pub fn recordOsrSnapshot(
    cfg: *ControlFlowGraph,
    wasm_pc: u32,
    block_id: u32,
    instr_idx_in_block: u32,
    vstack: []const u16,
    control_stack: []const ControlEntry,
) !void {
    if (!cfg.capture_osr) return;
    if (cfg.findOsrSnapshot(wasm_pc) != null) return;

    const stack_slots = try cfg.allocator.alloc(ir.OsrStackSlot, vstack.len);
    errdefer cfg.allocator.free(stack_slots);
    for (vstack, 0..) |vreg, i| {
        stack_slots[i] = .{
            .vreg = vreg,
            .val_type = cfg.getVregType(vreg),
        };
    }

    const cf_frames = try cfg.allocator.alloc(ir.OsrControlFrame, control_stack.len);
    errdefer cfg.allocator.free(cf_frames);
    for (control_stack, 0..) |ce, i| {
        cf_frames[i] = .{
            .pc = ce.wasm_pc,
            .opcode = ce.opcode,
            .stack_size = ce.stack_depth,
            .arity = ce.arity,
            .try_pc = if (ce.opcode == 0x06) ce.wasm_pc else 0,
        };
    }

    try cfg.osr_snapshots.append(.{
        .wasm_pc = wasm_pc,
        .block_id = block_id,
        .instr_idx_in_block = instr_idx_in_block,
        .vstack = stack_slots,
        .control_frames = cf_frames,
    });
}

pub fn skipBlockType(dec: *Decoder) !void {
    const bt = try dec.readByte();
    if (bt != 0x40) {
        if (bt >= 0x6A and bt <= 0x7F) {
            // Direct ValType, already consumed
        } else {
            dec.pos -= 1;
            _ = try dec.readVarInt(i32);
        }
    }
}

/// Emits control flow, exception handling, and call opcodes.
/// Returns `false` if the decoder reached EOF prematurely and the caller loop should break.
pub fn emitControlOrCallOp(
    cfg: *ControlFlowGraph,
    current_block: *u32,
    vstack: *ArrayList(u16),
    control_stack: *ArrayList(ControlEntry),
    func_type: FuncType,
    dec: *Decoder,
    byte: u8,
) !bool {
    switch (byte) {
        0x00 => { // unreachable
            var bb = cfg.getBlock(current_block.*);
            try bb.addInstr(.{ .op = .unreachable_trap });
            bb.terminator = .unreachable_trap;
            current_block.* = try cfg.newBlock();
        },
        0x01 => { // nop
            var bb = cfg.getBlock(current_block.*);
            try bb.addInstr(.{ .op = .nop });
        },
        0x02 => { // block
            const entry_pc = dec.pos - 1;
            const sig_info = try readBlockSigInfo(cfg, dec);
            const merge = try cfg.newBlock();
            try control_stack.append(.{
                .kind = .block,
                .target_block = merge,
                .merge_block = merge,
                .stack_depth = vstack.items.len - sig_info.param_arity,
                .result_vreg = sig_info.result_vreg,
                .result_type = sig_info.result_type,
                .wasm_pc = entry_pc,
                .opcode = 0x02,
                .arity = sig_info.result_arity,
            });
        },
        0x03 => { // loop
            const entry_pc = dec.pos - 1;
            const sig_info = try readBlockSigInfo(cfg, dec);
            const header = try cfg.newBlock();
            const merge = try cfg.newBlock();
            {
                var bb = cfg.getBlock(current_block.*);
                bb.terminator = .jump;
                bb.successors[0] = header;
            }
            try cfg.addEdge(current_block.*, header);
            cfg.getBlock(header).is_loop_header = true;
            current_block.* = header;
            try control_stack.append(.{
                .kind = .loop,
                .target_block = header,
                .merge_block = merge,
                .stack_depth = vstack.items.len - sig_info.param_arity,
                .result_vreg = sig_info.result_vreg,
                .result_type = sig_info.result_type,
                .wasm_pc = entry_pc,
                .opcode = 0x03,
                .arity = sig_info.param_arity,
            });
        },
        0x04 => { // if
            const entry_pc = dec.pos - 1;
            const sig_info = try readBlockSigInfo(cfg, dec);
            const then_block = try cfg.newBlock();
            const else_block = try cfg.newBlock();
            const merge = try cfg.newBlock();

            if (vstack.items.len > 0) {
                const cond = vstack.pop().?;
                var bb = cfg.getBlock(current_block.*);
                try bb.addInstr(.{
                    .op = .branch_if,
                    .src1 = .{ .vreg = cond },
                    .extra = then_block,
                });
                bb.terminator = .branch;
                bb.successors = .{ then_block, else_block };
                try cfg.addEdge(current_block.*, then_block);
                try cfg.addEdge(current_block.*, else_block);
            } else {
                var bb = cfg.getBlock(current_block.*);
                try bb.addInstr(.{
                    .op = .branch_if,
                    .src1 = .{ .imm_i32 = 0 },
                    .extra = then_block,
                });
                bb.terminator = .branch;
                bb.successors = .{ then_block, else_block };
                try cfg.addEdge(current_block.*, then_block);
                try cfg.addEdge(current_block.*, else_block);
            }

            current_block.* = then_block;
            try control_stack.append(.{
                .kind = .@"if",
                .target_block = merge,
                .merge_block = merge,
                .else_block = else_block,
                .stack_depth = vstack.items.len - sig_info.param_arity,
                .result_vreg = sig_info.result_vreg,
                .result_type = sig_info.result_type,
                .wasm_pc = entry_pc,
                .opcode = 0x04,
                .arity = sig_info.result_arity,
            });
        },
        0x05 => { // else
            if (control_stack.items.len == 0) return error.InvalidControlFlowTarget;
            const entry = &control_stack.items[control_stack.items.len - 1];
            if (entry.kind != .@"if") return error.InvalidControlFlowTarget;
            {
                var bb = cfg.getBlock(current_block.*);
                const is_reachable = (current_block.* == cfg.entry_block) or (bb.predecessors.items.len > 0) or (bb.instructions.items.len > 0);
                if (bb.terminator == .fallthrough and is_reachable) {
                    if (entry.result_vreg) |rv| {
                        if (vstack.items.len > entry.stack_depth) {
                            const val_vreg = vstack.pop().?;
                            try bb.addInstr(.{
                                .op = .mov,
                                .dst = .{ .vreg = rv },
                                .src1 = .{ .vreg = val_vreg },
                            });
                        }
                    }
                    bb.terminator = .jump;
                    bb.successors[0] = entry.merge_block;
                    try cfg.addEdge(current_block.*, entry.merge_block);
                }
            }
            current_block.* = entry.else_block;
            vstack.shrinkRetainingCapacity(entry.stack_depth);
        },
        0x06 => { // try
            const entry_pc = dec.pos - 1;
            const sig_info = try readBlockSigInfo(cfg, dec);
            try eh_try.handleTryOpcode(cfg, current_block, vstack, control_stack, dec, sig_info, entry_pc);
        },
        0x07 => { // catch
            const tag_idx = try dec.readVarUint(u32);
            try eh_try.handleCatchOpcode(cfg, current_block, vstack, control_stack, tag_idx);
        },
        0x19 => { // catch_all
            try eh_try.handleCatchAllOpcode(cfg, current_block, vstack, control_stack);
        },
        0x08 => { // throw
            const tag_idx = try dec.readVarUint(u32);
            try eh_try.handleThrowOpcode(cfg, current_block, vstack, control_stack, tag_idx);
        },
        0x09 => { // rethrow
            const label_idx = try dec.readVarUint(u32);
            try eh_try.handleRethrowOpcode(cfg, current_block, control_stack, label_idx);
        },
        0x18 => { // delegate
            const label_idx = try dec.readVarUint(u32);
            if (control_stack.items.len == 0) return error.InvalidControlFlowTarget;
            var ce = control_stack.pop().?;
            defer ce.deinit(cfg.allocator);
            if (ce.opcode != 0x06) return error.InvalidControlFlowTarget;
            if (ce.in_try_body) {
                var bb_try = cfg.getBlock(current_block.*);
                const is_r = (current_block.* == cfg.entry_block) or (bb_try.predecessors.items.len > 0) or (bb_try.instructions.items.len > 0);
                if (bb_try.terminator == .fallthrough and is_r) {
                    try bb_try.addInstr(.{ .op = .try_end });
                }
                ce.in_try_body = false;
            }
            {
                var bb = cfg.getBlock(current_block.*);
                const is_reachable = (current_block.* == cfg.entry_block) or (bb.predecessors.items.len > 0) or (bb.instructions.items.len > 0);
                if (bb.terminator == .fallthrough and is_reachable) {
                    if (ce.result_vreg) |rv| {
                        if (vstack.items.len > ce.stack_depth) {
                            const val_vreg = vstack.pop().?;
                            try bb.addInstr(.{
                                .op = .mov,
                                .dst = .{ .vreg = rv },
                                .src1 = .{ .vreg = val_vreg },
                            });
                        }
                    }
                    bb.terminator = .jump;
                    bb.successors[0] = ce.merge_block;
                    try cfg.addEdge(current_block.*, ce.merge_block);
                }
            }
            try eh_try.finalizeTryDelegate(cfg, current_block, control_stack, &ce, label_idx);
            vstack.shrinkRetainingCapacity(ce.stack_depth);
            if (ce.result_vreg) |rv| {
                try vstack.append(rv);
            }
            current_block.* = ce.merge_block;
        },
        0x0B => { // end
            if (control_stack.items.len > 0) {
                var entry = control_stack.pop().?;
                defer entry.deinit(cfg.allocator);
                if (entry.opcode == 0x06) {
                    if (entry.in_try_body) {
                        var bb_try = cfg.getBlock(current_block.*);
                        const is_r = (current_block.* == cfg.entry_block) or (bb_try.predecessors.items.len > 0) or (bb_try.instructions.items.len > 0);
                        if (bb_try.terminator == .fallthrough and is_r) {
                            try bb_try.addInstr(.{ .op = .try_end });
                        }
                        entry.in_try_body = false;
                    }
                }
                {
                    var bb = cfg.getBlock(current_block.*);
                    const is_reachable = (current_block.* == cfg.entry_block) or (bb.predecessors.items.len > 0) or (bb.instructions.items.len > 0);
                    if (bb.terminator == .fallthrough and is_reachable) {
                        if (entry.result_vreg) |rv| {
                            if (vstack.items.len > entry.stack_depth) {
                                const val_vreg = vstack.pop().?;
                                try bb.addInstr(.{
                                    .op = .mov,
                                    .dst = .{ .vreg = rv },
                                    .src1 = .{ .vreg = val_vreg },
                                });
                            }
                        }
                        bb.terminator = .jump;
                        bb.successors[0] = entry.merge_block;
                        try cfg.addEdge(current_block.*, entry.merge_block);
                    }
                }
                if (entry.opcode == 0x06) {
                    try eh_try.finalizeTryOnEnd(cfg, current_block, control_stack, &entry);
                }
                if (entry.kind == .@"if" and entry.else_block < cfg.blocks.items.len) {
                    var else_bb = cfg.getBlock(entry.else_block);
                    if (else_bb.terminator == .fallthrough and else_bb.successors[0] == null and else_bb.predecessors.items.len > 0) {
                        else_bb.terminator = .jump;
                        else_bb.successors[0] = entry.merge_block;
                        try cfg.addEdge(entry.else_block, entry.merge_block);
                    }
                }
                vstack.shrinkRetainingCapacity(entry.stack_depth);
                if (entry.result_vreg) |rv| {
                    try vstack.append(rv);
                }
                current_block.* = entry.merge_block;
            } else {
                var bb = cfg.getBlock(current_block.*);
                if (func_type.results.len > 0 and vstack.items.len > 0) {
                    const ret_vreg = vstack.pop().?;
                    try bb.addInstr(.{
                        .op = .ret,
                        .src1 = .{ .vreg = ret_vreg },
                    });
                } else {
                    try bb.addInstr(.{ .op = .ret });
                }
                bb.terminator = .ret;
            }
        },
        0x0C => { // br
            const label = try dec.readVarUint(u32);
            if (label < control_stack.items.len) {
                const entry = control_stack.items[control_stack.items.len - 1 - label];
                const target = entry.target_block;
                var bb = cfg.getBlock(current_block.*);
                if (entry.kind != .loop) {
                    if (entry.result_vreg) |rv| {
                        if (vstack.items.len > 0) {
                            const val_vreg = vstack.items[vstack.items.len - 1];
                            try bb.addInstr(.{
                                .op = .mov,
                                .dst = .{ .vreg = rv },
                                .src1 = .{ .vreg = val_vreg },
                            });
                        }
                    }
                }
                try bb.addInstr(.{
                    .op = .jump,
                    .extra = target,
                });
                bb.terminator = .jump;
                bb.successors[0] = target;
                try cfg.addEdge(current_block.*, target);
                if (target <= current_block.*) {
                    cfg.getBlock(target).is_loop_header = true;
                }
            }
            current_block.* = try cfg.newBlock();
        },
        0x0D => { // br_if
            const label = try dec.readVarUint(u32);
            if (label < control_stack.items.len) {
                const entry = control_stack.items[control_stack.items.len - 1 - label];
                const target = entry.target_block;
                const fallthrough = try cfg.newBlock();
                const cond_vreg = if (vstack.items.len > 0)
                    vstack.pop().?
                else
                    try cfg.allocVreg();

                var bb = cfg.getBlock(current_block.*);
                if (entry.kind != .loop) {
                    if (entry.result_vreg) |rv| {
                        if (vstack.items.len > 0) {
                            const val_vreg = vstack.items[vstack.items.len - 1];
                            try bb.addInstr(.{
                                .op = .mov,
                                .dst = .{ .vreg = rv },
                                .src1 = .{ .vreg = val_vreg },
                            });
                        }
                    }
                }
                try bb.addInstr(.{
                    .op = .branch_if,
                    .src1 = .{ .vreg = cond_vreg },
                    .extra = target,
                });
                bb.terminator = .branch;
                bb.successors = .{ target, fallthrough };
                try cfg.addEdge(current_block.*, target);
                try cfg.addEdge(current_block.*, fallthrough);
                if (target <= current_block.*) {
                    cfg.getBlock(target).is_loop_header = true;
                }
                current_block.* = fallthrough;
            }
        },
        0x0E => { // br_table
            const target_count = try dec.readVarUint(u32);
            const index_vreg = if (vstack.items.len > 0)
                vstack.pop().?
            else
                try cfg.allocVreg();

            var labels = std.ArrayListUnmanaged(u32).empty;
            defer labels.deinit(cfg.allocator);
            var t: u32 = 0;
            while (t < target_count) : (t += 1) {
                try labels.append(cfg.allocator, try dec.readVarUint(u32));
            }
            const default_label = try dec.readVarUint(u32);
            try labels.append(cfg.allocator, default_label);

            var emitted_rvs = std.ArrayListUnmanaged(u16).empty;
            defer emitted_rvs.deinit(cfg.allocator);

            var bb = cfg.getBlock(current_block.*);
            if (vstack.items.len > 0) {
                const val_vreg = vstack.items[vstack.items.len - 1];
                for (labels.items) |lbl| {
                    if (lbl < control_stack.items.len) {
                        const entry = control_stack.items[control_stack.items.len - 1 - lbl];
                        if (entry.kind != .loop) {
                            if (entry.result_vreg) |rv| {
                                var seen = false;
                                for (emitted_rvs.items) |prev_rv| {
                                    if (prev_rv == rv) {
                                        seen = true;
                                        break;
                                    }
                                }
                                if (!seen) {
                                    try emitted_rvs.append(cfg.allocator, rv);
                                    try bb.addInstr(.{
                                        .op = .mov,
                                        .dst = .{ .vreg = rv },
                                        .src1 = .{ .vreg = val_vreg },
                                    });
                                }
                            }
                        }
                    }
                }
            }

            try bb.addInstr(.{
                .op = .br_table,
                .src1 = .{ .vreg = index_vreg },
                .extra = target_count,
            });
            bb.terminator = .br_table;

            for (labels.items) |lbl| {
                if (lbl < control_stack.items.len) {
                    const target = control_stack.items[control_stack.items.len - 1 - lbl].target_block;
                    try cfg.addEdge(current_block.*, target);
                    if (target <= current_block.*) {
                        cfg.getBlock(target).is_loop_header = true;
                    }
                }
            }
            current_block.* = try cfg.newBlock();
        },
        0x0F => { // return
            var bb = cfg.getBlock(current_block.*);
            if (func_type.results.len > 0 and vstack.items.len > 0) {
                const ret_vreg = vstack.pop().?;
                try bb.addInstr(.{
                    .op = .ret,
                    .src1 = .{ .vreg = ret_vreg },
                });
            } else {
                try bb.addInstr(.{ .op = .ret });
            }
            bb.terminator = .ret;
            current_block.* = try cfg.newBlock();
        },
        0x10...0x15 => {
            try calls.emitCallOpcode(byte, cfg, dec, vstack, control_stack, current_block);
        },
        else => unreachable,
    }
    return true;
}
