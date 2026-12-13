const std = @import("std");
const zygos = @import("zygos");
const qpack = zygos.wasi.qpack;
const HeaderEntry = zygos.wasi.HeaderEntry;

test "QPACK RFC 9204 Static Table Invariants" {
    try std.testing.expectEqual(@as(usize, 99), qpack.STATIC_TABLE.len);
    try std.testing.expectEqualStrings(":authority", qpack.STATIC_TABLE[0].name);
    try std.testing.expectEqualStrings(":path", qpack.STATIC_TABLE[1].name);
    try std.testing.expectEqualStrings("/", qpack.STATIC_TABLE[1].value);
    try std.testing.expectEqualStrings(":method", qpack.STATIC_TABLE[17].name);
    try std.testing.expectEqualStrings("GET", qpack.STATIC_TABLE[17].value);
    try std.testing.expectEqualStrings(":status", qpack.STATIC_TABLE[25].name);
    try std.testing.expectEqualStrings("200", qpack.STATIC_TABLE[25].value);
}

test "QPACK Field Section Round-Trip Encoding and Decoding" {
    const allocator = std.testing.allocator;

    const headers = [_]HeaderEntry{
        .{ .name = ":method", .value = "GET" }, // static indexed 17
        .{ .name = ":scheme", .value = "https" }, // static indexed 23
        .{ .name = ":path", .value = "/v1/telemetry" }, // static name ref 1
        .{ .name = "custom-header", .value = "custom-val" }, // literal name + val
    };

    const encoded = try qpack.encodeHeadersBlock(allocator, &headers);
    defer allocator.free(encoded);

    // Verify prefix [0x00, 0x00]
    try std.testing.expect(encoded.len >= 2);
    try std.testing.expectEqual(@as(u8, 0x00), encoded[0]);
    try std.testing.expectEqual(@as(u8, 0x00), encoded[1]);

    var decoded = try qpack.decodeHeadersBlock(allocator, encoded);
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
    try std.testing.expectEqualStrings("https", decoded.items[1].value);
    try std.testing.expectEqualStrings(":path", decoded.items[2].name);
    try std.testing.expectEqualStrings("/v1/telemetry", decoded.items[2].value);
    try std.testing.expectEqualStrings("custom-header", decoded.items[3].name);
    try std.testing.expectEqualStrings("custom-val", decoded.items[3].value);
}
