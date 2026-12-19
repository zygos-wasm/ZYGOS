//! Registration tests for the JIT code coverage generator owner
//! (JitDispatcher.enable_jit_coverage / coverage_generator).
//!
//! The fixture module's block map is derived by hand from its bytes and
//! from the CFG builder's block creation order:
//!
//! func 0 (param i32) (result i32):
//!   local.get 0; i32.const 10; i32.gt_s; if (result i32)
//!     { i32.const 42 } else { i32.const 200 }
//!   body pcs: local.get @0, i32.const @2, i32.gt_s @4, if @5,
//!     i32.const 42 @7, else @9, i32.const 200 @10, end @13, end @14
//!   blocks: 0 = entry (local.get .. branch_if), 1 = then arm
//!     (i32.const 42, mov), 2 = else arm (i32.const 200, mov),
//!     3 = merge (ret)
//! func 1 (result i32): i32.const 7
//!   body pcs: i32.const @0, end @2
//!   blocks: 0 = entry (i32.const, ret)
//!
//! A block's start offset is the WASM pc of its first instruction: the
//! builder stamps every instruction with its decode pc but leaves
//! BasicBlock.wasm_pc at 0, so the expected offsets below are the
//! first-instruction pcs read off the byte layout. Both entry blocks
//! legitimately start at pc 0, which is also the unset sentinel value:
//! the generator counts registrations at offset 0 (zero_offset_blocks)
//! instead of silently treating the sentinel as a located offset.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const fixture_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x0A, 0x02, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x60, 0x00, 0x01, 0x7F, 0x03, 0x03, 0x02, 0x00,
    0x01, 0x0A, 0x17, 0x02, 0x10, 0x00, 0x20, 0x00,
    0x41, 0x0A, 0x4A, 0x04, 0x7F, 0x41, 0x2A, 0x05,
    0x41, 0xC8, 0x01, 0x0B, 0x0B, 0x04, 0x00, 0x41,
    0x07, 0x0B,
};

const ExpectedBlock = struct {
    func_idx: u32,
    bb_id: u32,
    offset: u32,
};

// Hand-derived from the fixture bytes: (func, block, first-instr pc).
const expected_blocks = [_]ExpectedBlock{
    .{ .func_idx = 0, .bb_id = 0, .offset = 0 },
    .{ .func_idx = 0, .bb_id = 1, .offset = 7 },
    .{ .func_idx = 0, .bb_id = 2, .offset = 10 },
    .{ .func_idx = 0, .bb_id = 3, .offset = 14 },
    .{ .func_idx = 1, .bb_id = 0, .offset = 0 },
};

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

fn blockLess(_: void, a: ExpectedBlock, b: ExpectedBlock) bool {
    if (a.func_idx != b.func_idx) return a.func_idx < b.func_idx;
    return a.bb_id < b.bb_id;
}

test "coverage on: registry holds exactly the hand-derived block map" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;

    var h: Harness = undefined;
    try h.init(allocator, true);
    defer h.deinit(allocator);

    try std.testing.expect(h.disp.enable_jit_coverage);

    var found: [expected_blocks.len]ExpectedBlock = undefined;
    var n: usize = 0;
    var it = h.disp.coverage_generator.blocks.iterator();
    while (it.next()) |entry| {
        const b = entry.value_ptr.*;
        try std.testing.expect(n < found.len);
        found[n] = .{ .func_idx = b.function_index, .bb_id = b.basic_block_id, .offset = b.bytecode_offset };
        n += 1;
    }
    try std.testing.expectEqual(expected_blocks.len, n);
    std.mem.sort(ExpectedBlock, found[0..n], {}, blockLess);
    for (expected_blocks, found) |exp, got| {
        try std.testing.expectEqual(exp.func_idx, got.func_idx);
        try std.testing.expectEqual(exp.bb_id, got.bb_id);
        try std.testing.expectEqual(exp.offset, got.offset);
    }
    // Registration alone records no hits.
    for (expected_blocks) |exp| {
        try std.testing.expectEqual(@as(?u64, 0), h.disp.coverage_generator.getBlockCount(exp.func_idx, exp.bb_id));
    }

    // Both entry blocks start at pc 0; the guard counts them by name.
    try std.testing.expectEqual(@as(u64, 2), h.disp.coverage_generator.zero_offset_blocks);
    try std.testing.expectEqual(@as(u64, 0), h.disp.coverage_generator.orphan_hits);

    // Registration does not change execution.
    try std.testing.expectEqual(@as(i64, 42), try h.disp.invoke(&h.store, 0, &.{50}));
    try std.testing.expectEqual(@as(i64, 200), try h.disp.invoke(&h.store, 0, &.{3}));
    try std.testing.expectEqual(@as(i64, 7), try h.disp.invoke(&h.store, 1, &.{}));
}

test "coverage off: nothing is registered and execution is unchanged" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;

    var h: Harness = undefined;
    try h.init(allocator, false);
    defer h.deinit(allocator);

    try std.testing.expect(!h.disp.enable_jit_coverage);
    try std.testing.expectEqual(@as(usize, 0), h.disp.coverage_generator.blocks.count());
    try std.testing.expectEqual(@as(u64, 0), h.disp.coverage_generator.zero_offset_blocks);
    try std.testing.expectEqual(@as(u64, 0), h.disp.coverage_generator.orphan_hits);

    try std.testing.expectEqual(@as(i64, 42), try h.disp.invoke(&h.store, 0, &.{50}));
    try std.testing.expectEqual(@as(i64, 200), try h.disp.invoke(&h.store, 0, &.{3}));
    try std.testing.expectEqual(@as(i64, 7), try h.disp.invoke(&h.store, 1, &.{}));
}

test "coverage: recompile through tier promotion keeps the registry cumulative" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;

    var h: Harness = undefined;
    try h.init(allocator, true);
    defer h.deinit(allocator);
    if (h.disp.jit_mem.interpreter_fallback) return;

    h.disp.coverage_generator.recordHit(0, 1);
    h.disp.coverage_generator.recordHit(0, 1);
    h.disp.coverage_generator.recordHit(0, 1);

    try h.disp.optimizeFunction(&h.store, 0);

    // The recompile really happened (func 0 now sits on the optimizing
    // tier) and it re-registered the same blocks: no new entries, and
    // the hits recorded before the recompile were not zeroed.
    var tier_of_func0: ?zygos.jit.impl.JitTier = null;
    for (h.disp.compiled_funcs.items) |f| {
        if (f.func_idx == 0) tier_of_func0 = f.tier;
    }
    try std.testing.expectEqual(@as(?zygos.jit.impl.JitTier, .optimizing), tier_of_func0);
    try std.testing.expectEqual(expected_blocks.len, h.disp.coverage_generator.blocks.count());
    var entry01: ?zygos.jit.coverage.JitCodeCoverageGenerator.BlockCoverage = null;
    var it = h.disp.coverage_generator.blocks.iterator();
    while (it.next()) |entry| {
        const b = entry.value_ptr.*;
        if (b.function_index == 0 and b.basic_block_id == 1) entry01 = b;
    }
    try std.testing.expect(entry01 != null);
    try std.testing.expectEqual(@as(?u64, 3), h.disp.coverage_generator.getBlockCount(0, 1));
    try std.testing.expectEqual(@as(u32, 7), entry01.?.bytecode_offset);
}
