const std = @import("std");
const zygos = @import("zygos");

const adapter = zygos.jit.formal_lean4_adapter;
const formal = zygos.formal_lean4;
const Generator = formal.FormalTheoremGenerator;
const SeqOp = Generator.SeqOp;
const CFG = zygos.jit.smt_export.ControlFlowGraph;

// The theorem generator is fed by the adapter's graph projection, never by
// hand-written name strings: the sequence the theorem declares is the
// projected sequence of a real graph, element for element, and everything
// the projection could not represent stays in the adapter report's counts.
//
// Hand-built graph, derived by hand from the projection table:
//
//   block 0: i32_load (offset 4), i32_add, atomic_rmw_add, i64_mul,
//            branch_if, terminator .branch, successors {1, 2}
//     -> [load 4, add, mul, branch 1, branch 2]; atomic_rmw_add counted.
//   block 1: phi, i32_store (offset 8), jump, successors {2}, preds [0]
//     -> [phi [0], store 8, branch 2]
//   block 2: phi, i32_sub, i32_eq, ret, preds [0, 1]
//     -> [phi [0, 1], sub]; i32_eq and ret counted.
//
// Totals: 3 blocks, 12 instructions, 9 projected, 3 branch edges,
// 3 unrepresentable (atomic_rmw_add, i32_eq, ret); the projected sequence
// has 10 operations (9 projected - 2 control instructions + 3 edges).
fn buildMixedCfg(allocator: std.mem.Allocator) !CFG {
    var cfg = CFG.init(allocator);
    errdefer cfg.deinit();

    _ = try cfg.newBlock();
    _ = try cfg.newBlock();
    _ = try cfg.newBlock();

    const b0 = cfg.getBlock(0);
    try b0.addInstr(.{ .op = .i32_load, .extra = 4 });
    try b0.addInstr(.{ .op = .i32_add });
    try b0.addInstr(.{ .op = .atomic_rmw_add });
    try b0.addInstr(.{ .op = .i64_mul });
    try b0.addInstr(.{ .op = .branch_if, .extra = 1 });
    b0.terminator = .branch;
    b0.successors = .{ 1, 2 };

    const b1 = cfg.getBlock(1);
    try b1.addInstr(.{ .op = .phi });
    try b1.addInstr(.{ .op = .i32_store, .extra = 8 });
    try b1.addInstr(.{ .op = .jump, .extra = 2 });
    b1.terminator = .jump;
    b1.successors = .{ 2, null };
    try b1.predecessors.append(0);

    const b2 = cfg.getBlock(2);
    try b2.addInstr(.{ .op = .phi });
    try b2.addInstr(.{ .op = .i32_sub });
    try b2.addInstr(.{ .op = .i32_eq });
    try b2.addInstr(.{ .op = .ret });
    b2.terminator = .ret;
    try b2.predecessors.append(0);
    try b2.predecessors.append(1);

    return cfg;
}

fn expectSeqTexts(allocator: std.mem.Allocator, seq: []const SeqOp, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, seq.len);
    for (seq, expected) |op, want| {
        const text = try op.leanText(allocator);
        defer allocator.free(text);
        try std.testing.expectEqualStrings(want, text);
    }
}

test "generator declares the projected sequence of a mixed graph, kernel-checked" {
    const allocator = std.testing.allocator;
    try std.testing.expect(formal.Lean4CiPipeline.isLeanAvailable(allocator));

    var cfg = try buildMixedCfg(allocator);
    defer cfg.deinit();

    // The projection and the export of the same graph report identically.
    var exporter = formal.Lean4Exporter.init(allocator);
    defer exporter.deinit();
    try exporter.emitPreamble();
    var export_report = try adapter.exportGraph(allocator, &exporter, 0, &cfg);
    defer export_report.deinit(allocator);

    var projection = try adapter.projectGraph(allocator, &cfg);
    defer projection.deinit(allocator);
    const report = &projection.report;

    try std.testing.expectEqual(export_report.blocks_exported, report.blocks_exported);
    try std.testing.expectEqual(export_report.instructions_projected, report.instructions_projected);
    try std.testing.expectEqual(export_report.branch_edges, report.branch_edges);
    try std.testing.expectEqual(export_report.unrepresentableTotal(), report.unrepresentableTotal());
    try std.testing.expectEqual(@as(usize, 3), report.blocks_exported);
    try std.testing.expectEqual(@as(usize, 9), report.instructions_projected);
    try std.testing.expectEqual(@as(usize, 3), report.branch_edges);
    try std.testing.expectEqual(@as(usize, 3), report.unrepresentableTotal());
    try std.testing.expectEqual(@as(usize, 1), report.countFor(.atomic_rmw_add));
    try std.testing.expectEqual(@as(usize, 1), report.countFor(.i32_eq));
    try std.testing.expectEqual(@as(usize, 1), report.countFor(.ret));
    // The accounting closes: projected + counted = built.
    try std.testing.expectEqual(@as(usize, 12), report.instructions_projected + report.unrepresentableTotal());

    // The projected sequence itself, element for element. The atomic
    // read-modify-write is not in it: it was counted above, and the one
    // plain add in the sequence is the graph's own i32_add.
    try expectSeqTexts(allocator, projection.seq, &.{
        "SSAOp.load 4",
        "SSAOp.add",
        "SSAOp.mul",
        "SSAOp.branch 1",
        "SSAOp.branch 2",
        "SSAOp.phi [0]",
        "SSAOp.store 8",
        "SSAOp.branch 2",
        "SSAOp.phi [0, 1]",
        "SSAOp.sub",
    });
    var add_count: usize = 0;
    for (projection.seq) |op| {
        if (op == .add) add_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), add_count);

    // The theorem declares exactly that sequence and the kernel accepts it.
    const theorem = try Generator.generatePreservationTheoremFromSeq(allocator, "mixed_graph", projection.seq);
    defer allocator.free(theorem);
    try std.testing.expect(std.mem.indexOf(u8, theorem, "def compiled_ops_mixed_graph : List SSAOp := [SSAOp.load 4, SSAOp.add, SSAOp.mul, SSAOp.branch 1, SSAOp.branch 2, SSAOp.phi [0], SSAOp.store 8, SSAOp.branch 2, SSAOp.phi [0, 1], SSAOp.sub]") != null);
    try std.testing.expect(try formal.Lean4CiPipeline.runLean4Stdin(allocator, theorem));

    // The adapter's graph-fed entry point produces the same artifact.
    const via_adapter = try adapter.generateGraphTheorem(allocator, "mixed_graph", &cfg);
    defer allocator.free(via_adapter);
    try std.testing.expectEqualStrings(theorem, via_adapter);

    // A theorem whose interpreter step disagrees with the JIT step is
    // rejected by the kernel: the arithmetic content is really judged.
    const arm = "| SSAOp.add, a :: b :: rest => (b + a) :: rest";
    const arm_at = std.mem.indexOf(u8, theorem, arm) orelse return error.MissingInterpArm;
    const widened = try std.fmt.allocPrint(allocator, "{s}(b + a + 1) :: rest{s}", .{
        theorem[0 .. arm_at + std.mem.indexOf(u8, arm, "(b + a)").?],
        theorem[arm_at + arm.len ..],
    });
    defer allocator.free(widened);
    try std.testing.expect(!try formal.Lean4CiPipeline.runLean4Stdin(allocator, widened));
}

// Real-module fixture: two types, two functions, one memory. Func 0
// (i32) -> i32 mixes loads, a store, arithmetic and a comparison:
//   local.get 0; local.get 0; i32.load offset=4; i32.const 10; i32.add;
//   i32.store offset=8; local.get 0; i32.load offset=8; i32.const 100;
//   i32.gt_s
// Func 1 () -> i32 is i32.const 7. The builder's CFG for func 0 (derived
// from cfg/builder.zig and confirmed against the builder): one block with
// load_local x3, i32_load (4), const_i32 x2, i32_add, i32_store (8),
// i32_load (8), i32_gt_s, ret — projection [load 4, add, store 8, load 8],
// 7 unrepresentable of 11 instructions.
const real_fixture_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x0A, 0x02, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x60, 0x00, 0x01, 0x7F, 0x03, 0x03, 0x02, 0x00,
    0x01, 0x05, 0x03, 0x01, 0x00, 0x01, 0x0A, 0x1E,
    0x02, 0x17, 0x00, 0x20, 0x00, 0x20, 0x00, 0x28,
    0x00, 0x04, 0x41, 0x0A, 0x6A, 0x36, 0x00, 0x08,
    0x20, 0x00, 0x28, 0x00, 0x08, 0x41, 0x64, 0x4A,
    0x0B, 0x04, 0x00, 0x41, 0x07, 0x0B,
};

test "generator is fed by the builder CFG of a real module function" {
    if (!zygos.jit.has_native_jit) return;
    const allocator = std.testing.allocator;
    try std.testing.expect(formal.Lean4CiPipeline.isLeanAvailable(allocator));

    var mod = try zygos.parseAndValidate(allocator, &real_fixture_wasm);
    defer mod.deinit();

    const ft = mod.types[mod.functions[0]].def.func;
    var cfg = try zygos.jit.buildCfg(allocator, ft, mod.codes[0], false, &mod, false);
    defer cfg.deinit();

    var projection = try adapter.projectGraph(allocator, &cfg);
    defer projection.deinit(allocator);
    const report = &projection.report;

    try std.testing.expectEqual(@as(usize, 1), report.blocks_exported);
    try std.testing.expectEqual(@as(usize, 4), report.instructions_projected);
    try std.testing.expectEqual(@as(usize, 0), report.branch_edges);
    try std.testing.expectEqual(@as(usize, 7), report.unrepresentableTotal());
    try std.testing.expectEqual(@as(usize, 3), report.countFor(.load_local));
    try std.testing.expectEqual(@as(usize, 2), report.countFor(.const_i32));
    try std.testing.expectEqual(@as(usize, 1), report.countFor(.i32_gt_s));
    try std.testing.expectEqual(@as(usize, 1), report.countFor(.ret));
    try std.testing.expectEqual(@as(usize, 11), report.instructions_projected + report.unrepresentableTotal());

    try expectSeqTexts(allocator, projection.seq, &.{
        "SSAOp.load 4",
        "SSAOp.add",
        "SSAOp.store 8",
        "SSAOp.load 8",
    });

    const theorem = try adapter.generateGraphTheorem(allocator, "real_func", &cfg);
    defer allocator.free(theorem);
    try std.testing.expect(std.mem.indexOf(u8, theorem, "def compiled_ops_real_func : List SSAOp := [SSAOp.load 4, SSAOp.add, SSAOp.store 8, SSAOp.load 8]") != null);
    try std.testing.expect(try formal.Lean4CiPipeline.runLean4Stdin(allocator, theorem));
}

test "name classification is exact: no substring match, no silent drop, no fabricated op" {
    const allocator = std.testing.allocator;
    try std.testing.expect(formal.Lean4CiPipeline.isLeanAvailable(allocator));

    // The substring classifier this unit replaces read "atomic_rmw_add" as
    // a plain add. Exact classification refuses the name outright.
    try std.testing.expectError(error.UnrecognizedOpName, Generator.generatePreservationTheoremFromOps(allocator, "x", &.{"atomic_rmw_add"}));
    // IR opcode names are not model names.
    try std.testing.expectError(error.UnrecognizedOpName, Generator.generatePreservationTheoremFromOps(allocator, "x", &.{"i32_add"}));
    // A payload on a payload-free operation, a missing payload and a
    // non-canonical phi list are all refused, never approximated.
    try std.testing.expectError(error.UnrecognizedOpName, Generator.generatePreservationTheoremFromOps(allocator, "x", &.{"add 3"}));
    try std.testing.expectError(error.UnrecognizedOpName, Generator.generatePreservationTheoremFromOps(allocator, "x", &.{"load"}));
    try std.testing.expectError(error.UnrecognizedOpName, Generator.generatePreservationTheoremFromOps(allocator, "x", &.{"load x"}));
    try std.testing.expectError(error.UnrecognizedOpName, Generator.generatePreservationTheoremFromOps(allocator, "x", &.{"phi [0,1]"}));

    // The names the adapter emits parse exactly, and the name-fed entry
    // point produces the identical artifact as the structured feed.
    const names = [_][]const u8{ "load 0", "add", "phi [0, 1]", "branch 2", "store 8" };
    const preds = [_]u32{ 0, 1 };
    const structured = [_]SeqOp{ .{ .load = 0 }, .add, .{ .phi = &preds }, .{ .branch = 2 }, .{ .store = 8 } };
    const from_names = try Generator.generatePreservationTheoremFromOps(allocator, "exact_feed", &names);
    defer allocator.free(from_names);
    const from_seq = try Generator.generatePreservationTheoremFromSeq(allocator, "exact_feed", &structured);
    defer allocator.free(from_seq);
    try std.testing.expectEqualStrings(from_seq, from_names);
    try std.testing.expect(try formal.Lean4CiPipeline.runLean4Stdin(allocator, from_names));

    // An empty sequence stays empty: the old classifier fabricated a
    // single add for it. The theorem over the empty sequence still
    // verifies, and its compiled_ops is the empty list.
    const empty = try Generator.generatePreservationTheoremFromOps(allocator, "empty_seq", &.{});
    defer allocator.free(empty);
    try std.testing.expect(std.mem.indexOf(u8, empty, "def compiled_ops_empty_seq : List SSAOp := []") != null);
    try std.testing.expect(try formal.Lean4CiPipeline.runLean4Stdin(allocator, empty));
}
