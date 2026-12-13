//! ssa/allocator.zig - Chaitin-Briggs Graph Coloring Register Allocator
const std = @import("std");
const builtin = @import("builtin");
const ir = @import("../ir.zig");
const reg_alloc = @import("../reg_alloc.zig");
const types = @import("types.zig");
const ir_mod = @import("ir.zig");
pub const SsaIr = ir_mod.SsaIr;
pub const SsaInstruction = types.SsaInstruction;

pub const GraphColoringAllocator = struct {
    allocator: std.mem.Allocator,
    reg_map: std.ArrayList(u8) = .empty,
    spilled_vregs: std.ArrayList(u16) = .empty,
    num_spill_slots: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) GraphColoringAllocator {
        return .{
            .allocator = allocator,
            .reg_map = .empty,
            .spilled_vregs = .empty,
        };
    }

    pub fn deinit(self: *GraphColoringAllocator) void {
        self.reg_map.deinit(self.allocator);
        self.spilled_vregs.deinit(self.allocator);
    }

    pub fn isSpilled(self: *const GraphColoringAllocator, vreg: u16) bool {
        for (self.spilled_vregs.items) |sv| {
            if (sv == vreg) return true;
        }
        if (vreg < self.reg_map.items.len and (self.reg_map.items[vreg] & reg_alloc.LinearScanAllocator.RISCV64_SPILL_BASE) != 0) {
            return true;
        }
        return false;
    }

    fn computeLoopDepths(
        allocator: std.mem.Allocator,
        cfg: *const ir.ControlFlowGraph,
        block_pos: []const usize,
        loop_depth: []u8,
    ) !void {
        const n_blocks = cfg.blocks.items.len;
        @memset(loop_depth, 0);
        if (n_blocks == 0) return;

        const in_loop = try allocator.alloc(bool, n_blocks);
        defer allocator.free(in_loop);
        var work = std.ArrayList(u32).empty;
        defer work.deinit(allocator);

        for (cfg.blocks.items, 0..) |bb, bi| {
            const check_succ = struct {
                fn handle(
                    alloc: std.mem.Allocator,
                    cfg_ptr: *const ir.ControlFlowGraph,
                    bpos: []const usize,
                    ldepth: []u8,
                    visited: []bool,
                    stack_buf: *std.ArrayList(u32),
                    from_bi: usize,
                    succ: u32,
                ) !void {
                    const nb = cfg_ptr.blocks.items.len;
                    if (succ >= nb or bpos[succ] > bpos[from_bi]) return;
                    if (succ == from_bi and cfg_ptr.blocks.items[from_bi].instructions.items.len == 0) return;
                    @memset(visited, false);
                    visited[succ] = true;
                    visited[from_bi] = true;
                    stack_buf.clearRetainingCapacity();
                    if (from_bi != succ) {
                        try stack_buf.append(alloc, @intCast(from_bi));
                        while (stack_buf.items.len > 0) {
                            const cur = stack_buf.pop().?;
                            for (cfg_ptr.blocks.items[cur].predecessors.items) |p| {
                                if (p < nb and !visited[p] and bpos[p] >= bpos[succ]) {
                                    visited[p] = true;
                                    try stack_buf.append(alloc, p);
                                }
                            }
                        }
                    }
                    for (visited, 0..) |m, idx| {
                        if (m) ldepth[idx] +|= 1;
                    }
                }
            };
            for (bb.successors) |succ_opt| {
                const succ = succ_opt orelse continue;
                try check_succ.handle(allocator, cfg, block_pos, loop_depth, in_loop, &work, bi, succ);
            }
            for (bb.extra_successors.items) |succ| {
                try check_succ.handle(allocator, cfg, block_pos, loop_depth, in_loop, &work, bi, succ);
            }
        }
        for (cfg.blocks.items, 0..) |bb, bi| {
            if (bb.is_loop_header and loop_depth[bi] == 0) {
                loop_depth[bi] = 1;
            }
        }
    }

    const LiveInterval = struct {
        vreg: u16,
        start: u32,
        end: u32,
        spill_weight: u64 = 100,
    };

    pub fn allocate(self: *GraphColoringAllocator, cfg: *const ir.ControlFlowGraph) ![]const u8 {
        return self.allocateWithWeights(cfg, null);
    }

    pub fn allocateForArch(self: *GraphColoringAllocator, arch: std.Target.Cpu.Arch, cfg: *const ir.ControlFlowGraph) ![]const u8 {
        return self.allocateWithWeightsForArch(arch, cfg, null);
    }

    pub fn allocateWithWeights(
        self: *GraphColoringAllocator,
        cfg: *const ir.ControlFlowGraph,
        vreg_weights: ?[]const u16,
    ) ![]const u8 {
        return self.allocateWithWeightsForArch(builtin.cpu.arch, cfg, vreg_weights);
    }

    pub fn allocateWithWeightsRiscV64(
        self: *GraphColoringAllocator,
        cfg: *const ir.ControlFlowGraph,
        vreg_weights: ?[]const u16,
    ) ![]const u8 {
        return self.allocateWithWeightsForArch(.riscv64, cfg, vreg_weights);
    }

    pub fn allocateWithWeightsForArch(
        self: *GraphColoringAllocator,
        arch: std.Target.Cpu.Arch,
        cfg: *const ir.ControlFlowGraph,
        vreg_weights: ?[]const u16,
    ) ![]const u8 {
        const dual_bank = (arch == .riscv64 or arch == .loongarch64);
        self.spilled_vregs.clearRetainingCapacity();
        self.num_spill_slots = 0;

        var max_vreg: u16 = 0;
        var has_vreg = false;
        for (cfg.blocks.items) |bb| {
            for (bb.instructions.items) |instr| {
                const ops = [_]ir.IrOperand{ instr.dst, instr.src1, instr.src2 };
                for (ops) |op| {
                    if (op == .vreg) {
                        if (op.vreg >= max_vreg) max_vreg = op.vreg;
                        has_vreg = true;
                    }
                }
                if (reg_alloc.LinearScanAllocator.hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16)) {
                    const v: u16 = @intCast(instr.extra);
                    if (v >= max_vreg) max_vreg = v;
                    has_vreg = true;
                }
                if (instr.arg_len > 0) {
                    const end_idx = @min(cfg.extra_args.items.len, instr.arg_start + instr.arg_len);
                    if (instr.arg_start < end_idx) {
                        for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
                            if (ev >= max_vreg) max_vreg = ev;
                            has_vreg = true;
                        }
                    }
                }
            }
        }
        const observed_vregs: u16 = if (has_vreg) max_vreg +| 1 else 0;
        const num_vregs: u16 = @max(cfg.next_vreg, observed_vregs);
        if (num_vregs == 0) return &[_]u8{};

        const is_fp_vreg = try self.allocator.alloc(bool, num_vregs);
        defer self.allocator.free(is_fp_vreg);
        if (dual_bank) {
            try reg_alloc.LinearScanAllocator.classifyRiscV64FpVregs(self.allocator, cfg, is_fp_vreg);
        } else {
            @memset(is_fp_vreg, false);
        }

        var intervals = try self.allocator.alloc(LiveInterval, num_vregs);
        defer self.allocator.free(intervals);
        for (0..num_vregs) |i| {
            const base_w: u64 = if (vreg_weights) |vw| (if (i < vw.len) @max(vw[i], 1) else 100) else 1;
            intervals[i] = .{
                .vreg = @intCast(i),
                .start = std.math.maxInt(u32),
                .end = 0,
                .spill_weight = base_w,
            };
        }

        const n_blocks = cfg.blocks.items.len;
        var block_start = try self.allocator.alloc(u32, n_blocks);
        defer self.allocator.free(block_start);
        var block_end = try self.allocator.alloc(u32, n_blocks);
        defer self.allocator.free(block_end);
        var block_pos = try self.allocator.alloc(usize, n_blocks);
        defer self.allocator.free(block_pos);
        const loop_depth = try self.allocator.alloc(u8, n_blocks);
        defer self.allocator.free(loop_depth);

        const use_layout = cfg.block_layout_order.items.len == n_blocks;
        for (0..n_blocks) |order_idx| {
            const raw_bi: usize = if (use_layout) cfg.block_layout_order.items[order_idx] else order_idx;
            const bi: usize = if (raw_bi < n_blocks) raw_bi else order_idx;
            block_pos[bi] = order_idx;
        }
        try computeLoopDepths(self.allocator, cfg, block_pos, loop_depth);

        var instr_idx: u32 = 0;
        for (0..n_blocks) |order_idx| {
            const raw_bi: usize = if (use_layout) cfg.block_layout_order.items[order_idx] else order_idx;
            const bi: usize = if (raw_bi < n_blocks) raw_bi else order_idx;
            const bb = cfg.blocks.items[bi];
            block_start[bi] = instr_idx;
            const loop_w: u64 = @as(u64, 1) << @intCast(@min(@as(u32, loop_depth[bi]) * 4, 24));
            for (bb.instructions.items) |instr| {
                const ops = [_]ir.IrOperand{ instr.dst, instr.src1, instr.src2 };
                for (ops) |op| {
                    if (op == .vreg) {
                        const v = op.vreg;
                        if (v < num_vregs) {
                            if (instr_idx < intervals[v].start) intervals[v].start = instr_idx;
                            if (instr_idx > intervals[v].end) intervals[v].end = instr_idx;
                            intervals[v].spill_weight +|= 4 * loop_w;
                        }
                    }
                }
                if (reg_alloc.LinearScanAllocator.hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16)) {
                    const v: u16 = @intCast(instr.extra);
                    if (v < num_vregs) {
                        if (instr_idx < intervals[v].start) intervals[v].start = instr_idx;
                        if (instr_idx > intervals[v].end) intervals[v].end = instr_idx;
                        intervals[v].spill_weight +|= 4 * loop_w;
                    }
                }
                if (instr.arg_len > 0) {
                    const end_idx = @min(cfg.extra_args.items.len, instr.arg_start + instr.arg_len);
                    if (instr.arg_start < end_idx) {
                        for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
                            if (ev < num_vregs) {
                                if (instr_idx < intervals[ev].start) intervals[ev].start = instr_idx;
                                if (instr_idx > intervals[ev].end) intervals[ev].end = instr_idx;
                                intervals[ev].spill_weight +|= 4 * loop_w;
                            }
                        }
                    }
                }
                instr_idx += 1;
            }
            block_end[bi] = if (bb.instructions.items.len > 0)
                instr_idx - 1
            else if (instr_idx > 0)
                instr_idx - 1
            else
                0;
        }

        // Extend live intervals up to OSR snapshot safepoints so live values are preserved for deopt.
        for (cfg.osr_snapshots.items) |snap| {
            if (snap.block_id < n_blocks) {
                const target_idx = block_start[snap.block_id] + snap.instr_idx_in_block;
                const snap_w: u64 = @as(u64, 1) << @intCast(@min(@as(u32, loop_depth[snap.block_id]) * 4, 24));
                for (snap.vstack) |slot| {
                    if (slot.vreg < num_vregs) {
                        if (target_idx < intervals[slot.vreg].start) intervals[slot.vreg].start = target_idx;
                        if (target_idx > intervals[slot.vreg].end) intervals[slot.vreg].end = target_idx;
                        intervals[slot.vreg].spill_weight +|= snap_w;
                    }
                }
            }
        }

        // Compute exact backward CFG dataflow liveness (live_in / live_out) so reordered
        // Ext-TSP layouts and non-loop backward edges never miss cross-block interference.
        if (num_vregs > 0 and n_blocks > 0) {
            const word_bits = @bitSizeOf(usize);
            const n_words = (@as(usize, num_vregs) + word_bits - 1) / word_bits;
            const total_words = n_blocks * n_words;

            const use_sets = try self.allocator.alloc(usize, total_words);
            defer self.allocator.free(use_sets);
            const def_sets = try self.allocator.alloc(usize, total_words);
            defer self.allocator.free(def_sets);
            const live_in = try self.allocator.alloc(usize, total_words);
            defer self.allocator.free(live_in);
            const live_out = try self.allocator.alloc(usize, total_words);
            defer self.allocator.free(live_out);
            @memset(use_sets, 0);
            @memset(def_sets, 0);
            @memset(live_in, 0);
            @memset(live_out, 0);

            const markUse = struct {
                inline fn run(u_row: []usize, d_row: []const usize, vr: u16, limit: u16) void {
                    if (vr >= limit) return;
                    const wi = vr / @bitSizeOf(usize);
                    const mask = @as(usize, 1) << @intCast(vr % @bitSizeOf(usize));
                    if ((d_row[wi] & mask) == 0) u_row[wi] |= mask;
                }
            }.run;

            for (cfg.blocks.items, 0..) |bb, bi| {
                const u_row = use_sets[bi * n_words ..][0..n_words];
                const d_row = def_sets[bi * n_words ..][0..n_words];
                for (bb.instructions.items) |instr| {
                    if (instr.src1 == .vreg) markUse(u_row, d_row, instr.src1.vreg, num_vregs);
                    if (instr.src2 == .vreg) markUse(u_row, d_row, instr.src2.vreg, num_vregs);
                    if (reg_alloc.LinearScanAllocator.hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16)) {
                        markUse(u_row, d_row, @intCast(instr.extra), num_vregs);
                    }
                    if (instr.arg_len > 0) {
                        const end_idx = @min(cfg.extra_args.items.len, instr.arg_start + instr.arg_len);
                        if (instr.arg_start < end_idx) {
                            for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
                                markUse(u_row, d_row, ev, num_vregs);
                            }
                        }
                    }
                    if (instr.dst == .vreg and instr.dst.vreg < num_vregs) {
                        const dv = instr.dst.vreg;
                        d_row[dv / word_bits] |= (@as(usize, 1) << @intCast(dv % word_bits));
                    }
                }
            }

            var changed = true;
            while (changed) {
                changed = false;
                var rev: usize = n_blocks;
                while (rev > 0) {
                    rev -= 1;
                    const bb = cfg.blocks.items[rev];
                    const lo_row = live_out[rev * n_words ..][0..n_words];
                    const li_row = live_in[rev * n_words ..][0..n_words];
                    const u_row = use_sets[rev * n_words ..][0..n_words];
                    const d_row = def_sets[rev * n_words ..][0..n_words];

                    for (0..n_words) |w| {
                        var new_out: usize = lo_row[w];
                        for (bb.successors) |succ_opt| {
                            if (succ_opt) |succ| {
                                if (succ < n_blocks) new_out |= live_in[succ * n_words + w];
                            }
                        }
                        for (bb.extra_successors.items) |succ| {
                            if (succ < n_blocks) new_out |= live_in[succ * n_words + w];
                        }
                        if (new_out != lo_row[w]) {
                            lo_row[w] = new_out;
                            changed = true;
                        }
                        const new_in = u_row[w] | (new_out & ~d_row[w]);
                        if (new_in != li_row[w]) {
                            li_row[w] = new_in;
                            changed = true;
                        }
                    }
                }
            }

            for (cfg.blocks.items, 0..) |bb, bi| {
                if (bb.instructions.items.len == 0) continue;
                const li_row = live_in[bi * n_words ..][0..n_words];
                const lo_row = live_out[bi * n_words ..][0..n_words];
                const b_start = block_start[bi];
                const b_end = block_end[bi];
                for (0..n_words) |w| {
                    var bits_in = li_row[w];
                    while (bits_in != 0) {
                        const bit: usize = @ctz(bits_in);
                        bits_in &= bits_in - 1;
                        const vr = w * word_bits + bit;
                        if (vr < num_vregs) {
                            if (b_start < intervals[vr].start) intervals[vr].start = b_start;
                            if (b_start > intervals[vr].end) intervals[vr].end = b_start;
                        }
                    }
                    var bits_out = lo_row[w];
                    while (bits_out != 0) {
                        const bit: usize = @ctz(bits_out);
                        bits_out &= bits_out - 1;
                        const vr = w * word_bits + bit;
                        if (vr < num_vregs) {
                            if (b_end < intervals[vr].start) intervals[vr].start = b_end;
                            if (b_end > intervals[vr].end) intervals[vr].end = b_end;
                        }
                    }
                }
            }
        }

        var adj = try self.allocator.alloc(std.DynamicBitSet, num_vregs);
        defer {
            for (adj) |*set| set.deinit();
            self.allocator.free(adj);
        }
        for (0..num_vregs) |i| {
            adj[i] = try std.DynamicBitSet.initEmpty(self.allocator, num_vregs);
        }

        for (0..num_vregs) |u| {
            const iu = intervals[u];
            if (iu.start > iu.end) continue;
            for (u + 1..num_vregs) |v| {
                if (is_fp_vreg[u] != is_fp_vreg[v]) continue;
                const iv = intervals[v];
                if (iv.start > iv.end) continue;
                if (@max(iu.start, iv.start) <= @min(iu.end, iv.end)) {
                    adj[u].set(v);
                    adj[v].set(u);
                }
            }
        }

        // Remove false endpoint interference for `mov d, s` where `s` dies as `d` is born (in physical layout order).
        var mov_pos: u32 = 0;
        for (0..n_blocks) |order_idx| {
            const raw_bi: usize = if (use_layout) cfg.block_layout_order.items[order_idx] else order_idx;
            const bi: usize = if (raw_bi < n_blocks) raw_bi else order_idx;
            const bb = cfg.blocks.items[bi];
            for (bb.instructions.items) |instr| {
                if (instr.op == .mov and instr.dst == .vreg and instr.src1 == .vreg) {
                    const d = instr.dst.vreg;
                    const s = instr.src1.vreg;
                    if (d < num_vregs and s < num_vregs and d != s and
                        intervals[d].start == mov_pos and intervals[s].end == mov_pos and
                        is_fp_vreg[d] == is_fp_vreg[s])
                    {
                        adj[d].unset(s);
                        adj[s].unset(d);
                    }
                }
                mov_pos += 1;
            }
        }

        var degrees = try self.allocator.alloc(u32, num_vregs);
        defer self.allocator.free(degrees);
        for (0..num_vregs) |i| {
            degrees[i] = @intCast(adj[i].count());
        }

        const gpr_pool = reg_alloc.LinearScanAllocator.allocatableRegsForArch(arch, cfg);
        const fp_pool = reg_alloc.LinearScanAllocator.allocatableFpRegsForArch(arch, cfg);

        var stack: std.ArrayList(u16) = .empty;
        defer stack.deinit(self.allocator);

        var in_stack = try std.DynamicBitSet.initEmpty(self.allocator, num_vregs);
        defer in_stack.deinit();

        var spilled = try std.DynamicBitSet.initEmpty(self.allocator, num_vregs);
        defer spilled.deinit();

        var remaining_nodes: usize = 0;
        for (0..num_vregs) |i| {
            if (intervals[i].start <= intervals[i].end) remaining_nodes += 1;
        }

        while (remaining_nodes > 0) {
            var found = false;
            for (0..num_vregs) |i| {
                if (intervals[i].start > intervals[i].end) continue;
                if (in_stack.isSet(i) or spilled.isSet(i)) continue;

                const K_node = if (is_fp_vreg[i]) fp_pool.len else gpr_pool.len;
                if (degrees[i] < K_node) {
                    try stack.append(self.allocator, @intCast(i));
                    in_stack.set(i);
                    var it = adj[i].iterator(.{});
                    while (it.next()) |neighbor| {
                        if (!in_stack.isSet(neighbor) and !spilled.isSet(neighbor)) {
                            if (degrees[neighbor] > 0) degrees[neighbor] -= 1;
                        }
                    }
                    remaining_nodes -= 1;
                    found = true;
                    break;
                }
            }

            if (!found) {
                var min_ratio: f64 = std.math.floatMax(f64);
                var spill_candidate: ?usize = null;
                for (0..num_vregs) |i| {
                    if (intervals[i].start > intervals[i].end) continue;
                    if (in_stack.isSet(i) or spilled.isSet(i)) continue;
                    const deg = @max(degrees[i], 1);
                    const ratio = @as(f64, @floatFromInt(intervals[i].spill_weight)) / @as(f64, @floatFromInt(deg));
                    if (spill_candidate == null or ratio < min_ratio) {
                        min_ratio = ratio;
                        spill_candidate = i;
                    }
                }

                if (spill_candidate) |sc| {
                    try stack.append(self.allocator, @intCast(sc));
                    in_stack.set(sc);
                    var it = adj[sc].iterator(.{});
                    while (it.next()) |neighbor| {
                        if (!in_stack.isSet(neighbor) and !spilled.isSet(neighbor)) {
                            if (degrees[neighbor] > 0) degrees[neighbor] -= 1;
                        }
                    }
                    remaining_nodes -= 1;
                } else {
                    break;
                }
            }
        }

        try self.reg_map.resize(self.allocator, num_vregs);
        for (0..num_vregs) |i| {
            self.reg_map.items[i] = if (is_fp_vreg[i] and fp_pool.len > 0) fp_pool[0] else gpr_pool[0];
        }

        var colors = try self.allocator.alloc(?u8, num_vregs);
        defer self.allocator.free(colors);
        @memset(colors, null);

        var move_partner = try self.allocator.alloc(?u16, num_vregs);
        defer self.allocator.free(move_partner);
        @memset(move_partner, null);
        for (cfg.blocks.items) |bb| {
            for (bb.instructions.items) |instr| {
                if (instr.op == .mov and instr.dst == .vreg and instr.src1 == .vreg) {
                    const u = instr.dst.vreg;
                    const v = instr.src1.vreg;
                    if (u < num_vregs and v < num_vregs and u != v and is_fp_vreg[u] == is_fp_vreg[v] and !adj[u].isSet(v)) {
                        if (move_partner[u] == null) move_partner[u] = v;
                        if (move_partner[v] == null) move_partner[v] = u;
                    }
                }
            }
        }

        const max_colors = @max(gpr_pool.len, fp_pool.len);
        while (stack.items.len > 0) {
            const u = stack.pop().?;
            const pool = if (is_fp_vreg[u]) fp_pool else gpr_pool;
            var used_colors = try std.DynamicBitSet.initEmpty(self.allocator, max_colors);
            defer used_colors.deinit();

            var it = adj[u].iterator(.{});
            while (it.next()) |neighbor| {
                if (is_fp_vreg[neighbor] != is_fp_vreg[u]) continue;
                if (colors[neighbor]) |c_idx| {
                    used_colors.set(c_idx);
                }
            }

            var color_found = false;
            if (move_partner[u]) |partner| {
                if (colors[partner]) |pref_c| {
                    if (pref_c < pool.len and !used_colors.isSet(pref_c)) {
                        colors[u] = pref_c;
                        self.reg_map.items[u] = pool[pref_c];
                        color_found = true;
                    }
                }
            }
            if (!color_found) {
                for (0..pool.len) |c_idx| {
                    if (!used_colors.isSet(c_idx)) {
                        colors[u] = @intCast(c_idx);
                        self.reg_map.items[u] = pool[c_idx];
                        color_found = true;
                        break;
                    }
                }
            }

            if (!color_found) {
                spilled.set(u);
                if (dual_bank or arch == .x86_64) {
                    if (self.num_spill_slots < reg_alloc.LinearScanAllocator.RISCV64_MAX_SPILLS) {
                        self.reg_map.items[u] = reg_alloc.LinearScanAllocator.RISCV64_SPILL_BASE | @as(u8, @intCast(self.num_spill_slots));
                        self.num_spill_slots += 1;
                    } else {
                        try self.spilled_vregs.append(self.allocator, @intCast(u));
                        self.reg_map.items[u] = pool[0];
                    }
                } else {
                    try self.spilled_vregs.append(self.allocator, @intCast(u));
                    self.reg_map.items[u] = pool[0];
                }
            }
        }

        return self.reg_map.items;
    }
};
