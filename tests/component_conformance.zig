const std = @import("std");
const zygos = @import("zygos");
const component = zygos.component;
const resource_table = component.resource_table;
const async_stream = component.async_stream;
const type_verifier = component.type_verifier;
const canonical = component.canonical;

// Bytecode Alliance Component Model Conformance Test Suite Harness

test "ComponentConformance: Resource Handle Invariants" {
    const allocator = std.testing.allocator;

    var table = resource_table.ResourceTable.init(allocator);
    defer table.deinit();

    var val: u64 = 100;
    const h = try table.createResource(0, &val);

    const ptr = try table.borrowResource(h);
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(&val)), ptr);

    try table.releaseBorrow(h);
    const host_ptr = try table.dropResource(h);
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(&val)), host_ptr);
}

test "ComponentConformance: Async Stream Operations" {
    const allocator = std.testing.allocator;

    var stream = async_stream.AsyncStream.init(allocator);
    defer stream.deinit();

    _ = try stream.write("Component Stream Data");

    var buf: [64]u8 = undefined;
    const n = try stream.read(&buf);
    try std.testing.expectEqualSlices(u8, "Component Stream Data", buf[0..n]);
}

test "ComponentConformance: Subtyping Verification" {
    const t1 = component.ComponentType{ .primitive = .s64 };
    const t2 = component.ComponentType{ .primitive = .s64 };
    try std.testing.expect(type_verifier.TypeVerifier.isSubtype(t1, t2));
}

test "ComponentConformance: Argument Flattening & String Lift/Lower" {
    const allocator = std.testing.allocator;

    var flat = std.ArrayList(zygos.types.ValType).empty;
    defer flat.deinit(allocator);

    try canonical.CanonicalAbi.flattenType(.{ .primitive = .string }, &flat, allocator);
    try std.testing.expectEqual(@as(usize, 2), flat.items.len);
}
