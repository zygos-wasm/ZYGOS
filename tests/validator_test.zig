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

fn appendUleb128(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u64) !void {
    var x = v;
    while (true) {
        var b: u8 = @intCast(x & 0x7F);
        x >>= 7;
        if (x != 0) b |= 0x80;
        try buf.append(allocator, b);
        if (x == 0) break;
    }
}

fn appendSleb128(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, v: i64) !void {
    var x = v;
    while (true) {
        const b: u8 = @intCast(@as(u64, @bitCast(x)) & 0x7F);
        x >>= 7;
        const sign = (b & 0x40) != 0;
        if ((x == 0 and !sign) or (x == -1 and sign)) {
            try buf.append(allocator, b);
            break;
        }
        try buf.append(allocator, b | 0x80);
    }
}

/// Builds a module with two chains of `n` structs each: S_0 holds an i32,
/// every later S_i holds one (ref null S_{i-1}) field, and the T chain
/// mirrors the S chain. A function of type (ref null S_{n-1}) ->
/// (ref null T_{n-1}) whose body is `local.get 0; end` forces a subtype
/// check between the two chain tips, which descends the whole chain.
fn buildRecursiveChainModule(allocator: std.mem.Allocator, n: u32) ![]u8 {
    var wasm = std.ArrayList(u8).empty;
    errdefer wasm.deinit(allocator);
    try wasm.appendSlice(allocator, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    var payload = std.ArrayList(u8).empty;
    defer payload.deinit(allocator);
    try appendUleb128(&payload, allocator, 2 * n + 1);
    try payload.appendSlice(allocator, &.{ 0x5F, 0x01, 0x7F, 0x00 }); // S_0
    var i: u32 = 1;
    while (i < n) : (i += 1) {
        try payload.appendSlice(allocator, &.{ 0x5F, 0x01, 0x63 });
        try appendSleb128(&payload, allocator, @intCast(i - 1));
        try payload.append(allocator, 0x00);
    }
    try payload.appendSlice(allocator, &.{ 0x5F, 0x01, 0x7F, 0x00 }); // T_0
    i = 1;
    while (i < n) : (i += 1) {
        try payload.appendSlice(allocator, &.{ 0x5F, 0x01, 0x63 });
        try appendSleb128(&payload, allocator, @intCast(n + i - 1));
        try payload.append(allocator, 0x00);
    }
    try payload.appendSlice(allocator, &.{ 0x60, 0x01, 0x63 }); // F: param (ref null S_{n-1})
    try appendSleb128(&payload, allocator, @intCast(n - 1));
    try payload.appendSlice(allocator, &.{ 0x01, 0x63 }); // result (ref null T_{n-1})
    try appendSleb128(&payload, allocator, @intCast(2 * n - 1));
    try wasm.append(allocator, 0x01);
    try appendUleb128(&wasm, allocator, payload.items.len);
    try wasm.appendSlice(allocator, payload.items);
    var fsec = std.ArrayList(u8).empty;
    defer fsec.deinit(allocator);
    try appendUleb128(&fsec, allocator, 1);
    try appendUleb128(&fsec, allocator, 2 * n);
    try wasm.append(allocator, 0x03);
    try appendUleb128(&wasm, allocator, fsec.items.len);
    try wasm.appendSlice(allocator, fsec.items);
    try wasm.appendSlice(allocator, &.{ 0x0A, 0x06, 0x01, 0x04, 0x00, 0x20, 0x00, 0x0B });
    return wasm.toOwnedSlice(allocator);
}

test "Validator - recursive type chain at the equivalence depth ceiling validates" {
    const allocator = std.testing.allocator;
    const wasm = try buildRecursiveChainModule(allocator, types.max_equivalence_depth);
    defer allocator.free(wasm);
    var mod = try zygos.parseAndValidate(allocator, wasm);
    defer mod.deinit();
}

test "Validator - recursive type chain past the equivalence depth ceiling is refused" {
    const allocator = std.testing.allocator;
    const wasm = try buildRecursiveChainModule(allocator, types.max_equivalence_depth + 1);
    defer allocator.free(wasm);
    try std.testing.expectError(error.TypeMismatch, zygos.parseAndValidate(allocator, wasm));
}

test "Validator - a single large recursive group validates" {
    const allocator = std.testing.allocator;
    const group_size: u32 = 20000;
    var wasm = std.ArrayList(u8).empty;
    defer wasm.deinit(allocator);
    try wasm.appendSlice(allocator, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    var payload = std.ArrayList(u8).empty;
    defer payload.deinit(allocator);
    try appendUleb128(&payload, allocator, 1); // one entry: a single rec group
    try payload.append(allocator, 0x4E);
    try appendUleb128(&payload, allocator, group_size);
    for (0..group_size) |_| try payload.appendSlice(allocator, &.{ 0x60, 0x00, 0x00 });
    try wasm.append(allocator, 0x01);
    try appendUleb128(&wasm, allocator, payload.items.len);
    try wasm.appendSlice(allocator, payload.items);
    var mod = try zygos.parseAndValidate(allocator, wasm.items);
    defer mod.deinit();
}

/// Runs validation of a recursive chain module on a thread with an
/// explicitly sized stack and reports the outcome, so the stack cost
/// of the equivalence depth budget is exercised directly instead of
/// being inferred from frame sizes. The bound this exercises is the
/// one measured on Linux, where the requested stack size is a hard
/// limit for the thread; stack-size semantics differ on Windows,
/// where a requested size can act as an initial commit rather than
/// a cap.
fn validateChainOnSizedThread(allocator: std.mem.Allocator, n: u32, stack_size: usize) !enum { ok, type_mismatch } {
    const wasm = try buildRecursiveChainModule(allocator, n);
    defer allocator.free(wasm);
    const Ctx = struct {
        wasm: []const u8,
        outcome: enum { pending, ok, type_mismatch, other_error } = .pending,
        fn run(ctx: *@This()) void {
            var gpa: std.heap.DebugAllocator(.{}) = .init;
            const alloc = gpa.allocator();
            var mod = zygos.parseAndValidate(alloc, ctx.wasm) catch |err| {
                ctx.outcome = if (err == error.TypeMismatch) .type_mismatch else .other_error;
                return;
            };
            mod.deinit();
            _ = gpa.deinit();
            ctx.outcome = .ok;
        }
    };
    var ctx: Ctx = .{ .wasm = wasm };
    const thread = try std.Thread.spawn(.{ .stack_size = stack_size, .allocator = allocator }, Ctx.run, .{&ctx});
    thread.join();
    return switch (ctx.outcome) {
        .ok => .ok,
        .type_mismatch => .type_mismatch,
        else => error.UnexpectedValidationOutcome,
    };
}

test "Validator - recursive type chain at the ceiling validates on a 1 MiB thread" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(.ok, try validateChainOnSizedThread(allocator, types.max_equivalence_depth, 1024 * 1024));
}

test "Validator - recursive type chain of 30000 is refused on a 1 MiB thread" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(.type_mismatch, try validateChainOnSizedThread(allocator, 30000, 1024 * 1024));
}
