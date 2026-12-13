const std = @import("std");
const zygos = @import("zygos");
const ComponentDecoder = zygos.component.ComponentDecoder;

test "Component Model - Memory Exhaustion Prevention" {
    const allocator = std.testing.allocator;

    // 3. Component Type Section with excessive element count
    {
        const mock_component_bytes = &[_]u8{
            0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00,
            0x07, 0x03, 0xFF, 0xFF, 0x7F, // Section 7 (Type), len = 3, count = 2097151
        };
        var decoder = ComponentDecoder.init(mock_component_bytes);
        try std.testing.expectError(error.MalformedSection, decoder.decode(allocator));
    }
}

test "Component Model - Deeply Nested Types Prevention" {
    const allocator = std.testing.allocator;

    // Build a component binary with a record type nested 102 levels deep
    var bytes = zygos.jit.ArrayList(u8).init(allocator);
    defer bytes.deinit();

    // Magic + version
    try bytes.appendSlice(&[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00 });

    // Section 7: Component Type Section
    try bytes.append(7); // Section ID 7
    const sec_len_pos = bytes.items.len;
    try bytes.appendSlice(&[_]u8{ 0x80, 0x00 }); // 2-byte LEB128 placeholder

    const type_start_pos = bytes.items.len;
    // Type count in section (1 type)
    try bytes.append(1);

    // 102 nesting levels of record
    var i: usize = 0;
    while (i < 102) : (i += 1) {
        try bytes.appendSlice(&[_]u8{ 0x72, 0x01, 0x01, 'a' }); // record, 1 field, field name "a"
    }
    try bytes.append(0x7F); // primitive bool type at leaf

    const type_end_pos = bytes.items.len;
    const sec_len = type_end_pos - type_start_pos;
    bytes.items[sec_len_pos] = @as(u8, @intCast((sec_len & 0x7F) | 0x80));
    bytes.items[sec_len_pos + 1] = @as(u8, @intCast((sec_len >> 7) & 0x7F));

    var decoder = ComponentDecoder.init(bytes.items);
    try std.testing.expectError(error.MalformedSection, decoder.decode(allocator));
}
