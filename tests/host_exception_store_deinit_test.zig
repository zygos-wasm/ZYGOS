//! host_exception_store_deinit_test.zig -- regression tests for
//! the release of the pending host exception message by
//! Store.deinit and Store.reset (item 337d, residue 7.3(f) of
//! unit U1).
//!
//! zygos_set_host_exception allocates the message with a sentinel
//! byte past its length, through the allocator of the store it
//! was handed (or the default allocator when handed none), and
//! records that allocator next to the channel. The channel is
//! threadlocal, so a store torn down on the thread releases a
//! message that is still pending -- and a delivered message stays
//! pending too, because materialization never consumes it (the
//! embedder reads it after the invoke). These tests pin the
//! release against a checking allocator:
//!   - deinit and reset free a pending message whose allocation
//!     is one byte longer than the stored slice;
//!   - a message recorded under a different allocator than the
//!     torn-down store's is released through its own allocator;
//!   - the fallback message (a static literal, recorded with no
//!     allocator) is never freed.

const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;

fn pendingMessageLen(store: *zygos.Store) usize {
    var len: usize = 0;
    _ = zygos.ffi.zygos_get_host_exception(store, &len);
    return len;
}

test "store deinit releases a pending host exception message" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    zygos.ffi.zygos_set_host_exception(&store, "pending host failure");
    try std.testing.expectEqual(@as(usize, 20), pendingMessageLen(&store));
    store.deinit();
    try std.testing.expectEqual(@as(usize, 0), pendingMessageLen(&store));
}

test "store reset releases a pending host exception message" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();
    zygos.ffi.zygos_set_host_exception(&store, "pending host failure");
    try std.testing.expectEqual(@as(usize, 20), pendingMessageLen(&store));
    store.reset();
    try std.testing.expectEqual(@as(usize, 0), pendingMessageLen(&store));
}

test "store deinit releases a message recorded under another allocator" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    // No store handed to the setter: the message is allocated by
    // the default allocator and recorded under it, not under the
    // allocator of the store torn down below.
    zygos.ffi.zygos_set_host_exception(null, "pending host failure");
    try std.testing.expectEqual(@as(usize, 20), pendingMessageLen(&store));
    store.deinit();
    try std.testing.expectEqual(@as(usize, 0), pendingMessageLen(&store));
}

test "store deinit does not free the fallback exception message" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    zygos.ffi.zygos_set_host_exception(&store, null);
    try std.testing.expect(pendingMessageLen(&store) > 0);
    store.deinit();
    try std.testing.expectEqual(@as(usize, 0), pendingMessageLen(&store));
}
