//! gc_fase1_regression_test.zig — Regression tests for the GC Phase 1
//! correction: SafepointManager distinct-thread counting (deadlock fix) and
//! store-held GC roots (globals, table elements, pinned JIT references).
//!
//! The embedded modules are hand-assembled probes, generated and verified by
//! decode-back against the spec (generator and corpus preserved in the
//! builder workspace: correcao-gc-fase1/gen_probes.py). The global probe's
//! concrete twin (global typed (ref null $0)) is also validated and run by
//! wasmtime 46.0.1; this runtime's validator rejects that twin, so the probe
//! below uses the abstract (ref null struct) global form. Each module traps
//! (unreachable) if the behavior it checks is wrong, so a passing invoke is
//! the assertion.

const std = @import("std");
const zygos = @import("zygos");

// _start calls $alloc once; $alloc allocates 150 structs (nursery capacity
// is 100), so a collection fires while a nested execute is active.
const PROBE_DEADLOCK = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x5f, 0x01, 0x7f, 0x01, 0x60, 0x00, 0x00, 0x03, 0x03, 0x02, 0x01, 0x01, 0x07, 0x0a, 0x01, 0x06, 0x5f, 0x73, 0x74, 0x61, 0x72, 0x74, 0x00, 0x00, 0x0a, 0x21, 0x02, 0x04, 0x00, 0x10, 0x01, 0x0b, 0x1a, 0x01, 0x01, 0x7f, 0x03, 0x40, 0x41, 0x07, 0xfb, 0x00, 0x00, 0x1a, 0x20, 0x00, 0x41, 0x01, 0x6a, 0x22, 0x00, 0x41, 0x96, 0x01, 0x48, 0x0d, 0x00, 0x0b, 0x0b };

// Stores a struct (field 42) into a mutable global, allocates 150 garbage
// structs to force collections, then reads the global back and traps unless
// the field is still 42.
const PROBE_GLOBAL = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x5f, 0x01, 0x7f, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02, 0x01, 0x01, 0x06, 0x07, 0x01, 0x63, 0x6b, 0x01, 0xd0, 0x6b, 0x0b, 0x07, 0x0a, 0x01, 0x06, 0x5f, 0x73, 0x74, 0x61, 0x72, 0x74, 0x00, 0x00, 0x0a, 0x30, 0x01, 0x2e, 0x01, 0x01, 0x7f, 0x41, 0x2a, 0xfb, 0x00, 0x00, 0x24, 0x00, 0x03, 0x40, 0x41, 0x07, 0xfb, 0x00, 0x00, 0x1a, 0x20, 0x00, 0x41, 0x01, 0x6a, 0x22, 0x00, 0x41, 0x96, 0x01, 0x48, 0x0d, 0x00, 0x0b, 0x23, 0x00, 0xfb, 0x02, 0x00, 0x00, 0x41, 0x2a, 0x47, 0x04, 0x40, 0x00, 0x0b, 0x0b };

// Inline allocation pressure (150 structs) forces a collection, then a
// call_indirect through a funcref table must still return the callee's
// value; the module traps otherwise.
const PROBE_TABLE_GUARD = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x0c, 0x03, 0x5f, 0x01, 0x7f, 0x01, 0x60, 0x00, 0x00, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x03, 0x02, 0x01, 0x02, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x07, 0x0a, 0x01, 0x06, 0x5f, 0x73, 0x74, 0x61, 0x72, 0x74, 0x00, 0x00, 0x09, 0x07, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x01, 0x01, 0x0a, 0x2d, 0x02, 0x26, 0x01, 0x01, 0x7f, 0x03, 0x40, 0x41, 0x07, 0xfb, 0x00, 0x00, 0x1a, 0x20, 0x00, 0x41, 0x01, 0x6a, 0x22, 0x00, 0x41, 0x96, 0x01, 0x48, 0x0d, 0x00, 0x0b, 0x41, 0x00, 0x11, 0x02, 0x00, 0x41, 0x07, 0x47, 0x04, 0x40, 0x00, 0x0b, 0x0b, 0x04, 0x00, 0x41, 0x07, 0x0b };

fn runStart(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var mod = try zygos.parse(allocator, bytes);
    defer mod.deinit();
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;
    var out: [1]zygos.Value = undefined;
    try inst.invokeFunctionIdx(0, &.{}, &out);
}

test "GC Phase 1 - SafepointManager counts distinct threads, not nested registrations" {
    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    const mgr = &store.safepoint_mgr;

    // Three nested registrations on THIS thread count as one thread. Before
    // the fix each registration incremented the count, and beginSafepoint
    // waited for polls the blocked parent execute could never make.
    mgr.registerThread();
    mgr.registerThread();
    mgr.registerThread();
    try std.testing.expectEqual(@as(u32, 1), mgr.active_threads.load(.acquire));
    mgr.unregisterThread();
    mgr.unregisterThread();
    try std.testing.expectEqual(@as(u32, 1), mgr.active_threads.load(.acquire));
    mgr.unregisterThread();
    try std.testing.expectEqual(@as(u32, 0), mgr.active_threads.load(.acquire));

    // An unbalanced unregister must not underflow the count.
    mgr.unregisterThread();
    try std.testing.expectEqual(@as(u32, 0), mgr.active_threads.load(.acquire));
}

test "GC Phase 1 - SafepointManager still counts genuinely distinct threads" {
    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    const mgr = &store.safepoint_mgr;

    const Ctx = struct {
        store: *zygos.vm.Store,
        registered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(ctx: *@This()) void {
            ctx.store.safepoint_mgr.registerThread();
            ctx.registered.store(true, .release);
            while (!ctx.release.load(.acquire)) {
                std.atomic.spinLoopHint();
            }
            ctx.store.safepoint_mgr.unregisterThread();
        }
    };
    var ctx = Ctx{ .store = &store };
    const worker = try std.Thread.spawn(.{}, Ctx.run, .{&ctx});
    while (!ctx.registered.load(.acquire)) {
        std.atomic.spinLoopHint();
    }
    // The worker is one distinct registered thread.
    try std.testing.expectEqual(@as(u32, 1), mgr.active_threads.load(.acquire));
    // Registering the main thread as well makes two.
    mgr.registerThread();
    try std.testing.expectEqual(@as(u32, 2), mgr.active_threads.load(.acquire));
    mgr.unregisterThread();
    ctx.release.store(true, .release);
    worker.join();
    try std.testing.expectEqual(@as(u32, 0), mgr.active_threads.load(.acquire));
}

test "GC Phase 1 - collection under a nested call completes (safepoint deadlock regression)" {
    // Before the fix this invoke never returned: the collection triggered by
    // the nursery's 100-allocation threshold deadlocked in beginSafepoint
    // because the nested execute had registered the same thread twice.
    try runStart(std.testing.allocator, &PROBE_DEADLOCK);
}

test "GC Phase 1 - object held only by a mutable global survives collection" {
    // Before the fix the object was swept (globals were not roots) and the
    // read-back trapped with NullPointerDereference.
    try runStart(std.testing.allocator, &PROBE_GLOBAL);
}

test "GC Phase 1 - appendStoreRoots surfaces globals as GC roots" {
    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var fields = [_]zygos.Value{.{ .i32 = 42 }};
    const kept_id = try store.gc_heap.allocStruct(0, &fields);
    const lost_id = try store.gc_heap.allocStruct(0, &fields);
    try store.globals.append(allocator, .init(.{ .structref = @ptrFromInt(kept_id) }, true));

    var roots: std.ArrayList(zygos.Value) = .empty;
    defer roots.deinit(allocator);
    try store.appendStoreRoots(&roots, allocator);
    try std.testing.expectEqual(@as(usize, 1), roots.items.len);

    try store.gc_heap.collectGarbage(roots.items);

    // The global-held object survives with its content intact; the object
    // referenced from nowhere is reclaimed.
    const got = try store.gc_heap.getStruct(kept_id);
    try std.testing.expectEqual(@as(i32, 42), got.fields[0].i32);
    try std.testing.expectError(error.NullPointerDereference, store.gc_heap.getStruct(lost_id));
}

test "GC Phase 1 - funcref table and call_indirect keep working across a collection" {
    // Guard test: table elements are index-typed in this runtime (funcref /
    // externref handles), so this does not prove heap-object survival
    // through a table -- it proves the table path is intact with the new
    // store root scan running during the forced collection.
    try runStart(std.testing.allocator, &PROBE_TABLE_GUARD);
}
