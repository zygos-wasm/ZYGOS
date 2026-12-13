const std = @import("std");
const ir = @import("ir.zig");
const ng = @import("neuro_graph.zig");

const ControlFlowGraph = ir.ControlFlowGraph;
const DataflowCfgGraph = ng.DataflowCfgGraph;

pub const LayoutMetrics = struct {
    ext_tsp_score_before: u64 = 0,
    ext_tsp_score_after: u64 = 0,
    hot_cache_lines_before: u32 = 0,
    hot_cache_lines_after: u32 = 0,
    hot_taken_branches_before: u32 = 0,
    hot_taken_branches_after: u32 = 0,
    cold_blocks_isolated: u32 = 0,
};

const Chain = struct {
    blocks: std.ArrayListUnmanaged(u32) = .empty,
    total_bytes: u32 = 0,
    is_cold: bool = false,
    is_entry: bool = false,
    alive: bool = true,
};

/// Extended-TSP (Ext-TSP) basic-block placement and Hot/Cold splitting engine.
pub const ExtTspLayoutEngine = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) ExtTspLayoutEngine {
        return .{ .allocator = allocator };
    }

    pub fn applyExtTspLayout(
        self: *ExtTspLayoutEngine,
        cfg: *ControlFlowGraph,
        graph: *const DataflowCfgGraph,
        edge_probs_bp: []const u16,
    ) !LayoutMetrics {
        const n = cfg.blocks.items.len;
        var metrics = LayoutMetrics{};
        if (n <= 1 or graph.nodes.items.len != n) {
            try cfg.block_layout_order.resize(n);
            for (0..n) |i| cfg.block_layout_order.items[i] = @intCast(i);
            return metrics;
        }

        const freqs = try self.allocator.alloc(u64, n);
        defer self.allocator.free(freqs);
        computeBlockFrequencies(cfg, graph, edge_probs_bp, freqs);

        const is_cold = try self.allocator.alloc(bool, n);
        defer self.allocator.free(is_cold);
        const cold_thresh = @max(freqs[0] / 50, 1);
        for (0..n) |i| {
            if (i == cfg.entry_block) {
                is_cold[i] = false;
            } else {
                is_cold[i] = graph.nodes.items[i].is_cold or (cfg.blocks.items[i].terminator != .ret and freqs[i] < cold_thresh);
                if (is_cold[i]) metrics.cold_blocks_isolated += 1;
            }
        }

        var id_order = try self.allocator.alloc(u32, n);
        defer self.allocator.free(id_order);
        for (0..n) |i| id_order[i] = @intCast(i);

        metrics.ext_tsp_score_before = try evaluateExtTspScore(self.allocator, cfg, graph, edge_probs_bp, freqs, id_order, &metrics.hot_taken_branches_before, &metrics.hot_cache_lines_before, is_cold);

        var chains = try self.allocator.alloc(Chain, n);
        defer {
            for (chains) |*c| c.blocks.deinit(self.allocator);
            self.allocator.free(chains);
        }
        for (0..n) |i| {
            chains[i] = .{
                .total_bytes = graph.nodes.items[i].estimated_native_bytes,
                .is_cold = is_cold[i],
                .is_entry = (i == cfg.entry_block),
                .alive = true,
            };
            try chains[i].blocks.append(self.allocator, @intCast(i));
        }

        // Greedy Ext-TSP chain merging on hot chains first, then cold chains.
        try mergeChainsPhase(self.allocator, chains, cfg, graph, edge_probs_bp, freqs, false);
        try mergeChainsPhase(self.allocator, chains, cfg, graph, edge_probs_bp, freqs, true);

        try cfg.block_layout_order.resize(n);
        var out_pos: usize = 0;

        // 1. Entry chain first so entry_block stays at physical offset 0.
        for (chains) |*c| {
            if (c.alive and c.is_entry) {
                for (c.blocks.items) |bid| {
                    cfg.block_layout_order.items[out_pos] = bid;
                    out_pos += 1;
                }
                c.alive = false;
                break;
            }
        }
        // 2. Remaining hot chains sorted by descending peak frequency.
        try appendChainsSorted(chains, freqs, false, cfg.block_layout_order.items, &out_pos);
        // 3. Cold chains appended at the tail (Hot/Cold splitting).
        try appendChainsSorted(chains, freqs, true, cfg.block_layout_order.items, &out_pos);

        alignBranchesToLayout(cfg);

        metrics.ext_tsp_score_after = try evaluateExtTspScore(self.allocator, cfg, graph, edge_probs_bp, freqs, cfg.block_layout_order.items, &metrics.hot_taken_branches_after, &metrics.hot_cache_lines_after, is_cold);
        return metrics;
    }

    /// Computes Ext-TSP, hot taken branches, and hot I-cache line metrics for a CFG's current order without modifying it.
    pub fn measureBaselineMetrics(
        self: *ExtTspLayoutEngine,
        cfg: *const ControlFlowGraph,
        graph: *const DataflowCfgGraph,
        edge_probs_bp: []const u16,
    ) !LayoutMetrics {
        const n = cfg.blocks.items.len;
        var metrics = LayoutMetrics{};
        if (n == 0 or graph.nodes.items.len != n) return metrics;

        const freqs = try self.allocator.alloc(u64, n);
        defer self.allocator.free(freqs);
        computeBlockFrequencies(cfg, graph, edge_probs_bp, freqs);

        const is_cold = try self.allocator.alloc(bool, n);
        defer self.allocator.free(is_cold);
        const cold_thresh = @max(freqs[0] / 50, 1);
        for (0..n) |i| {
            if (i == cfg.entry_block) {
                is_cold[i] = false;
            } else {
                is_cold[i] = graph.nodes.items[i].is_cold or (cfg.blocks.items[i].terminator != .ret and freqs[i] < cold_thresh);
            }
        }

        const order = try self.allocator.alloc(u32, n);
        defer self.allocator.free(order);
        for (0..n) |i| order[i] = @intCast(i);

        metrics.ext_tsp_score_before = try evaluateExtTspScore(self.allocator, cfg, graph, edge_probs_bp, freqs, order, &metrics.hot_taken_branches_before, &metrics.hot_cache_lines_before, is_cold);
        return metrics;
    }
};

fn computeBlockFrequencies(
    cfg: *const ControlFlowGraph,
    graph: *const DataflowCfgGraph,
    edge_probs_bp: []const u16,
    freqs: []u64,
) void {
    const n = cfg.blocks.items.len;
    @memset(freqs, 1);
    if (cfg.entry_block < n) freqs[cfg.entry_block] = 10000;

    var iter: usize = 0;
    while (iter < 6) : (iter += 1) {
        for (graph.edges.items, 0..) |e, ei| {
            if (e.from >= n or e.to >= n) continue;
            const prob: u64 = if (ei < edge_probs_bp.len) edge_probs_bp[ei] else e.pgo_prob_bp;
            var contrib = (freqs[e.from] * prob) / 10000;
            if (e.kind == .loop_backedge) {
                contrib = @min(contrib * 8, 500_000);
            }
            if (e.to != cfg.entry_block) {
                freqs[e.to] = @min(freqs[e.to] + contrib, 1_000_000);
            }
        }
    }
}

fn mergeChainsPhase(
    allocator: std.mem.Allocator,
    chains: []Chain,
    cfg: *const ControlFlowGraph,
    graph: *const DataflowCfgGraph,
    edge_probs_bp: []const u16,
    freqs: []const u64,
    cold_phase: bool,
) !void {
    while (true) {
        var best_score: i64 = 0;
        var best_a: ?usize = null;
        var best_b: ?usize = null;

        for (chains, 0..) |*ca, ai| {
            if (!ca.alive or ca.is_cold != cold_phase) continue;
            const tail_a = ca.blocks.items[ca.blocks.items.len - 1];

            for (chains, 0..) |*cb, bi| {
                if (ai == bi or !cb.alive or cb.is_cold != cold_phase or cb.is_entry) continue;
                const head_b = cb.blocks.items[0];
                const gain = computeMergeGain(tail_a, head_b, ca, cb, cfg, graph, edge_probs_bp, freqs);
                if (gain > best_score) {
                    best_score = gain;
                    best_a = ai;
                    best_b = bi;
                }
            }
        }

        if (best_a == null or best_b == null) break;
        const ai = best_a.?;
        const bi = best_b.?;
        try chains[ai].blocks.appendSlice(allocator, chains[bi].blocks.items);
        chains[ai].total_bytes += chains[bi].total_bytes;
        chains[bi].alive = false;
    }
}

fn computeMergeGain(
    tail_a: u32,
    head_b: u32,
    ca: *const Chain,
    cb: *const Chain,
    cfg: *const ControlFlowGraph,
    graph: *const DataflowCfgGraph,
    edge_probs_bp: []const u16,
    freqs: []const u64,
) i64 {
    _ = cfg;
    // Never place a loop header after its own loop body latch.
    if (head_b < tail_a and head_b < graph.nodes.items.len and graph.nodes.items[head_b].is_loop_header) {
        return -1;
    }
    var gain: i64 = 0;
    for (graph.edges.items, 0..) |e, ei| {
        const prob: u64 = if (ei < edge_probs_bp.len) edge_probs_bp[ei] else e.pgo_prob_bp;
        const ew: i64 = @intCast((freqs[e.from] * prob) / 10000);
        if (e.from == tail_a and e.to == head_b and e.kind != .loop_backedge) {
            gain += ew * 10;
        } else if ((containsBlock(ca, e.from) and containsBlock(cb, e.to)) or
            (e.kind == .loop_backedge and containsBlock(cb, e.from) and containsBlock(ca, e.to)))
        {
            const dist: u32 = ca.total_bytes + cb.total_bytes;
            if (dist <= 64) {
                gain += @divTrunc(ew * 4 * @as(i64, @intCast(64 - dist)), 64);
            }
        }
    }
    return gain;
}

fn containsBlock(c: *const Chain, bid: u32) bool {
    for (c.blocks.items) |b| {
        if (b == bid) return true;
    }
    return false;
}

fn appendChainsSorted(
    chains: []Chain,
    freqs: []const u64,
    want_cold: bool,
    out: []u32,
    out_pos: *usize,
) !void {
    while (true) {
        var best_idx: ?usize = null;
        var best_freq: u64 = 0;
        for (chains, 0..) |*c, ci| {
            if (!c.alive or c.is_cold != want_cold) continue;
            var max_f: u64 = 0;
            for (c.blocks.items) |bid| {
                max_f = @max(max_f, freqs[bid]);
            }
            if (best_idx == null or max_f > best_freq) {
                best_freq = max_f;
                best_idx = ci;
            }
        }
        const ci = best_idx orelse break;
        for (chains[ci].blocks.items) |bid| {
            out[out_pos.*] = bid;
            out_pos.* += 1;
        }
        chains[ci].alive = false;
    }
}

fn alignBranchesToLayout(cfg: *ControlFlowGraph) void {
    const order = cfg.block_layout_order.items;
    const n = order.len;
    for (order, 0..) |bid, order_idx| {
        if (bid >= cfg.blocks.items.len) continue;
        const next_phys: u32 = if (order_idx + 1 < n) order[order_idx + 1] else std.math.maxInt(u32);
        var bb = &cfg.blocks.items[bid];
        if (bb.terminator != .branch or bb.instructions.items.len == 0) continue;
        const taken_id = bb.successors[0] orelse continue;
        const fall_id = bb.successors[1] orelse continue;
        if (taken_id == next_phys and fall_id != next_phys) {
            const last_instr = &bb.instructions.items[bb.instructions.items.len - 1];
            if (last_instr.op == .branch_if) {
                bb.successors[0] = fall_id;
                bb.successors[1] = taken_id;
                last_instr.invert_cond = !last_instr.invert_cond;
                last_instr.extra = fall_id;
            }
        }
    }
}

fn evaluateExtTspScore(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    graph: *const DataflowCfgGraph,
    edge_probs_bp: []const u16,
    freqs: []const u64,
    order: []const u32,
    out_taken_branches: *u32,
    out_hot_cache_lines: *u32,
    is_cold: []const bool,
) !u64 {
    const n = order.len;
    if (n == 0) {
        out_taken_branches.* = 0;
        out_hot_cache_lines.* = 0;
        return 0;
    }

    var stack_pos: [256]usize = @splat(0);
    var heap_pos: ?[]usize = null;
    defer if (heap_pos) |buf| allocator.free(buf);
    const pos_of = if (n <= 256) stack_pos[0..n] else blk: {
        heap_pos = try allocator.alloc(usize, n);
        @memset(heap_pos.?, 0);
        break :blk heap_pos.?;
    };

    var stack_off: [256]u32 = @splat(0);
    var heap_off: ?[]u32 = null;
    defer if (heap_off) |buf| allocator.free(buf);
    const byte_off = if (n <= 256) stack_off[0..n] else blk: {
        heap_off = try allocator.alloc(u32, n);
        @memset(heap_off.?, 0);
        break :blk heap_off.?;
    };

    var cur_off: u32 = 0;
    var hot_span_end: u32 = 0;

    for (order, 0..) |bid, idx| {
        if (bid < n) {
            pos_of[bid] = idx;
            byte_off[bid] = cur_off;
        }
        const blk_bytes = if (bid < graph.nodes.items.len) graph.nodes.items[bid].estimated_native_bytes else 16;
        cur_off += blk_bytes;
        if (bid < is_cold.len and !is_cold[bid]) {
            hot_span_end = cur_off;
        }
    }

    out_hot_cache_lines.* = (hot_span_end + 63) / 64;

    var score: u64 = 0;
    var taken: u32 = 0;
    for (graph.edges.items, 0..) |e, ei| {
        if (e.from >= n or e.to >= n) continue;
        const prob: u64 = if (ei < edge_probs_bp.len) edge_probs_bp[ei] else e.pgo_prob_bp;
        const ew: u64 = (freqs[e.from] * prob) / 10000;
        const pf = pos_of[e.from];
        const pt = pos_of[e.to];

        if (pf + 1 == pt and e.kind != .loop_backedge) {
            score += ew * 10;
        } else {
            if (!is_cold[e.from] and !is_cold[e.to] and cfg.blocks.items[e.from].terminator != .fallthrough) {
                taken +|= 1;
            }
            const b_from = byte_off[e.from];
            const b_to = byte_off[e.to];
            const dist = if (b_to >= b_from) b_to - b_from else b_from - b_to;
            if (dist <= 64) {
                const mult: u64 = if (e.kind == .loop_backedge and pt <= pf) 6 else 1;
                score += (ew * mult * (64 - dist)) / 64;
            }
        }
    }
    out_taken_branches.* = taken;
    return score;
}
