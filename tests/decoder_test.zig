const std = @import("std");
const zygos = @import("zygos");

fn appendLebU32(list: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u32) !void {
    var v = value;
    while (true) {
        var b: u8 = @intCast(v & 0x7F);
        v >>= 7;
        if (v != 0) b |= 0x80;
        try list.append(allocator, b);
        if (v == 0) break;
    }
}

test "SIMD LEB128 Fast Vectorized Parsing (readVarUintSimd)" {
    // >= 16 bytes triggers vectorized bitmask path across 1-byte, 2-byte, 3-byte, and 5-byte u32s
    const data = [_]u8{
        0x2A, // 42 (1 byte)
        0x7F, // 127 (1 byte)
        0x80, 0x01, // 128 (2 bytes)
        0xE5, 0x8E, 0x26, // 624485 (3 bytes)
        0xFF, 0xFF, 0xFF, 0xFF, 0x0F, // max u32 (5 bytes)
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // trailing padding >= 16B
    };
    var dec = zygos.decoder.Decoder.init(&data);

    try std.testing.expectEqual(@as(u32, 42), try dec.readVarUintSimd(u32));
    try std.testing.expectEqual(@as(u32, 127), try dec.readVarUintSimd(u32));
    try std.testing.expectEqual(@as(u32, 128), try dec.readVarUintSimd(u32));
    try std.testing.expectEqual(@as(u32, 624485), try dec.readVarUintSimd(u32));
    try std.testing.expectEqual(std.math.maxInt(u32), try dec.readVarUintSimd(u32));
}

test "SIMD LEB128 Rejects Overflow in Vectorized Path" {
    const overflow_data = [_]u8{
        0x80, 0x80, 0x80, 0x80, 0x10, // > 32 bits
        0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00,
    };
    var dec = zygos.decoder.Decoder.init(&overflow_data);
    try std.testing.expectError(error.IntegerOverflow, dec.readVarUintSimd(u32));
}

test "SIMD Vectorized UTF-8 Validation (validateUtf8Simd)" {
    const valid_ascii = "hello_world_zygos_simd_fast_validation";
    try std.testing.expect(zygos.decoder.Decoder.validateUtf8Simd(valid_ascii));

    const valid_utf8 = "Héllo Wörld WASM 2026!";
    try std.testing.expect(zygos.decoder.Decoder.validateUtf8Simd(valid_utf8));

    const invalid_utf8 = "invalid_utf8_sequence_\xFF_end";
    try std.testing.expect(!zygos.decoder.Decoder.validateUtf8Simd(invalid_utf8));
}

test "Decoder Valid and Malformed WASM Modules" {
    const allocator = std.testing.allocator;
    const valid_add_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
        0x03, 'a',  'd',  'd',  0x00, 0x00, 0x0A, 0x09,
        0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6A,
        0x0B,
    };
    var dec = zygos.decoder.Decoder.init(&valid_add_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();
    try std.testing.expectEqual(@as(usize, 1), mod.codes.len);
    try std.testing.expectEqual(@as(usize, 1), mod.exports.len);

    const bad_magic = [_]u8{ 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    var bad_dec = zygos.decoder.Decoder.init(&bad_magic);
    try std.testing.expectError(error.InvalidMagicNumber, bad_dec.decode(allocator));
}

test "Validator Enforces Control Block Nesting Depth Cap" {
    const allocator = std.testing.allocator;
    const depth: usize = 1025;

    var wasm = std.ArrayList(u8).empty;
    defer wasm.deinit(allocator);

    try wasm.appendSlice(allocator, &.{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // header
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type () -> ()
        0x03, 0x02, 0x01, 0x00, // func 0 -> type 0
    });

    var body = std.ArrayList(u8).empty;
    defer body.deinit(allocator);
    try body.append(allocator, 0x00); // 0 locals
    for (0..depth) |_| {
        try body.appendSlice(allocator, &.{ 0x02, 0x40 }); // block (empty)
    }
    for (0..depth) |_| {
        try body.append(allocator, 0x0B); // end
    }
    try body.append(allocator, 0x0B); // func end

    var sec10 = std.ArrayList(u8).empty;
    defer sec10.deinit(allocator);
    try sec10.append(allocator, 0x01); // 1 code body
    try appendLebU32(&sec10, allocator, @intCast(body.items.len));
    try sec10.appendSlice(allocator, body.items);

    try wasm.append(allocator, 0x0A);
    try appendLebU32(&wasm, allocator, @intCast(sec10.items.len));
    try wasm.appendSlice(allocator, sec10.items);

    var dec = zygos.decoder.Decoder.init(wasm.items);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var val = zygos.validator.Validator.init(allocator, &mod);
    try std.testing.expectError(error.ValidationError, val.validate());
}
