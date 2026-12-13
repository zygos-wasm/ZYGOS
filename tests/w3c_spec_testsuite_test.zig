const std = @import("std");
// W3C Spec Testsuite Execution (Rebuild Tag 2026)
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;

test "W3C Spec: Integer Arithmetic Operations" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    // WASM binary module for add_i32
    const add_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // Magic + Version
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f, // Type section: (i32, i32) -> i32
        0x03, 0x02, 0x01, 0x00, // Function section: func 0 has type 0
        0x07, 0x0b, 0x01, 0x07, 0x61, 0x64, 0x64, 0x5f, 0x69, 0x33, 0x32, 0x00, 0x00, // Export section: "add_i32" -> func 0
        0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b, // Code section: local.get 0, local.get 1, i32.add, end
    };

    var parsed_module = try zygos.parseAndValidate(allocator, &add_wasm);
    defer parsed_module.deinit();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, &store, &parsed_module, &linker);
    defer instance.deinit();

    var results: [1]types.Value = undefined;
    try instance.invokeFunctionIdx(0, &[_]types.Value{ .{ .i32 = 15 }, .{ .i32 = 27 } }, &results);
    try std.testing.expectEqual(@as(i32, 42), results[0].i32);
}

test "W3C Spec: Multiplication & Expression Evaluation" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    // WASM binary module for mul_i32
    const mul_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01,
        0x7f, 0x03, 0x02, 0x01, 0x00, 0x07, 0x0b, 0x01,
        0x07, 0x6d, 0x75, 0x6c, 0x5f, 0x69, 0x33, 0x32,
        0x00, 0x00, 0x0a, 0x09, 0x01, 0x07, 0x00, 0x20,
        0x00, 0x20, 0x01, 0x6c, 0x0b,
    };

    var parsed_module = try zygos.parseAndValidate(allocator, &mul_wasm);
    defer parsed_module.deinit();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, &store, &parsed_module, &linker);
    defer instance.deinit();

    var results: [1]types.Value = undefined;
    try instance.invokeFunctionIdx(0, &[_]types.Value{ .{ .i32 = 6 }, .{ .i32 = 7 } }, &results);
    try std.testing.expectEqual(@as(i32, 42), results[0].i32);
}

test "W3C Spec: Control Flow Branch & Loop Execution" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    // WASM binary module for sum_loop(n) -> sum 0..n-1
    const loop_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f, // (i32) -> i32
        0x03, 0x02, 0x01, 0x00, 0x07, 0x0c, 0x01, 0x08,
        0x73, 0x75, 0x6d, 0x5f, 0x6c, 0x6f, 0x6f, 0x70,
        0x00, 0x00, 0x0a, 0x28, 0x01, 0x26, 0x01, 0x02,
        0x7f, 0x41, 0x00, 0x21, 0x01, 0x41, 0x00, 0x21,
        0x02, 0x03, 0x40, 0x20, 0x01, 0x20, 0x02, 0x6a,
        0x21, 0x01, 0x20, 0x02, 0x41, 0x01, 0x6a, 0x21,
        0x02, 0x20, 0x02, 0x20, 0x00, 0x48, 0x0d, 0x00,
        0x0b, 0x20, 0x01, 0x0b,
    };

    var parsed_module = try zygos.parseAndValidate(allocator, &loop_wasm);
    defer parsed_module.deinit();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, &store, &parsed_module, &linker);
    defer instance.deinit();

    var results: [1]types.Value = undefined;
    // sum_loop(5) -> 0 + 1 + 2 + 3 + 4 = 10
    try instance.invokeFunctionIdx(0, &[_]types.Value{.{ .i32 = 5 }}, &results);
    try std.testing.expectEqual(@as(i32, 10), results[0].i32);
}
