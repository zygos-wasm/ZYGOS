//! Wiring tests for the production formal export caller
//! (JitDispatcher.enable_formal_export / formal_exporter).
//!
//! The fixture module's projection is derived by hand from its bytes
//! and from the CFG builder's emission rules (cfg/builder.zig,
//! cfg/blocks.zig):
//!
//! func 0 (param i32) (result i32):
//!   local.get 0; i32.const 10; i32.add; i32.eqz; if (result i32)
//!     { i32.const 42 } else { i32.const 200 }
//!   block 0: load_local, const_i32, i32_add, i32_eqz, branch_if
//!     -> ops [add, branch 1, branch 2]
//!     unrepresentable: load_local, const_i32, i32_eqz
//!   block 1 (then arm): const_i32, mov -> ops [branch 3]
//!   block 2 (else arm): const_i32, mov -> ops [branch 3]
//!   block 3 (merge): ret -> ops []
//!   totals: 4 blocks, 2 projected, 4 branch edges, 8 unrepresentable
//!     (load_local 1, const_i32 3, i32_eqz 1, mov 2, ret 1) of 10
//! func 1 (result i32): i32.const 7
//!   block 0: const_i32, ret -> ops []
//!   totals: 1 block, 0 projected, 0 edges, 2 unrepresentable of 2
//!
//! The builder carries an if arm's value into the merge through a mov
//! into the if's result vreg (no phi instruction), and the function
//! end appends the ret instruction to the merge block.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const formal = zygos.formal_lean4;

const fixture_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x0A, 0x02, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x60, 0x00, 0x01, 0x7F, 0x03, 0x03, 0x02, 0x00,
    0x01, 0x0A, 0x18, 0x02, 0x11, 0x00, 0x20, 0x00,
    0x41, 0x0A, 0x6A, 0x45, 0x04, 0x7F, 0x41, 0x2A,
    0x05, 0x41, 0xC8, 0x01, 0x0B, 0x0B, 0x04, 0x00,
    0x41, 0x07, 0x0B,
};

const Harness = struct {
    mod: zygos.Module,
    store: zygos.Store,
    linker: zygos.Linker,
    inst: *zygos.Instance,
    disp: *zygos.jit.impl.JitDispatcher,

    fn init(self: *Harness, allocator: std.mem.Allocator, formal_export: bool) !void {
        self.mod = try zygos.parseAndValidate(allocator, &fixture_wasm);
        errdefer self.mod.deinit();
        self.store = zygos.Store.init(allocator);
        errdefer self.store.deinit();
        self.linker = zygos.Linker.init(allocator);
        errdefer self.linker.deinit();
        self.inst = try zygos.instantiate(allocator, &self.store, &self.mod, &self.linker);
        errdefer self.inst.deinit();
        self.store.active_instance = self.inst;
        self.disp = try zygos.jit.impl.compileModuleJitWithFormalExport(allocator, &self.mod, false, formal_export);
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

test "formal export on: module compiles into a kernel-checked artifact with a closed report" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;
    try std.testing.expect(formal.Lean4CiPipeline.isLeanAvailable(allocator));

    var h: Harness = undefined;
    try h.init(allocator, true);
    defer h.deinit(allocator);

    try std.testing.expect(h.disp.enable_formal_export);
    const owner = &h.disp.formal_exporter;

    // One report per function, in compile order, matching the
    // hand-derived projection of the fixture bytes.
    try std.testing.expectEqual(@as(usize, 2), owner.func_reports.items.len);
    try std.testing.expectEqual(@as(usize, 0), owner.skipped_recompiles);

    const r0 = owner.reportForFunc(0) orelse return error.MissingFuncReport;
    try std.testing.expectEqual(@as(usize, 4), r0.blocks_exported);
    try std.testing.expectEqual(@as(usize, 2), r0.instructions_projected);
    try std.testing.expectEqual(@as(usize, 4), r0.branch_edges);
    try std.testing.expectEqual(@as(usize, 8), r0.unrepresentableTotal());
    try std.testing.expectEqual(@as(usize, 1), r0.countFor(.load_local));
    try std.testing.expectEqual(@as(usize, 3), r0.countFor(.const_i32));
    try std.testing.expectEqual(@as(usize, 1), r0.countFor(.i32_eqz));
    try std.testing.expectEqual(@as(usize, 2), r0.countFor(.mov));
    try std.testing.expectEqual(@as(usize, 1), r0.countFor(.ret));
    // The accounting closes per function: projected + counted = built.
    try std.testing.expectEqual(@as(usize, 10), r0.instructions_projected + r0.unrepresentableTotal());

    const r1 = owner.reportForFunc(1) orelse return error.MissingFuncReport;
    try std.testing.expectEqual(@as(usize, 1), r1.blocks_exported);
    try std.testing.expectEqual(@as(usize, 0), r1.instructions_projected);
    try std.testing.expectEqual(@as(usize, 0), r1.branch_edges);
    try std.testing.expectEqual(@as(usize, 2), r1.unrepresentableTotal());
    try std.testing.expectEqual(@as(usize, 1), r1.countFor(.const_i32));
    try std.testing.expectEqual(@as(usize, 1), r1.countFor(.ret));

    // The module-level aggregates are the sum over the two reports.
    try std.testing.expectEqual(@as(usize, 5), owner.totalBlocks());
    try std.testing.expectEqual(@as(usize, 2), owner.totalProjected());
    try std.testing.expectEqual(@as(usize, 10), owner.unrepresentableTotal());
    try std.testing.expectEqual(@as(usize, 4), owner.countFor(.const_i32));

    // The artifact holds exactly the derived block definitions and is
    // accepted whole by the real Lean kernel.
    const code = owner.getLeanCode();
    try std.testing.expect(std.mem.indexOf(u8, code, "def block_0_0 : SSABlock := { id := 0, ops := [SSAOp.add, SSAOp.branch 1, SSAOp.branch 2] }") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "def block_0_1 : SSABlock := { id := 1, ops := [SSAOp.branch 3] }") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "def block_0_2 : SSABlock := { id := 2, ops := [SSAOp.branch 3] }") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "def block_0_3 : SSABlock := { id := 3, ops := [] }") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "def block_1_0 : SSABlock := { id := 0, ops := [] }") != null);
    try std.testing.expect(try formal.Lean4CiPipeline.runLean4Stdin(allocator, code));

    // Export does not change execution.
    try std.testing.expectEqual(@as(i64, 42), try h.disp.invoke(&h.store, 0, &.{-10}));
    try std.testing.expectEqual(@as(i64, 200), try h.disp.invoke(&h.store, 0, &.{3}));
    try std.testing.expectEqual(@as(i64, 7), try h.disp.invoke(&h.store, 1, &.{}));
}

test "formal export off: no artifact, no reports, execution unchanged" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;

    var h: Harness = undefined;
    try h.init(allocator, false);
    defer h.deinit(allocator);

    try std.testing.expect(!h.disp.enable_formal_export);
    try std.testing.expectEqual(@as(usize, 0), h.disp.formal_exporter.func_reports.items.len);
    try std.testing.expectEqual(@as(usize, 0), h.disp.formal_exporter.getLeanCode().len);
    try std.testing.expectEqual(@as(usize, 0), h.disp.formal_exporter.unrepresentableTotal());
    try std.testing.expectEqual(@as(usize, 0), h.disp.formal_exporter.skipped_recompiles);

    try std.testing.expectEqual(@as(i64, 42), try h.disp.invoke(&h.store, 0, &.{-10}));
    try std.testing.expectEqual(@as(i64, 200), try h.disp.invoke(&h.store, 0, &.{3}));
    try std.testing.expectEqual(@as(i64, 7), try h.disp.invoke(&h.store, 1, &.{}));
}

test "formal export: tier promotion does not re-export a compiled function" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;
    try std.testing.expect(formal.Lean4CiPipeline.isLeanAvailable(allocator));

    var h: Harness = undefined;
    try h.init(allocator, true);
    defer h.deinit(allocator);
    if (h.disp.jit_mem.interpreter_fallback) return;

    const before = try allocator.dupe(u8, h.disp.formal_exporter.getLeanCode());
    defer allocator.free(before);

    try h.disp.optimizeFunction(&h.store, 0);

    // The recompile really happened (func 0 now sits on the optimizing
    // tier) and it reached the export hook again, but the function was
    // not exported twice: a second export would redefine the same Lean
    // names in one artifact and the kernel would reject it.
    var tier_of_func0: ?zygos.jit.impl.JitTier = null;
    for (h.disp.compiled_funcs.items) |f| {
        if (f.func_idx == 0) tier_of_func0 = f.tier;
    }
    try std.testing.expectEqual(@as(?zygos.jit.impl.JitTier, .optimizing), tier_of_func0);
    try std.testing.expect(h.disp.formal_exporter.skipped_recompiles >= 1);
    try std.testing.expectEqual(@as(usize, 2), h.disp.formal_exporter.func_reports.items.len);
    try std.testing.expectEqualStrings(before, h.disp.formal_exporter.getLeanCode());
    try std.testing.expect(try formal.Lean4CiPipeline.runLean4Stdin(allocator, h.disp.formal_exporter.getLeanCode()));
}

// ---------------------------------------------------------------------
// Cost measurement: module compile time with the switch on vs off.
// Printed samples only, no timing assertions (the house bench pattern).

fn appendLeb(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: usize) !void {
    var v = value;
    while (true) {
        var byte: u8 = @intCast(v & 0x7F);
        v >>= 7;
        if (v != 0) byte |= 0x80;
        try out.append(allocator, byte);
        if (v == 0) break;
    }
}

fn appendSection(out: *std.ArrayList(u8), allocator: std.mem.Allocator, id: u8, payload: []const u8) !void {
    try out.append(allocator, id);
    try appendLeb(out, allocator, payload.len);
    try out.appendSlice(allocator, payload);
}

/// A wider module for the cost bench: four (i32) -> i32 functions over
/// one memory, each a straight-line chain of 151 loads and 150 adds
/// (453 CFG instructions per function, 301 of them projected).
fn buildBenchModule(allocator: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    try appendSection(&out, allocator, 1, &.{ 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F });
    try appendSection(&out, allocator, 3, &.{ 0x04, 0x00, 0x00, 0x00, 0x00 });
    try appendSection(&out, allocator, 5, &.{ 0x01, 0x00, 0x01 });

    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(allocator);
    try code.append(allocator, 0x04);
    for (0..4) |_| {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(allocator);
        try body.append(allocator, 0x00);
        try body.appendSlice(allocator, &.{ 0x20, 0x00, 0x28, 0x02, 0x00 });
        for (0..150) |_| {
            try body.appendSlice(allocator, &.{ 0x20, 0x00, 0x28, 0x02, 0x00, 0x6A });
        }
        try body.append(allocator, 0x0B);
        try appendLeb(&code, allocator, body.items.len);
        try code.appendSlice(allocator, body.items);
    }
    try appendSection(&out, allocator, 10, code.items);
    return out.toOwnedSlice(allocator);
}

fn benchCompile(allocator: std.mem.Allocator, mod: *const zygos.Module, on: bool, compiles: usize) !u64 {
    var disps: std.ArrayList(*zygos.jit.impl.JitDispatcher) = .empty;
    defer disps.deinit(allocator);
    errdefer {
        for (disps.items) |d| {
            d.deinit();
            allocator.destroy(d);
        }
    }
    const t0 = zygos.telemetry.getNsTimestamp();
    for (0..compiles) |_| {
        try disps.append(allocator, try zygos.jit.impl.compileModuleJitWithFormalExport(allocator, mod, false, on));
    }
    const t1 = zygos.telemetry.getNsTimestamp();
    for (disps.items) |d| {
        d.deinit();
        allocator.destroy(d);
    }
    disps.clearRetainingCapacity();
    return @as(u64, @intCast(t1 - t0)) / @as(u64, @intCast(compiles));
}

test "formal export cost: module compile on vs off (printed samples, no timing assertions)" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;

    const wasm = try buildBenchModule(allocator);
    defer allocator.free(wasm);
    var mod = try zygos.parseAndValidate(allocator, wasm);
    defer mod.deinit();

    const reps: usize = 5;
    const compiles: usize = 8;
    var on_samples: [5]u64 = @splat(0);
    var off_samples: [5]u64 = @splat(0);
    for (0..reps) |rep| {
        // Alternate which configuration runs first on each rep.
        if (rep % 2 == 0) {
            on_samples[rep] = try benchCompile(allocator, &mod, true, compiles);
            off_samples[rep] = try benchCompile(allocator, &mod, false, compiles);
        } else {
            off_samples[rep] = try benchCompile(allocator, &mod, false, compiles);
            on_samples[rep] = try benchCompile(allocator, &mod, true, compiles);
        }
    }

    // Evidence of what one on-compile produced (printed, not asserted):
    // the bench module projects 4 blocks / 1204 instructions and counts
    // 608 unrepresentable (604 load_local + 4 ret).
    const probe = try zygos.jit.impl.compileModuleJitWithFormalExport(allocator, &mod, false, true);
    defer {
        probe.deinit();
        allocator.destroy(probe);
    }
    std.debug.print("[formal-export-bench] one on-compile: blocks={d} projected={d} unrepresentable={d} artifact_bytes={d}\n", .{
        probe.formal_exporter.totalBlocks(),
        probe.formal_exporter.totalProjected(),
        probe.formal_exporter.unrepresentableTotal(),
        probe.formal_exporter.getLeanCode().len,
    });

    const on_sorted = blk: {
        var a = on_samples;
        std.mem.sort(u64, a[0..reps], {}, std.sort.asc(u64));
        break :blk a;
    };
    const off_sorted = blk: {
        var a = off_samples;
        std.mem.sort(u64, a[0..reps], {}, std.sort.asc(u64));
        break :blk a;
    };
    const on_med = on_sorted[reps / 2];
    const off_med = off_sorted[reps / 2];
    std.debug.print("[formal-export-bench] compiles_per_sample={d} reps={d}\n", .{ compiles, reps });
    for (0..reps) |rep| {
        std.debug.print("[formal-export-bench] rep {d}: on={d} ns/module off={d} ns/module\n", .{ rep, on_samples[rep], off_samples[rep] });
    }
    std.debug.print("[formal-export-bench] median on={d} ns/module off={d} ns/module delta={d} ns/module\n", .{ on_med, off_med, @as(i64, @intCast(on_med)) - @as(i64, @intCast(off_med)) });
}
