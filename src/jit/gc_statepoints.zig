const std = @import("std");

pub const LocationKind = enum {
    register,
    stack_slot,
};

pub const GcRootLocation = struct {
    kind: LocationKind,
    index: u32, // Register index or stack slot offset
};

/// JIT GC Statepoint safepoint entry
pub const GcStatepoint = struct {
    id: u64,
    code_offset: usize,
    allocator: std.mem.Allocator,
    gc_roots: std.ArrayListUnmanaged(GcRootLocation) = .empty,

    pub fn init(allocator: std.mem.Allocator, id: u64, code_offset: usize) GcStatepoint {
        return .{
            .id = id,
            .code_offset = code_offset,
            .allocator = allocator,
            .gc_roots = .empty,
        };
    }

    pub fn deinit(self: *GcStatepoint) void {
        self.gc_roots.deinit(self.allocator);
    }

    pub fn addRoot(self: *GcStatepoint, loc: GcRootLocation) !void {
        try self.gc_roots.append(self.allocator, loc);
    }

    pub fn countRoots(self: *const GcStatepoint) usize {
        return self.gc_roots.items.len;
    }
};

pub const GcStatepointTable = struct {
    statepoints: std.ArrayListUnmanaged(GcStatepoint) = .empty,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) GcStatepointTable {
        return .{
            .statepoints = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *GcStatepointTable) void {
        for (self.statepoints.items) |*sp| {
            sp.deinit();
        }
        self.statepoints.deinit(self.allocator);
    }

    pub fn recordStatepoint(self: *GcStatepointTable, id: u64, offset: usize) !*GcStatepoint {
        try self.statepoints.append(self.allocator, GcStatepoint.init(self.allocator, id, offset));
        return &self.statepoints.items[self.statepoints.items.len - 1];
    }

    pub fn findStatepoint(self: *const GcStatepointTable, code_offset: usize) ?*const GcStatepoint {
        for (self.statepoints.items) |*sp| {
            if (sp.code_offset == code_offset) return sp;
        }
        return null;
    }

    pub fn findStatepointById(self: *const GcStatepointTable, id: u64) ?*const GcStatepoint {
        for (self.statepoints.items) |*sp| {
            if (sp.id == id) return sp;
        }
        return null;
    }

    /// Removes the statepoint with the given id, releasing its root
    /// list. Returns true when an entry was removed. Used when
    /// optimized code replaces a function's baseline code: the
    /// baseline's sites leave the table so it never describes code
    /// that no longer runs.
    pub fn removeStatepointById(self: *GcStatepointTable, id: u64) bool {
        for (self.statepoints.items, 0..) |*sp, i| {
            if (sp.id == id) {
                sp.deinit();
                _ = self.statepoints.orderedRemove(i);
                return true;
            }
        }
        return false;
    }
};

/// One statepoint site emitted inside a compiled function: the id the
/// generated code publishes at the site, and the site's offset relative
/// to the start of the function's generated code. `roots` carries the
/// site's own root locations when the compiler computed them per site
/// (the optimized tiers do; see gc_liveness.zig). The empty default
/// means the site registers with the function's shared root list.
pub const GcStatepointSite = struct {
    id: u64,
    code_offset: u32,
    roots: []const GcRootLocation = &.{},
};

/// Frees a slice of statepoint sites together with the per-site root
/// lists the sites own. A site with the empty default roots owns
/// nothing.
pub fn freeSites(allocator: std.mem.Allocator, sites: []const GcStatepointSite) void {
    for (sites) |site| {
        if (site.roots.len > 0) allocator.free(site.roots);
    }
    if (sites.len > 0) allocator.free(sites);
}

/// One published JIT frame in a frame chain: the statepoint site the
/// frame is suspended at (an allocation site for the innermost frame,
/// a call site for suspended callers) and the frame's rbp. Generated
/// code pushes these onto the JitContext publication stack; the
/// collector walks the whole chain (GC Phase 3.1). The layout is part
/// of the contract with generated code, hence extern.
pub const GcFrameSlot = extern struct {
    statepoint_id: u64 = 0,
    frame_ptr: u64 = 0,
};

var next_statepoint_id: std.atomic.Value(u64) = .init(1);

/// Hands out process-wide unique statepoint ids. Id 0 is reserved as
/// "no statepoint" in the JitContext mailbox.
pub fn nextStatepointId() u64 {
    return next_statepoint_id.fetchAdd(1, .monotonic);
}

test "GcStatepointTable: record and lookup" {
    const allocator = std.testing.allocator;
    var table = GcStatepointTable.init(allocator);
    defer table.deinit();

    const sp = try table.recordStatepoint(1, 0x1000);
    try sp.addRoot(.{ .kind = .register, .index = 0 });
    try sp.addRoot(.{ .kind = .stack_slot, .index = 16 });

    try std.testing.expectEqual(@as(usize, 2), sp.countRoots());

    const found = table.findStatepoint(0x1000);
    try std.testing.expect(found != null);
    try std.testing.expectEqual(@as(u64, 1), found.?.id);
}
