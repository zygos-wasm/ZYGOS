const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const jit = zygos.jit.impl;

fn compileAndRun(
    allocator: std.mem.Allocator,
    wasm: []const u8,
    func_idx: u32,
    args: []const i64,
) !i64 {
    var module = try zygos.parseAndValidate(allocator, wasm);
    defer module.deinit();

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const instance = try zygos.instantiate(allocator, &store, &module, &linker);
    defer instance.deinit();
    store.active_instance = instance;

    const disp = try jit.compileModuleJit(allocator, &module, false);
    defer {
        disp.detachFromStore(&store);
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    disp.attachToStore(&store);

    if (comptime builtin.cpu.arch == .loongarch64) {
        try std.testing.expect(!disp.jit_mem.interpreter_fallback);
        try std.testing.expect(disp.compiled_funcs.items.len > 0);
    }

    return try disp.invoke(&store, func_idx, args);
}

test "LoongArch 64 Native JIT Execution: i32 Add" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    // (func (param i32 i32) (result i32) local.get 0 local.get 1 i32.add)
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x09, 0x01,
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B,
    };
    const res = try compileAndRun(std.testing.allocator, &wasm, 0, &.{ 19, 23 });
    try std.testing.expectEqual(@as(i64, 42), res);
    const res_neg = try compileAndRun(std.testing.allocator, &wasm, 0, &.{ -50, 8 });
    try std.testing.expectEqual(@as(i64, -42), res_neg);
}

test "LoongArch 64 Native JIT Execution: Locals, i32 Sub and Negative Constant" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    // (func (param i32) (result i32) (local i32)
    //   local.get 0 i32.const 100 i32.add local.set 1
    //   local.get 1 i32.const 58 i32.sub)
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x0A, 0x13, 0x01, 0x11,
        0x01, 0x01, 0x7F, 0x20, 0x00, 0x41, 0xE4, 0x00,
        0x6A, 0x21, 0x01, 0x20, 0x01, 0x41, 0x3A, 0x6B,
        0x0B,
    };
    const res = try compileAndRun(std.testing.allocator, &wasm, 0, &.{0});
    try std.testing.expectEqual(@as(i64, 42), res);
    const res2 = try compileAndRun(std.testing.allocator, &wasm, 0, &.{7});
    try std.testing.expectEqual(@as(i64, 49), res2);

    // (func (param i32) (result i32) local.get 0 i32.const -5 i32.add)
    const wasm_neg = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x0A, 0x09, 0x01, 0x07,
        0x00, 0x20, 0x00, 0x41, 0x7B, 0x6A, 0x0B,
    };
    const res3 = try compileAndRun(std.testing.allocator, &wasm_neg, 0, &.{47});
    try std.testing.expectEqual(@as(i64, 42), res3);
}

test "LoongArch 64 Native JIT Execution: i64 Add with Full-Width Constant" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    // (func (param i64) (result i64)
    //   local.get 0 i64.const 0x123456789ABCDEF0 i64.add)
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7E, 0x01, 0x7E,
        0x03, 0x02, 0x01, 0x00, 0x0A, 0x11, 0x01, 0x0F,
        0x00, 0x20, 0x00, 0x42, 0xF0, 0xBD, 0xF3, 0xD5,
        0x89, 0xCF, 0x95, 0x9A, 0x12, 0x7C, 0x0B,
    };
    const res = try compileAndRun(std.testing.allocator, &wasm, 0, &.{0});
    try std.testing.expectEqual(@as(i64, 0x123456789ABCDEF0), res);
    const res2 = try compileAndRun(std.testing.allocator, &wasm, 0, &.{7});
    try std.testing.expectEqual(@as(i64, 0x123456789ABCDEF7), res2);
}

test "LoongArch 64 Native JIT Execution: i64 Sub" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    // (func (param i64 i64) (result i64) local.get 0 local.get 1 i64.sub)
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7E, 0x7E, 0x01,
        0x7E, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x09, 0x01,
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x7D, 0x0B,
    };
    const res = try compileAndRun(std.testing.allocator, &wasm, 0, &.{ 50, 8 });
    try std.testing.expectEqual(@as(i64, 42), res);
}

test "LoongArch 64 Native JIT Execution: Outside the Founding Subset Falls Back" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    // i32.mul is outside the founding subset: selection refuses it by
    // name, the function stays uncompiled, and the interpreter still
    // produces the right result. Compiled presence must be zero.
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x09, 0x01,
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6C, 0x0B,
    };
    const allocator = std.testing.allocator;
    var module = try zygos.parseAndValidate(allocator, &wasm);
    defer module.deinit();

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const instance = try zygos.instantiate(allocator, &store, &module, &linker);
    defer instance.deinit();
    store.active_instance = instance;

    const disp = try jit.compileModuleJit(allocator, &module, false);
    defer {
        disp.detachFromStore(&store);
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    disp.attachToStore(&store);

    try std.testing.expectEqual(@as(usize, 0), disp.compiled_funcs.items.len);
    const res = try disp.invoke(&store, 0, &.{ 6, 7 });
    try std.testing.expectEqual(@as(i64, 42), res);
}
