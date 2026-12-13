const std = @import("std");
const zygos = @import("zygos");
const Store = zygos.Store;
const Instance = zygos.Instance;
const Interpreter = zygos.Interpreter;
const Value = zygos.Value;

test "Advanced Features - Liquid Code Thread Migration" {
    const allocator = std.testing.allocator;

    var source_store = Store.init(allocator);
    defer source_store.deinit();

    var target_store = Store.init(allocator);
    defer target_store.deinit();

    // Create a mock interpreter in source store
    var source_interp = Interpreter.init(allocator, &source_store, 0);
    defer source_interp.deinit();

    // Push values onto source stack
    try source_interp.stack.values.append(allocator, .{ .i32 = 42 });
    try source_interp.stack.values.append(allocator, .{ .i32 = 1337 });

    // Set suspended program counter
    source_interp.suspended_pc = 256;

    // Migrate the thread to target store using MigrationManager
    var mig_mgr = zygos.migration.MigrationManager.init(allocator);

    const dummy_instance = try allocator.create(Instance);
    defer allocator.destroy(dummy_instance);
    dummy_instance.* = .{
        .store = &target_store,
        .module = undefined,
        .allocator = allocator,
        .id = 1234,
        .telemetry = null,
    };

    const target_interp = try mig_mgr.migrateThread(&source_interp, &target_store, dummy_instance);
    defer {
        target_interp.deinit();
        allocator.destroy(target_interp);
    }

    // Verify migrated state
    try std.testing.expectEqual(@as(usize, 256), target_interp.suspended_pc);
    try std.testing.expectEqual(@as(usize, 2), target_interp.stack.values.items.len);
    try std.testing.expectEqual(@as(i32, 42), target_interp.stack.values.items[0].i32);
    try std.testing.expectEqual(@as(i32, 1337), target_interp.stack.values.items[1].i32);
}

test "Advanced Features - Time-Travel Execution Checkpoints" {
    const allocator = std.testing.allocator;
    var store = Store.init(allocator);
    defer store.deinit();

    var interp = Interpreter.init(allocator, &store, 0);
    defer interp.deinit();

    // Setup initial state
    try interp.stack.values.append(allocator, .{ .i32 = 100 });
    interp.current_pc = 10;

    // Create time-travel checkpoint
    var checkpoint = try interp.createCheckpoint(allocator);
    defer checkpoint.deinit(allocator);

    // Modify state (simulating buggy forward execution)
    try interp.stack.values.append(allocator, .{ .i32 = 200 });
    interp.current_pc = 20;

    // Rollback to checkpoint (time-travel backward)
    try interp.rollback(checkpoint);

    // Verify state was correctly restored
    try std.testing.expectEqual(@as(usize, 10), interp.current_pc);
    try std.testing.expectEqual(@as(usize, 1), interp.stack.values.items.len);
    try std.testing.expectEqual(@as(i32, 100), interp.stack.values.items[0].i32);
}

test "Advanced Features - Zero-Copy Memory Fabric" {
    const allocator = std.testing.allocator;

    var mem1 = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    defer mem1.deinit(allocator);

    var mem2 = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 0, .max = 0 });
    // Free initial shared_state of mem2 before sharing
    allocator.destroy(mem2.shared_state);

    // Write value into mem1
    mem1.data[10] = 99;

    // Establish homogeneous zero-copy memory fabric
    zygos.vm.MemoryInstance.createSharedMemoryFabric(&mem1, &mem2);

    // Verify shared access
    try std.testing.expectEqual(@as(u8, 99), mem2.data[10]);

    // Write to mem1 is instantly visible to mem2 without copy!
    mem1.data[20] = 77;
    try std.testing.expectEqual(@as(u8, 77), mem2.data[20]);

    // Write to mem2 is instantly visible to mem1!
    mem2.data[20] = 88;
    try std.testing.expectEqual(@as(u8, 88), mem1.data[20]);
}

test "Advanced Features - Cross-Language Inline JIT" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    // Caller code calling func_idx 2 (0x10 0x02) followed by end (0x0B)
    const caller_code = &[_]u8{ 0x10, 0x02, 0x0B };
    // Callee code (representing optimized JIT code from another language like Rust/Go)
    // which just pushes constant 42 (0x41 0x2A) and ends (0x0B)
    const callee_code = &[_]u8{ 0x41, 0x2A, 0x0B };

    // Perform cross-language bytecode inlining
    const inlined = try zygos.jit.impl.inlineComponentCall(allocator, caller_code, callee_code, 2);
    defer allocator.free(inlined);

    // Expected inlined code should have 0x41 0x2A 0x0B (inlined callee minus its end, plus caller's end)
    const expected = &[_]u8{ 0x41, 0x2A, 0x0B };
    try std.testing.expectEqualSlices(u8, expected, inlined);
}
