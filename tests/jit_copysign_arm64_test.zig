const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

// Three exported functions over two parameters each:
//   func 0: (f64, f64) -> f64 by f64.copysign
//   func 1: (f32, f32) -> f32 by f32.copysign
//   func 2: (f64, f64) -> f64 by f64.add
// The add function is the native-compilation control: it selects to a
// native instruction in the baseline tier, so a deopt entry for it
// would expose a harness in which nothing is really compiled.
const fixture_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    // types: (f64,f64)->f64, (f32,f32)->f32
    0x01, 0x0D, 0x02, 0x60, 0x02, 0x7C, 0x7C, 0x01,
    0x7C, 0x60, 0x02, 0x7D, 0x7D, 0x01, 0x7D,
    // funcs: 0:type0, 1:type1, 2:type0
    0x03,
    0x04, 0x03, 0x00, 0x01, 0x00,
    // exports: cs64=0, cs32=1, add64=2
    0x07, 0x17, 0x03,
    0x04, 'c',  's',  '6',  '4',  0x00, 0x00, 0x04,
    'c',  's',  '3',  '2',  0x00, 0x01, 0x05, 'a',
    'd',  'd',  '6',  '4',  0x00, 0x02,
    // code
    0x0A, 0x19,
    0x03, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0xA6,
    0x0B, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x98,
    0x0B, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0xA0,
    0x0B,
};

test "scalar copysign compiles natively and matches the interpreter composition" {
    if (!zygos.jit.has_native_jit) return error.SkipZigTest;
    if (builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var mod = try zygos.parseAndValidate(allocator, &fixture_wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    var disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    defer {
        disp.detachFromStore(&store);
        disp.deinit();
        allocator.destroy(disp);
    }
    disp.attachToStore(&store);
    if (disp.jit_mem.interpreter_fallback) return error.SkipZigTest;

    // A deopt entry for func 0 or 1 means execution left the compiled
    // code at the copysign and finished in the interpreter; the result
    // assertions below cannot tell that apart from native execution.
    var kit = disp.deopt_metadata.keyIterator();
    while (kit.next()) |k| {
        try std.testing.expect(k.func_idx != 0 and k.func_idx != 1);
    }
    try std.testing.expectEqual(@as(usize, 3), disp.compiled_funcs.items.len);

    // The matrix covers signed zeros, a NaN payload and an infinity.
    // The oracle is the bit composition the interpreter implements:
    // magnitude bits of the first operand, sign bit of the second.
    const pairs64 = [_][2]u64{
        .{ 0x3FF8000000000000, 0xC000000000000000 },
        .{ 0xBFF8000000000000, 0x4000000000000000 },
        .{ 0x0000000000000000, 0xBFF0000000000000 },
        .{ 0x8000000000000000, 0x3FF0000000000000 },
        .{ 0x7FF8000000000001, 0xBFF0000000000000 },
        .{ 0x7FF0000000000000, 0x8000000000000000 },
        .{ 0xC00A000000000000, 0xBFE0000000000000 },
    };
    for (pairs64) |p| {
        const want: u64 = (p[0] & 0x7FFF_FFFF_FFFF_FFFF) | (p[1] & 0x8000_0000_0000_0000);
        const got = try disp.invoke(&store, 0, &.{ @bitCast(p[0]), @bitCast(p[1]) });
        try std.testing.expectEqual(want, @as(u64, @bitCast(got)));
    }
    const pairs32 = [_][2]u32{
        .{ 0x3FC00000, 0xC0000000 },
        .{ 0xBFC00000, 0x40000000 },
        .{ 0x00000000, 0xBF800000 },
        .{ 0x80000000, 0x3F800000 },
        .{ 0x7FC00001, 0xBF800000 },
        .{ 0x7F800000, 0x80000000 },
    };
    for (pairs32) |p| {
        const want: u32 = (p[0] & 0x7FFF_FFFF) | (p[1] & 0x8000_0000);
        const got = try disp.invoke(&store, 1, &.{ @as(i64, p[0]), @as(i64, p[1]) });
        try std.testing.expectEqual(want, @as(u32, @truncate(@as(u64, @bitCast(got)))));
    }

    // Control: the add function computes through the same dispatcher.
    const add = try disp.invoke(&store, 2, &.{ @as(i64, @bitCast(@as(f64, 1.5))), @as(i64, @bitCast(@as(f64, 2.25))) });
    try std.testing.expectEqual(@as(f64, 3.75), @as(f64, @bitCast(add)));
}
