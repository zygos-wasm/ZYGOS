const types = @import("../../types.zig");
const decoder_pkg = @import("../../decoder.zig");
const ir = @import("../ir.zig");

const FuncType = types.FuncType;
const Decoder = decoder_pkg.Decoder;
const ControlFlowGraph = ir.ControlFlowGraph;
const ArrayList = ir.ArrayList;

pub fn activeTryDispatchBlock(control_stack: anytype) ?u32 {
    var i = control_stack.items.len;
    while (i > 0) {
        i -= 1;
        const ce = control_stack.items[i];
        if (ce.opcode == 0x06 and ce.in_try_body) {
            return ce.catch_dispatch_block;
        }
    }
    return null;
}

pub fn resolveDelegateDispatchBlock(control_stack: anytype, label_idx: u32) !?u32 {
    if (label_idx > control_stack.items.len) return error.InvalidControlFlowTarget;
    if (label_idx == control_stack.items.len) return null;
    var i = control_stack.items.len - label_idx;
    while (i > 0) {
        i -= 1;
        const ce = control_stack.items[i];
        if (ce.opcode == 0x06 and ce.in_try_body) {
            return ce.catch_dispatch_block;
        }
    }
    return null;
}

pub fn attachCallUnwindEdge(
    cfg: *ControlFlowGraph,
    current_block: *u32,
    control_stack: anytype,
) !void {
    const disp_blk = activeTryDispatchBlock(control_stack) orelse return;
    const next_blk = try cfg.newBlock();
    {
        var bb = cfg.getBlock(current_block.*);
        try bb.addInstr(.{
            .op = .check_exception_unwind,
            .extra = disp_blk,
        });
        bb.terminator = .branch;
        bb.successors = .{ disp_blk, next_blk };
    }
    try cfg.addEdge(current_block.*, disp_blk);
    try cfg.addEdge(current_block.*, next_blk);
    current_block.* = next_blk;
}

fn finishCurrentArm(
    cfg: *ControlFlowGraph,
    current_block: *u32,
    vstack: *ArrayList(u16),
    entry: anytype,
) !void {
    var bb = cfg.getBlock(current_block.*);
    const is_reachable = (current_block.* == cfg.entry_block) or (bb.predecessors.items.len > 0) or (bb.instructions.items.len > 0);
    if (entry.in_try_body) {
        entry.try_end_block = current_block.*;
        entry.in_try_body = false;
        if (bb.terminator == .fallthrough and is_reachable) {
            try bb.addInstr(.{ .op = .try_end });
        }
    }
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
    vstack.shrinkRetainingCapacity(entry.stack_depth);
}

fn pushTagParams(cfg: *ControlFlowGraph, bb_id: u32, vstack: *ArrayList(u16), tag_idx: u32) !void {
    const mod = cfg.module orelse return;
    if (tag_idx >= mod.tags.len) return;
    const type_idx = mod.tags[tag_idx].type.type_idx;
    if (type_idx >= mod.types.len or mod.types[type_idx].def != .func) return;
    const sig = mod.types[type_idx].def.func;
    var pi: usize = 0;
    while (pi < sig.params.len and pi < 16) : (pi += 1) {
        const rv = try cfg.allocVreg();
        try cfg.setVregType(rv, sig.params[pi]);
        var bb = cfg.getBlock(bb_id);
        try bb.addInstr(.{
            .op = .load_exception_param,
            .dst = .{ .vreg = rv },
            .extra = pi,
        });
        try vstack.append(rv);
    }
}

fn popThrowParams(cfg: *ControlFlowGraph, bb_id: u32, vstack: *ArrayList(u16), tag_idx: u32) !void {
    const mod = cfg.module orelse return;
    if (tag_idx >= mod.tags.len) return;
    const type_idx = mod.tags[tag_idx].type.type_idx;
    if (type_idx >= mod.types.len or mod.types[type_idx].def != .func) return;
    const sig = mod.types[type_idx].def.func;
    var pi: usize = @min(sig.params.len, 16);
    while (pi > 0) {
        pi -= 1;
        if (vstack.items.len > 0) {
            const pv = vstack.pop().?;
            var bb = cfg.getBlock(bb_id);
            try bb.addInstr(.{
                .op = .store_exception_param,
                .src1 = .{ .vreg = pv },
                .extra = pi,
            });
        }
    }
}

pub fn handleTryOpcode(
    cfg: *ControlFlowGraph,
    current_block: *u32,
    vstack: *ArrayList(u16),
    control_stack: anytype,
    dec: *Decoder,
    sig_info: anytype,
    entry_pc: usize,
) !void {
    _ = dec;
    const try_start = try cfg.newBlock();
    const dispatch = try cfg.newBlock();
    const merge = try cfg.newBlock();
    {
        var bb = cfg.getBlock(current_block.*);
        try bb.addInstr(.{ .op = .try_begin });
        bb.terminator = .jump;
        bb.successors[0] = try_start;
    }
    try cfg.addEdge(current_block.*, try_start);
    current_block.* = try_start;
    try control_stack.append(.{
        .kind = .block,
        .target_block = merge,
        .merge_block = merge,
        .stack_depth = vstack.items.len - sig_info.param_arity,
        .result_vreg = sig_info.result_vreg,
        .result_type = sig_info.result_type,
        .wasm_pc = entry_pc,
        .opcode = 0x06,
        .arity = sig_info.result_arity,
        .in_try_body = true,
        .try_start_block = try_start,
        .catch_dispatch_block = dispatch,
    });
}

pub fn handleCatchOpcode(
    cfg: *ControlFlowGraph,
    current_block: *u32,
    vstack: *ArrayList(u16),
    control_stack: anytype,
    tag_idx: u32,
) !void {
    if (control_stack.items.len == 0) return error.InvalidControlFlowTarget;
    const entry = &control_stack.items[control_stack.items.len - 1];
    try finishCurrentArm(cfg, current_block, vstack, entry);
    const handler = try cfg.newBlock();
    try entry.catch_clauses.append(cfg.allocator, .{ .tag_idx = tag_idx, .handler_block = handler });
    try cfg.try_blocks.append(.{
        .try_start_block = entry.try_start_block,
        .try_end_block = entry.try_end_block,
        .catch_block_id = handler,
        .tag_idx = tag_idx,
    });
    current_block.* = handler;
    try pushTagParams(cfg, handler, vstack, tag_idx);
}

pub fn handleCatchAllOpcode(
    cfg: *ControlFlowGraph,
    current_block: *u32,
    vstack: *ArrayList(u16),
    control_stack: anytype,
) !void {
    if (control_stack.items.len == 0) return;
    const entry = &control_stack.items[control_stack.items.len - 1];
    try finishCurrentArm(cfg, current_block, vstack, entry);
    const handler = try cfg.newBlock();
    entry.catch_all_block = handler;
    try cfg.try_blocks.append(.{
        .try_start_block = entry.try_start_block,
        .try_end_block = entry.try_end_block,
        .catch_block_id = handler,
        .tag_idx = null,
    });
    current_block.* = handler;
}

pub fn handleThrowOpcode(
    cfg: *ControlFlowGraph,
    current_block: *u32,
    vstack: *ArrayList(u16),
    control_stack: anytype,
    tag_idx: u32,
) !void {
    try popThrowParams(cfg, current_block.*, vstack, tag_idx);
    if (activeTryDispatchBlock(control_stack)) |disp_blk| {
        {
            var bb = cfg.getBlock(current_block.*);
            try bb.addInstr(.{
                .op = .throw_exception,
                .extra = tag_idx,
                .alignment = disp_blk + 1,
            });
            bb.terminator = .jump;
            bb.successors[0] = disp_blk;
        }
        try cfg.addEdge(current_block.*, disp_blk);
    } else {
        var bb = cfg.getBlock(current_block.*);
        try bb.addInstr(.{
            .op = .throw_exception,
            .extra = tag_idx,
            .alignment = 0,
        });
        bb.terminator = .unreachable_trap;
    }
    current_block.* = try cfg.newBlock();
}

pub fn handleRethrowOpcode(
    cfg: *ControlFlowGraph,
    current_block: *u32,
    control_stack: anytype,
    label_idx: u32,
) !void {
    if (activeTryDispatchBlock(control_stack)) |disp_blk| {
        {
            var bb = cfg.getBlock(current_block.*);
            try bb.addInstr(.{
                .op = .rethrow_exception,
                .extra = label_idx,
                .alignment = disp_blk + 1,
            });
            bb.terminator = .jump;
            bb.successors[0] = disp_blk;
        }
        try cfg.addEdge(current_block.*, disp_blk);
    } else {
        var bb = cfg.getBlock(current_block.*);
        try bb.addInstr(.{
            .op = .rethrow_exception,
            .extra = label_idx,
            .alignment = 0,
        });
        bb.terminator = .unreachable_trap;
    }
    current_block.* = try cfg.newBlock();
}

pub fn finalizeTryOnEnd(
    cfg: *ControlFlowGraph,
    current_block: *u32,
    control_stack: anytype,
    entry: anytype,
) !void {
    return finalizeTryWithOuterDispatch(cfg, current_block, entry, activeTryDispatchBlock(control_stack));
}

pub fn finalizeTryDelegate(
    cfg: *ControlFlowGraph,
    current_block: *u32,
    control_stack: anytype,
    entry: anytype,
    label_idx: u32,
) !void {
    const outer_disp = try resolveDelegateDispatchBlock(control_stack, label_idx);
    return finalizeTryWithOuterDispatch(cfg, current_block, entry, outer_disp);
}

fn finalizeTryWithOuterDispatch(
    cfg: *ControlFlowGraph,
    current_block: *u32,
    entry: anytype,
    outer_disp_opt: ?u32,
) !void {
    if (entry.in_try_body) {
        var bb = cfg.getBlock(current_block.*);
        const is_reachable = (current_block.* == cfg.entry_block) or (bb.predecessors.items.len > 0) or (bb.instructions.items.len > 0);
        if (bb.terminator == .fallthrough and is_reachable) {
            try bb.addInstr(.{ .op = .try_end });
        }
    }

    // Build catch_dispatch_block landing pad: decrement try_depth, match tag, clear pending.
    var cur_disp = entry.catch_dispatch_block;
    {
        var db = cfg.getBlock(cur_disp);
        try db.addInstr(.{ .op = .try_end });
    }
    for (entry.catch_clauses.items) |clause| {
        const cmp_v = try cfg.allocVreg();
        const clear_blk = try cfg.newBlock();
        const next_blk = try cfg.newBlock();
        {
            var cb = cfg.getBlock(clear_blk);
            try cb.addInstr(.{ .op = .clear_exception });
            cb.terminator = .jump;
            cb.successors[0] = clause.handler_block;
        }
        try cfg.addEdge(clear_blk, clause.handler_block);

        {
            var db = cfg.getBlock(cur_disp);
            try db.addInstr(.{ .op = .check_exception_tag, .dst = .{ .vreg = cmp_v }, .extra = clause.tag_idx });
            try db.addInstr(.{ .op = .branch_if, .src1 = .{ .vreg = cmp_v }, .extra = clear_blk });
            db.terminator = .branch;
            db.successors = .{ clear_blk, next_blk };
        }
        try cfg.addEdge(cur_disp, clear_blk);
        try cfg.addEdge(cur_disp, next_blk);
        cur_disp = next_blk;
    }

    if (entry.catch_all_block != 0) {
        {
            var db = cfg.getBlock(cur_disp);
            try db.addInstr(.{ .op = .clear_exception });
            db.terminator = .jump;
            db.successors[0] = entry.catch_all_block;
        }
        try cfg.addEdge(cur_disp, entry.catch_all_block);
    } else if (outer_disp_opt) |outer_disp| {
        {
            var db = cfg.getBlock(cur_disp);
            try db.addInstr(.{ .op = .rethrow_exception, .alignment = outer_disp + 1 });
            db.terminator = .jump;
            db.successors[0] = outer_disp;
        }
        try cfg.addEdge(cur_disp, outer_disp);
    } else {
        var db = cfg.getBlock(cur_disp);
        try db.addInstr(.{ .op = .rethrow_exception, .alignment = 0 });
        db.terminator = .unreachable_trap;
    }
}
