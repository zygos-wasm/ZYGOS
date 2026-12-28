const std = @import("std");
const module_pkg = @import("../module.zig");
const telemetry = @import("../debug/telemetry.zig");
const ir = @import("ir.zig");
const cfg_builder = @import("cfg/builder.zig");
const pgo_mod = @import("pgo_profiler.zig");
const inliner_mod = @import("inliner.zig");
const unroll_mod = @import("loop_unroll.zig");
const loop_opt_mod = @import("tier2_5_loop_opt.zig");

pub const neuro_graph = @import("neuro_graph.zig");
pub const neuro_policy = @import("neuro_policy.zig");
pub const neuro_egraph = @import("neuro_egraph.zig");
pub const neuro_layout = @import("neuro_layout.zig");

pub const NODE_DIM = neuro_graph.NODE_DIM;
pub const EMBEDDING_DIM = neuro_graph.EMBEDDING_DIM;
pub const DataflowCfgGraph = neuro_graph.DataflowCfgGraph;
pub const QuantizedGnnPolicy = neuro_policy.QuantizedGnnPolicy;
pub const SymbolicEGraph = neuro_egraph.SymbolicEGraph;
pub const ExtTspLayoutEngine = neuro_layout.ExtTspLayoutEngine;
pub const LayoutMetrics = neuro_layout.LayoutMetrics;

const ControlFlowGraph = ir.ControlFlowGraph;
const Module = module_pkg.Module;
const PgoProfiler = pgo_mod.PgoProfiler;
const JitInliner = inliner_mod.JitInliner;
const LoopUnrollEngine = unroll_mod.LoopUnrollEngine;
const Tier25LoopOptimizer = loop_opt_mod.Tier25LoopOptimizer;

pub const NeuroJitMetrics = struct {
    inference_latency_ns: u64 = 0,
    global_embedding: [EMBEDDING_DIM]i8 = @splat(0),
    ext_tsp_score_before: u64 = 0,
    ext_tsp_score_after: u64 = 0,
    hot_cache_lines_before: u32 = 0,
    hot_cache_lines_after: u32 = 0,
    hot_taken_branches_before: u32 = 0,
    hot_taken_branches_after: u32 = 0,
    cold_blocks_isolated: u32 = 0,
    egraph_rewrites_applied: usize = 0,
    egraph_cycles_saved: u32 = 0,
    egraph_z3_verified_blocks: usize = 0,
    egraph_rollbacks: usize = 0,
    egraph_verification: neuro_egraph.VerificationState = .not_requested,
    inlined_call_sites: usize = 0,
    unrolled_loops: usize = 0,
    licm_hoisted_loops: usize = 0,
    estimated_cycle_cost_before: u64 = 0,
    estimated_cycle_cost_after: u64 = 0,

    pub fn stallReductionPct(self: NeuroJitMetrics) u32 {
        if (self.estimated_cycle_cost_before == 0 or self.estimated_cycle_cost_after >= self.estimated_cycle_cost_before) {
            return 0;
        }
        const diff = self.estimated_cycle_cost_before - self.estimated_cycle_cost_after;
        return @intCast((diff * 100) / self.estimated_cycle_cost_before);
    }
};

/// Neuro-Symbolic JIT Optimization Orchestrator.
/// Combines quantized INT8 SIMD GNN heuristics with verified E-Graph rewrites and Ext-TSP code layout.
pub const NeuroSymbolicJit = struct {
    allocator: std.mem.Allocator,
    policy: QuantizedGnnPolicy,
    egraph: SymbolicEGraph,
    layout: ExtTspLayoutEngine,
    verify_egraph_z3: bool = false,

    pub fn init(allocator: std.mem.Allocator) NeuroSymbolicJit {
        return .{
            .allocator = allocator,
            .policy = QuantizedGnnPolicy.init(allocator),
            .egraph = SymbolicEGraph.init(allocator),
            .layout = ExtTspLayoutEngine.init(allocator),
        };
    }

    pub fn deinit(self: *NeuroSymbolicJit) void {
        self.egraph.deinit();
    }

    pub fn optimizeCfg(
        self: *NeuroSymbolicJit,
        cfg: *ControlFlowGraph,
        func_idx: u32,
        module_opt: ?*const Module,
        imported_funcs: u32,
        pgo_opt: ?*const PgoProfiler,
        spill_weights_out: ?[]u16,
    ) !NeuroJitMetrics {
        var metrics = NeuroJitMetrics{};
        const n = cfg.blocks.items.len;
        if (n == 0) return metrics;

        const t0 = telemetry.getNsTimestamp();

        var graph = try DataflowCfgGraph.build(self.allocator, cfg, func_idx, pgo_opt);
        defer graph.deinit();
        metrics.global_embedding = graph.embedding;

        const embeddings = try self.allocator.alloc([NODE_DIM]i16, n);
        defer self.allocator.free(embeddings);
        try self.policy.computeNodeEmbeddings(&graph, embeddings);

        const edge_probs = try self.allocator.alloc(u16, graph.edges.items.len);
        defer self.allocator.free(edge_probs);
        self.policy.predictEdgeProbabilities(&graph, embeddings, edge_probs);

        metrics.inference_latency_ns = telemetry.getNsTimestamp() -| t0;
        const base_lmetrics = try self.layout.measureBaselineMetrics(cfg, &graph, edge_probs);
        metrics.estimated_cycle_cost_before = estimateTotalCycleCost(
            cfg,
            &graph,
            base_lmetrics.hot_taken_branches_before,
            base_lmetrics.hot_cache_lines_before,
        );

        // 1. MLGO-guided Direct Call Inlining (only when module provides valid pure/leaf callees).
        if (module_opt) |mod| {
            metrics.inlined_call_sites = try self.runGuidedInlining(cfg, &graph, embeddings, mod, imported_funcs);
        }

        // 2. Adaptive Loop Optimization (LICM + Unrolling + E-Graph Strength Reduction).
        var max_sat_budget: u16 = 256;
        var chosen_unroll: u8 = 1;
        var loop_opt = Tier25LoopOptimizer.init(self.allocator);
        const orig_block_count = @min(cfg.blocks.items.len, embeddings.len);
        var bi: usize = 0;
        while (bi < orig_block_count) : (bi += 1) {
            const plan = self.policy.selectLoopOptimizationPlan(&graph, embeddings, bi, cfg);
            max_sat_budget = @max(max_sat_budget, plan.sat_budget);
            if (plan.unroll_factor > chosen_unroll) chosen_unroll = plan.unroll_factor;
            if (plan.enable_licm and cfg.blocks.items[bi].is_loop_header) {
                const header_id = cfg.blocks.items[bi].id;
                if (loop_opt.hoistLoopInvariants(cfg, header_id) catch false) {
                    metrics.licm_hoisted_loops += 1;
                }
            }
        }

        if (chosen_unroll >= 2) {
            const uf: unroll_mod.LoopUnrollEngine.UnrollFactor = switch (chosen_unroll) {
                8 => .factor_8,
                4 => .factor_4,
                else => .factor_2,
            };
            metrics.unrolled_loops = LoopUnrollEngine.performLoopUnrolling(self.allocator, cfg, uf) catch 0;
        }

        const eg_stats = try self.egraph.optimizeCfgVerified(cfg, max_sat_budget, self.verify_egraph_z3);
        metrics.egraph_rewrites_applied = eg_stats.rewrites_applied;
        metrics.egraph_cycles_saved = eg_stats.cycles_saved;
        metrics.egraph_z3_verified_blocks = eg_stats.z3_verified_blocks;
        metrics.egraph_rollbacks = eg_stats.rollbacks;
        metrics.egraph_verification = eg_stats.verification;

        var dce_opt = @import("optimizer_p24.zig").SsaOptimizerP24.init(self.allocator);
        _ = dce_opt.runDeadCodeElimination(cfg) catch {};

        // 3. Rebuild graph if structural passes changed blocks/instructions, then apply Ext-TSP layout.
        var post_graph = try DataflowCfgGraph.build(self.allocator, cfg, func_idx, pgo_opt);
        defer post_graph.deinit();

        const post_n = cfg.blocks.items.len;
        const post_emb = try self.allocator.alloc([NODE_DIM]i16, post_n);
        defer self.allocator.free(post_emb);
        try self.policy.computeNodeEmbeddings(&post_graph, post_emb);

        const post_probs = try self.allocator.alloc(u16, post_graph.edges.items.len);
        defer self.allocator.free(post_probs);
        self.policy.predictEdgeProbabilities(&post_graph, post_emb, post_probs);

        if (spill_weights_out) |sw| {
            self.policy.computeVregSpillPriorities(cfg, &post_graph, post_emb, sw);
        }

        const lmetrics = try self.layout.applyExtTspLayout(cfg, &post_graph, post_probs);
        metrics.ext_tsp_score_before = lmetrics.ext_tsp_score_before;
        metrics.ext_tsp_score_after = lmetrics.ext_tsp_score_after;
        metrics.hot_cache_lines_before = lmetrics.hot_cache_lines_before;
        metrics.hot_cache_lines_after = lmetrics.hot_cache_lines_after;
        metrics.hot_taken_branches_before = lmetrics.hot_taken_branches_before;
        metrics.hot_taken_branches_after = lmetrics.hot_taken_branches_after;
        metrics.cold_blocks_isolated = lmetrics.cold_blocks_isolated;

        metrics.estimated_cycle_cost_after = estimateTotalCycleCost(
            cfg,
            &post_graph,
            lmetrics.hot_taken_branches_after,
            lmetrics.hot_cache_lines_after,
        );
        return metrics;
    }

    fn runGuidedInlining(
        self: *NeuroSymbolicJit,
        cfg: *ControlFlowGraph,
        graph: *const DataflowCfgGraph,
        embeddings: []const [NODE_DIM]i16,
        mod: *const Module,
        imported_funcs: u32,
    ) !usize {
        const CandidateBuild = struct {
            cand: JitInliner.InlineCandidate,
            callee_cfg: ControlFlowGraph,
        };

        var built = std.ArrayListUnmanaged(CandidateBuild).empty;
        defer {
            for (built.items) |*item| item.callee_cfg.deinit();
            built.deinit(self.allocator);
        }

        for (cfg.blocks.items, 0..) |bb, bi| {
            for (bb.instructions.items) |instr| {
                if (instr.op != .call) continue;
                const target_func: u32 = switch (instr.src1) {
                    .imm_i32 => |v| @bitCast(v),
                    else => @intCast(instr.extra),
                };
                if (target_func < imported_funcs) continue;
                const local_idx = target_func - imported_funcs;
                if (local_idx >= mod.codes.len or local_idx >= mod.functions.len) continue;
                if (target_func == graph.func_idx) continue;

                var already = false;
                for (built.items) |b| {
                    if (b.cand.func_idx == target_func) {
                        already = true;
                        break;
                    }
                }
                if (already) continue;

                const type_idx = mod.functions[local_idx];
                if (type_idx >= mod.types.len) continue;
                const ft = switch (mod.types[type_idx].def) {
                    .func => |f| f,
                    else => continue,
                };
                if (ft.params.len > 2 or ft.results.len > 1) continue;

                const body = mod.codes[local_idx];
                if (body.locals.len > 0) continue;

                var callee_cfg = cfg_builder.buildCfg(self.allocator, ft, body, cfg.is_mem64, mod, false) catch continue;
                var keep_cfg = false;
                defer if (!keep_cfg) callee_cfg.deinit();

                if (callee_cfg.blocks.items.len != 1 or !callee_cfg.isLeafFunction()) continue;
                const callee_instrs = callee_cfg.blocks.items[0].instructions.items;
                var local_safe = true;
                for (callee_instrs) |ci| {
                    if (ci.op == .store_local) {
                        local_safe = false;
                        break;
                    }
                    if (ci.op == .load_local) {
                        if (ci.src1 != .local or ci.src1.local >= ft.params.len) {
                            local_safe = false;
                            break;
                        }
                    }
                }
                if (!local_safe) continue;

                const verdict = self.policy.evaluateInlineCandidate(
                    graph,
                    embeddings,
                    bi,
                    body.code.len,
                    callee_instrs.len,
                    false,
                    0,
                );
                if (!verdict.should_inline) continue;

                try built.append(self.allocator, .{
                    .cand = .{
                        .func_idx = target_func,
                        .code_size = body.code.len,
                        .ir_count = callee_instrs.len,
                        .param_count = @intCast(ft.params.len),
                        .has_return = ft.results.len > 0,
                        .policy_approved = true,
                        .callee_instructions = callee_instrs,
                    },
                    .callee_cfg = callee_cfg,
                });
                keep_cfg = true;
            }
        }

        if (built.items.len == 0) return 0;

        var cands = try self.allocator.alloc(JitInliner.InlineCandidate, built.items.len);
        defer self.allocator.free(cands);
        for (built.items, 0..) |b, i| cands[i] = b.cand;

        return JitInliner.inlineDirectCalls(self.allocator, cfg, cands) catch 0;
    }
};

fn estimateTotalCycleCost(
    cfg: *const ControlFlowGraph,
    graph: *const DataflowCfgGraph,
    hot_taken_branches: u32,
    hot_cache_lines: u32,
) u64 {
    var total: u64 = 0;
    for (cfg.blocks.items, 0..) |bb, bi| {
        const mult: u64 = if (bi < graph.nodes.items.len) @as(u64, graph.nodes.items[bi].loop_depth) * 8 + 1 else 1;
        var blk_cost: u64 = 0;
        for (bb.instructions.items) |instr| {
            blk_cost += neuro_graph.opcodeLatency(instr.op);
        }
        total += blk_cost * mult;
    }
    total += @as(u64, hot_taken_branches) * 12;
    total += @as(u64, hot_cache_lines) * 2;
    return total;
}
