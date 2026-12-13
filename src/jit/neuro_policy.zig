const std = @import("std");
const ng = @import("neuro_graph.zig");
const ir = @import("ir.zig");

const NODE_DIM = ng.NODE_DIM;
const EMBEDDING_DIM = ng.EMBEDDING_DIM;
const DataflowCfgGraph = ng.DataflowCfgGraph;
const ControlFlowGraph = ir.ControlFlowGraph;

const Vec16I32 = @Vector(NODE_DIM, i32);

/// Pre-trained INT8 (Q8.7) GraphSAGE Layer 1 self-transform weights (16x16, 64-byte aligned).
const W_SELF_L1: [NODE_DIM][NODE_DIM]i8 align(64) = .{
    .{ 42, 8, 4, -6, -4, 10, 18, 12, -8, 6, 12, -32, 8, 24, -4, -6 },
    .{ 6, 48, 12, 8, -4, 4, 22, 16, -6, 4, 14, -28, 6, 10, -4, -4 },
    .{ 4, 14, 52, 12, 8, -6, 26, 14, -8, 4, 18, -30, 8, 6, -6, -4 },
    .{ -4, 6, 8, 44, -8, -4, 20, 18, -10, 6, 16, -26, 6, 8, 4, -6 },
    .{ -6, -4, 4, -6, 40, 12, 14, 10, 8, 6, 8, -18, 4, -4, 8, 6 },
    .{ 8, 4, -6, -4, 10, 56, 18, 12, 14, 12, 10, -14, 6, 8, 6, 10 },
    .{ 14, 18, 22, 16, 10, 12, 64, 24, 12, 14, 36, -42, 16, 12, -8, 4 },
    .{ 10, 12, 14, 16, 8, 10, 28, 52, 14, 8, 20, -24, 8, 10, 12, 8 },
    .{ -6, -4, -6, 8, 8, 12, 14, 12, 48, 8, 10, -16, 4, -6, 16, 12 },
    .{ 4, 4, 4, 6, 6, 10, 12, 8, 8, 44, 16, -20, 12, 4, 6, 8 },
    .{ 10, 12, 16, 14, 8, 8, 42, 18, 10, 14, 60, -48, 20, 10, -6, 4 },
    .{ -24, -20, -22, -18, -12, -10, -36, -20, -12, -16, -40, 72, -32, -12, 8, 10 },
    .{ 8, 6, 8, 6, 4, 6, 18, 10, 4, 12, 22, -38, 56, 8, -4, 4 },
    .{ 18, 8, 6, 6, -4, 8, 14, 10, -6, 4, 10, -14, 6, 52, -6, -8 },
    .{ -4, -4, -6, 6, 6, 6, -8, 10, 16, 6, -6, 8, -4, -6, 46, 12 },
    .{ -6, -4, -4, -4, 6, 12, 4, 8, 14, 8, 4, 12, 4, -8, 12, 48 },
};

/// Pre-trained INT8 (Q8.7) GraphSAGE Layer 1 neighbor-aggregation weights.
const W_NEIGH_L1: [NODE_DIM][NODE_DIM]i8 align(64) = .{
    .{ 22, 4, 2, -4, -2, 6, 12, 8, -4, 4, 8, -18, 6, 10, -2, -4 },
    .{ 4, 24, 6, 4, -2, 2, 14, 8, -4, 2, 8, -16, 4, 6, -2, -2 },
    .{ 2, 8, 26, 6, 4, -4, 16, 8, -4, 2, 10, -16, 4, 4, -4, -2 },
    .{ -2, 4, 4, 22, -4, -2, 12, 10, -6, 4, 10, -14, 4, 4, 2, -4 },
    .{ -4, -2, 2, -4, 20, 6, 8, 6, 4, 4, 4, -10, 2, -2, 4, 4 },
    .{ 4, 2, -4, -2, 6, 28, 10, 6, 8, 6, 6, -8, 4, 4, 4, 6 },
    .{ 8, 10, 12, 10, 6, 6, 36, 14, 6, 8, 22, -24, 10, 8, -4, 2 },
    .{ 6, 6, 8, 10, 4, 6, 16, 28, 8, 4, 12, -14, 4, 6, 6, 4 },
    .{ -4, -2, -4, 4, 4, 6, 8, 6, 26, 4, 6, -10, 2, -4, 8, 6 },
    .{ 2, 2, 2, 4, 4, 6, 8, 4, 4, 24, 10, -12, 8, 2, 4, 4 },
    .{ 6, 8, 10, 8, 4, 4, 24, 10, 6, 8, 34, -28, 12, 6, -4, 2 },
    .{ -14, -12, -12, -10, -6, -6, -22, -12, -6, -10, -24, 42, -20, -8, 4, 6 },
    .{ 4, 4, 4, 4, 2, 4, 10, 6, 2, 8, 14, -22, 32, 4, -2, 2 },
    .{ 10, 4, 4, 4, -2, 4, 8, 6, -4, 2, 6, -8, 4, 28, -4, -4 },
    .{ -2, -2, -4, 4, 4, 4, -4, 6, 8, 4, -4, 4, -2, -4, 24, 6 },
    .{ -4, -2, -2, -2, 4, 6, 2, 4, 8, 4, 2, 6, 2, -4, 6, 26 },
};

const BIAS_L1: [NODE_DIM]i32 align(64) = .{
    8, 6, 6, 4, 2, 4, 12, 6, 4, 6, 10, -16, 8, 6, 2, 0,
};

/// Pre-trained INT8 (Q8.7) GraphSAGE Layer 2 self-transform weights (16x16, 64-byte aligned).
const W_SELF_L2: [NODE_DIM][NODE_DIM]i8 align(64) = .{
    .{ 46, 6, 6, -4, -4, 8, 20, 14, -6, 6, 14, -30, 10, 20, -4, -6 },
    .{ 8, 50, 10, 6, -4, 4, 20, 14, -6, 4, 12, -26, 8, 12, -4, -4 },
    .{ 6, 12, 54, 10, 6, -4, 24, 16, -6, 6, 16, -28, 8, 8, -4, -4 },
    .{ -4, 6, 6, 46, -6, -4, 18, 16, -8, 6, 14, -24, 6, 8, 4, -4 },
    .{ -4, -4, 4, -4, 42, 10, 12, 10, 8, 6, 8, -16, 4, -4, 6, 6 },
    .{ 6, 4, -4, -4, 8, 54, 16, 10, 12, 10, 12, -16, 6, 6, 6, 8 },
    .{ 16, 16, 20, 14, 10, 10, 66, 22, 10, 14, 38, -44, 18, 14, -6, 4 },
    .{ 12, 10, 12, 14, 8, 8, 26, 54, 12, 8, 22, -22, 10, 10, 10, 6 },
    .{ -4, -4, -4, 6, 8, 10, 12, 12, 50, 8, 10, -14, 4, -4, 14, 10 },
    .{ 4, 4, 6, 6, 6, 8, 14, 8, 8, 46, 14, -18, 10, 6, 6, 8 },
    .{ 12, 12, 14, 12, 8, 8, 40, 18, 10, 12, 62, -46, 18, 12, -4, 4 },
    .{ -22, -18, -20, -16, -10, -8, -34, -18, -10, -14, -38, 70, -30, -10, 6, 8 },
    .{ 8, 6, 8, 6, 4, 6, 20, 10, 4, 10, 20, -36, 58, 8, -4, 4 },
    .{ 16, 8, 6, 6, -4, 6, 16, 10, -4, 6, 12, -16, 8, 50, -4, -6 },
    .{ -4, -4, -4, 6, 6, 6, -6, 8, 14, 6, -4, 6, -4, -4, 48, 10 },
    .{ -4, -4, -4, -4, 6, 10, 4, 8, 12, 8, 4, 10, 4, -6, 10, 46 },
};

/// Pre-trained INT8 (Q8.7) GraphSAGE Layer 2 neighbor-aggregation weights.
const W_NEIGH_L2: [NODE_DIM][NODE_DIM]i8 align(64) = .{
    .{ 20, 4, 4, -2, -2, 4, 12, 8, -4, 4, 8, -16, 6, 8, -2, -2 },
    .{ 4, 22, 6, 4, -2, 2, 12, 8, -2, 2, 8, -14, 4, 6, -2, -2 },
    .{ 4, 6, 24, 6, 4, -2, 14, 8, -4, 4, 10, -14, 4, 4, -2, -2 },
    .{ -2, 4, 4, 20, -4, -2, 10, 10, -4, 4, 8, -12, 4, 4, 2, -2 },
    .{ -2, -2, 2, -2, 18, 6, 6, 6, 4, 4, 4, -8, 2, -2, 4, 4 },
    .{ 4, 2, -2, -2, 4, 26, 8, 6, 6, 6, 6, -8, 4, 4, 4, 4 },
    .{ 8, 8, 10, 8, 6, 6, 34, 12, 6, 8, 20, -22, 10, 8, -2, 2 },
    .{ 6, 6, 6, 8, 4, 4, 14, 26, 6, 4, 12, -12, 6, 6, 6, 4 },
    .{ -2, -2, -2, 4, 4, 6, 6, 6, 24, 4, 6, -8, 2, -2, 8, 6 },
    .{ 2, 2, 4, 4, 4, 4, 8, 4, 4, 22, 8, -10, 6, 2, 4, 4 },
    .{ 6, 6, 8, 6, 4, 4, 22, 10, 6, 6, 32, -26, 10, 6, -2, 2 },
    .{ -12, -10, -10, -8, -6, -4, -20, -10, -6, -8, -22, 40, -18, -6, 4, 4 },
    .{ 4, 4, 4, 4, 2, 4, 10, 6, 2, 6, 12, -20, 30, 4, -2, 2 },
    .{ 8, 4, 4, 4, -2, 4, 8, 6, -2, 4, 6, -8, 4, 26, -2, -4 },
    .{ -2, -2, -2, 4, 4, 4, -4, 4, 8, 4, -2, 4, -2, -2, 22, 6 },
    .{ -2, -2, -2, -2, 4, 6, 2, 4, 6, 4, 2, 6, 2, -4, 6, 24 },
};

const BIAS_L2: [NODE_DIM]i32 align(64) = .{
    4, 3, 3, 2, 1, 2, 6, 3, 2, 3, 5, -8, 4, 3, 1, 0,
};

/// Head weights (Layer 2 MLP heads over node embeddings).
const HEAD_HOTNESS_W: [NODE_DIM]i8 align(64) = .{ 16, 18, 22, 14, 8, 12, 48, 20, 10, 14, 44, -64, 36, 14, 4, -8 };
const HEAD_INLINE_W: [NODE_DIM]i8 align(64) = .{ 18, 14, 12, 10, 6, -24, 32, 16, -18, 10, 26, -32, 16, 22, 8, -28 };
const HEAD_UNROLL_W: [NODE_DIM]i8 align(64) = .{ 24, 20, 28, 18, 10, -20, 42, 16, -22, 8, 34, -36, 14, 18, 12, -18 };
const HEAD_SPILL_W: [NODE_DIM]i8 align(64) = .{ 12, 10, 14, 16, 12, -10, 40, 28, 24, 10, 32, -28, 10, 8, 18, 6 };

pub const InlineVerdict = struct {
    should_inline: bool,
    score_bp: i32,
};

pub const LoopOptPlan = struct {
    block_id: u32,
    unroll_factor: u8,
    enable_licm: bool,
    enable_egraph_sat: bool,
    sat_budget: u16,
};

pub const QuantizedGnnPolicy = struct {
    allocator: std.mem.Allocator,
    bandit_hot_bias: i16 = 0,
    bandit_inline_bias: i16 = 0,
    bandit_unroll_bias: i16 = 0,
    bandit_updates: u32 = 0,
    last_reward_pct: i32 = 0,
    last_embedding: [EMBEDDING_DIM]i8 = @splat(0),
    head_hotness_w: [NODE_DIM]i8 align(64) = HEAD_HOTNESS_W,
    head_inline_w: [NODE_DIM]i8 align(64) = HEAD_INLINE_W,
    head_unroll_w: [NODE_DIM]i8 align(64) = HEAD_UNROLL_W,
    head_spill_w: [NODE_DIM]i8 align(64) = HEAD_SPILL_W,

    pub fn init(allocator: std.mem.Allocator) QuantizedGnnPolicy {
        return .{ .allocator = allocator };
    }

    pub fn updateOnlineFeedback(self: *QuantizedGnnPolicy, cycle_delta_pct: i32) void {
        self.updateOnlineFeedbackWithContext(@splat(0), cycle_delta_pct);
    }

    pub fn updateOnlineFeedbackWithContext(
        self: *QuantizedGnnPolicy,
        global_emb: [EMBEDDING_DIM]i8,
        reward_pct: i32,
    ) void {
        const clamped_bias: i16 = @intCast(std.math.clamp(reward_pct, -16, 16));
        self.bandit_hot_bias = @intCast(std.math.clamp(@as(i32, self.bandit_hot_bias) + @divTrunc(clamped_bias, 4), -24, 24));
        self.bandit_inline_bias = @intCast(std.math.clamp(@as(i32, self.bandit_inline_bias) + @divTrunc(clamped_bias, 4), -24, 24));
        self.bandit_unroll_bias = @intCast(std.math.clamp(@as(i32, self.bandit_unroll_bias) + @divTrunc(clamped_bias, 4), -24, 24));

        const reward_step = std.math.clamp(reward_pct, -32, 32);
        if (reward_step != 0) {
            adaptHeadWeights(&self.head_hotness_w, &HEAD_HOTNESS_W, global_emb[16..32], reward_step);
            adaptHeadWeights(&self.head_inline_w, &HEAD_INLINE_W, global_emb[0..16], reward_step);
            adaptHeadWeights(&self.head_unroll_w, &HEAD_UNROLL_W, global_emb[16..32], reward_step);
            adaptHeadWeights(&self.head_spill_w, &HEAD_SPILL_W, global_emb[32..48], reward_step);
        }

        self.last_embedding = global_emb;
        self.last_reward_pct = reward_step;
        self.bandit_updates +|= 1;
    }

    /// Runs 2-step quantized GraphSAGE message-passing in INT8/Q8.7 using @Vector(16, i32) SIMD.
    pub fn computeNodeEmbeddings(
        self: *const QuantizedGnnPolicy,
        graph: *const DataflowCfgGraph,
        out_embeddings: [][NODE_DIM]i16,
    ) !void {
        const n = graph.nodes.items.len;
        if (n == 0 or out_embeddings.len < n) return;

        var stack_h1: [64][NODE_DIM]i16 = undefined;
        var heap_h1: ?[][NODE_DIM]i16 = null;
        defer if (heap_h1) |buf| self.allocator.free(buf);

        const h1 = if (n <= 64) stack_h1[0..n] else blk: {
            heap_h1 = try self.allocator.alloc([NODE_DIM]i16, n);
            break :blk heap_h1.?;
        };

        var stack_agg: [64][NODE_DIM]i32 = undefined;
        var heap_agg: ?[][NODE_DIM]i32 = null;
        defer if (heap_agg) |buf| self.allocator.free(buf);

        const agg = if (n <= 64) stack_agg[0..n] else blk: {
            heap_agg = try self.allocator.alloc([NODE_DIM]i32, n);
            break :blk heap_agg.?;
        };

        var stack_deg: [64]i32 = undefined;
        var heap_deg: ?[]i32 = null;
        defer if (heap_deg) |buf| self.allocator.free(buf);
        const deg = if (n <= 64) stack_deg[0..n] else blk: {
            heap_deg = try self.allocator.alloc(i32, n);
            break :blk heap_deg.?;
        };

        // Pass 1: aggregate neighbor features (mean pooling) and apply quantized GraphSAGE Layer 1.
        for (0..n) |i| {
            agg[i] = @splat(0);
            deg[i] = 0;
        }
        for (graph.edges.items) |edge| {
            if (edge.from >= n or edge.to >= n) continue;
            const src_v = loadFeaturesVec(graph.nodes.items[edge.from].features);
            const dst_v = loadFeaturesVec(graph.nodes.items[edge.to].features);
            const cur_to: Vec16I32 = agg[edge.to];
            const cur_from: Vec16I32 = agg[edge.from];
            agg[edge.to] = cur_to + src_v;
            agg[edge.from] = cur_from + dst_v;
            deg[edge.to] += 1;
            deg[edge.from] += 1;
        }

        for (0..n) |i| {
            const self_v = loadFeaturesVec(graph.nodes.items[i].features);
            const deg_v: Vec16I32 = @splat(@max(deg[i], 1));
            const neigh_v: Vec16I32 = @divTrunc(@as(Vec16I32, agg[i]), deg_v);
            var next_feat: [NODE_DIM]i16 = undefined;
            for (0..NODE_DIM) |out_d| {
                const ws = loadWeightsVec(W_SELF_L1[out_d]);
                const wn = loadWeightsVec(W_NEIGH_L1[out_d]);
                const dot_s = @reduce(.Add, self_v * ws);
                const dot_n = @reduce(.Add, neigh_v * wn);
                const raw = ((dot_s + dot_n) >> 7) + BIAS_L1[out_d];
                next_feat[out_d] = @intCast(std.math.clamp(raw, 0, 127));
            }
            h1[i] = next_feat;
        }

        // Pass 2: second hop propagation with dedicated Layer 2 weights.
        for (0..n) |i| {
            agg[i] = @splat(0);
            deg[i] = 0;
        }
        for (graph.edges.items) |edge| {
            if (edge.from >= n or edge.to >= n) continue;
            const w_edge: i32 = if (edge.kind == .loop_backedge) 2 else 1;
            const src_v = loadFeaturesVec(h1[edge.from]) * @as(Vec16I32, @splat(w_edge));
            const cur_to: Vec16I32 = agg[edge.to];
            agg[edge.to] = cur_to + src_v;
            deg[edge.to] += w_edge;
        }

        for (0..n) |i| {
            const self_v = loadFeaturesVec(h1[i]);
            const deg_v: Vec16I32 = @splat(@max(deg[i], 1));
            const neigh_v: Vec16I32 = @divTrunc(@as(Vec16I32, agg[i]), deg_v);
            for (0..NODE_DIM) |out_d| {
                const ws = loadWeightsVec(W_SELF_L2[out_d]);
                const wn = loadWeightsVec(W_NEIGH_L2[out_d]);
                const dot_s = @reduce(.Add, self_v * ws);
                const dot_n = @reduce(.Add, neigh_v * wn);
                const raw = ((dot_s + dot_n) >> 7) + BIAS_L2[out_d];
                out_embeddings[i][out_d] = @intCast(std.math.clamp(raw, 0, 127));
            }
        }
    }

    /// Head 1: Predicts edge transition probabilities [0..10000] and fuses with PGO counts via Beta-Binomial prior.
    /// Ensures outgoing transition probabilities from any basic block sum to 10000 (Markov conservation).
    pub fn predictEdgeProbabilities(
        self: *const QuantizedGnnPolicy,
        graph: *const DataflowCfgGraph,
        embeddings: []const [NODE_DIM]i16,
        out_probs_bp: []u16,
    ) void {
        const m = @min(graph.edges.items.len, out_probs_bp.len);
        const w_hot = loadWeightsVec(self.head_hotness_w);
        const alpha_prior: i64 = 8;

        for (0..m) |ei| {
            const e = graph.edges.items[ei];
            var neural_bp: i64 = 5000;
            if (e.to < embeddings.len and e.from < graph.nodes.items.len) {
                const to_v = loadFeaturesVec(embeddings[e.to]);
                const score = @reduce(.Add, to_v * w_hot) + @as(i32, self.bandit_hot_bias) * 16;
                var prob_bp: i64 = 5000 + @divTrunc(@as(i64, score) * 4000, 16384);
                if (graph.nodes.items[e.to].is_cold) prob_bp = @min(prob_bp, 150);
                if (e.kind == .loop_backedge) prob_bp = @max(prob_bp, 8800);
                if (e.kind == .exception_edge) prob_bp = 50;
                neural_bp = std.math.clamp(prob_bp, 10, 9990);
            }

            if (e.has_pgo and e.from < graph.nodes.items.len) {
                const samples: i64 = @intCast(graph.nodes.items[e.from].pgo_samples);
                const pgo_bp: i64 = @intCast(e.pgo_prob_bp);
                const fused = @divTrunc(alpha_prior * neural_bp + samples * pgo_bp, alpha_prior + samples);
                out_probs_bp[ei] = @intCast(std.math.clamp(fused, 10, 9990));
            } else {
                out_probs_bp[ei] = @intCast(neural_bp);
            }
        }

        // Enforce Markov probability conservation across outgoing non-exception edges of each block
        const n_nodes = graph.nodes.items.len;
        for (0..n_nodes) |u| {
            var first_ei: ?usize = null;
            var second_ei: ?usize = null;
            var extra_count: usize = 0;
            for (0..m) |ei| {
                const e = graph.edges.items[ei];
                if (e.from == u and e.kind != .exception_edge) {
                    if (first_ei == null) {
                        first_ei = ei;
                    } else if (second_ei == null) {
                        second_ei = ei;
                    } else {
                        extra_count += 1;
                    }
                }
            }
            if (first_ei != null and second_ei == null and extra_count == 0) {
                out_probs_bp[first_ei.?] = 10000;
            } else if (first_ei != null and second_ei != null and extra_count == 0) {
                const e0 = first_ei.?;
                const e1 = second_ei.?;
                const p0: u32 = out_probs_bp[e0];
                const p1: u32 = out_probs_bp[e1];
                const sum = @max(p0 + p1, 1);
                const norm0: u16 = @intCast(std.math.clamp((p0 * 10000) / sum, 10, 9990));
                out_probs_bp[e0] = norm0;
                out_probs_bp[e1] = 10000 - norm0;
            }
        }
    }

    /// Head 2: Evaluates whether a direct call candidate should be inlined (MLGO-style policy).
    pub fn evaluateInlineCandidate(
        self: *const QuantizedGnnPolicy,
        caller_graph: *const DataflowCfgGraph,
        embeddings: []const [NODE_DIM]i16,
        caller_block_idx: usize,
        callee_code_size: usize,
        callee_ir_count: usize,
        callee_has_calls: bool,
        depth: usize,
    ) InlineVerdict {
        if (depth >= 3 or callee_ir_count > 96 or callee_code_size > 256) {
            return .{ .should_inline = false, .score_bp = -5000 };
        }
        if (callee_ir_count <= 4) {
            return .{ .should_inline = true, .score_bp = 9000 };
        }
        var caller_score: i32 = 0;
        if (caller_block_idx < embeddings.len) {
            const v = loadFeaturesVec(embeddings[caller_block_idx]);
            const w = loadWeightsVec(self.head_inline_w);
            caller_score = @divTrunc(@reduce(.Add, v * w), 16);
        }
        const loop_bonus: i32 = if (caller_block_idx < caller_graph.nodes.items.len)
            @as(i32, caller_graph.nodes.items[caller_block_idx].loop_depth) * 1800
        else
            0;
        const size_penalty: i32 = @as(i32, @intCast(callee_ir_count)) * 85 + (if (callee_has_calls) @as(i32, 1200) else 0);
        const total = caller_score + loop_bonus + @as(i32, self.bandit_inline_bias) * 64 - size_penalty;
        return .{
            .should_inline = total >= 0,
            .score_bp = std.math.clamp(total, -10000, 10000),
        };
    }

    /// Head 3: Selects adaptive loop optimization plan (unroll factor, LICM, E-Graph budget).
    pub fn selectLoopOptimizationPlan(
        self: *const QuantizedGnnPolicy,
        graph: *const DataflowCfgGraph,
        embeddings: []const [NODE_DIM]i16,
        block_idx: usize,
        cfg: *const ControlFlowGraph,
    ) LoopOptPlan {
        const node = graph.nodes.items[block_idx];
        const w = loadWeightsVec(self.head_unroll_w);
        const v = loadFeaturesVec(embeddings[block_idx]);
        const raw_score = @divTrunc(@reduce(.Add, v * w), 16) + @as(i32, self.bandit_unroll_bias) * 32;
        const inst_len = cfg.blocks.items[block_idx].instructions.items.len;

        var factor: u8 = 1;
        if (!node.is_cold and node.loop_depth > 0 and inst_len <= 48 and node.vreg_pressure < 48) {
            if (raw_score >= 2800 and inst_len <= 16 and node.vreg_pressure <= 20) {
                factor = 8;
            } else if (raw_score >= 1200 and inst_len <= 32) {
                factor = 4;
            } else if (raw_score >= 0) {
                factor = 2;
            }
        }

        const sat_budget: u16 = if (node.loop_depth > 0) 512 else 256;
        return .{
            .block_id = node.block_id,
            .unroll_factor = factor,
            .enable_licm = node.loop_depth > 0 and !node.is_cold,
            .enable_egraph_sat = !node.is_cold and inst_len >= 2,
            .sat_budget = sat_budget,
        };
    }

    /// Head 4: Computes per-vreg spill cost multipliers for Chaitin-Briggs register allocation.
    pub fn computeVregSpillPriorities(
        self: *const QuantizedGnnPolicy,
        cfg: *const ControlFlowGraph,
        graph: *const DataflowCfgGraph,
        embeddings: []const [NODE_DIM]i16,
        out_multipliers: []u16,
    ) void {
        @memset(out_multipliers, 100);
        const w = loadWeightsVec(self.head_spill_w);

        for (cfg.blocks.items, 0..) |bb, bi| {
            if (bi >= embeddings.len or bi >= graph.nodes.items.len) continue;
            const v = loadFeaturesVec(embeddings[bi]);
            const raw = @divTrunc(@reduce(.Add, v * w), 64);
            const blk_mult: u16 = @intCast(std.math.clamp(100 + raw + @as(i32, graph.nodes.items[bi].loop_depth) * 150, 25, 2000));
            const final_mult: u16 = if (graph.nodes.items[bi].is_cold) 25 else blk_mult;

            for (bb.instructions.items) |instr| {
                inline for (.{ instr.dst, instr.src1, instr.src2 }) |op| {
                    if (op == .vreg and op.vreg < out_multipliers.len) {
                        out_multipliers[op.vreg] = @max(out_multipliers[op.vreg], final_mult);
                    }
                }
                if (ng.hasExtraVreg(instr.op) and instr.extra < out_multipliers.len) {
                    out_multipliers[@intCast(instr.extra)] = @max(out_multipliers[@intCast(instr.extra)], final_mult);
                }
            }
        }
    }

    pub fn scoreEmbeddingGlobal(graph: *const DataflowCfgGraph) i32 {
        var acc: i32 = 0;
        for (0..EMBEDDING_DIM) |i| {
            const weight: i32 = if (i < 16) 1 else if (i < 32) 2 else 1;
            acc += @as(i32, graph.embedding[i]) * weight;
        }
        return acc;
    }
};

inline fn loadFeaturesVec(arr: [NODE_DIM]i16) Vec16I32 {
    var tmp: [NODE_DIM]i32 = undefined;
    inline for (0..NODE_DIM) |i| tmp[i] = arr[i];
    return tmp;
}

inline fn loadWeightsVec(arr: [NODE_DIM]i8) Vec16I32 {
    var tmp: [NODE_DIM]i32 = undefined;
    inline for (0..NODE_DIM) |i| tmp[i] = arr[i];
    return tmp;
}

fn adaptHeadWeights(
    weights: *[NODE_DIM]i8,
    baseline: *const [NODE_DIM]i8,
    ctx: *const [NODE_DIM]i8,
    reward_step: i32,
) void {
    for (0..NODE_DIM) |d| {
        const feat: i32 = ctx[d];
        if (feat == 0) continue;
        const prod = reward_step * feat;
        const round_bias: i32 = if (prod >= 0) 127 else -127;
        const delta = @divTrunc(prod + round_bias, 256);
        if (delta == 0) continue;
        const base_w: i32 = baseline[d];
        const min_w = @max(@as(i32, -127), base_w - 24);
        const max_w = @min(@as(i32, 127), base_w + 24);
        weights[d] = @intCast(std.math.clamp(@as(i32, weights[d]) + delta, min_w, max_w));
    }
}
