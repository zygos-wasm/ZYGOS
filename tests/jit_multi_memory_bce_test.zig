const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const bce = zygos.jit_impl.bce;
const ssa = zygos.jit_impl.ssa;
const ControlFlowGraph = zygos.jit_impl.ControlFlowGraph;
const bounds_check = zygos.vm.bounds_check;

// Multi-memory module:
//   mem 0: min 256 pages (16 MiB), no max
//   mem 1: min 1 page (64 KiB), no max
// Exports:
//   0: read_mem1_inbounds() -> i32        : i32.load mem=1 offset=0 at addr 0
//   1: write_mem1_inbounds(v: i32)        : i32.store mem=1 offset=4 at addr 0
//   2: read_oob_static() -> i32           : i32.load mem=1 offset=4 at addr 65532 (end=65540)
//   3: write_oob_static(v: i32)           : i32.store mem=1 offset=4 at addr 65532 (end=65540)
//   4: read_oob_redundant(a: i32) -> i32  : i32.load mem=0 offset=4(a); drop; i32.load mem=1 offset=4(a)
//   5: write_oob_redundant(a: i32, v: i32): i32.load mem=0 offset=4(a); drop; i32.store mem=1 offset=4(a, v)
const multi_mem_module = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    // Type section (id=1): 4 function types
    0x01, 0x13, 0x04,
    0x60, 0x00, 0x01, 0x7F, // 0: () -> i32
    0x60, 0x01, 0x7F, 0x00, // 1: (i32) -> ()
    0x60, 0x01, 0x7F, 0x01, 0x7F, // 2: (i32) -> i32
    0x60, 0x02, 0x7F, 0x7F, 0x00, // 3: (i32, i32) -> ()
    // Function section (id=3): 6 functions
    0x03, 0x07, 0x06, 0x00, 0x01,
    0x00, 0x01, 0x02, 0x03,
    // Memory section (id=5): 2 memories (min=256, min=1)
    0x05,
    0x06, 0x02,
    0x00, 0x80, 0x02, // mem 0: min=256
    0x00, 0x01, // mem 1: min=1
    // Export section (id=7): 6 function exports
    0x07, 0x1F,
    0x06, 0x02,
    'r',  '0',
    0x00, 0x00,
    0x02, 'w',
    '0',  0x00,
    0x01, 0x02,
    'r',  's',
    0x00, 0x02,
    0x02, 'w',
    's',  0x00,
    0x03, 0x02,
    'r',  'r',
    0x00, 0x04,
    0x02, 'w',
    'r',  0x00,
    0x05,
    // Code section (id=10)
    0x0A,
    0x4D, 0x06,
    // func 0 (r0): i32.const 0; i32.load align=2|0x40 mem=1 off=0; end
    0x08, 0x00,
    0x41, 0x00,
    0x28, 0x42,
    0x01, 0x00,
    0x0B,
    // func 1 (w0): i32.const 0; local.get 0; i32.store align=2|0x40 mem=1 off=4; end
    0x0A,
    0x00, 0x41,
    0x00, 0x20,
    0x00, 0x36,
    0x42, 0x01,
    0x04, 0x0B,
    // func 2 (rs): i32.const 65532; i32.load align=2|0x40 mem=1 off=4; end
    0x0A, 0x00,
    0x41, 0xFC,
    0xFF, 0x03,
    0x28, 0x42,
    0x01, 0x04,
    0x0B,
    // func 3 (ws): i32.const 65532; local.get 0; i32.store align=2|0x40 mem=1 off=4; end
    0x0C,
    0x00, 0x41,
    0xFC, 0xFF,
    0x03, 0x20,
    0x00, 0x36,
    0x42, 0x01,
    0x04, 0x0B,
    // func 4 (rr): local.get 0; i32.load mem=0 off=4; drop; local.get 0; i32.load mem=1 off=4; end
    0x0E, 0x00,
    0x20, 0x00,
    0x28, 0x02,
    0x04, 0x1A,
    0x20, 0x00,
    0x28, 0x42,
    0x01, 0x04,
    0x0B,
    // func 5 (wr): local.get 0; i32.load mem=0 off=4; drop; local.get 0; local.get 1; i32.store mem=1 off=4; end
    0x10,
    0x00, 0x20,
    0x00, 0x28,
    0x02, 0x04,
    0x1A, 0x20,
    0x00, 0x20,
    0x01, 0x36,
    0x42, 0x01,
    0x04, 0x0B,
};

// Module importing memory 0 with min=0 pages (0 bytes), no locally defined memories.
// Export "r": () -> i32 executing `i32.const 0; i32.load mem=0 off=0; end`.
const imported_zero_mem_module = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    // Type section: () -> i32
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F,
    // Import section: "e"."m" memory min=0
    0x02,
    0x08, 0x01, 0x01, 'e',  0x01, 'm',  0x02, 0x00,
    0x00,
    // Function section: 1 func (type 0)
    0x03, 0x02, 0x01, 0x00,
    // Export section: "r" -> func 0
    0x07, 0x05, 0x01,
    0x01, 'r',  0x00, 0x00,
    // Code section: i32.const 0; i32.load align=2 off=0; end
    0x0A, 0x09, 0x01, 0x07,
    0x00, 0x41, 0x00, 0x28, 0x02, 0x00, 0x0B,
};

// Multi-memory module with memory.fill on mem 1 and memory.copy from mem 0 to mem 1.
const multi_mem_bulk_module = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    // Type section: () -> ()
    0x01, 0x04, 0x01, 0x60, 0x00, 0x00,
    // Function section: 2 funcs
    0x03, 0x03,
    0x02, 0x00, 0x00,
    // Memory section: 2 memories (1 page each)
    0x05, 0x05, 0x02, 0x00, 0x01,
    0x00, 0x01,
    // Export section: "f" -> func 0 (fill mem1), "c" -> func 1 (copy mem0 -> mem1)
    0x07, 0x09, 0x02, 0x01, 'f',  0x00,
    0x00, 0x01, 'c',  0x00, 0x01,
    // Code section:
    // func 0: i32.const 0; i32.const 0x5A; i32.const 4; memory.fill 1; end
    // func 1: i32.const 8; i32.const 0; i32.const 4; memory.copy dst=1 src=0; end
    0x0A, 0x1B, 0x02,
    0x0C, 0x00, 0x41, 0x00, 0x41, 0xDA, 0x00, 0x41,
    0x04, 0xFC, 0x0B, 0x01, 0x0B, 0x0C, 0x00, 0x41,
    0x08, 0x41, 0x00, 0x41, 0x04, 0xFC, 0x0A, 0x01,
    0x00, 0x0B,
};

fn writeU32Le(mem: *zygos.vm.MemoryInstance, offset: usize, val: u32) void {
    std.mem.writeInt(u32, mem.data[offset..][0..4], val, .little);
}

fn readU32Le(mem: *const zygos.vm.MemoryInstance, offset: usize) u32 {
    return std.mem.readInt(u32, mem.data[offset..][0..4], .little);
}

fn seedSentinels(store: *zygos.vm.Store, inst: *const zygos.vm.Instance) void {
    const mem0 = &store.mems.items[inst.mem_addrs[0]];
    const mem1 = &store.mems.items[inst.mem_addrs[1]];
    @memset(mem0.data[0..16], 0);
    @memset(mem1.data[0..16], 0);
    writeU32Le(mem0, 0, 0x11111111);
    writeU32Le(mem1, 0, 0x22222222);
    writeU32Le(mem0, 65536, 0x33333333);
}

fn verifyAllFuncsOnTier(
    allocator: std.mem.Allocator,
    store: *zygos.vm.Store,
    inst: *zygos.vm.Instance,
    use_jit: bool,
    optimize: bool,
) !void {
    seedSentinels(store, inst);

    if (use_jit) {
        var dec = zygos.decoder.Decoder.init(&multi_mem_module);
        var mod_owned = try dec.decode(allocator);
        defer mod_owned.deinit();
        const disp = try zygos.jit.compileModuleJit(allocator, &mod_owned, false);
        disp.attachToStore(store);
        defer disp.detachFromStore(store);
        if (optimize) {
            for (0..6) |fi| {
                try disp.optimizeFunction(store, @intCast(fi));
                disp.lock();
                const tier = disp.compiled_funcs.items[fi].tier;
                disp.unlock();
                try std.testing.expectEqual(zygos.jit_impl.JitTier.optimizing, tier);
            }
        }
        try runTierAssertions(allocator, store, inst);
        return;
    }

    try runTierAssertions(allocator, store, inst);
}

fn runTierAssertions(
    allocator: std.mem.Allocator,
    store: *zygos.vm.Store,
    inst: *zygos.vm.Instance,
) !void {
    const mem0 = &store.mems.items[inst.mem_addrs[0]];
    const mem1 = &store.mems.items[inst.mem_addrs[1]];

    // 1. In-bounds load from mem 1 must read mem 1 sentinel, never mem 0.
    {
        const res = try inst.invokeFunctionName(allocator, store, "r0", &.{});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(u32, 0x22222222), @as(u32, @bitCast(res[0].i32)));
    }

    // 2. In-bounds store to mem 1 must mutate mem 1 without touching mem 0.
    {
        const res = try inst.invokeFunctionName(allocator, store, "w0", &.{.{ .i32 = @bitCast(@as(u32, 0x44556677)) }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(u32, 0x44556677), readU32Le(mem1, 4));
        try std.testing.expectEqual(@as(u32, 0), readU32Le(mem0, 4));
    }

    // 3. Static OOB load and store on mem 1 (within mem 0's 256 pages) must trap.
    try std.testing.expectError(error.MemoryOutOfBounds, inst.invokeFunctionName(allocator, store, "rs", &.{}));
    try std.testing.expectError(error.MemoryOutOfBounds, inst.invokeFunctionName(allocator, store, "ws", &.{.{ .i32 = @bitCast(@as(u32, 0xDEADCAFE)) }}));
    try std.testing.expectEqual(@as(u32, 0x33333333), readU32Le(mem0, 65536));

    // 4. Redundant-BCE OOB load and store on mem 1 after identical-key mem 0 load must trap.
    const oob_base = zygos.types.Value{ .i32 = 65532 };
    try std.testing.expectError(error.MemoryOutOfBounds, inst.invokeFunctionName(allocator, store, "rr", &.{oob_base}));
    try std.testing.expectError(error.MemoryOutOfBounds, inst.invokeFunctionName(allocator, store, "wr", &.{ oob_base, .{ .i32 = @bitCast(@as(u32, 0xBAD0BEEF)) } }));
    try std.testing.expectEqual(@as(u32, 0x33333333), readU32Le(mem0, 65536));
}

test "SSA round-trip preserves mem_idx and PreservedMeta across memories" {
    const allocator = std.testing.allocator;

    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const b0 = try cfg.newBlock();
    const bb = cfg.getBlock(b0);
    try bb.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 0 }, .wasm_pc = 1 });
    try bb.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .extra = 4, .mem_idx = 1, .skip_bounds_check = false, .wasm_pc = 2 });
    try bb.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .extra = 4, .mem_idx = 2, .skip_bounds_check = true, .wasm_pc = 2 });
    try bb.instructions.append(.{ .op = .i32_store, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 2 }, .extra = 8, .mem_idx = 3, .wasm_pc = 3 });
    try bb.instructions.append(.{ .op = .simd_v128_load, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 1 }, .extra = 16, .mem_idx = 4, .wasm_pc = 4 });
    try bb.instructions.append(.{ .op = .ret, .src1 = .{ .vreg = 2 }, .wasm_pc = 5 });

    var ssa_ir = try ssa.toSsa(allocator, &cfg, 0);
    defer ssa_ir.deinit();
    ssa_ir.foldConstants();
    try ssa_ir.eliminateCommonSubexpressions(allocator);
    try ssa_ir.performLicm(allocator);
    try ssa_ir.performDce(allocator);

    const opt_cfg_ptr: *ControlFlowGraph = @ptrCast(@alignCast(try ssa.fromSsa(allocator, &ssa_ir)));
    var opt_cfg = opt_cfg_ptr.*;
    allocator.destroy(opt_cfg_ptr);
    defer opt_cfg.deinit();

    const items = opt_cfg.blocks.items[0].instructions.items;
    try std.testing.expectEqual(@as(u16, 1), items[1].mem_idx);
    try std.testing.expectEqual(false, items[1].skip_bounds_check);
    try std.testing.expectEqual(@as(u16, 2), items[2].mem_idx);
    try std.testing.expectEqual(true, items[2].skip_bounds_check);
    try std.testing.expectEqual(@as(u16, 3), items[3].mem_idx);
    try std.testing.expectEqual(@as(u16, 4), items[4].mem_idx);
}

test "BCE keys redundant checks and static limits per memory index" {
    const allocator = std.testing.allocator;

    // 1. Redundancy pass: mem 0 followed by mem 1 with identical base/offset/size must NOT eliminate.
    {
        var cfg = ControlFlowGraph.init(allocator);
        defer cfg.deinit();
        const b0 = try cfg.newBlock();
        const bb = cfg.getBlock(b0);
        try bb.instructions.append(.{ .op = .load_local, .dst = .{ .vreg = 1 }, .src1 = .{ .local = 0 } });
        try bb.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .extra = 4, .mem_idx = 0 });
        try bb.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 1 }, .extra = 4, .mem_idx = 1 });
        try bb.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 1 }, .extra = 4, .mem_idx = 1 });

        const elim = try bce.eliminateRedundantBoundsChecks(allocator, &cfg);
        try std.testing.expectEqual(@as(usize, 1), elim);
        try std.testing.expectEqual(false, bb.instructions.items[1].skip_bounds_check);
        try std.testing.expectEqual(false, bb.instructions.items[2].skip_bounds_check);
        try std.testing.expectEqual(true, bb.instructions.items[3].skip_bounds_check);
    }

    // 2. Static pass: mem 0 (256p) vs mem 1 (1p) vs mem 2 (mem64) vs unknown mem 3.
    {
        var cfg = ControlFlowGraph.init(allocator);
        defer cfg.deinit();
        const b0 = try cfg.newBlock();
        const bb = cfg.getBlock(b0);
        try bb.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 65532 } });
        try bb.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .extra = 4, .mem_idx = 0 });
        try bb.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 1 }, .extra = 4, .mem_idx = 1 });
        try bb.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 1 }, .extra = 4, .mem_idx = 2 });
        try bb.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 1 }, .extra = 4, .mem_idx = 3 });

        const limits = [_]bce.MemoryLimit{
            .{ .min_bytes = 256 * 65536, .is_mem64 = false },
            .{ .min_bytes = 65536, .is_mem64 = false },
            .{ .min_bytes = 256 * 65536, .is_mem64 = true },
        };
        const elim = try bce.eliminateBoundsChecksStatic(allocator, &cfg, &limits);
        try std.testing.expectEqual(@as(usize, 1), elim);
        try std.testing.expectEqual(true, bb.instructions.items[1].skip_bounds_check);
        try std.testing.expectEqual(false, bb.instructions.items[2].skip_bounds_check);
        try std.testing.expectEqual(false, bb.instructions.items[3].skip_bounds_check);
        try std.testing.expectEqual(false, bb.instructions.items[4].skip_bounds_check);
    }

    // 3. Static pass with empty limits (unknown/no module): must eliminate 0 checks.
    {
        var cfg = ControlFlowGraph.init(allocator);
        defer cfg.deinit();
        const b0 = try cfg.newBlock();
        const bb = cfg.getBlock(b0);
        try bb.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 0 } });
        try bb.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .extra = 0, .mem_idx = 0 });

        const elim = try bce.eliminateBoundsChecksStatic(allocator, &cfg, &.{});
        try std.testing.expectEqual(@as(usize, 0), elim);
        try std.testing.expectEqual(false, bb.instructions.items[1].skip_bounds_check);
    }
}

test "collectDeclaredMemoryLimits orders imported memories before defined memories" {
    const allocator = std.testing.allocator;
    var dec = zygos.decoder.Decoder.init(&imported_zero_mem_module);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var stack_buf: [16]bce.MemoryLimit = undefined;
    var heap_buf: ?[]bce.MemoryLimit = null;
    defer if (heap_buf) |b| allocator.free(b);

    const limits = try bce.collectDeclaredMemoryLimits(allocator, &mod, &stack_buf, &heap_buf);
    try std.testing.expectEqual(@as(usize, 1), limits.len);
    try std.testing.expectEqual(@as(u64, 0), limits[0].min_bytes);
    try std.testing.expect(heap_buf == null);
}

test "Multi-memory sentinel isolation and OOB traps across interpreter, baseline, and optimizing tiers" {
    if (!zygos.jit.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    const prev_mode = bounds_check.getMode();
    defer bounds_check.forceModeForTest(prev_mode);

    const modes = [_]bounds_check.HardwareTrapMode{ .software_explicit, .hardware_mmu };
    for (modes) |mode| {
        if (mode == .hardware_mmu and @sizeOf(usize) < 8) continue;
        bounds_check.forceModeForTest(mode);

        var mod = try zygos.parseAndValidate(allocator, &multi_mem_module);
        defer mod.deinit();

        var store = zygos.vm.Store.init(allocator);
        defer store.deinit();
        var linker = zygos.Linker.init(allocator);
        defer linker.deinit();
        var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
        defer inst.deinit();

        // Interpreter control
        try verifyAllFuncsOnTier(allocator, &store, inst, false, false);
        // Baseline JIT
        try verifyAllFuncsOnTier(allocator, &store, inst, true, false);
        // Optimizing JIT (SSA + both BCE passes)
        try verifyAllFuncsOnTier(allocator, &store, inst, true, true);
    }
}

test "Multi-memory optimizing JIT respects post-compile memory.grow on memory 1" {
    if (!zygos.jit.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    const prev_mode = bounds_check.getMode();
    defer bounds_check.forceModeForTest(prev_mode);
    bounds_check.forceModeForTest(.software_explicit);

    var dec = zygos.decoder.Decoder.init(&multi_mem_module);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);
    try disp.optimizeFunction(&store, 4);
    disp.lock();
    const tier = disp.compiled_funcs.items[4].tier;
    disp.unlock();
    try std.testing.expectEqual(zygos.jit_impl.JitTier.optimizing, tier);

    // Before grow: offset 65536 on mem 1 traps.
    try std.testing.expectError(error.MemoryOutOfBounds, inst.invokeFunctionName(allocator, &store, "rr", &.{.{ .i32 = 65532 }}));

    // Grow memory 1 from 1 page to 2 pages (131072 bytes) after compilation.
    const mem1 = &store.mems.items[inst.mem_addrs[1]];
    const prev_pages = try mem1.grow(allocator, 1);
    try std.testing.expectEqual(@as(i64, 1), prev_pages);
    writeU32Le(mem1, 65536, 0x55667788);

    // Now 65536 is in bounds on mem 1, while 131072 (still inside mem 0's 256 pages) must still trap.
    const ok_res = try inst.invokeFunctionName(allocator, &store, "rr", &.{.{ .i32 = 65532 }});
    defer allocator.free(ok_res);
    try std.testing.expectEqual(@as(u32, 0x55667788), @as(u32, @bitCast(ok_res[0].i32)));

    try std.testing.expectError(error.MemoryOutOfBounds, inst.invokeFunctionName(allocator, &store, "rr", &.{.{ .i32 = 131068 }}));
}

test "Imported zero-min memory 0 gets no phantom 65536 BCE limit in optimizing software mode" {
    if (!zygos.jit.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    const prev_mode = bounds_check.getMode();
    defer bounds_check.forceModeForTest(prev_mode);
    bounds_check.forceModeForTest(.software_explicit);

    var mod = try zygos.parseAndValidate(allocator, &imported_zero_mem_module);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    const mem_inst = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 0, .max = null });
    try store.mems.append(allocator, mem_inst);
    const mem_addr: u32 = @intCast(store.mems.items.len - 1);

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    try linker.define("e", "m", .{ .memory = mem_addr });

    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);
    try disp.optimizeFunction(&store, 0);
    disp.lock();
    const tier = disp.compiled_funcs.items[0].tier;
    disp.unlock();
    try std.testing.expectEqual(zygos.jit_impl.JitTier.optimizing, tier);

    try std.testing.expectError(error.MemoryOutOfBounds, inst.invokeFunctionName(allocator, &store, "r", &.{}));
}

test "Multi-memory bulk copy/fill do not corrupt memory 0 under JIT dispatcher" {
    if (!zygos.jit.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var mod = try zygos.parseAndValidate(allocator, &multi_mem_bulk_module);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    const mem0 = &store.mems.items[inst.mem_addrs[0]];
    const mem1 = &store.mems.items[inst.mem_addrs[1]];
    writeU32Le(mem0, 0, 0xCAFEBABE);
    writeU32Le(mem0, 8, 0x12345678);

    const r_fill = try inst.invokeFunctionName(allocator, &store, "f", &.{});
    defer allocator.free(r_fill);
    try std.testing.expectEqual(@as(u32, 0x5A5A5A5A), readU32Le(mem1, 0));
    try std.testing.expectEqual(@as(u32, 0xCAFEBABE), readU32Le(mem0, 0));

    const r_copy = try inst.invokeFunctionName(allocator, &store, "c", &.{});
    defer allocator.free(r_copy);
    try std.testing.expectEqual(@as(u32, 0xCAFEBABE), readU32Le(mem1, 8));
    try std.testing.expectEqual(@as(u32, 0x12345678), readU32Le(mem0, 8));
}

test "CFG builder decodes 0x40 multi-memory flag on atomic notify/wait32" {
    const allocator = std.testing.allocator;
    const ft = zygos.types.FuncType{ .params = &.{}, .results = &.{.i32} };

    // Explicit multi-memory encoding targeting mem 0 (align=2|0x40, mem_idx=0, offset=4) must decode cleanly.
    const code_mem0 = zygos.module.FuncBody{
        .locals = &.{},
        .code = &.{
            0x41, 0x00, // i32.const 0 (addr)
            0x41, 0x01, // i32.const 1 (count)
            0xFE, 0x00, 0x42, 0x00, 0x04, // memory.atomic.notify align=2|0x40 mem=0 off=4
            0x0B,
        },
    };
    var cfg0 = try zygos.jit_impl.buildCfg(allocator, ft, code_mem0, false, null, false);
    defer cfg0.deinit();
    const notify_instr = cfg0.blocks.items[0].instructions.items[2];
    try std.testing.expectEqual(zygos.jit_impl.IrOpcode.atomic_notify, notify_instr.op);
    try std.testing.expectEqual(@as(u64, 4), notify_instr.extra);

    // Multi-memory atomic.notify targeting mem 1 must be refused by CFG builder (falls back to interpreter).
    const code_mem1 = zygos.module.FuncBody{
        .locals = &.{},
        .code = &.{
            0x41, 0x00,
            0x41, 0x01,
            0xFE, 0x00,
            0x42, 0x01,
            0x04, 0x0B,
        },
    };
    try std.testing.expectError(
        error.UnsupportedOpcode,
        zygos.jit_impl.buildCfg(allocator, ft, code_mem1, false, null, false),
    );

    // Explicit multi-memory atomic.wait32 targeting mem 0 (align=2|0x40, mem_idx=0, offset=8) must decode cleanly.
    const wait32_mem0 = zygos.module.FuncBody{
        .locals = &.{},
        .code = &.{
            0x41, 0x00, // i32.const 0 (addr)
            0x41, 0x07, // i32.const 7 (expected)
            0x42, 0x00, // i64.const 0 (timeout)
            0xFE, 0x01, 0x42, 0x00, 0x08, // memory.atomic.wait32 align=2|0x40 mem=0 off=8
            0x0B,
        },
    };
    var cfg_w0 = try zygos.jit_impl.buildCfg(allocator, ft, wait32_mem0, false, null, false);
    defer cfg_w0.deinit();
    const wait32_instr = cfg_w0.blocks.items[0].instructions.items[3];
    try std.testing.expectEqual(zygos.jit_impl.IrOpcode.atomic_wait32, wait32_instr.op);
    try std.testing.expectEqual(@as(u32, 8), wait32_instr.alignment);

    // Multi-memory atomic.wait32 targeting mem 1 must be refused by CFG builder.
    const wait32_mem1 = zygos.module.FuncBody{
        .locals = &.{},
        .code = &.{
            0x41, 0x00,
            0x41, 0x07,
            0x42, 0x00,
            0xFE, 0x01,
            0x42, 0x01,
            0x08, 0x0B,
        },
    };
    try std.testing.expectError(
        error.UnsupportedOpcode,
        zygos.jit_impl.buildCfg(allocator, ft, wait32_mem1, false, null, false),
    );

    // Multi-memory atomic.wait32 targeting mem 0 with offset > maxInt(u32) (0x1_0000_0000) must be refused.
    const wait32_wide_offset = zygos.module.FuncBody{
        .locals = &.{},
        .code = &.{
            0x41, 0x00,
            0x41, 0x07,
            0x42, 0x00,
            0xFE, 0x01,
            0x42, 0x00,
            0x80, 0x80,
            0x80, 0x80,
            0x10, 0x0B,
        },
    };
    try std.testing.expectError(
        error.UnsupportedOpcode,
        zygos.jit_impl.buildCfg(allocator, ft, wait32_wide_offset, false, null, false),
    );
}

test "jit_v128_load helper addresses the requested memory index and checks its size" {
    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var mem0_buf: [64]u8 = @splat(0x11);
    var mem1_buf: [32]u8 = @splat(0x22);

    var ctx = zygos.jit_impl.JitContext{
        .store = &store,
        .memory_base = &mem0_buf,
        .memory_size = mem0_buf.len,
    };
    ctx.memories_bases[0] = &mem0_buf;
    ctx.memories_sizes[0] = mem0_buf.len;
    ctx.memories_bases[1] = &mem1_buf;
    ctx.memories_sizes[1] = mem1_buf.len;
    ctx.num_memories = 2;

    const v0 = zygos.jit_impl.jit_v128_load(&ctx, 0, 0, 0).*;
    const v1 = zygos.jit_impl.jit_v128_load(&ctx, 0, 0, 1).*;
    try std.testing.expectEqual(@as(u128, 0x11111111_11111111_11111111_11111111), v0);
    try std.testing.expectEqual(@as(u128, 0x22222222_22222222_22222222_22222222), v1);
}

test "Repeated multi-memory invocations across hotness promotion stay isolated and trap OOB" {
    if (!zygos.jit.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    const prev_mode = bounds_check.getMode();
    defer bounds_check.forceModeForTest(prev_mode);
    bounds_check.forceModeForTest(.software_explicit);

    var mod = try zygos.parseAndValidate(allocator, &multi_mem_module);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    seedSentinels(&store, inst);

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    // Invoke 40 times across baseline -> optimizing promotion: all 40 reads must
    // return mem 1 sentinel and all 40 OOB reads must trap.
    for (0..40) |_| {
        const res = try inst.invokeFunctionName(allocator, &store, "r0", &.{});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(u32, 0x22222222), @as(u32, @bitCast(res[0].i32)));
        try std.testing.expectError(error.MemoryOutOfBounds, inst.invokeFunctionName(allocator, &store, "rs", &.{}));
    }
}

test "Single-memory BCE parity keeps zero heap allocation and static elimination on mem 0" {
    const allocator = std.testing.allocator;
    const single_mem_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
        0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01,
        0x0A, 0x09, 0x01, 0x07, 0x00, 0x41, 0x00, 0x28,
        0x02, 0x00, 0x0B,
    };
    var mod = try zygos.parseAndValidate(allocator, &single_mem_wasm);
    defer mod.deinit();

    var stack_buf: [16]bce.MemoryLimit = undefined;
    var heap_buf: ?[]bce.MemoryLimit = null;
    defer if (heap_buf) |b| allocator.free(b);

    const limits = try bce.collectDeclaredMemoryLimits(allocator, &mod, &stack_buf, &heap_buf);
    try std.testing.expect(heap_buf == null);
    try std.testing.expectEqual(@as(usize, 1), limits.len);
    try std.testing.expectEqual(@as(u64, 65536), limits[0].min_bytes);

    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();
    const b0 = try cfg.newBlock();
    const bb = cfg.getBlock(b0);
    try bb.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 0 } });
    try bb.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .extra = 0, .mem_idx = 0 });

    const elim = try bce.eliminateBoundsChecksStatic(allocator, &cfg, limits);
    try std.testing.expectEqual(@as(usize, 1), elim);
    try std.testing.expectEqual(true, bb.instructions.items[1].skip_bounds_check);
}

fn makeIrInstrSentinel(
    comptime fname: []const u8,
    comptime FType: type,
    comptime field_idx: usize,
    comptime opcode: zygos.jit_impl.IrOpcode,
) FType {
    if (FType == zygos.jit_impl.IrOpcode) return opcode;
    if (FType == zygos.jit_impl.IrOperand) {
        if (std.mem.eql(u8, fname, "dst")) return .{ .vreg = 11 };
        if (std.mem.eql(u8, fname, "src1")) return .{ .vreg = 7 };
        if (std.mem.eql(u8, fname, "src2")) return .{ .vreg = 9 };
        return .{ .vreg = @intCast(20 + field_idx) };
    }
    return switch (@typeInfo(FType)) {
        .bool => true,
        .int => |info| blk: {
            const raw: comptime_int = if (info.bits <= 2)
                2
            else if (info.bits <= 8)
                @as(comptime_int, @intCast((field_idx % 200) + 17))
            else if (info.bits <= 16)
                @as(comptime_int, @intCast(0x0100 + field_idx * 7 + 3))
            else if (info.bits <= 32)
                @as(comptime_int, @intCast(0x0002_0000 + field_idx * 13 + 5))
            else
                @as(comptime_int, @intCast(0x0003_0000_0000_0000 + field_idx * 29 + 11));
            break :blk @as(FType, raw);
        },
        else => @compileError("IrInstr field '" ++ fname ++ "' needs an explicit round-trip sentinel or documented exclusion"),
    };
}

fn verifyIrInstrRoundTrip(
    allocator: std.mem.Allocator,
    comptime opcode: zygos.jit_impl.IrOpcode,
) !void {
    const IrInstr = zygos.jit_impl.IrInstr;
    const struct_info = @typeInfo(IrInstr).@"struct";
    const default_instr: IrInstr = .{ .op = .nop };

    // No fields are excluded: every IrInstr field must carry a non-default
    // sentinel and round-trip identically through toSsa/fromSsa.
    var expected: IrInstr = undefined;
    inline for (struct_info.field_names, struct_info.field_types, 0..) |fname, FType, idx| {
        const sentinel = comptime makeIrInstrSentinel(fname, FType, idx, opcode);
        comptime {
            if (std.meta.eql(sentinel, @field(default_instr, fname))) {
                @compileError("Sentinel for IrInstr." ++ fname ++ " equals its default value");
            }
        }
        @field(expected, fname) = sentinel;
    }

    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();
    const b0 = try cfg.newBlock();
    const bb = cfg.getBlock(b0);
    try bb.instructions.append(expected);

    var ssa_ir = try ssa.toSsa(allocator, &cfg, 0);
    defer ssa_ir.deinit();

    const out_cfg_ptr: *ControlFlowGraph = @ptrCast(@alignCast(try ssa.fromSsa(allocator, &ssa_ir)));
    var out_cfg = out_cfg_ptr.*;
    allocator.destroy(out_cfg_ptr);
    defer out_cfg.deinit();

    try std.testing.expectEqual(@as(usize, 1), out_cfg.blocks.items[0].instructions.items.len);
    const actual = out_cfg.blocks.items[0].instructions.items[0];
    inline for (struct_info.field_names) |fname| {
        try std.testing.expectEqual(@field(expected, fname), @field(actual, fname));
    }
}

test "Reflection-driven SSA round-trip preserves every IrInstr field verbatim" {
    const allocator = std.testing.allocator;
    // Exercise both the `.other` SSA opcode path and a core arithmetic SSA opcode path.
    try verifyIrInstrRoundTrip(allocator, .i32_load);
    try verifyIrInstrRoundTrip(allocator, .i32_add);
}
