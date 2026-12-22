const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const Value = types.Value;
const ValType = types.ValType;

test "VM - Basic Arithmetic (i32.add)" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = vm.Module{ .allocator = allocator };
    defer mod.deinit();

    // Type 0: (i32, i32) -> i32
    mod.types = try allocator.alloc(types.CompositeType, 1);
    var params = try allocator.alloc(ValType, 2);
    params[0] = .i32;
    params[1] = .i32;
    var results = try allocator.alloc(ValType, 1);
    results[0] = .i32;
    mod.types[0] = .{ .def = .{ .func = .{ .params = params, .results = results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Function 0 uses Type 0
    mod.functions = try allocator.alloc(u32, 1);
    mod.functions[0] = 0;

    // Code for Function 0: local.get 0, local.get 1, i32.add, end
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    const code_bytes = try allocator.dupe(u8, &.{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B });
    const locals_slice = try allocator.dupe(zygos.module.Locals, &.{});
    mod.codes[0] = .{
        .locals = locals_slice,
        .code = code_bytes,
    };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    var args = [_]Value{ .{ .i32 = 10 }, .{ .i32 = 32 } };
    const res = try allocator.alloc(Value, 1);
    defer allocator.free(res);

    try instance.invokeFunctionIdx(0, &args, res);
    try std.testing.expectEqual(@as(i32, 42), res[0].i32);
}

test "VM - Memory Growth and Bounds" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = vm.Module{ .allocator = allocator };
    defer mod.deinit();

    // Type 0: () -> []
    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.alloc(ValType, 0), .results = try allocator.alloc(ValType, 0) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    mod.memories = try allocator.alloc(zygos.module.MemoryType, 1);
    mod.memories[0] = .{ .limits = .{ .min = 1, .max = 2 } };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const mem_addr = instance.mem_addrs[0];
    var mem = &store.mems.items[mem_addr];

    try std.testing.expectEqual(@as(usize, 65536), mem.data.len);

    const old_pages = try @constCast(mem).grow(allocator, 1);
    try std.testing.expectEqual(@as(i64, 1), old_pages);
    try std.testing.expectEqual(@as(usize, 131072), mem.data.len);

    const failed_grow = try @constCast(mem).grow(allocator, 1);
    try std.testing.expectEqual(@as(i64, -1), failed_grow);

    // Test write and read
    std.mem.writeInt(i32, mem.data[131072 - 4 ..][0..4], 12345, .little);
    try std.testing.expectEqual(@as(i32, 12345), std.mem.readInt(i32, mem.data[131072 - 4 ..][0..4], .little));
}

test "VM - Wasm GC Struct Support" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = vm.Module{ .allocator = allocator };
    defer mod.deinit();

    // Type 0: Struct { i32 }
    const fields = try allocator.alloc(types.FieldType, 1);
    fields[0] = .{ .storage = .{ .val = .i32 }, .mutable = true };
    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .struct_type = .{ .fields = fields } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const initial_fields = [_]Value{.{ .i32 = 100 }};
    const obj_id = try store.gc_heap.allocStruct(0, &initial_fields);
    try std.testing.expect(obj_id != 0);
}

test "VM - local.get and local.set" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = vm.Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{.i32}), .results = try allocator.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    // locals: 1 local of type i32
    var locals = try allocator.alloc(zygos.module.Locals, 1);
    locals[0] = .{ .count = 1, .type = .i32 };
    mod.codes[0] = .{
        .locals = locals,
        // local.get 0, local.set 1, local.get 1, end
        .code = try allocator.dupe(u8, &.{ 0x20, 0x00, 0x21, 0x01, 0x20, 0x01, 0x0B }),
    };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    var args = [_]Value{.{ .i32 = 99 }};
    const res = try allocator.alloc(Value, 1);
    defer allocator.free(res);

    try instance.invokeFunctionIdx(0, &args, res);
    try std.testing.expectEqual(@as(i32, 99), res[0].i32);
}

test "VM - block and br" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = vm.Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{}), .results = try allocator.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        // block [] -> [i32], i32.const 42, br 0, i32.const 99, end, end
        .code = try allocator.dupe(u8, &.{ 0x02, 0x7F, 0x41, 0x2A, 0x0C, 0x00, 0x41, 0x63, 0x0B, 0x0B }),
    };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const res = try allocator.alloc(Value, 1);
    defer allocator.free(res);

    try instance.invokeFunctionIdx(0, &.{}, res);
    try std.testing.expectEqual(@as(i32, 42), res[0].i32);
}

test "VM - block and br_if" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = vm.Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{}), .results = try allocator.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        // block [] -> [i32], i32.const 42, i32.const 1, br_if 0, drop, i32.const 99, end, end
        .code = try allocator.dupe(u8, &.{ 0x02, 0x7F, 0x41, 0x2A, 0x41, 0x01, 0x0D, 0x00, 0x1A, 0x41, 0x63, 0x0B, 0x0B }),
    };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const res = try allocator.alloc(Value, 1);
    defer allocator.free(res);

    try instance.invokeFunctionIdx(0, &.{}, res);
    try std.testing.expectEqual(@as(i32, 42), res[0].i32);
}

test "VM - select (true)" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = vm.Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{}), .results = try allocator.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        // i32.const 10, i32.const 20, i32.const 1, select, end
        .code = try allocator.dupe(u8, &.{ 0x41, 0x0A, 0x41, 0x14, 0x41, 0x01, 0x1B, 0x0B }),
    };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const res = try allocator.alloc(Value, 1);
    defer allocator.free(res);

    try instance.invokeFunctionIdx(0, &.{}, res);
    try std.testing.expectEqual(@as(i32, 10), res[0].i32);
}

test "VM - select (false)" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = vm.Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{}), .results = try allocator.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        // i32.const 10, i32.const 20, i32.const 0, select, end
        .code = try allocator.dupe(u8, &.{ 0x41, 0x0A, 0x41, 0x14, 0x41, 0x00, 0x1B, 0x0B }),
    };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const res = try allocator.alloc(Value, 1);
    defer allocator.free(res);

    try instance.invokeFunctionIdx(0, &.{}, res);
    try std.testing.expectEqual(@as(i32, 20), res[0].i32);
}

test "VM - Globals (mutable)" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = vm.Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{}), .results = try allocator.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    mod.globals = try allocator.alloc(zygos.module.Global, 1);
    mod.globals[0] = .{
        .type = .{ .val_type = .i32, .mutable = true },
        .init_expr = try allocator.dupe(u8, &.{ 0x41, 0x0A, 0x0B }),
    };

    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        // global.get 0, i32.const 5, i32.add, global.set 0, global.get 0, end
        .code = try allocator.dupe(u8, &.{ 0x23, 0x00, 0x41, 0x05, 0x6A, 0x24, 0x00, 0x23, 0x00, 0x0B }),
    };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const res = try allocator.alloc(Value, 1);
    defer allocator.free(res);

    try instance.invokeFunctionIdx(0, &.{}, res);
    try std.testing.expectEqual(@as(i32, 15), res[0].i32);
}

test "VM - nested call" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = vm.Module{ .allocator = allocator };
    defer mod.deinit();

    // Type 0: () -> i32
    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{}), .results = try allocator.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Func 0 and Func 1 both use Type 0
    mod.functions = try allocator.dupe(u32, &.{ 0, 0 });

    mod.codes = try allocator.alloc(zygos.module.FuncBody, 2);
    // Func 0: call 1, end
    mod.codes[0] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x10, 0x01, 0x0B }),
    };
    // Func 1: i32.const 42, end
    mod.codes[1] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x41, 0x2A, 0x0B }),
    };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const res = try allocator.alloc(Value, 1);
    defer allocator.free(res);

    try instance.invokeFunctionIdx(0, &.{}, res);
    try std.testing.expectEqual(@as(i32, 42), res[0].i32);
}

test "VM - Host Functions" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    const host_fn = struct {
        fn func(userdata: ?*anyopaque, alloc: std.mem.Allocator, s: *vm.Store, args: []const zygos.Value, results: []zygos.Value) zygos.errors.WasmError!void {
            _ = userdata;
            _ = alloc;
            _ = s;
            results[0] = .{ .i32 = args[0].i32 + 5 };
        }
    }.func;

    const func_type = try vm.cloneFuncType(allocator, .{
        .params = &.{.i32},
        .results = &.{.i32},
    });
    defer allocator.free(func_type.params);
    defer allocator.free(func_type.results);

    const host_func_addr = try vm.createHostFunction(allocator, store, func_type, host_fn, null);

    var mod = vm.Module{ .allocator = allocator };
    defer mod.deinit();

    // Type 0: (i32) -> i32
    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{.i32}), .results = try allocator.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Import host function
    mod.imports = try allocator.alloc(zygos.module.Import, 1);
    mod.imports[0] = .{
        .module = try allocator.dupe(u8, "env"),
        .name = try allocator.dupe(u8, "host_fn"),
        .desc = .{ .func = 0 },
    };

    // Func 1 (internal) uses Type 0
    mod.functions = try allocator.dupe(u32, &.{0});

    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    // local.get 0, call 0 (the imported func), end
    mod.codes[0] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x20, 0x00, 0x10, 0x00, 0x0B }),
    };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();
    try linker.define("env", "host_fn", .{ .func = host_func_addr });

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    var args = [_]Value{.{ .i32 = 10 }};
    const res = try allocator.alloc(Value, 1);
    defer allocator.free(res);

    try instance.invokeFunctionIdx(1, &args, res);
    try std.testing.expectEqual(@as(i32, 15), res[0].i32);
}

test "VM - division trap recovery" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = vm.Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 2);
    // Type 0: () -> i32 (for div)
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{}), .results = try allocator.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    // Type 1: () -> i32 (for normal add)
    mod.types[1] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{}), .results = try allocator.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    mod.functions = try allocator.dupe(u32, &.{ 0, 1 });

    mod.codes = try allocator.alloc(zygos.module.FuncBody, 2);
    // Func 0: div by zero
    mod.codes[0] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x41, 0x0A, 0x41, 0x00, 0x6D, 0x0B }),
    };
    // Func 1: normal returns 5
    mod.codes[1] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x41, 0x05, 0x0B }),
    };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const res = try allocator.alloc(Value, 1);
    defer allocator.free(res);

    // Call 0 triggers division by zero trap
    try std.testing.expectError(error.DivisionByZero, instance.invokeFunctionIdx(0, &.{}, res));

    // Call 1 executes correctly (state recovered)
    try instance.invokeFunctionIdx(1, &.{}, res);
    try std.testing.expectEqual(@as(i32, 5), res[0].i32);
}

test "VM - global immutable" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = vm.Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{}), .results = try allocator.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    mod.globals = try allocator.alloc(zygos.module.Global, 1);
    mod.globals[0] = .{
        .type = .{ .val_type = .i32, .mutable = false },
        .init_expr = try allocator.dupe(u8, &.{ 0x41, 0x2A, 0x0B }),
    };

    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x23, 0x00, 0x0B }),
    };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const res = try allocator.alloc(Value, 1);
    defer allocator.free(res);

    try instance.invokeFunctionIdx(0, &.{}, res);
    try std.testing.expectEqual(@as(i32, 42), res[0].i32);
}

test "VM - loop control flow" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = vm.Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(ValType, &.{.i32}), .results = try allocator.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        // loop (local 0 starts at 5), local.get 0, i32.const 1, i32.sub, local.tee 0, drop, local.get 0, br_if 0, end, local.get 0, end
        .code = try allocator.dupe(u8, &.{ 0x03, 0x40, 0x20, 0x00, 0x41, 0x01, 0x6B, 0x22, 0x00, 0x1A, 0x20, 0x00, 0x0D, 0x00, 0x0B, 0x20, 0x00, 0x0B }),
    };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    var args = [_]Value{.{ .i32 = 5 }};
    const res = try allocator.alloc(Value, 1);
    defer allocator.free(res);

    try instance.invokeFunctionIdx(0, &args, res);
    try std.testing.expectEqual(@as(i32, 0), res[0].i32);
}

test "VM - Table and Element dynamic initialization" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = vm.Module{ .allocator = allocator };
    defer mod.deinit();

    // Type 0: () -> i32
    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.alloc(ValType, 0), .results = try allocator.alloc(ValType, 0) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    mod.functions = try allocator.dupe(u32, &.{0});
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{0x0B}),
    };

    mod.tables = try allocator.alloc(zygos.module.TableType, 1);
    mod.tables[0] = .{ .ref_type = .funcref, .limits = .{ .min = 2, .max = 5 } };

    mod.elements = try allocator.alloc(zygos.module.Element, 1);
    mod.elements[0] = .{
        .table_index = 0,
        .offset_expr = try allocator.dupe(u8, &.{ 0x41, 0x01, 0x0B }), // i32.const 1, end
        .func_indices = try allocator.dupe(u32, &.{0}),
        .passive = false,
    };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const table_addr = instance.table_addrs[0];
    const table = store.tables.items[table_addr];
    // Index 0 should be null, index 1 should point to func 0
    try std.testing.expect(table.elements[0] == null);
    try std.testing.expect(table.elements[1] != null);
}
