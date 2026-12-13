const std = @import("std");
const BlockingMutex = @import("../module.zig").BlockingMutex;

/// WASM 3.0 Weak Reference
/// Non-retaining reference that does not prevent object collection by the Garbage Collector.
pub const WeakRef = struct {
    target_id_raw: std.atomic.Value(usize),
    is_valid: std.atomic.Value(bool),

    pub fn init(id: usize) WeakRef {
        return .{
            .target_id_raw = std.atomic.Value(usize).init(id),
            .is_valid = std.atomic.Value(bool).init(true),
        };
    }

    pub fn deref(self: *const WeakRef) ?usize {
        if (!self.is_valid.load(.acquire)) return null;
        const tid = self.target_id_raw.load(.acquire);
        if (!self.is_valid.load(.acquire)) return null;
        return tid;
    }

    pub fn invalidate(self: *WeakRef) void {
        self.is_valid.store(false, .seq_cst);
    }
};

/// Thread-safe registry tracking all active weak references in the GC Store
pub const WeakRefRegistry = struct {
    refs: std.ArrayListUnmanaged(*WeakRef) = .empty,
    allocator: std.mem.Allocator,
    total_swept: usize = 0,
    mutex: BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator) WeakRefRegistry {
        return .{
            .refs = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *WeakRefRegistry) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.refs.deinit(self.allocator);
    }

    pub fn register(self: *WeakRefRegistry, weak_ref: *WeakRef) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.refs.items) |existing| {
            if (existing == weak_ref) return;
        }
        try self.refs.append(self.allocator, weak_ref);
    }

    pub fn unregister(self: *WeakRefRegistry, weak_ref: *WeakRef) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.refs.items, 0..) |existing, i| {
            if (existing == weak_ref) {
                _ = self.refs.swapRemove(i);
                return true;
            }
        }
        return false;
    }

    /// Updates or nullifies weak references whose target objects were collected by GC
    pub fn sweepDeadWeakRefs(self: *WeakRefRegistry, is_marked_fn: *const fn (id: usize) bool) void {
        const Adapter = struct {
            fn check(f: *const fn (id: usize) bool, id: usize) bool {
                return f(id);
            }
        };
        self.sweepWithContext(is_marked_fn, Adapter.check);
    }

    /// Thread-safe sweep accepting a context pointer for GC heap liveness checks
    pub fn sweepWithContext(
        self: *WeakRefRegistry,
        ctx: anytype,
        comptime is_alive_fn: fn (@TypeOf(ctx), usize) bool,
    ) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var i: usize = 0;
        while (i < self.refs.items.len) {
            const wref = self.refs.items[i];
            if (wref.deref()) |id| {
                if (!is_alive_fn(ctx, id)) {
                    wref.invalidate();
                    self.total_swept += 1;
                    _ = self.refs.swapRemove(i);
                    continue;
                }
                i += 1;
            } else {
                // Remove already-invalidated weak references from the active registry
                _ = self.refs.swapRemove(i);
            }
        }
    }

    /// Returns current number of active weak references in registry
    pub fn countActive(self: *WeakRefRegistry) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.refs.items.len;
    }
};

test "WeakRef: basic lifecycle, unregister, and sweep" {
    const allocator = std.testing.allocator;
    var registry = WeakRefRegistry.init(allocator);
    defer registry.deinit();

    var ref1 = WeakRef.init(100);
    var ref2 = WeakRef.init(200);
    try registry.register(&ref1);
    try registry.register(&ref2);
    try std.testing.expectEqual(@as(usize, 2), registry.countActive());

    try std.testing.expectEqual(@as(?usize, 100), ref1.deref());

    const is_marked_dummy = struct {
        fn check(id: usize) bool {
            return id != 100;
        }
    }.check;

    ref2.invalidate();
    registry.sweepDeadWeakRefs(is_marked_dummy);
    try std.testing.expectEqual(@as(?usize, null), ref1.deref());
    try std.testing.expectEqual(@as(usize, 0), registry.countActive());

    var ref3 = WeakRef.init(300);
    try registry.register(&ref3);
    try std.testing.expect(registry.unregister(&ref3));
    try std.testing.expect(!registry.unregister(&ref3));
}
