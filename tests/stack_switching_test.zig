const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const Value = types.Value;

test "Stack-Switching - Basic Suspend and Resume" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var tag_params = [_]types.ValType{};
    var tag_results = [_]types.ValType{};
    var fn_results = [_]types.ValType{.i32};
    var block_results = [_]types.ValType{.contref};

    var types_list = [_]types.CompositeType{
        .{ .def = .{ .func = .{ .params = &tag_params, .results = &tag_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 0
        .{ .def = .{ .func = .{ .params = &tag_params, .results = &fn_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 1
        .{ .def = .{ .func = .{ .params = &tag_params, .results = &fn_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 2
        .{ .def = .{ .func = .{ .params = &tag_params, .results = &fn_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 3
        .{ .def = .{ .func = .{ .params = &.{}, .results = &block_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 4
    };

    var target_code = [_]u8{
        0x41, 0x2A, // i32.const 42
        0xE2, 0x00, // suspend tag 0
        0x41, 0x0A, // i32.const 10
        0x6A, // i32.add
        0x0B, // end
    };

    var main_code = [_]u8{
        0x02, 0x04, // block type_idx 4
        0xD2, 0x00, // ref.func 0
        0xE0, 0x02, // cont.new 2
        0xE3, 0x02, 0x01, 0x00, 0x00, 0x00, // resume 2, handler count 1 (on tag 0 target label 0)
        0x00, // unreachable
        0x0B, // end of block
        0xE3, 0x02, 0x00, // resume 2, handler count 0
        0x0B, // end of function
    };

    var codes = [_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = &target_code },
        .{ .locals = &.{}, .code = &main_code },
    };

    var functions = [_]u32{ 1, 3 };

    var tags = [_]zygos.module.Tag{
        .{ .type = .{ .attribute = 0, .type_idx = 0 } },
    };

    var decl_funcs = [_]u32{0};
    var decl_elems = [_]zygos.module.Element{
        .{ .table_index = 0, .offset_expr = &.{}, .func_indices = &decl_funcs, .passive = true, .declarative = true },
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
        .elements = &decl_elems,
        .codes = &codes,
        .datas = &.{},
    };

    var val = zygos.Validator.init(allocator, &mod);
    try val.validate();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    const results = try vm.invoke(allocator, &store, 1, &.{});
    defer allocator.free(results);

    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(@as(i32, 52), results[0].i32);
}

test "Stack-Switching - cont.bind" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var arg_params = [_]types.ValType{.i32};
    var fn_results = [_]types.ValType{.i32};
    var bound_params = [_]types.ValType{};

    var types_list = [_]types.CompositeType{
        .{ .def = .{ .func = .{ .params = &arg_params, .results = &fn_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 0
        .{ .def = .{ .func = .{ .params = &arg_params, .results = &fn_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 1
        .{ .def = .{ .func = .{ .params = &bound_params, .results = &fn_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 2
        .{ .def = .{ .func = .{ .params = &bound_params, .results = &fn_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 3
    };

    var target_code = [_]u8{
        0x20, 0x00, // local.get 0
        0x41, 0xE4, 0x00, // i32.const 100 (sleb128)
        0x6A, // i32.add
        0x0B, // end
    };

    var main_code = [_]u8{
        0xD2, 0x00, // ref.func 0
        0xE0, 0x01, // cont.new 1
        0x41, 0x2A, // i32.const 42
        0xE1, 0x01, 0x02, // cont.bind 1 2
        0xE3, 0x02, 0x00, // resume 2, handler count 0
        0x0B, // end of function
    };

    var codes = [_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = &target_code },
        .{ .locals = &.{}, .code = &main_code },
    };

    var functions = [_]u32{ 0, 3 };
    var decl_funcs = [_]u32{0};
    var decl_elems = [_]zygos.module.Element{
        .{ .table_index = 0, .offset_expr = &.{}, .func_indices = &decl_funcs, .passive = true, .declarative = true },
    };

    const mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions,
        .tables = &.{},
        .memories = &.{},
        .globals = &.{},
        .tags = &.{},
        .exports = &.{},
        .start = null,
        .elements = &decl_elems,
        .codes = &codes,
        .datas = &.{},
    };

    var val = zygos.Validator.init(allocator, &mod);
    try val.validate();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    const results = try vm.invoke(allocator, &store, 1, &.{});
    defer allocator.free(results);

    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(@as(i32, 142), results[0].i32);
}

test "Stack-Switching - resume_throw" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var tag_params = [_]types.ValType{.i32};
    var tag_results = [_]types.ValType{};
    var fn_results = [_]types.ValType{.i32};
    var main_params = [_]types.ValType{};
    var block_results = [_]types.ValType{ .i32, .contref };

    var types_list = [_]types.CompositeType{
        .{ .def = .{ .func = .{ .params = &tag_params, .results = &tag_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 0
        .{ .def = .{ .func = .{ .params = &main_params, .results = &fn_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 1
        .{ .def = .{ .func = .{ .params = &main_params, .results = &fn_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 2
        .{ .def = .{ .func = .{ .params = &main_params, .results = &fn_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 3
        .{ .def = .{ .func = .{ .params = &.{}, .results = &block_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 4
    };

    var target_code = [_]u8{
        0x06, 0x7F, // try (result i32)
        0x41, 0x0A, // i32.const 10
        0xE2, 0x00, // suspend tag 0
        0x41, 0x02, // i32.const 2
        0x07, 0x00, // catch tag 0
        0x41, 0xE3, 0x00, // i32.const 99 (sleb128)
        0x6A, // i32.add
        0x0B, // end
        0x0B, // end
    };

    var main_code = [_]u8{
        0x02, 0x04, // block type_idx 4
        0xD2, 0x00, // ref.func 0
        0xE0, 0x02, // cont.new 2
        0xE3, 0x02, 0x01, 0x00, 0x00, 0x00, // resume 2, handler count 1 (on tag 0 target label 0)
        0x00, // unreachable (normal fallthrough is dead code since target suspends to label 0)
        0x0B, // end of block
        0x21, 0x00, // local.set 0
        0x21, 0x01, // local.set 1
        0x41, 0x2A, // i32.const 42
        0x20, 0x00, // local.get 0
        0xE4, 0x02, 0x00, 0x00, // resume_throw ct_idx=2, tag_idx=0, handler count=0
        0x0B, // end of function
    };

    var main_locals = [_]zygos.module.Locals{
        .{ .count = 1, .type = .contref },
        .{ .count = 1, .type = .i32 },
    };

    var codes = [_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = &target_code },
        .{ .locals = &main_locals, .code = &main_code },
    };

    var functions = [_]u32{ 1, 3 };

    var tags = [_]zygos.module.Tag{
        .{ .type = .{ .attribute = 0, .type_idx = 0 } },
    };

    var decl_funcs = [_]u32{0};
    var decl_elems = [_]zygos.module.Element{
        .{ .table_index = 0, .offset_expr = &.{}, .func_indices = &decl_funcs, .passive = true, .declarative = true },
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
        .elements = &decl_elems,
        .codes = &codes,
        .datas = &.{},
    };

    var val = zygos.Validator.init(allocator, &mod);
    try val.validate();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    const results = try vm.invoke(allocator, &store, 1, &.{});
    defer allocator.free(results);

    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(@as(i32, 141), results[0].i32);
}
