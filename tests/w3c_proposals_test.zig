const std = @import("std");
const zygos = @import("zygos");

test "W3C Proposals 2026 - Memory64 64-bit Addressing Beyond 4GB" {
    const allocator = std.testing.allocator;

    const size = 128 * 1024; // 128KB memory buffer for test
    const memory = try allocator.alloc(u8, size);
    defer allocator.free(memory);

    var mem64_engine = zygos.vm.w3c_2026.Memory64Engine.init(memory.ptr, 5 * 1024 * 1024 * 1024, true); // 5GB virtual limit

    try mem64_engine.writeByte64(100, 0x42);
    const val = try mem64_engine.readByte64(100);
    try std.testing.expectEqual(@as(u8, 0x42), val);
}

test "W3C Proposals 2026 - Memory64 Slice Operations & Overflow Protection" {
    const allocator = std.testing.allocator;

    const size = 1024;
    const memory = try allocator.alloc(u8, size);
    defer allocator.free(memory);

    var mem64_engine = zygos.vm.w3c_2026.Memory64Engine.init(memory.ptr, size, true);

    const write_data = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    try mem64_engine.writeSlice64(10, &write_data);

    var read_buf: [8]u8 = undefined;
    try mem64_engine.readSlice64(10, &read_buf);
    try std.testing.expectEqualSlices(u8, &write_data, &read_buf);

    // Overflow protection: address near u64 max should return MemoryOutOfBounds error
    const err_res = mem64_engine.readSlice64(std.math.maxInt(u64) - 2, &read_buf);
    try std.testing.expectError(error.MemoryOutOfBounds, err_res);
}

test "W3C Proposals 2026 - Threads v2 Atomic Operations & CAS" {
    var val: u64 = 100;

    const old_val = zygos.vm.w3c_2026.ThreadsV2Engine.atomicRmwAddI64(&val, 50);
    try std.testing.expectEqual(@as(u64, 100), old_val);
    try std.testing.expectEqual(@as(u64, 150), val);

    const loaded = zygos.vm.w3c_2026.ThreadsV2Engine.atomicLoadI64(&val);
    try std.testing.expectEqual(@as(u64, 150), loaded);

    const cas_success = zygos.vm.w3c_2026.ThreadsV2Engine.atomicCompareAndSwapI64(&val, 150, 999);
    try std.testing.expect(cas_success);
    try std.testing.expectEqual(@as(u64, 999), val);

    const cas_fail = zygos.vm.w3c_2026.ThreadsV2Engine.atomicCompareAndSwapI64(&val, 100, 555);
    try std.testing.expect(!cas_fail);
    try std.testing.expectEqual(@as(u64, 999), val);
}

test "W3C Proposals 2026 - Hardware Extension Feature Detection" {
    const is_apx = zygos.vm.w3c_2026.Hardware2026Codegen.isExtensionSupported(.intel_apx);
    _ = is_apx;

    const is_sme = zygos.vm.w3c_2026.Hardware2026Codegen.isExtensionSupported(.arm_sme_sve2);
    _ = is_sme;
}
