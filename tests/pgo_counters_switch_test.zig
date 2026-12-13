//! Regression and measurement tests for the JIT branch counter switch
//! (JitDispatcher.enable_pgo_branch_counters).
//!
//! The x86_64 encoder emits inline `lock add` branch counters whenever a
//! compile is handed the dispatcher's PgoProfiler: two counters per
//! branch on the baseline tier (block + PC) and one per branch on the
//! optimizing tier (PC only). These tests pin the switch contract:
//! disabled means neither tier emits counters and the interpreter branch
//! callback is not installed; enabled reproduces the historical counts
//! exactly. The last test only prints timing samples for the isolated
//! on/off cost measurement; it asserts correctness, never timings.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

// func 0(x: i32) -> i32: if (x > 10) 100 else 200
const branch_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x03, 0x02, 0x01, 0x00, 0x0A, 0x13, 0x01, 0x11,
    0x00, 0x20, 0x00, 0x41, 0x0A, 0x4A, 0x04, 0x7F,
    0x41, 0xE4, 0x00, 0x05, 0x41, 0xC8, 0x01, 0x0B,
    0x0B,
};

// func "run"(n: i32) -> i32:
//   if (n == 0) return 0;
//   acc = 0; i = 0;
//   loop { if (i % 3 == 0) acc += i else acc -= 1; i += 1; br_if loop (i < n) }
//   return acc
const loop_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03,
    0x72, 0x75, 0x6E, 0x00, 0x00, 0x0A, 0x3A, 0x01,
    0x38, 0x01, 0x02, 0x7F, 0x20, 0x00, 0x45, 0x04,
    0x40, 0x41, 0x00, 0x0F, 0x0B, 0x03, 0x40, 0x20,
    0x01, 0x41, 0x03, 0x70, 0x45, 0x04, 0x40, 0x20,
    0x02, 0x20, 0x01, 0x6A, 0x21, 0x02, 0x05, 0x20,
    0x02, 0x41, 0x01, 0x6B, 0x21, 0x02, 0x0B, 0x20,
    0x01, 0x41, 0x01, 0x6A, 0x21, 0x01, 0x20, 0x01,
    0x20, 0x00, 0x48, 0x0D, 0x00, 0x0B, 0x20, 0x02,
    0x0B,
};

fn expectedLoop(n: i32) i32 {
    if (n <= 0) return 0;
    var i: i32 = 0;
    var acc: i32 = 0;
    while (true) {
        if (@rem(i, 3) == 0) {
            acc +%= i;
        } else {
            acc -%= 1;
        }
        i += 1;
        if (i >= n) break;
    }
    return acc;
}

const SwitchHarness = struct {
    mod: zygos.Module,
    store: zygos.Store,
    linker: zygos.Linker,
    inst: *zygos.Instance,
    disp: *zygos.jit.impl.JitDispatcher,

    fn init(self: *SwitchHarness, allocator: std.mem.Allocator, wasm_bytes: []const u8, pgo_counters: bool) !void {
        self.mod = try zygos.parseAndValidate(allocator, wasm_bytes);
        errdefer self.mod.deinit();
        self.store = zygos.Store.init(allocator);
        errdefer self.store.deinit();
        self.linker = zygos.Linker.init(allocator);
        errdefer self.linker.deinit();
        self.inst = try zygos.instantiate(allocator, &self.store, &self.mod, &self.linker);
        errdefer self.inst.deinit();
        self.store.active_instance = self.inst;
        self.disp = try zygos.jit.impl.compileModuleJitWithPgo(allocator, &self.mod, false, pgo_counters);
        self.disp.attachToStore(&self.store);
    }

    fn deinit(self: *SwitchHarness, allocator: std.mem.Allocator) void {
        self.disp.detachFromStore(&self.store);
        self.inst.deinit();
        self.linker.deinit();
        self.store.deinit();
        self.mod.deinit();
        self.disp.deinit();
        allocator.destroy(self.disp);
    }
};

fn skipUnavailable() bool {
    return !zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding;
}

test "pgo branch counters off: neither JIT tier emits counters" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;

    var h: SwitchHarness = undefined;
    try h.init(allocator, &branch_wasm, false);
    defer h.deinit(allocator);
    if (h.disp.jit_mem.interpreter_fallback) return;

    for (0..40) |_| {
        try std.testing.expectEqual(@as(i64, 100), try h.disp.invoke(&h.store, 0, &.{50}));
    }
    for (0..5) |_| {
        try std.testing.expectEqual(@as(i64, 200), try h.disp.invoke(&h.store, 0, &.{3}));
    }
    try std.testing.expectEqual(@as(usize, 0), h.disp.pgo_profiler.counters.count());
    try std.testing.expectEqual(@as(usize, 0), h.disp.pgo_profiler.pc_counters.count());

    try h.disp.optimizeFunction(&h.store, 0);
    try std.testing.expectEqual(@as(i64, 100), try h.disp.invoke(&h.store, 0, &.{25}));
    try std.testing.expectEqual(@as(i64, 200), try h.disp.invoke(&h.store, 0, &.{1}));
    try std.testing.expectEqual(@as(usize, 0), h.disp.pgo_profiler.counters.count());
    try std.testing.expectEqual(@as(usize, 0), h.disp.pgo_profiler.pc_counters.count());
}

test "pgo branch counters on: both tiers record the historical counts" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;

    var h: SwitchHarness = undefined;
    try h.init(allocator, &branch_wasm, true);
    defer h.deinit(allocator);
    if (h.disp.jit_mem.interpreter_fallback) return;

    for (0..40) |_| {
        try std.testing.expectEqual(@as(i64, 100), try h.disp.invoke(&h.store, 0, &.{50}));
    }
    for (0..5) |_| {
        try std.testing.expectEqual(@as(i64, 200), try h.disp.invoke(&h.store, 0, &.{3}));
    }

    try std.testing.expect(h.disp.pgo_profiler.counters.count() > 0);
    var branch_w: ?@TypeOf(h.disp.pgo_profiler.getPgoBranchWeights(0, 0)) = null;
    var block_it = h.disp.pgo_profiler.counters.iterator();
    while (block_it.next()) |entry| {
        if (entry.key_ptr.func_idx == 0) {
            branch_w = h.disp.pgo_profiler.getPgoBranchWeights(0, entry.key_ptr.block_id);
            break;
        }
    }
    try std.testing.expect(branch_w != null);
    try std.testing.expectEqual(@as(u32, 40), branch_w.?.true_weight);
    try std.testing.expectEqual(@as(u32, 5), branch_w.?.false_weight);

    try h.disp.optimizeFunction(&h.store, 0);
    try std.testing.expectEqual(@as(i64, 100), try h.disp.invoke(&h.store, 0, &.{25}));
    try std.testing.expectEqual(@as(i64, 200), try h.disp.invoke(&h.store, 0, &.{1}));

    try std.testing.expect(h.disp.pgo_profiler.pc_counters.count() > 0);
    var pc_w: ?@TypeOf(h.disp.pgo_profiler.getPgoBranchWeightsAtPc(0, 0)) = null;
    var pc_it = h.disp.pgo_profiler.pc_counters.iterator();
    while (pc_it.next()) |entry| {
        if (entry.key_ptr.func_idx == 0) {
            pc_w = h.disp.pgo_profiler.getPgoBranchWeightsAtPc(0, entry.key_ptr.wasm_pc);
            break;
        }
    }
    try std.testing.expect(pc_w != null);
    try std.testing.expectEqual(@as(u32, 41), pc_w.?.true_weight);
    try std.testing.expectEqual(@as(u32, 6), pc_w.?.false_weight);
}

test "pgo branch counters gate the interpreter branch callback" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;

    {
        var h: SwitchHarness = undefined;
        try h.init(allocator, &branch_wasm, false);
        defer h.deinit(allocator);
        try std.testing.expect(h.store.pgo_branch_callback == null);
        for (0..4) |_| {
            var args = [_]zygos.Value{.{ .i32 = 50 }};
            var results = [_]zygos.Value{.{ .i32 = 0 }};
            try h.inst.invoke(0, &args, &results);
            try std.testing.expectEqual(@as(i32, 100), results[0].i32);
        }
        try std.testing.expectEqual(@as(usize, 0), h.disp.pgo_profiler.pc_counters.count());
    }

    {
        var h: SwitchHarness = undefined;
        try h.init(allocator, &branch_wasm, true);
        defer h.deinit(allocator);
        try std.testing.expect(h.store.pgo_branch_callback != null);
        for (0..4) |_| {
            var args = [_]zygos.Value{.{ .i32 = 50 }};
            var results = [_]zygos.Value{.{ .i32 = 0 }};
            try h.inst.invoke(0, &args, &results);
            try std.testing.expectEqual(@as(i32, 100), results[0].i32);
        }
        try std.testing.expect(h.disp.pgo_profiler.pc_counters.count() > 0);
    }
}

fn medianOf(samples: []i64) i64 {
    std.mem.sort(i64, samples, {}, std.sort.asc(i64));
    return samples[samples.len / 2];
}

test "pgo branch counter cost measurement (printed samples, no timing assertions)" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;

    const full = std.c.getenv("ZYGOS_PGO_BENCH") != null;
    const iters: i32 = if (full) 1_000_000 else 20_000;
    const calls: usize = if (full) 5 else 3;
    const reps: usize = if (full) 7 else 3;
    const expected: i32 = expectedLoop(iters);

    std.debug.print("[pgo-bench] iters_per_call={d} calls_per_sample={d} reps={d}\n", .{ iters, calls, reps });

    const tier_names = [_][]const u8{ "baseline", "optimizing" };
    for (tier_names, 0..) |tier_name, tier_idx| {
        var medians_on: [7]i64 = @splat(0);
        var medians_off: [7]i64 = @splat(0);
        for (0..reps) |rep| {
            // Alternate the configuration order per repetition so drift
            // and warm-up effects hit both configurations symmetrically.
            const order = if (rep % 2 == 0) [_]bool{ true, false } else [_]bool{ false, true };
            for (order) |counters_on| {
                var h: SwitchHarness = undefined;
                try h.init(allocator, &loop_wasm, counters_on);
                defer h.deinit(allocator);
                if (h.disp.jit_mem.interpreter_fallback) return;
                if (tier_idx == 1) {
                    // Compile the optimizing tier before any timed run, so
                    // both configurations optimize from an empty profiler
                    // and only the emitted counters differ.
                    try h.disp.optimizeFunction(&h.store, 0);
                }
                for (0..2) |_| {
                    const warm = try h.disp.invoke(&h.store, 0, &.{iters});
                    try std.testing.expectEqual(expected, @as(i32, @truncate(warm)));
                }
                const t0 = zygos.telemetry.getNsTimestamp();
                var sum: i64 = 0;
                for (0..calls) |_| {
                    const r = try h.disp.invoke(&h.store, 0, &.{iters});
                    sum += @as(i32, @truncate(r));
                }
                const t1 = zygos.telemetry.getNsTimestamp();
                try std.testing.expectEqual(@as(i64, expected) * @as(i64, @intCast(calls)), sum);
                const elapsed_ns: u64 = t1 -| t0;
                const per_call_ns: i64 = @intCast(@divTrunc(elapsed_ns, @as(u64, @intCast(calls))));
                if (counters_on) {
                    medians_on[rep] = per_call_ns;
                    try std.testing.expect(h.disp.pgo_profiler.pc_counters.count() > 0);
                } else {
                    medians_off[rep] = per_call_ns;
                    try std.testing.expectEqual(@as(usize, 0), h.disp.pgo_profiler.counters.count());
                    try std.testing.expectEqual(@as(usize, 0), h.disp.pgo_profiler.pc_counters.count());
                }
                std.debug.print("[pgo-bench] tier={s} counters={s} rep={d} ns_per_call={d}\n", .{
                    tier_name,
                    if (counters_on) "on" else "off",
                    rep,
                    per_call_ns,
                });
            }
        }
        std.debug.print("[pgo-bench] tier={s} median_on_ns={d} median_off_ns={d}\n", .{
            tier_name,
            medianOf(medians_on[0..reps]),
            medianOf(medians_off[0..reps]),
        });
    }
}
