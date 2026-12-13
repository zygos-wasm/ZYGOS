const std = @import("std");
const zygos = @import("zygos");

test "Tier 2.5 Pure-Zig Standalone Loop Optimizer - LICM Hoisting & CFG Edges" {
    const allocator = std.testing.allocator;

    var cfg = zygos.jit.ir.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const loop_header = try cfg.newBlock();
    try cfg.blocks.items[loop_header].instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .extra = 42 });
    try cfg.blocks.items[loop_header].instructions.append(.{ .op = .i32_add, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 3 } });

    var opt = zygos.jit.tier2_5_loop_opt.Tier25LoopOptimizer.init(allocator);
    const hoisted = try opt.hoistLoopInvariants(&cfg, loop_header);

    try std.testing.expect(hoisted);
    // Preheader should contain hoisted const_i32
    try std.testing.expect(cfg.blocks.items.len > 1);

    // Verify CFG edge invariants: preheader successor points to loop header
    const preheader_id = cfg.blocks.items.len - 1;
    try std.testing.expectEqual(loop_header, cfg.blocks.items[preheader_id].successors[0].?);
}

test "Tier 2.5 Pure-Zig Standalone Loop Optimizer - Vector Unrolling i32 & f32" {
    const allocator = std.testing.allocator;

    var cfg = zygos.jit.ir.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const b0 = try cfg.newBlock();
    try cfg.blocks.items[b0].instructions.append(.{ .op = .f32_add, .dst = .{ .vreg = 1 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .vreg = 3 } });
    try cfg.blocks.items[b0].instructions.append(.{ .op = .i32_add, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 5 }, .src2 = .{ .vreg = 6 } });

    var opt = zygos.jit.tier2_5_loop_opt.Tier25LoopOptimizer.init(allocator);
    try opt.applyVectorUnrolling(&cfg);

    try std.testing.expectEqual(@as(u64, 4), cfg.blocks.items[b0].instructions.items[0].extra);
    try std.testing.expectEqual(@as(u64, 4), cfg.blocks.items[b0].instructions.items[1].extra);
}
