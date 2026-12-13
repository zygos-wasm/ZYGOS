const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const errors = zygos.errors;
const Value = types.Value;
const ffi = zygos.ffi;
const jit = zygos.jit;

test "Enterprise SDK Contract 1: C-API ABI FFI Value Struct & Roundtrip Conversion" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    // Verify zygos_value_ffi bit layout and conversions
    const val_i32 = Value{ .i32 = 42 };
    const ffi_i32 = ffi.zygos_value_ffi.fromNative(val_i32);
    try std.testing.expectEqual(@as(u32, 0), ffi_i32.kind);
    try std.testing.expectEqual(@as(i32, 42), ffi_i32.val.i32);
    try std.testing.expectEqual(val_i32, ffi_i32.toNative());

    const val_i64 = Value{ .i64 = 0x1122334455667788 };
    const ffi_i64 = ffi.zygos_value_ffi.fromNative(val_i64);
    try std.testing.expectEqual(@as(u32, 1), ffi_i64.kind);
    try std.testing.expectEqual(@as(i64, 0x1122334455667788), ffi_i64.val.i64);
    try std.testing.expectEqual(val_i64, ffi_i64.toNative());

    const val_f32 = Value{ .f32 = 3.14159 };
    const ffi_f32 = ffi.zygos_value_ffi.fromNative(val_f32);
    try std.testing.expectEqual(@as(u32, 2), ffi_f32.kind);
    try std.testing.expectEqual(@as(f32, 3.14159), ffi_f32.val.f32);
    try std.testing.expectEqual(val_f32, ffi_f32.toNative());

    const val_f64 = Value{ .f64 = 2.718281828459 };
    const ffi_f64 = ffi.zygos_value_ffi.fromNative(val_f64);
    try std.testing.expectEqual(@as(u32, 3), ffi_f64.kind);
    try std.testing.expectEqual(@as(f64, 2.718281828459), ffi_f64.val.f64);
    try std.testing.expectEqual(val_f64, ffi_f64.toNative());
}

test "Enterprise SDK Contract 2: Graph Coloring Register Allocator Execution" {
    const allocator = std.testing.allocator;

    const GraphColoringAllocator = zygos.graph_coloring.GraphColoringAllocator;

    var cfg = jit.ir.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const b0 = try cfg.newBlock();
    cfg.next_vreg = 4;

    // v0 = v1 + v2
    try cfg.blocks.items[b0].instructions.append(.{
        .op = .i32_add,
        .dst = .{ .vreg = 0 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });
    // v3 = v0 + v1
    try cfg.blocks.items[b0].instructions.append(.{
        .op = .i32_add,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 0 },
        .src2 = .{ .vreg = 1 },
    });

    var gc_alloc = GraphColoringAllocator.init(allocator);
    defer gc_alloc.deinit();

    const reg_assignments = try gc_alloc.allocate(&cfg);
    try std.testing.expectEqual(@as(usize, 4), reg_assignments.len);
}

test "Enterprise SDK Contract 3: SSA Optimizer Constant Folding & Dead Code Elimination" {
    const allocator = std.testing.allocator;

    const SsaOptimizerP24 = zygos.optimizer_p24.SsaOptimizerP24;

    var cfg = jit.ir.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const b0 = try cfg.newBlock();
    cfg.next_vreg = 3;

    // 1. Foldable constant instruction: v0 = 10 + 32
    try cfg.blocks.items[b0].instructions.append(.{
        .op = .i32_add,
        .dst = .{ .vreg = 0 },
        .src1 = .{ .imm_i32 = 10 },
        .src2 = .{ .imm_i32 = 32 },
    });

    // 2. Dead instruction whose destination v1 is never used: v1 = 100 - 50
    try cfg.blocks.items[b0].instructions.append(.{
        .op = .i32_sub,
        .dst = .{ .vreg = 1 },
        .src1 = .{ .imm_i32 = 100 },
        .src2 = .{ .imm_i32 = 50 },
    });

    // 3. Live instruction using v0: v2 = v0 + 1
    try cfg.blocks.items[b0].instructions.append(.{
        .op = .i32_add,
        .dst = .{ .vreg = 2 },
        .src1 = .{ .vreg = 0 },
        .src2 = .{ .imm_i32 = 1 },
    });

    var optimizer = SsaOptimizerP24.init(allocator);
    try optimizer.optimize(&cfg);

    try std.testing.expect(optimizer.folded_constants >= 1);
    try std.testing.expect(optimizer.eliminated_dead_instructions >= 1);

    // Verify first instruction was folded to mov imm_i32(42)
    try std.testing.expectEqual(jit.ir.IrOpcode.mov, cfg.blocks.items[b0].instructions.items[0].op);
    try std.testing.expectEqual(@as(i32, 42), cfg.blocks.items[b0].instructions.items[0].src1.imm_i32);
}

test "Enterprise SDK Contract 4: FFI Host Exception Protocol" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    ffi.zygos_set_host_exception(&store, "Custom enterprise exception occurred");
    var out_len: usize = 0;
    const msg_ptr = ffi.zygos_get_host_exception(&store, &out_len);
    try std.testing.expect(msg_ptr != null);
    try std.testing.expect(out_len > 0);
    try std.testing.expectEqualStrings("Custom enterprise exception occurred", msg_ptr.?[0..out_len]);

    ffi.zygos_clear_host_exception(&store);
    const cleared_ptr = ffi.zygos_get_host_exception(&store, &out_len);
    try std.testing.expect(cleared_ptr == null);
    try std.testing.expectEqual(@as(usize, 0), out_len);
}
