const std = @import("std");
const zygos = @import("zygos");
const Validator = zygos.validator.Validator;
const types = zygos.types;
const Module = zygos.vm.Module;
const ValType = types.ValType;

test "Validator - Simple Function Validation" {
    const allocator = std.testing.allocator;
    var mod = Module{
        .allocator = allocator,
    };
    defer mod.deinit();

    // Define a function type: [] -> []
    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    // functions[0] = type index 0
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: [0x0B] (end)
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{0x0B}),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try validator.validateFunction(0, body);
}

test "Validator - Type Mismatch" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    // i32.add expects two i32, returns one i32
    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    // functions[0] = type index 0
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: i32.const 1, i32.add, end -> Error: stack underflow/mismatch
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x41, 0x01, 0x6A, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.TypeMismatch, validator.validateFunction(0, body));
}

test "Validator - Stack Polymorphism (Unreachable)" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    // functions[0] = type index 0
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: unreachable, i32.add, drop, end -> Valid because of stack polymorphism
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x00, 0x6A, 0x1A, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try validator.validateFunction(0, body);
}

test "Validator - Wasm GC Struct Validation" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    // Type 0: Struct with one i32 field
    const fields = try allocator.alloc(types.FieldType, 1);
    fields[0] = .{ .storage = .{ .val = .i32 }, .mutable = true };

    mod.types = try allocator.alloc(types.CompositeType, 2);
    mod.types[0] = .{ .def = .{ .struct_type = .{ .fields = fields } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };

    // Type 1: func [] -> [structref]
    mod.types[1] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.structref}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    // functions[0] = type index 1 (the func type)
    mod.functions = try allocator.dupe(u32, &.{1});

    var validator = Validator.init(allocator, &mod);

    // Code: i32.const 42, struct.new 0, end
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x41, 0x2A, 0xFB, 0x00, 0x00, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try validator.validateFunction(0, body);
}

test "Validator - Invalid local.get index" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: local.get 1 (OOB since no locals/params), end
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x20, 0x01, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.ValidationError, validator.validateFunction(0, body));
}

test "Validator - Invalid local.set index" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: i32.const 0, local.set 1 (OOB), end
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x41, 0x00, 0x21, 0x01, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.ValidationError, validator.validateFunction(0, body));
}

test "Validator - Invalid local.tee index" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: i32.const 0, local.tee 1 (OOB), end
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x41, 0x00, 0x22, 0x01, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.ValidationError, validator.validateFunction(0, body));
}

test "Validator - global.get index OOB" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: global.get 0 (OOB since no globals), end
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x23, 0x00, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.ValidationError, validator.validateFunction(0, body));
}

test "Validator - global.set index OOB" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: i32.const 0, global.set 0 (OOB), end
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x41, 0x00, 0x24, 0x00, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.ValidationError, validator.validateFunction(0, body));
}

test "Validator - global.set to immutable global" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    // Define 1 immutable global of type i32
    mod.globals = try allocator.alloc(zygos.module.Global, 1);
    mod.globals[0] = .{
        .type = .{ .val_type = .i32, .mutable = false },
        .init_expr = try allocator.dupe(u8, &.{ 0x41, 0x00, 0x0B }),
    };

    var validator = Validator.init(allocator, &mod);

    // Code: i32.const 0, global.set 0 (invalid since immutable), end
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x41, 0x00, 0x24, 0x00, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.InvalidGlobalAccess, validator.validateFunction(0, body));
}

test "Validator - call index OOB" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: call 99 (OOB), end
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x10, 0x63, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.ValidationError, validator.validateFunction(0, body));
}

test "Validator - call_indirect no tables" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: i32.const 0, call_indirect 0 0, end
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x41, 0x00, 0x11, 0x00, 0x00, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.InvalidTableAccess, validator.validateFunction(0, body));
}

test "Validator - load with no memory" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: i32.const 0, i32.load 0 0, end
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x41, 0x00, 0x28, 0x00, 0x00, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.InvalidMemoryAccess, validator.validateFunction(0, body));
}

test "Validator - store with no memory" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: i32.const 0, i32.const 42, i32.store 0 0, end
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x41, 0x00, 0x41, 0x2A, 0x36, 0x00, 0x00, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.InvalidMemoryAccess, validator.validateFunction(0, body));
}

test "Validator - br label depth OOB" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: br 1 (max allowed is 0), end
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x0C, 0x01, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.LabelDepthExceeded, validator.validateFunction(0, body));
}

test "Validator - br_if label depth OOB" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: i32.const 1, br_if 1 (OOB), end
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x41, 0x01, 0x0D, 0x01, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.LabelDepthExceeded, validator.validateFunction(0, body));
}

test "Validator - br_table label depth OOB" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: i32.const 0, br_table 0 (targets) 1 (default OOB), end
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x41, 0x00, 0x0E, 0x00, 0x01, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.LabelDepthExceeded, validator.validateFunction(0, body));
}

test "Validator - memory.grow no memory" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: i32.const 1, memory.grow 0, end
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x41, 0x01, 0x40, 0x00, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.InvalidMemoryAccess, validator.validateFunction(0, body));
}

test "Validator - memory.size no memory" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: memory.size 0, end
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0x3F, 0x00, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.InvalidMemoryAccess, validator.validateFunction(0, body));
}

test "Validator - select with non-numeric types" {
    const allocator = std.testing.allocator;
    var mod = Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try allocator.dupe(types.ValType, &.{}), .results = try allocator.dupe(types.ValType, &.{.funcref}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try allocator.dupe(u32, &.{0});

    var validator = Validator.init(allocator, &mod);

    // Code: ref.null funcref, ref.null funcref, i32.const 1, select, end
    // Opcode for ref.null: 0xD0 0x70. select: 0x1B.
    const body = zygos.module.FuncBody{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{ 0xD0, 0x70, 0xD0, 0x70, 0x41, 0x01, 0x1B, 0x0B }),
    };
    defer allocator.free(body.locals);
    defer allocator.free(body.code);

    try std.testing.expectError(error.TypeMismatch, validator.validateFunction(0, body));
}
