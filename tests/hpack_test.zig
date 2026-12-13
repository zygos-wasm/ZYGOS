const std = @import("std");
const zygos = @import("zygos");
const hpack = zygos.wasi.hpack;

test "HPACK - RFC 7541 Huffman Decoding of Known Vectors" {
    const allocator = std.testing.allocator;

    // Vector 1: '127.0.0.1:8080'
    const huff_bytes = "\x08\x9d\x5c\x0b\x81\x70\xdc\x78\x0f\x03";
    const decoded = try hpack.decodeHuffman(allocator, huff_bytes);
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings("127.0.0.1:8080", decoded);

    // Vector 2: 'www.example.com' (RFC 7541 C.4.1 vector)
    // 0xf1e3c2e5f23a6ba0ab90f4ff
    const vec2 = "\xf1\xe3\xc2\xe5\xf2\x3a\x6b\xa0\xab\x90\xf4\xff";
    const decoded2 = try hpack.decodeHuffman(allocator, vec2);
    defer allocator.free(decoded2);
    try std.testing.expectEqualStrings("www.example.com", decoded2);
}

test "HPACK - RFC 7541 Variable-Length Integer Encode/Decode" {
    const allocator = std.testing.allocator;

    const test_values = [_]usize{ 0, 1, 10, 42, 127, 128, 1337, 65535, 1000000 };
    for (test_values) |val| {
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(allocator);

        try hpack.encodeInteger(&buf, allocator, 0x80, 7, val);
        var pos: usize = 0;
        const decoded = try hpack.decodeInteger(buf.items, &pos, 7);
        try std.testing.expectEqual(val, decoded);
        try std.testing.expectEqual(buf.items.len, pos);
    }
}

test "HPACK - Header Block Encode and Decode Round-Trip" {
    const allocator = std.testing.allocator;

    const headers = [_]hpack.HeaderEntry{
        .{ .name = ":method", .value = "GET" },
        .{ .name = ":path", .value = "/" },
        .{ .name = ":scheme", .value = "http" },
        .{ .name = ":authority", .value = "127.0.0.1:8080" },
        .{ .name = "user-agent", .value = "ZYGOS-RFC7541-HPACK/3.0" },
        .{ .name = "x-custom-tenant-header", .value = "tenant-alpha-99" },
    };

    const encoded = try hpack.encodeHeadersBlock(allocator, &headers);
    defer allocator.free(encoded);

    // Verify first 3 bytes are indexed static entries: 0x82 (:method: GET), 0x84 (:path: /), 0x86 (:scheme: http)
    try std.testing.expectEqual(@as(u8, 0x82), encoded[0]);
    try std.testing.expectEqual(@as(u8, 0x84), encoded[1]);
    try std.testing.expectEqual(@as(u8, 0x86), encoded[2]);

    var decoded = try hpack.decodeHeadersBlock(allocator, encoded);
    defer {
        for (decoded.items) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        decoded.deinit(allocator);
    }

    try std.testing.expectEqual(headers.len, decoded.items.len);
    for (headers, 0..) |expected, i| {
        try std.testing.expectEqualStrings(expected.name, decoded.items[i].name);
        try std.testing.expectEqualStrings(expected.value, decoded.items[i].value);
    }
}

test "HPACK - RFC 7541 C.3 Request with Huffman Coding Decoded" {
    const allocator = std.testing.allocator;

    // RFC 7541 Section C.3 Header Block with Huffman coding:
    // :method: GET (0x82)
    // :scheme: http (0x86)
    // :path: / (0x84)
    // :authority: www.example.com (0x41 0x8c 0xf1e3c2e5f23a6ba0ab90f4ff)
    const raw_hpack = "\x82\x86\x84\x41\x8c\xf1\xe3\xc2\xe5\xf2\x3a\x6b\xa0\xab\x90\xf4\xff";

    var decoded = try hpack.decodeHeadersBlock(allocator, raw_hpack);
    defer {
        for (decoded.items) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        decoded.deinit(allocator);
    }

    try std.testing.expectEqual(@as(usize, 4), decoded.items.len);
    try std.testing.expectEqualStrings(":method", decoded.items[0].name);
    try std.testing.expectEqualStrings("GET", decoded.items[0].value);
    try std.testing.expectEqualStrings(":scheme", decoded.items[1].name);
    try std.testing.expectEqualStrings("http", decoded.items[1].value);
    try std.testing.expectEqualStrings(":path", decoded.items[2].name);
    try std.testing.expectEqualStrings("/", decoded.items[2].value);
    try std.testing.expectEqualStrings(":authority", decoded.items[3].name);
    try std.testing.expectEqualStrings("www.example.com", decoded.items[3].value);
}
