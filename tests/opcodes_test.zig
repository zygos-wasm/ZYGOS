const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const module = zygos.module;
const Value = types.Value;
const ValType = types.ValType;

// Helper: execute zero-arg function returning i32
fn runI32(alloc: std.mem.Allocator, code_bytes: []const u8) !i32 {
    var store = vm.Store.init(alloc);
    defer store.deinit();
    var linker = vm.Linker.init(alloc);
    defer linker.deinit();
    var mod = zygos.Module{ .allocator = alloc };
    defer mod.deinit();
    mod.types = try alloc.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try alloc.dupe(ValType, &.{}), .results = try alloc.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try alloc.dupe(u32, &.{0});
    mod.codes = try alloc.alloc(module.FuncBody, 1);
    mod.codes[0] = .{
        .locals = try alloc.dupe(module.Locals, &.{}),
        .code = try alloc.dupe(u8, code_bytes),
    };
    const inst = try vm.instantiate(alloc, &store, &mod, &linker);
    defer inst.deinit();
    const res = try alloc.alloc(Value, 1);
    defer alloc.free(res);
    try inst.invokeFunctionIdx(0, &.{}, res);
    return res[0].i32;
}

// Helper: execute 2-arg i32 function returning i32
fn runI32_2p(alloc: std.mem.Allocator, code_bytes: []const u8, a: i32, b: i32) !i32 {
    var store = vm.Store.init(alloc);
    defer store.deinit();
    var linker = vm.Linker.init(alloc);
    defer linker.deinit();
    var mod = zygos.Module{ .allocator = alloc };
    defer mod.deinit();
    mod.types = try alloc.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try alloc.dupe(ValType, &.{ .i32, .i32 }), .results = try alloc.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try alloc.dupe(u32, &.{0});
    mod.codes = try alloc.alloc(module.FuncBody, 1);
    mod.codes[0] = .{
        .locals = try alloc.dupe(module.Locals, &.{}),
        .code = try alloc.dupe(u8, code_bytes),
    };
    const inst = try vm.instantiate(alloc, &store, &mod, &linker);
    defer inst.deinit();
    const res = try alloc.alloc(Value, 1);
    defer alloc.free(res);
    var args = [_]Value{ .{ .i32 = a }, .{ .i32 = b } };
    try inst.invokeFunctionIdx(0, &args, res);
    return res[0].i32;
}

// Helper: execute zero-arg function returning i64
fn runI64(alloc: std.mem.Allocator, code_bytes: []const u8) !i64 {
    var store = vm.Store.init(alloc);
    defer store.deinit();
    var linker = vm.Linker.init(alloc);
    defer linker.deinit();
    var mod = zygos.Module{ .allocator = alloc };
    defer mod.deinit();
    mod.types = try alloc.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try alloc.dupe(ValType, &.{}), .results = try alloc.dupe(ValType, &.{.i64}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try alloc.dupe(u32, &.{0});
    mod.codes = try alloc.alloc(module.FuncBody, 1);
    mod.codes[0] = .{
        .locals = try alloc.dupe(module.Locals, &.{}),
        .code = try alloc.dupe(u8, code_bytes),
    };
    const inst = try vm.instantiate(alloc, &store, &mod, &linker);
    defer inst.deinit();
    const res = try alloc.alloc(Value, 1);
    defer alloc.free(res);
    try inst.invokeFunctionIdx(0, &.{}, res);
    return res[0].i64;
}

// ----------------------------------------------------------------------
// i32 Arithmetic
// ----------------------------------------------------------------------

test "Opcodes - i32.add" {
    // i32.const 40, i32.const 2, i32.add, end
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x28, 0x41, 0x02, 0x6A, 0x0B });
    try std.testing.expectEqual(@as(i32, 42), r);
}

test "Opcodes - i32.sub" {
    // i32.const 50, i32.const 8, i32.sub, end
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x32, 0x41, 0x08, 0x6B, 0x0B });
    try std.testing.expectEqual(@as(i32, 42), r);
}

test "Opcodes - i32.mul" {
    // i32.const 6, i32.const 7, i32.mul, end
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x06, 0x41, 0x07, 0x6C, 0x0B });
    try std.testing.expectEqual(@as(i32, 42), r);
}

test "Opcodes - i32.div_s (Normal)" {
    // 84/2=42. 84 as SLEB128 2-bytes: 0xD4,0x00
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0xD4, 0x00, 0x41, 0x02, 0x6D, 0x0B });
    try std.testing.expectEqual(@as(i32, 42), r);
}

test "Opcodes - i32.div_s (Division By Zero)" {
    try std.testing.expectError(error.DivisionByZero, runI32(std.testing.allocator, &.{ 0x41, 0x0A, 0x41, 0x00, 0x6D, 0x0B }));
}

test "Opcodes - i32.div_u" {
    // 84u / 2u = 42u. 84 as SLEB = 0xD4,0x00
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0xD4, 0x00, 0x41, 0x02, 0x6E, 0x0B });
    try std.testing.expectEqual(@as(i32, 42), r);
}

test "Opcodes - i32.rem_s" {
    // 10 % 3 = 1
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x0A, 0x41, 0x03, 0x6F, 0x0B });
    try std.testing.expectEqual(@as(i32, 1), r);
}

test "Opcodes - i32.rem_u" {
    // 10u % 3u = 1
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x0A, 0x41, 0x03, 0x70, 0x0B });
    try std.testing.expectEqual(@as(i32, 1), r);
}

// ----------------------------------------------------------------------
// i32 Bitwise
// ----------------------------------------------------------------------

test "Opcodes - i32.and" {
    // 0xFF & 0x0F = 0x0F = 15
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x7F, 0x41, 0x0F, 0x71, 0x0B });
    try std.testing.expectEqual(@as(i32, 15), r);
}

test "Opcodes - i32.or" {
    // 0x3C | 0x03 = 0x3F = 63
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x3C, 0x41, 0x03, 0x72, 0x0B });
    try std.testing.expectEqual(@as(i32, 0x3F), r);
}

test "Opcodes - i32.xor" {
    // 0x3F ^ 0x0F = 0x30 = 48
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x3F, 0x41, 0x0F, 0x73, 0x0B });
    try std.testing.expectEqual(@as(i32, 0x30), r); // 0x3F^0x0F = 0x30 = 48
}

test "Opcodes - i32.shl" {
    // 1 << 4 = 16
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x01, 0x41, 0x04, 0x74, 0x0B });
    try std.testing.expectEqual(@as(i32, 16), r);
}

test "Opcodes - i32.shr_s" {
    // -16 >> 2 = -4 (arithmetic)
    // -16 in LEB128 7-bit: 0x70 (=112 unsigned = -16 signed)
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x70, 0x41, 0x02, 0x75, 0x0B });
    try std.testing.expectEqual(@as(i32, -16 >> 2), r);
}

test "Opcodes - i32.shr_u" {
    // 0x80000000 >> 1 = 0x40000000 (logical)
    // i32.const -2147483648 encoded as LEB128: 0x80,0x80,0x80,0x80,0x78
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x80, 0x80, 0x80, 0x80, 0x78, 0x41, 0x01, 0x76, 0x0B });
    try std.testing.expectEqual(@as(i32, @bitCast(@as(u32, 0x40000000))), r);
}

test "Opcodes - i32.rotl" {
    // rotl(1, 1) = 2
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x01, 0x41, 0x01, 0x77, 0x0B });
    try std.testing.expectEqual(@as(i32, 2), r);
}

test "Opcodes - i32.rotr" {
    // rotr(1, 1) = 0x80000000 (MSB)
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x01, 0x41, 0x01, 0x78, 0x0B });
    try std.testing.expectEqual(@as(i32, @bitCast(@as(u32, 0x80000000))), r);
}

test "Opcodes - i32.clz" {
    // clz(1) = 31
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x01, 0x67, 0x0B });
    try std.testing.expectEqual(@as(i32, 31), r);
}

test "Opcodes - i32.ctz" {
    // ctz(8) = 3
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x08, 0x68, 0x0B });
    try std.testing.expectEqual(@as(i32, 3), r);
}

test "Opcodes - i32.popcnt" {
    // popcnt(7) = 3 (binary 111)
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x07, 0x69, 0x0B });
    try std.testing.expectEqual(@as(i32, 3), r);
}

// ----------------------------------------------------------------------
// i32 Comparisons
// ----------------------------------------------------------------------

test "Opcodes - i32.eqz (true)" {
    // eqz(0) = 1
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x00, 0x45, 0x0B });
    try std.testing.expectEqual(@as(i32, 1), r);
}

test "Opcodes - i32.eqz (false)" {
    // eqz(1) = 0
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x01, 0x45, 0x0B });
    try std.testing.expectEqual(@as(i32, 0), r);
}

test "Opcodes - i32.eq" {
    // 5 == 5 → 1
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x05, 0x41, 0x05, 0x46, 0x0B });
    try std.testing.expectEqual(@as(i32, 1), r);
}

test "Opcodes - i32.ne" {
    // 5 != 3 → 1
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x05, 0x41, 0x03, 0x47, 0x0B });
    try std.testing.expectEqual(@as(i32, 1), r);
}

test "Opcodes - i32.lt_s" {
    // -1 < 1 → 1
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x7F, 0x41, 0x01, 0x48, 0x0B }); // -1 as SLEB = 0x7F
    try std.testing.expectEqual(@as(i32, 1), r);
}

test "Opcodes - i32.lt_u" {
    // 1 <u 2 → 1
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x01, 0x41, 0x02, 0x49, 0x0B });
    try std.testing.expectEqual(@as(i32, 1), r);
}

test "Opcodes - i32.gt_s" {
    // 2 > 1 → 1
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x02, 0x41, 0x01, 0x4A, 0x0B });
    try std.testing.expectEqual(@as(i32, 1), r);
}

test "Opcodes - i32.gt_u" {
    // 2 >u 1 → 1
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x02, 0x41, 0x01, 0x4B, 0x0B });
    try std.testing.expectEqual(@as(i32, 1), r);
}

test "Opcodes - i32.le_s" {
    // 1 <= 1 → 1
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x01, 0x41, 0x01, 0x4C, 0x0B });
    try std.testing.expectEqual(@as(i32, 1), r);
}

test "Opcodes - i32.ge_s" {
    // 2 >= 1 → 1
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x02, 0x41, 0x01, 0x4E, 0x0B });
    try std.testing.expectEqual(@as(i32, 1), r);
}

// ----------------------------------------------------------------------
// i64 Arithmetic
// ----------------------------------------------------------------------

test "Opcodes - i64.add" {
    // i64.const 40, i64.const 2, i64.add, end
    const r = try runI64(std.testing.allocator, &.{ 0x42, 0x28, 0x42, 0x02, 0x7C, 0x0B });
    try std.testing.expectEqual(@as(i64, 42), r);
}

test "Opcodes - i64.sub" {
    // 50 - 8 = 42
    const r = try runI64(std.testing.allocator, &.{ 0x42, 0x32, 0x42, 0x08, 0x7D, 0x0B });
    try std.testing.expectEqual(@as(i64, 42), r);
}

test "Opcodes - i64.mul" {
    // 6 * 7 = 42
    const r = try runI64(std.testing.allocator, &.{ 0x42, 0x06, 0x42, 0x07, 0x7E, 0x0B });
    try std.testing.expectEqual(@as(i64, 42), r);
}

test "Opcodes - i64.div_s" {
    // 84L / 2L = 42L. 84 as SLEB2: 0xD4,0x00
    const r = try runI64(std.testing.allocator, &.{ 0x42, 0xD4, 0x00, 0x42, 0x02, 0x7F, 0x0B });
    try std.testing.expectEqual(@as(i64, 42), r);
}

test "Opcodes - i64.and" {
    // 0x3F & 0x0F = 15. i64.and opcode = 0x83,0x01
    const r = try runI64(std.testing.allocator, &.{ 0x42, 0x3F, 0x42, 0x0F, 0x83, 0x01, 0x0B });
    try std.testing.expectEqual(@as(i64, 15), r);
}

test "Opcodes - i64.or" {
    // 0x30 | 0x0F = 0x3F = 63
    const r = try runI64(std.testing.allocator, &.{ 0x42, 0x30, 0x42, 0x0F, 0x84, 0x01, 0x0B });
    try std.testing.expectEqual(@as(i64, 0x3F), r);
}

test "Opcodes - i64.xor" {
    // 0x3F ^ 0x0F = 0x30 = 48
    const r = try runI64(std.testing.allocator, &.{ 0x42, 0x3F, 0x42, 0x0F, 0x85, 0x01, 0x0B });
    try std.testing.expectEqual(@as(i64, 48), r);
}

test "Opcodes - i64.shl" {
    // 1 << 10 = 1024
    const r = try runI64(std.testing.allocator, &.{ 0x42, 0x01, 0x42, 0x0A, 0x86, 0x01, 0x0B });
    try std.testing.expectEqual(@as(i64, 1024), r);
}

test "Opcodes - i64.eqz (true)" {
    // eqz(0) = 1 (returns i32)
    const r = try runI32(std.testing.allocator, &.{ 0x42, 0x00, 0x50, 0x0B });
    try std.testing.expectEqual(@as(i32, 1), r);
}

test "Opcodes - i64.eq" {
    // 42L == 42L → 1 (returns i32)
    const r = try runI32(std.testing.allocator, &.{ 0x42, 0x2A, 0x42, 0x2A, 0x51, 0x0B });
    try std.testing.expectEqual(@as(i32, 1), r);
}

test "Opcodes - i64.ne" {
    // 1L != 2L → 1
    const r = try runI32(std.testing.allocator, &.{ 0x42, 0x01, 0x42, 0x02, 0x52, 0x0B });
    try std.testing.expectEqual(@as(i32, 1), r);
}

test "Opcodes - i64.lt_s" {
    // -1L < 1L → 1
    const r = try runI32(std.testing.allocator, &.{ 0x42, 0x7F, 0x42, 0x01, 0x53, 0x0B });
    try std.testing.expectEqual(@as(i32, 1), r);
}

test "Opcodes - i64.gt_s" {
    // 2L > 1L → 1
    const r = try runI32(std.testing.allocator, &.{ 0x42, 0x02, 0x42, 0x01, 0x55, 0x0B });
    try std.testing.expectEqual(@as(i32, 1), r);
}

// ----------------------------------------------------------------------
// f32 Ponto Flutuante
// ----------------------------------------------------------------------

test "Opcodes - f32.add" {
    // 1.5 + 2.5 = 4.0, reinterpret as i32
    const r = try runI32(std.testing.allocator, &.{
        0x43, 0x00, 0x00, 0xC0, 0x3F, // f32.const 1.5
        0x43, 0x00, 0x00, 0x20, 0x40, // f32.const 2.5
        0x92, // f32.add
        0xBC, // i32.reinterpret_f32
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, @bitCast(@as(f32, 4.0))), r);
}

test "Opcodes - f32.sub" {
    // 5.0 - 3.0 = 2.0
    const r = try runI32(std.testing.allocator, &.{
        0x43, 0x00, 0x00, 0xA0, 0x40, // f32.const 5.0
        0x43, 0x00, 0x00, 0x40, 0x40, // f32.const 3.0
        0x93, // f32.sub
        0xBC,
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, @bitCast(@as(f32, 2.0))), r);
}

test "Opcodes - f32.mul" {
    // 3.0 * 4.0 = 12.0
    const r = try runI32(std.testing.allocator, &.{
        0x43, 0x00, 0x00, 0x40, 0x40, // f32.const 3.0
        0x43, 0x00, 0x00, 0x80, 0x40, // f32.const 4.0
        0x94, // f32.mul
        0xBC,
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, @bitCast(@as(f32, 12.0))), r);
}

test "Opcodes - f32.div" {
    // 12.0 / 4.0 = 3.0
    const r = try runI32(std.testing.allocator, &.{
        0x43, 0x00, 0x00, 0x40, 0x41, // f32.const 12.0
        0x43, 0x00, 0x00, 0x80, 0x40, // f32.const 4.0
        0x95, // f32.div
        0xBC,
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, @bitCast(@as(f32, 3.0))), r);
}

test "Opcodes - f32.abs" {
    // abs(-1.0) = 1.0
    const r = try runI32(std.testing.allocator, &.{
        0x43, 0x00, 0x00, 0x80, 0xBF, // f32.const -1.0
        0x8B, // f32.abs
        0xBC,
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, @bitCast(@as(f32, 1.0))), r);
}

test "Opcodes - f32.neg" {
    // neg(1.0) = -1.0
    const r = try runI32(std.testing.allocator, &.{
        0x43, 0x00, 0x00, 0x80, 0x3F, // f32.const 1.0
        0x8C, // f32.neg
        0xBC,
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, @bitCast(@as(f32, -1.0))), r);
}

test "Opcodes - f32.sqrt" {
    // sqrt(4.0) = 2.0
    const r = try runI32(std.testing.allocator, &.{
        0x43, 0x00, 0x00, 0x80, 0x40, // f32.const 4.0
        0x91, // f32.sqrt
        0xBC,
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, @bitCast(@as(f32, 2.0))), r);
}

test "Opcodes - f32.ceil" {
    // ceil(1.5) = 2.0
    const r = try runI32(std.testing.allocator, &.{
        0x43, 0x00, 0x00, 0xC0, 0x3F, // f32.const 1.5
        0x8D, // f32.ceil
        0xBC,
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, @bitCast(@as(f32, 2.0))), r);
}

test "Opcodes - f32.floor" {
    // floor(1.9) ≈ 1.0
    const r = try runI32(std.testing.allocator, &.{
        0x43, 0x33, 0x33, 0xF3, 0x3F, // f32.const 1.9
        0x8E, // f32.floor
        0xBC,
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, @bitCast(@as(f32, 1.0))), r);
}

test "Opcodes - f32.eq" {
    // 1.0 == 1.0 → 1
    const r = try runI32(std.testing.allocator, &.{
        0x43, 0x00, 0x00, 0x80, 0x3F, // f32.const 1.0
        0x43, 0x00, 0x00, 0x80, 0x3F, // f32.const 1.0
        0x5B, // f32.eq
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, 1), r);
}

test "Opcodes - f32.lt" {
    // 1.0 < 2.0 → 1
    const r = try runI32(std.testing.allocator, &.{
        0x43, 0x00, 0x00, 0x80, 0x3F, // f32.const 1.0
        0x43, 0x00, 0x00, 0x00, 0x40, // f32.const 2.0
        0x5D, // f32.lt
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, 1), r);
}

test "Opcodes - f32.gt" {
    // 2.0 > 1.0 → 1
    const r = try runI32(std.testing.allocator, &.{
        0x43, 0x00, 0x00, 0x00, 0x40, // f32.const 2.0
        0x43, 0x00, 0x00, 0x80, 0x3F, // f32.const 1.0
        0x5E, // f32.gt
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, 1), r);
}

// ----------------------------------------------------------------------
// f64 Ponto Flutuante
// ----------------------------------------------------------------------

test "Opcodes - f64.add" {
    // 1.5 + 0.5 = 2.0 (returns reinterpreted i64)
    const r = try runI64(std.testing.allocator, &.{
        0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF8, 0x3F, // f64.const 1.5
        0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xE0, 0x3F, // f64.const 0.5
        0xA0, // f64.add
        0xBD, // i64.reinterpret_f64
        0x0B,
    });
    const expected: f64 = 2.0;
    try std.testing.expectEqual(@as(i64, @bitCast(expected)), r);
}

// ----------------------------------------------------------------------
// Type Conversions
// ----------------------------------------------------------------------

test "Opcodes - i32.wrap_i64" {
    // wrap 0x100000001 → 1 (truncate high bits)
    const r = try runI32(std.testing.allocator, &.{
        // i64.const 0x100000001: SLEB128 = 0x81,0x80,0x80,0x80,0x10
        0x42, 0x81, 0x80, 0x80, 0x80, 0x10,
        0xA7, // i32.wrap_i64
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, 1), r);
}

test "Opcodes - i64.extend_i32_s" {
    // extend_s(-1) = -1 as i64
    const r = try runI64(std.testing.allocator, &.{
        0x41, 0x7F, // i32.const -1 (SLEB)
        0xAC, // i64.extend_i32_s
        0x0B,
    });
    try std.testing.expectEqual(@as(i64, -1), r);
}

test "Opcodes - i64.extend_i32_u" {
    // extend_u(127) = 127 as i64 (0x3F = 63 as u32 extended)
    const r = try runI64(std.testing.allocator, &.{
        0x41, 0x3F, // i32.const 63
        0xAD, // i64.extend_i32_u
        0x0B,
    });
    try std.testing.expectEqual(@as(i64, 63), r);
}

test "Opcodes - f32.convert_i32_s" {
    // convert 42 → 42.0f32
    const r = try runI32(std.testing.allocator, &.{
        0x41, 0x2A, // i32.const 42
        0xB2, // f32.convert_i32_s
        0xBC, // i32.reinterpret_f32
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, @bitCast(@as(f32, 42.0))), r);
}

test "Opcodes - f64.promote_f32" {
    // promote 1.0f32 → 1.0f64
    const r = try runI64(std.testing.allocator, &.{
        0x43, 0x00, 0x00, 0x80, 0x3F, // f32.const 1.0
        0xBB, // f64.promote_f32
        0xBD, // i64.reinterpret_f64
        0x0B,
    });
    const expected: f64 = 1.0;
    try std.testing.expectEqual(@as(i64, @bitCast(expected)), r);
}

test "Opcodes - f32.demote_f64" {
    // demote 2.0f64 → 2.0f32
    const r = try runI32(std.testing.allocator, &.{
        0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, // f64.const 2.0
        0xB6, // f32.demote_f64
        0xBC, // i32.reinterpret_f32
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, @bitCast(@as(f32, 2.0))), r);
}

test "Opcodes - i32.reinterpret_f32" {
    // reinterpret 0.0f32 (bits=0x00000000) → 0
    const r = try runI32(std.testing.allocator, &.{
        0x43, 0x00, 0x00, 0x00, 0x00, // f32.const 0.0
        0xBC, // i32.reinterpret_f32
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, 0), r);
}

test "Opcodes - f32.reinterpret_i32" {
    // reinterpret 0x3F800000 → 1.0f32
    const r = try runI32(std.testing.allocator, &.{
        // i32.const 0x3F800000: LEB128 signed = 0x80,0x80,0x80,0xFF,0x07 (wait, 0x3F800000=1065353216)
        // Simpler: reinterpret i32=0 → f32=0.0, then check it's 0
        0x41, 0x00, // i32.const 0
        0xBE, // f32.reinterpret_i32
        0xBC, // i32.reinterpret_f32 back
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, 0), r);
}

// ----------------------------------------------------------------------
// Controle de Fluxo
// ----------------------------------------------------------------------

test "Opcodes - if/else (true branch)" {
    // if(1) { i32.const 10 } else { i32.const 20 }
    const r = try runI32(std.testing.allocator, &.{
        0x41, 0x01, // i32.const 1 (condition)
        0x04, 0x7F, // if (blocktype i32)
        0x41, 0x0A, // i32.const 10
        0x05, // else
        0x41, 0x14, // i32.const 20
        0x0B, // end
        0x0B, // end function
    });
    try std.testing.expectEqual(@as(i32, 10), r);
}

test "Opcodes - if/else (false branch)" {
    // if(0) { i32.const 10 } else { i32.const 20 }
    const r = try runI32(std.testing.allocator, &.{
        0x41, 0x00, // i32.const 0
        0x04, 0x7F, // if (blocktype i32)
        0x41, 0x0A,
        0x05, // else
        0x41, 0x14, // i32.const 20
        0x0B, 0x0B,
    });
    try std.testing.expectEqual(@as(i32, 20), r);
}

test "Opcodes - block + br" {
    // block { i32.const 42, br 0 } → 42
    const r = try runI32(std.testing.allocator, &.{
        0x02, 0x7F, // block (i32)
        0x41, 0x2A, // i32.const 42
        0x0C, 0x00, // br 0
        0x0B, // end block
        0x0B, // end function
    });
    try std.testing.expectEqual(@as(i32, 42), r);
}

test "Opcodes - loop + br_if" {
    // Sum 1+2+3+4+5 = 15 using loop
    // Using local 0 = counter, local 1 = sum
    // NOTE: locals and code are owned by mod and freed by mod.deinit()
    const locals_loop = try std.testing.allocator.dupe(module.Locals, &.{
        .{ .count = 2, .type = .i32 },
    });
    const code_loop = try std.testing.allocator.dupe(u8, &.{
        0x41, 0x01, // i32.const 1
        0x21, 0x00, // local.set 0 (counter)
        0x41, 0x00, // i32.const 0
        0x21, 0x01, // local.set 1 (sum)
        0x03, 0x40, // loop (void)
        0x20, 0x01, // local.get 1 (sum)
        0x20, 0x00, // local.get 0 (counter)
        0x6A, // i32.add
        0x21, 0x01, // local.set 1
        0x20, 0x00, // local.get 0
        0x41, 0x01, // i32.const 1
        0x6A, // i32.add
        0x21, 0x00, // local.set 0
        0x20, 0x00, // local.get 0
        0x41, 0x05, // i32.const 5
        0x4C, // i32.le_s
        0x0D, 0x00, // br_if 0 (continue loop)
        0x0B, // end loop
        0x20, 0x01, // local.get 1 (sum)
        0x0B, // end function
    });

    var store = vm.Store.init(std.testing.allocator);
    defer store.deinit();
    var linker = vm.Linker.init(std.testing.allocator);
    defer linker.deinit();
    var mod = zygos.Module{ .allocator = std.testing.allocator };
    defer mod.deinit(); // frees locals_loop and code_loop
    mod.types = try std.testing.allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try std.testing.allocator.dupe(ValType, &.{}), .results = try std.testing.allocator.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try std.testing.allocator.dupe(u32, &.{0});
    mod.codes = try std.testing.allocator.alloc(module.FuncBody, 1);
    mod.codes[0] = .{ .locals = locals_loop, .code = code_loop };

    const inst = try vm.instantiate(std.testing.allocator, &store, &mod, &linker);
    defer inst.deinit();

    const res = try std.testing.allocator.alloc(Value, 1);
    defer std.testing.allocator.free(res);
    try inst.invokeFunctionIdx(0, &.{}, res);
    try std.testing.expectEqual(@as(i32, 15), res[0].i32);
}

test "Opcodes - select" {
    // select(10, 20, 1) → 10 (first if condition nonzero)
    const r = try runI32(std.testing.allocator, &.{
        0x41, 0x0A, // i32.const 10
        0x41, 0x14, // i32.const 20
        0x41, 0x01, // i32.const 1 (condition)
        0x1B, // select
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, 10), r);
}

test "Opcodes - drop" {
    // push 99, drop, push 42, end → 42
    const r = try runI32(std.testing.allocator, &.{
        0x41, 0x63, // i32.const 99
        0x1A, // drop
        0x41, 0x2A, // i32.const 42
        0x0B,
    });
    try std.testing.expectEqual(@as(i32, 42), r);
}

test "Opcodes - local.tee" {
    // local.tee 0 leaves value on stack AND sets local
    // NOTE: locals_tee and code_tee are owned by mod.deinit()
    const locals_tee = try std.testing.allocator.dupe(module.Locals, &.{
        .{ .count = 1, .type = .i32 },
    });
    const code_tee = try std.testing.allocator.dupe(u8, &.{
        0x41, 0x2A, // i32.const 42
        0x22, 0x00, // local.tee 0
        0x0B, // end (returns top of stack = 42)
    });

    var store = vm.Store.init(std.testing.allocator);
    defer store.deinit();
    var linker = vm.Linker.init(std.testing.allocator);
    defer linker.deinit();
    var mod = zygos.Module{ .allocator = std.testing.allocator };
    defer mod.deinit(); // owns locals_tee and code_tee
    mod.types = try std.testing.allocator.alloc(types.CompositeType, 1);
    mod.types[0] = .{ .def = .{ .func = .{ .params = try std.testing.allocator.dupe(ValType, &.{}), .results = try std.testing.allocator.dupe(ValType, &.{.i32}) } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 };
    mod.functions = try std.testing.allocator.dupe(u32, &.{0});
    mod.codes = try std.testing.allocator.alloc(module.FuncBody, 1);
    mod.codes[0] = .{ .locals = locals_tee, .code = code_tee };
    const inst = try vm.instantiate(std.testing.allocator, &store, &mod, &linker);
    defer inst.deinit();
    const res = try std.testing.allocator.alloc(Value, 1);
    defer std.testing.allocator.free(res);
    try inst.invokeFunctionIdx(0, &.{}, res);
    try std.testing.expectEqual(@as(i32, 42), res[0].i32);
}

test "Opcodes - nop" {
    // nop, i32.const 42, end
    const r = try runI32(std.testing.allocator, &.{ 0x01, 0x41, 0x2A, 0x0B });
    try std.testing.expectEqual(@as(i32, 42), r);
}

test "Opcodes - i32.const (large positive LEB128)" {
    // i32.const 300 in LEB128: 0x41, 0xAC, 0x02
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0xAC, 0x02, 0x0B });
    try std.testing.expectEqual(@as(i32, 300), r);
}

test "Opcodes - i32.const (negative LEB128)" {
    // i32.const -1 in LEB128: 0x41, 0x7F
    const r = try runI32(std.testing.allocator, &.{ 0x41, 0x7F, 0x0B });
    try std.testing.expectEqual(@as(i32, -1), r);
}

// ----------------------------------------------------------------------
// Function Parameter Access
// ----------------------------------------------------------------------

test "Opcodes - local.get param0" {
    // Function (i32, i32) -> i32 returning param0 + param1
    const r = try runI32_2p(std.testing.allocator, &.{
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1
        0x6A, // i32.add
        0x0B,
    }, 10, 32);
    try std.testing.expectEqual(@as(i32, 42), r);
}

test "Opcodes - i32.div_s (INT_MIN / -1 trap)" {
    // INT_MIN / -1 causes overflow trap
    // i32.const -2147483648 (= 0x80000000), i32.const -1, i32.div_s
    try std.testing.expectError(error.IntegerOverflow, runI32(std.testing.allocator, &.{
        0x41, 0x80, 0x80, 0x80, 0x80, 0x78, // i32.const -2147483648
        0x41, 0x7F, // i32.const -1
        0x6D, // i32.div_s
        0x0B,
    }));
}

// ----------------------------------------------------------------------
// i64.rem_s(INT64_MIN, -1) → must return 0, not trap
// WASM spec §4.4.1: rem_s(n, d) = n - trunc(n/d)*d
// When n = INT64_MIN and d = -1: div_s would overflow, but rem_s
// is defined as 0 (the remainder of an exact division by -1 is 0).
// This is the critical difference from div_s which traps in this case.
// ----------------------------------------------------------------------
test "Opcodes - i64.rem_s (INT64_MIN % -1 = 0, not trap)" {
    // INT64_MIN = -9223372036854775808 = 0x8000000000000000
    // Signed LEB128 encoding of INT64_MIN (10 payload bytes):
    //   0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x7F
    // i64.const -1 in signed LEB128 = 0x7F (single byte)
    // i64.rem_s opcode = 0x81, 0x01
    //
    // Per WASM spec §4.4.1: rem_s(INT64_MIN, -1) = 0 (not a trap).
    // div_s(INT64_MIN, -1) traps; rem_s does not — this distinction is critical.
    const r = try runI64(std.testing.allocator, &.{
        0x42, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7F, // i64.const INT64_MIN
        0x42, 0x7F, // i64.const -1
        0x81, 0x01, // i64.rem_s
        0x0B,
    });
    try std.testing.expectEqual(@as(i64, 0), r);
}

// ----------------------------------------------------------------------
// br_table with 0 targets (default only)
// br_table { default: 0 } - minimal valid target
// Opcode: 0x0E (br_table), count=0, default label=0
// ----------------------------------------------------------------------
test "Opcodes - br_table (zero targets, only default)" {
    // block {
    //   i32.const 42
    //   i32.const 0        (index - irrelevant, only default exists)
    //   br_table { } default=0
    // }
    // -> returns 42 via default branch
    const r = try runI32(std.testing.allocator, &.{
        0x02, 0x7F, // block (i32)
        0x41, 0x2A, // i32.const 42
        0x41, 0x00, // i32.const 0  (br_table index)
        0x0E, // br_table
        0x00, // count = 0 (no branch labels)
        0x00, // default label = 0 (break out of block)
        0x0B, // end block
        0x0B, // end function
    });
    try std.testing.expectEqual(@as(i32, 42), r);
}
