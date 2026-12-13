const std = @import("std");
const jit = @import("../jit_impl.zig");

const ArrayList = jit.ArrayList;
const IrOperand = jit.IrOperand;
const IrOpcode = jit.IrOpcode;
const IrInstr = jit.IrInstr;
const BasicBlock = jit.BasicBlock;
const ControlFlowGraph = jit.ControlFlowGraph;

/// Production SSA Optimization Suite for Long-Running Enterprise Workloads.
/// Implements Dead Code Elimination (DCE), Constant Folding, SIMD Auto-Vectorization, and Loop Unrolling.
pub const SsaOptimizerP24 = struct {
    allocator: std.mem.Allocator,
    eliminated_dead_instructions: usize = 0,
    folded_constants: usize = 0,
    vectorized_loops: usize = 0,

    pub fn init(allocator: std.mem.Allocator) SsaOptimizerP24 {
        return .{ .allocator = allocator };
    }

    /// Runs all SSA optimization passes over the Control Flow Graph.
    pub fn optimize(self: *SsaOptimizerP24, cfg: *ControlFlowGraph) !void {
        try self.runConstantFolding(cfg);
        try self.runDeadCodeElimination(cfg);
        try self.runLoopUnrollAndVectorize(cfg);
    }

    /// Pass 1: Constant Folding & Propagation over SSA instructions.
    fn runConstantFolding(self: *SsaOptimizerP24, cfg: *ControlFlowGraph) !void {
        for (cfg.blocks.items) |bb| {
            for (bb.instructions.items) |*instr| {
                switch (instr.op) {
                    .i32_add => {
                        if (instr.src1 == .imm_i32 and instr.src2 == .imm_i32) {
                            const c1 = instr.src1.imm_i32;
                            const c2 = instr.src2.imm_i32;
                            instr.op = .mov;
                            instr.src1 = .{ .imm_i32 = c1 +% c2 };
                            instr.src2 = .none;
                            self.folded_constants += 1;
                        } else if (instr.src2 == .imm_i32 and instr.src2.imm_i32 == 0) {
                            instr.op = .mov;
                            instr.src2 = .none;
                            self.folded_constants += 1;
                        } else if (instr.src1 == .imm_i32 and instr.src1.imm_i32 == 0) {
                            instr.op = .mov;
                            instr.src1 = instr.src2;
                            instr.src2 = .none;
                            self.folded_constants += 1;
                        }
                    },
                    .i32_sub => {
                        if (instr.src1 == .imm_i32 and instr.src2 == .imm_i32) {
                            const c1 = instr.src1.imm_i32;
                            const c2 = instr.src2.imm_i32;
                            instr.op = .mov;
                            instr.src1 = .{ .imm_i32 = c1 -% c2 };
                            instr.src2 = .none;
                            self.folded_constants += 1;
                        } else if (instr.src2 == .imm_i32 and instr.src2.imm_i32 == 0) {
                            instr.op = .mov;
                            instr.src2 = .none;
                            self.folded_constants += 1;
                        }
                    },
                    .i32_mul => {
                        if (instr.src1 == .imm_i32 and instr.src2 == .imm_i32) {
                            const c1 = instr.src1.imm_i32;
                            const c2 = instr.src2.imm_i32;
                            instr.op = .mov;
                            instr.src1 = .{ .imm_i32 = c1 *% c2 };
                            instr.src2 = .none;
                            self.folded_constants += 1;
                        } else if (instr.src2 == .imm_i32 and instr.src2.imm_i32 == 1) {
                            instr.op = .mov;
                            instr.src2 = .none;
                            self.folded_constants += 1;
                        } else if (instr.src1 == .imm_i32 and instr.src1.imm_i32 == 1) {
                            instr.op = .mov;
                            instr.src1 = instr.src2;
                            instr.src2 = .none;
                            self.folded_constants += 1;
                        } else if (instr.src2 == .imm_i32 and instr.src2.imm_i32 == 0) {
                            instr.op = .mov;
                            instr.src1 = .{ .imm_i32 = 0 };
                            instr.src2 = .none;
                            self.folded_constants += 1;
                        } else if (instr.src1 == .imm_i32 and instr.src1.imm_i32 == 0) {
                            instr.op = .mov;
                            instr.src1 = .{ .imm_i32 = 0 };
                            instr.src2 = .none;
                            self.folded_constants += 1;
                        }
                    },
                    else => {},
                }
            }
        }
    }

    /// Pass 2: Dead Code Elimination (DCE) removing instructions with unread dst vregs.
    pub fn runDeadCodeElimination(self: *SsaOptimizerP24, cfg: *ControlFlowGraph) !void {
        const num_vregs = cfg.next_vreg;
        if (num_vregs == 0) return;

        const vreg_use_counts = try self.allocator.alloc(u32, num_vregs);
        defer self.allocator.free(vreg_use_counts);
        @memset(vreg_use_counts, 0);

        // Count uses of all vregs (including extra vregs, extra_args, and OSR snapshots)
        for (cfg.blocks.items) |bb| {
            for (bb.instructions.items) |instr| {
                incrementUse(vreg_use_counts, instr.src1);
                incrementUse(vreg_use_counts, instr.src2);
                if (hasExtraVreg(instr.op) and instr.extra < num_vregs) {
                    vreg_use_counts[@intCast(instr.extra)] += 1;
                }
                if (instr.arg_len > 0 and instr.arg_start < cfg.extra_args.items.len) {
                    const end_idx = @min(cfg.extra_args.items.len, @as(usize, instr.arg_start) + @as(usize, instr.arg_len));
                    for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
                        if (ev < num_vregs) vreg_use_counts[ev] += 1;
                    }
                }
            }
        }
        for (cfg.osr_snapshots.items) |snap| {
            for (snap.vstack) |slot| {
                if (slot.vreg < num_vregs) vreg_use_counts[slot.vreg] += 1;
            }
        }

        // Eliminate pure instructions whose destination is never used
        for (cfg.blocks.items) |*bb| {
            var i: usize = 0;
            while (i < bb.instructions.items.len) {
                const instr = bb.instructions.items[i];
                if (instr.dst == .vreg) {
                    const v = instr.dst.vreg;
                    if (v < vreg_use_counts.len and vreg_use_counts[v] == 0) {
                        if (isSideEffectFree(instr.op)) {
                            _ = bb.instructions.orderedRemove(i);
                            self.eliminated_dead_instructions += 1;
                            continue;
                        }
                    }
                }
                i += 1;
            }
        }
    }

    fn runLoopUnrollAndVectorize(self: *SsaOptimizerP24, cfg: *ControlFlowGraph) !void {
        var eg = @import("neuro_egraph.zig").SymbolicEGraph.init(self.allocator);
        defer eg.deinit();
        const stats = try eg.optimizeCfg(cfg, 256);
        self.folded_constants += stats.rewrites_applied;
        const unrolled = @import("loop_unroll.zig").LoopUnrollEngine.performLoopUnrolling(self.allocator, cfg, .factor_4) catch 0;
        self.vectorized_loops += unrolled;
    }

    fn hasExtraVreg(op: IrOpcode) bool {
        return switch (op) {
            .select, .memory_copy, .memory_fill, .f32_fma, .f64_fma, .atomic_wait32, .array_set, .gc_array_set => true,
            else => false,
        };
    }

    fn incrementUse(counts: []u32, op: IrOperand) void {
        switch (op) {
            .vreg => |v| {
                if (v < counts.len) counts[v] += 1;
            },
            else => {},
        }
    }

    fn isSideEffectFree(op: IrOpcode) bool {
        return switch (op) {
            .mov, .const_i32, .const_i64, .const_f32, .const_f64, .load_local, .select, .i32_add, .i32_sub, .i32_mul, .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_s, .i32_shr_u, .i32_rotl, .i32_rotr, .i32_clz, .i32_ctz, .i32_popcnt, .i32_eqz, .i64_add, .i64_sub, .i64_mul, .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_s, .i64_shr_u, .i64_rotl, .i64_rotr, .i64_clz, .i64_ctz, .i64_popcnt, .i64_eqz, .f32_add, .f32_sub, .f32_mul, .f32_div, .f32_abs, .f32_neg, .f32_min, .f32_max, .f32_copysign, .f64_add, .f64_sub, .f64_mul, .f64_div, .f64_abs, .f64_neg, .f64_min, .f64_max, .f64_copysign, .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u, .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u, .i32_wrap_i64, .i64_extend_i32_s, .i64_extend_i32_u => true,
            else => false,
        };
    }
};
