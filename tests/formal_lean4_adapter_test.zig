const std = @import("std");
const zygos = @import("zygos");

const adapter = zygos.jit.formal_lean4_adapter;
const formal = zygos.formal_lean4;
const CFG = zygos.jit.smt_export.ControlFlowGraph;

// Hand-built graph whose projection is derived by hand from the model
// vocabulary in formal_lean4.zig (SSAOp has exactly seven constructors):
//
//   block 0: i32_load (offset 4), i32_add, i64_mul, f64_sqrt, branch_if
//            terminator .branch, successors {1, 2}
//     -> [load 4, add, mul, branch 1, branch 2]; f64_sqrt has no constructor.
//   block 1: phi, i32_store (offset 8), jump
//            terminator .jump, successors {2}, predecessors [0]
//     -> [phi [0], store 8, branch 2]
//   block 2: phi, i32_sub, ret
//            terminator .ret, predecessors [0, 1]
//     -> [phi [0, 1], sub]; ret has no constructor.
//
// Totals: 3 blocks, 9 projected instructions, 3 branch edges,
// 2 unrepresentable instructions (f64_sqrt, ret) out of 11.
fn buildDiscriminatingCfg(allocator: std.mem.Allocator) !CFG {
    var cfg = CFG.init(allocator);
    errdefer cfg.deinit();

    _ = try cfg.newBlock();
    _ = try cfg.newBlock();
    _ = try cfg.newBlock();
    const b0 = cfg.getBlock(0);
    try b0.addInstr(.{ .op = .i32_load, .extra = 4 });
    try b0.addInstr(.{ .op = .i32_add });
    try b0.addInstr(.{ .op = .i64_mul });
    try b0.addInstr(.{ .op = .f64_sqrt });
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
    try b2.addInstr(.{ .op = .ret });
    b2.terminator = .ret;
    try b2.predecessors.append(0);
    try b2.predecessors.append(1);

    return cfg;
}

test "adapter projects a hand-built CFG block by block and counts the rest" {
    const allocator = std.testing.allocator;
    var cfg = try buildDiscriminatingCfg(allocator);
    defer cfg.deinit();

    var exporter = formal.Lean4Exporter.init(allocator);
    defer exporter.deinit();
    try exporter.emitPreamble();

    var report = try adapter.exportGraph(allocator, &exporter, 0, &cfg);
    defer report.deinit(allocator);

    const code = exporter.getLeanCode();
    try std.testing.expect(std.mem.indexOf(u8, code, "def block_0_0 : SSABlock := { id := 0, ops := [SSAOp.load 4, SSAOp.add, SSAOp.mul, SSAOp.branch 1, SSAOp.branch 2] }") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "def block_0_1 : SSABlock := { id := 1, ops := [SSAOp.phi [0], SSAOp.store 8, SSAOp.branch 2] }") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "def block_0_2 : SSABlock := { id := 2, ops := [SSAOp.phi [0, 1], SSAOp.sub] }") != null);

    try std.testing.expectEqual(@as(usize, 3), report.blocks_exported);
    try std.testing.expectEqual(@as(usize, 9), report.instructions_projected);
    try std.testing.expectEqual(@as(usize, 3), report.branch_edges);
    try std.testing.expectEqual(@as(usize, 2), report.unrepresentableTotal());
    try std.testing.expectEqual(@as(usize, 1), report.countFor(.f64_sqrt));
    try std.testing.expectEqual(@as(usize, 1), report.countFor(.ret));
    // The accounting closes: every instruction is projected or counted.
    try std.testing.expectEqual(@as(usize, 11), report.instructions_projected + report.unrepresentableTotal());
}

test "adapter export passes the real Lean kernel, two functions without collision" {
    const allocator = std.testing.allocator;
    try std.testing.expect(formal.Lean4CiPipeline.isLeanAvailable(allocator));

    var cfg = try buildDiscriminatingCfg(allocator);
    defer cfg.deinit();

    var cfg2 = CFG.init(allocator);
    defer cfg2.deinit();
    _ = try cfg2.newBlock();
    const only = cfg2.getBlock(0);
    try only.addInstr(.{ .op = .i32_add });
    only.terminator = .ret;

    var exporter = formal.Lean4Exporter.init(allocator);
    defer exporter.deinit();
    try exporter.emitPreamble();

    var report0 = try adapter.exportGraph(allocator, &exporter, 0, &cfg);
    defer report0.deinit(allocator);
    var report1 = try adapter.exportGraph(allocator, &exporter, 1, &cfg2);
    defer report1.deinit(allocator);

    const code = exporter.getLeanCode();
    // The second function's block 0 must not redefine the first one's.
    try std.testing.expect(std.mem.indexOf(u8, code, "def block_1_0 : SSABlock := { id := 0, ops := [SSAOp.add] }") != null);
    try std.testing.expect(try formal.Lean4CiPipeline.runLean4Stdin(allocator, code));
}

test "opcode classification is exact and never borrows a purer operation" {
    try std.testing.expectEqual(adapter.OpClass.add, adapter.classifyOpcode(.i64_add));
    try std.testing.expectEqual(adapter.OpClass.add, adapter.classifyOpcode(.f32_add));
    try std.testing.expectEqual(adapter.OpClass.sub, adapter.classifyOpcode(.i32_sub));
    try std.testing.expectEqual(adapter.OpClass.mul, adapter.classifyOpcode(.f64_mul));
    try std.testing.expectEqual(adapter.OpClass.div, adapter.classifyOpcode(.i32_div_u));
    try std.testing.expectEqual(adapter.OpClass.div, adapter.classifyOpcode(.f32_div));
    try std.testing.expectEqual(adapter.OpClass.load, adapter.classifyOpcode(.i32_load));
    try std.testing.expectEqual(adapter.OpClass.load, adapter.classifyOpcode(.i64_load32_s));
    try std.testing.expectEqual(adapter.OpClass.store, adapter.classifyOpcode(.i64_store32));
    try std.testing.expectEqual(adapter.OpClass.phi, adapter.classifyOpcode(.phi));
    try std.testing.expectEqual(adapter.OpClass.control, adapter.classifyOpcode(.jump));
    try std.testing.expectEqual(adapter.OpClass.control, adapter.classifyOpcode(.branch_if));
    try std.testing.expectEqual(adapter.OpClass.control, adapter.classifyOpcode(.br_table));
    // An atomic read-modify-write is not a plain add, a remainder is not a
    // division and an atomic access is not a plain load or store: all stay
    // outside the model instead of being approximated by a purer operation.
    try std.testing.expectEqual(adapter.OpClass.unrepresentable, adapter.classifyOpcode(.atomic_rmw_add));
    try std.testing.expectEqual(adapter.OpClass.unrepresentable, adapter.classifyOpcode(.atomic_load));
    try std.testing.expectEqual(adapter.OpClass.unrepresentable, adapter.classifyOpcode(.atomic_store));
    try std.testing.expectEqual(adapter.OpClass.unrepresentable, adapter.classifyOpcode(.i32_rem_s));
    try std.testing.expectEqual(adapter.OpClass.unrepresentable, adapter.classifyOpcode(.i32_eq));
    try std.testing.expectEqual(adapter.OpClass.unrepresentable, adapter.classifyOpcode(.ret));
    try std.testing.expectEqual(adapter.OpClass.unrepresentable, adapter.classifyOpcode(.unreachable_trap));
    try std.testing.expectEqual(adapter.OpClass.unrepresentable, adapter.classifyOpcode(.mov));
    try std.testing.expectEqual(adapter.OpClass.unrepresentable, adapter.classifyOpcode(.call));
}

test "eq_proof carries its two sides and the kernel judges them" {
    const allocator = std.testing.allocator;
    const expr = formal.Lean4Expr{ .eq_proof = .{ .lhs = "(1 + 1 : Nat)", .rhs = "2" } };
    const text = try expr.format(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("(rfl : (1 + 1 : Nat) = 2)", text);

    const same = formal.Lean4Expr{ .eq_proof = .{ .lhs = "x", .rhs = "x" } };
    const same_text = try same.format(allocator);
    defer allocator.free(same_text);
    try std.testing.expectEqualStrings("(rfl : x = x)", same_text);

    try std.testing.expect(formal.Lean4CiPipeline.isLeanAvailable(allocator));
    const good = try std.fmt.allocPrint(allocator, "example : (1 + 1 : Nat) = 2 := {s}", .{text});
    defer allocator.free(good);
    try std.testing.expect(try formal.Lean4CiPipeline.runLean4Stdin(allocator, good));

    const bad_expr = formal.Lean4Expr{ .eq_proof = .{ .lhs = "(1 + 1 : Nat)", .rhs = "3" } };
    const bad_text = try bad_expr.format(allocator);
    defer allocator.free(bad_text);
    const bad = try std.fmt.allocPrint(allocator, "example : (1 + 1 : Nat) = 3 := {s}", .{bad_text});
    defer allocator.free(bad);
    try std.testing.expect(!try formal.Lean4CiPipeline.runLean4Stdin(allocator, bad));
}
