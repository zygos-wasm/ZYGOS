const std = @import("std");
const BlockingMutex = @import("../module.zig").BlockingMutex;

/// Tri-Color Marking States for Concurrent Garbage Collection
pub const Color = enum(u8) {
    white = 0,
    grey = 1,
    black = 2,
};

/// Managed GC Node Header for Concurrent Heap Tracking
pub const GcNode = struct {
    color: Color = .white,
    size: usize = 0,
    next: ?*GcNode = null,
    marked: bool = false,
    references: std.ArrayListUnmanaged(*GcNode) = .empty,

    pub fn addReference(self: *GcNode, allocator: std.mem.Allocator, child: *GcNode) !void {
        for (self.references.items) |existing| {
            if (existing == child) return;
        }
        try self.references.append(allocator, child);
    }

    pub fn deinit(self: *GcNode, allocator: std.mem.Allocator) void {
        self.references.deinit(allocator);
    }
};

/// Concurrent Tri-Color Mark-Sweep Collector with Steele-Dijkstra Write Barrier
pub const TriColorCollector = struct {
    allocator: std.mem.Allocator,
    head: ?*GcNode = null,
    grey_stack: std.ArrayList(*GcNode),
    mutex: BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator) TriColorCollector {
        return .{
            .allocator = allocator,
            .head = null,
            .grey_stack = .empty,
            .mutex = .{},
        };
    }

    pub fn deinit(self: *TriColorCollector) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.grey_stack.deinit(self.allocator);
        var curr = self.head;
        while (curr) |node| {
            const next = node.next;
            node.deinit(self.allocator);
            const raw_slice = @as([*]align(@alignOf(GcNode)) u8, @ptrCast(@alignCast(node)))[0 .. @sizeOf(GcNode) + node.size];
            self.allocator.free(raw_slice);
            curr = next;
        }
        self.head = null;
    }

    pub fn allocNode(self: *TriColorCollector, payload_size: usize) !*GcNode {
        const total_size = std.math.add(usize, @sizeOf(GcNode), payload_size) catch return error.OutOfMemory;
        self.mutex.lock();
        defer self.mutex.unlock();

        const mem = try self.allocator.alignedAlloc(u8, .fromByteUnits(@alignOf(GcNode)), total_size);
        const node: *GcNode = @ptrCast(@alignCast(mem.ptr));
        node.* = .{
            .color = .white,
            .size = payload_size,
            .next = self.head,
            .marked = false,
            .references = .empty,
        };
        self.head = node;
        return node;
    }

    /// Steele-Dijkstra write barrier: when a black object acquires a reference to a white object,
    /// shade the target object to grey to preserve the strong tri-color invariant.
    pub fn writeBarrier(self: *TriColorCollector, source: *GcNode, target: *GcNode) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        try source.addReference(self.allocator, target);

        if (source.color == .black and target.color == .white) {
            target.color = .grey;
            target.marked = true;
            try self.grey_stack.append(self.allocator, target);
        }
    }

    fn drainGreyStackLocked(self: *TriColorCollector) !void {
        while (self.grey_stack.items.len > 0) {
            const node = self.grey_stack.pop().?;
            node.color = .black;
            node.marked = true;

            for (node.references.items) |child| {
                if (child.color == .white) {
                    child.color = .grey;
                    child.marked = true;
                    try self.grey_stack.append(self.allocator, child);
                }
            }
        }
    }

    fn seedRootsLocked(self: *TriColorCollector, roots: []const *GcNode) !void {
        for (roots) |root| {
            if (root.color == .white) {
                root.color = .grey;
                root.marked = true;
                try self.grey_stack.append(self.allocator, root);
            } else {
                root.marked = true;
            }
        }
    }

    /// Begins incremental marking by shading root nodes grey without draining the worklist.
    pub fn beginConcurrentMark(self: *TriColorCollector, roots: []const *GcNode) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.seedRootsLocked(roots);
    }

    /// Processes up to `budget` grey nodes incrementally; returns true when the grey stack is empty.
    pub fn stepConcurrentMark(self: *TriColorCollector, budget: usize) !bool {
        self.mutex.lock();
        defer self.mutex.unlock();

        var steps: usize = 0;
        while (steps < budget and self.grey_stack.items.len > 0) : (steps += 1) {
            const node = self.grey_stack.pop().?;
            node.color = .black;
            node.marked = true;

            for (node.references.items) |child| {
                if (child.color == .white) {
                    child.color = .grey;
                    child.marked = true;
                    try self.grey_stack.append(self.allocator, child);
                }
            }
        }
        return self.grey_stack.items.len == 0;
    }

    /// Concurrent marking phase: traverse roots and drain grey stack
    pub fn markConcurrent(self: *TriColorCollector, roots: []const *GcNode) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        try self.seedRootsLocked(roots);
        try self.drainGreyStackLocked();
    }

    /// STW Remark phase: re-processes any grey objects produced by write barriers during concurrent mark
    pub fn remark(self: *TriColorCollector, roots: []const *GcNode) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        try self.seedRootsLocked(roots);

        var curr = self.head;
        while (curr) |node| {
            if (node.color == .grey) {
                node.marked = true;
                try self.grey_stack.append(self.allocator, node);
            }
            curr = node.next;
        }

        try self.drainGreyStackLocked();
    }

    /// Concurrent sweep phase: reclaim unreferenced white nodes
    pub fn sweepConcurrent(self: *TriColorCollector) usize {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.drainGreyStackLocked() catch {};

        var freed_bytes: usize = 0;
        var prev: ?*GcNode = null;
        var curr = self.head;

        while (curr) |node| {
            const next = node.next;
            if (node.color == .white and !node.marked) {
                if (prev) |p| {
                    p.next = next;
                } else {
                    self.head = next;
                }
                freed_bytes += node.size;
                node.deinit(self.allocator);
                const raw_slice = @as([*]align(@alignOf(GcNode)) u8, @ptrCast(@alignCast(node)))[0 .. @sizeOf(GcNode) + node.size];
                self.allocator.free(raw_slice);
            } else {
                node.color = .white;
                node.marked = false;
                prev = node;
            }
            curr = next;
        }

        return freed_bytes;
    }
};

test "TriColorCollector: reference deduplication, alignment, and remark" {
    const allocator = std.testing.allocator;
    var collector = TriColorCollector.init(allocator);
    defer collector.deinit();

    const a = try collector.allocNode(24);
    const b = try collector.allocNode(24);
    const c = try collector.allocNode(32);

    try a.addReference(allocator, b);
    try a.addReference(allocator, b);
    try std.testing.expectEqual(@as(usize, 1), a.references.items.len);

    try collector.markConcurrent(&.{a});
    try collector.writeBarrier(a, c);
    try collector.remark(&.{a});
    try std.testing.expectEqual(Color.black, c.color);
    try std.testing.expect(c.marked);

    const freed = collector.sweepConcurrent();
    try std.testing.expectEqual(@as(usize, 0), freed);
}
