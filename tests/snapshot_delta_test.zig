const std = @import("std");
const zygos = @import("zygos");

const live_migration = zygos.vm.live_migration;

fn snapshotImage(snap: anytype, len: usize) []const u8 {
    if (snap.cow_snapshot) |*cs| return cs.base_ptr[0..len];
    return snap.baseline_view.?[0..len];
}

test "PageDirtyBitmap adapter expands each dirty Wasm page into its 16 subpages" {
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    const mem = try store.mems.addOne(allocator);
    mem.* = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 8, .max = 8 });

    // Wasm pages 1 and 3 are written; the rest stays clean.
    mem.markMemoryWrite(65536 * 1 + 5, 1);
    mem.markMemoryWrite(65536 * 3 + 4096 * 3 + 9, 1);
    try std.testing.expectEqual(@as(usize, 2), mem.dirtyPageCount());

    var map = try live_migration.PageDirtyBitmap.initFromWasmBitset(allocator, &mem.dirty_bitset, 8);
    defer map.deinit();

    try std.testing.expectEqual(@as(usize, 128), map.page_count);
    var dirty_count: usize = 0;
    for (0..128) |subpage| {
        const expected = (subpage >= 16 and subpage < 32) or (subpage >= 48 and subpage < 64);
        try std.testing.expectEqual(expected, map.isDirty(subpage));
        if (map.isDirty(subpage)) dirty_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 32), dirty_count);
}

test "Snapshot delta producer carries exactly the pages written between two captures" {
    const allocator = std.testing.allocator;

    // Same module as the incremental capture tests: 8 Wasm pages, writes
    // 0xAB on page 0 and 0xCD on page 2.
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00,
        0x05, 0x03, 0x01, 0x00, 0x08, // 8 WASM pages = 512KB
        0x07, 0x09, 0x01, 0x05, 'w',
        'r',  'i',  't',  'e',  0x00,
        0x00, 0x0A, 0x16, 0x01, 0x14,
        0x00,
        0x41, 0x00, // i32.const 0 (page 0)
        0x41, 0xAB, 0x01, // i32.const 0xAB
        0x36, 0x02, 0x00, // i32.store
        0x41, 0x80, 0x80, 0x08, // i32.const 131072 (page 2)
        0x41, 0xCD, 0x01, // i32.const 0xCD
        0x36, 0x02, 0x00, // i32.store
        0x0B,
    };

    var dec = zygos.decoder.Decoder.init(&wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const mem = &store.mems.items[inst.mem_addrs[0]];
    @memset(mem.data, 0x33);

    const res = try inst.invokeFunctionName(allocator, &store, "write", &.{});
    allocator.free(res);
    try std.testing.expectEqual(@as(usize, 2), mem.dirtyPageCount());

    // S1: full parent capture; closes the dirty epoch.
    const parent = try store.snapshot(allocator, inst);
    defer parent.deinit();
    try std.testing.expectEqual(@as(usize, 0), mem.dirtyPageCount());
    const parent_image = snapshotImage(parent, mem.data.len);

    // Between S1 and S2 the instance writes exactly Wasm pages 1 and 3:
    // one byte in the last 4 KiB subpage of page 1 (subpage 31) and one
    // byte in subpage 51 of page 3, through the interpreter's own marking
    // entry point.
    const offset_a = 65536 * 1 + 4096 * 15 + 7;
    mem.data[offset_a] = 0x9C;
    mem.markMemoryWrite(offset_a, 1);
    const offset_b = 65536 * 3 + 4096 * 3 + 9;
    mem.data[offset_b] = 0x77;
    mem.markMemoryWrite(offset_b, 1);
    try std.testing.expectEqual(@as(usize, 2), mem.dirtyPageCount());

    const key_pair = live_migration.Ed25519MigrationSigner.generateKeyPair();
    var manager = zygos.migration.MigrationManager.init(allocator);

    var delta = try manager.captureSnapshotDelta(&store, inst, parent, key_pair);
    defer delta.deinit(allocator);

    // The child is the U1 incremental capture of exactly the 2 dirty pages,
    // and its capture closed the epoch.
    try std.testing.expectEqual(@as(usize, 2), delta.child_snapshot.last_capture_copied_pages);
    try std.testing.expectEqual(@as(usize, 0), mem.dirtyPageCount());
    const child_image = snapshotImage(delta.child_snapshot, mem.data.len);
    try std.testing.expectEqualSlices(u8, mem.data, child_image);

    // Applying the produced payload over the parent image through the
    // handoff protocol reproduces the child image byte for byte.
    const restored = try allocator.dupe(u8, parent_image);
    defer allocator.free(restored);
    var trust_store = live_migration.NodeTrustStore.init(allocator);
    defer trust_store.deinit();
    try trust_store.addTrustedNode(key_pair.public_key.toBytes());
    var restored_regs: live_migration.CpuRegisterState = .{};
    const result = try live_migration.MigrationHandoffProtocol.transferHandoffWithTrustStore(
        allocator,
        delta.payload,
        &trust_store,
        restored,
        &restored_regs,
    );
    try std.testing.expect(result.success);
    try std.testing.expectEqualSlices(u8, child_image, restored);
    try std.testing.expectEqualSlices(u8, mem.data, restored);

    // The serialized delta section is the tail of the payload (this
    // producer writes no sockets, fds, globals or stack sections).
    const header = std.mem.bytesToValue(live_migration.ProcessStateHeader, delta.payload[0..@sizeOf(live_migration.ProcessStateHeader)]);
    try std.testing.expectEqual(@as(u32, 0), header.socket_count);
    try std.testing.expectEqual(@as(u32, 0), header.file_descriptor_count);
    try std.testing.expectEqual(@as(u64, 0), header.globals_bytes);
    try std.testing.expectEqual(@as(u64, 0), header.stack_bytes);
    const heap_len: usize = @intCast(header.heap_bytes);
    const delta_bytes = delta.payload[delta.payload.len - heap_len ..];

    // The delta contains exactly the 32 subpages of Wasm pages 1 and 3.
    const raw_len = std.mem.readInt(u32, delta_bytes[0..4], .little);
    const raw_delta = try live_migration.MemoryDeltaCompressor.decompressRle(allocator, delta_bytes[4..], raw_len);
    defer allocator.free(raw_delta);
    const entry_size = 8 + live_migration.PAGE_SIZE;
    try std.testing.expectEqual(@as(usize, 0), raw_delta.len % entry_size);
    try std.testing.expectEqual(@as(usize, 32), raw_delta.len / entry_size);

    var seen: [128]bool = @splat(false);
    var cursor: usize = 0;
    while (cursor + entry_size <= raw_delta.len) : (cursor += entry_size) {
        const page_idx: usize = @intCast(std.mem.readInt(u64, raw_delta[cursor..][0..8], .little));
        try std.testing.expect(page_idx < 128);
        try std.testing.expect(!seen[page_idx]);
        seen[page_idx] = true;
        const page_bytes = raw_delta[cursor + 8 .. cursor + entry_size];
        try std.testing.expectEqualSlices(u8, child_image[page_idx * 4096 .. page_idx * 4096 + 4096], page_bytes);
    }
    for (0..128) |subpage| {
        const expected = (subpage >= 16 and subpage < 32) or (subpage >= 48 and subpage < 64);
        try std.testing.expectEqual(expected, seen[subpage]);
    }

    // The parent is no longer the latest capture: the producer must refuse
    // it instead of serializing a delta from a bitset that no longer
    // describes the writes since that parent.
    try std.testing.expectError(
        error.StaleParentSnapshot,
        manager.captureSnapshotDelta(&store, inst, parent, key_pair),
    );
}
