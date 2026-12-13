const std = @import("std");

/// Maximum traversal depth for the Bacon & Rajan cycle collection algorithm.
/// Graphs deeper than this bound are handled conservatively (retained as black)
/// to bound memory and prevent unbounded traversal.
const MAX_TRAVERSAL_DEPTH: usize = 8192;

/// Cross-Boundary Cycle Collector (Bacon & Rajan Algorithm)
/// Detects and reclaims cyclic reference structures crossing Host (C++/Zig) and Wasm Guest boundaries.
pub const NodeColor = enum {
    black, // In use / marked live
    white, // Garbage candidate / confirmed garbage
    grey, // Under cycle investigation
    purple, // Potential cycle root
};

pub const CycleNode = struct {
    id: usize,
    rc: u32,
    color: NodeColor = .black,
    buffered: bool = false,
    retained_by_ext: bool = false,
    children: std.ArrayList(usize) = .empty,

    pub fn init(id: usize, rc: u32) CycleNode {
        return .{
            .id = id,
            .rc = rc,
            .color = .black,
            .buffered = false,
            .retained_by_ext = false,
            .children = .empty,
        };
    }

    pub fn deinit(self: *CycleNode, allocator: std.mem.Allocator) void {
        self.children.deinit(allocator);
    }
};

pub const CrossBoundaryCycleCollector = struct {
    nodes: std.AutoHashMap(usize, CycleNode),
    roots: std.ArrayList(usize),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) CrossBoundaryCycleCollector {
        return .{
            .nodes = std.AutoHashMap(usize, CycleNode).init(allocator),
            .roots = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *CrossBoundaryCycleCollector) void {
        var it = self.nodes.valueIterator();
        while (it.next()) |node| {
            node.deinit(self.allocator);
        }
        self.nodes.deinit();
        self.roots.deinit(self.allocator);
    }

    pub fn addNode(self: *CrossBoundaryCycleCollector, id: usize) !void {
        if (self.nodes.contains(id)) return;
        try self.nodes.put(id, CycleNode.init(id, 1));
    }

    pub fn retain(self: *CrossBoundaryCycleCollector, id: usize) void {
        if (self.nodes.getPtr(id)) |node| {
            node.rc +|= 1;
            node.color = .black;
        }
    }

    pub fn addEdge(self: *CrossBoundaryCycleCollector, from_id: usize, to_id: usize) !void {
        const from_node = self.nodes.getPtr(from_id) orelse return error.NodeNotFound;
        const to_node = self.nodes.getPtr(to_id) orelse return error.NodeNotFound;
        try from_node.children.append(self.allocator, to_id);
        to_node.rc +|= 1;
        to_node.color = .black;
    }

    pub fn removeEdge(self: *CrossBoundaryCycleCollector, from_id: usize, to_id: usize) !void {
        const from_node = self.nodes.getPtr(from_id) orelse return error.NodeNotFound;
        for (from_node.children.items, 0..) |cid, idx| {
            if (cid == to_id) {
                _ = from_node.children.swapRemove(idx);
                try self.release(to_id);
                return;
            }
        }
    }

    pub fn release(self: *CrossBoundaryCycleCollector, id: usize) !void {
        if (self.nodes.getPtr(id)) |node| {
            if (node.rc > 0) node.rc -= 1;
            if (node.rc == 0) {
                try self.reclaimAcyclicZero(id);
            } else {
                try self.markPossibleCycleRoot(id);
            }
        }
    }

    fn reclaimAcyclicZero(self: *CrossBoundaryCycleCollector, root_id: usize) !void {
        var queue: std.ArrayList(usize) = .empty;
        defer queue.deinit(self.allocator);
        try queue.append(self.allocator, root_id);

        while (queue.items.len > 0) {
            const id = queue.pop().?;
            const node = self.nodes.getPtr(id) orelse continue;
            if (node.rc != 0) continue;

            var children = node.children;
            node.children = .empty;
            defer children.deinit(self.allocator);

            _ = self.nodes.remove(id);
            for (children.items) |child_id| {
                if (self.nodes.getPtr(child_id)) |child| {
                    if (child.rc > 0) child.rc -= 1;
                    if (child.rc == 0) {
                        queue.append(self.allocator, child_id) catch {
                            self.markPossibleCycleRoot(child_id) catch {};
                        };
                    } else {
                        self.markPossibleCycleRoot(child_id) catch {};
                    }
                }
            }
        }
    }

    /// Marks a potential cycle root node for investigation
    pub fn markPossibleCycleRoot(self: *CrossBoundaryCycleCollector, id: usize) !void {
        if (self.nodes.getPtr(id)) |node| {
            if (node.color != .purple) {
                node.color = .purple;
                if (!node.buffered) {
                    node.buffered = true;
                    try self.roots.append(self.allocator, id);
                }
            }
        }
    }

    /// Executes the 3-pass Bacon & Rajan cycle collection algorithm:
    /// 1) markRoots -> 2) scanRoots -> 3) collectRoots
    pub fn collectCycles(self: *CrossBoundaryCycleCollector, on_free_fn: ?*const fn (id: usize) void) usize {
        const Adapter = struct {
            fn onFree(cb: ?*const fn (id: usize) void, id: usize) void {
                if (cb) |f| f(id);
            }
        };
        return self.collectCyclesWithContext(on_free_fn, null, Adapter.onFree);
    }

    /// Executes 3-pass Bacon & Rajan cycle collection with a caller context pointer,
    /// an optional external-liveness predicate, and a contextual reclamation callback.
    pub fn collectCyclesWithContext(
        self: *CrossBoundaryCycleCollector,
        ctx: anytype,
        comptime is_externally_live_fn: ?fn (@TypeOf(ctx), usize) bool,
        comptime on_free_fn: ?fn (@TypeOf(ctx), usize) void,
    ) usize {
        self.markRoots();
        self.scanRootsWithContext(ctx, is_externally_live_fn);
        return self.collectRootsWithContext(ctx, on_free_fn);
    }

    fn markRoots(self: *CrossBoundaryCycleCollector) void {
        var i: usize = 0;
        while (i < self.roots.items.len) {
            const root_id = self.roots.items[i];
            if (self.nodes.getPtr(root_id)) |node| {
                if (node.color == .purple) {
                    self.markGrey(root_id);
                    i += 1;
                    continue;
                }
                node.buffered = false;
                if (node.color == .black and node.rc == 0) {
                    var children = node.children;
                    node.children = .empty;
                    children.deinit(self.allocator);
                    _ = self.nodes.remove(root_id);
                }
            }
            _ = self.roots.swapRemove(i);
        }
    }

    fn scanRootsWithContext(
        self: *CrossBoundaryCycleCollector,
        ctx: anytype,
        comptime is_externally_live_fn: ?fn (@TypeOf(ctx), usize) bool,
    ) void {
        for (self.roots.items) |root_id| {
            self.scanWithContext(root_id, ctx, is_externally_live_fn);
        }
    }

    fn collectRootsWithContext(
        self: *CrossBoundaryCycleCollector,
        ctx: anytype,
        comptime on_free_fn: ?fn (@TypeOf(ctx), usize) void,
    ) usize {
        var freed_cycles: usize = 0;
        var next_roots: std.ArrayList(usize) = .empty;
        for (self.roots.items) |root_id| {
            if (self.nodes.getPtr(root_id)) |node| {
                node.buffered = false;
                if (node.color == .white) {
                    node.retained_by_ext = false;
                    freed_cycles += self.collectWhiteWithContext(root_id, ctx, on_free_fn);
                } else if (node.retained_by_ext) {
                    node.retained_by_ext = false;
                    node.color = .purple;
                    node.buffered = true;
                    next_roots.append(self.allocator, root_id) catch {
                        node.buffered = false;
                    };
                }
            }
        }
        self.roots.deinit(self.allocator);
        self.roots = next_roots;
        return freed_cycles;
    }

    fn markGrey(self: *CrossBoundaryCycleCollector, start_id: usize) void {
        const Frame = struct { id: usize, depth: usize };
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(self.allocator);

        if (self.nodes.getPtr(start_id)) |start_node| {
            if (start_node.color == .grey) return;
            start_node.color = .grey;
        } else return;

        stack.append(self.allocator, .{ .id = start_id, .depth = 0 }) catch {
            if (self.nodes.getPtr(start_id)) |n| n.color = .black;
            return;
        };

        while (stack.items.len > 0) {
            const frame = stack.pop().?;
            const node = self.nodes.getPtr(frame.id) orelse continue;
            if (frame.depth >= MAX_TRAVERSAL_DEPTH) continue;

            for (node.children.items) |child_id| {
                if (self.nodes.getPtr(child_id)) |child| {
                    if (child.rc > 0) child.rc -= 1;
                    if (child.color != .grey) {
                        if (frame.depth + 1 >= MAX_TRAVERSAL_DEPTH) {
                            // Restore rc and retain conservatively at depth bound
                            child.rc +|= 1;
                            child.color = .black;
                            continue;
                        }
                        child.color = .grey;
                        stack.append(self.allocator, .{ .id = child_id, .depth = frame.depth + 1 }) catch {
                            child.rc +|= 1;
                            child.color = .black;
                        };
                    }
                }
            }
        }
    }

    fn scanWithContext(
        self: *CrossBoundaryCycleCollector,
        start_id: usize,
        ctx: anytype,
        comptime is_externally_live_fn: ?fn (@TypeOf(ctx), usize) bool,
    ) void {
        const Frame = struct { id: usize, depth: usize };
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(self.allocator);

        stack.append(self.allocator, .{ .id = start_id, .depth = 0 }) catch return;

        while (stack.items.len > 0) {
            const frame = stack.pop().?;
            if (frame.depth >= MAX_TRAVERSAL_DEPTH) continue;
            const node = self.nodes.getPtr(frame.id) orelse continue;
            if (node.color == .grey) {
                const ext_live = if (is_externally_live_fn) |live_fn| live_fn(ctx, frame.id) else false;
                if (node.rc > 0 or ext_live) {
                    node.retained_by_ext = (node.rc == 0 and ext_live);
                    self.scanBlack(frame.id);
                } else {
                    node.retained_by_ext = false;
                    node.color = .white;
                    for (node.children.items) |child_id| {
                        stack.append(self.allocator, .{ .id = child_id, .depth = frame.depth + 1 }) catch {
                            self.scanBlack(child_id);
                        };
                    }
                }
            }
        }
    }

    fn scanBlack(self: *CrossBoundaryCycleCollector, start_id: usize) void {
        var stack: std.ArrayList(usize) = .empty;
        defer stack.deinit(self.allocator);

        if (self.nodes.getPtr(start_id)) |start_node| {
            start_node.color = .black;
        } else return;

        stack.append(self.allocator, start_id) catch return;

        while (stack.items.len > 0) {
            const id = stack.pop().?;
            const node = self.nodes.getPtr(id) orelse continue;
            for (node.children.items) |child_id| {
                if (self.nodes.getPtr(child_id)) |child| {
                    child.rc +|= 1;
                    if (child.color != .black) {
                        child.color = .black;
                        stack.append(self.allocator, child_id) catch {};
                    }
                }
            }
        }
    }

    fn collectWhiteWithContext(
        self: *CrossBoundaryCycleCollector,
        start_id: usize,
        ctx: anytype,
        comptime on_free_fn: ?fn (@TypeOf(ctx), usize) void,
    ) usize {
        var stack: std.ArrayList(usize) = .empty;
        defer stack.deinit(self.allocator);

        stack.append(self.allocator, start_id) catch return 0;

        var freed: usize = 0;
        while (stack.items.len > 0) {
            const id = stack.pop().?;
            const node = self.nodes.getPtr(id) orelse continue;
            if (node.color != .white or node.buffered) continue;

            // Transfer children ownership before removing node to prevent OOM data loss
            var children = node.children;
            node.children = .empty;

            if (stack.ensureUnusedCapacity(self.allocator, children.items.len)) |_| {
                for (children.items) |child_id| {
                    stack.appendAssumeCapacity(child_id);
                }
                children.deinit(self.allocator);
                _ = self.nodes.remove(id);
                freed += 1;
                if (on_free_fn) |f| {
                    f(ctx, id);
                }
            } else |_| {
                // On OOM, restore node as live conservative black rather than leaking partial children
                node.children = children;
                node.color = .black;
            }
        }
        return freed;
    }
};

test "CrossBoundaryCycleCollector: 3-pass Bacon-Rajan cycle reclamation and live retention" {
    const allocator = std.testing.allocator;
    var cc = CrossBoundaryCycleCollector.init(allocator);
    defer cc.deinit();

    // Shared entangled cycle: 1 <-> 2 and external live ref to 3 -> 4 <-> 3
    try cc.addNode(1);
    try cc.addNode(2);
    try cc.addEdge(1, 2);
    try cc.addEdge(2, 1);

    try cc.addNode(3);
    try cc.addNode(4);
    try cc.addEdge(3, 4);
    try cc.addEdge(4, 3);

    // Release external refs on 1 and 2 (still rc=1 each from cycle); release 4 only (3 remains externally retained)
    try cc.release(1);
    try cc.release(2);
    try cc.release(4);

    const freed = cc.collectCycles(null);
    try std.testing.expectEqual(@as(usize, 2), freed);
    try std.testing.expect(!cc.nodes.contains(1));
    try std.testing.expect(!cc.nodes.contains(2));
    try std.testing.expect(cc.nodes.contains(3));
    try std.testing.expect(cc.nodes.contains(4));

    try cc.removeEdge(3, 4);
    try cc.release(3);
    _ = cc.collectCycles(null);
    try std.testing.expectEqual(@as(usize, 0), cc.nodes.count());
}
