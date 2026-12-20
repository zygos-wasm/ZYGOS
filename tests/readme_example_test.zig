//! readme_example_test.zig - The README section 4 example as an executable test.
//!
//! The example printed in README.md section 4 ("Snapshotting, Warm Starts
//! & Instance Pooling") is the specification for the snapshot and pool
//! surface: this file runs its body verbatim (only `wasm_bytes` is
//! supplied by the test, as the example expects it from the reader) and
//! then proves the behaviors the example implies, with a non-empty
//! snapshot: serialization round-trips memory and globals byte for byte,
//! and a pooled warm store starts from the snapshot state and resets to
//! it on re-acquire.

const std = @import("std");
const zygos = @import("zygos");

/// Minimal module: one memory (1 page) and one immutable i32 global.
/// No imports, no functions: the pool only instantiates it.
const wasm_bytes = &[_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // magic + version
    0x05, 0x03, 0x01, 0x00, 0x01, // memory section: 1 memory, min 1 page
    0x06, 0x06, 0x01, 0x7f, 0x00, 0x41, 0x07, 0x0b, // global section: i32 = 7
};

test "README section 4 example runs verbatim" {
    // ---- begin README.md section 4 example (verbatim) ----
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    // 1. Run initialization code on store to reach a warm state
    // ...

    // 2. Take a snapshot of the Store (CoW isolation on linear memories)
    const snap = try store.snapshot(allocator);
    defer snap.deinit();

    // 3. (Optional) Serialize/Deserialize Snapshot for warm start persistence
    var stream = std.Io.Writer.Allocating.init(allocator);
    defer stream.deinit();
    try snap.serialize(&stream.writer);

    // 4. Multi-threaded Standby Pool for zero-latency instantiation
    var module = try zygos.parseAndValidate(allocator, wasm_bytes);
    defer module.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const pool = try zygos.InstancePool.init(allocator, snap, &module, &linker, 4);
    defer pool.deinit();

    // Acquire a warm pre-initialized Store
    const warm_store = try pool.acquire();
    defer pool.release(warm_store) catch {};

    // Execute functions immediately from the snapshotted state
    // ...
    // ---- end README.md section 4 example ----

    // The serialized form of the empty snapshot is a snapshot record of
    // the single checkpoint format family.
    const written = stream.written();
    try std.testing.expect(written.len > 0);
    try std.testing.expectEqual(
        zygos.snapshot.FullStateCheckpoint.RecordKind.snapshot,
        try zygos.snapshot.FullStateCheckpoint.recordKind(written),
    );
}

/// A store with one live instance whose state is known: memory starts
/// with a marker and the single global holds 42. Filled in place and
/// never moved afterwards: the instance points at the fixture's module.
const WarmSource = struct {
    store: *zygos.Store,
    inst: *zygos.Instance,
    module: zygos.Module,
    linker: zygos.Linker,

    fn initInto(self: *WarmSource, allocator: std.mem.Allocator) !void {
        const store = try allocator.create(zygos.Store);
        store.* = zygos.Store.init(allocator);
        errdefer {
            store.deinit();
            allocator.destroy(store);
        }
        self.module = try zygos.parseAndValidate(allocator, wasm_bytes);
        errdefer self.module.deinit();
        self.linker = zygos.Linker.init(allocator);
        errdefer self.linker.deinit();
        const inst = try zygos.instantiate(allocator, store, &self.module, &self.linker);
        errdefer inst.deinit();

        const mem = &store.mems.items[inst.mem_addrs[0]];
        @memcpy(mem.data[0..4], &[_]u8{ 40, 0, 0, 0 });
        mem.markMemoryWrite(0, 4);
        store.globals.items[inst.global_addrs[0]].value = .{ .i32 = 42 };
        store.active_instance = inst;
        self.store = store;
        self.inst = inst;
    }

    fn deinit(self: *WarmSource, allocator: std.mem.Allocator) void {
        self.inst.deinit();
        self.module.deinit();
        self.linker.deinit();
        self.store.deinit();
        allocator.destroy(self.store);
    }
};

test "snapshot serialize/deserialize round-trips memory and globals" {
    const allocator = std.testing.allocator;

    var src: WarmSource = undefined;
    try src.initInto(allocator);
    defer src.deinit(allocator);

    const snap = try src.store.snapshot(allocator);
    defer snap.deinit();

    var stream = std.Io.Writer.Allocating.init(allocator);
    defer stream.deinit();
    try snap.serialize(&stream.writer);
    const bytes = stream.written();
    try std.testing.expect(bytes.len > 48);

    const restored = try zygos.snapshot.Snapshot.deserialize(allocator, bytes);
    defer restored.deinit();
    try std.testing.expectEqual(@as(i32, 42), restored.globals[0].i32);

    // Restoring the deserialized snapshot into a diverged instance of
    // the same module reproduces the source memory byte for byte.
    var dst: WarmSource = undefined;
    try dst.initInto(allocator);
    defer dst.deinit(allocator);
    const dst_mem = &dst.store.mems.items[dst.inst.mem_addrs[0]];
    @memset(dst_mem.data[0..8], 0xEE);
    dst_mem.markMemoryWrite(0, 8);

    try restored.restoreMemoryFromCow(dst_mem);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 40, 0, 0, 0 }, dst_mem.data[0..4]);
}

test "pool warm store starts at the snapshot state and resets on re-acquire" {
    const allocator = std.testing.allocator;

    var src: WarmSource = undefined;
    try src.initInto(allocator);
    defer src.deinit(allocator);
    const snap = try src.store.snapshot(allocator);
    defer snap.deinit();

    var module = try zygos.parseAndValidate(allocator, wasm_bytes);
    defer module.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const pool = try zygos.InstancePool.init(allocator, snap, &module, &linker, 2);
    defer pool.deinit();

    const warm = try pool.acquire();
    try std.testing.expectEqual(@as(i32, 42), warm.globals.items[0].value.i32);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 40, 0, 0, 0 }, warm.mems.items[0].data[0..4]);

    // Dirty the warm store, release it, and acquire again: the state is
    // the snapshot's again, not the dirtied one.
    warm.globals.items[0].value = .{ .i32 = -7 };
    @memset(warm.mems.items[0].data[0..4], 0xEE);
    warm.mems.items[0].markMemoryWrite(0, 4);
    try pool.release(warm);

    const warm2 = try pool.acquire();
    defer pool.release(warm2) catch {};
    try std.testing.expectEqual(@as(i32, 42), warm2.globals.items[0].value.i32);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 40, 0, 0, 0 }, warm2.mems.items[0].data[0..4]);

    // Capacity is the count given at init: with both stores checked out
    // a third acquire is refused by name.
    const warm3 = try pool.acquire();
    defer pool.release(warm3) catch {};
    try std.testing.expectError(error.PoolEmpty, pool.acquire());
}

test "snapshot of a store without an active instance is empty but valid" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const snap = try store.snapshot(allocator);
    defer snap.deinit();
    try std.testing.expectEqual(@as(usize, 0), snap.globals.len);

    var stream = std.Io.Writer.Allocating.init(allocator);
    defer stream.deinit();
    try snap.serialize(&stream.writer);

    const restored = try zygos.snapshot.Snapshot.deserialize(allocator, stream.written());
    defer restored.deinit();
    try std.testing.expectEqual(@as(usize, 0), restored.globals.len);
}

test "serialized snapshot refuses a tampered record" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    const snap = try store.snapshot(allocator);
    defer snap.deinit();

    var stream = std.Io.Writer.Allocating.init(allocator);
    defer stream.deinit();
    try snap.serialize(&stream.writer);

    const bytes = try allocator.dupe(u8, stream.written());
    defer allocator.free(bytes);
    bytes[20] ^= 0xFF;
    try std.testing.expectError(
        error.CheckpointIntegrityMismatch,
        zygos.snapshot.Snapshot.deserialize(allocator, bytes),
    );
}
