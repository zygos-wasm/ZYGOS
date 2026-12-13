const std = @import("std");
const zygos = @import("zygos");
const Validator = zygos.validator.Validator;
const types = zygos.types;
const Module = zygos.vm.Module;
const ValType = types.ValType;
const Value = types.Value;

test "Memory64 - Validator loads and stores" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    // Define 1 memory64
    mod.memories = try allocator.alloc(zygos.module.MemoryType, 1);
    mod.memories[0] = .{ .limits = .{ .min = 1, .max = 10, .is_64 = true } };

    // Function type: [i64] -> [i32]
    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{.i64}), .results = try allocator.dupe(types.ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: local.get 0 (i64), i32.load 0 0, end -> should succeed
    const body_success = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x20, 0x00, 0x28, 0x00, 0x00, 0x0B }),
    };
    defer allocator.free(body_success.locals);
    defer allocator.free(body_success.code);

    try validator.validateFunction(0, body_success);

    // Function type with i32 param: [i32] -> [i32]
    var mod_fail = Module{ .allocator = allocator };
    defer mod_fail.deinit();

    mod_fail.memories = try allocator.alloc(zygos.module.MemoryType, 1);
    mod_fail.memories[0] = .{ .limits = .{ .min = 1, .max = 10, .is_64 = true } };

    mod_fail.types = try allocator.alloc(types.CompositeType, 1);
    mod_fail.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{.i32}), .results = try allocator.dupe(types.ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod_fail.functions = try allocator.dupe(u32, &.{0});

    var validator_fail = Validator.init(allocator, &mod_fail);

    // Code: local.get 0 (i32), i32.load 0 0, end -> should fail with TypeMismatch
    const body_fail = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x20, 0x00, 0x28, 0x00, 0x00, 0x0B }),
    };
    defer allocator.free(body_fail.locals);
    defer allocator.free(body_fail.code);

    try std.testing.expectError(error.TypeMismatch, validator_fail.validateFunction(0, body_fail));
}

test "Memory64 - Validator memory.size and memory.grow" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.memories = try allocator.alloc(zygos.module.MemoryType, 1);
    mod.memories[0] = .{ .limits = .{ .min = 1, .max = 10, .is_64 = true } };

    // Function type: [i64] -> [i64]
    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{.i64}), .results = try allocator.dupe(types.ValType, &.{.i64}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: local.get 0 (i64), memory.grow 0, end -> should succeed
    const body_grow = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x20, 0x00, 0x40, 0x00, 0x0B }),
    };
    defer allocator.free(body_grow.locals);
    defer allocator.free(body_grow.code);

    try validator.validateFunction(0, body_grow);

    // Function type: [] -> [i64]
    allocator.free(mod.types[0].def.func.params);
    allocator.free(mod.types[0].def.func.results);
    mod.types[0].def.func.params = try allocator.dupe(types.ValType, &.{});
    mod.types[0].def.func.results = try allocator.dupe(types.ValType, &.{.i64});
    var validator_size = Validator.init(allocator, &mod);

    // Code: memory.size 0, end -> should succeed
    const body_size = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x3F, 0x00, 0x0B }),
    };
    defer allocator.free(body_size.locals);
    defer allocator.free(body_size.code);

    try validator_size.validateFunction(0, body_size);
}

test "Memory64 - VM Execution loads, stores, grow, size" {
    const allocator = std.testing.allocator;
    const vm = zygos.vm;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.memories = try allocator.alloc(zygos.module.MemoryType, 1);
    mod.memories[0] = .{ .limits = .{ .min = 1, .max = 10, .is_64 = true } };

    // Func 0: [] -> [i64] (returns current size)
    // Code: memory.size 0, end
    // Func 1: [i64] -> [i64] (grows memory)
    // Code: local.get 0, memory.grow 0, end
    // Func 2: [i64, i32] -> [] (writes i32 to 64-bit address)
    // Code: local.get 0, local.get 1, i32.store 0 0, end
    // Func 3: [i64] -> [i32] (reads i32 from 64-bit address)
    // Code: local.get 0, i32.load 0 0, end

    mod.types = try allocator.alloc(types.CompositeType, 4);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{}), .results = try allocator.dupe(ValType, &.{.i64}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.types[1] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{.i64}), .results = try allocator.dupe(ValType, &.{.i64}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.types[2] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{ .i64, .i32 }), .results = try allocator.dupe(ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.types[3] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{.i64}), .results = try allocator.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    mod.functions = try allocator.dupe(u32, &.{ 0, 1, 2, 3 });

    mod.codes = try allocator.alloc(zygos.module.FuncBody, 4);

    mod.codes[0] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x3F, 0x00, 0x0B }),
    };
    mod.codes[1] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x20, 0x00, 0x40, 0x00, 0x0B }),
    };
    mod.codes[2] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x20, 0x00, 0x20, 0x01, 0x36, 0x00, 0x00, 0x0B }),
    };
    mod.codes[3] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x20, 0x00, 0x28, 0x00, 0x00, 0x0B }),
    };

    var linker = vm.Linker.init(allocator);
    var inst = try vm.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    // 1. Check initial size
    {
        const results = try vm.invoke(allocator, &store, inst.func_addrs[0], &.{});
        defer allocator.free(results);
        try std.testing.expectEqual(@as(i64, 1), results[0].i64);
    }

    // 2. Grow by 2 pages
    {
        const results = try vm.invoke(allocator, &store, inst.func_addrs[1], &.{Value{ .i64 = 2 }});
        defer allocator.free(results);
        try std.testing.expectEqual(@as(i64, 1), results[0].i64);
    }

    // 3. Check new size (should be 3)
    {
        const results = try vm.invoke(allocator, &store, inst.func_addrs[0], &.{});
        defer allocator.free(results);
        try std.testing.expectEqual(@as(i64, 3), results[0].i64);
    }

    // 4. Store value 12345 at 64-bit address 70000
    {
        const results = try vm.invoke(allocator, &store, inst.func_addrs[2], &.{ Value{ .i64 = 70000 }, Value{ .i32 = 12345 } });
        defer allocator.free(results);
    }

    // 5. Load value from 64-bit address 70000
    {
        const results = try vm.invoke(allocator, &store, inst.func_addrs[3], &.{Value{ .i64 = 70000 }});
        defer allocator.free(results);
        try std.testing.expectEqual(@as(i32, 12345), results[0].i32);
    }
}

test "Memory64 - VM Instantiation with Data Segment Offset" {
    const allocator = std.testing.allocator;
    const vm = zygos.vm;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.memories = try allocator.alloc(zygos.module.MemoryType, 1);
    mod.memories[0] = .{ .limits = .{ .min = 1, .max = 10, .is_64 = true } };

    // active data segment: offset 10000 (i64), data: {1, 2, 3, 4}
    mod.datas = try allocator.alloc(zygos.module.Data, 1);
    mod.datas[0] = .{
        .memory_index = 0,
        .offset_expr = try allocator.dupe(u8, &.{ 0x42, 0x90, 0xCE, 0x00, 0x0B }), // i64.const 10000 (signed LEB128: 0x90, 0xCE, 0x00)
        .init_data = try allocator.dupe(u8, &.{ 1, 2, 3, 4 }),
        .passive = false,
    };

    // Func 0: [i64] -> [i32] (reads i32 from address)
    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{.i64}), .results = try allocator.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x20, 0x00, 0x28, 0x00, 0x00, 0x0B }),
    };

    var linker = vm.Linker.init(allocator);
    var inst = try vm.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    // Read i32 from 10000: should be 0x04030201 (67305985)
    const results = try vm.invoke(allocator, &store, inst.func_addrs[0], &.{Value{ .i64 = 10000 }});
    defer allocator.free(results);
    try std.testing.expectEqual(@as(i32, 67305985), results[0].i32);
}
