const std = @import("std");
const ir = @import("ir.zig");
const BlockingMutex = @import("../module.zig").BlockingMutex;

pub const PgoBranchCounter = struct {
    true_count: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    false_count: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn record(self: *PgoBranchCounter, taken_true: bool) void {
        if (taken_true) {
            _ = self.true_count.fetchAdd(1, .monotonic);
        } else {
            _ = self.false_count.fetchAdd(1, .monotonic);
        }
    }

    pub fn getTrueRatio(self: *const PgoBranchCounter) f64 {
        const t = self.true_count.load(.monotonic);
        const f = self.false_count.load(.monotonic);
        const total = t + f;
        if (total == 0) return 0.5;
        return @as(f64, @floatFromInt(t)) / @as(f64, @floatFromInt(total));
    }
};

pub const BranchKey = struct {
    func_idx: u32,
    block_id: u32,
};

pub const PcBranchKey = struct {
    func_idx: u32,
    wasm_pc: u32,
};

pub const PgoWeights = struct {
    true_weight: u32,
    false_weight: u32,
};

const FAST_PGO_SLOTS: usize = 512;

const FastPgoSlot = struct {
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    func_idx: u32 = 0,
    block_id: u32 = 0,
    wasm_pc: u32 = 0,
    blk_ptr: ?*PgoBranchCounter = null,
    pc_ptr: ?*PgoBranchCounter = null,
};

/// Profile-Guided Optimization (PGO) engine for ZYGOS JIT tier elevation.
pub const PgoProfiler = struct {
    allocator: std.mem.Allocator,
    counters: std.AutoHashMap(BranchKey, *PgoBranchCounter),
    pc_counters: std.AutoHashMap(PcBranchKey, *PgoBranchCounter),
    fast_slots: []FastPgoSlot,
    mutex: BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator) PgoProfiler {
        const slots: []FastPgoSlot = if (allocator.alloc(FastPgoSlot, FAST_PGO_SLOTS)) |s| blk: {
            for (s) |*item| item.* = .{};
            break :blk s;
        } else |_| &.{};
        return .{
            .allocator = allocator,
            .counters = std.AutoHashMap(BranchKey, *PgoBranchCounter).init(allocator),
            .pc_counters = std.AutoHashMap(PcBranchKey, *PgoBranchCounter).init(allocator),
            .fast_slots = slots,
            .mutex = .{},
        };
    }

    pub fn deinit(self: *PgoProfiler) void {
        self.mutex.lock();
        if (self.fast_slots.len > 0) {
            self.allocator.free(self.fast_slots);
            self.fast_slots = &.{};
        }
        freeCounterMap(self.allocator, &self.counters);
        freeCounterMap(self.allocator, &self.pc_counters);
        self.mutex.unlock();
    }

    fn freeCounterMap(allocator: std.mem.Allocator, map: anytype) void {
        var it = map.iterator();
        while (it.next()) |entry| {
            allocator.destroy(entry.value_ptr.*);
        }
        map.deinit();
    }

    fn recordKeyed(self: *PgoProfiler, map: anytype, key: anytype, taken_true: bool) !void {
        self.mutex.lock();
        const counter: *PgoBranchCounter = blk: {
            errdefer self.mutex.unlock();
            const gop = try map.getOrPut(key);
            if (!gop.found_existing) {
                errdefer _ = map.remove(key);
                const c = try self.allocator.create(PgoBranchCounter);
                c.* = PgoBranchCounter{};
                gop.value_ptr.* = c;
            }
            break :blk gop.value_ptr.*;
        };
        self.mutex.unlock();
        counter.record(taken_true);
    }

    fn hasKeyedData(self: *const PgoProfiler, map: anytype, key: anytype) bool {
        const m = @constCast(&self.mutex);
        m.lock();
        defer m.unlock();
        return map.contains(key);
    }

    fn getKeyedWeights(self: *const PgoProfiler, map: anytype, key: anytype) PgoWeights {
        const m = @constCast(&self.mutex);
        m.lock();
        const maybe_counter = map.get(key);
        const weights = if (maybe_counter) |counter| blk: {
            const t = counter.true_count.load(.monotonic);
            const f = counter.false_count.load(.monotonic);
            break :blk PgoWeights{
                .true_weight = @intCast(@min(t, std.math.maxInt(u32))),
                .false_weight = @intCast(@min(f, std.math.maxInt(u32))),
            };
        } else PgoWeights{ .true_weight = 100, .false_weight = 100 };
        m.unlock();
        return weights;
    }

    pub fn recordBranch(self: *PgoProfiler, func_idx: u32, block_id: u32, taken_true: bool) !void {
        try self.recordKeyed(&self.counters, BranchKey{ .func_idx = func_idx, .block_id = block_id }, taken_true);
    }

    pub fn recordBranchAtPc(self: *PgoProfiler, func_idx: u32, wasm_pc: u32, taken_true: bool) !void {
        try self.recordKeyed(&self.pc_counters, PcBranchKey{ .func_idx = func_idx, .wasm_pc = wasm_pc }, taken_true);
    }

    fn getOrPutCounterLocked(self: *PgoProfiler, map: anytype, key: anytype) !*PgoBranchCounter {
        const gop = try map.getOrPut(key);
        if (!gop.found_existing) {
            errdefer _ = map.remove(key);
            const c = try self.allocator.create(PgoBranchCounter);
            c.* = PgoBranchCounter{};
            gop.value_ptr.* = c;
        }
        return gop.value_ptr.*;
    }

    pub fn ensureBranchPair(
        self: *PgoProfiler,
        func_idx: u32,
        block_id: u32,
        wasm_pc: u32,
    ) !struct { blk: *PgoBranchCounter, pc: ?*PgoBranchCounter } {
        self.mutex.lock();
        defer self.mutex.unlock();
        const blk_c = try self.getOrPutCounterLocked(&self.counters, BranchKey{ .func_idx = func_idx, .block_id = block_id });
        const pc_c: ?*PgoBranchCounter = if (wasm_pc != std.math.maxInt(u32))
            try self.getOrPutCounterLocked(&self.pc_counters, PcBranchKey{ .func_idx = func_idx, .wasm_pc = wasm_pc })
        else
            null;
        return .{ .blk = blk_c, .pc = pc_c };
    }

    /// Lock-free atomic fast path for JIT branch instrumentation once slot is warmed.
    pub fn recordBranchAndPcFast(
        self: *PgoProfiler,
        func_idx: u32,
        block_id: u32,
        wasm_pc: u32,
        taken_true: bool,
    ) void {
        const has_pc = wasm_pc != std.math.maxInt(u32);
        if (self.fast_slots.len == FAST_PGO_SLOTS) {
            const hash = (@as(u64, func_idx) *% 0x9E3779B97F4A7C15) ^
                (@as(u64, block_id) *% 0xBF58476D1CE4E5B9) ^
                (@as(u64, wasm_pc) *% 0x94D049BB133111EB);
            const base_idx: usize = @intCast(hash & (FAST_PGO_SLOTS - 1));
            for (0..4) |probe| {
                const slot = &self.fast_slots[(base_idx + probe) & (FAST_PGO_SLOTS - 1)];
                const st = slot.state.load(.acquire);
                if (st == 2 and slot.func_idx == func_idx and slot.block_id == block_id and slot.wasm_pc == wasm_pc) {
                    if (slot.blk_ptr) |bp| bp.record(taken_true);
                    if (slot.pc_ptr) |pp| pp.record(taken_true);
                    return;
                }
                if (st == 0 and slot.state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
                    self.mutex.lock();
                    const blk_c = self.getOrPutCounterLocked(&self.counters, BranchKey{ .func_idx = func_idx, .block_id = block_id }) catch null;
                    const pc_c: ?*PgoBranchCounter = if (has_pc)
                        (self.getOrPutCounterLocked(&self.pc_counters, PcBranchKey{ .func_idx = func_idx, .wasm_pc = wasm_pc }) catch null)
                    else
                        null;
                    self.mutex.unlock();
                    if (blk_c != null and (!has_pc or pc_c != null)) {
                        slot.func_idx = func_idx;
                        slot.block_id = block_id;
                        slot.wasm_pc = wasm_pc;
                        slot.blk_ptr = blk_c;
                        slot.pc_ptr = pc_c;
                        slot.state.store(2, .release);
                    } else {
                        slot.state.store(0, .release);
                    }
                    if (blk_c) |bp| bp.record(taken_true);
                    if (pc_c) |pp| pp.record(taken_true);
                    return;
                }
            }
        }
        self.recordBranch(func_idx, block_id, taken_true) catch {};
        if (has_pc) self.recordBranchAtPc(func_idx, wasm_pc, taken_true) catch {};
    }

    pub fn hasBranchData(self: *const PgoProfiler, func_idx: u32, block_id: u32) bool {
        return self.hasKeyedData(&self.counters, BranchKey{ .func_idx = func_idx, .block_id = block_id });
    }

    pub fn hasBranchDataAtPc(self: *const PgoProfiler, func_idx: u32, wasm_pc: u32) bool {
        return self.hasKeyedData(&self.pc_counters, PcBranchKey{ .func_idx = func_idx, .wasm_pc = wasm_pc });
    }

    /// Retrieve branch weight metadata for SSA IR JIT and LLVM AOT optimization passes.
    pub fn getPgoBranchWeights(self: *const PgoProfiler, func_idx: u32, block_id: u32) PgoWeights {
        return self.getKeyedWeights(&self.counters, BranchKey{ .func_idx = func_idx, .block_id = block_id });
    }

    pub fn getPgoBranchWeightsAtPc(self: *const PgoProfiler, func_idx: u32, wasm_pc: u32) PgoWeights {
        return self.getKeyedWeights(&self.pc_counters, PcBranchKey{ .func_idx = func_idx, .wasm_pc = wasm_pc });
    }

    /// Reorders CFG basic blocks using real-time branch execution probabilities (PGO block placement).
    pub fn applyPgoBlockReordering(self: *PgoProfiler, func_idx: u32, cfg: *ir.ControlFlowGraph) void {
        for (cfg.blocks.items) |*bb| {
            const key = BranchKey{ .func_idx = func_idx, .block_id = bb.id };
            var branch_pc: ?u32 = null;
            if (bb.instructions.items.len > 0) {
                const last_instr = bb.instructions.items[bb.instructions.items.len - 1];
                if (last_instr.op == .branch_if) branch_pc = last_instr.wasm_pc;
            }
            self.mutex.lock();
            const maybe_counter = self.counters.get(key) orelse
                (if (branch_pc) |pc| self.pc_counters.get(PcBranchKey{ .func_idx = func_idx, .wasm_pc = pc }) else null);
            const ratio: ?f64 = if (maybe_counter) |counter| counter.getTrueRatio() else null;
            self.mutex.unlock();
            if (ratio) |r| {
                // Swap successors and flip any terminating branch_if condition & target to preserve semantics.
                if (r > 0.80 and bb.successors[0] != null and bb.successors[1] != null) {
                    const old_0 = bb.successors[0].?;
                    const old_1 = bb.successors[1].?;
                    bb.successors[0] = old_1;
                    bb.successors[1] = old_0;
                    if (bb.instructions.items.len > 0) {
                        const last_instr = &bb.instructions.items[bb.instructions.items.len - 1];
                        if (last_instr.op == .branch_if) {
                            last_instr.invert_cond = !last_instr.invert_cond;
                            last_instr.extra = if (last_instr.extra == old_0) old_1 else old_0;
                        }
                    }
                }
            }
        }
    }
};
