const std = @import("std");
const zygos = @import("zygos");

test "ZYGOS - NaN Canonicalization Float32 Standard" {
    const nan_arithmetic = std.math.nan(f32);
    const canonical_nan = zygos.vm.canonicalizeNaN32(nan_arithmetic);
    const bits: u32 = @bitCast(canonical_nan);
    try std.testing.expectEqual(@as(u32, 0x7FC00000), bits);
}

test "ZYGOS - NaN Canonicalization Float32 Custom Payloads and Negative NaN" {
    const payloads = [_]u32{
        0x7F800001,
        0x7FFFFFFF,
        0xFF800001,
        0xFFFFFFFF,
        0x7FA00000,
    };
    for (payloads) |raw_bits| {
        const float_val: f32 = @bitCast(raw_bits);
        const canonical = zygos.vm.canonicalizeNaN32(float_val);
        const canonical_bits: u32 = @bitCast(canonical);
        try std.testing.expectEqual(@as(u32, 0x7FC00000), canonical_bits);
    }
}

test "ZYGOS - NaN Canonicalization Float64 Standard" {
    const nan_arithmetic = std.math.nan(f64);
    const canonical_nan = zygos.vm.canonicalizeNaN64(nan_arithmetic);
    const bits: u64 = @bitCast(canonical_nan);
    try std.testing.expectEqual(@as(u64, 0x7FF8000000000000), bits);
}

test "ZYGOS - NaN Canonicalization Float64 Custom Payloads and Negative NaN" {
    const payloads = [_]u64{
        0x7FF0000000000001,
        0x7FFFFFFFFFFFFFFF,
        0xFFF0000000000001,
        0xFFFFFFFFFFFFFFFF,
        0x7FF4000000000000,
    };
    for (payloads) |raw_bits| {
        const float_val: f64 = @bitCast(raw_bits);
        const canonical = zygos.vm.canonicalizeNaN64(float_val);
        const canonical_bits: u64 = @bitCast(canonical);
        try std.testing.expectEqual(@as(u64, 0x7FF8000000000000), canonical_bits);
    }
}

test "ZYGOS - Non-NaN Float Preservation" {
    const val32: f32 = 3.14159;
    try std.testing.expectEqual(val32, zygos.vm.canonicalizeNaN32(val32));

    const val64: f64 = 2.718281828459045;
    try std.testing.expectEqual(val64, zygos.vm.canonicalizeNaN64(val64));
}

test "ZYGOS - Subnormal Float Preservation" {
    const subnormal32: f32 = @bitCast(@as(u32, 0x00000001));
    try std.testing.expectEqual(subnormal32, zygos.vm.canonicalizeNaN32(subnormal32));

    const subnormal64: f64 = @bitCast(@as(u64, 0x0000000000000001));
    try std.testing.expectEqual(subnormal64, zygos.vm.canonicalizeNaN64(subnormal64));
}

test "ZYGOS - Infinity Preservation" {
    const inf32_pos = std.math.inf(f32);
    const inf32_neg = -std.math.inf(f32);
    try std.testing.expectEqual(inf32_pos, zygos.vm.canonicalizeNaN32(inf32_pos));
    try std.testing.expectEqual(inf32_neg, zygos.vm.canonicalizeNaN32(inf32_neg));

    const inf64_pos = std.math.inf(f64);
    const inf64_neg = -std.math.inf(f64);
    try std.testing.expectEqual(inf64_pos, zygos.vm.canonicalizeNaN64(inf64_pos));
    try std.testing.expectEqual(inf64_neg, zygos.vm.canonicalizeNaN64(inf64_neg));
}
