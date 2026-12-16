const std = @import("std");
const zygos = @import("zygos");

const bounds_check = zygos.vm.bounds_check;
const CanonicalAbi3Engine = zygos.wasi_preview3.capability.CanonicalAbi3Engine;
const MemoryInstance = zygos.vm.MemoryInstance;

// Minimal Wasm module with 1 page of shared linear memory exercising:
// - i32.store + i32.load8_u (scalar endianness)
// - i32.store8 x4 + i32.load (byte-to-word reconstruction)
// - i32.atomic.store + i32.load8_u (atomic LE byte layout)
// - i32.atomic.rmw.add + i32.atomic.rmw.cmpxchg (logical RMW under host endianness)
const ENDIAN_PROBE_WASM = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    // Type section:
    // t0: (i32) -> i32
    // t1: () -> i32
    0x01, 0x0a, 0x02, 0x60, 0x01, 0x7f, 0x01, 0x7f,
    0x60, 0x00, 0x01, 0x7f,
    // Function section: f0=t0, f1=t1, f2=t0, f3=t1
    0x03, 0x05, 0x04, 0x00,
    0x01, 0x00, 0x01,
    // Memory section: 1 shared memory (flags=0x03), min=1, max=2
    0x05, 0x04, 0x01, 0x03, 0x01,
    0x02,
    // Export section:
    // "store_load8" (11) -> f0
    // "bytes_load32" (12) -> f1
    // "atomic_store_load8" (18) -> f2
    // "atomic_rmw" (10) -> f3
    0x07, 0x40, 0x04, 0x0b, 's',  't',  'o',
    'r',  'e',  '_',  'l',  'o',  'a',  'd',  '8',
    0x00, 0x00, 0x0c, 'b',  'y',  't',  'e',  's',
    '_',  'l',  'o',  'a',  'd',  '3',  '2',  0x00,
    0x01, 0x12, 'a',  't',  'o',  'm',  'i',  'c',
    '_',  's',  't',  'o',  'r',  'e',  '_',  'l',
    'o',  'a',  'd',  '8',  0x00, 0x02, 0x0a, 'a',
    't',  'o',  'm',  'i',  'c',  '_',  'r',  'm',
    'w',  0x00, 0x03,
    // Code section:
    // body0 (15 bytes = 0x0f): local0 -> i32.store(0, local0); return i32.load8_u(0)
    //   00 41 00 20 00 36 02 00 41 00 2d 00 00 0b (14 bytes = 0x0e)
    // body1 (37 bytes = 0x25): store8(16..19) = 04,03,02,01; return i32.load(16)
    //   00
    //   41 10 41 04 3a 00 00 (7)
    //   41 11 41 03 3a 00 00 (7)
    //   41 12 41 02 3a 00 00 (7)
    //   41 13 41 01 3a 00 00 (7)
    //   41 10 28 02 00 0b (6) -> total = 1+28+6 = 35 = 0x23
    // body2 (16 bytes = 0x10): i32.atomic.store(32, local0); return i32.load8_u(32)
    //   00 41 20 20 00 fe 17 02 00 41 20 2d 00 00 0b (15 bytes = 0x0f)
    // body3: i32.atomic.store(48, 0x01020300);
    //        drop(i32.atomic.rmw.add(48, 4));
    //        drop(i32.atomic.rmw.cmpxchg(48, 0x01020304, 0x05060708));
    //        return i32.atomic.load(48)
    //   00
    //   41 30 41 80 86 88 08 fe 17 02 00 (11) -- 0x01020300 LEB128 = 80 86 88 08
    //   41 30 41 04 fe 1e 02 00 1a (9)
    //   41 30 41 84 86 88 08 41 88 8e 98 28 fe 48 02 00 1a (17) -- 0x01020304=84 86 88 08; 0x05060708=88 8e 98 28
    //   41 30 fe 10 02 00 0b (7)
    //   total = 1+11+9+17+7 = 45 = 0x2d
    // Code section payload size: 1 + (1+14) + (1+35) + (1+15) + (1+45) = 114 = 0x72
    0x0a, 0x72, 0x04,
    // body0
    0x0e, 0x00,
    0x41, 0x00, 0x20, 0x00, 0x36, 0x02, 0x00, 0x41,
    0x00, 0x2d, 0x00, 0x00, 0x0b,
    // body1
    0x23, 0x00, 0x41,
    0x10, 0x41, 0x04, 0x3a, 0x00, 0x00, 0x41, 0x11,
    0x41, 0x03, 0x3a, 0x00, 0x00, 0x41, 0x12, 0x41,
    0x02, 0x3a, 0x00, 0x00, 0x41, 0x13, 0x41, 0x01,
    0x3a, 0x00, 0x00, 0x41, 0x10, 0x28, 0x02, 0x00,
    0x0b,
    // body2
    0x0f, 0x00, 0x41, 0x20, 0x20, 0x00, 0xfe,
    0x17, 0x02, 0x00, 0x41, 0x20, 0x2d, 0x00, 0x00,
    0x0b,
    // body3
    0x2d, 0x00, 0x41, 0x30, 0x41, 0x80, 0x86,
    0x88, 0x08, 0xfe, 0x17, 0x02, 0x00, 0x41, 0x30,
    0x41, 0x04, 0xfe, 0x1e, 0x02, 0x00, 0x1a, 0x41,
    0x30, 0x41, 0x84, 0x86, 0x88, 0x08, 0x41, 0x88,
    0x8e, 0x98, 0x28, 0xfe, 0x48, 0x02, 0x00, 0x1a,
    0x41, 0x30, 0xfe, 0x10, 0x02, 0x00, 0x0b,
};

test "Wasm linear memory scalar and atomic operations preserve little-endian byte order" {
    const allocator = std.testing.allocator;
    var dec = zygos.decoder.Decoder.init(&ENDIAN_PROBE_WASM);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.vm.Linker.init(allocator);
    defer linker.deinit();

    const inst = try zygos.vm.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    // i32.store(0, 0x01020304) -> byte 0 must be 0x04.
    const r0 = try inst.invokeFunctionName(allocator, &store, "store_load8", &.{.{ .i32 = 0x01020304 }});
    defer allocator.free(r0);
    try std.testing.expectEqual(@as(i32, 0x04), r0[0].i32);

    // i32.store8 bytes 04,03,02,01 -> i32.load must reconstruct 0x01020304.
    const r1 = try inst.invokeFunctionName(allocator, &store, "bytes_load32", &.{});
    defer allocator.free(r1);
    try std.testing.expectEqual(@as(i32, 0x01020304), r1[0].i32);

    // i32.atomic.store(32, 0x01020304) -> byte 32 must be 0x04.
    const r2 = try inst.invokeFunctionName(allocator, &store, "atomic_store_load8", &.{.{ .i32 = 0x01020304 }});
    defer allocator.free(r2);
    try std.testing.expectEqual(@as(i32, 0x04), r2[0].i32);

    // i32.atomic.rmw.add + cmpxchg logical value and raw LE bytes.
    const r3 = try inst.invokeFunctionName(allocator, &store, "atomic_rmw", &.{});
    defer allocator.free(r3);
    try std.testing.expectEqual(@as(i32, 0x05060708), r3[0].i32);

    const mem = &store.mems.items[inst.mem_addrs[0]];
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x08, 0x07, 0x06, 0x05 }, mem.data[48..52]);
}

test "BoundsChecker readUnaligned/writeUnaligned store little-endian bytes for scalar, float, and v128" {
    var mem = try MemoryInstance.init(std.testing.allocator, .{ .min = 1, .max = 1 });
    defer mem.deinit(std.testing.allocator);

    try mem.bounds_checker.writeUnaligned(u16, 0, 0x0102);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x02, 0x01 }, mem.data[0..2]);
    try std.testing.expectEqual(@as(u16, 0x0102), try mem.bounds_checker.readUnaligned(u16, 0));

    try mem.bounds_checker.writeUnaligned(u32, 4, 0x01020304);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x04, 0x03, 0x02, 0x01 }, mem.data[4..8]);
    try std.testing.expectEqual(@as(u32, 0x01020304), try mem.bounds_checker.readUnaligned(u32, 4));

    try mem.bounds_checker.writeUnaligned(u64, 8, 0x0102030405060708);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01 }, mem.data[8..16]);
    try std.testing.expectEqual(@as(u64, 0x0102030405060708), try mem.bounds_checker.readUnaligned(u64, 8));

    const f32_val: f32 = @bitCast(@as(u32, 0x3F800001));
    try mem.bounds_checker.writeUnaligned(f32, 16, f32_val);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x01, 0x00, 0x80, 0x3F }, mem.data[16..20]);
    try std.testing.expectEqual(@as(u32, 0x3F800001), @as(u32, @bitCast(try mem.bounds_checker.readUnaligned(f32, 16))));

    const f64_val: f64 = @bitCast(@as(u64, 0x3FF0000000000001));
    try mem.bounds_checker.writeUnaligned(f64, 24, f64_val);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0x3F }, mem.data[24..32]);
    try std.testing.expectEqual(@as(u64, 0x3FF0000000000001), @as(u64, @bitCast(try mem.bounds_checker.readUnaligned(f64, 24))));

    const v128_val: u128 = 0x01020304_05060708_090A0B0C_0D0E0F10;
    try mem.bounds_checker.writeUnaligned(u128, 32, v128_val);
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x10, 0x0F, 0x0E, 0x0D, 0x0C, 0x0B, 0x0A, 0x09, 0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01 },
        mem.data[32..48],
    );
    try std.testing.expectEqual(v128_val, try mem.bounds_checker.readUnaligned(u128, 32));
}

test "WASI Preview 3 liftOption/lowerOption preserve little-endian layout for float, enum, and struct" {
    var buf = std.mem.zeroes([64]u8);

    // ?f32
    const f_in: ?f32 = @bitCast(@as(u32, 0x3F800001));
    try CanonicalAbi3Engine.lowerOption(f32, &buf, 0, f_in);
    try std.testing.expectEqual(@as(u8, 1), buf[0]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x01, 0x00, 0x80, 0x3F }, buf[4..8]);
    const f_out = try CanonicalAbi3Engine.liftOption(f32, &buf, 0);
    try std.testing.expect(f_out != null);
    try std.testing.expectEqual(@as(u32, 0x3F800001), @as(u32, @bitCast(f_out.?)));

    // ?enum(u16)
    const Tag = enum(u16) { alpha = 0x0102, beta = 0x0304 };
    try CanonicalAbi3Engine.lowerOption(Tag, &buf, 16, .alpha);
    try std.testing.expectEqual(@as(u8, 1), buf[16]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x02, 0x01 }, buf[20..22]);
    try std.testing.expectEqual(@as(?Tag, .alpha), try CanonicalAbi3Engine.liftOption(Tag, &buf, 16));

    // ?struct { a: u32, b: u16 }
    const Pair = extern struct { a: u32, b: u16 };
    const p_in: ?Pair = .{ .a = 0x01020304, .b = 0x0506 };
    try CanonicalAbi3Engine.lowerOption(Pair, &buf, 32, p_in);
    try std.testing.expectEqual(@as(u8, 1), buf[32]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x04, 0x03, 0x02, 0x01 }, buf[36..40]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x06, 0x05 }, buf[40..42]);
    const p_out = try CanonicalAbi3Engine.liftOption(Pair, &buf, 32);
    try std.testing.expect(p_out != null);
    try std.testing.expectEqual(@as(u32, 0x01020304), p_out.?.a);
    try std.testing.expectEqual(@as(u16, 0x0506), p_out.?.b);

    // null option
    try CanonicalAbi3Engine.lowerOption(u32, &buf, 48, null);
    try std.testing.expectEqual(@as(u8, 0), buf[48]);
    try std.testing.expectEqual(@as(?u32, null), try CanonicalAbi3Engine.liftOption(u32, &buf, 48));
}
