const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const bce = zygos.jit_impl.bce;
const ControlFlowGraph = zygos.jit_impl.ControlFlowGraph;
const ValueRange = bce.ValueRange;
const RangeInferenceEngine = bce.RangeInferenceEngine;

test "Static Range Inference: Constant and Arithmetic Bounds" {
    const allocator = std.testing.allocator;

    var engine = RangeInferenceEngine.init(allocator);
    defer engine.deinit();

    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const block_id = try cfg.newBlock();
    const block = cfg.getBlock(block_id);

    // vreg 1 = const_i32 10
    try block.instructions.append(.{
        .op = .const_i32,
        .dst = .{ .vreg = 1 },
        .src1 = .{ .imm_i32 = 10 },
    });

    // vreg 2 = const_i32 20
    try block.instructions.append(.{
        .op = .const_i32,
        .dst = .{ .vreg = 2 },
        .src1 = .{ .imm_i32 = 20 },
    });

    // vreg 3 = vreg 1 + vreg 2 (10 + 20 = 30)
    try block.instructions.append(.{
        .op = .i32_add,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });

    // vreg 4 = vreg 3 & 0x0F (30 & 15 -> range [0, 15])
    try block.instructions.append(.{
        .op = .i32_and,
        .dst = .{ .vreg = 4 },
        .src1 = .{ .vreg = 3 },
        .src2 = .{ .imm_i32 = 0x0F },
    });

    try engine.analyzeGraph(&cfg);

    const r1 = engine.getVregRange(1);
    try std.testing.expect(r1.is_known);
    try std.testing.expectEqual(@as(i64, 10), r1.min);
    try std.testing.expectEqual(@as(i64, 10), r1.max);

    const r3 = engine.getVregRange(3);
    try std.testing.expect(r3.is_known);
    try std.testing.expectEqual(@as(i64, 30), r3.min);
    try std.testing.expectEqual(@as(i64, 30), r3.max);

    const r4 = engine.getVregRange(4);
    try std.testing.expect(r4.is_known);
    try std.testing.expectEqual(@as(i64, 0), r4.min);
    try std.testing.expectEqual(@as(i64, 15), r4.max);
}

test "Static Range Inference: Bit Count and Comparison Range Bounds" {
    const allocator = std.testing.allocator;

    var engine = RangeInferenceEngine.init(allocator);
    defer engine.deinit();

    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const block_id = try cfg.newBlock();
    const block = cfg.getBlock(block_id);

    // vreg 1 = i32_clz (range [0, 32])
    try block.instructions.append(.{
        .op = .i32_clz,
        .dst = .{ .vreg = 1 },
    });

    // vreg 2 = i32_eq (range [0, 1])
    try block.instructions.append(.{
        .op = .i32_eq,
        .dst = .{ .vreg = 2 },
    });

    try engine.analyzeGraph(&cfg);

    const r1 = engine.getVregRange(1);
    try std.testing.expect(r1.is_known);
    try std.testing.expectEqual(@as(i64, 0), r1.min);
    try std.testing.expectEqual(@as(i64, 32), r1.max);

    const r2 = engine.getVregRange(2);
    try std.testing.expect(r2.is_known);
    try std.testing.expectEqual(@as(i64, 0), r2.min);
    try std.testing.expectEqual(@as(i64, 1), r2.max);
}

test "Static Range Inference: Phi Node Union Range" {
    const allocator = std.testing.allocator;

    var engine = RangeInferenceEngine.init(allocator);
    defer engine.deinit();

    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const block_id = try cfg.newBlock();
    const block = cfg.getBlock(block_id);

    // vreg 1 = const_i32 50
    try block.instructions.append(.{
        .op = .const_i32,
        .dst = .{ .vreg = 1 },
        .src1 = .{ .imm_i32 = 50 },
    });

    // vreg 2 = const_i32 200
    try block.instructions.append(.{
        .op = .const_i32,
        .dst = .{ .vreg = 2 },
        .src1 = .{ .imm_i32 = 200 },
    });

    // vreg 3 = phi(vreg 1, vreg 2) -> range [50, 200]
    try block.instructions.append(.{
        .op = .phi,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });

    try engine.analyzeGraph(&cfg);

    const r3 = engine.getVregRange(3);
    try std.testing.expect(r3.is_known);
    try std.testing.expectEqual(@as(i64, 50), r3.min);
    try std.testing.expectEqual(@as(i64, 200), r3.max);
}

test "Static Bounds Check Elimination: Safe Memory Access" {
    const allocator = std.testing.allocator;

    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const block_id = try cfg.newBlock();
    const block = cfg.getBlock(block_id);

    // vreg 1 = const_i32 100
    try block.instructions.append(.{
        .op = .const_i32,
        .dst = .{ .vreg = 1 },
        .src1 = .{ .imm_i32 = 100 },
    });

    // i32_load from vreg 1 + offset 16 (100 + 16 + 4 = 120 <= 4096 safe guard page)
    try block.instructions.append(.{
        .op = .i32_load,
        .dst = .{ .vreg = 2 },
        .src1 = .{ .vreg = 1 },
        .extra = 16,
    });

    const eliminated = try bce.eliminateBoundsChecksStatic(allocator, &cfg, &.{.{ .min_bytes = 4 * 1024 * 1024 * 1024 }});
    try std.testing.expect(eliminated >= 1);

    // The load instruction MUST have skip_bounds_check set to true
    try std.testing.expectEqual(true, block.instructions.items[1].skip_bounds_check);
}

test "Adversarial BCE: Negative Index Must NOT Skip Bounds Check" {
    const allocator = std.testing.allocator;

    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const block_id = try cfg.newBlock();
    const block = cfg.getBlock(block_id);

    // vreg 1 = const_i32 -50 (Negative offset!)
    try block.instructions.append(.{
        .op = .const_i32,
        .dst = .{ .vreg = 1 },
        .src1 = .{ .imm_i32 = -50 },
    });

    // i32_load from vreg 1 + offset 0
    try block.instructions.append(.{
        .op = .i32_load,
        .dst = .{ .vreg = 2 },
        .src1 = .{ .vreg = 1 },
        .extra = 0,
    });

    _ = try bce.eliminateBoundsChecksStatic(allocator, &cfg, &.{.{ .min_bytes = 1024 * 1024 }});

    // Negative index CANNOT skip bounds check!
    try std.testing.expectEqual(false, block.instructions.items[1].skip_bounds_check);
}

test "Adversarial BCE: Memory64 Must NOT Rely on 32-bit Guard Page Assumption" {
    const allocator = std.testing.allocator;

    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();
    cfg.is_mem64 = true; // Memory64 enabled!

    const block_id = try cfg.newBlock();
    const block = cfg.getBlock(block_id);

    // Unknown 64-bit index vreg 1
    try block.instructions.append(.{
        .op = .i64_load,
        .dst = .{ .vreg = 2 },
        .src1 = .{ .vreg = 1 },
        .extra = 100,
    });

    _ = try bce.eliminateBoundsChecksStatic(allocator, &cfg, &.{.{ .min_bytes = 4 * 1024 * 1024 * 1024 }});

    // For Memory64 with unknown 64-bit index, 32-bit guard page fallback MUST NOT eliminate bounds check!
    try std.testing.expectEqual(false, block.instructions.items[0].skip_bounds_check);
}

test "Adversarial BCE: Range Overflow Beyond Guard Page Boundary" {
    const allocator = std.testing.allocator;

    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const block_id = try cfg.newBlock();
    const block = cfg.getBlock(block_id);

    // vreg 1 = const_i32 0x7FFFFFFF (2.14GB, exceeds 2GB safe guard page bound)
    try block.instructions.append(.{
        .op = .const_i32,
        .dst = .{ .vreg = 1 },
        .src1 = .{ .imm_i32 = 0x7FFFFFFF },
    });

    try block.instructions.append(.{
        .op = .i32_load,
        .dst = .{ .vreg = 2 },
        .src1 = .{ .vreg = 1 },
        .extra = 0x1000,
    });

    _ = try bce.eliminateBoundsChecksStatic(allocator, &cfg, &.{.{ .min_bytes = 1024 * 1024 * 1024 }}); // 1GB guard page limit

    // Exceeds guard page limit, MUST NOT skip bounds check!
    try std.testing.expectEqual(false, block.instructions.items[1].skip_bounds_check);
}

test "Static BCE Inside Loop: Masked Index Eliminates Check, Inductive PHI Preserves Check" {
    const allocator = std.testing.allocator;

    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const entry = try cfg.newBlock();
    const loop_blk = try cfg.newBlock();
    const exit_blk = try cfg.newBlock();

    // entry -> loop_blk; loop_blk -> loop_blk (backedge) & exit_blk
    try cfg.addEdge(entry, loop_blk);
    try cfg.addEdge(loop_blk, loop_blk);
    try cfg.addEdge(loop_blk, exit_blk);

    const b_entry = cfg.getBlock(entry);
    try b_entry.instructions.append(.{
        .op = .const_i32,
        .dst = .{ .vreg = 1 },
        .src1 = .{ .imm_i32 = 0 },
    });

    const b_loop = cfg.getBlock(loop_blk);
    // Inductive phi vreg 2 = phi(vreg 1, vreg 99) -> unknown/redefined inside loop
    try b_loop.instructions.append(.{
        .op = .phi,
        .dst = .{ .vreg = 2 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 99 },
    });
    // Masked vreg 3 = vreg 2 & 0xFF -> proven [0, 255] inside every iteration
    try b_loop.instructions.append(.{
        .op = .i32_and,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 2 },
        .src2 = .{ .imm_i32 = 0xFF },
    });
    // Safe bounded access using masked vreg 3
    try b_loop.instructions.append(.{
        .op = .i32_load,
        .dst = .{ .vreg = 4 },
        .src1 = .{ .vreg = 3 },
        .extra = 0,
    });
    // Unbounded access using inductive phi vreg 2 (small memory < 4GB, so only range proof could remove it)
    try b_loop.instructions.append(.{
        .op = .i32_load,
        .dst = .{ .vreg = 5 },
        .src1 = .{ .vreg = 2 },
        .extra = 0,
    });

    const eliminated = try bce.eliminateBoundsChecksStatic(allocator, &cfg, &.{.{ .min_bytes = 65536 }});
    try std.testing.expectEqual(@as(usize, 1), eliminated);
    try std.testing.expectEqual(true, b_loop.instructions.items[2].skip_bounds_check);
    try std.testing.expectEqual(false, b_loop.instructions.items[3].skip_bounds_check);
}

test "Static BCE Inside Loop: Monotonic Induction, Modulo, and Explicit br_if Guard" {
    const allocator = std.testing.allocator;

    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const entry = try cfg.newBlock();
    const header = try cfg.newBlock();
    const body = try cfg.newBlock();
    const exit_blk = try cfg.newBlock();

    try cfg.addEdge(entry, header);
    try cfg.addEdge(header, exit_blk);
    try cfg.addEdge(header, body);
    try cfg.addEdge(body, header);

    const b_entry = cfg.getBlock(entry);
    try b_entry.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 0 } });
    try b_entry.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 2 }, .src1 = .{ .imm_i32 = 256 } });
    try b_entry.instructions.append(.{ .op = .jump, .extra = header });

    const b_header = cfg.getBlock(header);
    b_header.is_loop_header = true;
    try b_header.instructions.append(.{ .op = .phi, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 8 } });
    try b_header.instructions.append(.{ .op = .i32_ge_s, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 3 }, .src2 = .{ .vreg = 2 } });
    try b_header.instructions.append(.{ .op = .branch_if, .src1 = .{ .vreg = 4 }, .extra = exit_blk });
    b_header.terminator = .branch;
    b_header.successors = .{ exit_blk, body };

    const b_body = cfg.getBlock(body);
    try b_body.instructions.append(.{ .op = .i32_shl, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 3 }, .src2 = .{ .imm_i32 = 2 } });
    try b_body.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 6 }, .src1 = .{ .vreg = 5 }, .extra = 0 });
    try b_body.instructions.append(.{ .op = .i32_rem_u, .dst = .{ .vreg = 7 }, .src1 = .{ .vreg = 3 }, .src2 = .{ .imm_i32 = 64 } });
    try b_body.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 9 }, .src1 = .{ .vreg = 7 }, .extra = 16 });
    try b_body.instructions.append(.{ .op = .i32_add, .dst = .{ .vreg = 8 }, .src1 = .{ .vreg = 3 }, .src2 = .{ .imm_i32 = 1 } });
    try b_body.instructions.append(.{ .op = .jump, .extra = header });

    // Heap limit 4096 easily covers max (255 << 2) + 4 = 1024 and (63 + 16 + 4 = 83).
    const eliminated = try bce.eliminateBoundsChecksStatic(allocator, &cfg, &.{.{ .min_bytes = 4096 }});
    try std.testing.expectEqual(@as(usize, 2), eliminated);
    try std.testing.expectEqual(true, b_body.instructions.items[1].skip_bounds_check);
    try std.testing.expectEqual(true, b_body.instructions.items[3].skip_bounds_check);
}

test "Adversarial BCE Loop: Rejects Wraparound Step, Unknown Signed Lower Bound, and Insufficient Heap" {
    const allocator = std.testing.allocator;

    // 1. Wraparound step (0x7FFFFFFF) on induction variable must NOT eliminate bounds check
    {
        var cfg = ControlFlowGraph.init(allocator);
        defer cfg.deinit();
        const entry = try cfg.newBlock();
        const header = try cfg.newBlock();
        const body = try cfg.newBlock();
        const exit_blk = try cfg.newBlock();
        try cfg.addEdge(entry, header);
        try cfg.addEdge(header, exit_blk);
        try cfg.addEdge(header, body);
        try cfg.addEdge(body, header);

        try cfg.getBlock(entry).instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 0 } });
        try cfg.getBlock(entry).instructions.append(.{ .op = .jump, .extra = header });

        const b_header = cfg.getBlock(header);
        b_header.is_loop_header = true;
        try b_header.instructions.append(.{ .op = .phi, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 4 } });
        try b_header.instructions.append(.{ .op = .i32_ge_s, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .imm_i32 = 100 } });
        try b_header.instructions.append(.{ .op = .branch_if, .src1 = .{ .vreg = 3 }, .extra = exit_blk });
        b_header.terminator = .branch;
        b_header.successors = .{ exit_blk, body };

        const b_body = cfg.getBlock(body);
        try b_body.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 2 }, .extra = 0 });
        try b_body.instructions.append(.{ .op = .i32_add, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .imm_i32 = 0x7FFFFFFF } });
        try b_body.instructions.append(.{ .op = .jump, .extra = header });

        const eliminated = try bce.eliminateBoundsChecksStatic(allocator, &cfg, &.{.{ .min_bytes = 4096 }});
        try std.testing.expectEqual(@as(usize, 0), eliminated);
        try std.testing.expectEqual(false, b_body.instructions.items[0].skip_bounds_check);
    }

    // 2. Signed lt_s guard on unknown vreg (could be negative) must NOT eliminate bounds check
    {
        var cfg = ControlFlowGraph.init(allocator);
        defer cfg.deinit();
        const entry = try cfg.newBlock();
        const then_blk = try cfg.newBlock();
        const exit_blk = try cfg.newBlock();
        try cfg.addEdge(entry, then_blk);
        try cfg.addEdge(entry, exit_blk);

        try cfg.getBlock(entry).instructions.append(.{ .op = .i32_clz, .dst = .{ .vreg = 1 }, .src1 = .{ .vreg = 0 } });
        try cfg.getBlock(entry).instructions.append(.{ .op = .i32_sub, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .imm_i32 = 10 } });
        try cfg.getBlock(entry).instructions.append(.{ .op = .i32_lt_s, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .imm_i32 = 50 } });
        try cfg.getBlock(entry).instructions.append(.{ .op = .branch_if, .src1 = .{ .vreg = 3 }, .extra = then_blk });
        cfg.getBlock(entry).terminator = .branch;
        cfg.getBlock(entry).successors = .{ then_blk, exit_blk };

        const b_then = cfg.getBlock(then_blk);
        try b_then.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 2 }, .extra = 0 });

        const eliminated = try bce.eliminateBoundsChecksStatic(allocator, &cfg, &.{.{ .min_bytes = 4096 }});
        try std.testing.expectEqual(@as(usize, 0), eliminated);
        try std.testing.expectEqual(false, b_then.instructions.items[0].skip_bounds_check);
    }

    // 3. Induction upper bound exceeding heap_limit must NOT eliminate bounds check
    {
        var cfg = ControlFlowGraph.init(allocator);
        defer cfg.deinit();
        const entry = try cfg.newBlock();
        const header = try cfg.newBlock();
        const body = try cfg.newBlock();
        const exit_blk = try cfg.newBlock();
        try cfg.addEdge(entry, header);
        try cfg.addEdge(header, exit_blk);
        try cfg.addEdge(header, body);
        try cfg.addEdge(body, header);

        try cfg.getBlock(entry).instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 0 } });
        try cfg.getBlock(entry).instructions.append(.{ .op = .jump, .extra = header });

        const b_header = cfg.getBlock(header);
        b_header.is_loop_header = true;
        try b_header.instructions.append(.{ .op = .phi, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 4 } });
        try b_header.instructions.append(.{ .op = .i32_ge_u, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .imm_i32 = 1024 } });
        try b_header.instructions.append(.{ .op = .branch_if, .src1 = .{ .vreg = 3 }, .extra = exit_blk });
        b_header.terminator = .branch;
        b_header.successors = .{ exit_blk, body };

        const b_body = cfg.getBlock(body);
        try b_body.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 2 }, .extra = 0 });
        try b_body.instructions.append(.{ .op = .i32_add, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .imm_i32 = 1 } });
        try b_body.instructions.append(.{ .op = .jump, .extra = header });

        // Max accessed byte = 1023 + 4 = 1027 > heap_limit 1024
        const eliminated = try bce.eliminateBoundsChecksStatic(allocator, &cfg, &.{.{ .min_bytes = 1024 }});
        try std.testing.expectEqual(@as(usize, 0), eliminated);
        try std.testing.expectEqual(false, b_body.instructions.items[0].skip_bounds_check);
    }
}

test "Static BCE Benchmark Loop: Zero Bounds Check Overhead in Counted Memory Sweep" {
    const allocator = std.testing.allocator;

    // The pass mutates the CFG it runs on, so each timed round
    // builds a fresh one, and the bound is asserted on the best
    // round -- the same shape as the other latency checks in the
    // suite. The pass itself measures ~145 us quiet and up to
    // ~256 us with every core busy, against a 50 ms bound: a
    // single-shot timing fails only if the thread is descheduled
    // for the whole bound inside that one window, while a pass
    // that genuinely regressed past the bound fails every round.
    var min_elapsed_ns: u64 = std.math.maxInt(u64);
    for (0..5) |_| {
        var cfg = ControlFlowGraph.init(allocator);
        defer cfg.deinit();

        const entry = try cfg.newBlock();
        const header = try cfg.newBlock();
        const exit_blk = try cfg.newBlock();
        try cfg.addEdge(entry, header);
        try cfg.addEdge(header, header);
        try cfg.addEdge(header, exit_blk);

        try cfg.getBlock(entry).instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 0 } });
        try cfg.getBlock(entry).instructions.append(.{ .op = .jump, .extra = header });

        const b_header = cfg.getBlock(header);
        b_header.is_loop_header = true;
        try b_header.instructions.append(.{ .op = .phi, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 4 } });
        try b_header.instructions.append(.{ .op = .i32_load, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 2 }, .extra = 0 });
        try b_header.instructions.append(.{ .op = .i32_add, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .imm_i32 = 4 } });
        try b_header.instructions.append(.{ .op = .i32_lt_u, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 4 }, .src2 = .{ .imm_i32 = 4096 } });
        try b_header.instructions.append(.{ .op = .branch_if, .src1 = .{ .vreg = 5 }, .extra = header });
        b_header.terminator = .branch;
        b_header.successors = .{ header, exit_blk };

        const t0 = zygos.telemetry.getNsTimestamp();
        const eliminated = try bce.eliminateBoundsChecksStatic(allocator, &cfg, &.{.{ .min_bytes = 65536 }});
        const elapsed_ns = zygos.telemetry.getNsTimestamp() -| t0;
        try std.testing.expectEqual(@as(usize, 1), eliminated);
        try std.testing.expectEqual(true, b_header.instructions.items[1].skip_bounds_check);
        min_elapsed_ns = @min(min_elapsed_ns, elapsed_ns);
    }
    try std.testing.expect(min_elapsed_ns < 50_000_000);
}
