const std = @import("std");
const zygos = @import("zygos");

test "Phase 23 - WASI Preview 2 100k Socket Kernel Ring Pool Arena & Atomic Acquisition" {
    const allocator = std.testing.allocator;

    var ring_pool = try zygos.wasi_ring_pool.KernelRingBufferPool.init(allocator, 100_000);
    defer ring_pool.deinit();

    const slot = ring_pool.acquireSlot();
    try std.testing.expect(slot != null);
    try std.testing.expectEqual(@as(usize, 0), slot.?);

    const desc = ring_pool.getDescriptorBuffer(slot.?);
    try std.testing.expect(desc != null);
    try std.testing.expectEqual(@as(usize, 64), desc.?.len);
}

test "Phase 23 - Component Model Recursive WIT JIT Encoder & Variant Union Stubs" {
    const allocator = std.testing.allocator;

    var wit_encoder = zygos.wit_jit_encoder.RecursiveWitJitEncoder.init(allocator);
    defer wit_encoder.deinit();

    const stub1 = try wit_encoder.compileRecursiveStub(5);
    stub1();

    const stub2 = try wit_encoder.compileNestedRecordStub(16);
    stub2();

    const stub3 = try wit_encoder.compileVariantUnionStub(256);
    stub3();
}
