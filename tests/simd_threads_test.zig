const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const Value = types.Value;

test "SIMD - Vector Load, Const, and Addition" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var params = [_]zygos.types.ValType{};
    var results_type = [_]zygos.types.ValType{.v128};
    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = &params, .results = &results_type } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };

    var memories = [_]zygos.module.MemoryType{.{ .limits = .{ .min = 1, .max = 2 } }};

    // Bytecode logic:
    // 1. Load v128 from address 0:
    //    0xFD 0x00 (v128.load) 0x00 (align) 0x00 (offset)
    // 2. Load v128 const:
    //    0xFD 0x0C (v128.const) followed by 16 bytes of 0x01
    // 3. Vector add (i8x16.add):
    //    0xFD 0x7E
    // 4. End: 0x0B
    var code_bytes = [_]u8{
        0x41, 0x00, // i32.const 0
        0xFD, 0x00, 0x00, 0x00, // v128.load, align=0, offset=0
        0xFD, 0x0C, // v128.const
        0x01, 0x01,
        0x01, 0x01,
        0x01, 0x01,
        0x01, 0x01,
        0x01, 0x01,
        0x01, 0x01,
        0x01, 0x01,
        0x01, 0x01,
        0xFD, 0x7E, // i8x16.add
        0x0B,
    };

    var codes = [_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = &code_bytes },
    };

    var functions = [_]u32{0};

    var mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions,
        .tables = &.{},
        .memories = &memories,
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .elements = &.{},
        .codes = &codes,
        .datas = &.{},
    };

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const instance = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    // Pre-populate memory with 16 bytes of value 10
    const mem_instance = store.mems.items[instance.mem_addrs[0]];
    @memset(mem_instance.data[0..16], 10);

    const results = try zygos.invoke(allocator, &store, instance.func_addrs[0], &.{});
    defer allocator.free(results);

    try std.testing.expectEqual(@as(usize, 1), results.len);

    // Value loaded (10 each lane) + const (1 each lane) = 11 each lane
    const expected_vec = @as(u128, @bitCast(@as(@Vector(16, u8), @splat(11))));
    try std.testing.expectEqual(expected_vec, results[0].v128);
}

test "SIMD - Vector Operations Bitwise" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var params = [_]zygos.types.ValType{};
    var results_type = [_]zygos.types.ValType{.v128};
    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = &params, .results = &results_type } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };

    var memories = [_]zygos.module.MemoryType{.{ .limits = .{ .min = 1, .max = 2 } }};

    // Bytecode: load from addr 0, load from addr 16, AND them, NOT the result.
    var code_bytes = [_]u8{
        0x41, 0x00, // i32.const 0
        0xFD, 0x00, 0x00, 0x00, // v128.load, align=0, offset=0
        0x41, 0x10, // i32.const 16
        0xFD, 0x00, 0x00, 0x00, // v128.load, align=0, offset=0
        0xFD, 0x4E, // v128.and
        0xFD, 0x4D, // v128.not
        0x0B,
    };

    var codes = [_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = &code_bytes },
    };

    var functions = [_]u32{0};

    var mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions,
        .tables = &.{},
        .memories = &memories,
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .elements = &.{},
        .codes = &codes,
        .datas = &.{},
    };

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const instance = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    const mem_instance = store.mems.items[instance.mem_addrs[0]];
    @memset(mem_instance.data[0..16], 0x0F);
    @memset(mem_instance.data[16..32], 0x33);

    const results = try zygos.invoke(allocator, &store, instance.func_addrs[0], &.{});
    defer allocator.free(results);

    try std.testing.expectEqual(@as(usize, 1), results.len);

    // 0x0F & 0x33 = 0x03
    // ~0x03 = 0xFC
    const expected_vec = @as(u128, @bitCast(@as(@Vector(16, u8), @splat(0xFC))));
    try std.testing.expectEqual(expected_vec, results[0].v128);
}

test "Threads - Atomics wait and notify" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var params = [_]zygos.types.ValType{};
    var results_type = [_]zygos.types.ValType{.i32};
    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = &params, .results = &results_type } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };

    var memories = [_]zygos.module.MemoryType{.{ .limits = .{ .min = 1, .max = 2, .shared = true } }};

    // Function that calls memory.atomic.wait32:
    // args:
    // addr: i32.const 0
    // expected: i32.const 10
    // timeout: i64.const 50000000 (50ms) -> LEB128: 0x80, 0xE1, 0xD7, 0x17
    // opcode: 0xFE 0x01 (wait32) 0x02 (align) 0x00 (offset)
    var code_bytes = [_]u8{
        0x41, 0x00, // i32.const 0
        0x41, 0x0A, // i32.const 10
        0x42, 0x80, 0xE1, 0xD7, 0x17, // i64.const 50000000 (50ms)
        0xFE, 0x01, 0x02, 0x00, // wait32
        0x0B,
    };

    var codes = [_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = &code_bytes },
    };

    var functions = [_]u32{0};

    var mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions,
        .tables = &.{},
        .memories = &memories,
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .elements = &.{},
        .codes = &codes,
        .datas = &.{},
    };

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const instance = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    // 1. Expected mismatch: memory is 0, expected is 10. Should return 1 immediately.
    {
        const results = try zygos.invoke(allocator, &store, instance.func_addrs[0], &.{});
        defer allocator.free(results);
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expectEqual(@as(i32, 1), results[0].i32);
    }

    // 2. Expected match, times out: memory is 10, expected is 10. Should timeout and return 2.
    {
        const mem_instance = store.mems.items[instance.mem_addrs[0]];
        std.mem.writeInt(i32, mem_instance.data[0..4], 10, .little);

        const results = try zygos.invoke(allocator, &store, instance.func_addrs[0], &.{});
        defer allocator.free(results);
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expectEqual(@as(i32, 2), results[0].i32);
    }
}

test "SIMD - i8x16.swizzle and load_splat" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var params = [_]zygos.types.ValType{};
    var results_type = [_]zygos.types.ValType{.v128};
    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = &params, .results = &results_type } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };

    var memories = [_]zygos.module.MemoryType{.{ .limits = .{ .min = 1, .max = 2 } }};

    // Bytecode:
    // 1. load32_splat from memory address 0 (align=2, offset=0)
    //    0x41 0x00 (i32.const 0)
    //    0xFD 0x09 (v128.load32_splat) 0x02 0x00
    // 2. load v128 const with index patterns:
    //    0xFD 0x0C (v128.const) followed by:
    //    0, 2, 0, 2, 0, 2, 0, 2, 16, 17, 18, 19, 20, 21, 22, 23 (indices for swizzle)
    // 3. swizzle (i8x16.swizzle):
    //    0xFD 0x0E
    // 4. end
    var code_bytes = [_]u8{
        0x41, 0x00, // i32.const 0
        0xFD, 0x09, 0x02, 0x00, // v128.load32_splat, align=2, offset=0
        0xFD, 0x0C, // v128.const
        0x00, 0x02,
        0x00, 0x02,
        0x00, 0x02,
        0x00, 0x02,
        0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, // out of range indices should map to 0
        0xFD, 0x0E, // i8x16.swizzle
        0x0B,
    };

    var codes = [_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = &code_bytes },
    };

    var functions = [_]u32{0};

    var mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions,
        .tables = &.{},
        .memories = &memories,
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .elements = &.{},
        .codes = &codes,
        .datas = &.{},
    };

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const instance = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    // Populate memory at address 0 with a 32-bit integer: 0x04030201
    const mem_instance = store.mems.items[instance.mem_addrs[0]];
    std.mem.writeInt(u32, mem_instance.data[0..4], 0x04030201, .little);

    const results = try zygos.invoke(allocator, &store, instance.func_addrs[0], &.{});
    defer allocator.free(results);

    try std.testing.expectEqual(@as(usize, 1), results.len);

    // load32_splat splats u32 0x04030201 to four 32-bit lanes, so it gives bytes:
    // [1, 2, 3, 4, 1, 2, 3, 4, 1, 2, 3, 4, 1, 2, 3, 4]
    // The swizzle indices are:
    // [0, 2, 0, 2, 0, 2, 0, 2, 16, 17, 18, 19, 20, 21, 22, 23]
    // Result elements:
    // res[0] = x[0] = 1
    // res[1] = x[2] = 3
    // res[2] = x[0] = 1
    // res[3] = x[2] = 3
    // res[4] = x[0] = 1
    // res[5] = x[2] = 3
    // res[6] = x[0] = 1
    // res[7] = x[2] = 3
    // res[8..15] = index >= 16 => 0
    // Expected bytes:
    // [1, 3, 1, 3, 1, 3, 1, 3, 0, 0, 0, 0, 0, 0, 0, 0]
    const expected_bytes = [_]u8{
        1, 3, 1, 3, 1, 3, 1, 3,
        0, 0, 0, 0, 0, 0, 0, 0,
    };
    const expected_vec = std.mem.readInt(u128, expected_bytes[0..16], .little);
    try std.testing.expectEqual(expected_vec, results[0].v128);
}
