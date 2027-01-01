const std = @import("std");
const jit = @import("../jit_impl.zig");
const module_pkg = @import("../module.zig");
const bce_dom = @import("bce_dom.zig");
const ControlFlowGraph = jit.ControlFlowGraph;
const CfgDomInfo = bce_dom.CfgDomInfo;

/// Declared lower-bound size of one linear memory in the module's memory index space
/// (imported memories first, followed by defined memories). WebAssembly linear memories
/// grow monotonically, so `min_bytes` is a sound compile-time bound across all instances
/// of the module and across any subsequent `memory.grow`.
pub const MemoryLimit = struct {
    min_bytes: u64,
    is_mem64: bool = false,
};

/// Collects declared minimum byte sizes for every linear memory in `mod`, using
/// `stack_buf` without heap allocation whenever the module has at most `stack_buf.len`
/// memories. Unknown or zero-minimum memories yield `min_bytes == 0` so static BCE never
/// elides checks on them.
pub fn collectDeclaredMemoryLimits(
    allocator: std.mem.Allocator,
    mod: *const module_pkg.Module,
    stack_buf: []MemoryLimit,
    heap_out: *?[]MemoryLimit,
) ![]const MemoryLimit {
    var imported_count: usize = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .memory) imported_count += 1;
    }
    const total = imported_count + mod.memories.len;
    if (total == 0) return &.{};

    const dest: []MemoryLimit = if (total <= stack_buf.len)
        stack_buf[0..total]
    else blk: {
        const buf = try allocator.alloc(MemoryLimit, total);
        heap_out.* = buf;
        break :blk buf;
    };

    var out_idx: usize = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .memory) {
            const lim = imp.desc.memory.limits;
            dest[out_idx] = .{
                .min_bytes = std.math.mul(u64, @as(u64, lim.min), 65536) catch 0,
                .is_mem64 = lim.is_64,
            };
            out_idx += 1;
        }
    }
    for (mod.memories) |mem| {
        const lim = mem.limits;
        dest[out_idx] = .{
            .min_bytes = std.math.mul(u64, @as(u64, lim.min), 65536) catch 0,
            .is_mem64 = lim.is_64,
        };
        out_idx += 1;
    }
    return dest;
}

pub fn eliminateRedundantBoundsChecks(allocator: std.mem.Allocator, cfg: *ControlFlowGraph) !usize {
    _ = allocator;
    var eliminated_count: usize = 0;
    const LocalMapping = struct { local_idx: u32, version: u32 };
    const Check = struct {
        is_local: bool,
        id: u32,
        version: u32,
        offset: u64,
        access_size: u8,
        mem_idx: u16,

        /// Single constructor binding every check key to the addressed memory index.
        fn fromInstr(
            instr: jit.IrInstr,
            access_size: u8,
            vreg_to_local: *const std.AutoHashMap(u16, LocalMapping),
            vreg_versions: *const std.AutoHashMap(u16, u32),
        ) @This() {
            const base_vreg = instr.src1.vreg;
            if (vreg_to_local.get(base_vreg)) |m| {
                return .{
                    .is_local = true,
                    .id = m.local_idx,
                    .version = m.version,
                    .offset = instr.extra,
                    .access_size = access_size,
                    .mem_idx = instr.mem_idx,
                };
            }
            return .{
                .is_local = false,
                .id = base_vreg,
                .version = vreg_versions.get(base_vreg) orelse 0,
                .offset = instr.extra,
                .access_size = access_size,
                .mem_idx = instr.mem_idx,
            };
        }
    };

    for (cfg.blocks.items) |block| {
        var checked_addresses = std.AutoHashMap(Check, usize).init(cfg.allocator);
        defer checked_addresses.deinit();
        var vreg_to_local = std.AutoHashMap(u16, LocalMapping).init(cfg.allocator);
        defer vreg_to_local.deinit();
        var local_versions = std.AutoHashMap(u32, u32).init(cfg.allocator);
        defer local_versions.deinit();
        var vreg_versions = std.AutoHashMap(u16, u32).init(cfg.allocator);
        defer vreg_versions.deinit();

        for (block.instructions.items, 0..) |instr, i| {
            if (instr.op == .load_local) {
                const loc = if (instr.src1 == .local) instr.src1.local else continue;
                const dst_vreg = if (instr.dst == .vreg) instr.dst.vreg else continue;
                try vreg_to_local.put(dst_vreg, .{ .local_idx = loc, .version = local_versions.get(loc) orelse 0 });
                try vreg_versions.put(dst_vreg, (vreg_versions.get(dst_vreg) orelse 0) + 1);
            } else if (instr.op == .store_local) {
                const loc = if (instr.dst == .local) instr.dst.local else continue;
                try local_versions.put(loc, (local_versions.get(loc) orelse 0) + 1);
            } else if (memAccessSize(instr.op)) |access_size| {
                if (instr.src1 == .vreg) {
                    const check_key = Check.fromInstr(instr, access_size, &vreg_to_local, &vreg_versions);
                    if (checked_addresses.contains(check_key)) {
                        block.instructions.items[i].skip_bounds_check = true;
                        eliminated_count += 1;
                    } else {
                        try checked_addresses.put(check_key, i);
                    }
                }
            }
            if (instr.op != .load_local and instr.dst == .vreg) {
                const dst_vr = instr.dst.vreg;
                _ = vreg_to_local.remove(dst_vr);
                try vreg_versions.put(dst_vr, (vreg_versions.get(dst_vr) orelse 0) + 1);
            }
        }
    }
    return eliminated_count;
}

fn memAccessSize(op: jit.IrOpcode) ?u8 {
    return switch (op) {
        .i32_load8_s, .i32_load8_u, .i64_load8_s, .i64_load8_u, .i32_store8, .i64_store8 => 1,
        .i32_load16_s, .i32_load16_u, .i64_load16_s, .i64_load16_u, .i32_store16, .i64_store16 => 2,
        .i32_load, .f32_load, .i64_load32_s, .i64_load32_u, .i32_store, .f32_store, .i64_store32 => 4,
        .i64_load, .f64_load, .i64_store, .f64_store => 8,
        else => null,
    };
}

const DefSite = struct {
    block_id: u32,
    instr_idx: usize,
};

pub fn eliminateBoundsChecksStatic(
    allocator: std.mem.Allocator,
    cfg: *ControlFlowGraph,
    memory_limits: []const MemoryLimit,
) !usize {
    _ = allocator;
    var count: usize = 0;
    if (cfg.is_mem64 or memory_limits.len == 0) return 0;

    var engine = RangeInferenceEngine.init(cfg.allocator);
    defer engine.deinit();
    try engine.analyzeGraph(cfg);

    for (cfg.blocks.items, 0..) |block, bi| {
        const block_id: u32 = @intCast(bi);
        if (engine.dom_info) |*di| {
            if (!di.reachable[block_id]) continue;
        }
        for (block.instructions.items, 0..) |*instr, idx| {
            const access_size = memAccessSize(instr.op) orelse continue;
            if (instr.mem_idx >= memory_limits.len) continue;
            const mem_limit = memory_limits[instr.mem_idx];
            if (mem_limit.is_mem64 or mem_limit.min_bytes == 0) continue;

            const base_val: i64 = switch (instr.src1) {
                .imm_i32 => |v| @as(i64, @as(u32, @bitCast(v))),
                .vreg => |vr| blk: {
                    const r = engine.getContextualRange(vr, block_id, idx, 0);
                    if (r.is_known and r.min >= 0 and r.max <= std.math.maxInt(u32)) break :blk r.max;
                    break :blk std.math.maxInt(i64);
                },
                else => std.math.maxInt(i64),
            };
            if (base_val >= 0 and base_val != std.math.maxInt(i64)) {
                const base_u64 = @as(u64, @intCast(base_val));
                const with_offset = std.math.add(u64, base_u64, instr.extra) catch continue;
                const end_addr = std.math.add(u64, with_offset, access_size) catch continue;
                if (end_addr <= mem_limit.min_bytes) {
                    instr.skip_bounds_check = true;
                    count += 1;
                }
            }
        }
    }
    return count;
}

pub const ValueRange = struct {
    min: i64 = std.math.minInt(i64),
    max: i64 = std.math.maxInt(i64),
    is_known: bool = false,
};

const EdgeBound = struct {
    target_block: u32,
    source_block: u32,
    cmp_idx: usize,
    vreg: u16,
    range: ValueRange,
};

pub const RangeInferenceEngine = struct {
    allocator: std.mem.Allocator,
    ranges: std.AutoHashMap(u16, ValueRange),
    redefined: std.AutoHashMap(u16, void),
    def_sites: std.AutoHashMap(u16, DefSite),
    loop_safe: std.AutoHashMap(u16, void),
    edge_bounds: std.ArrayListUnmanaged(EdgeBound) = .empty,
    cfg_ref: ?*const ControlFlowGraph = null,
    dom_info: ?CfgDomInfo = null,

    pub fn init(allocator: std.mem.Allocator) RangeInferenceEngine {
        return .{
            .allocator = allocator,
            .ranges = std.AutoHashMap(u16, ValueRange).init(allocator),
            .redefined = std.AutoHashMap(u16, void).init(allocator),
            .def_sites = std.AutoHashMap(u16, DefSite).init(allocator),
            .loop_safe = std.AutoHashMap(u16, void).init(allocator),
        };
    }

    pub fn deinit(self: *RangeInferenceEngine) void {
        self.ranges.deinit();
        self.redefined.deinit();
        self.def_sites.deinit();
        self.loop_safe.deinit();
        self.edge_bounds.deinit(self.allocator);
        if (self.dom_info) |*di| di.deinit();
    }

    pub fn getVregRange(self: *const RangeInferenceEngine, vreg: u16) ValueRange {
        if (self.redefined.contains(vreg)) return ValueRange{};
        return self.ranges.get(vreg) orelse ValueRange{};
    }

    fn defDominatesUse(self: *const RangeInferenceEngine, vr: u16, use_block: u32, use_idx: usize) bool {
        if (self.redefined.contains(vr)) return false;
        const def = self.def_sites.get(vr) orelse return false;
        if (def.block_id == use_block) return def.instr_idx < use_idx;
        const di = &(self.dom_info orelse return false);
        return di.blockDominates(def.block_id, use_block);
    }

    fn isSafeForBoundsElimination(self: *const RangeInferenceEngine, vr: u16, use_block: u32, use_idx: usize) bool {
        if (!self.defDominatesUse(vr, use_block, use_idx)) return false;
        if (self.loop_safe.contains(vr)) return true;
        const def = self.def_sites.get(vr) orelse return false;
        if (self.dom_info) |*di| {
            if (di.in_loop[def.block_id] or di.backedge_reachable[def.block_id]) return false;
        }
        return true;
    }

    fn intersectRange(a: ValueRange, b: ValueRange) ValueRange {
        if (!a.is_known) return b;
        if (!b.is_known) return a;
        const lo = @max(a.min, b.min);
        const hi = @min(a.max, b.max);
        if (lo > hi) return ValueRange{};
        return .{ .min = lo, .max = hi, .is_known = true };
    }

    fn getOperandGlobalRange(self: *const RangeInferenceEngine, op: jit.IrOperand, block_id: u32, idx: usize, allow_in_loop: bool) ValueRange {
        return switch (op) {
            .imm_i32 => |v| .{ .min = v, .max = v, .is_known = true },
            .vreg => |vr| blk: {
                if (!self.defDominatesUse(vr, block_id, idx)) break :blk ValueRange{};
                if (allow_in_loop) {
                    if (!self.isSafeForBoundsElimination(vr, block_id, idx)) break :blk ValueRange{};
                }
                break :blk self.getVregRange(vr);
            },
            else => ValueRange{},
        };
    }

    fn getOperandU32Range(self: *const RangeInferenceEngine, op: jit.IrOperand, block_id: u32, idx: usize) ValueRange {
        return switch (op) {
            .imm_i32 => |v| blk: {
                const uval: i64 = @as(u32, @bitCast(v));
                break :blk .{ .min = uval, .max = uval, .is_known = true };
            },
            .vreg => |vr| blk: {
                if (!self.isSafeForBoundsElimination(vr, block_id, idx)) break :blk ValueRange{};
                const r = self.getVregRange(vr);
                if (!r.is_known or r.min < 0 or r.max > std.math.maxInt(u32)) break :blk ValueRange{};
                break :blk r;
            },
            else => ValueRange{},
        };
    }

    fn evalArithRange(op: jit.IrOpcode, r1: ValueRange, r2: ValueRange) ValueRange {
        if (!r1.is_known or !r2.is_known) return ValueRange{};
        switch (op) {
            .i32_add => {
                if (r1.min < 0 or r2.min < 0) return ValueRange{};
                const smin = std.math.add(i64, r1.min, r2.min) catch return ValueRange{};
                const smax = std.math.add(i64, r1.max, r2.max) catch return ValueRange{};
                if (smax <= std.math.maxInt(u32)) return .{ .min = smin, .max = smax, .is_known = true };
            },
            .i32_mul => {
                if (r1.min < 0 or r2.min < 0) return ValueRange{};
                const pmin = std.math.mul(i64, r1.min, r2.min) catch return ValueRange{};
                const pmax = std.math.mul(i64, r1.max, r2.max) catch return ValueRange{};
                if (pmax <= std.math.maxInt(u32)) return .{ .min = pmin, .max = pmax, .is_known = true };
            },
            .i32_shl => {
                if (r1.min < 0 or r2.min != r2.max or r2.min < 0) return ValueRange{};
                const sh: u5 = @intCast(@as(u32, @intCast(r2.min)) & 31);
                const smax = r1.max << sh;
                if (smax <= std.math.maxInt(u32)) return .{ .min = r1.min << sh, .max = smax, .is_known = true };
            },
            else => {},
        }
        return ValueRange{};
    }

    pub fn getContextualRange(self: *const RangeInferenceEngine, vr: u16, use_block: u32, use_idx: usize, depth: u8) ValueRange {
        if (!self.defDominatesUse(vr, use_block, use_idx)) return ValueRange{};
        var best = if (self.isSafeForBoundsElimination(vr, use_block, use_idx)) self.getVregRange(vr) else ValueRange{};

        if (self.dom_info) |*di| {
            for (self.edge_bounds.items) |eb| {
                if (eb.vreg == vr and di.blockDominates(eb.target_block, use_block) and self.defDominatesUse(vr, eb.source_block, eb.cmp_idx)) {
                    best = intersectRange(best, eb.range);
                }
            }
        }
        if (depth >= 8) return best;
        const cfg = self.cfg_ref orelse return best;
        const def = self.def_sites.get(vr) orelse return best;
        const instr = cfg.blocks.items[def.block_id].instructions.items[def.instr_idx];
        const r1 = self.getOperandContextualRange(instr.src1, def.block_id, def.instr_idx, depth + 1);
        const r2 = self.getOperandContextualRange(instr.src2, def.block_id, def.instr_idx, depth + 1);
        return intersectRange(best, evalArithRange(instr.op, r1, r2));
    }

    fn getOperandContextualRange(self: *const RangeInferenceEngine, op: jit.IrOperand, block_id: u32, idx: usize, depth: u8) ValueRange {
        return switch (op) {
            .imm_i32 => |v| .{ .min = v, .max = v, .is_known = true },
            .vreg => |vr| self.getContextualRange(vr, block_id, idx, depth),
            else => ValueRange{},
        };
    }

    pub fn analyzeGraph(self: *RangeInferenceEngine, cfg: *ControlFlowGraph) !void {
        self.ranges.clearRetainingCapacity();
        self.redefined.clearRetainingCapacity();
        self.def_sites.clearRetainingCapacity();
        self.loop_safe.clearRetainingCapacity();
        self.edge_bounds.clearRetainingCapacity();
        self.cfg_ref = cfg;
        if (self.dom_info) |*di| {
            di.deinit();
            self.dom_info = null;
        }
        self.dom_info = try CfgDomInfo.init(self.allocator, cfg);
        const di = &self.dom_info.?;

        for (cfg.blocks.items, 0..) |block, bi| {
            for (block.instructions.items, 0..) |instr, idx| {
                const dst_vreg = switch (instr.dst) {
                    .vreg => |vr| vr,
                    else => continue,
                };
                if (self.def_sites.contains(dst_vreg)) {
                    try self.redefined.put(dst_vreg, {});
                } else {
                    try self.def_sites.put(dst_vreg, .{ .block_id = @intCast(bi), .instr_idx = idx });
                }
            }
        }

        try self.inferRpoPass(cfg, di);
        try self.analyzeInductionLoops(cfg, di);
        try self.inferRpoPass(cfg, di);
        try self.collectBranchGuards(cfg, di);
    }

    fn isNonLoopPhiArgValid(self: *const RangeInferenceEngine, op: jit.IrOperand, block_id: u32, idx: usize, block: jit.BasicBlock, di: *const CfgDomInfo) bool {
        const vr = switch (op) {
            .vreg => |v| v,
            else => return false,
        };
        if (self.redefined.contains(vr)) return false;
        const d = self.def_sites.get(vr) orelse return false;
        if (di.in_loop[d.block_id] or di.backedge_reachable[d.block_id]) return false;
        if (d.block_id == block_id) return d.instr_idx < idx;
        for (block.predecessors.items) |p| {
            if (di.blockDominates(d.block_id, p)) return true;
        }
        return di.blockDominates(d.block_id, block_id);
    }

    fn inferRpoPass(self: *RangeInferenceEngine, cfg: *const ControlFlowGraph, di: *const CfgDomInfo) !void {
        for (di.rpo.items) |block_id| {
            const in_loop = di.in_loop[block_id] or di.backedge_reachable[block_id];
            const block = cfg.blocks.items[block_id];
            for (block.instructions.items, 0..) |instr, idx| {
                const dst_vreg = switch (instr.dst) {
                    .vreg => |vr| vr,
                    else => continue,
                };
                if (self.redefined.contains(dst_vreg)) continue;

                switch (instr.op) {
                    .const_i32 => {
                        const val: i64 = if (instr.src1 == .imm_i32) instr.src1.imm_i32 else continue;
                        try self.ranges.put(dst_vreg, .{ .min = val, .max = val, .is_known = true });
                        try self.loop_safe.put(dst_vreg, {});
                    },
                    .const_i64 => {
                        const val: i64 = if (instr.src1 == .imm_i64) instr.src1.imm_i64 else continue;
                        try self.ranges.put(dst_vreg, .{ .min = val, .max = val, .is_known = true });
                        try self.loop_safe.put(dst_vreg, {});
                    },
                    .mov => {
                        const r = self.getOperandGlobalRange(instr.src1, block_id, idx, true);
                        if (r.is_known) {
                            try self.ranges.put(dst_vreg, r);
                            try self.loop_safe.put(dst_vreg, {});
                        }
                    },
                    .i32_add, .i32_mul, .i32_shl => {
                        const v1 = self.getOperandGlobalRange(instr.src1, block_id, idx, true);
                        const v2 = self.getOperandGlobalRange(instr.src2, block_id, idx, true);
                        const r = evalArithRange(instr.op, v1, v2);
                        if (r.is_known and (instr.op != .i32_add or r.max <= std.math.maxInt(i32))) {
                            try self.ranges.put(dst_vreg, r);
                            try self.loop_safe.put(dst_vreg, {});
                        }
                    },
                    .i32_and => {
                        const r1 = self.getOperandGlobalRange(instr.src1, block_id, idx, true);
                        const r2 = self.getOperandGlobalRange(instr.src2, block_id, idx, true);
                        if (r1.is_known and r1.min >= 0 and r2.is_known and r2.min >= 0) {
                            try self.ranges.put(dst_vreg, .{ .min = 0, .max = @min(r1.max, r2.max), .is_known = true });
                            try self.loop_safe.put(dst_vreg, {});
                        } else if (r2.is_known and r2.min >= 0 and r2.max <= std.math.maxInt(i32)) {
                            try self.ranges.put(dst_vreg, .{ .min = 0, .max = r2.max, .is_known = true });
                            try self.loop_safe.put(dst_vreg, {});
                        } else if (r1.is_known and r1.min >= 0 and r1.max <= std.math.maxInt(i32)) {
                            try self.ranges.put(dst_vreg, .{ .min = 0, .max = r1.max, .is_known = true });
                            try self.loop_safe.put(dst_vreg, {});
                        }
                    },
                    .i32_rem_u => {
                        const d = self.getOperandU32Range(instr.src2, block_id, idx);
                        if (d.is_known and d.min > 0 and d.max <= std.math.maxInt(u32)) {
                            try self.ranges.put(dst_vreg, .{ .min = 0, .max = d.max - 1, .is_known = true });
                            try self.loop_safe.put(dst_vreg, {});
                        }
                    },
                    .i32_clz => {
                        try self.ranges.put(dst_vreg, .{ .min = 0, .max = 32, .is_known = true });
                        try self.loop_safe.put(dst_vreg, {});
                    },
                    .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u, .i32_eqz => {
                        try self.ranges.put(dst_vreg, .{ .min = 0, .max = 1, .is_known = true });
                        try self.loop_safe.put(dst_vreg, {});
                    },
                    .phi => {
                        if (in_loop) continue;
                        if (self.isNonLoopPhiArgValid(instr.src1, block_id, idx, block, di) and self.isNonLoopPhiArgValid(instr.src2, block_id, idx, block, di)) {
                            const v1 = self.getVregRange(instr.src1.vreg);
                            const v2 = self.getVregRange(instr.src2.vreg);
                            if (v1.is_known and v2.is_known) {
                                try self.ranges.put(dst_vreg, .{ .min = @min(v1.min, v2.min), .max = @max(v1.max, v2.max), .is_known = true });
                            }
                        }
                    },
                    else => {},
                }
            }
        }
    }

    const CmpGuard = struct {
        target_vr: u16,
        limit_op: jit.IrOperand,
        is_signed: bool,
        inclusive: bool,
    };

    fn extractCmpGuard(op: jit.IrOpcode, lhs: jit.IrOperand, rhs: jit.IrOperand, want_true: bool) ?CmpGuard {
        const Case = struct { signed: bool, inclusive: bool, swap: bool };
        const matched: ?Case = switch (op) {
            .i32_lt_u => if (want_true) .{ .signed = false, .inclusive = false, .swap = false } else null,
            .i32_le_u => if (want_true) .{ .signed = false, .inclusive = true, .swap = false } else null,
            .i32_gt_u => if (want_true) .{ .signed = false, .inclusive = false, .swap = true } else .{ .signed = false, .inclusive = true, .swap = false },
            .i32_ge_u => if (want_true) .{ .signed = false, .inclusive = true, .swap = true } else .{ .signed = false, .inclusive = false, .swap = false },
            .i32_lt_s => if (want_true) .{ .signed = true, .inclusive = false, .swap = false } else null,
            .i32_le_s => if (want_true) .{ .signed = true, .inclusive = true, .swap = false } else null,
            .i32_gt_s => if (want_true) .{ .signed = true, .inclusive = false, .swap = true } else .{ .signed = true, .inclusive = true, .swap = false },
            .i32_ge_s => if (want_true) .{ .signed = true, .inclusive = true, .swap = true } else .{ .signed = true, .inclusive = false, .swap = false },
            else => null,
        };
        const m = matched orelse return null;
        const target = if (m.swap) rhs else lhs;
        if (target != .vreg) return null;
        return .{ .target_vr = target.vreg, .limit_op = if (m.swap) lhs else rhs, .is_signed = m.signed, .inclusive = m.inclusive };
    }

    fn extractLowerCmpGuard(op: jit.IrOpcode, lhs: jit.IrOperand, rhs: jit.IrOperand, want_true: bool) ?CmpGuard {
        const inc: ?bool = switch (op) {
            .i32_ge_s => if (want_true) true else null,
            .i32_gt_s => if (want_true) false else null,
            .i32_lt_s => if (!want_true) true else null,
            .i32_le_s => if (!want_true) false else null,
            else => null,
        };
        if (inc == null or lhs != .vreg) return null;
        return .{ .target_vr = lhs.vreg, .limit_op = rhs, .is_signed = true, .inclusive = inc.? };
    }

    fn resolveBranchCmp(self: *const RangeInferenceEngine, cfg: *const ControlFlowGraph, block_id: u32, branch_idx: usize, cond_op: jit.IrOperand, invert: bool) ?struct { def: DefSite, instr: jit.IrInstr, want_true_on_taken: bool } {
        if (cond_op != .vreg) return null;
        var cur_vr = cond_op.vreg;
        var flipped = invert;
        var use_blk = block_id;
        var use_idx = branch_idx;
        var steps: u8 = 0;
        while (steps < 4) : (steps += 1) {
            if (!self.defDominatesUse(cur_vr, use_blk, use_idx)) return null;
            const def = self.def_sites.get(cur_vr) orelse return null;
            const instr = cfg.blocks.items[def.block_id].instructions.items[def.instr_idx];
            if (instr.op == .i32_eqz and instr.src1 == .vreg) {
                cur_vr = instr.src1.vreg;
                flipped = !flipped;
                use_blk = def.block_id;
                use_idx = def.instr_idx;
                continue;
            }
            return .{ .def = def, .instr = instr, .want_true_on_taken = !flipped };
        }
        return null;
    }

    fn resolveLimitBound(self: *const RangeInferenceEngine, limit_op: jit.IrOperand, block_id: u32, idx: usize, is_signed: bool) ?ValueRange {
        return switch (limit_op) {
            .imm_i32 => |v| .{ .min = if (is_signed) @as(i64, v) else @as(i64, @as(u32, @bitCast(v))), .max = if (is_signed) @as(i64, v) else @as(i64, @as(u32, @bitCast(v))), .is_known = true },
            .vreg => |vr| blk: {
                if (!self.isSafeForBoundsElimination(vr, block_id, idx)) break :blk null;
                const r = self.getVregRange(vr);
                if (!r.is_known or (!is_signed and (r.min < 0 or r.max > std.math.maxInt(u32))) or (is_signed and r.max > std.math.maxInt(i32))) break :blk null;
                break :blk r;
            },
            else => null,
        };
    }

    fn tryProveInductiveRange(self: *const RangeInferenceEngine, cfg: *const ControlFlowGraph, guard_blk: u32, want_taken: bool, allow_next: bool, iv: u16, next_vr: u16, init_r: ValueRange, step_max: i64) ?ValueRange {
        const bb = &cfg.blocks.items[guard_blk];
        if (bb.instructions.items.len == 0) return null;
        const br_idx = bb.instructions.items.len - 1;
        const br = bb.instructions.items[br_idx];
        if (br.op != .branch_if) return null;
        const cmp_info = self.resolveBranchCmp(cfg, guard_blk, br_idx, br.src1, br.invert_cond) orelse return null;
        const uc = extractCmpGuard(cmp_info.instr.op, cmp_info.instr.src1, cmp_info.instr.src2, if (want_taken) cmp_info.want_true_on_taken else !cmp_info.want_true_on_taken) orelse return null;
        if (uc.target_vr != iv and (!allow_next or uc.target_vr != next_vr)) return null;
        const lim_r = self.resolveLimitBound(uc.limit_op, cmp_info.def.block_id, cmp_info.def.instr_idx, uc.is_signed) orelse return null;
        const upper = if (uc.inclusive) lim_r.max else lim_r.max - 1;
        const type_max: i64 = if (uc.is_signed) std.math.maxInt(i32) else std.math.maxInt(u32);
        const max_iv = if (uc.target_vr == next_vr) @max(init_r.max, upper) else @max(init_r.max, upper + step_max);
        if (upper < 0 or max_iv > type_max or (max_iv + step_max) > type_max) return null;
        return .{ .min = init_r.min, .max = max_iv, .is_known = true };
    }

    fn analyzeInductionLoops(self: *RangeInferenceEngine, cfg: *const ControlFlowGraph, di: *const CfgDomInfo) !void {
        const n = cfg.blocks.items.len;
        for (cfg.blocks.items, 0..) |header_bb, hi| {
            const h_id: u32 = @intCast(hi);
            if (!di.reachable[h_id] or !di.in_loop[h_id]) continue;
            var backedge_src: ?u32 = null;
            var backedge_count: usize = 0;
            var outside_count: usize = 0;
            for (header_bb.predecessors.items) |p| {
                if (p < n and di.reachable[p]) {
                    if (di.blockDominates(h_id, p)) {
                        backedge_src = p;
                        backedge_count += 1;
                    } else outside_count += 1;
                }
            }
            if (backedge_count != 1 or outside_count == 0) continue;
            const latch_id = backedge_src.?;

            for (header_bb.instructions.items, 0..) |phi_instr, phi_idx| {
                if (phi_instr.op != .phi or phi_instr.dst != .vreg or phi_instr.src1 != .vreg or phi_instr.src2 != .vreg) continue;
                const iv = phi_instr.dst.vreg;
                if (self.redefined.contains(iv)) continue;
                const d1 = self.def_sites.get(phi_instr.src1.vreg) orelse continue;
                const d2 = self.def_sites.get(phi_instr.src2.vreg) orelse continue;
                const s1_in = di.blockDominates(h_id, d1.block_id);
                if (s1_in == di.blockDominates(h_id, d2.block_id)) continue;
                const init_vr = if (s1_in) phi_instr.src2.vreg else phi_instr.src1.vreg;
                const next_vr = if (s1_in) phi_instr.src1.vreg else phi_instr.src2.vreg;
                const next_def = if (s1_in) d1 else d2;
                if (!self.isSafeForBoundsElimination(init_vr, h_id, phi_idx) or self.redefined.contains(next_vr)) continue;
                const init_r = self.getVregRange(init_vr);
                if (!init_r.is_known or init_r.min < 0 or init_r.max > std.math.maxInt(i32)) continue;
                const next_instr = cfg.blocks.items[next_def.block_id].instructions.items[next_def.instr_idx];
                if (next_instr.op != .i32_add) continue;
                const step_op = if (next_instr.src1 == .vreg and next_instr.src1.vreg == iv) next_instr.src2 else if (next_instr.src2 == .vreg and next_instr.src2.vreg == iv) next_instr.src1 else continue;
                const step_r = self.getOperandGlobalRange(step_op, next_def.block_id, next_def.instr_idx, true);
                if (!step_r.is_known or step_r.min <= 0 or step_r.max > std.math.maxInt(i32)) continue;

                var proven: ?ValueRange = null;
                const latch_bb = &cfg.blocks.items[latch_id];
                if (latch_bb.instructions.items.len > 0) {
                    const br = latch_bb.instructions.items[latch_bb.instructions.items.len - 1];
                    if (br.op == .branch_if and @as(u32, @intCast(br.extra)) != latch_bb.successors[1]) {
                        const want_t = (@as(u32, @intCast(br.extra)) == h_id);
                        if (want_t or (latch_bb.successors[1] != null and latch_bb.successors[1].? == h_id)) {
                            proven = self.tryProveInductiveRange(cfg, latch_id, want_t, true, iv, next_vr, init_r, step_r.max);
                        }
                    }
                }
                if (proven == null and header_bb.instructions.items.len > 0) {
                    const br = header_bb.instructions.items[header_bb.instructions.items.len - 1];
                    if (br.op == .branch_if and @as(u32, @intCast(br.extra)) != header_bb.successors[1]) {
                        const on_t = (@as(u32, @intCast(br.extra)) < n and di.blockDominates(@intCast(br.extra), latch_id));
                        const on_f = (header_bb.successors[1] != null and header_bb.successors[1].? < n and di.blockDominates(header_bb.successors[1].?, latch_id));
                        if (on_t != on_f) proven = self.tryProveInductiveRange(cfg, h_id, on_t, false, iv, next_vr, init_r, step_r.max);
                    }
                }
                if (proven) |irange| {
                    try self.ranges.put(iv, irange);
                    try self.loop_safe.put(iv, {});
                }
            }
        }
    }

    fn collectBranchGuards(self: *RangeInferenceEngine, cfg: *const ControlFlowGraph, di: *const CfgDomInfo) !void {
        const n = cfg.blocks.items.len;
        for (cfg.blocks.items, 0..) |bb, bi| {
            const b_id: u32 = @intCast(bi);
            if (!di.reachable[b_id] or bb.instructions.items.len == 0) continue;
            const br_idx = bb.instructions.items.len - 1;
            const br = bb.instructions.items[br_idx];
            if (br.op != .branch_if) continue;
            const taken_tgt: u32 = @intCast(br.extra);
            const fall_tgt = bb.successors[1];
            if (taken_tgt >= n or taken_tgt == fall_tgt) continue;
            const cmp_info = self.resolveBranchCmp(cfg, b_id, br_idx, br.src1, br.invert_cond) orelse continue;

            for ([_]struct { tgt: ?u32, want_true: bool }{ .{ .tgt = taken_tgt, .want_true = cmp_info.want_true_on_taken }, .{ .tgt = fall_tgt, .want_true = !cmp_info.want_true_on_taken } }) |edge| {
                const tgt = edge.tgt orelse continue;
                if (tgt >= n or tgt == b_id or cfg.blocks.items[tgt].predecessors.items.len != 1) continue;
                if (extractCmpGuard(cmp_info.instr.op, cmp_info.instr.src1, cmp_info.instr.src2, edge.want_true)) |uc| {
                    if (self.resolveLimitBound(uc.limit_op, cmp_info.def.block_id, cmp_info.def.instr_idx, uc.is_signed)) |lim_r| {
                        const upper = if (uc.inclusive) lim_r.max else lim_r.max - 1;
                        if (upper >= 0) try self.edge_bounds.append(self.allocator, .{ .target_block = tgt, .source_block = cmp_info.def.block_id, .cmp_idx = cmp_info.def.instr_idx, .vreg = uc.target_vr, .range = .{ .min = if (uc.is_signed) std.math.minInt(i64) else 0, .max = upper, .is_known = true } });
                    }
                }
                if (extractLowerCmpGuard(cmp_info.instr.op, cmp_info.instr.src1, cmp_info.instr.src2, edge.want_true)) |lc| {
                    if (self.resolveLimitBound(lc.limit_op, cmp_info.def.block_id, cmp_info.def.instr_idx, lc.is_signed)) |lim_r| {
                        try self.edge_bounds.append(self.allocator, .{ .target_block = tgt, .source_block = cmp_info.def.block_id, .cmp_idx = cmp_info.def.instr_idx, .vreg = lc.target_vr, .range = .{ .min = if (lc.inclusive) lim_r.min else lim_r.min + 1, .max = std.math.maxInt(i32), .is_known = true } });
                    }
                }
            }
        }
    }
};
