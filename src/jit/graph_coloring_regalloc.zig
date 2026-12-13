const std = @import("std");
const jit = @import("../jit_impl.zig");

const ArrayList = jit.ArrayList;
const IrOperand = jit.IrOperand;
const IrOpcode = jit.IrOpcode;
const IrInstr = jit.IrInstr;
const BasicBlock = jit.BasicBlock;
const ControlFlowGraph = jit.ControlFlowGraph;
const X64Reg = jit.X64Reg;

/// Graph Coloring Register Allocator implementing Chaitin-Briggs Algorithm.
/// Provides optimal register assignment and spill minimization for long-running compute workloads.
pub const GraphColoringAllocator = struct {
    allocator: std.mem.Allocator,
    num_k_colors: usize,
    available_regs: []const u8,
    reg_map: ArrayList(u8),
    spill_vregs: std.AutoHashMap(u16, u32),

    pub const x64_allocatable = if (@import("builtin").os.tag == .windows) [_]u8{
        @backingInt(X64Reg.rax), @backingInt(X64Reg.rcx), @backingInt(X64Reg.rdx),
        @backingInt(X64Reg.rbx), @backingInt(X64Reg.rsi), @backingInt(X64Reg.rdi),
        @backingInt(X64Reg.r8),  @backingInt(X64Reg.r12), @backingInt(X64Reg.r13),
        @backingInt(X64Reg.r14), @backingInt(X64Reg.r15),
    } else [_]u8{
        @backingInt(X64Reg.rax), @backingInt(X64Reg.r8),  @backingInt(X64Reg.rcx),
        @backingInt(X64Reg.rdx), @backingInt(X64Reg.rbx), @backingInt(X64Reg.rsi),
        @backingInt(X64Reg.rdi), @backingInt(X64Reg.r12), @backingInt(X64Reg.r13),
        @backingInt(X64Reg.r14), @backingInt(X64Reg.r15),
    };

    fn hasExtraVreg(op: IrOpcode) bool {
        return switch (op) {
            .atomic_wait32, .select, .memory_copy, .memory_fill, .f32_fma, .f64_fma, .array_set, .gc_array_set => true,
            else => false,
        };
    }

    pub fn init(allocator: std.mem.Allocator) GraphColoringAllocator {
        return .{
            .allocator = allocator,
            .num_k_colors = x64_allocatable.len,
            .available_regs = &x64_allocatable,
            .reg_map = ArrayList(u8).init(allocator),
            .spill_vregs = std.AutoHashMap(u16, u32).init(allocator),
        };
    }

    pub fn deinit(self: *GraphColoringAllocator) void {
        self.reg_map.deinit();
        self.spill_vregs.deinit();
    }

    const VRegNode = struct {
        vreg: u16,
        degree: u32,
        spill_weight: u64,
        start: u32 = std.math.maxInt(u32),
        end: u32 = 0,
        color: ?u8 = null,
        removed: bool = false,
    };

    /// Allocates physical registers via Chaitin-Briggs Graph Coloring for the host architecture.
    pub fn allocate(self: *GraphColoringAllocator, cfg: *const ControlFlowGraph) ![]const u8 {
        return self.allocateWithWeightsForArch(@import("builtin").cpu.arch, cfg, null);
    }

    /// Allocates physical registers via Chaitin-Briggs Graph Coloring for an explicit target architecture.
    pub fn allocateForArch(self: *GraphColoringAllocator, arch: std.Target.Cpu.Arch, cfg: *const ControlFlowGraph) ![]const u8 {
        return self.allocateWithWeightsForArch(arch, cfg, null);
    }

    pub fn allocateWithWeights(
        self: *GraphColoringAllocator,
        cfg: *const ControlFlowGraph,
        vreg_weights: ?[]const u16,
    ) ![]const u8 {
        return self.allocateWithWeightsForArch(@import("builtin").cpu.arch, cfg, vreg_weights);
    }

    pub fn allocateWithWeightsForArch(
        self: *GraphColoringAllocator,
        arch: std.Target.Cpu.Arch,
        cfg: *const ControlFlowGraph,
        vreg_weights: ?[]const u16,
    ) ![]const u8 {
        self.spill_vregs.clearRetainingCapacity();
        self.available_regs = jit.LinearScanAllocator.allocatableRegsForArch(arch, cfg);
        self.num_k_colors = self.available_regs.len;

        var max_vreg: u16 = 0;
        var has_vreg = false;
        for (cfg.blocks.items) |bb| {
            for (bb.instructions.items) |instr| {
                inline for (.{ instr.dst, instr.src1, instr.src2 }) |op| {
                    if (op == .vreg) {
                        max_vreg = @max(max_vreg, op.vreg);
                        has_vreg = true;
                    }
                }
                if (hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16)) {
                    max_vreg = @max(max_vreg, @as(u16, @intCast(instr.extra)));
                    has_vreg = true;
                }
                if (instr.arg_len > 0 and instr.arg_start < cfg.extra_args.items.len) {
                    const end_idx = @min(cfg.extra_args.items.len, instr.arg_start + instr.arg_len);
                    for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
                        max_vreg = @max(max_vreg, ev);
                        has_vreg = true;
                    }
                }
            }
        }
        const observed_vregs: u16 = if (has_vreg) max_vreg +| 1 else 0;
        const num_vregs: u16 = @max(cfg.next_vreg, observed_vregs);
        if (num_vregs == 0) return &[_]u8{};

        try self.reg_map.resize(num_vregs);
        @memset(self.reg_map.items, self.available_regs[0]);

        // 1. Construct Interference Graph Adjacency Matrix via Liveness Intervals
        const adj_matrix = try self.allocator.alloc(bool, @as(usize, num_vregs) * @as(usize, num_vregs));
        defer self.allocator.free(adj_matrix);
        @memset(adj_matrix, false);

        var nodes = try self.allocator.alloc(VRegNode, num_vregs);
        defer self.allocator.free(nodes);

        for (0..num_vregs) |i| {
            const w_mult: u64 = if (vreg_weights) |vw| (if (i < vw.len) @max(vw[i], 1) else 100) else 100;
            nodes[i] = .{
                .vreg = @intCast(i),
                .degree = 0,
                .spill_weight = w_mult,
            };
        }

        const n_blocks = cfg.blocks.items.len;
        var block_start = try self.allocator.alloc(u32, n_blocks);
        defer self.allocator.free(block_start);
        var block_end = try self.allocator.alloc(u32, n_blocks);
        defer self.allocator.free(block_end);
        var block_pos = try self.allocator.alloc(usize, n_blocks);
        defer self.allocator.free(block_pos);

        // Liveness analysis & intra-instruction interference in physical layout order
        const use_layout = cfg.block_layout_order.items.len == n_blocks;
        var instr_idx: u32 = 0;
        for (0..n_blocks) |order_idx| {
            const raw_bi: usize = if (use_layout) cfg.block_layout_order.items[order_idx] else order_idx;
            const bi: usize = if (raw_bi < n_blocks) raw_bi else order_idx;
            const bb = cfg.blocks.items[bi];
            block_pos[bi] = order_idx;
            block_start[bi] = instr_idx;
            const loop_depth: u64 = if (bb.is_loop_header) 10 else 1;
            for (bb.instructions.items) |instr| {
                const dst_vreg = getVReg(instr.dst);
                const src1_vreg = getVReg(instr.src1);
                const src2_vreg = getVReg(instr.src2);
                const extra_vreg: ?usize = if (hasExtraVreg(instr.op) and instr.extra < num_vregs) @intCast(instr.extra) else null;

                inline for (.{ dst_vreg, src1_vreg, src2_vreg, extra_vreg }) |mv| {
                    if (mv) |v| {
                        if (v < num_vregs) {
                            if (instr_idx < nodes[v].start) nodes[v].start = instr_idx;
                            if (instr_idx > nodes[v].end) nodes[v].end = instr_idx;
                        }
                    }
                }
                if (instr.arg_len > 0 and instr.arg_start < cfg.extra_args.items.len) {
                    const end_idx = @min(cfg.extra_args.items.len, instr.arg_start + instr.arg_len);
                    for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
                        if (ev < num_vregs) {
                            if (instr_idx < nodes[ev].start) nodes[ev].start = instr_idx;
                            if (instr_idx > nodes[ev].end) nodes[ev].end = instr_idx;
                            nodes[ev].spill_weight += 2 * loop_depth;
                            if (dst_vreg) |v| addInterference(adj_matrix, nodes, num_vregs, v, ev);
                        }
                    }
                }

                if (dst_vreg) |v| {
                    if (v < num_vregs) {
                        nodes[v].spill_weight += 5 * loop_depth;
                        if (src1_vreg) |s1| addInterference(adj_matrix, nodes, num_vregs, v, s1);
                        if (src2_vreg) |s2| addInterference(adj_matrix, nodes, num_vregs, v, s2);
                        if (extra_vreg) |se| addInterference(adj_matrix, nodes, num_vregs, v, se);
                    }
                }
                if (src1_vreg) |s1| if (s1 < num_vregs) {
                    nodes[s1].spill_weight += 2 * loop_depth;
                };
                if (src2_vreg) |s2| if (s2 < num_vregs) {
                    nodes[s2].spill_weight += 2 * loop_depth;
                };
                if (extra_vreg) |se| if (se < num_vregs) {
                    nodes[se].spill_weight += 2 * loop_depth;
                };

                instr_idx += 1;
            }
            block_end[bi] = if (bb.instructions.items.len > 0)
                instr_idx - 1
            else if (instr_idx > 0)
                instr_idx - 1
            else
                0;
        }

        for (cfg.blocks.items, 0..) |bb, bi| {
            for (bb.successors) |succ_opt| {
                const succ = succ_opt orelse continue;
                if (succ < n_blocks and block_pos[succ] <= block_pos[bi] and !(succ == bi and bb.instructions.items.len == 0)) {
                    const h_start = block_start[succ];
                    const l_end = block_end[bi];
                    if (l_end >= h_start) {
                        for (0..num_vregs) |v| {
                            if (nodes[v].start <= nodes[v].end and nodes[v].start <= h_start and nodes[v].end >= h_start) {
                                if (l_end > nodes[v].end) nodes[v].end = l_end;
                            }
                        }
                    }
                }
            }
            for (bb.extra_successors.items) |succ| {
                if (succ < n_blocks and block_pos[succ] <= block_pos[bi] and !(succ == bi and bb.instructions.items.len == 0)) {
                    const h_start = block_start[succ];
                    const l_end = block_end[bi];
                    if (l_end >= h_start) {
                        for (0..num_vregs) |v| {
                            if (nodes[v].start <= nodes[v].end and nodes[v].start <= h_start and nodes[v].end >= h_start) {
                                if (l_end > nodes[v].end) nodes[v].end = l_end;
                            }
                        }
                    }
                }
            }
        }

        // Add cross-instruction interval overlap interference
        for (0..num_vregs) |u| {
            if (nodes[u].start > nodes[u].end) continue;
            for (u + 1..num_vregs) |v| {
                if (nodes[v].start > nodes[v].end) continue;
                if (@max(nodes[u].start, nodes[v].start) <= @min(nodes[u].end, nodes[v].end)) {
                    addInterference(adj_matrix, nodes, num_vregs, u, v);
                }
            }
        }

        // 2. Chaitin Simplification & Selection Stack
        var selection_stack = ArrayList(u16).init(self.allocator);
        defer selection_stack.deinit();

        var remaining_nodes: usize = num_vregs;
        const K = self.num_k_colors;

        while (remaining_nodes > 0) {
            // Find node with degree < K
            var found_simpler: bool = false;
            for (nodes, 0..) |*node, i| {
                if (!node.removed and node.degree < K) {
                    node.removed = true;
                    try selection_stack.append(@intCast(i));
                    found_simpler = true;
                    remaining_nodes -= 1;
                    // Decrease degree of neighbors
                    decrementNeighborDegrees(adj_matrix, nodes, num_vregs, i);
                    break;
                }
            }

            if (!found_simpler) {
                // Potential Spill: Pick node with minimum spill_weight / degree ratio
                var min_ratio: f64 = std.math.floatMax(f64);
                var spill_candidate: ?usize = null;
                for (nodes, 0..) |node, i| {
                    if (!node.removed and node.degree > 0) {
                        const ratio = @as(f64, @floatFromInt(node.spill_weight)) / @as(f64, @floatFromInt(node.degree));
                        if (ratio < min_ratio) {
                            min_ratio = ratio;
                            spill_candidate = i;
                        }
                    }
                }

                if (spill_candidate) |sc| {
                    nodes[sc].removed = true;
                    try selection_stack.append(@intCast(sc));
                    remaining_nodes -= 1;
                    decrementNeighborDegrees(adj_matrix, nodes, num_vregs, sc);
                } else {
                    // Remaining isolated nodes
                    for (nodes, 0..) |*node, i| {
                        if (!node.removed) {
                            node.removed = true;
                            try selection_stack.append(@intCast(i));
                            remaining_nodes -= 1;
                        }
                    }
                }
            }
        }

        // 3. Selection & Coloring Phase
        while (selection_stack.popOrNull()) |v_idx| {
            var used_colors: [32]bool = @splat(false);
            // Check neighbors' colors
            for (0..num_vregs) |neighbor| {
                if (adj_matrix[v_idx * num_vregs + neighbor]) {
                    if (nodes[neighbor].color) |col_idx| {
                        if (col_idx < used_colors.len) {
                            used_colors[col_idx] = true;
                        }
                    }
                }
            }

            // Assign first available color
            var assigned_col: ?u8 = null;
            for (0..self.num_k_colors) |col_idx| {
                if (!used_colors[col_idx]) {
                    assigned_col = self.available_regs[col_idx];
                    nodes[v_idx].color = @intCast(col_idx);
                    break;
                }
            }

            if (assigned_col) |phys_reg| {
                self.reg_map.items[v_idx] = phys_reg;
            } else {
                // Actual Spill to stack frame slot
                const spill_slot = @as(u32, @intCast(self.spill_vregs.count())) * 8;
                try self.spill_vregs.put(@intCast(v_idx), spill_slot);
                self.reg_map.items[v_idx] = self.available_regs[0];
            }
        }

        return self.reg_map.items;
    }

    fn getVReg(op: IrOperand) ?usize {
        switch (op) {
            .vreg => |v| return @intCast(v),
            else => return null,
        }
    }

    fn addInterference(adj: []bool, nodes: []VRegNode, n: usize, u: usize, v: usize) void {
        if (u == v or u >= n or v >= n) return;
        if (!adj[u * n + v]) {
            adj[u * n + v] = true;
            adj[v * n + u] = true;
            nodes[u].degree += 1;
            nodes[v].degree += 1;
        }
    }

    fn decrementNeighborDegrees(adj: []bool, nodes: []VRegNode, n: usize, u: usize) void {
        for (0..n) |v| {
            if (adj[u * n + v] and nodes[v].degree > 0) {
                nodes[v].degree -= 1;
            }
        }
    }
};
