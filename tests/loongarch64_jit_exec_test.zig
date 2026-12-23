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

const scalar_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x53, 0x0F, 0x60, 0x02, 0x7F, 0x7F, 0x01,
    0x7F, 0x60, 0x02, 0x7E, 0x7E, 0x01, 0x7E, 0x60,
    0x01, 0x7F, 0x01, 0x7F, 0x60, 0x01, 0x7E, 0x01,
    0x7E, 0x60, 0x02, 0x7C, 0x7C, 0x01, 0x7C, 0x60,
    0x01, 0x7C, 0x01, 0x7F, 0x60, 0x01, 0x7F, 0x01,
    0x7C, 0x60, 0x01, 0x7E, 0x01, 0x7F, 0x60, 0x01,
    0x7C, 0x01, 0x7C, 0x60, 0x01, 0x7F, 0x01, 0x7E,
    0x60, 0x03, 0x7F, 0x7F, 0x7F, 0x01, 0x7F, 0x60,
    0x01, 0x7C, 0x01, 0x7E, 0x60, 0x02, 0x7D, 0x7D,
    0x01, 0x7F, 0x60, 0x01, 0x7D, 0x01, 0x7F, 0x60,
    0x02, 0x7C, 0x7C, 0x01, 0x7F, 0x03, 0x42, 0x41,
    0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01,
    0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x02,
    0x02, 0x02, 0x03, 0x03, 0x03, 0x00, 0x00, 0x00,
    0x04, 0x04, 0x04, 0x04, 0x08, 0x08, 0x08, 0x08,
    0x05, 0x06, 0x07, 0x09, 0x02, 0x0A, 0x08, 0x0E,
    0x0E, 0x0E, 0x0E, 0x0E, 0x0E, 0x0C, 0x04, 0x08,
    0x08, 0x08, 0x04, 0x0C, 0x0C, 0x0C, 0x0C, 0x0C,
    0x0C, 0x0C, 0x0D, 0x0D, 0x0D, 0x0D, 0x0D, 0x0D,
    0x0D, 0x0A, 0x84, 0x04, 0x41, 0x07, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x6C, 0x0B, 0x07, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x7E, 0x0B, 0x07, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x6D, 0x0B, 0x07, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x6F, 0x0B, 0x07, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x6E, 0x0B, 0x07, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x70, 0x0B, 0x07, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x7F, 0x0B, 0x07, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x81, 0x0B, 0x07, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x80, 0x0B, 0x07, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x74, 0x0B, 0x07, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x75, 0x0B, 0x07, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x76, 0x0B, 0x07, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x77, 0x0B, 0x07, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x78, 0x0B, 0x05, 0x00, 0x20,
    0x00, 0x67, 0x0B, 0x05, 0x00, 0x20, 0x00, 0x68,
    0x0B, 0x05, 0x00, 0x20, 0x00, 0x69, 0x0B, 0x05,
    0x00, 0x20, 0x00, 0x45, 0x0B, 0x05, 0x00, 0x20,
    0x00, 0x79, 0x0B, 0x05, 0x00, 0x20, 0x00, 0x7A,
    0x0B, 0x05, 0x00, 0x20, 0x00, 0x7B, 0x0B, 0x07,
    0x00, 0x20, 0x00, 0x20, 0x01, 0x48, 0x0B, 0x07,
    0x00, 0x20, 0x00, 0x20, 0x01, 0x4F, 0x0B, 0x07,
    0x00, 0x20, 0x00, 0x20, 0x01, 0x46, 0x0B, 0x07,
    0x00, 0x20, 0x00, 0x20, 0x01, 0xA0, 0x0B, 0x07,
    0x00, 0x20, 0x00, 0x20, 0x01, 0xA2, 0x0B, 0x07,
    0x00, 0x20, 0x00, 0x20, 0x01, 0xA3, 0x0B, 0x07,
    0x00, 0x20, 0x00, 0x20, 0x01, 0xA4, 0x0B, 0x05,
    0x00, 0x20, 0x00, 0x9F, 0x0B, 0x05, 0x00, 0x20,
    0x00, 0x99, 0x0B, 0x05, 0x00, 0x20, 0x00, 0x9A,
    0x0B, 0x05, 0x00, 0x20, 0x00, 0x9B, 0x0B, 0x05,
    0x00, 0x20, 0x00, 0xAA, 0x0B, 0x05, 0x00, 0x20,
    0x00, 0xB7, 0x0B, 0x05, 0x00, 0x20, 0x00, 0xA7,
    0x0B, 0x05, 0x00, 0x20, 0x00, 0xAD, 0x0B, 0x27,
    0x01, 0x02, 0x7F, 0x41, 0x01, 0x21, 0x02, 0x02,
    0x40, 0x03, 0x40, 0x20, 0x02, 0x20, 0x00, 0x4A,
    0x0D, 0x01, 0x20, 0x01, 0x20, 0x02, 0x6A, 0x21,
    0x01, 0x20, 0x02, 0x41, 0x01, 0x6A, 0x21, 0x02,
    0x0C, 0x00, 0x0B, 0x0B, 0x20, 0x01, 0x0B, 0x09,
    0x00, 0x20, 0x00, 0x20, 0x01, 0x20, 0x02, 0x1B,
    0x0B, 0x04, 0x00, 0x20, 0x00, 0x0B, 0x07, 0x00,
    0x20, 0x00, 0x20, 0x01, 0x61, 0x0B, 0x07, 0x00,
    0x20, 0x00, 0x20, 0x01, 0x62, 0x0B, 0x07, 0x00,
    0x20, 0x00, 0x20, 0x01, 0x63, 0x0B, 0x07, 0x00,
    0x20, 0x00, 0x20, 0x01, 0x64, 0x0B, 0x07, 0x00,
    0x20, 0x00, 0x20, 0x01, 0x65, 0x0B, 0x07, 0x00,
    0x20, 0x00, 0x20, 0x01, 0x66, 0x0B, 0x07, 0x00,
    0x20, 0x00, 0x20, 0x01, 0x5D, 0x0B, 0x07, 0x00,
    0x20, 0x00, 0x20, 0x01, 0xA5, 0x0B, 0x05, 0x00,
    0x20, 0x00, 0x9C, 0x0B, 0x05, 0x00, 0x20, 0x00,
    0x9D, 0x0B, 0x05, 0x00, 0x20, 0x00, 0x9E, 0x0B,
    0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0xA6, 0x0B,
    0x08, 0x00, 0x20, 0x00, 0x20, 0x01, 0x92, 0xBC,
    0x0B, 0x08, 0x00, 0x20, 0x00, 0x20, 0x01, 0x93,
    0xBC, 0x0B, 0x08, 0x00, 0x20, 0x00, 0x20, 0x01,
    0x94, 0xBC, 0x0B, 0x08, 0x00, 0x20, 0x00, 0x20,
    0x01, 0x95, 0xBC, 0x0B, 0x08, 0x00, 0x20, 0x00,
    0x20, 0x01, 0x96, 0xBC, 0x0B, 0x08, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x97, 0xBC, 0x0B, 0x08, 0x00,
    0x20, 0x00, 0x20, 0x01, 0x98, 0xBC, 0x0B, 0x06,
    0x00, 0x20, 0x00, 0x91, 0xBC, 0x0B, 0x06, 0x00,
    0x20, 0x00, 0x8D, 0xBC, 0x0B, 0x06, 0x00, 0x20,
    0x00, 0x8E, 0xBC, 0x0B, 0x06, 0x00, 0x20, 0x00,
    0x8F, 0xBC, 0x0B, 0x06, 0x00, 0x20, 0x00, 0x90,
    0xBC, 0x0B, 0x06, 0x00, 0x20, 0x00, 0x8B, 0xBC,
    0x0B, 0x06, 0x00, 0x20, 0x00, 0x8C, 0xBC, 0x0B,
};

const memory_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x12, 0x03, 0x60, 0x02, 0x7F, 0x7F, 0x01,
    0x7F, 0x60, 0x02, 0x7F, 0x7E, 0x01, 0x7E, 0x60,
    0x01, 0x7F, 0x01, 0x7F, 0x03, 0x07, 0x06, 0x00,
    0x01, 0x02, 0x02, 0x02, 0x00, 0x05, 0x03, 0x01,
    0x00, 0x01, 0x0A, 0x46, 0x06, 0x0E, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x36, 0x02, 0x00, 0x20, 0x00,
    0x28, 0x02, 0x00, 0x0B, 0x0E, 0x00, 0x20, 0x00,
    0x20, 0x01, 0x37, 0x03, 0x00, 0x20, 0x00, 0x29,
    0x03, 0x00, 0x0B, 0x07, 0x00, 0x20, 0x00, 0x2D,
    0x00, 0x00, 0x0B, 0x07, 0x00, 0x20, 0x00, 0x2E,
    0x01, 0x00, 0x0B, 0x07, 0x00, 0x20, 0x00, 0x28,
    0x02, 0x00, 0x0B, 0x0E, 0x00, 0x20, 0x00, 0x20,
    0x01, 0x3A, 0x00, 0x00, 0x20, 0x00, 0x2D, 0x00,
    0x00, 0x0B,
};

const fib_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x03, 0x02, 0x01, 0x00, 0x0A, 0x1E, 0x01, 0x1C,
    0x00, 0x20, 0x00, 0x41, 0x02, 0x48, 0x04, 0x7F,
    0x20, 0x00, 0x05, 0x20, 0x00, 0x41, 0x01, 0x6B,
    0x10, 0x00, 0x20, 0x00, 0x41, 0x02, 0x6B, 0x10,
    0x00, 0x6A, 0x0B, 0x0B,
};

const indirect_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x0C, 0x02, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F, 0x03, 0x03,
    0x02, 0x01, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00,
    0x01, 0x09, 0x07, 0x01, 0x00, 0x41, 0x00, 0x0B,
    0x01, 0x01, 0x0A, 0x13, 0x02, 0x09, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x11, 0x00, 0x00, 0x0B, 0x07,
    0x00, 0x20, 0x00, 0x41, 0x03, 0x6C, 0x0B,
};

const globals_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x09, 0x02, 0x60, 0x01, 0x7E, 0x00, 0x60,
    0x00, 0x01, 0x7E, 0x03, 0x03, 0x02, 0x00, 0x01,
    0x06, 0x06, 0x01, 0x7E, 0x01, 0x42, 0x00, 0x0B,
    0x07, 0x0D, 0x02, 0x03, 0x73, 0x65, 0x74, 0x00,
    0x00, 0x03, 0x67, 0x65, 0x74, 0x00, 0x01, 0x0A,
    0x0D, 0x02, 0x06, 0x00, 0x20, 0x00, 0x24, 0x00,
    0x0B, 0x04, 0x00, 0x23, 0x00, 0x0B,
};

const locals64_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x0A, 0x02, 0x60, 0x00, 0x01, 0x7E, 0x60,
    0x01, 0x7E, 0x01, 0x7E, 0x03, 0x03, 0x02, 0x00,
    0x01, 0x0A, 0x1F, 0x02, 0x12, 0x01, 0x01, 0x7E,
    0x42, 0xF0, 0xBD, 0xF3, 0xD5, 0x89, 0xCF, 0x95,
    0x9A, 0x12, 0x21, 0x00, 0x20, 0x00, 0x0B, 0x0A,
    0x01, 0x01, 0x7E, 0x20, 0x00, 0x21, 0x01, 0x20,
    0x01, 0x0B,
};

const grow_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00,
    0x01, 0x0A, 0x08, 0x01, 0x06, 0x00, 0x20, 0x00,
    0x40, 0x00, 0x0B,
};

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

test "LoongArch 64 Native JIT Execution: Outside the Coverage Falls Back" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    // memory.grow is outside this unit's coverage: selection
    // refuses it by name, the function stays uncompiled, and the
    // interpreter still produces the right result (growing by zero
    // pages reports the current size, one page). Compiled presence
    // must be zero.
    const allocator = std.testing.allocator;
    var module = try zygos.parseAndValidate(allocator, &grow_wasm);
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
    const res = try disp.invoke(&store, 0, &.{0});
    try std.testing.expectEqual(@as(i64, 1), res);
}

// ---------------------------------------------------------------------------
// LA-U3 battery: scalar coverage, memory, calls, globals. Every
// function in these modules is expected to compile on the target;
// a refusal anywhere turns the module-level fallback flag on and
// fails the run, so the battery doubles as the coverage claim.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// LA-U3 battery: scalar coverage, memory, calls, globals. Every
// function in these modules is expected to compile on the target;
// a refusal anywhere turns the module-level fallback flag on and
// fails the run, so the battery doubles as the coverage claim.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// LA-U3 battery: scalar coverage, memory, calls, globals. Every
// function in these modules is expected to compile on the target;
// a refusal anywhere turns the module-level fallback flag on and
// fails the run, so the battery doubles as the coverage claim.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// LA-U3 battery: scalar coverage, memory, calls, globals. Every
// function in these modules is expected to compile on the target;
// a refusal anywhere turns the module-level fallback flag on and
// fails the run, so the battery doubles as the coverage claim.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// LA-U3 battery: scalar coverage, memory, calls, globals. Every
// function in these modules is expected to compile on the target;
// a refusal anywhere turns the module-level fallback flag on and
// fails the run, so the battery doubles as the coverage claim.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// LA-U3 battery: scalar coverage, memory, calls, globals. Every
// function in these modules is expected to compile on the target;
// a refusal anywhere turns the module-level fallback flag on and
// fails the run, so the battery doubles as the coverage claim.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// LA-U3 battery: scalar coverage, memory, calls, globals. Every
// function in these modules is expected to compile on the target;
// a refusal anywhere turns the module-level fallback flag on and
// fails the run, so the battery doubles as the coverage claim.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// LA-U3 battery: scalar coverage, memory, calls, globals. Every
// function in these modules is expected to compile on the target;
// a refusal anywhere turns the module-level fallback flag on and
// fails the run, so the battery doubles as the coverage claim.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// LA-U3 battery: scalar coverage, memory, calls, globals. Every
// function in these modules is expected to compile on the target;
// a refusal anywhere turns the module-level fallback flag on and
// fails the run, so the battery doubles as the coverage claim.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// LA-U3 battery: scalar coverage, memory, calls, globals. Every
// function in these modules is expected to compile on the target;
// a refusal anywhere turns the module-level fallback flag on and
// fails the run, so the battery doubles as the coverage claim.
// ---------------------------------------------------------------------------

test "LoongArch 64 Native JIT Execution: Scalar Arithmetic and Bit Operations" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const a = std.testing.allocator;
    // mul / div / rem (funcs 0-8 of scalar_wasm)
    try std.testing.expectEqual(@as(i64, 42), try compileAndRun(a, &scalar_wasm, 0, &.{ 6, 7 }));
    try std.testing.expectEqual(@as(i64, -21), try compileAndRun(a, &scalar_wasm, 0, &.{ -3, 7 }));
    try std.testing.expectEqual(@as(i64, 0x123456789ABCDEF0), try compileAndRun(a, &scalar_wasm, 1, &.{ 0x123456789ABCDEF0, 1 }));
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 1, &.{ 0x100000000, 0x100000000 }));
    try std.testing.expectEqual(@as(i64, -3), try compileAndRun(a, &scalar_wasm, 2, &.{ -7, 2 }));
    try std.testing.expectEqual(@as(i64, -1), try compileAndRun(a, &scalar_wasm, 3, &.{ -7, 2 }));
    try std.testing.expectEqual(@as(i64, 2147483647), try compileAndRun(a, &scalar_wasm, 4, &.{ -1, 2 }));
    try std.testing.expectEqual(@as(i64, 1), try compileAndRun(a, &scalar_wasm, 5, &.{ -1, 2 }));
    try std.testing.expectEqual(@as(i64, -4), try compileAndRun(a, &scalar_wasm, 6, &.{ -9, 2 }));
    try std.testing.expectEqual(@as(i64, -1), try compileAndRun(a, &scalar_wasm, 7, &.{ -9, 2 }));
    try std.testing.expectEqual(@as(i64, 6148914691236517205), try compileAndRun(a, &scalar_wasm, 8, &.{ -1, 3 }));
    // shifts and rotates (funcs 9-13)
    try std.testing.expectEqual(@as(i64, -2147483648), try compileAndRun(a, &scalar_wasm, 9, &.{ 1, 31 }));
    try std.testing.expectEqual(@as(i64, 48), try compileAndRun(a, &scalar_wasm, 9, &.{ 3, 4 }));
    try std.testing.expectEqual(@as(i64, -4), try compileAndRun(a, &scalar_wasm, 10, &.{ -16, 2 }));
    try std.testing.expectEqual(@as(i64, 1073741820), try compileAndRun(a, &scalar_wasm, 11, &.{ -16, 2 }));
    try std.testing.expectEqual(@as(i64, 878082066), try compileAndRun(a, &scalar_wasm, 12, &.{ 0x12345678, 8 }));
    try std.testing.expectEqual(@as(i64, 2014458966), try compileAndRun(a, &scalar_wasm, 13, &.{ 0x12345678, 8 }));
    // bit counts and eqz (funcs 14-20)
    try std.testing.expectEqual(@as(i64, 32), try compileAndRun(a, &scalar_wasm, 14, &.{0}));
    try std.testing.expectEqual(@as(i64, 8), try compileAndRun(a, &scalar_wasm, 14, &.{0x00F00000}));
    try std.testing.expectEqual(@as(i64, 32), try compileAndRun(a, &scalar_wasm, 15, &.{0}));
    try std.testing.expectEqual(@as(i64, 12), try compileAndRun(a, &scalar_wasm, 15, &.{0x1000}));
    try std.testing.expectEqual(@as(i64, 8), try compileAndRun(a, &scalar_wasm, 16, &.{0xF0F0}));
    try std.testing.expectEqual(@as(i64, 32), try compileAndRun(a, &scalar_wasm, 16, &.{-1}));
    try std.testing.expectEqual(@as(i64, 1), try compileAndRun(a, &scalar_wasm, 17, &.{0}));
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 17, &.{5}));
    try std.testing.expectEqual(@as(i64, 64), try compileAndRun(a, &scalar_wasm, 18, &.{0}));
    try std.testing.expectEqual(@as(i64, 63), try compileAndRun(a, &scalar_wasm, 18, &.{1}));
    try std.testing.expectEqual(@as(i64, 32), try compileAndRun(a, &scalar_wasm, 19, &.{0x100000000}));
    try std.testing.expectEqual(@as(i64, 64), try compileAndRun(a, &scalar_wasm, 20, &.{-1}));
    try std.testing.expectEqual(@as(i64, 8), try compileAndRun(a, &scalar_wasm, 20, &.{0x0101010101010101}));
    // comparisons and select (funcs 21-23, 37)
    try std.testing.expectEqual(@as(i64, 1), try compileAndRun(a, &scalar_wasm, 21, &.{ -1, 1 }));
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 21, &.{ 1, -1 }));
    try std.testing.expectEqual(@as(i64, 1), try compileAndRun(a, &scalar_wasm, 22, &.{ -1, 1 }));
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 22, &.{ 1, -1 }));
    try std.testing.expectEqual(@as(i64, 1), try compileAndRun(a, &scalar_wasm, 23, &.{ 7, 7 }));
    try std.testing.expectEqual(@as(i64, 10), try compileAndRun(a, &scalar_wasm, 37, &.{ 10, 20, 1 }));
    try std.testing.expectEqual(@as(i64, 20), try compileAndRun(a, &scalar_wasm, 37, &.{ 10, 20, 0 }));
    // loop with branches (func 36): sum 1..n
    try std.testing.expectEqual(@as(i64, 55), try compileAndRun(a, &scalar_wasm, 36, &.{10}));
    try std.testing.expectEqual(@as(i64, 5050), try compileAndRun(a, &scalar_wasm, 36, &.{100}));
}

test "LoongArch 64 Native JIT Execution: Division Traps" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const a = std.testing.allocator;
    try std.testing.expectError(error.DivisionByZero, compileAndRun(a, &scalar_wasm, 2, &.{ 10, 0 }));
    try std.testing.expectError(error.IntegerOverflow, compileAndRun(a, &scalar_wasm, 2, &.{ -2147483648, -1 }));
    try std.testing.expectError(error.DivisionByZero, compileAndRun(a, &scalar_wasm, 3, &.{ 10, 0 }));
    try std.testing.expectError(error.DivisionByZero, compileAndRun(a, &scalar_wasm, 6, &.{ 10, 0 }));
    try std.testing.expectError(error.IntegerOverflow, compileAndRun(a, &scalar_wasm, 6, &.{ std.math.minInt(i64), -1 }));
    // rem_s of the overflow pair is defined (result 0), not a trap.
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 7, &.{ std.math.minInt(i64), -1 }));
}

test "LoongArch 64 Native JIT Execution: Floating Point and Conversions" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const a = std.testing.allocator;
    const f = struct {
        fn bits(v: f64) i64 {
            return @bitCast(v);
        }
    }.bits;
    try std.testing.expectEqual(f(3.75), try compileAndRun(a, &scalar_wasm, 24, &.{ f(1.5), f(2.25) }));
    try std.testing.expectEqual(f(3.375), try compileAndRun(a, &scalar_wasm, 25, &.{ f(1.5), f(2.25) }));
    try std.testing.expectEqual(f(2.5), try compileAndRun(a, &scalar_wasm, 26, &.{ f(3.75), f(1.5) }));
    try std.testing.expectEqual(f(1.5), try compileAndRun(a, &scalar_wasm, 27, &.{ f(1.5), f(2.25) }));
    try std.testing.expectEqual(f(1.5), try compileAndRun(a, &scalar_wasm, 28, &.{f(2.25)}));
    try std.testing.expectEqual(f(1.5), try compileAndRun(a, &scalar_wasm, 29, &.{f(-1.5)}));
    try std.testing.expectEqual(f(-1.5), try compileAndRun(a, &scalar_wasm, 30, &.{f(1.5)}));
    try std.testing.expectEqual(f(2.0), try compileAndRun(a, &scalar_wasm, 31, &.{f(1.25)}));
    try std.testing.expectEqual(@as(i64, 3), try compileAndRun(a, &scalar_wasm, 32, &.{f(3.7)}));
    try std.testing.expectEqual(@as(i64, -3), try compileAndRun(a, &scalar_wasm, 32, &.{f(-3.7)}));
    try std.testing.expectEqual(f(-3.0), try compileAndRun(a, &scalar_wasm, 33, &.{-3}));
    try std.testing.expectEqual(@as(i64, -1698898192), try compileAndRun(a, &scalar_wasm, 34, &.{0x123456789ABCDEF0}));
    try std.testing.expectEqual(@as(i64, 4294967295), try compileAndRun(a, &scalar_wasm, 35, &.{-1}));
    // Float comparisons, including the equality edges and the
    // NaN cases (wasm ne is the negation of eq: the hardware
    // CNE condition is false for NaN operands).
    const nan_bits = @as(i64, @bitCast(std.math.nan(f64)));
    const g = struct {
        fn bits(v: f32) i64 {
            return @as(i64, @as(i32, @bitCast(v)));
        }
    }.bits;
    const nan32_bits = g(std.math.nan(f32));
    // f64.eq / ne / lt / le / gt / ge (funcs 39-44), including
    // the equality edges and the NaN cases.
    try std.testing.expectEqual(@as(i64, 1), try compileAndRun(a, &scalar_wasm, 39, &.{ f(1.5), f(1.5) }));
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 39, &.{ f(1.5), f(2.25) }));
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 39, &.{ nan_bits, f(1.0) }));
    try std.testing.expectEqual(@as(i64, 1), try compileAndRun(a, &scalar_wasm, 40, &.{ f(1.5), f(2.25) }));
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 40, &.{ f(1.5), f(1.5) }));
    try std.testing.expectEqual(@as(i64, 1), try compileAndRun(a, &scalar_wasm, 40, &.{ nan_bits, f(1.0) }));
    try std.testing.expectEqual(@as(i64, 1), try compileAndRun(a, &scalar_wasm, 41, &.{ f(1.5), f(2.25) }));
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 41, &.{ f(1.5), f(1.5) }));
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 41, &.{ nan_bits, f(1.0) }));
    try std.testing.expectEqual(@as(i64, 1), try compileAndRun(a, &scalar_wasm, 42, &.{ f(2.25), f(1.5) }));
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 42, &.{ f(1.5), f(1.5) }));
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 42, &.{ nan_bits, f(1.0) }));
    try std.testing.expectEqual(@as(i64, 1), try compileAndRun(a, &scalar_wasm, 43, &.{ f(1.5), f(1.5) }));
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 43, &.{ f(2.25), f(1.5) }));
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 43, &.{ nan_bits, f(1.0) }));
    try std.testing.expectEqual(@as(i64, 1), try compileAndRun(a, &scalar_wasm, 44, &.{ f(1.5), f(1.5) }));
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 44, &.{ f(1.5), f(2.25) }));
    // f32.lt over raw 32-bit patterns (1.5 < 2.25, then swapped).
    try std.testing.expectEqual(@as(i64, 1), try compileAndRun(a, &scalar_wasm, 45, &.{ 0x3FC00000, 0x40100000 }));
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 45, &.{ 0x40100000, 0x3FC00000 }));
    // f64 min / max: NaN propagates (the hardware minNum /
    // maxNum rule would return the numeric operand), and -0
    // orders below +0.
    try std.testing.expectEqual(nan_bits, try compileAndRun(a, &scalar_wasm, 27, &.{ nan_bits, f(1.0) }));
    try std.testing.expectEqual(nan_bits, try compileAndRun(a, &scalar_wasm, 46, &.{ f(1.0), nan_bits }));
    try std.testing.expectEqual(f(-0.0), try compileAndRun(a, &scalar_wasm, 27, &.{ f(-0.0), f(0.0) }));
    try std.testing.expectEqual(f(0.0), try compileAndRun(a, &scalar_wasm, 46, &.{ f(-0.0), f(0.0) }));
    try std.testing.expectEqual(f(2.25), try compileAndRun(a, &scalar_wasm, 46, &.{ f(1.5), f(2.25) }));
    // f64 rounding through the FCSR mode field, and copysign.
    try std.testing.expectEqual(f(1.0), try compileAndRun(a, &scalar_wasm, 47, &.{f(1.25)}));
    try std.testing.expectEqual(f(-2.0), try compileAndRun(a, &scalar_wasm, 47, &.{f(-1.25)}));
    try std.testing.expectEqual(f(1.0), try compileAndRun(a, &scalar_wasm, 48, &.{f(1.75)}));
    try std.testing.expectEqual(f(-1.0), try compileAndRun(a, &scalar_wasm, 48, &.{f(-1.75)}));
    try std.testing.expectEqual(f(2.0), try compileAndRun(a, &scalar_wasm, 49, &.{f(2.5)}));
    try std.testing.expectEqual(f(4.0), try compileAndRun(a, &scalar_wasm, 49, &.{f(3.5)}));
    try std.testing.expectEqual(f(-1.5), try compileAndRun(a, &scalar_wasm, 50, &.{ f(1.5), f(-2.25) }));
    try std.testing.expectEqual(f(1.5), try compileAndRun(a, &scalar_wasm, 50, &.{ f(-1.5), f(2.25) }));
    // f32 arithmetic, read back through f32.reinterpret_i32
    // (funcs 51-64): the same surface at the narrow width.
    try std.testing.expectEqual(g(3.75), try compileAndRun(a, &scalar_wasm, 51, &.{ g(1.5), g(2.25) }));
    try std.testing.expectEqual(g(-0.75), try compileAndRun(a, &scalar_wasm, 52, &.{ g(1.5), g(2.25) }));
    try std.testing.expectEqual(g(3.375), try compileAndRun(a, &scalar_wasm, 53, &.{ g(1.5), g(2.25) }));
    try std.testing.expectEqual(g(2.5), try compileAndRun(a, &scalar_wasm, 54, &.{ g(3.75), g(1.5) }));
    try std.testing.expectEqual(g(1.5), try compileAndRun(a, &scalar_wasm, 55, &.{ g(1.5), g(2.25) }));
    try std.testing.expectEqual(nan32_bits, try compileAndRun(a, &scalar_wasm, 55, &.{ nan32_bits, g(1.0) }));
    try std.testing.expectEqual(g(2.25), try compileAndRun(a, &scalar_wasm, 56, &.{ g(1.5), g(2.25) }));
    try std.testing.expectEqual(g(-1.5), try compileAndRun(a, &scalar_wasm, 57, &.{ g(1.5), g(-2.25) }));
    try std.testing.expectEqual(g(1.5), try compileAndRun(a, &scalar_wasm, 58, &.{g(2.25)}));
    try std.testing.expectEqual(g(2.0), try compileAndRun(a, &scalar_wasm, 59, &.{g(1.25)}));
    try std.testing.expectEqual(g(1.0), try compileAndRun(a, &scalar_wasm, 60, &.{g(1.75)}));
    try std.testing.expectEqual(g(-2.0), try compileAndRun(a, &scalar_wasm, 60, &.{g(-1.25)}));
    try std.testing.expectEqual(g(1.0), try compileAndRun(a, &scalar_wasm, 61, &.{g(1.75)}));
    try std.testing.expectEqual(g(-1.0), try compileAndRun(a, &scalar_wasm, 61, &.{g(-1.75)}));
    try std.testing.expectEqual(g(2.0), try compileAndRun(a, &scalar_wasm, 62, &.{g(2.5)}));
    try std.testing.expectEqual(g(1.5), try compileAndRun(a, &scalar_wasm, 63, &.{g(-1.5)}));
    try std.testing.expectEqual(g(-1.5), try compileAndRun(a, &scalar_wasm, 64, &.{g(1.5)}));
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &scalar_wasm, 39, &.{ 0x40100000, 0x3FC00000 }));
}

test "LoongArch 64 Native JIT Execution: Scalar Battery Compiles Every Function" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const a = std.testing.allocator;
    // compileAndRun's value checks alone would not notice a
    // function silently taking the interpreter path (the
    // dispatcher interprets uncompiled functions of a compiled
    // module), so the battery's coverage claim is locked here:
    // every scalar function must be present in the compiled
    // list, by index.
    var module = try zygos.parseAndValidate(a, &scalar_wasm);
    defer module.deinit();
    var store = zygos.Store.init(a);
    defer store.deinit();
    var linker = zygos.Linker.init(a);
    defer linker.deinit();
    const instance = try zygos.instantiate(a, &store, &module, &linker);
    defer instance.deinit();
    store.active_instance = instance;
    const disp = try jit.compileModuleJit(a, &module, false);
    defer {
        disp.detachFromStore(&store);
        if (disp.decRef()) {
            disp.deinit();
            a.destroy(disp);
        }
    }
    disp.attachToStore(&store);
    try std.testing.expect(!disp.jit_mem.interpreter_fallback);
    try std.testing.expectEqual(@as(usize, 65), disp.compiled_funcs.items.len);
    for (0..65) |idx| {
        var found = false;
        for (disp.compiled_funcs.items) |cf| {
            if (cf.func_idx == idx) found = true;
        }
        try std.testing.expect(found);
    }
}

test "LoongArch 64 Native JIT Execution: i64 Locals Round-Trip Full Width" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const a = std.testing.allocator;
    // A full-width i64 constant through local.set / local.get, and a
    // full-width parameter through a declared local: the frame
    // load/store pair must move all 64 bits.
    try std.testing.expectEqual(@as(i64, 0x123456789ABCDEF0), try compileAndRun(a, &locals64_wasm, 0, &.{}));
    try std.testing.expectEqual(@as(i64, 0x123456789ABCDEF0), try compileAndRun(a, &locals64_wasm, 1, &.{0x123456789ABCDEF0}));
    try std.testing.expectEqual(@as(i64, -1), try compileAndRun(a, &locals64_wasm, 1, &.{-1}));
}

test "LoongArch 64 Native JIT Execution: Memory Loads, Stores and Bounds" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const a = std.testing.allocator;
    try std.testing.expectEqual(@as(i64, -559030611), try compileAndRun(a, &memory_wasm, 0, &.{ 100, -559030611 }));
    try std.testing.expectEqual(@as(i64, 0x123456789ABCDEF0), try compileAndRun(a, &memory_wasm, 1, &.{ 200, 0x123456789ABCDEF0 }));
    // Sub-word reads over the i32 stored by a prior invocation are
    // covered in the dirty-page test's shared instance; here each
    // run starts from zeroed memory.
    try std.testing.expectEqual(@as(i64, 0), try compileAndRun(a, &memory_wasm, 2, &.{100}));
    try std.testing.expectEqual(@as(i64, 171), try compileAndRun(a, &memory_wasm, 5, &.{ 104, 0x1AB }));
    try std.testing.expectError(error.MemoryOutOfBounds, compileAndRun(a, &memory_wasm, 4, &.{65536}));
    try std.testing.expectError(error.MemoryOutOfBounds, compileAndRun(a, &memory_wasm, 4, &.{65533}));
    _ = try compileAndRun(a, &memory_wasm, 4, &.{65532});
}

test "LoongArch 64 Native JIT Execution: Compiled Store Marks the Dirty Pages" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const allocator = std.testing.allocator;
    var module = try zygos.parseAndValidate(allocator, &memory_wasm);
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
    try std.testing.expect(!disp.jit_mem.interpreter_fallback);
    // i32 store of 0xAABBCCDD at address 100 (page 0), then sub-word
    // reads of the same bytes through compiled loads.
    try std.testing.expectEqual(@as(i64, -1430532899), try disp.invoke(&store, 0, &.{ 100, -1430532899 }));
    try std.testing.expectEqual(@as(u64, 1), store.dirty_bitset.words[0].load(.acquire) & 1);
    try std.testing.expectEqual(@as(u32, 1), store.dirty_bitset.dirty_word_count.load(.acquire));
    try std.testing.expectEqual(@as(u64, 1), store.mems.items[0].dirty_bitset.words[0].load(.acquire) & 1);
    try std.testing.expectEqual(@as(u32, 1), store.mems.items[0].dirty_bitset.dirty_word_count.load(.acquire));
    try std.testing.expectEqual(@as(i64, 0xCC), try disp.invoke(&store, 2, &.{101}));
    try std.testing.expectEqual(@as(i64, -13091), try disp.invoke(&store, 3, &.{100}));
}

test "LoongArch 64 Native JIT Execution: Direct Recursion and Indirect Calls" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const a = std.testing.allocator;
    try std.testing.expectEqual(@as(i64, 55), try compileAndRun(a, &fib_wasm, 0, &.{10}));
    try std.testing.expectEqual(@as(i64, 610), try compileAndRun(a, &fib_wasm, 0, &.{15}));
    // Two calls through the same indirect site: the first resolves
    // through the slow path, the second through the PIC hit.
    try std.testing.expectEqual(@as(i64, 21), try compileAndRun(a, &indirect_wasm, 0, &.{ 7, 0 }));
    try std.testing.expectEqual(@as(i64, 21), try compileAndRun(a, &indirect_wasm, 0, &.{ 7, 0 }));
}

test "LoongArch 64 Native JIT Execution: Globals Through the Helpers" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const allocator = std.testing.allocator;
    var module = try zygos.parseAndValidate(allocator, &globals_wasm);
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
    try std.testing.expect(!disp.jit_mem.interpreter_fallback);
    try std.testing.expectEqual(@as(i64, 0), try disp.invoke(&store, 1, &.{}));
    _ = try disp.invoke(&store, 0, &.{42});
    try std.testing.expectEqual(@as(i64, 42), try disp.invoke(&store, 1, &.{}));
    _ = try disp.invoke(&store, 0, &.{-7});
    try std.testing.expectEqual(@as(i64, -7), try disp.invoke(&store, 1, &.{}));
    // The interpreter reads the same global the compiled setter wrote.
    const via_interp = try instance.invokeFunctionName(allocator, &store, "get", &.{});
    defer allocator.free(via_interp);
    try std.testing.expectEqual(@as(i64, -7), via_interp[0].i64);
}
