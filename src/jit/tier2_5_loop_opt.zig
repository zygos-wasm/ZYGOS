const std = @import("std");
const ir = @import("ir.zig");
const loop_unroll = @import("loop_unroll.zig");

/// Memory Alias Analyzer for Tier 2.5 JIT LICM & Scalar Replacement
pub const MemoryAliasAnalyzer = struct {
    has_memory_stores: bool = false,
    has_global_stores: bool = false,
    stored_addresses: std.AutoHashMap(u16, void),

    pub fn init(allocator: std.mem.Allocator) MemoryAliasAnalyzer {
        return .{
            .stored_addresses = std.AutoHashMap(u16, void).init(allocator),
        };
    }

    pub fn deinit(self: *MemoryAliasAnalyzer) void {
        self.stored_addresses.deinit();
    }

    /// Analyzes memory and global mutations within a loop block
    pub fn analyzeLoopMemoryEffects(self: *MemoryAliasAnalyzer, bb: *const ir.BasicBlock) !void {
        for (bb.instructions.items) |inst| {
            switch (inst.op) {
                .i32_store, .i64_store, .f32_store, .f64_store, .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32 => {
                    self.has_memory_stores = true;
                    if (inst.src1 == .vreg) {
                        try self.stored_addresses.put(inst.src1.vreg, {});
                    }
                },
                .memory_copy, .memory_fill, .memory_grow, .atomic_store, .atomic_store8, .atomic_store16, .atomic_store32, .atomic_rmw_add, .atomic_rmw8_add_u, .atomic_rmw16_add_u, .atomic_rmw32_add_u, .atomic_wait32, .atomic_notify, .atomic_fence, .call, .call_indirect, .call_ref => {
                    self.has_memory_stores = true;
                    self.has_global_stores = true;
                },
                .global_set, .store_local => {
                    self.has_global_stores = true;
                },
                else => {},
            }
        }
    }

    /// Checks if a memory load instruction aliases with any in-loop stores
    pub fn isLoadInvariant(self: *const MemoryAliasAnalyzer, inst: ir.IrInstr) bool {
        return switch (inst.op) {
            .i32_load, .i64_load, .f32_load, .f64_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u => !self.has_memory_stores,
            .global_get => !self.has_global_stores,
            .tls_base => true,
            .load_local => !self.has_global_stores,
            else => false,
        };
    }
};

/// Tier 2.5 Pure-Zig Standalone Loop Optimizer (LICM, Memory Alias Analysis & Vector Unrolling).
pub const Tier25LoopOptimizer = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Tier25LoopOptimizer {
        return .{ .allocator = allocator };
    }

    /// Hoists loop-invariant instructions (LICM) and invariant memory loads via Memory Alias Analysis.
    pub fn hoistLoopInvariants(self: *Tier25LoopOptimizer, cfg: *ir.ControlFlowGraph, loop_header_id: u32) !bool {
        var hoisted = false;

        // Create loop pre-header block if not present
        const preheader_id = try cfg.newBlock();

        // Track registers defined inside the loop and their definition counts
        var loop_defs = std.AutoHashMap(u16, u32).init(self.allocator);
        defer loop_defs.deinit();

        var alias_analyzer = MemoryAliasAnalyzer.init(self.allocator);
        defer alias_analyzer.deinit();

        // Compute natural loop membership via reverse DFS from backedges to loop_header_id
        var loop_blocks = std.AutoHashMap(u32, void).init(self.allocator);
        defer loop_blocks.deinit();
        if (loop_header_id < cfg.blocks.items.len) {
            try loop_blocks.put(loop_header_id, {});
            var worklist = std.ArrayListUnmanaged(u32).empty;
            defer worklist.deinit(self.allocator);
            for (cfg.blocks.items[loop_header_id].predecessors.items) |pred_id| {
                if (pred_id >= loop_header_id and pred_id != preheader_id) {
                    if (!loop_blocks.contains(pred_id)) {
                        try loop_blocks.put(pred_id, {});
                        try worklist.append(self.allocator, pred_id);
                    }
                }
            }
            while (worklist.pop()) |bid| {
                if (bid >= cfg.blocks.items.len) continue;
                for (cfg.blocks.items[bid].predecessors.items) |p| {
                    if (p != preheader_id and !loop_blocks.contains(p) and p >= loop_header_id) {
                        try loop_blocks.put(p, {});
                        try worklist.append(self.allocator, p);
                    }
                }
            }
        }

        // Pass 1: Analyze all register definitions and memory mutations inside loop
        for (cfg.blocks.items) |bb| {
            if (loop_blocks.contains(bb.id)) {
                try alias_analyzer.analyzeLoopMemoryEffects(&bb);
                for (bb.instructions.items) |inst| {
                    if (inst.dst == .vreg) {
                        const prev = loop_defs.get(inst.dst.vreg) orelse 0;
                        try loop_defs.put(inst.dst.vreg, prev + 1);
                    }
                }
            }
        }

        // Pass 2: Iteratively hoist loop-invariant instructions until fixpoint
        var pass_changed = true;
        while (pass_changed) {
            pass_changed = false;
            for (cfg.blocks.items) |*bb| {
                if (bb.id == loop_header_id) {
                    var i: usize = 0;
                    while (i < bb.instructions.items.len) {
                        const inst = bb.instructions.items[i];

                        const is_pure_arithmetic = switch (inst.op) {
                            .const_i32, .const_f32, .const_i64, .const_f64, .i32_add, .i32_sub, .i32_mul, .i64_add, .i64_sub, .i64_mul, .f32_add, .f32_sub, .f32_mul, .f64_add, .f64_sub, .f64_mul => true,
                            else => false,
                        };

                        const is_invariant_load = alias_analyzer.isLoadInvariant(inst);

                        const dst_single_def = if (inst.dst == .vreg) (loop_defs.get(inst.dst.vreg) orelse 0) == 1 else false;
                        const src1_invariant = if (inst.src1 == .vreg) !loop_defs.contains(inst.src1.vreg) else true;
                        const src2_invariant = if (inst.src2 == .vreg) !loop_defs.contains(inst.src2.vreg) else true;

                        if (dst_single_def and (is_pure_arithmetic or is_invariant_load) and src1_invariant and src2_invariant) {
                            try cfg.blocks.items[preheader_id].instructions.append(inst);
                            _ = bb.instructions.unmanaged.orderedRemove(i);
                            bb.instructions.items = bb.instructions.unmanaged.items;

                            if (inst.dst == .vreg) {
                                _ = loop_defs.remove(inst.dst.vreg);
                            }
                            hoisted = true;
                            pass_changed = true;
                            continue;
                        }
                        i += 1;
                    }
                }
            }
        }

        if (hoisted) {
            cfg.blocks.items[preheader_id].terminator = .jump;
            cfg.blocks.items[preheader_id].successors[0] = loop_header_id;

            // Redirect forward predecessors of loop_header_id to enter via preheader_id
            var p_idx: usize = 0;
            while (p_idx < cfg.blocks.items[loop_header_id].predecessors.items.len) {
                const pred_id = cfg.blocks.items[loop_header_id].predecessors.items[p_idx];
                if (pred_id < loop_header_id and pred_id != preheader_id) {
                    var pred_bb = &cfg.blocks.items[pred_id];
                    for (&pred_bb.successors) |*s_opt| {
                        if (s_opt.* == loop_header_id) s_opt.* = preheader_id;
                    }
                    for (pred_bb.instructions.items) |*p_inst| {
                        if (p_inst.op == .jump or p_inst.op == .branch_if) {
                            if (p_inst.extra == loop_header_id) p_inst.extra = preheader_id;
                            if (p_inst.src1 == .imm_i32 and p_inst.src1.imm_i32 == @as(i32, @intCast(loop_header_id))) {
                                p_inst.src1 = .{ .imm_i32 = @intCast(preheader_id) };
                            }
                        }
                    }
                    for (cfg.blocks.items[loop_header_id].instructions.items) |*h_inst| {
                        if (h_inst.op == .phi) {
                            const p1: u32 = @truncate(h_inst.extra);
                            const p2: u32 = @truncate(h_inst.extra >> 32);
                            const np1 = if (p1 == pred_id) preheader_id else p1;
                            const np2 = if (p2 == pred_id) preheader_id else p2;
                            h_inst.extra = @as(u64, np1) | (@as(u64, np2) << 32);
                        }
                    }
                    try cfg.blocks.items[preheader_id].predecessors.append(pred_id);
                    _ = cfg.blocks.items[loop_header_id].predecessors.orderedRemove(p_idx);
                    continue;
                }
                p_idx += 1;
            }
            if (cfg.entry_block == loop_header_id and cfg.blocks.items[preheader_id].predecessors.items.len == 0) {
                cfg.entry_block = preheader_id;
            }
            try cfg.blocks.items[loop_header_id].predecessors.append(preheader_id);
        } else {
            if (cfg.blocks.pop()) |unused| {
                var blk = unused;
                blk.deinit();
            }
        }

        return hoisted;
    }

    /// Unrolls counted loops in the CFG using the requested unroll factor.
    pub fn unrollCountedLoops(
        self: *Tier25LoopOptimizer,
        cfg: *ir.ControlFlowGraph,
        factor: loop_unroll.LoopUnrollEngine.UnrollFactor,
    ) !usize {
        return loop_unroll.LoopUnrollEngine.performLoopUnrolling(self.allocator, cfg, factor);
    }

    /// Unrolls counted loops 4x and marks pure scalar arithmetic for 4-lane vector execution.
    pub fn applyVectorUnrolling(self: *Tier25LoopOptimizer, cfg: *ir.ControlFlowGraph) !void {
        _ = loop_unroll.LoopUnrollEngine.performLoopUnrolling(self.allocator, cfg, .factor_4) catch 0;
        for (cfg.blocks.items) |*bb| {
            var new_insts = ir.ArrayList(ir.IrInstr).init(self.allocator);
            errdefer new_insts.deinit();

            for (bb.instructions.items) |inst| {
                switch (inst.op) {
                    .f32_add, .f64_add, .i32_add, .i64_add, .i32_sub, .i64_sub, .f32_sub, .f64_sub, .i32_mul, .i64_mul, .f32_mul, .f64_mul => {
                        var vectorized = inst;
                        vectorized.extra = 4;
                        try new_insts.append(vectorized);
                    },
                    else => try new_insts.append(inst),
                }
            }

            bb.instructions.deinit();
            bb.instructions = new_insts;
        }
    }
};
