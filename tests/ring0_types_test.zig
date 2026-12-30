const std = @import("std");
const zygos = @import("zygos");

const decoder = zygos.pal.wasm_ring0_decoder;
const WasmValue = decoder.WasmValue;
const WasmError = decoder.WasmError;
const WasmModule = decoder.WasmModule;
const FunctionSignature = WasmModule.FunctionSignature;
const WasmVm = zygos.pal.freestanding_entry.WasmVm;

fn errorSetContains(comptime ErrSet: type, target: []const u8) bool {
    const names = @typeInfo(ErrSet).error_set.error_names orelse return false;
    inline for (names) |name| {
        if (std.mem.eql(u8, name, target)) return true;
    }
    return false;
}

test "ring0 WasmValue: 16-byte layout, strict accessors, and no silent toI32" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(WasmValue));
    try std.testing.expect(!@hasDecl(WasmValue, "toI32"));

    const has_strict_api = comptime @hasField(WasmValue, "f32") and
        @hasField(WasmValue, "f64") and
        @hasDecl(WasmValue, "asI32") and
        @hasDecl(WasmValue, "asI64") and
        @hasDecl(WasmValue, "asF32") and
        @hasDecl(WasmValue, "asF64");
    try std.testing.expect(has_strict_api);

    if (comptime has_strict_api) {
        const v_i32 = WasmValue{ .i32 = -42 };
        const v_i64 = WasmValue{ .i64 = 0x0000_0001_0000_002A };
        const v_f32 = WasmValue{ .f32 = 3.25 };
        const v_f64 = WasmValue{ .f64 = -123.75 };
        const nan32: f32 = @bitCast(@as(u32, 0x7FC0_1234));
        const nan64: f64 = @bitCast(@as(u64, 0x7FF8_0000_0000_5678));

        try std.testing.expectEqual(@as(i32, -42), try v_i32.asI32());
        try std.testing.expectEqual(@as(i64, 0x0000_0001_0000_002A), try v_i64.asI64());
        try std.testing.expectEqual(@as(f32, 3.25), try v_f32.asF32());
        try std.testing.expectEqual(@as(f64, -123.75), try v_f64.asF64());
        try std.testing.expectEqual(@as(u32, 0x7FC0_1234), @as(u32, @bitCast(try (WasmValue{ .f32 = nan32 }).asF32())));
        try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_5678), @as(u64, @bitCast(try (WasmValue{ .f64 = nan64 }).asF64())));

        try std.testing.expectError(error.TypeMismatch, v_i64.asI32());
        try std.testing.expectError(error.TypeMismatch, v_f32.asI32());
        try std.testing.expectError(error.TypeMismatch, v_f64.asI32());

        try std.testing.expectError(error.TypeMismatch, v_i32.asI64());
        try std.testing.expectError(error.TypeMismatch, v_f32.asI64());
        try std.testing.expectError(error.TypeMismatch, v_f64.asI64());

        try std.testing.expectError(error.TypeMismatch, v_i32.asF32());
        try std.testing.expectError(error.TypeMismatch, v_i64.asF32());
        try std.testing.expectError(error.TypeMismatch, v_f64.asF32());

        try std.testing.expectError(error.TypeMismatch, v_i32.asF64());
        try std.testing.expectError(error.TypeMismatch, v_i64.asF64());
        try std.testing.expectError(error.TypeMismatch, v_f32.asF64());

        var vm = WasmVm.init();
        try vm.push(v_i32);
        try std.testing.expectEqual(@as(i32, -42), try vm.popI32());
        try vm.push(v_i64);
        try std.testing.expectError(error.TypeMismatch, vm.popI32());
        try vm.push(v_f32);
        try std.testing.expectError(error.TypeMismatch, vm.popI32());
        try vm.push(v_f64);
        try std.testing.expectError(error.TypeMismatch, vm.popI32());
    }
}

test "ring0 FunctionSignature: zero-copy slices into module.raw and structural eql" {
    const has_sig_api = comptime @hasField(FunctionSignature, "param_types") and
        @hasField(FunctionSignature, "result_types") and
        @hasDecl(FunctionSignature, "eql");
    try std.testing.expect(has_sig_api);

    if (comptime has_sig_api) {
        const wasm_bytes = [_]u8{
            0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
            // Type section: 5 signatures
            0x01, 0x1c, 0x05,
            0x60, 0x02, 0x7f, 0x7e, 0x01, 0x7d, // type 0: (i32, i64) -> (f32)
            0x60, 0x02, 0x7f, 0x7e, 0x01, 0x7d, // type 1: (i32, i64) -> (f32)
            0x60, 0x02, 0x7f, 0x7c, 0x01, 0x7d, // type 2: (i32, f64) -> (f32)
            0x60, 0x02, 0x7f, 0x7e, 0x01, 0x7c, // type 3: (i32, i64) -> (f64)
            0x60, 0x00, 0x00, // type 4: () -> ()
            // Function section: func 0 -> type 0, func 1 -> type 1
            0x03, 0x03, 0x02,
            0x00, 0x01,
        };
        const mod = try WasmModule.init(&wasm_bytes);
        const raw_start = @intFromPtr(mod.raw.ptr);
        const raw_end = raw_start + mod.raw.len;

        const sig0 = try mod.getTypeSignatureByIndex(0);
        const sig1 = try mod.getTypeSignatureByIndex(1);
        const sig2 = try mod.getTypeSignatureByIndex(2);
        const sig3 = try mod.getTypeSignatureByIndex(3);
        const sig4 = try mod.getTypeSignatureByIndex(4);

        try std.testing.expectEqual(@as(u32, 2), sig0.params);
        try std.testing.expectEqual(@as(u32, 1), sig0.results);
        try std.testing.expectEqualSlices(u8, &.{ 0x7f, 0x7e }, sig0.param_types);
        try std.testing.expectEqualSlices(u8, &.{0x7d}, sig0.result_types);

        const p_start = @intFromPtr(sig0.param_types.ptr);
        const r_start = @intFromPtr(sig0.result_types.ptr);
        try std.testing.expect(p_start >= raw_start and p_start + sig0.param_types.len <= raw_end);
        try std.testing.expect(r_start >= raw_start and r_start + sig0.result_types.len <= raw_end);

        try std.testing.expect(sig0.eql(sig1));
        try std.testing.expect(!sig0.eql(sig2));
        try std.testing.expect(!sig0.eql(sig3));
        try std.testing.expect(!sig0.eql(sig4));
        try std.testing.expect(sig4.eql(sig4));

        const fn0_sig = try mod.getFunctionSignature(0);
        const fn1_sig = try mod.getFunctionSignature(1);
        try std.testing.expect(fn0_sig.eql(fn1_sig));
    }
}

test "ring0 WasmError: preserves legacy tags and adds strict validation tags" {
    const required = [_][]const u8{
        "InvalidMagic",
        "InvalidVersion",
        "TruncatedSection",
        "MalformedLeb128",
        "ExportNotFound",
        "FunctionNotFound",
        "StackOverflow",
        "StackUnderflow",
        "DivisionByZero",
        "IntegerOverflow",
        "MemoryOutOfBounds",
        "Trap",
        "UnsupportedOpcode",
        "TypeMismatch",
        "IndirectCallTypeMismatch",
        "UndefinedElement",
        "InvalidModule",
        "InvalidConversionToInteger",
    };
    inline for (required) |name| {
        try std.testing.expect(comptime errorSetContains(WasmError, name));
    }
}

test "ring0 LEB128 64-bit: roundtrip extremes and strict overflow rejection" {
    // Existing readVarInt64 on base silently accepts positive 2^63 encoding.
    const i64_pos_overflow = [_]u8{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01 };
    var pos: usize = 0;
    try std.testing.expectError(error.MalformedLeb128, decoder.readVarInt64(&i64_pos_overflow, &pos));

    try std.testing.expect(@hasDecl(decoder, "readVarUint64"));

    if (comptime @hasDecl(decoder, "readVarUint64")) {
        const U64Case = struct { bytes: []const u8, expected: u64 };
        const u64_cases = [_]U64Case{
            .{ .bytes = &.{0x00}, .expected = 0 },
            .{ .bytes = &.{0x01}, .expected = 1 },
            .{ .bytes = &.{0x7f}, .expected = 127 },
            .{ .bytes = &.{ 0x80, 0x01 }, .expected = 128 },
            .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0x0f }, .expected = 0xFFFF_FFFF },
            .{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01 }, .expected = 0x8000_0000_0000_0000 },
            .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01 }, .expected = std.math.maxInt(u64) },
            .{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 }, .expected = 0 },
        };
        for (u64_cases) |case| {
            pos = 0;
            try std.testing.expectEqual(case.expected, try decoder.readVarUint64(case.bytes, &pos));
            try std.testing.expectEqual(case.bytes.len, pos);
        }

        const u64_bad = [_][]const u8{
            &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02 },
            &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f },
            &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 },
            &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff },
        };
        for (u64_bad) |bytes| {
            pos = 0;
            try std.testing.expectError(error.MalformedLeb128, decoder.readVarUint64(bytes, &pos));
        }

        pos = 0;
        try std.testing.expectError(error.TruncatedSection, decoder.readVarUint64(&.{}, &pos));
        pos = 0;
        try std.testing.expectError(error.TruncatedSection, decoder.readVarUint64(&.{0x80}, &pos));
    }

    const I64Case = struct { bytes: []const u8, expected: i64 };
    const i64_cases = [_]I64Case{
        .{ .bytes = &.{0x00}, .expected = 0 },
        .{ .bytes = &.{0x01}, .expected = 1 },
        .{ .bytes = &.{0x7f}, .expected = -1 },
        .{ .bytes = &.{0x3f}, .expected = 63 },
        .{ .bytes = &.{0x40}, .expected = -64 },
        .{ .bytes = &.{ 0xc0, 0x00 }, .expected = 64 },
        .{ .bytes = &.{ 0xbf, 0x7f }, .expected = -65 },
        .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00 }, .expected = std.math.maxInt(i64) },
        .{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7f }, .expected = std.math.minInt(i64) },
        .{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 }, .expected = 0 },
        .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f }, .expected = -1 },
    };
    for (i64_cases) |case| {
        pos = 0;
        try std.testing.expectEqual(case.expected, try decoder.readVarInt64(case.bytes, &pos));
        try std.testing.expectEqual(case.bytes.len, pos);
    }

    const i64_bad = [_][]const u8{
        &i64_pos_overflow,
        &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7e },
        &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x40 },
        &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 },
        &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff },
    };
    for (i64_bad) |bytes| {
        pos = 0;
        try std.testing.expectError(error.MalformedLeb128, decoder.readVarInt64(bytes, &pos));
    }

    pos = 0;
    try std.testing.expectError(error.TruncatedSection, decoder.readVarInt64(&.{}, &pos));
    pos = 0;
    try std.testing.expectError(error.TruncatedSection, decoder.readVarInt64(&.{0x80}, &pos));
}
