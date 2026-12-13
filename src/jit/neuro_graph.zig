const std = @import("std");
const ir = @import("ir.zig");
const pgo_mod = @import("pgo_profiler.zig");

const ControlFlowGraph = ir.ControlFlowGraph;
const BasicBlock = ir.BasicBlock;
const IrOpcode = ir.IrOpcode;
const IrOperand = ir.IrOperand;
const PgoProfiler = pgo_mod.PgoProfiler;

pub const NODE_DIM: usize = 16;
pub const EMBEDDING_DIM: usize = 64;

pub const EdgeKind = enum(u8) {
    fallthrough = 0,
    branch_taken = 1,
    loop_backedge = 2,
    exception_edge = 3,
};

pub const GraphEdge = struct {
    from: u32,
    to: u32,
    kind: EdgeKind,
    dataflow_weight: u16,
    pgo_prob_bp: u16,
    has_pgo: bool,
};

pub const BlockNodeFeatures = struct {
    block_id: u32,
    features: [NODE_DIM]i16 = @splat(0),
    loop_depth: u8 = 0,
    is_cold: bool = false,
    is_loop_header: bool = false,
    estimated_native_bytes: u32 = 8,
    critical_path_cycles: u16 = 0,
    vreg_pressure: u16 = 0,
    pgo_true_bp: u16 = 5000,
    pgo_samples: u32 = 0,
};

/// Joint Control-Flow & Dataflow Graph representation for Neuro-Symbolic JIT passes.
pub const DataflowCfgGraph = struct {
    allocator: std.mem.Allocator,
    func_idx: u32,
    nodes: std.ArrayListUnmanaged(BlockNodeFeatures) = .empty,
    edges: std.ArrayListUnmanaged(GraphEdge) = .empty,
    vreg_def_block: std.AutoHashMapUnmanaged(u16, u32) = .empty,
    embedding: [EMBEDDING_DIM]i8 = @splat(0),

    pub fn build(
        allocator: std.mem.Allocator,
        cfg: *const ControlFlowGraph,
        func_idx: u32,
        pgo_opt: ?*const PgoProfiler,
    ) !DataflowCfgGraph {
        var graph = DataflowCfgGraph{
            .allocator = allocator,
            .func_idx = func_idx,
        };
        errdefer graph.deinit();

        const n_blocks = cfg.blocks.items.len;
        if (n_blocks == 0) return graph;

        try graph.nodes.resize(allocator, n_blocks);
        for (cfg.blocks.items, 0..) |bb, idx| {
            graph.nodes.items[idx] = .{
                .block_id = bb.id,
                .is_loop_header = bb.is_loop_header,
            };
            for (bb.instructions.items) |instr| {
                if (instr.dst == .vreg) {
                    try graph.vreg_def_block.put(allocator, instr.dst.vreg, @intCast(idx));
                }
            }
        }

        try graph.extractEdges(cfg, pgo_opt);
        try graph.computeNaturalLoopDepths(cfg);
        try graph.extractNodeFeatures(cfg, pgo_opt);
        graph.embedding = graph.computeGlobalEmbedding64();
        return graph;
    }

    pub fn deinit(self: *DataflowCfgGraph) void {
        self.nodes.deinit(self.allocator);
        self.edges.deinit(self.allocator);
        self.vreg_def_block.deinit(self.allocator);
    }

    fn blockDominates(self: *const DataflowCfgGraph, cfg: *const ControlFlowGraph, dom: u32, target: u32) !bool {
        const n = cfg.blocks.items.len;
        if (dom >= n or target >= n or cfg.entry_block >= n) return false;
        if (dom == target) return true;
        if (dom == cfg.entry_block) return true;

        var stack_vis: [256]bool = @splat(false);
        var heap_vis: ?[]bool = null;
        defer if (heap_vis) |buf| self.allocator.free(buf);
        const vis = if (n <= 256) stack_vis[0..n] else blk: {
            heap_vis = try self.allocator.alloc(bool, n);
            @memset(heap_vis.?, false);
            break :blk heap_vis.?;
        };

        var work = std.ArrayListUnmanaged(u32).empty;
        defer work.deinit(self.allocator);
        vis[cfg.entry_block] = true;
        try work.append(self.allocator, cfg.entry_block);

        while (work.items.len > 0) {
            const cur = work.items[work.items.len - 1];
            work.items.len -= 1;
            if (cur == target) return false;
            for (cfg.blocks.items[cur].successors) |succ_opt| {
                const s = succ_opt orelse continue;
                if (s < n and s != dom and !vis[s]) {
                    vis[s] = true;
                    try work.append(self.allocator, s);
                }
            }
        }
        return true;
    }

    fn extractEdges(self: *DataflowCfgGraph, cfg: *const ControlFlowGraph, pgo_opt: ?*const PgoProfiler) !void {
        const n_blocks = cfg.blocks.items.len;
        for (cfg.blocks.items, 0..) |bb, idx| {
            const pgo_info = queryBlockPgo(pgo_opt, self.func_idx, bb);
            const true_bp = pgo_info.true_bp;
            const has_pgo = pgo_info.has_pgo;

            for (bb.successors, 0..) |succ_opt, si| {
                const succ = succ_opt orelse continue;
                if (succ >= n_blocks) continue;
                if (si == 1 and bb.terminator != .branch and bb.successors[0] == succ) continue;
                const is_backedge = (succ == idx) or
                    (cfg.blocks.items[succ].is_loop_header and try self.blockDominates(cfg, succ, @intCast(idx)));
                const kind: EdgeKind = if (is_backedge)
                    .loop_backedge
                else if (bb.terminator == .branch and si == 0)
                    .branch_taken
                else
                    .fallthrough;

                var is_inverted = false;
                if (bb.instructions.items.len > 0) {
                    const last_ins = bb.instructions.items[bb.instructions.items.len - 1];
                    if (last_ins.op == .branch_if) is_inverted = last_ins.invert_cond;
                }
                const eff_true_bp: u16 = if (is_inverted) 10000 - true_bp else true_bp;

                const prob_bp: u16 = if (bb.terminator == .branch)
                    (if (si == 0) eff_true_bp else 10000 - eff_true_bp)
                else
                    10000;

                const df_weight = self.countCrossBlockDefUse(cfg, @intCast(idx), succ);
                try self.edges.append(self.allocator, .{
                    .from = @intCast(idx),
                    .to = succ,
                    .kind = kind,
                    .dataflow_weight = df_weight,
                    .pgo_prob_bp = prob_bp,
                    .has_pgo = has_pgo,
                });
            }
            for (bb.extra_successors.items) |succ| {
                if (succ >= n_blocks) continue;
                const is_backedge = (succ == idx) or
                    (cfg.blocks.items[succ].is_loop_header and try self.blockDominates(cfg, succ, @intCast(idx)));
                const kind: EdgeKind = if (is_backedge) .loop_backedge else .fallthrough;
                const df_weight = self.countCrossBlockDefUse(cfg, @intCast(idx), succ);
                try self.edges.append(self.allocator, .{
                    .from = @intCast(idx),
                    .to = succ,
                    .kind = kind,
                    .dataflow_weight = df_weight,
                    .pgo_prob_bp = 5000,
                    .has_pgo = false,
                });
            }
        }

        for (cfg.try_blocks.items) |tb| {
            if (tb.try_start_block < n_blocks and tb.catch_block_id < n_blocks) {
                try self.edges.append(self.allocator, .{
                    .from = tb.try_start_block,
                    .to = tb.catch_block_id,
                    .kind = .exception_edge,
                    .dataflow_weight = 1,
                    .pgo_prob_bp = 50,
                    .has_pgo = false,
                });
            }
        }
    }

    fn countCrossBlockDefUse(self: *const DataflowCfgGraph, cfg: *const ControlFlowGraph, from_id: u32, succ_id: u32) u16 {
        if (succ_id >= cfg.blocks.items.len) return 0;
        var count: u16 = 0;
        const succ_bb = &cfg.blocks.items[succ_id];
        for (succ_bb.instructions.items) |instr| {
            inline for (.{ instr.src1, instr.src2 }) |op| {
                if (op == .vreg) {
                    if (self.vreg_def_block.get(op.vreg)) |def_blk| {
                        if (def_blk == from_id or def_blk != succ_id) count +|= 1;
                    }
                }
            }
            if (hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16)) {
                if (self.vreg_def_block.get(@intCast(instr.extra))) |def_blk| {
                    if (def_blk == from_id or def_blk != succ_id) count +|= 1;
                }
            }
        }
        return count;
    }

    fn computeNaturalLoopDepths(self: *DataflowCfgGraph, cfg: *const ControlFlowGraph) !void {
        const n = cfg.blocks.items.len;
        if (n == 0) return;

        var queue = std.ArrayListUnmanaged(u32).empty;
        defer queue.deinit(self.allocator);
        var in_loop = try self.allocator.alloc(bool, n);
        defer self.allocator.free(in_loop);

        for (self.edges.items) |edge| {
            if (edge.kind != .loop_backedge) continue;

            @memset(in_loop, false);
            in_loop[edge.to] = true;
            self.nodes.items[edge.to].is_loop_header = true;

            queue.clearRetainingCapacity();
            if (!in_loop[edge.from]) {
                in_loop[edge.from] = true;
                try queue.append(self.allocator, edge.from);
            }

            while (queue.items.len > 0) {
                const cur = queue.items[queue.items.len - 1];
                queue.items.len -= 1;
                for (cfg.blocks.items[cur].predecessors.items) |pred| {
                    if (pred < n and !in_loop[pred] and try self.blockDominates(cfg, edge.to, pred)) {
                        in_loop[pred] = true;
                        try queue.append(self.allocator, pred);
                    }
                }
            }

            for (in_loop, 0..) |member, bi| {
                if (member and self.nodes.items[bi].loop_depth < 16) {
                    self.nodes.items[bi].loop_depth += 1;
                }
            }
        }
    }

    fn extractNodeFeatures(self: *DataflowCfgGraph, cfg: *const ControlFlowGraph, pgo_opt: ?*const PgoProfiler) !void {
        const n = cfg.blocks.items.len;
        var in_deg = try self.allocator.alloc(u16, n);
        defer self.allocator.free(in_deg);
        var out_deg = try self.allocator.alloc(u16, n);
        defer self.allocator.free(out_deg);
        @memset(in_deg, 0);
        @memset(out_deg, 0);

        for (self.edges.items) |e| {
            if (e.from < n) out_deg[e.from] +|= 1;
            if (e.to < n) in_deg[e.to] +|= 1;
        }

        var vreg_depth = std.AutoHashMapUnmanaged(u16, u16).empty;
        defer vreg_depth.deinit(self.allocator);
        var vreg_last_use = std.AutoHashMapUnmanaged(u16, u16).empty;
        defer vreg_last_use.deinit(self.allocator);

        for (cfg.blocks.items, 0..) |bb, idx| {
            vreg_depth.clearRetainingCapacity();
            vreg_last_use.clearRetainingCapacity();

            var alu_cnt: u16 = 0;
            var fp_cnt: u16 = 0;
            var simd_cnt: u16 = 0;
            var load_cnt: u16 = 0;
            var store_cnt: u16 = 0;
            var call_cnt: u16 = 0;
            var imm_cnt: u16 = 0;
            var has_trap: bool = (bb.terminator == .unreachable_trap);
            var crit_len: u16 = 0;
            var reuse_dist_sum: u32 = 0;
            var reuse_pairs: u32 = 0;
            var est_bytes: u32 = 8;

            for (bb.instructions.items, 0..) |instr, pos| {
                const lat = opcodeLatency(instr.op);
                est_bytes += opcodeNativeBytes(instr.op);

                if (instr.src1 == .imm_i32 or instr.src1 == .imm_i64 or instr.src2 == .imm_i32 or instr.src2 == .imm_i64) {
                    imm_cnt +|= 1;
                }

                switch (classifyOpcode(instr.op)) {
                    .scalar_alu => alu_cnt +|= 1,
                    .float_fma => fp_cnt +|= 1,
                    .simd => simd_cnt +|= 1,
                    .load => load_cnt +|= 1,
                    .store => store_cnt +|= 1,
                    .call => call_cnt +|= 1,
                    .trap => has_trap = true,
                    .ctrl => {},
                }

                var max_src_d: u16 = 0;
                inline for (.{ instr.src1, instr.src2 }) |op| {
                    if (op == .vreg) {
                        if (vreg_depth.get(op.vreg)) |d| {
                            max_src_d = @max(max_src_d, d);
                        }
                        if (vreg_last_use.get(op.vreg)) |prev_pos| {
                            reuse_dist_sum += @intCast(pos - prev_pos);
                            reuse_pairs += 1;
                        }
                        try vreg_last_use.put(self.allocator, op.vreg, @intCast(pos));
                    }
                }
                if (hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16)) {
                    const ev: u16 = @intCast(instr.extra);
                    if (vreg_depth.get(ev)) |d| max_src_d = @max(max_src_d, d);
                    if (vreg_last_use.get(ev)) |prev_pos| {
                        reuse_dist_sum += @intCast(pos - prev_pos);
                        reuse_pairs += 1;
                    }
                    try vreg_last_use.put(self.allocator, ev, @intCast(pos));
                }
                const new_d = max_src_d +| lat;
                crit_len = @max(crit_len, new_d);
                if (instr.dst == .vreg) {
                    try vreg_depth.put(self.allocator, instr.dst.vreg, new_d);
                }
            }

            const pgo_info = queryBlockPgo(pgo_opt, self.func_idx, bb);
            const true_bp = pgo_info.true_bp;
            const samples = pgo_info.samples;

            var node = &self.nodes.items[idx];
            const total_inst: u32 = @intCast(@max(bb.instructions.items.len, 1));
            const pressure: u16 = @intCast(@min(vreg_depth.count() + vreg_last_use.count(), 255));
            const avg_reuse: u16 = if (reuse_pairs > 0) @intCast(@min(reuse_dist_sum / reuse_pairs, 127)) else 0;

            node.is_cold = has_trap;
            node.estimated_native_bytes = est_bytes;
            node.critical_path_cycles = crit_len;
            node.vreg_pressure = pressure;
            node.pgo_true_bp = true_bp;
            node.pgo_samples = samples;

            node.features = .{
                clampQ87(alu_cnt, 16),
                clampQ87(fp_cnt, 16),
                clampQ87(simd_cnt, 8),
                clampQ87(load_cnt, 8),
                clampQ87(store_cnt, 8),
                clampQ87(call_cnt, 4),
                clampQ87(node.loop_depth, 4),
                clampQ87(crit_len, 32),
                clampQ87(pressure, 32),
                clampQ87(in_deg[idx] +| out_deg[idx], 8),
                if (node.is_loop_header) 127 else 0,
                if (node.is_cold) 127 else 0,
                @intCast(@min((@as(u32, true_bp) * 127) / 10000, 127)),
                clampQ87(@intCast((imm_cnt * 127) / total_inst), 127),
                clampQ87(avg_reuse, 32),
                clampQ87(@intCast(@min(est_bytes, 1024)), 256),
            };
        }
    }

    fn computeGlobalEmbedding64(self: *const DataflowCfgGraph) [EMBEDDING_DIM]i8 {
        var out: [EMBEDDING_DIM]i8 = @splat(0);
        const n = self.nodes.items.len;
        if (n == 0) return out;

        var mean_acc: [NODE_DIM]i32 = @splat(0);
        var hot_acc: [NODE_DIM]i32 = @splat(0);
        var crit_acc: [NODE_DIM]i32 = @splat(0);
        var hot_weight_sum: i32 = 0;
        var crit_weight_sum: i32 = 0;

        for (self.nodes.items) |node| {
            const loop_w: i32 = @as(i32, node.loop_depth) * 4 + 1;
            const crit_w: i32 = @as(i32, node.critical_path_cycles) + 1;
            hot_weight_sum += loop_w;
            crit_weight_sum += crit_w;

            for (0..NODE_DIM) |d| {
                const v: i32 = node.features[d];
                mean_acc[d] += v;
                hot_acc[d] += v * loop_w;
                crit_acc[d] += v * crit_w;
            }
        }

        const n_i32: i32 = @intCast(n);
        for (0..NODE_DIM) |d| {
            out[d] = clampI8(@divTrunc(mean_acc[d], n_i32));
            out[NODE_DIM + d] = clampI8(@divTrunc(hot_acc[d], @max(hot_weight_sum, 1)));
            out[2 * NODE_DIM + d] = clampI8(@divTrunc(crit_acc[d], @max(crit_weight_sum, 1)));
        }

        var edge_hist: [NODE_DIM]i32 = @splat(0);
        for (self.edges.items) |e| {
            edge_hist[@backingInt(e.kind)] += 16;
            edge_hist[4] += @min(@as(i32, e.dataflow_weight), 32);
            if (e.has_pgo) edge_hist[5] += 16;
        }
        edge_hist[6] = @min(@as(i32, @intCast(n)) * 4, 127);
        edge_hist[7] = @min(@as(i32, @intCast(self.edges.items.len)) * 4, 127);
        for (0..NODE_DIM) |d| {
            out[3 * NODE_DIM + d] = clampI8(edge_hist[d]);
        }
        return out;
    }
};

pub fn hasExtraVreg(op: IrOpcode) bool {
    return switch (op) {
        .atomic_wait32, .select, .memory_copy, .memory_fill, .f32_fma, .f64_fma, .array_set, .gc_array_set => true,
        else => false,
    };
}

const OpCategory = enum { scalar_alu, float_fma, simd, load, store, call, trap, ctrl };

fn classifyOpcode(op: IrOpcode) OpCategory {
    return switch (op) {
        .f32_add, .f32_sub, .f32_mul, .f32_div, .f32_min, .f32_max, .f32_copysign, .f32_abs, .f32_neg, .f32_sqrt, .f64_add, .f64_sub, .f64_mul, .f64_div, .f64_min, .f64_max, .f64_copysign, .f64_abs, .f64_neg, .f64_sqrt, .f32_fma, .f64_fma => .float_fma,
        .simd_v128_load, .simd_v128_const, .simd_i8x16_add, .simd_v128_and, .simd_v128_or, .simd_v128_xor, .simd_v128_not, .simd_f32x4_fma, .avx512_vpopcntdq, .avx512_vpternlogd, .avx512_vpmaddwd => .simd,
        .i32_load, .i64_load, .f32_load, .f64_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u, .atomic_load, .atomic_load8_u, .atomic_load16_u, .atomic_load32_u => .load,
        .i32_store, .i64_store, .f32_store, .f64_store, .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32, .atomic_store, .atomic_store8, .atomic_store16, .atomic_store32, .memory_copy, .memory_fill => .store,
        .call, .call_indirect, .call_ref, .return_call, .return_call_indirect, .return_call_ref => .call,
        .unreachable_trap, .throw_exception, .rethrow_exception => .trap,
        .jump, .branch_if, .br_table, .ret, .nop, .drop => .ctrl,
        else => .scalar_alu,
    };
}

pub fn opcodeLatency(op: IrOpcode) u16 {
    return switch (op) {
        .i32_div_s, .i32_div_u, .i32_rem_s, .i32_rem_u, .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u => 18,
        .f32_div, .f64_div, .f32_sqrt, .f64_sqrt => 14,
        .i32_mul, .i64_mul, .f32_mul, .f64_mul, .f32_fma, .f64_fma => 4,
        .i32_load, .i64_load, .f32_load, .f64_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u => 4,
        .call, .call_indirect, .call_ref => 12,
        .nop, .drop => 0,
        else => 1,
    };
}

pub fn opcodeNativeBytes(op: IrOpcode) u32 {
    return switch (op) {
        .nop, .drop => 0,
        .const_i64, .const_f64 => 10,
        .call, .call_indirect, .call_ref => 16,
        .i32_load, .i64_load, .i32_store, .i64_store => 7,
        else => 4,
    };
}

fn clampQ87(val: u32, scale_max: u32) i16 {
    if (scale_max == 0) return 0;
    const scaled = (@as(u64, val) * 127) / scale_max;
    return @intCast(@min(scaled, 127));
}

fn clampI8(val: i32) i8 {
    return @intCast(std.math.clamp(val, -127, 127));
}

const BlockPgoSummary = struct {
    true_bp: u16 = 5000,
    samples: u32 = 0,
    has_pgo: bool = false,
};

fn queryBlockPgo(pgo_opt: ?*const PgoProfiler, func_idx: u32, bb: ir.BasicBlock) BlockPgoSummary {
    const pgo = pgo_opt orelse return .{};
    var weights: ?pgo_mod.PgoWeights = null;
    if (pgo.hasBranchData(func_idx, bb.id)) {
        weights = pgo.getPgoBranchWeights(func_idx, bb.id);
    } else if (bb.instructions.items.len > 0) {
        var idx = bb.instructions.items.len;
        while (idx > 0) {
            idx -= 1;
            const ins = bb.instructions.items[idx];
            if (ins.op == .branch_if) {
                if (pgo.hasBranchDataAtPc(func_idx, ins.wasm_pc)) {
                    weights = pgo.getPgoBranchWeightsAtPc(func_idx, ins.wasm_pc);
                }
                break;
            }
        }
    }
    const w = weights orelse return .{};
    const total = @as(u64, w.true_weight) + @as(u64, w.false_weight);
    if (total == 0) return .{};
    return .{
        .true_bp = @intCast((@as(u64, w.true_weight) * 10000) / total),
        .samples = @intCast(@min(total, std.math.maxInt(u32))),
        .has_pgo = true,
    };
}
