const std = @import("std");
const jit = @import("../jit_impl.zig");
const ControlFlowGraph = jit.ControlFlowGraph;

pub const CfgDomInfo = struct {
    allocator: std.mem.Allocator,
    reachable: []bool,
    idom: []?u32,
    in_loop: []bool,
    backedge_reachable: []bool,
    rpo: std.ArrayListUnmanaged(u32) = .empty,

    pub fn init(allocator: std.mem.Allocator, cfg: *const ControlFlowGraph) !CfgDomInfo {
        const n = cfg.blocks.items.len;
        const reachable = try allocator.alloc(bool, n);
        errdefer allocator.free(reachable);
        const idom = try allocator.alloc(?u32, n);
        errdefer allocator.free(idom);
        const in_loop = try allocator.alloc(bool, n);
        errdefer allocator.free(in_loop);
        const backedge_reachable = try allocator.alloc(bool, n);
        errdefer allocator.free(backedge_reachable);
        @memset(reachable, false);
        @memset(idom, null);
        @memset(in_loop, false);
        @memset(backedge_reachable, false);

        var info = CfgDomInfo{
            .allocator = allocator,
            .reachable = reachable,
            .idom = idom,
            .in_loop = in_loop,
            .backedge_reachable = backedge_reachable,
        };
        errdefer info.deinit();
        if (n == 0 or cfg.entry_block >= n) return info;

        const state = try allocator.alloc(u8, n);
        defer allocator.free(state);
        @memset(state, 0);

        var postorder = std.ArrayListUnmanaged(u32).empty;
        defer postorder.deinit(allocator);
        const Backedge = struct { from: u32, to: u32 };
        var backedges = std.ArrayListUnmanaged(Backedge).empty;
        defer backedges.deinit(allocator);

        const DfsCtx = struct {
            cfg: *const ControlFlowGraph,
            state: []u8,
            reachable: []bool,
            in_loop: []bool,
            postorder: *std.ArrayListUnmanaged(u32),
            backedges: *std.ArrayListUnmanaged(Backedge),
            alloc: std.mem.Allocator,

            fn visit(ctx: *@This(), b: u32) std.mem.Allocator.Error!void {
                if (b >= ctx.cfg.blocks.items.len) return;
                ctx.state[b] = 1;
                ctx.reachable[b] = true;
                const bb = &ctx.cfg.blocks.items[b];
                if (bb.is_loop_header) ctx.in_loop[b] = true;
                for (bb.successors) |s_opt| if (s_opt) |s| try ctx.handleEdge(b, s);
                for (bb.extra_successors.items) |s| try ctx.handleEdge(b, s);
                ctx.state[b] = 2;
                try ctx.postorder.append(ctx.alloc, b);
            }

            fn handleEdge(ctx: *@This(), from: u32, to: u32) std.mem.Allocator.Error!void {
                if (to >= ctx.cfg.blocks.items.len) return;
                if (ctx.state[to] == 1) {
                    try ctx.backedges.append(ctx.alloc, .{ .from = from, .to = to });
                    ctx.in_loop[to] = true;
                    ctx.in_loop[from] = true;
                } else if (ctx.state[to] == 0) try ctx.visit(to);
            }
        };

        var dfs = DfsCtx{
            .cfg = cfg,
            .state = state,
            .reachable = reachable,
            .in_loop = in_loop,
            .postorder = &postorder,
            .backedges = &backedges,
            .alloc = allocator,
        };
        try dfs.visit(cfg.entry_block);

        const po_idx = try allocator.alloc(usize, n);
        defer allocator.free(po_idx);
        @memset(po_idx, 0);
        for (postorder.items, 0..) |bid, idx| po_idx[bid] = idx;
        var ri = postorder.items.len;
        while (ri > 0) {
            ri -= 1;
            try info.rpo.append(allocator, postorder.items[ri]);
        }

        idom[cfg.entry_block] = cfg.entry_block;
        var changed = true;
        while (changed) {
            changed = false;
            for (info.rpo.items) |b| {
                if (b == cfg.entry_block) continue;
                var new_idom: ?u32 = null;
                for (cfg.blocks.items[b].predecessors.items) |p| {
                    if (p < n and idom[p] != null) {
                        new_idom = p;
                        break;
                    }
                }
                if (new_idom) |first_p| {
                    var res = first_p;
                    for (cfg.blocks.items[b].predecessors.items) |p| {
                        if (p >= n or p == first_p or idom[p] == null) continue;
                        var f1 = p;
                        var f2 = res;
                        while (f1 != f2) {
                            while (po_idx[f1] < po_idx[f2]) f1 = idom[f1].?;
                            while (po_idx[f2] < po_idx[f1]) f2 = idom[f2].?;
                        }
                        res = f1;
                    }
                    if (idom[b] != res) {
                        idom[b] = res;
                        changed = true;
                    }
                }
            }
        }
        idom[cfg.entry_block] = null;

        for (cfg.blocks.items, 0..) |bb, bi| {
            if (!reachable[bi]) continue;
            const u: u32 = @intCast(bi);
            for (bb.successors) |s_opt| if (s_opt) |v| if (v < n and info.blockDominates(v, u)) try backedges.append(allocator, .{ .from = u, .to = v });
            for (bb.extra_successors.items) |v| if (v < n and info.blockDominates(v, u)) try backedges.append(allocator, .{ .from = u, .to = v });
        }

        var work = std.ArrayListUnmanaged(u32).empty;
        defer work.deinit(allocator);
        for (backedges.items) |be| {
            in_loop[be.to] = true;
            in_loop[be.from] = true;
            if (be.from != be.to) {
                work.clearRetainingCapacity();
                try work.append(allocator, be.from);
                while (work.pop()) |cur| {
                    for (cfg.blocks.items[cur].predecessors.items) |p| {
                        if (p < n and !in_loop[p] and info.blockDominates(be.to, p)) {
                            in_loop[p] = true;
                            try work.append(allocator, p);
                        }
                    }
                }
            }
            if (!backedge_reachable[be.to]) {
                backedge_reachable[be.to] = true;
                work.clearRetainingCapacity();
                try work.append(allocator, be.to);
                while (work.pop()) |cur| {
                    const bb = &cfg.blocks.items[cur];
                    for (bb.successors) |s_opt| if (s_opt) |s| if (s < n and !backedge_reachable[s]) {
                        backedge_reachable[s] = true;
                        try work.append(allocator, s);
                    };
                    for (bb.extra_successors.items) |s| if (s < n and !backedge_reachable[s]) {
                        backedge_reachable[s] = true;
                        try work.append(allocator, s);
                    };
                }
            }
        }
        for (cfg.blocks.items, 0..) |bb, bi| {
            if (bb.is_loop_header) {
                in_loop[bi] = true;
                backedge_reachable[bi] = true;
            }
        }
        return info;
    }

    pub fn deinit(self: *CfgDomInfo) void {
        self.allocator.free(self.reachable);
        self.allocator.free(self.idom);
        self.allocator.free(self.in_loop);
        self.allocator.free(self.backedge_reachable);
        self.rpo.deinit(self.allocator);
    }

    pub fn blockDominates(self: *const CfgDomInfo, a: u32, b: u32) bool {
        if (a >= self.reachable.len or b >= self.reachable.len) return false;
        if (!self.reachable[a] or !self.reachable[b]) return false;
        var cur: ?u32 = b;
        var steps: usize = 0;
        while (cur) |c| : (steps += 1) {
            if (c == a) return true;
            if (steps > self.idom.len) return false;
            cur = self.idom[c];
        }
        return false;
    }
};
