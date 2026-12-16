const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const bounds_check = zygos.vm.bounds_check;
const MemoryInstance = zygos.vm.MemoryInstance;

// Minimal Wasm module with 1 page (64 KiB) of linear memory:
// - write_read(addr, val) -> i32: i32.store(addr, val); return i32.load(addr)
// - read_at(addr) -> i32: return i32.load(addr)
const PROBE_WASM = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    // Type section: (i32, i32) -> i32; (i32) -> i32
    0x01, 0x0c, 0x02, 0x60, 0x02, 0x7f, 0x7f, 0x01,
    0x7f, 0x60, 0x01, 0x7f, 0x01, 0x7f,
    // Function section: f0=type0, f1=type1
    0x03, 0x03,
    0x02, 0x00, 0x01,
    // Memory section: 1 memory, min=1, max=2
    0x05, 0x04, 0x01, 0x01, 0x01,
    0x02,
    // Export section: "write_read" -> f0, "read_at" -> f1
    0x07, 0x18, 0x02, 0x0a, 'w',  'r',  'i',
    't',  'e',  '_',  'r',  'e',  'a',  'd',  0x00,
    0x00, 0x07, 'r',  'e',  'a',  'd',  '_',  'a',
    't',  0x00, 0x01,
    // Code section:
    // body0: 00 20 00 20 01 36 02 00 20 00 28 02 00 0b (14 bytes = 0x0e)
    // body1: 00 20 00 28 02 00 0b (7 bytes = 0x07)
    // total: 1 + (1+14) + (1+7) = 24 = 0x18
    0x0a, 0x18, 0x02, 0x0e, 0x00,
    0x20, 0x00, 0x20, 0x01, 0x36, 0x02, 0x00, 0x20,
    0x00, 0x28, 0x02, 0x00, 0x0b, 0x07, 0x00, 0x20,
    0x00, 0x28, 0x02, 0x00, 0x0b,
};

test "SoftwareMemory.boundsChecker uses software_explicit even when global mode is hardware_mmu" {
    const prev_mode = bounds_check.getMode();
    defer bounds_check.forceModeForTest(prev_mode);
    bounds_check.forceModeForTest(.hardware_mmu);

    var mem = try bounds_check.SoftwareMemory.alloc(std.testing.allocator, 1, 2);
    defer mem.deinit();

    const checker = mem.boundsChecker();
    try std.testing.expectEqual(bounds_check.HardwareTrapMode.software_explicit, checker.mode);
    try checker.checkAccess(0, 4);
    try checker.checkAccess(65532, 4);
    try std.testing.expectError(error.MemoryOutOfBounds, checker.checkAccess(65533, 4));
    try std.testing.expectError(error.MemoryOutOfBounds, checker.checkAccess(65536, 4));
    try std.testing.expectEqual(@as(u64, 0), checker.getSpectreMask(65536, 4));
}

test "MemoryInstance software fallback enforces mem_size bounds under hardware_mmu global mode" {
    const prev_mode = bounds_check.getMode();
    defer bounds_check.forceModeForTest(prev_mode);
    bounds_check.forceModeForTest(.hardware_mmu);

    MemoryInstance.force_virtual_mem_failure_for_test = true;
    defer MemoryInstance.force_virtual_mem_failure_for_test = false;

    var mem = try MemoryInstance.init(std.testing.allocator, .{ .min = 1, .max = 2 });
    defer mem.deinit(std.testing.allocator);

    try std.testing.expect(mem.virtual_mem == null);
    try std.testing.expectEqual(bounds_check.HardwareTrapMode.software_explicit, mem.bounds_checker.mode);

    // In-bounds accesses succeed.
    try mem.bounds_checker.writeUnaligned(u32, 0, 0x12345678);
    try std.testing.expectEqual(@as(u32, 0x12345678), try mem.bounds_checker.readUnaligned(u32, 0));
    try mem.bounds_checker.checkAccess(65532, 4);

    // Out-of-bounds accesses beyond mem_size MUST fail instead of checking against 8 GiB.
    try std.testing.expectError(error.MemoryOutOfBounds, mem.bounds_checker.checkAccess(65533, 4));
    try std.testing.expectError(error.MemoryOutOfBounds, mem.bounds_checker.checkAccess(65536, 4));
    try std.testing.expectError(error.MemoryOutOfBounds, mem.bounds_checker.readUnaligned(u32, 65536));
    try std.testing.expectEqual(@as(u64, 0), mem.bounds_checker.getSpectreMask(65536, 4));
}

test "Wasm instance on software memory fallback traps OOB and allows in-bounds access" {
    const prev_mode = bounds_check.getMode();
    defer bounds_check.forceModeForTest(prev_mode);
    bounds_check.forceModeForTest(.hardware_mmu);

    MemoryInstance.force_virtual_mem_failure_for_test = true;
    defer MemoryInstance.force_virtual_mem_failure_for_test = false;

    const allocator = std.testing.allocator;
    var dec = zygos.decoder.Decoder.init(&PROBE_WASM);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.vm.Linker.init(allocator);
    defer linker.deinit();

    const inst = try zygos.vm.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    // Verify backing really fell back to heap allocation without virtual_mem guard pages.
    const mem_inst = &store.mems.items[inst.mem_addrs[0]];
    try std.testing.expect(mem_inst.virtual_mem == null);
    try std.testing.expectEqual(bounds_check.HardwareTrapMode.software_explicit, mem_inst.bounds_checker.mode);

    // In-bounds write + read at top valid i32 slot (65532) works.
    const ok_args = [_]zygos.types.Value{ .{ .i32 = 65532 }, .{ .i32 = 0x5A5A1234 } };
    const ok_res = try inst.invokeFunctionName(allocator, &store, "write_read", &ok_args);
    defer allocator.free(ok_res);
    try std.testing.expectEqual(@as(i32, 0x5A5A1234), ok_res[0].i32);

    // Out-of-bounds read at 65536 (just past 1-page mem_size) traps with MemoryOutOfBounds.
    const oob_args = [_]zygos.types.Value{.{ .i32 = 65536 }};
    try std.testing.expectError(
        error.MemoryOutOfBounds,
        inst.invokeFunctionName(allocator, &store, "read_at", &oob_args),
    );
}

test "MemoryInstance preserves hardware_mmu mode when VirtualMemory guard pages succeed" {
    if (comptime @sizeOf(usize) < 8) return error.SkipZigTest;
    const detected = bounds_check.detectHardwareTrapMode();
    if (detected != .hardware_mmu) return error.SkipZigTest;

    const prev_mode = bounds_check.getMode();
    defer bounds_check.forceModeForTest(prev_mode);
    bounds_check.forceModeForTest(.hardware_mmu);

    MemoryInstance.force_virtual_mem_failure_for_test = false;
    var mem = try MemoryInstance.init(std.testing.allocator, .{ .min = 1, .max = 2 });
    defer mem.deinit(std.testing.allocator);

    if (mem.virtual_mem != null) {
        try std.testing.expectEqual(bounds_check.HardwareTrapMode.hardware_mmu, mem.bounds_checker.mode);
    } else {
        try std.testing.expectEqual(bounds_check.HardwareTrapMode.software_explicit, mem.bounds_checker.mode);
    }
}

test "BoundsChecker endianness conversion helpers validate scalar, float, and v128 forms" {
    const BC = bounds_check.BoundsChecker;

    // 1-byte types are invariant under endianness.
    try std.testing.expectEqual(@as(u8, 0xAB), BC.fromLittleEndianFor(.big, u8, 0xAB));
    try std.testing.expectEqual(@as(u8, 0xAB), BC.toLittleEndianFor(.big, u8, 0xAB));

    // Scalar integers (16, 32, 64 bits): .little is identity, .big byte-swaps.
    try std.testing.expectEqual(@as(u16, 0x0102), BC.fromLittleEndianFor(.little, u16, 0x0102));
    try std.testing.expectEqual(@as(u16, 0x0201), BC.fromLittleEndianFor(.big, u16, 0x0102));
    try std.testing.expectEqual(@as(i32, 0x04030201), BC.fromLittleEndianFor(.big, i32, 0x01020304));
    try std.testing.expectEqual(@as(u32, 0x04030201), BC.toLittleEndianFor(.big, u32, 0x01020304));
    try std.testing.expectEqual(
        @as(u64, 0x0807060504030201),
        BC.fromLittleEndianFor(.big, u64, 0x0102030405060708),
    );
    try std.testing.expectEqual(
        @as(u64, 0x0807060504030201),
        BC.toLittleEndianFor(.big, u64, 0x0102030405060708),
    );

    // Floats (f32 and f64): verify exact bit-pattern swap under .big and round-trip.
    const f32_val: f32 = @bitCast(@as(u32, 0x3F800001));
    const f32_swapped = BC.toLittleEndianFor(.big, f32, f32_val);
    try std.testing.expectEqual(@as(u32, 0x0100803F), @as(u32, @bitCast(f32_swapped)));
    try std.testing.expectEqual(@as(u32, 0x3F800001), @as(u32, @bitCast(BC.fromLittleEndianFor(.big, f32, f32_swapped))));

    const f64_val: f64 = @bitCast(@as(u64, 0x3FF0000000000001));
    const f64_swapped = BC.toLittleEndianFor(.big, f64, f64_val);
    try std.testing.expectEqual(@as(u64, 0x010000000000F03F), @as(u64, @bitCast(f64_swapped)));
    try std.testing.expectEqual(@as(u64, 0x3FF0000000000001), @as(u64, @bitCast(BC.fromLittleEndianFor(.big, f64, f64_swapped))));

    // v128 (u128): full 16-byte swap under .big and round-trip.
    const v128_val: u128 = 0x01020304_05060708_090A0B0C_0D0E0F10;
    const v128_swapped = BC.toLittleEndianFor(.big, u128, v128_val);
    try std.testing.expectEqual(@as(u128, 0x100F0E0D_0C0B0A09_08070605_04030201), v128_swapped);
    try std.testing.expectEqual(v128_val, BC.fromLittleEndianFor(.big, u128, v128_swapped));
    try std.testing.expectEqual(v128_val, BC.fromLittleEndianFor(.little, u128, v128_val));
}
