//! JIT statepoint registration for the GC heap (GC Phase 3.1).
//!
//! Registration used to recompress the RLE statepoint table once per
//! recorded site, which made attaching a module with many call sites
//! quadratic in its site count. This module owns the RLE refresh and
//! the batch entry point: every site of one compiled function is
//! recorded first, and the table is recompressed once per function.

const gc_mod = @import("../gc.zig");
const gc_statepoints = gc_mod.gc_statepoints;
const stackmap_rle = gc_mod.stackmap_rle;

const GcHeap = gc_mod.GcHeap;

/// Recompresses the RLE statepoint table from the heap's owned table
/// and republishes both table pointers. The caller holds the heap
/// mutex (through GcHeap.lockMutex).
pub fn refreshRleLocked(heap: *GcHeap) !void {
    const compressor = stackmap_rle.StackMapRleCompressor.init(heap.allocator);
    const compressed = try compressor.compressStatepointTable(&heap.owned_statepoints.?);
    if (heap.owned_rle_table) |*old_rle| {
        old_rle.deinit();
    }
    heap.owned_rle_table = compressed;
    heap.jit_statepoints = &heap.owned_statepoints.?;
    heap.jit_rle_table = &heap.owned_rle_table.?;
}

/// Records every statepoint site of one compiled function in the
/// heap's owned table. Absolute code offsets are code_base plus each
/// site's in-function offset. A site with its own root list (the
/// optimized tiers compute one list per site) registers with that
/// list; a site without one registers with the function's shared
/// root location list. The RLE table is recompressed once, at the
/// end.
pub fn registerBatch(
    heap: *GcHeap,
    sites: []const gc_statepoints.GcStatepointSite,
    code_base: usize,
    roots: []const gc_statepoints.GcRootLocation,
) !void {
    if (sites.len == 0) return;
    heap.lockMutex();
    defer heap.mutex.unlock();
    if (heap.owned_statepoints == null) {
        heap.owned_statepoints = gc_statepoints.GcStatepointTable.init(heap.allocator);
    }
    for (sites) |site| {
        const sp = try heap.owned_statepoints.?.recordStatepoint(site.id, code_base + site.code_offset);
        const site_roots = if (site.roots.len > 0) site.roots else roots;
        for (site_roots) |loc| {
            try sp.addRoot(loc);
        }
    }
    try refreshRleLocked(heap);
}

/// Removes every statepoint site of one compiled function from the
/// heap's owned table, recompressing the RLE table once at the end
/// when anything was removed. Used when a function's code is
/// replaced: promotion retires the baseline sites right before it
/// registers the optimized ones.
pub fn unregisterBatch(heap: *GcHeap, sites: []const gc_statepoints.GcStatepointSite) void {
    if (sites.len == 0) return;
    if (heap.owned_statepoints == null) return;
    heap.lockMutex();
    defer heap.mutex.unlock();
    var removed = false;
    for (sites) |site| {
        removed = heap.owned_statepoints.?.removeStatepointById(site.id) or removed;
    }
    if (removed) refreshRleLocked(heap) catch {};
}
