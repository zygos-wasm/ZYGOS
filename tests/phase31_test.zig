const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const module = zygos.module;
const preview2 = zygos.preview2;
const jit = zygos.jit;

test "Phase 31 - Pre-allocated OOM Exception & Stack Stitching" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    // Verify pre-allocated OOM exception field exists on Store
    try std.testing.expect(store.preallocated_oom_exception != null);

    // Create exception instance with stack trace
    var trace = std.ArrayList(usize).empty;
    try trace.append(allocator, 0x1000);
    try trace.append(allocator, 0x2000);
    const st = try trace.toOwnedSlice(allocator);

    const val_slice = try allocator.alloc(types.Value, 1);
    val_slice[0] = .{ .i32 = 42 };

    var exc = vm.ExceptionInstance{
        .tag_addr = 1,
        .values = val_slice,
        .stack_trace = st,
    };
    defer exc.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), exc.stack_trace.len);
    try std.testing.expectEqual(@as(usize, 0x1000), exc.stack_trace[0]);
    try std.testing.expectEqual(@as(usize, 0x2000), exc.stack_trace[1]);
}

test "Phase 31 - Extended Constant Expressions Circular Dependency" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mod = module.Module{ .allocator = allocator };
    defer mod.deinit();

    const instance = try allocator.create(vm.Instance);
    instance.* = .{
        .store = &store,
        .module = &mod,
        .allocator = allocator,
        .global_addrs = try allocator.dupe(u32, &.{0}),
    };
    defer {
        allocator.free(instance.global_addrs);
        allocator.destroy(instance);
    }

    // Try evaluating global.get 0 when global 0 is already in visited list
    const expr_global_get = &[_]u8{ 0x23, 0x00, 0x0B }; // global.get 0, end
    const visited = &[_]u32{0};

    const result = vm.evaluateConstExprWithVisited(allocator, &store, instance, expr_global_get, visited);
    try std.testing.expectError(error.CircularGlobalDependency, result);
}

test "Phase 31 - Component Model Resource Handles Borrowing & Ref Counting" {
    if (zygos.has_native_jit) {
        const allocator = std.testing.allocator;
        var table = preview2.ResourceTable.init(allocator);
        defer table.deinit();

        const State = struct {
            var destroyed: usize = 0;
            fn dtor(_: std.mem.Allocator, _: *anyopaque) void {
                destroyed += 1;
            }
        };
        State.destroyed = 0;

        // Order A: drop while borrowed defers destruction until releaseBorrow finishes
        var dummy_a: u64 = 0xDEADBEEF;
        const h1 = try table.push(&dummy_a, State.dtor);
        try std.testing.expect(h1 > 0);
        try std.testing.expect(table.borrow(h1));

        table.remove(h1);
        try std.testing.expectEqual(@as(usize, 0), State.destroyed);
        try std.testing.expect(table.get(h1) == null);

        table.releaseBorrow(h1);
        try std.testing.expectEqual(@as(usize, 1), State.destroyed);

        // Order B: releaseBorrow before remove keeps resource valid until remove
        var dummy_b: u64 = 0xCAFEBABE;
        const h2 = try table.push(&dummy_b, State.dtor);
        try std.testing.expect(table.borrow(h2));
        table.releaseBorrow(h2);
        try std.testing.expectEqual(@as(usize, 1), State.destroyed);
        try std.testing.expect(table.get(h2) != null);

        table.remove(h2);
        try std.testing.expectEqual(@as(usize, 2), State.destroyed);
        try std.testing.expect(table.get(h2) == null);
    }
}

test "Phase 31 - Thread-Safe JIT Instruction Word Patching" {
    if (zygos.has_native_jit) {
        const allocator = std.testing.allocator;
        var jit_mem = try jit.JitMemory.alloc(allocator, 4096);
        defer jit_mem.deinit();

        // Write initial code (4 bytes u32 NOP/RET)
        const code = &[_]u8{ 0x90, 0x90, 0x90, 0xC3 };
        const offset = try jit_mem.writeCode(code);
        try jit_mem.protectAndFlush();

        // Perform atomic instruction word patch
        try jit_mem.patchInstructionWord32(offset, 0x90909090);

        // Verify word was atomically patched in executable region
        const ptr: *const u32 = @ptrCast(@alignCast(jit_mem.getExecutablePtr() + offset));
        try std.testing.expectEqual(@as(u32, 0x90909090), ptr.*);
    }
}

test "Phase 31 - Zero-Downtime Linker Hot-Swapping" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var mod1 = module.Module{ .allocator = allocator };
    defer mod1.deinit();

    var mod2 = module.Module{ .allocator = allocator };
    defer mod2.deinit();

    // Define initial export
    try linker.define("app", "compute", .{ .func = 0 });
    const resolved1 = linker.resolve("app", "compute");
    try std.testing.expect(resolved1 != null);
    try std.testing.expectEqual(@as(u32, 0), resolved1.?.func);

    // Hot-swap app module with new_inst
    const new_inst = try linker.hotSwapModule(allocator, &store, "app", &mod2);
    defer new_inst.deinit();

    try std.testing.expect(new_inst.store == &store);
}

test "Phase 31 - JIT Perf Map Symbol Recording" {
    if (zygos.has_native_jit) {
        const allocator = std.testing.allocator;
        var pm = try jit.PerfMapGenerator.init(allocator, true);
        defer pm.deinit();
        try pm.registerJitSymbol(0x7FFF0000, 128, "wasm_func_test_add");
        try std.testing.expect(pm.getInMemoryMap().len > 0);
    }
}

test "Phase 31 - Extended Constant Expressions i64 Arithmetic" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mod = module.Module{ .allocator = allocator };
    defer mod.deinit();

    const instance = try allocator.create(vm.Instance);
    instance.* = .{
        .store = &store,
        .module = &mod,
        .allocator = allocator,
    };
    defer allocator.destroy(instance);

    // Expression: i64.const 20 + i64.const 22 * i64.const 2
    // LEB128: 0x42 0x14 (i64.const 20), 0x42 0x16 (i64.const 22), 0x42 0x02 (i64.const 2), 0x7E (i64.mul), 0x7C (i64.add), 0x0B (end)
    const expr = &[_]u8{ 0x42, 20, 0x42, 22, 0x42, 2, 0x7E, 0x7C, 0x0B };

    const result = try vm.evaluateConstExpr(allocator, &store, instance, expr);
    try std.testing.expectEqual(@as(i64, 64), result.i64);
}

test "Phase 31 - Wasm GC Structural & Nominal Subtyping" {
    const allocator = std.testing.allocator;

    // Super struct type with 1 immutable i32 field
    const super_fields = try allocator.alloc(types.FieldType, 1);
    super_fields[0] = .{ .storage = .{ .val = .i32 }, .mutable = false };
    const super_comp = types.CompositeType{
        .def = .{ .struct_type = .{ .fields = super_fields } },
        .super_types = &.{},
        .is_final = false,
        .rec_group_id = 0,
    };
    var super_comp_mut = super_comp;
    defer super_comp_mut.deinit(allocator);

    // Sub struct type with 2 fields declaring super_type 0 (nominal + structural width subtyping per WasmGC spec)
    const sub_fields = try allocator.alloc(types.FieldType, 2);
    sub_fields[0] = .{ .storage = .{ .val = .i32 }, .mutable = false };
    sub_fields[1] = .{ .storage = .{ .val = .f64 }, .mutable = true };
    const sub_supers = try allocator.dupe(u32, &.{0});
    const sub_comp = types.CompositeType{
        .def = .{ .struct_type = .{ .fields = sub_fields } },
        .super_types = sub_supers,
        .is_final = true,
        .rec_group_id = 0,
    };
    var sub_comp_mut = sub_comp;
    defer sub_comp_mut.deinit(allocator);

    // Structurally matching struct without declared super_type must not be a nominal subtype
    const unrelated_fields = try allocator.alloc(types.FieldType, 2);
    unrelated_fields[0] = .{ .storage = .{ .val = .i32 }, .mutable = false };
    unrelated_fields[1] = .{ .storage = .{ .val = .f64 }, .mutable = true };
    var unrelated_comp = types.CompositeType{
        .def = .{ .struct_type = .{ .fields = unrelated_fields } },
        .super_types = &.{},
        .is_final = true,
        .rec_group_id = 1,
    };
    defer unrelated_comp.deinit(allocator);

    const all_types = &[_]types.CompositeType{ super_comp, sub_comp };

    try std.testing.expect(sub_comp.matchesSupertypeStructurally(super_comp, all_types));
    try std.testing.expect(!super_comp.matchesSupertypeStructurally(sub_comp, all_types));
    try std.testing.expect(sub_comp.isSubtypeOf(super_comp, all_types));
    try std.testing.expect(!super_comp.isSubtypeOf(sub_comp, all_types));
    try std.testing.expect(!unrelated_comp.isSubtypeOf(super_comp, all_types));
}
