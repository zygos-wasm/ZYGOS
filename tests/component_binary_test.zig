const std = @import("std");
const zygos = @import("zygos");
const component_model = zygos.component_model;

test "Component Model: Parse Real Component Header (Wasm 3.0)" {
    // Official Wasm Component binary header: \0asm + layer version 0x0001000d
    const component_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, // Magic: \0asm
        0x0d, 0x00, 0x01, 0x00, // Component layer version (13, 0, 1, 0)
    };

    const header = try component_model.ComponentHeader.parse(&component_bytes);
    try std.testing.expectEqualSlices(u8, &component_model.COMPONENT_MAGIC, &header.magic);
    try std.testing.expectEqualSlices(u8, &component_model.COMPONENT_VERSION, &header.version);
}

test "Component Model: Invalid Magic or Version Handling" {
    const invalid_magic = [_]u8{ 0x00, 0x42, 0x41, 0x44, 0x0d, 0x00, 0x01, 0x00 };
    try std.testing.expectError(error.InvalidComponentMagic, component_model.ComponentHeader.parse(&invalid_magic));

    const invalid_version = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 };
    try std.testing.expectError(error.UnsupportedComponentVersion, component_model.ComponentHeader.parse(&invalid_version));
}
