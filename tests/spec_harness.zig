const std = @import("std");
const zygos = @import("zygos");

/// Generic test case for WASM specification compliance.
/// Executes raw bytecode in an inline module and verifies expected result or trap.
const TestCase = struct {
    name: []const u8,
    params: []const zygos.ValType,
    results: []const zygos.ValType,
    code: []const u8,
    args: []const zygos.Value,
    /// null = expects a trap (error)
    expected: ?[]const zygos.Value,
    expected_error: ?anyerror = null,
};

fn runSpecTestCase(allocator: std.mem.Allocator, tc: TestCase) !void {
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    // 1. Configure function types
    const params_copy = try allocator.dupe(zygos.ValType, tc.params);
    defer allocator.free(params_copy);
    const results_copy = try allocator.dupe(zygos.ValType, tc.results);
    defer allocator.free(results_copy);

    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = params_copy, .results = results_copy } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };

    const code_copy = try allocator.dupe(u8, tc.code);
    defer allocator.free(code_copy);

    var codes = [_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = code_copy },
    };

    var functions = [_]u32{0};

    var memories_limits = [_]zygos.module.MemoryType{
        .{ .limits = .{ .min = 1, .max = 1 } },
    };

    var mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions,
        .tables = &.{},
        .memories = &memories_limits,
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .elements = &.{},
        .codes = &codes,
        .datas = &.{},
    };

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    // 2. Instantiate and invoke
    const instance = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    const func_addr = instance.func_addrs[0];
    const res_or_err = zygos.invoke(allocator, &store, func_addr, tc.args);

    if (tc.expected) |expected| {
        // Expect success and specific values
        const res = try res_or_err;
        defer allocator.free(res);

        try std.testing.expectEqual(expected.len, res.len);
        for (expected, 0..) |ev, idx| {
            switch (ev) {
                .i32 => |v| try std.testing.expectEqual(v, res[idx].i32),
                .i64 => |v| {
                    try std.testing.expectEqual(v, res[idx].i64);
                },
                .f32 => |v| {
                    if (std.math.isNan(v)) {
                        try std.testing.expect(std.math.isNan(res[idx].f32));
                    } else {
                        try std.testing.expectEqual(v, res[idx].f32);
                    }
                },
                .f64 => |v| {
                    if (std.math.isNan(v)) {
                        try std.testing.expect(std.math.isNan(res[idx].f64));
                    } else {
                        try std.testing.expectEqual(v, res[idx].f64);
                    }
                },
                else => unreachable,
            }
        }
    } else {
        // Expects a trap
        if (res_or_err) |res| {
            allocator.free(res);
            return error.ExpectedTrapButSucceeded;
        } else |err| {
            if (tc.expected_error) |exp_err| {
                try std.testing.expectEqual(exp_err, err);
            }
            // If expected_error == null, any trap is accepted
        }
    }
}

// ----------------------------------------------------------------------
// W3C WASM Spec Conformance Test Cases
// Each test function covers a category of the specification.
// ----------------------------------------------------------------------

test "Spec Conformance - i32 arithmetic" {
    const allocator = std.testing.allocator;

    // i32.add: 10 + 20 = 30
    try runSpecTestCase(allocator, .{
        .name = "i32.add",
        .params = &.{},
        .results = &.{.i32},
        .code = &[_]u8{ 0x41, 0x0A, 0x41, 0x14, 0x6A, 0x0B },
        .args = &.{},
        .expected = &[_]zygos.Value{.{ .i32 = 30 }},
    });

    // i32.sub: 10 - 20 = -10
    try runSpecTestCase(allocator, .{
        .name = "i32.sub",
        .params = &.{},
        .results = &.{.i32},
        .code = &[_]u8{ 0x41, 0x0A, 0x41, 0x14, 0x6B, 0x0B },
        .args = &.{},
        .expected = &[_]zygos.Value{.{ .i32 = -10 }},
    });

    // i32.mul: 6 * 7 = 42
    try runSpecTestCase(allocator, .{
        .name = "i32.mul",
        .params = &.{},
        .results = &.{.i32},
        .code = &[_]u8{ 0x41, 0x06, 0x41, 0x07, 0x6C, 0x0B },
        .args = &.{},
        .expected = &[_]zygos.Value{.{ .i32 = 42 }},
    });
}

test "Spec Conformance - division by zero traps" {
    const allocator = std.testing.allocator;

    // i32.div_s 1/0 → trap
    try runSpecTestCase(allocator, .{
        .name = "i32.div_s by zero",
        .params = &.{},
        .results = &.{.i32},
        .code = &[_]u8{ 0x41, 0x01, 0x41, 0x00, 0x6D, 0x0B },
        .args = &.{},
        .expected = null,
        .expected_error = error.DivisionByZero,
    });

    // i32.div_u 1/0 → trap
    try runSpecTestCase(allocator, .{
        .name = "i32.div_u by zero",
        .params = &.{},
        .results = &.{.i32},
        .code = &[_]u8{ 0x41, 0x01, 0x41, 0x00, 0x6E, 0x0B },
        .args = &.{},
        .expected = null,
        .expected_error = error.DivisionByZero,
    });

    // i32.rem_s 1/0 → trap
    try runSpecTestCase(allocator, .{
        .name = "i32.rem_s by zero",
        .params = &.{},
        .results = &.{.i32},
        .code = &[_]u8{ 0x41, 0x01, 0x41, 0x00, 0x6F, 0x0B },
        .args = &.{},
        .expected = null,
        .expected_error = error.DivisionByZero,
    });

    // i32.div_s INT_MIN/-1 → integer overflow trap
    try runSpecTestCase(allocator, .{
        .name = "i32.div_s INT_MIN / -1 overflow",
        .params = &.{},
        .results = &.{.i32},
        .code = &[_]u8{ 0x41, 0x80, 0x80, 0x80, 0x80, 0x78, 0x41, 0x7F, 0x6D, 0x0B },
        .args = &.{},
        .expected = null,
        .expected_error = error.IntegerOverflow,
    });
}

test "Spec Conformance - float arithmetic and NaN" {
    const allocator = std.testing.allocator;

    // f32.sqrt(-1.0) → NaN
    try runSpecTestCase(allocator, .{
        .name = "f32.sqrt negative",
        .params = &.{},
        .results = &.{.f32},
        .code = &[_]u8{ 0x43, 0x00, 0x00, 0x80, 0xBF, 0x91, 0x0B },
        .args = &.{},
        .expected = &[_]zygos.Value{.{ .f32 = std.math.nan(f32) }},
    });

    // f32.eq(NaN, NaN) → 0 (false) — NaN ≠ NaN per IEEE 754
    try runSpecTestCase(allocator, .{
        .name = "f32.eq NaN != NaN",
        .params = &.{},
        .results = &.{.i32},
        .code = &[_]u8{ 0x43, 0x00, 0x00, 0xC0, 0x7F, 0x43, 0x00, 0x00, 0xC0, 0x7F, 0x5B, 0x0B },
        .args = &.{},
        .expected = &[_]zygos.Value{.{ .i32 = 0 }},
    });

    // f64.add: 1.5 + 2.5 = 4.0
    // f64.const 1.5 = 0x3FF8000000000000, f64.const 2.5 = 0x4004000000000000
    try runSpecTestCase(allocator, .{
        .name = "f64.add",
        .params = &.{},
        .results = &.{.f64},
        .code = &[_]u8{
            0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF8, 0x3F, // f64.const 1.5
            0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x40, // f64.const 2.5
            0xA0, // f64.add
            0x0B,
        },
        .args = &.{},
        .expected = &[_]zygos.Value{.{ .f64 = 4.0 }},
    });
}

test "Spec Conformance - Memory load/store out-of-bounds" {
    const allocator = std.testing.allocator;

    // i32.load at address 65536 (= 1 full page) -> OOB
    try runSpecTestCase(allocator, .{
        .name = "i32.load OOB at page boundary",
        .params = &.{},
        .results = &.{.i32},
        .code = &[_]u8{ 0x41, 0x80, 0x80, 0x04, 0x28, 0x02, 0x00, 0x0B },
        .args = &.{},
        .expected = null,
        .expected_error = error.MemoryOutOfBounds,
    });

    // i32.store: addr=65536 (OOB), value=1
    // WASM stack order for i32.store: push addr, push value, store
    // 0x41 0x80 0x80 0x04 = i32.const 65536 (LEB128: 0x80, 0x80, 0x04)
    // 0x41 0x01           = i32.const 1
    // 0x36 0x02 0x00      = i32.store align=2 offset=0
    try runSpecTestCase(allocator, .{
        .name = "i32.store OOB at page boundary",
        .params = &.{},
        .results = &.{},
        .code = &[_]u8{ 0x41, 0x80, 0x80, 0x04, 0x41, 0x01, 0x36, 0x02, 0x00, 0x0B },
        .args = &.{},
        .expected = null,
        .expected_error = error.MemoryOutOfBounds,
    });
}

test "Spec Conformance - control flow" {
    const allocator = std.testing.allocator;

    // block + br + end: returns 42
    try runSpecTestCase(allocator, .{
        .name = "block br",
        .params = &.{},
        .results = &.{.i32},
        .code = &[_]u8{
            0x02, 0x7F, // block i32
            0x41, 0x2A, // i32.const 42
            0x0C, 0x00, // br 0
            0x0B, // end
            0x0B, // end
        },
        .args = &.{},
        .expected = &[_]zygos.Value{.{ .i32 = 42 }},
    });

    // if-then-else: (1 == 1) ? 10 : 20 = 10
    try runSpecTestCase(allocator, .{
        .name = "if-then-else true",
        .params = &.{},
        .results = &.{.i32},
        .code = &[_]u8{
            0x41, 0x01, // i32.const 1  (condition = true)
            0x04, 0x7F, // if i32
            0x41, 0x0A, //   i32.const 10
            0x05, // else
            0x41, 0x14, //   i32.const 20
            0x0B, // end
            0x0B, // end
        },
        .args = &.{},
        .expected = &[_]zygos.Value{.{ .i32 = 10 }},
    });

    // if-then-else: (0 == 1) ? 10 : 20 = 20
    try runSpecTestCase(allocator, .{
        .name = "if-then-else false",
        .params = &.{},
        .results = &.{.i32},
        .code = &[_]u8{
            0x41, 0x00, // i32.const 0  (condition = false)
            0x04, 0x7F, // if i32
            0x41, 0x0A, //   i32.const 10
            0x05, // else
            0x41, 0x14, //   i32.const 20
            0x0B, // end
            0x0B, // end
        },
        .args = &.{},
        .expected = &[_]zygos.Value{.{ .i32 = 20 }},
    });
}

test "Spec Conformance - i64 arithmetic and boundaries" {
    const allocator = std.testing.allocator;

    // i64.add: 100 + 200 = 300
    try runSpecTestCase(allocator, .{
        .name = "i64.add",
        .params = &.{},
        .results = &.{.i64},
        .code = &[_]u8{ 0x42, 0xE4, 0x00, 0x42, 0xC8, 0x01, 0x7C, 0x0B },
        .args = &.{},
        .expected = &[_]zygos.Value{.{ .i64 = 300 }},
    });

    // i64.rem_s(7, 3) = 1
    // i64.const 7 = 0x42 0x07
    // i64.const 3 = 0x42 0x03
    // i64.rem_s = 0x81
    try runSpecTestCase(allocator, .{
        .name = "i64.rem_s 7 % 3 = 1",
        .params = &.{},
        .results = &.{.i64},
        .code = &[_]u8{ 0x42, 0x07, 0x42, 0x03, 0x81, 0x0B },
        .args = &.{},
        .expected = &[_]zygos.Value{.{ .i64 = 1 }},
    });

    // i64.div_s(INT64_MIN, -1) → overflow trap
    // INT64_MIN LEB128 signed = 0x80 0x80 0x80 0x80 0x80 0x80 0x80 0x80 0x80 0x7F (10 bytes)
    // i64.const -1 = 0x42 0x7F
    // i64.div_s = 0x7F
    try runSpecTestCase(allocator, .{
        .name = "i64.div_s INT64_MIN / -1 overflow",
        .params = &.{},
        .results = &.{.i64},
        .code = &[_]u8{
            0x42, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7F, // i64.const INT64_MIN
            0x42, 0x7F, // i64.const -1
            0x7F, // i64.div_s
            0x0B,
        },
        .args = &.{},
        .expected = null,
        .expected_error = error.IntegerOverflow,
    });
}

test "Spec Conformance - local variables" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    // Function: (param i32) (result i32) -> returns doubled parameter
    // local.get 0, local.get 0, i32.add
    const params_copy = try allocator.dupe(zygos.ValType, &[_]zygos.ValType{.i32});
    defer allocator.free(params_copy);
    const results_copy = try allocator.dupe(zygos.ValType, &[_]zygos.ValType{.i32});
    defer allocator.free(results_copy);

    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = params_copy, .results = results_copy } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    const code_copy = try allocator.dupe(u8, &[_]u8{ 0x20, 0x00, 0x20, 0x00, 0x6A, 0x0B });
    defer allocator.free(code_copy);
    var codes = [_]zygos.module.FuncBody{
        .{ .locals = &.{}, .code = code_copy },
    };
    var functions = [_]u32{0};
    var mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions,
        .tables = &.{},
        .memories = &.{},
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

    const results = try zygos.invoke(allocator, &store, instance.func_addrs[0], &[_]zygos.Value{.{ .i32 = 21 }});
    defer allocator.free(results);

    try std.testing.expectEqual(@as(i32, 42), results[0].i32);
}

test "Spec Conformance - unreachable trap" {
    const allocator = std.testing.allocator;

    // unreachable opcode -> always trap
    try runSpecTestCase(allocator, .{
        .name = "unreachable",
        .params = &.{},
        .results = &.{},
        .code = &[_]u8{ 0x00, 0x0B }, // unreachable, end
        .args = &.{},
        .expected = null,
        .expected_error = error.UnreachableInstruction,
    });
}
