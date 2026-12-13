const std = @import("std");

/// Hardware Memory Barrier Primitives Engine:
/// Enforces strict memory ordering constraints (LoadLoad, StoreStore, LoadStore, StoreLoad)
/// across multi-threaded execution environments.
pub const MemoryBarrierEngine = struct {
    /// Inserts a full memory fence barrier (StoreLoad)
    pub fn fullFence() void {
        std.atomic.fence(.seq_cst);
    }

    /// Inserts an acquire memory barrier (LoadLoad + LoadStore)
    pub fn acquireFence() void {
        std.atomic.fence(.acquire);
    }

    /// Inserts a release memory barrier (StoreStore + LoadStore)
    pub fn releaseFence() void {
        std.atomic.fence(.release);
    }

    /// Atomic load with acquire memory ordering
    pub fn loadAcquire(comptime T: type, ptr: *const T) T {
        return @as(*const std.atomic.Value(T), @ptrCast(ptr)).load(.acquire);
    }

    /// Atomic store with release memory ordering
    pub fn storeRelease(comptime T: type, ptr: *T, val: T) void {
        @as(*std.atomic.Value(T), @ptrCast(ptr)).store(val, .release);
    }

    /// Atomic compare-and-swap with acquire/release ordering
    pub fn compareAndSwap(comptime T: type, ptr: *T, expected: T, new_val: T) bool {
        const atomic_ptr = @as(*std.atomic.Value(T), @ptrCast(ptr));
        return atomic_ptr.cmpxchgStrong(expected, new_val, .acquire, .monotonic) == null;
    }
};
