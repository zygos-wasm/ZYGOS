const std = @import("std");
const module_pkg = @import("../../module.zig");
const disp = @import("../dispatcher.zig");
const tramp = @import("trampoline.zig");
const gc_sp = @import("../gc_statepoints.zig");

const ArrayList = disp.ArrayList;
const DeoptMetadata = disp.DeoptMetadata;
const freeDeoptMetadata = disp.freeDeoptMetadata;

pub const PendingBgArtifact = struct {
    call_patches: ArrayList(disp.CallPatch),
    deopt_metadata: ArrayList(DeoptMetadata),
    exception_table: []const tramp.JitCompiledFunc.JitExceptionTableEntry = &.{},
    neuro_embedding: [64]i8 = @splat(0),
    has_neuro_embedding: bool = false,
    /// GC statepoints of the compiled code (GC Phase 3.2):
    /// publishing installs them in place of the baseline sites.
    gc_statepoints: []const gc_sp.GcStatepointSite = &.{},
    gc_root_locations: []const gc_sp.GcRootLocation = &.{},

    pub fn deinit(self: *PendingBgArtifact, allocator: std.mem.Allocator) void {
        self.call_patches.deinit();
        freeDeoptMetadata(&self.deopt_metadata);
        if (self.exception_table.len > 0) allocator.free(self.exception_table);
        gc_sp.freeSites(allocator, self.gc_statepoints);
        if (self.gc_root_locations.len > 0) allocator.free(self.gc_root_locations);
    }
};

pub const PendingBgArtifactMap = struct {
    map: std.AutoHashMap(u64, PendingBgArtifact),
    mutex: module_pkg.BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator) PendingBgArtifactMap {
        return .{ .map = std.AutoHashMap(u64, PendingBgArtifact).init(allocator) };
    }

    pub fn keyFor(func_idx: u32, tier_tag: u32) u64 {
        return (@as(u64, func_idx) << 32) | @as(u64, tier_tag);
    }

    pub fn store(self: *PendingBgArtifactMap, allocator: std.mem.Allocator, func_idx: u32, tier_tag: u32, artifact: PendingBgArtifact) !void {
        const k = keyFor(func_idx, tier_tag);
        self.mutex.lock();
        defer self.mutex.unlock();
        const gop = try self.map.getOrPut(k);
        if (gop.found_existing) {
            gop.value_ptr.deinit(allocator);
        }
        gop.value_ptr.* = artifact;
    }

    pub fn take(self: *PendingBgArtifactMap, func_idx: u32, tier_tag: u32) ?PendingBgArtifact {
        const k = keyFor(func_idx, tier_tag);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.map.fetchRemove(k)) |kv| {
            return kv.value;
        }
        return null;
    }

    pub fn remove(self: *PendingBgArtifactMap, allocator: std.mem.Allocator, func_idx: u32, tier_tag: u32) void {
        if (self.take(func_idx, tier_tag)) |art| {
            var tmp = art;
            tmp.deinit(allocator);
        }
    }

    pub fn deinitAll(self: *PendingBgArtifactMap, allocator: std.mem.Allocator) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var it = self.map.valueIterator();
        while (it.next()) |art| {
            art.deinit(allocator);
        }
        self.map.deinit();
    }
};
