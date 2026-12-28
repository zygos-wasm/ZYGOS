const std = @import("std");
const ir = @import("ir.zig");
const ng = @import("neuro_graph.zig");
const z3_mod = @import("formal_verifier_z3.zig");

pub const VerificationState = z3_mod.VerificationState;

const ControlFlowGraph = ir.ControlFlowGraph;
const BasicBlock = ir.BasicBlock;
const IrInstr = ir.IrInstr;
const IrOpcode = ir.IrOpcode;
const IrOperand = ir.IrOperand;

pub const MAX_ENODES: usize = 512;
pub const MAX_ECLASSES: usize = 512;
pub const MAX_SAT_ITERS: usize = 4;

pub const ENodeTag = enum(u8) {
    vreg_in,
    imm32,
    imm64,
    i32_add,
    i32_sub,
    i32_mul,
    i32_div_u,
    i32_rem_u,
    i32_and,
    i32_or,
    i32_xor,
    i32_shl,
    i32_shr_u,
    i32_shr_s,
    i32_rotl,
    i32_rotr,
    i64_add,
    i64_sub,
    i64_mul,
    i64_div_u,
    i64_rem_u,
    i64_and,
    i64_or,
    i64_xor,
    i64_shl,
    i64_shr_u,
    i64_shr_s,
    i64_rotl,
    i64_rotr,
};

pub const ENode = struct {
    tag: ENodeTag,
    c0: u32 = 0,
    c1: u32 = 0,
    val: u64 = 0,
    eclass: u32 = 0,
    invalidated: bool = false,
};

pub const EGraphStats = struct {
    rewrites_applied: usize = 0,
    cycles_saved: u32 = 0,
    z3_verified_blocks: usize = 0,
    rollbacks: usize = 0,
    /// Whether Z3 verification was requested and, when it was, whether
    /// it actually ran: `.unverified_unavailable` means verification was
    /// requested but no solver answered, so rewrites were applied
    /// without proof instead of being silently treated as verified.
    verification: z3_mod.VerificationState = .not_requested,
};

pub const SymbolicEGraph = struct {
    allocator: std.mem.Allocator,
    parent: std.ArrayListUnmanaged(u32) = .empty,
    nodes: std.ArrayListUnmanaged(ENode) = .empty,
    vreg_to_class: std.AutoHashMapUnmanaged(u16, u32) = .empty,
    global_consts: std.AutoHashMapUnmanaged(u16, ENode) = .empty,
    class_best_node: std.ArrayListUnmanaged(u32) = .empty,
    class_best_cost: std.ArrayListUnmanaged(u32) = .empty,

    pub fn init(allocator: std.mem.Allocator) SymbolicEGraph {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *SymbolicEGraph) void {
        self.parent.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.vreg_to_class.deinit(self.allocator);
        self.global_consts.deinit(self.allocator);
        self.class_best_node.deinit(self.allocator);
        self.class_best_cost.deinit(self.allocator);
    }

    pub fn reset(self: *SymbolicEGraph) void {
        self.parent.clearRetainingCapacity();
        self.nodes.clearRetainingCapacity();
        self.vreg_to_class.clearRetainingCapacity();
        self.class_best_node.clearRetainingCapacity();
        self.class_best_cost.clearRetainingCapacity();
    }

    fn find(self: *SymbolicEGraph, id: u32) u32 {
        var cur = id;
        while (self.parent.items[cur] != cur) {
            self.parent.items[cur] = self.parent.items[self.parent.items[cur]];
            cur = self.parent.items[cur];
        }
        return cur;
    }

    fn unionClasses(self: *SymbolicEGraph, a: u32, b: u32) bool {
        const ra = self.find(a);
        const rb = self.find(b);
        if (ra == rb) return false;
        self.parent.items[rb] = ra;
        return true;
    }

    fn addNode(self: *SymbolicEGraph, node_in: ENode) !u32 {
        var n = node_in;
        if (n.tag != .vreg_in and n.tag != .imm32 and n.tag != .imm64) {
            n.c0 = self.find(n.c0);
            n.c1 = self.find(n.c1);
        }
        for (self.nodes.items) |existing| {
            if (!existing.invalidated and existing.tag == n.tag and existing.c0 == n.c0 and existing.c1 == n.c1 and existing.val == n.val) {
                return self.find(existing.eclass);
            }
        }
        if (self.nodes.items.len >= MAX_ENODES or self.parent.items.len >= MAX_ECLASSES) {
            return error.EGraphCapacityExceeded;
        }
        const cid: u32 = @intCast(self.parent.items.len);
        try self.parent.append(self.allocator, cid);
        try self.class_best_node.append(self.allocator, @intCast(self.nodes.items.len));
        try self.class_best_cost.append(self.allocator, std.math.maxInt(u32));
        n.eclass = cid;
        try self.nodes.append(self.allocator, n);
        return cid;
    }

    fn internOperand(self: *SymbolicEGraph, op: IrOperand, is_64: bool) !?u32 {
        return switch (op) {
            .vreg => |vr| blk: {
                if (self.vreg_to_class.get(vr)) |cid| {
                    break :blk self.find(cid);
                }
                const cid = try self.addNode(.{ .tag = .vreg_in, .val = vr });
                if (self.global_consts.get(vr)) |cnode| {
                    const c_val: u64 = if (is_64 and cnode.tag == .imm32)
                        @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(cnode.val))))))
                    else if (!is_64 and cnode.tag == .imm64)
                        @as(u32, @truncate(cnode.val))
                    else
                        cnode.val;
                    const c_cid = try self.addNode(.{ .tag = if (is_64) .imm64 else .imm32, .val = c_val });
                    _ = self.unionClasses(c_cid, cid);
                }
                const root = self.find(cid);
                try self.vreg_to_class.put(self.allocator, vr, root);
                break :blk root;
            },
            .imm_i32 => |v| blk: {
                const bits: u64 = if (is_64) @bitCast(@as(i64, v)) else @as(u32, @bitCast(v));
                break :blk try self.addNode(.{ .tag = if (is_64) .imm64 else .imm32, .val = bits });
            },
            .imm_i64 => |v| try self.addNode(.{ .tag = .imm64, .val = @bitCast(v) }),
            else => null,
        };
    }

    fn getConstInClass(self: *SymbolicEGraph, cid: u32, want_64: bool) ?u64 {
        const root = self.find(cid);
        const want_tag: ENodeTag = if (want_64) .imm64 else .imm32;
        for (self.nodes.items) |n| {
            if (n.tag == want_tag and self.find(n.eclass) == root) {
                return n.val;
            }
        }
        return null;
    }

    fn saturate(self: *SymbolicEGraph, budget: u16) !void {
        const max_n = @min(@as(usize, budget), MAX_ENODES);
        var iter: usize = 0;
        while (iter < MAX_SAT_ITERS) : (iter += 1) {
            var changed = false;
            const snapshot_len = self.nodes.items.len;
            for (0..snapshot_len) |ni| {
                if (self.nodes.items.len >= max_n) break;
                const n = self.nodes.items[ni];
                if (try self.applyRulesToNode(n)) changed = true;
            }
            if (!changed) break;
        }
        self.extractBestCosts();
    }

    fn unionConst(self: *SymbolicEGraph, ec: u32, is_64: bool, raw_val: u64) !bool {
        const val: u64 = if (is_64) raw_val else @as(u32, @truncate(raw_val));
        const c = try self.addNode(.{ .tag = if (is_64) .imm64 else .imm32, .val = val });
        return self.unionClasses(ec, c);
    }

    fn unionBinaryImm(self: *SymbolicEGraph, ec: u32, tag: ENodeTag, lhs: u32, imm: u64, is_64: bool) !bool {
        const val: u64 = if (is_64) imm else @as(u32, @truncate(imm));
        const rhs = try self.addNode(.{ .tag = if (is_64) .imm64 else .imm32, .val = val });
        const node = try self.addNode(.{ .tag = tag, .c0 = lhs, .c1 = rhs });
        return self.unionClasses(ec, node);
    }

    fn applyRulesToNode(self: *SymbolicEGraph, n: ENode) !bool {
        var changed = false;
        const ec = self.find(n.eclass);
        const is_64 = isTag64(n.tag);
        const all_ones: u64 = if (is_64) 0xFFFF_FFFF_FFFF_FFFF else 0xFFFF_FFFF;
        const c0_opt = self.getConstInClass(n.c0, is_64);
        const c1_opt = self.getConstInClass(n.c1, is_64);

        switch (n.tag) {
            .i32_mul, .i64_mul => {
                const shl_tag: ENodeTag = if (is_64) .i64_shl else .i32_shl;
                if (c0_opt != null and c1_opt != null) {
                    if (try self.unionConst(ec, is_64, c0_opt.? *% c1_opt.?)) changed = true;
                }
                inline for (.{ .{ c1_opt, n.c0 }, .{ c0_opt, n.c1 } }) |pair| {
                    if (pair[0]) |c_val| {
                        const cv = if (is_64) c_val else @as(u32, @truncate(c_val));
                        if (cv == 0) {
                            if (try self.unionConst(ec, is_64, 0)) changed = true;
                        } else if (cv == 1) {
                            if (self.unionClasses(ec, pair[1])) changed = true;
                        } else if (isPowerOfTwo(cv, is_64)) |shift| {
                            if (try self.unionBinaryImm(ec, shl_tag, pair[1], shift, is_64)) changed = true;
                        }
                    }
                }
            },
            .i32_div_u, .i64_div_u => {
                const shr_tag: ENodeTag = if (is_64) .i64_shr_u else .i32_shr_u;
                if (c1_opt) |c1_raw| {
                    const c1 = if (is_64) c1_raw else @as(u32, @truncate(c1_raw));
                    if (c1 != 0) {
                        if (c0_opt) |c0_raw| {
                            const c0 = if (is_64) c0_raw else @as(u32, @truncate(c0_raw));
                            if (try self.unionConst(ec, is_64, c0 / c1)) changed = true;
                        }
                    }
                    if (c1 == 1) {
                        if (self.unionClasses(ec, n.c0)) changed = true;
                    } else if (isPowerOfTwo(c1, is_64)) |shift| {
                        if (try self.unionBinaryImm(ec, shr_tag, n.c0, shift, is_64)) changed = true;
                    }
                }
            },
            .i32_rem_u, .i64_rem_u => {
                const and_tag: ENodeTag = if (is_64) .i64_and else .i32_and;
                if (c1_opt) |c1_raw| {
                    const c1 = if (is_64) c1_raw else @as(u32, @truncate(c1_raw));
                    if (c1 != 0) {
                        if (c0_opt) |c0_raw| {
                            const c0 = if (is_64) c0_raw else @as(u32, @truncate(c0_raw));
                            if (try self.unionConst(ec, is_64, c0 % c1)) changed = true;
                        }
                    }
                    if (c1 == 1) {
                        if (try self.unionConst(ec, is_64, 0)) changed = true;
                    } else if (isPowerOfTwo(c1, is_64)) |_| {
                        if (try self.unionBinaryImm(ec, and_tag, n.c0, c1 - 1, is_64)) changed = true;
                    }
                }
            },
            .i32_add, .i64_add => {
                if (c0_opt != null and c1_opt != null) {
                    if (try self.unionConst(ec, is_64, c0_opt.? +% c1_opt.?)) changed = true;
                }
                if (c1_opt) |c1| if (c1 == 0 and self.unionClasses(ec, n.c0)) {
                    changed = true;
                };
                if (c0_opt) |c0| if (c0 == 0 and self.unionClasses(ec, n.c1)) {
                    changed = true;
                };
            },
            .i32_sub, .i64_sub => {
                if (self.find(n.c0) == self.find(n.c1)) {
                    if (try self.unionConst(ec, is_64, 0)) changed = true;
                } else if (c1_opt) |c1| {
                    if (c1 == 0 and self.unionClasses(ec, n.c0)) changed = true;
                    if (c0_opt) |c0| {
                        if (try self.unionConst(ec, is_64, c0 -% c1)) changed = true;
                    }
                }
            },
            .i32_xor, .i64_xor => {
                if (self.find(n.c0) == self.find(n.c1)) {
                    if (try self.unionConst(ec, is_64, 0)) changed = true;
                } else if (c1_opt) |c1| {
                    if (c1 == 0 and self.unionClasses(ec, n.c0)) changed = true;
                    if (c0_opt) |c0| {
                        if (try self.unionConst(ec, is_64, c0 ^ c1)) changed = true;
                    }
                } else if (c0_opt) |c0| {
                    if (c0 == 0 and self.unionClasses(ec, n.c1)) changed = true;
                }
            },
            .i32_and, .i64_and => {
                if (self.find(n.c0) == self.find(n.c1)) {
                    if (self.unionClasses(ec, n.c0)) changed = true;
                } else if (c1_opt) |c1_raw| {
                    const c1 = if (is_64) c1_raw else @as(u32, @truncate(c1_raw));
                    if (c1 == 0) {
                        if (try self.unionConst(ec, is_64, 0)) changed = true;
                    } else if (c1 == all_ones) {
                        if (self.unionClasses(ec, n.c0)) changed = true;
                    }
                    if (c0_opt) |c0| {
                        if (try self.unionConst(ec, is_64, c0 & c1)) changed = true;
                    }
                }
            },
            .i32_or, .i64_or => {
                if (self.find(n.c0) == self.find(n.c1)) {
                    if (self.unionClasses(ec, n.c0)) changed = true;
                } else if (c1_opt) |c1| {
                    if (c1 == 0 and self.unionClasses(ec, n.c0)) changed = true;
                    if (c0_opt) |c0| {
                        if (try self.unionConst(ec, is_64, c0 | c1)) changed = true;
                    }
                } else if (c0_opt) |c0| {
                    if (c0 == 0 and self.unionClasses(ec, n.c1)) changed = true;
                }
            },
            .i32_shl, .i32_shr_u, .i32_shr_s, .i32_rotl, .i32_rotr, .i64_shl, .i64_shr_u, .i64_shr_s, .i64_rotl, .i64_rotr => {
                if (c1_opt) |c1| {
                    const mask: u64 = if (is_64) 63 else 31;
                    if ((c1 & mask) == 0 and self.unionClasses(ec, n.c0)) changed = true;
                    if (c0_opt) |c0| {
                        const res: u64 = foldShiftRot(n.tag, c0, c1, is_64);
                        if (try self.unionConst(ec, is_64, res)) changed = true;
                    }
                }
            },
            else => {},
        }
        return changed;
    }

    fn extractBestCosts(self: *SymbolicEGraph) void {
        @memset(self.class_best_cost.items, std.math.maxInt(u32));
        for (self.nodes.items, 0..) |n, idx| {
            if (n.invalidated) continue;
            if (n.tag != .vreg_in and n.tag != .imm32 and n.tag != .imm64) {
                const is_64 = isTag64(n.tag);
                if (self.resolveClassOperand(n.c0, is_64) == null or self.resolveClassOperand(n.c1, is_64) == null) {
                    continue;
                }
            }
            const root = self.find(n.eclass);
            const cost: u32 = switch (n.tag) {
                .vreg_in, .imm32, .imm64 => 0,
                .i32_div_u, .i32_rem_u, .i64_div_u, .i64_rem_u => 18,
                .i32_mul, .i64_mul => 4,
                else => 1,
            };
            if (cost < self.class_best_cost.items[root]) {
                self.class_best_cost.items[root] = cost;
                self.class_best_node.items[root] = @intCast(idx);
            }
        }
    }

    fn invalidateVregNodes(self: *SymbolicEGraph, vreg: u16) void {
        for (self.nodes.items) |*n| {
            if (n.tag == .vreg_in and n.val == vreg) {
                n.invalidated = true;
            }
        }
        _ = self.vreg_to_class.remove(vreg);
    }

    fn collectGlobalSingleDefConstants(self: *SymbolicEGraph, cfg: *const ControlFlowGraph) !void {
        self.global_consts.clearRetainingCapacity();
        var def_counts = std.AutoHashMapUnmanaged(u16, u32).empty;
        defer def_counts.deinit(self.allocator);

        for (cfg.blocks.items) |bb| {
            for (bb.instructions.items) |instr| {
                if (instr.dst == .vreg) {
                    const prev = def_counts.get(instr.dst.vreg) orelse 0;
                    try def_counts.put(self.allocator, instr.dst.vreg, prev + 1);
                }
            }
        }

        for (cfg.blocks.items) |bb| {
            for (bb.instructions.items) |instr| {
                if (instr.dst != .vreg) continue;
                const vr = instr.dst.vreg;
                if ((def_counts.get(vr) orelse 0) != 1) continue;
                if (instr.op == .const_i32) {
                    const val32: u32 = if (instr.src1 == .imm_i32)
                        @bitCast(instr.src1.imm_i32)
                    else
                        @truncate(instr.extra);
                    try self.global_consts.put(self.allocator, vr, .{ .tag = .imm32, .val = val32 });
                } else if (instr.op == .const_i64) {
                    const val64: u64 = if (instr.src1 == .imm_i64)
                        @bitCast(instr.src1.imm_i64)
                    else if (instr.src1 == .imm_i32)
                        @bitCast(@as(i64, instr.src1.imm_i32))
                    else
                        instr.extra;
                    try self.global_consts.put(self.allocator, vr, .{ .tag = .imm64, .val = val64 });
                }
            }
        }
    }

    /// Rewrites pure algebraic expressions inside a CFG using E-Graph equality saturation.
    pub fn optimizeCfg(self: *SymbolicEGraph, cfg: *ControlFlowGraph, sat_budget: u16) !EGraphStats {
        return self.optimizeCfgVerified(cfg, sat_budget, false);
    }

    /// Rewrites pure algebraic expressions and optionally checks block equivalence via Z3 with automatic rollback.
    pub fn optimizeCfgVerified(self: *SymbolicEGraph, cfg: *ControlFlowGraph, sat_budget: u16, verify_z3: bool) !EGraphStats {
        try self.collectGlobalSingleDefConstants(cfg);
        var stats = EGraphStats{};
        const z3_ready = if (verify_z3) z3_mod.FormalVerifierZ3.isZ3Available(self.allocator) else false;
        if (verify_z3) {
            stats.verification = if (z3_ready) .verified else .unverified_unavailable;
        }
        for (cfg.blocks.items) |*bb| {
            var backup = std.ArrayListUnmanaged(IrInstr).empty;
            defer backup.deinit(self.allocator);
            if (z3_ready) try backup.appendSlice(self.allocator, bb.instructions.items);

            const block_res = try self.optimizeBlock(bb, sat_budget);
            if (z3_ready and block_res.rewrites > 0) {
                if (try self.buildSmtSlicePair(backup.items, bb.instructions.items)) |pair| {
                    var c_before = pair.before;
                    defer c_before.deinit();
                    var c_after = pair.after;
                    defer c_after.deinit();

                    if (verifyWithZ3(self.allocator, &c_before, &c_after) catch false) {
                        stats.z3_verified_blocks += 1;
                    } else {
                        bb.instructions.clearRetainingCapacity();
                        try bb.instructions.appendSlice(backup.items);
                        stats.rollbacks += 1;
                        continue;
                    }
                } else {
                    bb.instructions.clearRetainingCapacity();
                    try bb.instructions.appendSlice(backup.items);
                    stats.rollbacks += 1;
                    continue;
                }
            }
            stats.rewrites_applied += block_res.rewrites;
            stats.cycles_saved += block_res.cycles_saved;
        }
        return stats;
    }

    fn buildSmtSlicePair(
        self: *const SymbolicEGraph,
        before_items: []const IrInstr,
        after_items: []const IrInstr,
    ) !?struct { before: ControlFlowGraph, after: ControlFlowGraph } {
        const allocator = self.allocator;
        var c_before = ControlFlowGraph.init(allocator);
        errdefer c_before.deinit();
        _ = try c_before.newBlock();

        var c_after = ControlFlowGraph.init(allocator);
        errdefer c_after.deinit();
        _ = try c_after.newBlock();

        var local_defs = std.AutoHashMapUnmanaged(u16, void).empty;
        defer local_defs.deinit(allocator);
        var injected_consts = std.AutoHashMapUnmanaged(u16, void).empty;
        defer injected_consts.deinit(allocator);

        for (before_items) |ins| {
            if (isTerminatorOp(ins.op)) break;
            if (!z3_mod.FormalVerifierZ3.isSupportedSmtOpcode(ins.op)) {
                c_before.deinit();
                c_after.deinit();
                return null;
            }
            inline for (.{ ins.src1, ins.src2 }) |op| {
                if (op == .vreg and !local_defs.contains(op.vreg) and !injected_consts.contains(op.vreg)) {
                    if (self.global_consts.get(op.vreg)) |gnode| {
                        const c_instr: IrInstr = if (gnode.tag == .imm32)
                            .{ .op = .const_i32, .dst = .{ .vreg = op.vreg }, .src1 = .{ .imm_i32 = @bitCast(@as(u32, @truncate(gnode.val))) } }
                        else
                            .{ .op = .const_i64, .dst = .{ .vreg = op.vreg }, .src1 = .{ .imm_i64 = @bitCast(gnode.val) } };
                        try c_before.blocks.items[0].instructions.append(c_instr);
                        try c_after.blocks.items[0].instructions.append(c_instr);
                        try injected_consts.put(allocator, op.vreg, {});
                    }
                }
            }
            if (ins.dst == .vreg) try local_defs.put(allocator, ins.dst.vreg, {});
            try c_before.blocks.items[0].instructions.append(ins);
        }
        var has_after_body = false;
        for (after_items) |ins| {
            if (isTerminatorOp(ins.op)) break;
            if (!z3_mod.FormalVerifierZ3.isSupportedSmtOpcode(ins.op)) {
                c_before.deinit();
                c_after.deinit();
                return null;
            }
            has_after_body = true;
            try c_after.blocks.items[0].instructions.append(ins);
        }
        if (!has_after_body) {
            c_before.deinit();
            c_after.deinit();
            return null;
        }
        return .{ .before = c_before, .after = c_after };
    }

    fn isTerminatorOp(op: IrOpcode) bool {
        return switch (op) {
            .branch_if, .jump, .ret, .unreachable_trap, .br_table => true,
            else => false,
        };
    }

    fn optimizeBlock(self: *SymbolicEGraph, bb: *BasicBlock, sat_budget: u16) !struct { rewrites: usize, cycles_saved: u32 } {
        self.reset();
        var rewrites: usize = 0;
        var cycles_saved: u32 = 0;

        for (bb.instructions.items) |*instr| {
            if (instr.dst != .vreg) continue;
            if (instr.op == .const_i32 or instr.op == .const_i64) {
                const is_64 = (instr.op == .const_i64);
                self.invalidateVregNodes(instr.dst.vreg);
                const c_val: u64 = if (is_64)
                    (if (instr.src1 == .imm_i64) @as(u64, @bitCast(instr.src1.imm_i64)) else if (instr.src1 == .imm_i32) @as(u64, @bitCast(@as(i64, instr.src1.imm_i32))) else instr.extra)
                else
                    (if (instr.src1 == .imm_i32) @as(u32, @bitCast(instr.src1.imm_i32)) else @as(u32, @truncate(instr.extra)));
                const c_cid = self.addNode(.{ .tag = if (is_64) .imm64 else .imm32, .val = c_val }) catch continue;
                if (self.addNode(.{ .tag = .vreg_in, .val = instr.dst.vreg })) |dst_cid| {
                    _ = self.unionClasses(c_cid, dst_cid);
                } else |_| {}
                try self.vreg_to_class.put(self.allocator, instr.dst.vreg, self.find(c_cid));
                continue;
            }
            if (instr.op == .mov) {
                const mov_is_64 = if (instr.src1 == .vreg)
                    (if (self.global_consts.get(instr.src1.vreg)) |gn| gn.tag == .imm64 else false)
                else
                    (instr.src1 == .imm_i64);
                const src_cid = (self.internOperand(instr.src1, mov_is_64) catch null) orelse {
                    self.invalidateVregNodes(instr.dst.vreg);
                    continue;
                };
                self.invalidateVregNodes(instr.dst.vreg);
                if (self.addNode(.{ .tag = .vreg_in, .val = instr.dst.vreg })) |dst_cid| {
                    _ = self.unionClasses(src_cid, dst_cid);
                } else |_| {}
                try self.vreg_to_class.put(self.allocator, instr.dst.vreg, self.find(src_cid));
                continue;
            }
            const tag = opcodeToTag(instr.op) orelse {
                self.invalidateVregNodes(instr.dst.vreg);
                continue;
            };
            const is_64 = isTag64(tag);
            const c0 = (self.internOperand(instr.src1, is_64) catch continue) orelse {
                self.invalidateVregNodes(instr.dst.vreg);
                continue;
            };
            const c1 = (self.internOperand(instr.src2, is_64) catch continue) orelse {
                self.invalidateVregNodes(instr.dst.vreg);
                continue;
            };

            const orig_cid = self.addNode(.{ .tag = tag, .c0 = c0, .c1 = c1 }) catch continue;
            self.saturate(sat_budget) catch continue;

            const root = self.find(orig_cid);
            const best_idx = self.class_best_node.items[root];
            const best_node = self.nodes.items[best_idx];
            const orig_cost: u32 = ng.opcodeLatency(instr.op);
            const best_cost = self.class_best_cost.items[root];

            if (best_cost < orig_cost) {
                if (try self.materializeRewrite(instr, best_node)) {
                    rewrites += 1;
                    cycles_saved += (orig_cost - best_cost);
                }
            }
            self.invalidateVregNodes(instr.dst.vreg);
            if (self.addNode(.{ .tag = .vreg_in, .val = instr.dst.vreg })) |dst_cid| {
                _ = self.unionClasses(root, dst_cid);
                try self.vreg_to_class.put(self.allocator, instr.dst.vreg, self.find(root));
            } else |_| {
                try self.vreg_to_class.put(self.allocator, instr.dst.vreg, root);
            }
        }
        return .{ .rewrites = rewrites, .cycles_saved = cycles_saved };
    }

    fn materializeRewrite(self: *SymbolicEGraph, instr: *IrInstr, best: ENode) !bool {
        switch (best.tag) {
            .imm32 => {
                instr.op = .const_i32;
                instr.src1 = .{ .imm_i32 = @bitCast(@as(u32, @truncate(best.val))) };
                instr.src2 = .none;
                return true;
            },
            .imm64 => {
                instr.op = .const_i64;
                instr.src1 = .{ .imm_i64 = @bitCast(best.val) };
                instr.src2 = .none;
                return true;
            },
            .vreg_in => {
                if (instr.dst == .vreg and instr.dst.vreg == @as(u16, @intCast(best.val))) {
                    instr.op = .nop;
                    instr.dst = .none;
                    instr.src1 = .none;
                    instr.src2 = .none;
                    return true;
                }
                instr.op = .mov;
                instr.src1 = .{ .vreg = @intCast(best.val) };
                instr.src2 = .none;
                return true;
            },
            else => {
                const new_op = tagToOpcode(best.tag);
                if (new_op == .nop) return false;
                const is_64 = isTag64(best.tag);
                const src0_op = self.resolveClassOperand(best.c0, is_64) orelse return false;
                const src1_op = self.resolveClassOperand(best.c1, is_64) orelse return false;
                instr.op = new_op;
                instr.src1 = src0_op;
                instr.src2 = src1_op;
                return true;
            },
        }
    }

    fn resolveClassOperand(self: *SymbolicEGraph, cid: u32, is_64: bool) ?IrOperand {
        const root = self.find(cid);
        for (self.nodes.items) |n| {
            if (!n.invalidated and n.tag == .vreg_in and self.find(n.eclass) == root) {
                return .{ .vreg = @intCast(n.val) };
            }
        }
        if (self.getConstInClass(root, is_64)) |cval| {
            return if (is_64) .{ .imm_i64 = @bitCast(cval) } else .{ .imm_i32 = @bitCast(@as(u32, @truncate(cval))) };
        }
        return null;
    }

    /// Formal SMT equivalence check via Z3 for acyclic single/multi-block CFG transformations.
    /// The production caller gates on solver readiness first, so a true
    /// result there is the solver's proof; on an ungated direct call the
    /// internal fallback prover may be the deciding party.
    pub fn verifyWithZ3(allocator: std.mem.Allocator, cfg_before: *const ControlFlowGraph, cfg_after: *const ControlFlowGraph) !bool {
        var verifier = z3_mod.FormalVerifierZ3.init(allocator);
        return (try verifier.proveEquivalence(cfg_before, cfg_after)).provedByAnyParty();
    }
};

fn isPowerOfTwo(val: u64, is_64: bool) ?u64 {
    const v = if (is_64) val else @as(u64, @as(u32, @truncate(val)));
    if (v == 0 or (v & (v - 1)) != 0) return null;
    return @ctz(v);
}

fn foldShiftRot(tag: ENodeTag, c0: u64, c1: u64, is_64: bool) u64 {
    if (!is_64) {
        const v: u32 = @truncate(c0);
        const sv: i32 = @bitCast(v);
        const sh: u5 = @truncate(c1);
        return switch (tag) {
            .i32_shl => v << sh,
            .i32_shr_u => v >> sh,
            .i32_shr_s => @as(u32, @bitCast(sv >> sh)),
            .i32_rotl => std.math.rotl(u32, v, sh),
            .i32_rotr => std.math.rotr(u32, v, sh),
            else => v,
        };
    }
    const sv: i64 = @bitCast(c0);
    const sh: u6 = @truncate(c1);
    return switch (tag) {
        .i64_shl => c0 << sh,
        .i64_shr_u => c0 >> sh,
        .i64_shr_s => @bitCast(sv >> sh),
        .i64_rotl => std.math.rotl(u64, c0, sh),
        .i64_rotr => std.math.rotr(u64, c0, sh),
        else => c0,
    };
}

const OP_TAG_TABLE = [_]struct { op: IrOpcode, tag: ENodeTag, emit: bool }{
    .{ .op = .i32_add, .tag = .i32_add, .emit = true },
    .{ .op = .i32_sub, .tag = .i32_sub, .emit = true },
    .{ .op = .i32_mul, .tag = .i32_mul, .emit = true },
    .{ .op = .i32_div_u, .tag = .i32_div_u, .emit = false },
    .{ .op = .i32_rem_u, .tag = .i32_rem_u, .emit = false },
    .{ .op = .i32_and, .tag = .i32_and, .emit = true },
    .{ .op = .i32_or, .tag = .i32_or, .emit = true },
    .{ .op = .i32_xor, .tag = .i32_xor, .emit = true },
    .{ .op = .i32_shl, .tag = .i32_shl, .emit = true },
    .{ .op = .i32_shr_u, .tag = .i32_shr_u, .emit = true },
    .{ .op = .i32_shr_s, .tag = .i32_shr_s, .emit = true },
    .{ .op = .i32_rotl, .tag = .i32_rotl, .emit = false },
    .{ .op = .i32_rotr, .tag = .i32_rotr, .emit = false },
    .{ .op = .i64_add, .tag = .i64_add, .emit = true },
    .{ .op = .i64_sub, .tag = .i64_sub, .emit = true },
    .{ .op = .i64_mul, .tag = .i64_mul, .emit = true },
    .{ .op = .i64_div_u, .tag = .i64_div_u, .emit = false },
    .{ .op = .i64_rem_u, .tag = .i64_rem_u, .emit = false },
    .{ .op = .i64_and, .tag = .i64_and, .emit = true },
    .{ .op = .i64_or, .tag = .i64_or, .emit = true },
    .{ .op = .i64_xor, .tag = .i64_xor, .emit = true },
    .{ .op = .i64_shl, .tag = .i64_shl, .emit = true },
    .{ .op = .i64_shr_u, .tag = .i64_shr_u, .emit = true },
    .{ .op = .i64_shr_s, .tag = .i64_shr_s, .emit = true },
    .{ .op = .i64_rotl, .tag = .i64_rotl, .emit = false },
    .{ .op = .i64_rotr, .tag = .i64_rotr, .emit = false },
};

fn opcodeToTag(op: IrOpcode) ?ENodeTag {
    inline for (OP_TAG_TABLE) |row| {
        if (op == row.op) return row.tag;
    }
    return null;
}

fn tagToOpcode(tag: ENodeTag) IrOpcode {
    inline for (OP_TAG_TABLE) |row| {
        if (row.emit and tag == row.tag) return row.op;
    }
    return .nop;
}

fn isTag64(tag: ENodeTag) bool {
    return switch (tag) {
        .imm64, .i64_add, .i64_sub, .i64_mul, .i64_div_u, .i64_rem_u, .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_u, .i64_shr_s, .i64_rotl, .i64_rotr => true,
        else => false,
    };
}
