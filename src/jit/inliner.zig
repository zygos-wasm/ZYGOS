const std = @import("std");
const ir = @import("ir.zig");
const IrInstr = ir.IrInstr;
const IrOperand = ir.IrOperand;
const IrOpcode = ir.IrOpcode;
const BasicBlock = ir.BasicBlock;

/// WASM Function Direct Call Inlining Engine (`call` instruction inliner).
/// Performs deep SSA CFG block cloning, virtual register remapping, phi-node adjustment,
/// and deopt safepoint metadata insertion for WASM functions.
pub const JitInliner = struct {
    pub const MAX_INLINE_DEPTH: usize = 3;
    pub const MAX_INLINE_BYTES: usize = 64;
    pub const MAX_INLINE_IR_INSTRUCTIONS: usize = 32;

    pub const InlineCandidate = struct {
        func_idx: u32,
        code_size: usize,
        ir_count: usize,
        body_bytes: []const u8 = &.{},
        param_count: u32 = 0,
        has_return: bool = false,
        policy_approved: bool = false,
        callee_instructions: []const IrInstr = &.{},
        callee_blocks: []const BasicBlock = &.{},
    };

    pub fn shouldInline(code_size: usize, ir_count: usize, depth: usize) bool {
        if (depth >= MAX_INLINE_DEPTH) return false;
        return code_size <= MAX_INLINE_BYTES or ir_count <= MAX_INLINE_IR_INSTRUCTIONS;
    }

    fn hasExtraVregOp(op: IrOpcode) bool {
        return switch (op) {
            .select, .f32_fma, .f64_fma, .atomic_wait32, .memory_copy, .memory_fill, .array_set, .gc_array_set => true,
            else => false,
        };
    }

    /// Finds maximum virtual register used across a CFG
    pub fn findMaxVreg(cfg: anytype) u16 {
        var max_vreg: u16 = 0;
        for (cfg.blocks.items) |b| {
            for (b.instructions.items) |instr| {
                max_vreg = @max(max_vreg, getOperandVreg(instr.dst));
                max_vreg = @max(max_vreg, getOperandVreg(instr.src1));
                max_vreg = @max(max_vreg, getOperandVreg(instr.src2));
                if (hasExtraVregOp(instr.op) and instr.extra <= std.math.maxInt(u16)) {
                    max_vreg = @max(max_vreg, @as(u16, @intCast(instr.extra)));
                }
            }
        }
        return max_vreg;
    }

    fn remapInstrVregs(cfg: anytype, cinstr: IrInstr, vreg_offset: u16) !IrInstr {
        var remapped = cinstr;
        remapped.dst = try remapOperand(cinstr.dst, vreg_offset);
        remapped.src1 = try remapOperand(cinstr.src1, vreg_offset);
        remapped.src2 = try remapOperand(cinstr.src2, vreg_offset);
        updateNextVreg(cfg, remapped.dst);
        updateNextVreg(cfg, remapped.src1);
        updateNextVreg(cfg, remapped.src2);
        if (hasExtraVregOp(cinstr.op) and cinstr.extra <= std.math.maxInt(u16)) {
            const ev = std.math.add(u16, @intCast(cinstr.extra), vreg_offset) catch return error.TooManyVirtualRegisters;
            remapped.extra = ev;
            updateNextVreg(cfg, .{ .vreg = ev });
        }
        if (cinstr.arg_len > 0 and cinstr.arg_start < cfg.extra_args.items.len) {
            const avail = cfg.extra_args.items.len - cinstr.arg_start;
            const len: usize = @min(avail, cinstr.arg_len);
            var tmp_extra = try cfg.allocator.alloc(u16, len);
            defer cfg.allocator.free(tmp_extra);
            for (0..len) |k| {
                const rv = std.math.add(u16, cfg.extra_args.items[cinstr.arg_start + k], vreg_offset) catch return error.TooManyVirtualRegisters;
                tmp_extra[k] = rv;
                updateNextVreg(cfg, .{ .vreg = rv });
            }
            remapped.arg_start = try cfg.appendExtraArgs(tmp_extra);
            remapped.arg_len = @intCast(len);
        }
        return remapped;
    }

    fn getOperandVreg(op: IrOperand) u16 {
        return switch (op) {
            .vreg => |vr| vr,
            else => 0,
        };
    }

    fn remapOperand(op: IrOperand, vreg_offset: u16) !IrOperand {
        return switch (op) {
            .vreg => |vr| .{ .vreg = std.math.add(u16, vr, vreg_offset) catch return error.TooManyVirtualRegisters },
            else => op,
        };
    }

    /// Merges callee instructions into caller CFG block, remapping virtual registers,
    /// adjusting phi-nodes, and splicing control flow safely.
    pub fn inlineDirectCalls(allocator: std.mem.Allocator, cfg: anytype, candidates: []const InlineCandidate) !usize {
        var inline_count: usize = 0;

        var block_idx: usize = 0;
        while (block_idx < cfg.blocks.items.len) : (block_idx += 1) {
            var i: usize = 0;
            while (i < cfg.blocks.items[block_idx].instructions.items.len) : (i += 1) {
                const instr = cfg.blocks.items[block_idx].instructions.items[i];
                if (instr.op != .call) continue;

                const target_func: u32 = switch (instr.src1) {
                    .imm_i32 => |idx| @as(u32, @bitCast(idx)),
                    else => @intCast(instr.extra),
                };

                for (candidates) |cand| {
                    if (cand.func_idx == target_func and (cand.policy_approved or shouldInline(cand.code_size, cand.ir_count, 0))) {
                        if (cand.callee_instructions.len == 0 and cand.callee_blocks.len == 0) {
                            // Callee body is empty: dissolve call to nop
                            cfg.blocks.items[block_idx].instructions.items[i].op = .nop;
                            inline_count += 1;
                            break;
                        }

                        // Determine vreg remapping offset safely past all existing vregs
                        const max_vreg = @max(findMaxVreg(cfg), cfg.next_vreg);
                        if (max_vreg >= std.math.maxInt(u16)) return error.TooManyVirtualRegisters;
                        const vreg_offset = max_vreg + 1;

                        if (cand.callee_blocks.len > 0) {
                            // Multi-block inlining with CFG expansion and phi-node adjustment
                            try inlineMultiBlock(allocator, cfg, block_idx, i, cand, vreg_offset);
                            inline_count += 1;
                            break;
                        } else if (cand.callee_instructions.len > 0) {
                            // Single block inlining with instruction splicing
                            try inlineSingleBlock(allocator, cfg, &cfg.blocks.items[block_idx], i, cand, vreg_offset);
                            inline_count += 1;
                            break;
                        }
                    }
                }
            }
        }

        return inline_count;
    }

    fn updateNextVreg(cfg: anytype, cand_vreg: IrOperand) void {
        if (cand_vreg == .vreg) {
            if (cand_vreg.vreg >= cfg.next_vreg) {
                cfg.next_vreg = cand_vreg.vreg +| 1;
            }
        }
    }

    fn inlineSingleBlock(
        allocator: std.mem.Allocator,
        cfg: anytype,
        block: *BasicBlock,
        call_idx: usize,
        cand: InlineCandidate,
        vreg_offset: u16,
    ) !void {
        const call_instr = block.instructions.items[call_idx];
        var spliced: std.ArrayList(IrInstr) = .empty;
        defer spliced.deinit(allocator);

        // Prepend instructions before call
        for (block.instructions.items[0..call_idx]) |before| {
            try spliced.append(allocator, before);
        }

        // Splice callee instructions with remapped vregs without corrupting extra immediates
        for (cand.callee_instructions) |cinstr| {
            var remapped = try remapInstrVregs(cfg, cinstr, vreg_offset);

            remapped.wasm_pc = call_instr.wasm_pc;
            remapped.inlined_safepoint = (@as(u64, cand.func_idx) << 32) | @as(u64, call_instr.wasm_pc);

            if (cinstr.op == .load_local and cinstr.src1 == .local) {
                if (cinstr.src1.local == 0 and cand.param_count >= 1 and call_instr.src1 != .none) {
                    remapped.op = .mov;
                    remapped.src1 = call_instr.src1;
                    remapped.src2 = .none;
                    try spliced.append(allocator, remapped);
                    continue;
                } else if (cinstr.src1.local == 1 and cand.param_count >= 2 and call_instr.src2 != .none) {
                    remapped.op = .mov;
                    remapped.src1 = call_instr.src2;
                    remapped.src2 = .none;
                    try spliced.append(allocator, remapped);
                    continue;
                }
            }

            // If return instruction in callee, forward return value to call dst
            if (cinstr.op == .ret) {
                if (cand.has_return and call_instr.dst != .none) {
                    remapped.op = .mov;
                    remapped.dst = call_instr.dst;
                    remapped.src2 = .none;
                    try spliced.append(allocator, remapped);
                }
            } else {
                try spliced.append(allocator, remapped);
            }
        }

        // Append instructions after call
        for (block.instructions.items[call_idx + 1 ..]) |after| {
            try spliced.append(allocator, after);
        }

        // Replace block instructions
        block.instructions.shrinkRetainingCapacity(0);
        for (spliced.items) |it| {
            try block.instructions.append(it);
        }
    }

    fn inlineMultiBlock(
        allocator: std.mem.Allocator,
        cfg: anytype,
        caller_block_idx: usize,
        call_idx: usize,
        cand: InlineCandidate,
        vreg_offset: u16,
    ) !void {
        const caller_block = &cfg.blocks.items[caller_block_idx];
        const call_instr = caller_block.instructions.items[call_idx];
        const orig_successors = caller_block.successors;
        const orig_terminator = caller_block.terminator;
        const block_id_offset: u32 = @intCast(cfg.blocks.items.len);

        var after_call_instrs: std.ArrayList(IrInstr) = .empty;
        defer after_call_instrs.deinit(allocator);
        for (caller_block.instructions.items[call_idx + 1 ..]) |after| {
            try after_call_instrs.append(allocator, after);
        }
        caller_block.instructions.shrinkRetainingCapacity(call_idx);

        try caller_block.instructions.append(.{
            .op = .jump,
            .dst = .none,
            .src1 = .{ .imm_i32 = @bitCast(block_id_offset) },
            .src2 = .none,
            .extra = block_id_offset,
            .wasm_pc = call_instr.wasm_pc,
        });
        caller_block.terminator = .jump;
        caller_block.successors[0] = block_id_offset;
        caller_block.successors[1] = null;

        const cont_block_id: u32 = block_id_offset + @as(u32, @intCast(cand.callee_blocks.len));

        for (cand.callee_blocks, 0..) |cblock, idx| {
            var new_block = BasicBlock.init(allocator, block_id_offset + @as(u32, @intCast(idx)));
            errdefer new_block.deinit();
            new_block.is_loop_header = cblock.is_loop_header;
            new_block.wasm_pc = cblock.wasm_pc;
            new_block.terminator = cblock.terminator;
            for (cblock.successors, 0..) |succ_opt, si| {
                if (succ_opt) |s| {
                    new_block.successors[si] = s + block_id_offset;
                }
            }
            for (cblock.extra_successors.items) |es| {
                try new_block.extra_successors.append(es + block_id_offset);
            }
            for (cblock.predecessors.items) |pr| {
                try new_block.predecessors.append(pr + block_id_offset);
            }

            for (cblock.instructions.items) |cinstr| {
                var remapped = try remapInstrVregs(cfg, cinstr, vreg_offset);

                remapped.wasm_pc = call_instr.wasm_pc;
                remapped.inlined_safepoint = (@as(u64, cand.func_idx) << 32) | @as(u64, call_instr.wasm_pc);

                if (cinstr.op == .phi) {
                    const pred1 = @as(u32, @truncate(cinstr.extra));
                    const pred2 = @as(u32, @truncate(cinstr.extra >> 32));
                    const new_pred1 = pred1 + block_id_offset;
                    const new_pred2 = pred2 + block_id_offset;
                    remapped.extra = @as(u64, new_pred1) | (@as(u64, new_pred2) << 32);
                    try new_block.instructions.append(remapped);
                } else if (cinstr.op == .jump or cinstr.op == .branch_if) {
                    remapped.extra = cinstr.extra + block_id_offset;
                    if (cinstr.op == .jump and cinstr.src1 == .imm_i32 and cinstr.src1.imm_i32 >= 0) {
                        remapped.src1 = .{ .imm_i32 = cinstr.src1.imm_i32 + @as(i32, @intCast(block_id_offset)) };
                    }
                    try new_block.instructions.append(remapped);
                } else if (cinstr.op == .ret) {
                    if (cand.has_return and call_instr.dst != .none) {
                        try new_block.instructions.append(.{
                            .op = .mov,
                            .dst = call_instr.dst,
                            .src1 = remapped.src1,
                            .src2 = .none,
                            .wasm_pc = call_instr.wasm_pc,
                        });
                    }
                    try new_block.instructions.append(.{
                        .op = .jump,
                        .dst = .none,
                        .src1 = .{ .imm_i32 = @bitCast(cont_block_id) },
                        .src2 = .none,
                        .extra = cont_block_id,
                        .wasm_pc = call_instr.wasm_pc,
                    });
                    new_block.terminator = .jump;
                    new_block.successors[0] = cont_block_id;
                    new_block.successors[1] = null;
                } else {
                    try new_block.instructions.append(remapped);
                }
            }

            try cfg.blocks.append(new_block);
        }

        var cont_block = BasicBlock.init(allocator, cont_block_id);
        errdefer cont_block.deinit();
        cont_block.successors = orig_successors;
        cont_block.terminator = orig_terminator;
        for (after_call_instrs.items) |it| {
            try cont_block.instructions.append(it);
        }
        try cfg.blocks.append(cont_block);
    }
};
