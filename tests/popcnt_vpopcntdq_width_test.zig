const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const ir = zygos.jit_impl;
const simd_opt = zygos.jit.simd_opt;
const ControlFlowGraph = zygos.jit_impl.ControlFlowGraph;
const BasicBlock = zygos.jit_impl.BasicBlock;

// Regression tests for the diff_fuzz divergence on i64.popcnt
// (seed 0x1337_0001, attempt 75: expected 32, JIT returned 18).
// The AVX512-VPOPCNTDQ lowering in simd_opt rewrote the opcode
// without recording the operand width, so on hosts with
// AVX512-VPOPCNTDQ the selector derived a 32-bit operand size
// from the default extra = 0 and the emitter counted only the
// low 32 bits. These tests drive the lowering with the
// availability gate forced, so they discriminate on any host,
// with or without the feature.

fn buildPopcntCfg(allocator: std.mem.Allocator, op: ir.IrOpcode) !ControlFlowGraph {
    var cfg = ControlFlowGraph.init(allocator);
    errdefer cfg.deinit();
    var bb = BasicBlock.init(allocator, 0);
    try bb.instructions.append(.{
        .op = op,
        .dst = .{ .vreg = 0 },
        .src1 = .{ .vreg = 1 },
    });
    try cfg.blocks.append(bb);
    return cfg;
}

fn expectSelectedPopcntSize(allocator: std.mem.Allocator, cfg: *const ControlFlowGraph, expected: u8) !void {
    var reg_map = [_]u8{ 0, 1 };
    var mach = try zygos.jit.instruction_selector.selectInstructionsX64(allocator, cfg, &reg_map, 0, 0, 0, 0);
    defer mach.deinit();
    var found: ?u8 = null;
    for (mach.items) |mi| {
        if (mi.kind == .avx512_vpopcntdq_helper) found = mi.op_size;
    }
    try std.testing.expectEqual(@as(?u8, expected), found);
}

test "popcntVpopcntdqWidth maps scalar popcnt widths and rejects other ops" {
    try std.testing.expectEqual(@as(?u64, 64), simd_opt.popcntVpopcntdqWidth(.i64_popcnt));
    try std.testing.expectEqual(@as(?u64, 32), simd_opt.popcntVpopcntdqWidth(.i32_popcnt));
    try std.testing.expectEqual(@as(?u64, null), simd_opt.popcntVpopcntdqWidth(.i64_add));
    try std.testing.expectEqual(@as(?u64, null), simd_opt.popcntVpopcntdqWidth(.avx512_vpopcntdq));
}

test "VPOPCNTDQ lowering: i64 popcnt records width 64 and selects op_size 64 (forced gate)" {
    const allocator = std.testing.allocator;
    var cfg = try buildPopcntCfg(allocator, .i64_popcnt);
    defer cfg.deinit();

    const count = simd_opt.performAvx512VectorizationWithGate(&cfg, true);
    try std.testing.expectEqual(@as(usize, 1), count);

    const instrs = cfg.blocks.items[0].instructions.items;
    try std.testing.expectEqual(ir.IrOpcode.avx512_vpopcntdq, instrs[0].op);
    try std.testing.expectEqual(@as(u64, 64), instrs[0].extra);

    if (comptime builtin.cpu.arch == .x86_64) {
        try expectSelectedPopcntSize(allocator, &cfg, 64);
    }
}

test "VPOPCNTDQ lowering: i32 popcnt records width 32 and selects op_size 32 (forced gate)" {
    const allocator = std.testing.allocator;
    var cfg = try buildPopcntCfg(allocator, .i32_popcnt);
    defer cfg.deinit();

    const count = simd_opt.performAvx512VectorizationWithGate(&cfg, true);
    try std.testing.expectEqual(@as(usize, 1), count);

    const instrs = cfg.blocks.items[0].instructions.items;
    try std.testing.expectEqual(ir.IrOpcode.avx512_vpopcntdq, instrs[0].op);
    try std.testing.expectEqual(@as(u64, 32), instrs[0].extra);

    if (comptime builtin.cpu.arch == .x86_64) {
        try expectSelectedPopcntSize(allocator, &cfg, 32);
    }
}

test "VPOPCNTDQ lowering via optimizeSimdCfg pipeline: i64 popcnt records width 64 (forced gate)" {
    const allocator = std.testing.allocator;
    var cfg = try buildPopcntCfg(allocator, .i64_popcnt);
    defer cfg.deinit();

    _ = simd_opt.optimizeSimdCfgWithGate(&cfg, true);

    const instrs = cfg.blocks.items[0].instructions.items;
    try std.testing.expectEqual(ir.IrOpcode.avx512_vpopcntdq, instrs[0].op);
    try std.testing.expectEqual(@as(u64, 64), instrs[0].extra);

    if (comptime builtin.cpu.arch == .x86_64) {
        try expectSelectedPopcntSize(allocator, &cfg, 64);
    }
}

test "VPOPCNTDQ lowering: gate off leaves scalar popcnt untouched" {
    const allocator = std.testing.allocator;
    var cfg = try buildPopcntCfg(allocator, .i64_popcnt);
    defer cfg.deinit();

    const count = simd_opt.performAvx512VectorizationWithGate(&cfg, false);
    try std.testing.expectEqual(@as(usize, 0), count);

    const instrs = cfg.blocks.items[0].instructions.items;
    try std.testing.expectEqual(ir.IrOpcode.i64_popcnt, instrs[0].op);
    try std.testing.expectEqual(@as(u64, 0), instrs[0].extra);
}
