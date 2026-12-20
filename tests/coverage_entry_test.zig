//! Entry-instrumentation tests for JIT block coverage
//! (JitDispatcher.enable_jit_coverage, x86_64 baseline emitter).
//!
//! The fixture is a single function whose control flow exercises every
//! block class the builder produces. Its bytes and expected counts are
//! derived by hand below; the block decomposition was additionally read
//! off the builder's CFG for this exact body (block ids, instruction
//! pcs and successors), and the interpreter runs the same calls as an
//! independent check of the expected results.
//!
//! func 0 "run" (param i32) (result i32), locals acc = 1, i = 2:
//!   acc = 0; i = 0
//!   block $done {
//!     loop $loop {
//!       if (i == 999) br $done;
//!       if (i % 3 == 0) acc += i else acc -= 1;
//!       i += 1;
//!       br_if $loop (i < n)
//!     }
//!   }
//!   return acc
//!
//! body pcs: block @0, loop @2, local.get @4, i32.const 999 @6,
//!   i32.eq @9, if @10, br @12, end @14, local.get @15,
//!   i32.const 3 @17, i32.rem_s @19, i32.eqz @20, if @21,
//!   local.get @23, local.get @25, i32.add @27, local.set @28,
//!   else @30, local.get @31, i32.const 1 @33, i32.sub @35,
//!   local.set @36, end @38, local.get @39, i32.const 1 @41,
//!   i32.add @43, local.set @44, local.get @46, local.get @48,
//!   i32.lt_s @50, br_if @51, end @53, end @54, local.get @55, end @57
//!
//! Builder blocks for this body (id = first-instruction pc or empty):
//!   0: entry, empty, jump -> 2            (offset 0)
//!   1: local.get @55, ret                 (offset 55)
//!   2: loop header, pcs 4..10, branch -> 4 / 5   (offset 4)
//!   3: empty, jump -> 1 (loop-exit landing)      (offset 0)
//!   4: br @12, jump -> 1 (guard arm, never taken) (offset 12)
//!   5: empty, jump -> 6 (guard fallthrough)      (offset 0)
//!   6: pcs 15..21, branch -> 8 / 9        (offset 15)
//!   7: empty, fallthrough, no predecessors (unreachable) (offset 0)
//!   8: then arm pcs 23..28, jump -> 10    (offset 23)
//!   9: else arm pcs 31..36, jump -> 10    (offset 31)
//!   10: pcs 39..51, branch -> 2 / 11      (offset 39)
//!   11: empty, jump -> 3 (loop-exit)      (offset 0)
//!
//! Hand-derived entry counts. run(7) iterates i = 0..6: the guard arm
//! is never taken, the then arm is taken for i in {0, 3, 6} and the
//! else arm for the other four iterations. run(1) iterates i = 0 only.
//!   block:        0  1  2  3  4  5  6  7  8  9 10 11
//!   run(7):       1  1  7  1  0  7  7  0  3  4  7  1
//!   run(1):       1  1  1  1  0  1  1  0  1  0  1  1
//! run(7) returns 5 and run(1) returns 0 (hand-computed; the
//! interpreter cross-check in the oracle test pins both).

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const fixture_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03,
    0x72, 0x75, 0x6E, 0x00, 0x00, 0x0A, 0x3F, 0x01,
    0x3D, 0x01, 0x02, 0x7F, 0x02, 0x40, 0x03, 0x40,
    0x20, 0x02, 0x41, 0xE7, 0x07, 0x46, 0x04, 0x40,
    0x0C, 0x02, 0x0B, 0x20, 0x02, 0x41, 0x03, 0x6F,
    0x45, 0x04, 0x40, 0x20, 0x01, 0x20, 0x02, 0x6A,
    0x21, 0x01, 0x05, 0x20, 0x01, 0x41, 0x01, 0x6B,
    0x21, 0x01, 0x0B, 0x20, 0x02, 0x41, 0x01, 0x6A,
    0x21, 0x02, 0x20, 0x02, 0x20, 0x00, 0x48, 0x0D,
    0x00, 0x0B, 0x0B, 0x20, 0x01, 0x0B,
};

// Registered start offset per block id, from the table above.
const block_offsets = [12]u32{ 0, 55, 4, 0, 12, 0, 15, 0, 23, 31, 39, 0 };
// Hand-derived entry counts per block id.
const oracle_run7 = [12]u64{ 1, 1, 7, 1, 0, 7, 7, 0, 3, 4, 7, 1 };
const oracle_run1 = [12]u64{ 1, 1, 1, 1, 0, 1, 1, 0, 1, 0, 1, 1 };

const Harness = struct {
    mod: zygos.Module,
    store: zygos.Store,
    linker: zygos.Linker,
    inst: *zygos.Instance,
    disp: *zygos.jit.impl.JitDispatcher,

    fn init(self: *Harness, allocator: std.mem.Allocator, coverage: bool) !void {
        self.mod = try zygos.parseAndValidate(allocator, &fixture_wasm);
        errdefer self.mod.deinit();
        self.store = zygos.Store.init(allocator);
        errdefer self.store.deinit();
        self.linker = zygos.Linker.init(allocator);
        errdefer self.linker.deinit();
        self.inst = try zygos.instantiate(allocator, &self.store, &self.mod, &self.linker);
        errdefer self.inst.deinit();
        self.store.active_instance = self.inst;
        self.disp = try zygos.jit.impl.compileModuleJitWithCoverage(allocator, &self.mod, false, coverage);
        self.disp.attachToStore(&self.store);
    }

    fn deinit(self: *Harness, allocator: std.mem.Allocator) void {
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

fn expectCounts(h: *Harness, expected: *const [12]u64) !void {
    for (expected, 0..) |exp, bb| {
        const got = h.disp.coverage_generator.getBlockCount(0, @intCast(bb));
        try std.testing.expectEqual(@as(?u64, exp), got);
    }
    try std.testing.expectEqual(@as(u64, 0), h.disp.coverage_generator.orphan_hits);
}

fn addInto(dst: *[12]u64, src: *const [12]u64) void {
    for (dst, src) |*d, s| d.* += s;
}

test "coverage entry: exported counts match the hand-derived oracle" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;

    var h: Harness = undefined;
    try h.init(allocator, true);
    defer h.deinit(allocator);
    if (h.disp.jit_mem.interpreter_fallback) return;

    // The registry holds exactly the twelve derived blocks, each with
    // its derived start offset, and every count starts at zero.
    try std.testing.expectEqual(@as(usize, 12), h.disp.coverage_generator.blocks.count());
    var seen: [12]?u32 = @splat(null);
    var it = h.disp.coverage_generator.blocks.iterator();
    while (it.next()) |entry| {
        const b = entry.value_ptr.*;
        try std.testing.expectEqual(@as(u32, 0), b.function_index);
        seen[b.basic_block_id] = b.bytecode_offset;
    }
    for (block_offsets, seen) |exp, got| {
        try std.testing.expectEqual(@as(?u32, exp), got);
    }
    // Five blocks register at offset 0 (entry, three empty landings and
    // the unreachable block): counted by name, as in registration.
    try std.testing.expectEqual(@as(u64, 5), h.disp.coverage_generator.zero_offset_blocks);
    var cumulative: [12]u64 = @splat(0);
    try expectCounts(&h, &cumulative);

    // Independent oracle: the interpreter computes the same results
    // with no JIT and no coverage involved.
    {
        var imod = try zygos.parseAndValidate(allocator, &fixture_wasm);
        defer imod.deinit();
        var istore = zygos.Store.init(allocator);
        defer istore.deinit();
        var ilinker = zygos.Linker.init(allocator);
        defer ilinker.deinit();
        const iinst = try zygos.instantiate(allocator, &istore, &imod, &ilinker);
        defer iinst.deinit();
        istore.active_instance = iinst;
        var args = [_]zygos.Value{.{ .i32 = 7 }};
        var results: [1]zygos.Value = undefined;
        try iinst.invoke(0, &args, &results);
        try std.testing.expectEqual(@as(i32, 5), results[0].i32);
        args[0] = .{ .i32 = 1 };
        try iinst.invoke(0, &args, &results);
        try std.testing.expectEqual(@as(i32, 0), results[0].i32);
    }

    try std.testing.expectEqual(@as(i64, 5), try h.disp.invoke(&h.store, 0, &.{7}));
    addInto(&cumulative, &oracle_run7);
    try expectCounts(&h, &cumulative);

    try std.testing.expectEqual(@as(i64, 0), try h.disp.invoke(&h.store, 0, &.{1}));
    addInto(&cumulative, &oracle_run1);
    try expectCounts(&h, &cumulative);

    try std.testing.expectEqual(@as(i64, 5), try h.disp.invoke(&h.store, 0, &.{7}));
    try std.testing.expectEqual(@as(i64, 5), try h.disp.invoke(&h.store, 0, &.{7}));
    addInto(&cumulative, &oracle_run7);
    addInto(&cumulative, &oracle_run7);
    try expectCounts(&h, &cumulative);

    // The exported report carries the same counts in its exact
    // per-block ZB lines, keyed by block id, so the five blocks that
    // share offset 0 stay distinct (the old DA-only export merged
    // them by offset).
    var report_aw: std.Io.Writer.Allocating = .init(allocator);
    defer report_aw.deinit();
    try h.disp.coverage_generator.exportReport(&report_aw.writer, "fixture.wasm");
    const out = report_aw.written();

    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "# zygos-jit-coverage format=1\n"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "# module=fixture.wasm\n"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "# functions=1 blocks=12 hit-blocks=10\n"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "# orphan-hits=0 zero-offset-blocks=5\n"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "# promoted-functions=0\n"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "SF:fixture.wasm:func 0\n"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "ZP:0\n"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "LF:12\n"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "LH:10\n"));

    var zb_count: usize = 0;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "ZB:")) continue;
        const rest = line[3..];
        const c1 = std.mem.indexOfScalar(u8, rest, ',').?;
        const rest2 = rest[c1 + 1 ..];
        const c2 = std.mem.indexOfScalar(u8, rest2, ',').?;
        const bb = try std.fmt.parseInt(u32, rest[0..c1], 10);
        const off = try std.fmt.parseInt(u32, rest2[0..c2], 10);
        const cnt = try std.fmt.parseInt(u64, rest2[c2 + 1 ..], 10);
        try std.testing.expectEqual(block_offsets[bb], off);
        try std.testing.expectEqual(cumulative[bb], cnt);
        zb_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 12), zb_count);

    // FNDA carries the function's total entry count.
    var total: u64 = 0;
    for (cumulative) |c| total += c;
    var fnda_buf: [64]u8 = undefined;
    const fnda = try std.fmt.bufPrint(&fnda_buf, "FNDA:{d},func 0\n", .{total});
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, fnda));
}

test "coverage promotion: the report marks the function and its counts freeze" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;

    var h: Harness = undefined;
    try h.init(allocator, true);
    defer h.deinit(allocator);
    if (h.disp.jit_mem.interpreter_fallback) return;

    try std.testing.expectEqual(@as(i64, 5), try h.disp.invoke(&h.store, 0, &.{7}));
    var before: [12]u64 = @splat(0);
    for (&before, 0..) |*b, bb| {
        b.* = h.disp.coverage_generator.getBlockCount(0, @intCast(bb)).?;
    }
    try std.testing.expect(!h.disp.coverage_generator.isFunctionPromoted(0));

    try h.disp.optimizeFunction(&h.store, 0);
    try std.testing.expect(h.disp.coverage_generator.isFunctionPromoted(0));

    // Execution continues after promotion and returns the same
    // result, but no block count moves: the optimizing tier emits
    // no entry increments, which is exactly the freeze the U2 bench
    // measured in long runs (counts stopping at 30 calls x 999).
    try std.testing.expectEqual(@as(i64, 5), try h.disp.invoke(&h.store, 0, &.{7}));
    for (before, 0..) |exp, bb| {
        try std.testing.expectEqual(@as(?u64, exp), h.disp.coverage_generator.getBlockCount(0, @intCast(bb)));
    }

    var report_aw: std.Io.Writer.Allocating = .init(allocator);
    defer report_aw.deinit();
    try h.disp.coverage_generator.exportReport(&report_aw.writer, "fixture.wasm");
    const out = report_aw.written();
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "# promoted-functions=1\n"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "ZP:1\n"));
}

test "coverage off: emitted bytes are identical to the plain compile" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;

    // constant_time pins the emission inputs that vary between
    // compiles (no spraying pass, deterministic RX sled), so any byte
    // difference between the two compiles is the coverage switch's
    // own doing.
    var mod_plain = try zygos.parseAndValidate(allocator, &fixture_wasm);
    defer mod_plain.deinit();
    const d_plain = try zygos.jit.impl.compileModuleJit(allocator, &mod_plain, true);
    defer {
        d_plain.deinit();
        allocator.destroy(d_plain);
    }

    var mod_off = try zygos.parseAndValidate(allocator, &fixture_wasm);
    defer mod_off.deinit();
    const d_off = try zygos.jit.impl.compileModuleJitWithCoverage(allocator, &mod_off, true, false);
    defer {
        d_off.deinit();
        allocator.destroy(d_off);
    }

    var mod_on = try zygos.parseAndValidate(allocator, &fixture_wasm);
    defer mod_on.deinit();
    const d_on = try zygos.jit.impl.compileModuleJitWithCoverage(allocator, &mod_on, true, true);
    defer {
        d_on.deinit();
        allocator.destroy(d_on);
    }

    if (d_plain.jit_mem.interpreter_fallback or d_off.jit_mem.interpreter_fallback or d_on.jit_mem.interpreter_fallback) return;

    try std.testing.expectEqual(@as(usize, 0), d_off.coverage_generator.blocks.count());
    try std.testing.expectEqual(d_plain.compiled_funcs.items.len, d_off.compiled_funcs.items.len);
    try std.testing.expectEqual(d_plain.compiled_funcs.items.len, d_on.compiled_funcs.items.len);

    for (d_plain.compiled_funcs.items) |f_plain| {
        var f_off: ?zygos.jit.impl.JitCompiledFunc = null;
        var f_on: ?zygos.jit.impl.JitCompiledFunc = null;
        for (d_off.compiled_funcs.items) |f| {
            if (f.func_idx == f_plain.func_idx) f_off = f;
        }
        for (d_on.compiled_funcs.items) |f| {
            if (f.func_idx == f_plain.func_idx) f_on = f;
        }
        try std.testing.expect(f_off != null and f_on != null);
        if (f_plain.tier != .baseline) continue;

        // Off: byte for byte the plain compile's code.
        try std.testing.expectEqual(f_plain.code_size, f_off.?.code_size);
        const plain_bytes = d_plain.jit_mem.ptr[f_plain.code_offset .. f_plain.code_offset + f_plain.code_size];
        const off_bytes = d_off.jit_mem.ptr[f_off.?.code_offset .. f_off.?.code_offset + f_off.?.code_size];
        try std.testing.expect(std.mem.eql(u8, plain_bytes, off_bytes));

        // On: exactly one 21-byte entry sequence per registered block
        // of the function, nothing else changes size.
        var blocks_of_func: u64 = 0;
        var bit = d_on.coverage_generator.blocks.iterator();
        while (bit.next()) |entry| {
            if (entry.value_ptr.function_index == f_plain.func_idx) blocks_of_func += 1;
        }
        try std.testing.expect(blocks_of_func > 0);
        try std.testing.expectEqual(f_off.?.code_size + 21 * blocks_of_func, f_on.?.code_size);
        std.debug.print("[coverage-entry] func {d}: off={d} bytes, on={d} bytes (+{d} for {d} blocks)\n", .{
            f_plain.func_idx, f_off.?.code_size, f_on.?.code_size, f_on.?.code_size - f_off.?.code_size, blocks_of_func,
        });
    }
}

fn expectedRun(n: i32) i32 {
    var acc: i32 = 0;
    var i: i32 = 0;
    while (i < n) : (i += 1) {
        // The fixture's guard: i == 999 leaves the block before the
        // accumulator update.
        if (i == 999) break;
        if (@rem(i, 3) == 0) acc +%= i else acc -%= 1;
    }
    return acc;
}

fn benchConfig() struct { iters: i32, warmup_calls: usize, measured_calls: usize, reps: usize } {
    // iters stays below the fixture's guard value (999), so every call
    // runs exactly iters iterations and the loop header count per call
    // is exactly iters. Calls per harness stay small on purpose: the
    // dispatcher's hotness machinery moves a hot function off the
    // baseline tier (measured on this bench: the counts froze after
    // 30 calls x 999 iterations in a ReleaseFast run), and the
    // optimizing path carries no entry increments in this unit, so a
    // long-lived harness would silently stop measuring the baseline.
    // benchOne asserts the full expected header count, which turns
    // any such move into a loud failure instead.
    if (std.c.getenv("ZYGOS_COVERAGE_BENCH") != null) {
        return .{ .iters = 999, .warmup_calls = 1, .measured_calls = 8, .reps = 7 };
    }
    return .{ .iters = 999, .warmup_calls = 1, .measured_calls = 4, .reps = 3 };
}

fn benchOne(
    allocator: std.mem.Allocator,
    coverage: bool,
    cfg: anytype,
) !u64 {
    var h: Harness = undefined;
    try h.init(allocator, coverage);
    defer h.deinit(allocator);
    if (h.disp.jit_mem.interpreter_fallback) return 0;

    const want: i64 = expectedRun(cfg.iters);
    for (0..cfg.warmup_calls) |_| {
        try std.testing.expectEqual(want, try h.disp.invoke(&h.store, 0, &.{cfg.iters}));
    }
    const t0 = zygos.telemetry.getNsTimestamp();
    for (0..cfg.measured_calls) |_| {
        try std.testing.expectEqual(want, try h.disp.invoke(&h.store, 0, &.{cfg.iters}));
    }
    const t1 = zygos.telemetry.getNsTimestamp();
    const total_ns = t1 - t0;
    if (coverage) {
        // The loop header block (2) must have counted every iteration
        // of every call so far, warm-up included.
        const calls: u64 = cfg.warmup_calls + cfg.measured_calls;
        const header = h.disp.coverage_generator.getBlockCount(0, 2).?;
        try std.testing.expectEqual(calls * @as(u64, @intCast(cfg.iters)), header);
    } else {
        try std.testing.expectEqual(@as(usize, 0), h.disp.coverage_generator.blocks.count());
    }
    return @as(u64, @intCast(total_ns)) / cfg.measured_calls;
}

test "coverage entry cost: baseline on vs off (printed samples, no timing assertions)" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;
    const cfg = benchConfig();

    var on_samples: [7]u64 = @splat(0);
    var off_samples: [7]u64 = @splat(0);
    for (0..cfg.reps) |rep| {
        // Alternate which configuration runs first on each rep.
        if (rep % 2 == 0) {
            on_samples[rep] = try benchOne(allocator, true, cfg);
            off_samples[rep] = try benchOne(allocator, false, cfg);
        } else {
            off_samples[rep] = try benchOne(allocator, false, cfg);
            on_samples[rep] = try benchOne(allocator, true, cfg);
        }
        if (on_samples[rep] == 0 or off_samples[rep] == 0) return; // interpreter fallback
    }

    const on_sorted = blk: {
        var a = on_samples;
        std.mem.sort(u64, a[0..cfg.reps], {}, std.sort.asc(u64));
        break :blk a;
    };
    const off_sorted = blk: {
        var a = off_samples;
        std.mem.sort(u64, a[0..cfg.reps], {}, std.sort.asc(u64));
        break :blk a;
    };
    const on_med = on_sorted[cfg.reps / 2];
    const off_med = off_sorted[cfg.reps / 2];
    std.debug.print("[coverage-bench] iters_per_call={d} calls_per_sample={d} reps={d}\n", .{ cfg.iters, cfg.measured_calls, cfg.reps });
    for (0..cfg.reps) |rep| {
        std.debug.print("[coverage-bench] rep {d}: on={d} ns/call off={d} ns/call\n", .{ rep, on_samples[rep], off_samples[rep] });
    }
    std.debug.print("[coverage-bench] median on={d} ns/call off={d} ns/call delta={d} ns/call\n", .{ on_med, off_med, @as(i64, @intCast(on_med)) - @as(i64, @intCast(off_med)) });
}

test "coverage export: two exports of the same state are byte-identical" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;

    var h: Harness = undefined;
    try h.init(allocator, true);
    defer h.deinit(allocator);
    if (h.disp.jit_mem.interpreter_fallback) return;

    _ = try h.disp.invoke(&h.store, 0, &.{7});

    var first: std.Io.Writer.Allocating = .init(allocator);
    defer first.deinit();
    try h.disp.coverage_generator.exportReport(&first.writer, "fixture.wasm");
    var second: std.Io.Writer.Allocating = .init(allocator);
    defer second.deinit();
    try h.disp.coverage_generator.exportReport(&second.writer, "fixture.wasm");
    try std.testing.expectEqualSlices(u8, first.written(), second.written());
}
