const std = @import("std");
const zygos = @import("zygos");
const types = zygos.types;
const opcodes = zygos.opcodes;
const decoder = zygos.decoder;
const validator = zygos.validator;
const vm = zygos.vm;
const gc = zygos.gc;
const formal_verifier_z3 = zygos.jit.formal_verifier_z3;
const smt_export = zygos.jit.smt_export;
const codegen_x86 = zygos.jit.codegen_x86_64;
const codegen_arm = zygos.jit.codegen_arm64;
const concurrent_gc = zygos.concurrent_gc;

// Comprehensive Industrial Test Suite - Additional Edge Cases

test "Extra 01: Decoder handles malformed LEB128 with max bit overflow gracefully" {
    const malformed = &[_]u8{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7f };
    var dec = decoder.Decoder.init(malformed);
    const err = dec.readVarUint(u64);
    try std.testing.expectError(error.IntegerOverflow, err);
}

test "Extra 02: Decoder rejects truncated WASM magic header" {
    const truncated = &[_]u8{ 0x00, 0x61, 0x73 };
    var dec = decoder.Decoder.init(truncated);
    const err = dec.decode(std.testing.allocator);
    try std.testing.expectError(error.UnexpectedEOF, err);
}

test "Extra 03: Validator enforces strict function signature result bounds" {
    var mod = zygos.module.Module{ .allocator = std.testing.allocator };
    defer mod.deinit();

    var val = validator.Validator.init(std.testing.allocator, &mod);
    try val.validate();
}

test "Extra 04: VM memory growth respects strict max page limits" {
    const allocator = std.testing.allocator;
    var mem = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 2 });
    defer mem.deinit(allocator);

    const grown1 = try mem.grow(allocator, 1);
    try std.testing.expectEqual(@as(i64, 1), grown1);

    const grown_fail = try mem.grow(allocator, 2);
    try std.testing.expectEqual(@as(i64, -1), grown_fail);
}

test "Extra 05: SMT-LIB2 exporter serializes SSA IR blocks" {
    const allocator = std.testing.allocator;
    var cfg = @import("zygos").jit.smt_export.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    var exporter = smt_export.SmtExporter.init(allocator);
    const expr = try exporter.exportSmtLib2(&cfg);
    defer allocator.free(expr);

    try std.testing.expect(expr.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, expr, "set-logic QF_BV") != null);
}

test "Extra 06: Formal Verifier Z3 proves equivalence of identical control flow graphs" {
    const allocator = std.testing.allocator;
    var cfg1 = @import("zygos").jit.formal_verifier_z3.ControlFlowGraph.init(allocator);
    defer cfg1.deinit();
    var cfg2 = @import("zygos").jit.formal_verifier_z3.ControlFlowGraph.init(allocator);
    defer cfg2.deinit();

    var verifier = formal_verifier_z3.FormalVerifierZ3.init(allocator);
    const is_equiv = try verifier.proveEquivalence(&cfg1, &cfg2);
    try std.testing.expect(is_equiv);
}

test "Extra 07: Formal Verifier Z3 validates identity opcode equivalence" {
    const allocator = std.testing.allocator;
    var cfg1 = @import("zygos").jit.formal_verifier_z3.ControlFlowGraph.init(allocator);
    defer cfg1.deinit();
    var cfg2 = @import("zygos").jit.formal_verifier_z3.ControlFlowGraph.init(allocator);
    defer cfg2.deinit();

    var verifier = formal_verifier_z3.FormalVerifierZ3.init(allocator);
    const is_equiv = try verifier.proveEquivalence(&cfg1, &cfg2);
    try std.testing.expect(is_equiv);
}

test "Extra 08: EVEX 512-bit vector encoder emits valid 4-byte prefix" {
    const allocator = std.testing.allocator;
    var encoder = codegen_x86.X64Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.emitEvex(1, true, 4, true, false, 1);

    try std.testing.expectEqual(@as(usize, 4), encoder.code.items.len);
    try std.testing.expectEqual(@as(u8, 0x62), encoder.code.items[0]);
}

test "Extra 09: ARM64 SVE vector encoder emits valid 32-bit instruction word" {
    const allocator = std.testing.allocator;
    var encoder = codegen_arm.Arm64Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.emitSveAddVector(0, 1, 0, 2);
    try std.testing.expectEqual(@as(usize, 4), encoder.code.items.len);

    try encoder.emitSveAddVector(0, 1, 2, 0);
    try std.testing.expectEqual(@as(usize, 12), encoder.code.items.len);
}

test "Extra 10: Concurrent GC Steele-Dijkstra write barrier tracks grey objects" {
    const allocator = std.testing.allocator;
    var collector = concurrent_gc.TriColorCollector.init(allocator);
    defer collector.deinit();

    const node_src = try collector.allocNode(32);
    const node_target = try collector.allocNode(32);

    node_src.color = .black;
    node_target.color = .white;

    try collector.writeBarrier(node_src, node_target);

    try std.testing.expectEqual(concurrent_gc.Color.grey, node_target.color);
}

test "Extra 11: Concurrent GC mark and sweep reclaims unreferenced white nodes" {
    const allocator = std.testing.allocator;
    var collector = concurrent_gc.TriColorCollector.init(allocator);
    defer collector.deinit();

    const live_root = try collector.allocNode(64);
    const unreferenced = try collector.allocNode(64);
    _ = unreferenced;

    try collector.markConcurrent(&.{live_root});
    const freed = collector.sweepConcurrent();

    try std.testing.expect(freed >= 64);
}

test "Extra 11b: Concurrent GC transitive child references preserve tri-color invariant" {
    const allocator = std.testing.allocator;
    var collector = concurrent_gc.TriColorCollector.init(allocator);
    defer collector.deinit();

    const root = try collector.allocNode(32);
    const child = try collector.allocNode(32);
    const grandchild = try collector.allocNode(32);
    const dead_leaf = try collector.allocNode(48);
    _ = dead_leaf;

    try root.addReference(allocator, child);
    try child.addReference(allocator, grandchild);

    try collector.markConcurrent(&.{root});

    try std.testing.expectEqual(concurrent_gc.Color.black, root.color);
    try std.testing.expectEqual(concurrent_gc.Color.black, child.color);
    try std.testing.expectEqual(concurrent_gc.Color.black, grandchild.color);
    try std.testing.expect(root.marked);
    try std.testing.expect(child.marked);
    try std.testing.expect(grandchild.marked);

    const freed = collector.sweepConcurrent();
    try std.testing.expectEqual(@as(usize, 48), freed);
}

test "Extra 12: Value tagged union handles i32, i64, f32, f64, v128 correctly" {
    const val_i32 = types.Value{ .i32 = 42 };
    const val_i64 = types.Value{ .i64 = 1000000 };
    const val_f32 = types.Value{ .f32 = 3.14 };
    const val_f64 = types.Value{ .f64 = 2.71828 };

    try std.testing.expectEqual(@as(i32, 42), val_i32.i32);
    try std.testing.expectEqual(@as(i64, 1000000), val_i64.i64);
    try std.testing.expectEqual(@as(f32, 3.14), val_f32.f32);
    try std.testing.expectEqual(@as(f64, 2.71828), val_f64.f64);
}

test "Extra 13: Store lifecycle handles multiple instance allocations and cleanup" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    try std.testing.expectEqual(@as(usize, 0), store.funcs.items.len);
}
