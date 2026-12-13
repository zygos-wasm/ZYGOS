const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const Value = types.Value;

test "Wasm EH - Throw and Catch with Tag" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    // Tag 0: (i32) -> ()
    var tag_params = [_]zygos.types.ValType{.i32};
    const tag_type = zygos.module.TagType{
        .attribute = 0,
        .type_idx = 0,
    };

    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = &tag_params, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // signature 0
        .{ .def = .{ .func = .{ .params = &.{}, .results = &tag_params } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // signature 1
    };

    // try (result type: i32)
    //   i32.const 42
    //   throw tag 0
    // catch tag 0
    //   (i32 value stays on stack)
    // end
    // end
    var code_bytes = [_]u8{
        0x06, 0x7F, // try (result type: i32)
        0x41, 0x2A, // i32.const 42
        0x08, 0x00, // throw tag_idx=0
        0x07, 0x00, // catch tag_idx=0
        0x0B, // end
        0x0B, // end
    };

    var codes = [_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = &code_bytes },
    };

    var functions = [_]u32{1};
    var tags = [_]zygos.module.Tag{
        .{ .type = tag_type },
    };

    const mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions,
        .tables = &.{},
        .memories = &.{},
        .globals = &.{},
        .tags = &tags,
        .exports = &.{},
        .start = null,
        .elements = &.{},
        .codes = &codes,
        .datas = &.{},
    };

    var val = zygos.Validator.init(allocator, &mod);
    try val.validate();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    const results = try vm.invoke(allocator, &store, 0, &.{});
    defer allocator.free(results);

    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(@as(i32, 42), results[0].i32);
}

test "Wasm EH - Catch All" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var tag_params = [_]zygos.types.ValType{.i32};
    const tag_type = zygos.module.TagType{
        .attribute = 0,
        .type_idx = 0,
    };

    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = &tag_params, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // signature 0
        .{ .def = .{ .func = .{ .params = &.{}, .results = &tag_params } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // signature 1
    };

    var code_bytes = [_]u8{
        0x06, 0x7F, // try (result type: i32)
        0x41, 0x63, // i32.const 99
        0x08, 0x00, // throw tag_idx=0
        0x19, // catch_all
        0x41, 0x2A, // i32.const 42
        0x0B, // end
        0x0B, // end
    };

    var codes = [_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = &code_bytes },
    };

    var functions = [_]u32{1};
    var tags = [_]zygos.module.Tag{
        .{ .type = tag_type },
    };

    const mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions,
        .tables = &.{},
        .memories = &.{},
        .globals = &.{},
        .tags = &tags,
        .exports = &.{},
        .start = null,
        .elements = &.{},
        .codes = &codes,
        .datas = &.{},
    };

    var val = zygos.Validator.init(allocator, &mod);
    try val.validate();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    const results = try vm.invoke(allocator, &store, 0, &.{});
    defer allocator.free(results);

    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(@as(i32, 42), results[0].i32);
}

test "Wasm EH - Catch tag mismatch" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    // Tag 0: (i32) -> ()
    var tag0_params = [_]zygos.types.ValType{.i32};
    const tag0_type = zygos.module.TagType{
        .attribute = 0,
        .type_idx = 0,
    };

    // Tag 1: (f32) -> ()
    var tag1_params = [_]zygos.types.ValType{.f32};
    const tag1_type = zygos.module.TagType{
        .attribute = 0,
        .type_idx = 1,
    };

    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = &tag0_params, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // signature 0
        .{ .def = .{ .func = .{ .params = &tag1_params, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // signature 1
        .{ .def = .{ .func = .{ .params = &.{}, .results = &tag0_params } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // signature 2: () -> (i32)
    };

    // Try block throws Tag 1. Catch 0 catches Tag 0 (mismatch). Catch 1 catches Tag 1 (match).
    var code_bytes = [_]u8{
        0x06, 0x7F, // try (result type: i32)
        0x43, 0x00, 0x00, 0x00, 0x00, // f32.const 0.0
        0x08, 0x01, // throw tag_idx=1
        0x07, 0x00, // catch tag_idx=0
        0x1A, // drop the caught i32
        0x41, 0x0B, // i32.const 11 (should not run)
        0x07, 0x01, // catch tag_idx=1
        0x1A, // drop the caught f32
        0x41, 0x2A, // i32.const 42
        0x0B, // end
        0x0B, // end
    };

    var codes = [_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = &code_bytes },
    };

    var functions = [_]u32{2}; // signature 2
    var tags = [_]zygos.module.Tag{
        .{ .type = tag0_type },
        .{ .type = tag1_type },
    };

    const mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions,
        .tables = &.{},
        .memories = &.{},
        .globals = &.{},
        .tags = &tags,
        .exports = &.{},
        .start = null,
        .elements = &.{},
        .codes = &codes,
        .datas = &.{},
    };

    var val = zygos.Validator.init(allocator, &mod);
    try val.validate();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    const results = try vm.invoke(allocator, &store, 0, &.{});
    defer allocator.free(results);

    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(@as(i32, 42), results[0].i32);
}
