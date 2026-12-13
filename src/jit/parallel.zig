//! jit/parallel.zig — Parallel JIT Compilation Coordination
//!
//! This module provides a high-level facade on top of `bg_compiler.zig`,
//! adding:
//!   1. Function job deduplication management (compiling_set)
//!   2. Hotness-based tier promotion heuristics
//!   3. Simplified submit + status query API
//!   4. Parallelism statistics (jobs_in_flight, workers_busy)
//!
//! Architecture:
//!   - `ParallelJit` is a wrapper encapsulating `BgCompiler`
//!   - `compiling_set` prevents job duplication for the same func_idx
//!   - Compiled code publishing is atomic via `DispatcherRef.publish_fn`
//!   - Integrated metrics with `telemetry.zig`

const std = @import("std");
const builtin = @import("builtin");
const module_pkg = @import("../module.zig");
const bg_compiler = @import("bg_compiler.zig");
const BgCompiler = bg_compiler.BgCompiler;
const CompileJob = bg_compiler.CompileJob;
const DispatcherRef = bg_compiler.DispatcherRef;
const BgCompilerSnapshot = bg_compiler.BgCompilerSnapshot;
const recommendedWorkerCount = bg_compiler.recommendedWorkerCount;

// ─── Constants ──────────────────────────────────────────────────────────────

/// Hotness threshold for automatic background compilation promotion.
/// Functions exceeding this invocation count are candidates for Tier-2 JIT.
pub const DEFAULT_HOTNESS_THRESHOLD: u32 = 100;

/// Initial inline bitmap size in bits for `CompilingSet`.
const COMPILING_SET_BITS = 4096;
const COMPILING_SET_WORDS = (COMPILING_SET_BITS + 63) / 64;

// ─── CompilingSet ────────────────────────────────────────────────────────────

/// Thread-safe set tracking which `func_idx` are currently being compiled.
/// Uses a lock-free bitmap for indices < `COMPILING_SET_BITS` (or up to `num_funcs`
/// when initialized with an allocator) and an overflow map/array for any higher index.
pub const CompilingSet = struct {
    bits: [COMPILING_SET_WORDS]std.atomic.Value(u64),
    extra_bits: []std.atomic.Value(u64) = &.{},
    allocator: ?std.mem.Allocator = null,
    overflow_mutex: module_pkg.BlockingMutex = .{},
    overflow_map: std.AutoHashMapUnmanaged(u32, void) = .empty,
    overflow_inline: [256]?u32 = @splat(null),

    pub fn init() CompilingSet {
        var set: CompilingSet = .{
            .bits = undefined,
        };
        for (&set.bits) |*w| w.* = std.atomic.Value(u64).init(0);
        return set;
    }

    pub fn initCapacity(allocator: std.mem.Allocator, num_funcs: usize) !CompilingSet {
        var set = init();
        set.allocator = allocator;
        if (num_funcs > COMPILING_SET_BITS) {
            const extra_funcs = num_funcs - COMPILING_SET_BITS;
            const words = (extra_funcs + 63) / 64;
            const slice = try allocator.alloc(std.atomic.Value(u64), words);
            for (slice) |*w| w.* = std.atomic.Value(u64).init(0);
            set.extra_bits = slice;
        }
        return set;
    }

    pub fn deinit(self: *CompilingSet) void {
        if (self.allocator) |alloc| {
            if (self.extra_bits.len > 0) {
                alloc.free(self.extra_bits);
                self.extra_bits = &.{};
            }
            self.overflow_map.deinit(alloc);
        }
    }

    /// Attempts to mark `func_idx` as "compiling". Returns true if successful (was not marked).
    pub fn tryMark(self: *CompilingSet, func_idx: u32) bool {
        if (func_idx < COMPILING_SET_BITS) {
            const word_idx = func_idx / 64;
            const bit_mask = @as(u64, 1) << @intCast(func_idx % 64);
            const prev = self.bits[word_idx].fetchOr(bit_mask, .acq_rel);
            return (prev & bit_mask) == 0;
        }
        const rel_idx = func_idx - COMPILING_SET_BITS;
        const word_idx = rel_idx / 64;
        if (word_idx < self.extra_bits.len) {
            const bit_mask = @as(u64, 1) << @intCast(rel_idx % 64);
            const prev = self.extra_bits[word_idx].fetchOr(bit_mask, .acq_rel);
            return (prev & bit_mask) == 0;
        }
        self.overflow_mutex.lock();
        defer self.overflow_mutex.unlock();
        if (self.allocator) |alloc| {
            const gop = self.overflow_map.getOrPut(alloc, func_idx) catch return false;
            return !gop.found_existing;
        }
        var empty_slot: ?usize = null;
        for (self.overflow_inline, 0..) |entry, idx| {
            if (entry) |v| {
                if (v == func_idx) return false;
            } else if (empty_slot == null) {
                empty_slot = idx;
            }
        }
        if (empty_slot) |slot| {
            self.overflow_inline[slot] = func_idx;
            return true;
        }
        return false;
    }

    /// Removes marking for `func_idx` (called when compilation finishes).
    pub fn unmark(self: *CompilingSet, func_idx: u32) void {
        if (func_idx < COMPILING_SET_BITS) {
            const word_idx = func_idx / 64;
            const bit_mask = @as(u64, 1) << @intCast(func_idx % 64);
            _ = self.bits[word_idx].fetchAnd(~bit_mask, .release);
            return;
        }
        const rel_idx = func_idx - COMPILING_SET_BITS;
        const word_idx = rel_idx / 64;
        if (word_idx < self.extra_bits.len) {
            const bit_mask = @as(u64, 1) << @intCast(rel_idx % 64);
            _ = self.extra_bits[word_idx].fetchAnd(~bit_mask, .release);
            return;
        }
        self.overflow_mutex.lock();
        defer self.overflow_mutex.unlock();
        if (self.allocator != null) {
            _ = self.overflow_map.remove(func_idx);
            return;
        }
        for (&self.overflow_inline) |*entry| {
            if (entry.*) |v| {
                if (v == func_idx) {
                    entry.* = null;
                    return;
                }
            }
        }
    }

    /// Checks if `func_idx` is currently being compiled.
    pub fn isMarked(self: *const CompilingSet, func_idx: u32) bool {
        if (func_idx < COMPILING_SET_BITS) {
            const word_idx = func_idx / 64;
            const bit_mask = @as(u64, 1) << @intCast(func_idx % 64);
            return (self.bits[word_idx].load(.acquire) & bit_mask) != 0;
        }
        const rel_idx = func_idx - COMPILING_SET_BITS;
        const word_idx = rel_idx / 64;
        if (word_idx < self.extra_bits.len) {
            const bit_mask = @as(u64, 1) << @intCast(rel_idx % 64);
            return (self.extra_bits[word_idx].load(.acquire) & bit_mask) != 0;
        }
        const mut_self = @constCast(self);
        mut_self.overflow_mutex.lock();
        defer mut_self.overflow_mutex.unlock();
        if (self.allocator != null) {
            return self.overflow_map.contains(func_idx);
        }
        for (self.overflow_inline) |entry| {
            if (entry) |v| {
                if (v == func_idx) return true;
            }
        }
        return false;
    }
};

// ─── HotnessTable ────────────────────────────────────────────────────────────

/// Table of hotness invocation counters per function.
/// Used to decide when to promote a function to JIT compilation.
pub const HotnessTable = struct {
    /// Atomic invocation counters per function.
    /// Dynamically allocated based on module function count.
    counters: []std.atomic.Value(u32),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, num_funcs: usize) !HotnessTable {
        const counters = try allocator.alloc(std.atomic.Value(u32), num_funcs);
        for (counters) |*c| c.* = std.atomic.Value(u32).init(0);
        return .{
            .counters = counters,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *HotnessTable) void {
        self.allocator.free(self.counters);
    }

    /// Increments hotness counter for func_idx and returns the new value.
    pub fn increment(self: *HotnessTable, func_idx: u32) u32 {
        if (func_idx >= self.counters.len) return 0;
        while (true) {
            const cur = self.counters[func_idx].load(.monotonic);
            if (cur == std.math.maxInt(u32)) return cur;
            if (self.counters[func_idx].cmpxchgWeak(cur, cur + 1, .monotonic, .monotonic) == null) {
                return cur + 1;
            }
        }
    }

    /// Returns current hotness counter without incrementing.
    pub fn get(self: *const HotnessTable, func_idx: u32) u32 {
        if (func_idx >= self.counters.len) return 0;
        return self.counters[func_idx].load(.monotonic);
    }

    /// Resets hotness counter for a function (after compilation).
    pub fn reset(self: *HotnessTable, func_idx: u32) void {
        if (func_idx >= self.counters.len) return;
        self.counters[func_idx].store(0, .release);
    }
};

// ─── ParallelJit ─────────────────────────────────────────────────────────────

/// High-level wrapper over BgCompiler for parallel JIT compilation coordination.
pub const ParallelJit = struct {
    allocator: std.mem.Allocator,
    bg: *BgCompiler,
    compiling_set: CompilingSet,
    hotness_table: HotnessTable,
    hotness_threshold: u32,

    /// Initializes ParallelJit with DispatcherRef and function count.
    pub fn init(
        allocator: std.mem.Allocator,
        dispatcher: DispatcherRef,
        num_funcs: usize,
        hotness_threshold: u32,
    ) !*ParallelJit {
        const self = try allocator.create(ParallelJit);
        errdefer allocator.destroy(self);

        const worker_count = recommendedWorkerCount();
        const bg = try BgCompiler.init(allocator, dispatcher, worker_count);
        errdefer {
            bg.deinit();
            allocator.destroy(bg);
        }

        const hotness = try HotnessTable.init(allocator, num_funcs);
        errdefer {
            var h = hotness;
            h.deinit();
        }

        var compiling_set = try CompilingSet.initCapacity(allocator, num_funcs);
        errdefer compiling_set.deinit();

        self.* = .{
            .allocator = allocator,
            .bg = bg,
            .compiling_set = compiling_set,
            .hotness_table = hotness,
            .hotness_threshold = hotness_threshold,
        };
        return self;
    }

    /// Shuts down pool and frees all resources.
    pub fn deinit(self: *ParallelJit) void {
        self.bg.deinit();
        self.allocator.destroy(self.bg);
        self.compiling_set.deinit();
        self.hotness_table.deinit();
        self.allocator.destroy(self);
    }

    /// Records invocation of `func_idx` and submits for compilation if hot.
    /// Thread-safe. Idempotent — duplicates are silently ignored.
    ///
    /// Returns `true` if a compilation job was submitted.
    pub fn recordAndMaybeSubmit(self: *ParallelJit, func_idx: u32) bool {
        const hotness = self.hotness_table.increment(func_idx);
        if (hotness < self.hotness_threshold) return false;
        return self.submitForCompilation(func_idx, .optimizing);
    }

    /// Explicitly submits a function for background compilation.
    /// Returns `false` if function is already compiling or queue is full.
    pub fn submitForCompilation(self: *ParallelJit, func_idx: u32, tier: CompileJob.TargetTier) bool {
        // Deduplication: do not submit if already compiling
        if (!self.compiling_set.tryMark(func_idx)) return false;

        const job = CompileJob{
            .func_idx = func_idx,
            .hotness_snapshot = self.hotness_table.get(func_idx),
            .target_tier = tier,
            .priority = if (tier == .tier3) .high else .normal,
        };

        const accepted = self.bg.submit(job);
        if (!accepted) {
            // Job rejected due to backpressure — unmark
            self.compiling_set.unmark(func_idx);
        }
        return accepted;
    }

    /// Called by DispatcherRef.remove_fn when compilation completes.
    /// Removes `func_idx` from compiling_set.
    pub fn onCompilationDone(self: *ParallelJit, func_idx: u32) void {
        self.compiling_set.unmark(func_idx);
        self.hotness_table.reset(func_idx);
    }

    /// Returns true if `func_idx` is currently being compiled.
    pub fn isCompiling(self: *const ParallelJit, func_idx: u32) bool {
        return self.compiling_set.isMarked(func_idx);
    }

    /// Immutable snapshot of background compiler metrics.
    pub fn getMetrics(self: *const ParallelJit) BgCompilerSnapshot {
        return self.bg.getMetrics();
    }

    /// Wrapper for remove_fn in DispatcherRef.
    pub fn dispatcherRemoveFn(ptr: *anyopaque, func_idx: u32, tier: CompileJob.TargetTier) void {
        _ = tier;
        const self: *ParallelJit = @ptrCast(@alignCast(ptr));
        self.onCompilationDone(func_idx);
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────────

test "CompilingSet: tryMark and unmark" {
    var set = CompilingSet.init();

    try std.testing.expect(set.tryMark(0));
    try std.testing.expect(set.isMarked(0));

    try std.testing.expect(!set.tryMark(0));

    set.unmark(0);
    try std.testing.expect(!set.isMarked(0));
    try std.testing.expect(set.tryMark(0));
    set.unmark(0);
}

test "CompilingSet: func_idx outside inline bitmap is deduplicated" {
    var set = CompilingSet.init();
    const high_idx = COMPILING_SET_BITS + 1;
    try std.testing.expect(set.tryMark(high_idx));
    try std.testing.expect(set.isMarked(high_idx));
    try std.testing.expect(!set.tryMark(high_idx));
    set.unmark(high_idx);
    try std.testing.expect(!set.isMarked(high_idx));
    try std.testing.expect(set.tryMark(high_idx));
    set.unmark(high_idx);

    var alloc_set = try CompilingSet.initCapacity(std.testing.allocator, COMPILING_SET_BITS + 128);
    defer alloc_set.deinit();
    try std.testing.expect(alloc_set.tryMark(COMPILING_SET_BITS + 64));
    try std.testing.expect(!alloc_set.tryMark(COMPILING_SET_BITS + 64));
    alloc_set.unmark(COMPILING_SET_BITS + 64);
    try std.testing.expect(alloc_set.tryMark(COMPILING_SET_BITS + 64));
}

test "HotnessTable: increment and reset" {
    const allocator = std.testing.allocator;
    var table = try HotnessTable.init(allocator, 10);
    defer table.deinit();

    try std.testing.expectEqual(@as(u32, 0), table.get(0));
    try std.testing.expectEqual(@as(u32, 1), table.increment(0));
    try std.testing.expectEqual(@as(u32, 2), table.increment(0));
    try std.testing.expectEqual(@as(u32, 2), table.get(0));

    table.reset(0);
    try std.testing.expectEqual(@as(u32, 0), table.get(0));

    try std.testing.expectEqual(@as(u32, 0), table.increment(999));
    try std.testing.expectEqual(@as(u32, 0), table.get(999));
}
