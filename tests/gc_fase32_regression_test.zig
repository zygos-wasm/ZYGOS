//! gc_fase32_regression_test.zig - Regression tests for GC Phase 3.2
//! (statepoints on the optimized x86_64 tiers, promotion retiring
//! baseline sites, and the GC safepoint poll).
//!
//! Before this phase the optimizing and tier3-SSA tiers emitted no
//! statepoints at all (a gate in call_bridge), and promotion left
//! the baseline metadata installed: a promoted function's table
//! entries described code that no longer ran, while the optimized
//! code published nothing. The multi-frame probe with the caller
//! promoted therefore trapped with MemoryOutOfBounds on the Phase
//! 3.1 base (the keeper in the suspended, promoted caller was
//! swept by the callee's collections).
//!
//! Now the optimized tiers compute per-site root lists by liveness
//! over the SSA pipeline: allocation sites root the heap-typed
//! locals live there plus the reference vregs live there (the
//! generated code captures the register file into the JitContext
//! before the allocation helper call, and the frame publication
//! rebuilds the register view from the capture); call sites root
//! the heap-typed locals live across the call. Promotion registers
//! the optimized sites and retires the baseline ones.
//!
//! The poll test covers the other half of the phase: the selector
//! already emitted an epoch check at entries and loop headers, and
//! the encoder now checks the heap's stop-the-world pause word
//! there and parks the thread through jit_gc_safepoint_poll when a
//! collection is requested. The spin probe is a long optimized
//! loop with no allocation and no call: only the poll can stop it.
//!
//! Probes are the builder corpus (generator and decode-back report
//! in the builder workspace, correcao-gc-fase3-2/): the multi-frame
//! twin is the Phase 3.1 corpus module; temp_alloc holds a bare
//! temporary across 150 escaping allocations (garbage escapes
//! through a global so the optimizer cannot elide the pressure,
//! and the temporary escapes at the end so it cannot be
//! scalarized away); promoted_inner keeps a keeper of field 9
//! against garbage of field 7, so a swept-and-recycled keeper is
//! distinguishable from a live one; spin counts in memory until
//! another address is written.

const std = @import("std");
const zygos = @import("zygos");

const PROBE_MULTIFRAME = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x09, 0x02, 0x5f, 0x01, 0x7f, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x03, 0x02, 0x01, 0x01, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x0a, 0x5c, 0x02, 0x23, 0x02, 0x01, 0x6b, 0x01, 0x7f, 0x41, 0x2a, 0xfb, 0x00, 0x00, 0x21, 0x00, 0x10, 0x01, 0x1a, 0x20, 0x00, 0xfb, 0x02, 0x00, 0x00, 0x41, 0x2a, 0x47, 0x04, 0x40, 0x00, 0x0b, 0x20, 0x00, 0xfb, 0x02, 0x00, 0x00, 0x0b, 0x36, 0x02, 0x01, 0x6b, 0x01, 0x7f, 0x41, 0x07, 0xfb, 0x00, 0x00, 0x21, 0x00, 0x03, 0x40, 0x41, 0x07, 0xfb, 0x00, 0x00, 0x1a, 0x20, 0x01, 0x41, 0x01, 0x6a, 0x22, 0x01, 0x41, 0x96, 0x01, 0x48, 0x0d, 0x00, 0x0b, 0x20, 0x00, 0xfb, 0x02, 0x00, 0x00, 0x41, 0x07, 0x47, 0x04, 0x40, 0x00, 0x0b, 0x20, 0x00, 0xfb, 0x02, 0x00, 0x00, 0x0b };

const PROBE_TEMP_ALLOC = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x09, 0x02, 0x5f, 0x01, 0x7f, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x01, 0x06, 0x06, 0x01, 0x6b, 0x01, 0xd0, 0x6b, 0x0b, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x0a, 0x2a, 0x01, 0x28, 0x01, 0x01, 0x7f, 0x41, 0x2a, 0xfb, 0x00, 0x00, 0x03, 0x40, 0x41, 0x07, 0xfb, 0x00, 0x00, 0x24, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6a, 0x22, 0x00, 0x41, 0x96, 0x01, 0x48, 0x0d, 0x00, 0x0b, 0x24, 0x00, 0x23, 0x00, 0xfb, 0x02, 0x00, 0x00, 0x0b };

const PROBE_PROMOTED_INNER = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x09, 0x02, 0x5f, 0x01, 0x7f, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x03, 0x02, 0x01, 0x01, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x0a, 0x3d, 0x02, 0x04, 0x00, 0x10, 0x01, 0x0b, 0x36, 0x02, 0x01, 0x6b, 0x01, 0x7f, 0x41, 0x09, 0xfb, 0x00, 0x00, 0x21, 0x00, 0x03, 0x40, 0x41, 0x07, 0xfb, 0x00, 0x00, 0x1a, 0x20, 0x01, 0x41, 0x01, 0x6a, 0x22, 0x01, 0x41, 0x96, 0x01, 0x48, 0x0d, 0x00, 0x0b, 0x20, 0x00, 0xfb, 0x02, 0x00, 0x00, 0x41, 0x09, 0x47, 0x04, 0x40, 0x00, 0x0b, 0x20, 0x00, 0xfb, 0x02, 0x00, 0x00, 0x0b };

const PROBE_SPIN = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x07, 0x0d, 0x02, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x03, 0x6d, 0x65, 0x6d, 0x02, 0x00, 0x0a, 0x25, 0x01, 0x23, 0x00, 0x02, 0x40, 0x03, 0x40, 0x41, 0x00, 0x41, 0x00, 0x28, 0x00, 0x00, 0x41, 0x01, 0x6a, 0x36, 0x00, 0x00, 0x41, 0x04, 0x28, 0x00, 0x00, 0x0d, 0x01, 0x0c, 0x00, 0x0b, 0x0b, 0x41, 0x00, 0x28, 0x00, 0x00, 0x0b };

const Harness = struct {
    mod: zygos.Module,
    store: zygos.vm.Store,
    linker: zygos.Linker,
    inst: *zygos.vm.Instance,
    interp: zygos.vm.Interpreter,

    // Out-param initialization, as in the Phase 3.1 harness: the
    // instance and the hook context keep pointers to the store and
    // the interpreter, so their addresses must be final from the
    // start.
    fn initInto(self: *Harness, allocator: std.mem.Allocator, bytes: []const u8) !void {
        self.mod = try zygos.parse(allocator, bytes);
        errdefer self.mod.deinit();
        self.store = zygos.vm.Store.init(allocator);
        errdefer self.store.deinit();
        self.linker = zygos.Linker.init(allocator);
        errdefer self.linker.deinit();
        self.inst = try zygos.instantiate(allocator, &self.store, &self.mod, &self.linker);
        errdefer self.inst.deinit();
        self.store.active_instance = self.inst;
        self.interp = zygos.vm.Interpreter.init(allocator, &self.store, 0);
        errdefer self.interp.deinit();
        self.store.gc_heap.collect_garbage_fn = struct {
            fn gc(ctx: ?*anyopaque) zygos.WasmError!void {
                const it: *zygos.vm.Interpreter = @ptrCast(@alignCast(ctx orelse return));
                try it.collectGarbage();
            }
        }.gc;
        self.store.gc_heap.collect_garbage_ctx = &self.interp;
    }

    fn deinit(self: *Harness) void {
        self.interp.deinit();
        self.inst.deinit();
        self.linker.deinit();
        self.store.deinit();
        self.mod.deinit();
    }

    fn compileAndAttach(self: *Harness, allocator: std.mem.Allocator) !*zygos.jit.JitDispatcher {
        const disp = try zygos.jit.compileModuleJit(allocator, &self.mod, false);
        errdefer {
            disp.detachFromStore(&self.store);
            if (disp.decRef()) {
                disp.deinit();
                allocator.destroy(disp);
            }
        }
        disp.attachToStore(&self.store);
        return disp;
    }

    fn releaseDispatcher(self: *Harness, allocator: std.mem.Allocator, disp: *zygos.jit.JitDispatcher) void {
        disp.detachFromStore(&self.store);
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
};

fn runJit(h: *Harness, disp: *zygos.jit.JitDispatcher, func_idx: u32) !i64 {
    h.store.safepoint_mgr.registerThread();
    defer h.store.safepoint_mgr.unregisterThread();
    return disp.invoke(&h.store, func_idx, &.{});
}

test "GCF32 - promoted caller: optimized sites registered, baseline sites retired (42)" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var h: Harness = undefined;
    try h.initInto(allocator, &PROBE_MULTIFRAME);
    defer h.deinit();

    const disp = try h.compileAndAttach(allocator);
    defer h.releaseDispatcher(allocator, disp);

    // Baseline state: $outer carries an allocation site and a call
    // site, both present in the table.
    try std.testing.expectEqual(@as(usize, 2), disp.compiled_funcs.items.len);
    try std.testing.expectEqual(.baseline, disp.compiled_funcs.items[0].tier);
    var baseline_ids: [16]u64 = undefined;
    var n_baseline: usize = 0;
    for (disp.compiled_funcs.items[0].gc_statepoints) |site| {
        baseline_ids[n_baseline] = site.id;
        n_baseline += 1;
    }
    try std.testing.expect(n_baseline >= 2);
    {
        const table = h.store.gc_heap.jit_statepoints.?;
        for (baseline_ids[0..n_baseline]) |id| {
            try std.testing.expect(table.findStatepointById(id) != null);
        }
    }

    // Promote the CALLER. On the Phase 3.1 base the metadata stayed
    // the baseline's and this run trapped with MemoryOutOfBounds.
    try disp.optimizeFunction(&h.store, 0);
    try std.testing.expectEqual(.optimizing, disp.compiled_funcs.items[0].tier);

    const table = h.store.gc_heap.jit_statepoints.?;
    const promoted = &disp.compiled_funcs.items[0];
    try std.testing.expect(promoted.gc_statepoints.len >= 2);
    // Every current site is in the table...
    for (promoted.gc_statepoints) |site| {
        try std.testing.expect(table.findStatepointById(site.id) != null);
    }
    // ...and no baseline site is.
    for (baseline_ids[0..n_baseline]) |id| {
        try std.testing.expect(table.findStatepointById(id) == null);
    }
    // The optimized sites carry per-site root lists, and the table
    // roots the keeper local (local 0, home slot (0 + 1) * 8 = 8).
    var saw_site_roots = false;
    var saw_keeper_slot = false;
    for (promoted.gc_statepoints) |site| {
        if (site.roots.len > 0) saw_site_roots = true;
        const sp = table.findStatepointById(site.id).?;
        for (sp.gc_roots.items) |loc| {
            if (loc.kind == .stack_slot and loc.index == 8) saw_keeper_slot = true;
        }
    }
    try std.testing.expect(saw_site_roots);
    try std.testing.expect(saw_keeper_slot);

    const result = try runJit(&h, disp, 0);
    try std.testing.expectEqual(@as(i64, 42), result);
}

test "GCF32 - promoted callee with a distinct keeper survives (9)" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    // Baseline control: the module returns the keeper's field, 9.
    {
        var h: Harness = undefined;
        try h.initInto(allocator, &PROBE_PROMOTED_INNER);
        defer h.deinit();
        const disp = try h.compileAndAttach(allocator);
        defer h.releaseDispatcher(allocator, disp);
        const result = try runJit(&h, disp, 0);
        try std.testing.expectEqual(@as(i64, 9), result);
    }

    // Promote the CALLEE ($inner). Its keeper has field 9 while the
    // garbage has field 7, so a swept-and-recycled keeper cannot
    // pass for a live one: the run must still return 9. Direct calls
    // in this dispatcher are relative calls patched when the CALLER
    // is published, so a callee promoted afterwards is not re-pointed
    // to by callers compiled earlier; the promoted $inner is invoked
    // as the entry point instead, which dispatches through the
    // dispatcher's code-pointer table to the optimized code.
    {
        var h: Harness = undefined;
        try h.initInto(allocator, &PROBE_PROMOTED_INNER);
        defer h.deinit();
        const disp = try h.compileAndAttach(allocator);
        defer h.releaseDispatcher(allocator, disp);
        try disp.optimizeFunction(&h.store, 1);
        try std.testing.expectEqual(.optimizing, disp.compiled_funcs.items[1].tier);
        const result = try runJit(&h, disp, 1);
        try std.testing.expectEqual(@as(i64, 9), result);
    }
}

test "GCF32 - temporary live across allocations survives in the optimized tier (42)" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var h: Harness = undefined;
    try h.initInto(allocator, &PROBE_TEMP_ALLOC);
    defer h.deinit();

    const disp = try h.compileAndAttach(allocator);
    defer h.releaseDispatcher(allocator, disp);

    try disp.optimizeFunction(&h.store, 0);
    try std.testing.expectEqual(.optimizing, disp.compiled_funcs.items[0].tier);

    // The temporary is a bare SSA value across the loop's
    // allocations; only the per-site register roots keep it. The
    // collection count must move during the run, so the pass
    // cannot be vacuous.
    const gc_before = h.store.gc_heap.gc_count;
    const result = try runJit(&h, disp, 0);
    try std.testing.expectEqual(@as(i64, 42), result);
    try std.testing.expect(h.store.gc_heap.gc_count > gc_before);
}

test "GCF32 - safepoint poll: a collection completes while an optimized loop spins" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var h: Harness = undefined;
    try h.initInto(allocator, &PROBE_SPIN);
    defer h.deinit();

    const disp = try h.compileAndAttach(allocator);
    defer h.releaseDispatcher(allocator, disp);

    try disp.optimizeFunction(&h.store, 0);
    try std.testing.expectEqual(.optimizing, disp.compiled_funcs.items[0].tier);

    const mem = h.store.mems.items[h.inst.mem_addrs[0]].data;
    const counter_ptr: *i32 = @ptrCast(@alignCast(&mem[0]));
    const flag_ptr: *i32 = @ptrCast(@alignCast(&mem[4]));
    // Register the spinning thread as a mutator of the heap's
    // stop-the-world synchronizer, the way the concurrent stress
    // test registers its workers by hand. (Production mutator
    // registration is a separate wiring front; the generated
    // code's poll emission is what this test proves.)
    h.store.gc_heap.registerMutatorThread();

    const Ctx = struct {
        h: *Harness,
        disp: *zygos.jit.JitDispatcher,
        counter: *i32,
        result: i64 = -1,
        failed: bool = false,
        done: std.atomic.Value(bool) = .init(false),
        collected: std.atomic.Value(bool) = .init(false),
        counter_at_collect: i32 = 0,
    };
    var ctx = Ctx{ .h = &h, .disp = disp, .counter = counter_ptr };

    const Worker = struct {
        fn spin(c: *Ctx) void {
            if (runJit(c.h, c.disp, 0)) |v| {
                c.result = v;
            } else |_| {
                c.failed = true;
            }
            c.h.store.gc_heap.unregisterMutatorThread();
            c.done.store(true, .release);
        }
        fn collect(c: *Ctx) void {
            // Wait until the spin is visibly running, then ask for
            // a collection. It can only complete once the spinning
            // thread parks at a poll.
            var guard: usize = 0;
            while (guard < 5_000_000) : (guard += 1) {
                const v = @atomicLoad(i32, c.counter, .monotonic);
                if (v > 1000) break;
                std.atomic.spinLoopHint();
            }
            c.h.store.gc_heap.collectGarbage(&.{}) catch {};
            c.counter_at_collect = @atomicLoad(i32, c.counter, .monotonic);
            c.collected.store(true, .release);
        }
    };

    const t_spin = try std.Thread.spawn(.{}, Worker.spin, .{&ctx});
    const t_collect = try std.Thread.spawn(.{}, Worker.collect, .{&ctx});

    // Watchdog: the collection must complete while the spin is
    // still running. If it does not, release the spinner so the
    // suite never hangs, and fail. The clock is the millisecond
    // helper the parser sandbox uses (std.time has no wall clock
    // entry point in this Zig version).
    const WatchClock = struct {
        extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
        const Timespec = extern struct { tv_sec: isize, tv_nsec: isize };
        extern "c" fn clock_gettime(clk_id: c_int, tp: *Timespec) c_int;
        fn nowMs() u64 {
            if (comptime @import("builtin").os.tag == .windows) return GetTickCount64();
            var ts: Timespec = undefined;
            if (clock_gettime(1, &ts) == 0) {
                return @intCast(ts.tv_sec * 1000 + @divTrunc(ts.tv_nsec, 1000000));
            }
            return 0;
        }
    };
    const start_ms = WatchClock.nowMs();
    while (!ctx.collected.load(.acquire)) {
        if (WatchClock.nowMs() - start_ms > 20000) {
            @atomicStore(i32, flag_ptr, 1, .monotonic);
            t_collect.join();
            t_spin.join();
            return error.PollDidNotFire;
        }
        std.Thread.yield() catch {};
    }
    // The collection finished and the spin is still going.
    try std.testing.expect(!ctx.done.load(.acquire));
    try std.testing.expect(ctx.counter_at_collect > 1000);

    @atomicStore(i32, flag_ptr, 1, .monotonic);
    t_spin.join();
    t_collect.join();
    try std.testing.expect(!ctx.failed);
    const final_counter = @atomicLoad(i32, counter_ptr, .monotonic);
    try std.testing.expectEqual(@as(i64, final_counter), ctx.result);
}

test "GCF32 - unregisterBatch retires one function's sites and keeps the others" {
    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    const gc_sp = zygos.gc.gc_statepoints;
    const sites_a = [_]gc_sp.GcStatepointSite{
        .{ .id = 9101, .code_offset = 16 },
        .{ .id = 9102, .code_offset = 32 },
    };
    const sites_b = [_]gc_sp.GcStatepointSite{
        .{ .id = 9201, .code_offset = 16 },
    };
    const roots = [_]gc_sp.GcRootLocation{
        .{ .kind = .stack_slot, .index = 8 },
    };

    try zygos.gc.jit_registration.registerBatch(&store.gc_heap, &sites_a, 64, &roots);
    try zygos.gc.jit_registration.registerBatch(&store.gc_heap, &sites_b, 128, &roots);

    zygos.gc.jit_registration.unregisterBatch(&store.gc_heap, &sites_a);

    const table = store.gc_heap.jit_statepoints.?;
    try std.testing.expect(table.findStatepointById(9101) == null);
    try std.testing.expect(table.findStatepointById(9102) == null);
    try std.testing.expect(table.findStatepointById(9201) != null);
    try std.testing.expect(store.gc_heap.jit_rle_table != null);
}
