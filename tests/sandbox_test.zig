const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const Module = zygos.module.Module;
const Value = types.Value;

test "Sandbox - Infinite Loop (Fuel Limit)" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Code: loop, br 0, end, end
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{ .locals = try allocator.dupe(zygos.module.Locals, &.{}), .code = try allocator.dupe(u8, &.{ 0x03, 0x40, 0x0C, 0x00, 0x0B, 0x0B }) };
    mod.functions = try allocator.dupe(u32, &.{0});

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    // Set a small fuel limit
    store.fuel = 100;

    try std.testing.expectError(error.OutOfFuel, instance.invoke(0, &.{}, &.{}));
}

test "Sandbox - Out of Bounds Load" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    // 1 page = 64KB
    mod.memories = try allocator.alloc(zygos.module.MemoryType, 1);
    mod.memories[0] = .{ .limits = .{ .min = 1, .max = 1 } };

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Code: i32.const 65536 (OOB), i32.load (0 0), end
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{ .locals = try allocator.dupe(zygos.module.Locals, &.{}), .code = try allocator.dupe(u8, &.{ 0x41, 0x80, 0x80, 0x04, 0x28, 0x00, 0x00, 0x0B }) };
    mod.functions = try allocator.dupe(u32, &.{0});

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const results = try allocator.alloc(Value, 1);
    defer allocator.free(results);

    try std.testing.expectError(error.MemoryOutOfBounds, instance.invoke(0, &.{}, results));
}

test "Sandbox - Stack Overflow" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Code: call 0, end
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{ .locals = try allocator.dupe(zygos.module.Locals, &.{}), .code = try allocator.dupe(u8, &.{ 0x10, 0x00, 0x0B }) };
    mod.functions = try allocator.dupe(u32, &.{0});

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    try std.testing.expectError(error.CallStackOverflow, instance.invoke(0, &.{}, &.{}));
}

test "Sandbox - Out of Bounds Store" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    // 1 page = 64KB
    mod.memories = try allocator.alloc(zygos.module.MemoryType, 1);
    mod.memories[0] = .{ .limits = .{ .min = 1, .max = 1 } };

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Code: i32.const 65536 (OOB), i32.const 42, i32.store (0 0), end
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{ .locals = try allocator.dupe(zygos.module.Locals, &.{}), .code = try allocator.dupe(u8, &.{ 0x41, 0x80, 0x80, 0x04, 0x41, 0x2A, 0x36, 0x00, 0x00, 0x0B }) };
    mod.functions = try allocator.dupe(u32, &.{0});

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    try std.testing.expectError(error.MemoryOutOfBounds, instance.invoke(0, &.{}, &.{}));
}

test "Sandbox - Integer Division By Zero (i32)" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Code: i32.const 42, i32.const 0, i32.div_s, end
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{ .locals = try allocator.dupe(zygos.module.Locals, &.{}), .code = try allocator.dupe(u8, &.{ 0x41, 0x2A, 0x41, 0x00, 0x6D, 0x0B }) };
    mod.functions = try allocator.dupe(u32, &.{0});

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const results = try allocator.alloc(Value, 1);
    defer allocator.free(results);

    try std.testing.expectError(error.DivisionByZero, instance.invoke(0, &.{}, results));
}

test "Sandbox - Integer Division By Zero (i64)" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.i64}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Code: i64.const 42, i64.const 0, i64.div_s, end
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{ .locals = try allocator.dupe(zygos.module.Locals, &.{}), .code = try allocator.dupe(u8, &.{ 0x42, 0x2A, 0x42, 0x00, 0x7F, 0x0B }) };
    mod.functions = try allocator.dupe(u32, &.{0});

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const results = try allocator.alloc(Value, 1);
    defer allocator.free(results);

    try std.testing.expectError(error.DivisionByZero, instance.invoke(0, &.{}, results));
}

test "Sandbox - Float to Int conversion trap" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Code: f32.const NaN (0x7FC00000), i32.trunc_f32_s, end
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{ .locals = try allocator.dupe(zygos.module.Locals, &.{}), .code = try allocator.dupe(u8, &.{ 0x43, 0x00, 0x00, 0xC0, 0x7F, 0xA8, 0x0B }) };
    mod.functions = try allocator.dupe(u32, &.{0});

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const results = try allocator.alloc(Value, 1);
    defer allocator.free(results);

    try std.testing.expectError(error.IntegerOverflow, instance.invoke(0, &.{}, results));
}

test "Sandbox - Unreachable opcode trap" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Code: unreachable, end
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{ .locals = try allocator.dupe(zygos.module.Locals, &.{}), .code = try allocator.dupe(u8, &.{ 0x00, 0x0B }) };
    mod.functions = try allocator.dupe(u32, &.{0});

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    try std.testing.expectError(error.UnreachableInstruction, instance.invoke(0, &.{}, &.{}));
}

test "Sandbox - Table Bounds check (call_indirect)" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.tables = try allocator.alloc(zygos.module.TableType, 1);
    mod.tables[0] = .{ .ref_type = .funcref, .limits = .{ .min = 1, .max = 2 } };

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Code: i32.const 99 (OOB table index), call_indirect type=0, table=0, end
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{ .locals = try allocator.dupe(zygos.module.Locals, &.{}), .code = try allocator.dupe(u8, &.{ 0x41, 0x63, 0x11, 0x00, 0x00, 0x0B }) };
    mod.functions = try allocator.dupe(u32, &.{0});

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    try std.testing.expectError(error.TableOutOfBounds, instance.invoke(0, &.{}, &.{}));
}

test "Sandbox - Table Null reference (call_indirect)" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.tables = try allocator.alloc(zygos.module.TableType, 1);
    mod.tables[0] = .{ .ref_type = .funcref, .limits = .{ .min = 1, .max = 2 } };

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Code: i32.const 0, call_indirect type=0, table=0, end
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{ .locals = try allocator.dupe(zygos.module.Locals, &.{}), .code = try allocator.dupe(u8, &.{ 0x41, 0x00, 0x11, 0x00, 0x00, 0x0B }) };
    mod.functions = try allocator.dupe(u32, &.{0});

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    try std.testing.expectError(error.UninitializedElement, instance.invoke(0, &.{}, &.{}));
}

test "Sandbox - Memory Grow OOB limit" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.memories = try allocator.alloc(zygos.module.MemoryType, 1);
    mod.memories[0] = .{ .limits = .{ .min = 1, .max = 2 } };

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Code: i32.const 2 (pages to grow), memory.grow 0, end
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{ .locals = try allocator.dupe(zygos.module.Locals, &.{}), .code = try allocator.dupe(u8, &.{ 0x41, 0x02, 0x40, 0x00, 0x0B }) };
    mod.functions = try allocator.dupe(u32, &.{0});

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const results = try allocator.alloc(Value, 1);
    defer allocator.free(results);

    try instance.invoke(0, &.{}, results);
    // Since limits max = 2, growing from 1 by 2 pages should fail and return -1 (0xFFFFFFFF)
    try std.testing.expectEqual(@as(i32, -1), results[0].i32);
}

test "Sandbox - Memory Size instruction" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.memories = try allocator.alloc(zygos.module.MemoryType, 1);
    mod.memories[0] = .{ .limits = .{ .min = 5, .max = 10 } };

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Code: memory.size 0, end
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{ .locals = try allocator.dupe(zygos.module.Locals, &.{}), .code = try allocator.dupe(u8, &.{ 0x3F, 0x00, 0x0B }) };
    mod.functions = try allocator.dupe(u32, &.{0});

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const results = try allocator.alloc(Value, 1);
    defer allocator.free(results);

    try instance.invoke(0, &.{}, results);
    try std.testing.expectEqual(@as(i32, 5), results[0].i32);
}

test "Sandbox - Load align and offset" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.memories = try allocator.alloc(zygos.module.MemoryType, 1);
    mod.memories[0] = .{ .limits = .{ .min = 1, .max = 1 } };

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Code: i32.const 10, i32.load align=2 offset=100, end
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{ .locals = try allocator.dupe(zygos.module.Locals, &.{}), .code = try allocator.dupe(u8, &.{ 0x41, 0x0A, 0x28, 0x02, 0x64, 0x0B }) };
    mod.functions = try allocator.dupe(u32, &.{0});

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    const results = try allocator.alloc(Value, 1);
    defer allocator.free(results);

    // Should read 0 from address 110 (which is inside bounds)
    try instance.invoke(0, &.{}, results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32);
}

test "Sandbox - Store align and offset OOB" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.memories = try allocator.alloc(zygos.module.MemoryType, 1);
    mod.memories[0] = .{ .limits = .{ .min = 1, .max = 1 } };

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Code: i32.const 65530 (near end), i32.const 42, i32.store align=2 offset=10 (becomes 65540, OOB!), end
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{ .locals = try allocator.dupe(zygos.module.Locals, &.{}), .code = try allocator.dupe(u8, &.{ 0x41, 0xFA, 0xFF, 0x03, 0x41, 0x2A, 0x36, 0x02, 0x0A, 0x0B }) };
    mod.functions = try allocator.dupe(u32, &.{0});

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, store, &mod, &linker);
    defer instance.deinit();

    try std.testing.expectError(error.MemoryOutOfBounds, instance.invoke(0, &.{}, &.{}));
}

test "Sandbox - Multiple Memory check (unused memory indices reject or default)" {
    const allocator = std.testing.allocator;
    var store_val = vm.Store.init(allocator);
    const store = &store_val;
    defer store.deinit();

    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Code: i32.const 0, i32.load from memory 1 (OOB since memory 1 doesn't exist)
    // Wait, standard WASM 1.0/2.0 requires memory index to be 0 for standard load/store.
    // If we use memory index 1, getMemAccess will look for memory at index 1 and fail.
    // Code: i32.const 0, 0x28 (i32_load), 0x00 (align), 0x00 (offset), end
    // Note: ZYGOS's decoder might check memory index 0, or getMemAccess will throw InvalidMemoryAccess.
    // Let's verify.
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{ .locals = try allocator.dupe(zygos.module.Locals, &.{}), .code = try allocator.dupe(u8, &.{ 0x41, 0x00, 0x28, 0x00, 0x00, 0x0B }) };
    mod.functions = try allocator.dupe(u32, &.{0});

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    // The module is not valid (a load with no memory declared), so
    // instantiation takes the internal route; the runtime guard on
    // invoke is the subject of this test.
    var instance = try vm.instantiateUnchecked(allocator, store, &mod, &linker);
    defer instance.deinit();

    try std.testing.expectError(error.InvalidMemoryAccess, instance.invoke(0, &.{}, &.{}));
}
