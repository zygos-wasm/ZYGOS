//! cross_boundary_feed.zig — Feeds the cross-boundary cycle collector
//! from the interpreter's value flow.
//!
//! The collector (gc/cycle_collector.zig) runs inside major collections
//! over the graph held by the heap, but on its own nothing ever enters
//! that graph outside tests: the registration wrappers on GcHeap had
//! no production callers. This module is the wiring. A reference
//! crosses between the guest and the host domain at exactly three
//! kinds of point in the interpreter, and each one feeds the graph:
//!
//! - extern.convert_any turns a guest reference into an externref, an
//!   integer handle the host domain can hold across collections, so
//!   the object is registered and the edges its fields already imply
//!   are added (registerConvertedObject);
//! - any.convert_extern turns an externref back into a tracked guest
//!   reference and ends one such hold, so the conversion sites call
//!   GcHeap.releaseCrossBoundary next to the conversion itself;
//! - struct.set and array.set move one field of a registered object
//!   to a new value, so the graph edge moves with it (syncFieldWrite).
//!
//! The graph mirrors the field-reference relation between registered
//! objects: an edge from A to B exists exactly when a field of A
//! currently references B. Registration adds the edges the fields of
//! the registering object already imply; field writes keep the edges
//! in step from then on.
//!
//! Registration is guarded by liveness. An externref is a bare integer
//! in this engine and the same integer space carries i31 payloads and
//! foreign host handles, so only an integer that names a currently
//! allocated heap object may enter the graph. Release needs no guard:
//! the collector treats releasing an id that was never registered as
//! a no-op, so an i31 payload or a foreign handle converted back
//! changes nothing.

const std = @import("std");
const types = @import("../types.zig");
const gc_mod = @import("../gc.zig");

const Value = types.Value;
const GcHeap = gc_mod.GcHeap;

/// True when `id` names a heap object that is currently allocated.
/// Heap ids start at 1 and are handed out monotonically, so an id at
/// or past the allocation frontier, or one whose slot is empty, does
/// not name a live object.
fn isLiveObjectId(heap: *GcHeap, id: usize) bool {
    heap.lockMutex();
    defer heap.mutex.unlock();
    if (id == 0 or id >= heap.global_index) return false;
    const segment = heap.segments[id / 65536] orelse return false;
    return segment[id % 65536] != null;
}

/// The current field values of a heap object (struct fields or array
/// elements); empty when the id names no object. The caller holds the
/// heap lock.
fn fieldValuesLocked(heap: *const GcHeap, id: usize) []const Value {
    if (id >= heap.global_index) return &.{};
    const segment = heap.segments[id / 65536] orelse return &.{};
    const item = segment[id % 65536] orelse return &.{};
    return switch (item.object) {
        .@"struct" => |s| s.fields,
        .array => |a| a.elements,
    };
}

/// Registers a heap object whose reference has just crossed to the
/// host domain as an externref, and adds the edges from the object to
/// every already-registered object its fields currently reference.
/// Integers that do not name a live heap object (i31 payloads,
/// foreign handles) are not registered.
pub fn registerConvertedObject(heap: *GcHeap, id: usize) error{OutOfMemory}!void {
    if (!isLiveObjectId(heap, id)) return;
    try heap.registerCrossBoundaryObject(id);

    // Snapshot the implied edges under the heap lock; the edge calls
    // below take the lock themselves.
    var targets: std.ArrayList(usize) = .empty;
    defer targets.deinit(heap.allocator);
    {
        heap.lockMutex();
        defer heap.mutex.unlock();
        const node = heap.cycle_collector.nodes.get(id) orelse return;
        for (fieldValuesLocked(heap, id)) |value| {
            const child = heap.resolveRefIdLocked(value) orelse continue;
            if (!heap.hybrid_objects.contains(child)) continue;
            if (std.mem.indexOfScalar(usize, node.children.items, child) != null) continue;
            if (std.mem.indexOfScalar(usize, targets.items, child) != null) continue;
            try targets.append(heap.allocator, child);
        }
    }
    for (targets.items) |child| {
        heap.addCrossBoundaryEdge(id, child) catch |err| switch (err) {
            // The other end left the graph between the snapshot and
            // this call; the edge simply does not come to exist.
            error.NodeNotFound => continue,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
}

/// Keeps the collector graph in step with a field write on a possibly
/// registered object; the caller invokes it after the write has been
/// applied. When the overwritten value is no longer referenced by any
/// field of the object, its edge is removed; when the new value is a
/// registered object the object now references, the edge is added.
/// Writes on objects that are not registered, and values that do not
/// resolve to a heap object, leave the graph untouched.
pub fn syncFieldWrite(heap: *GcHeap, obj_id: usize, old_value: Value, new_value: Value) void {
    const old_id = heap.getRefId(old_value);
    const new_id = heap.getRefId(new_value);
    if (old_id == new_id) return;

    var still_references_old = false;
    var references_new = false;
    var new_edge_exists = false;
    {
        heap.lockMutex();
        defer heap.mutex.unlock();
        if (!heap.hybrid_objects.contains(obj_id)) return;
        for (fieldValuesLocked(heap, obj_id)) |value| {
            const rid = heap.resolveRefIdLocked(value) orelse continue;
            if (old_id) |oid| {
                if (rid == oid) still_references_old = true;
            }
            if (new_id) |nid| {
                if (rid == nid) references_new = true;
            }
        }
        if (new_id) |nid| {
            if (heap.cycle_collector.nodes.get(obj_id)) |node| {
                new_edge_exists = std.mem.indexOfScalar(usize, node.children.items, nid) != null;
            }
        }
    }
    if (old_id) |oid| {
        if (!still_references_old) heap.removeCrossBoundaryEdge(obj_id, oid) catch {};
    }
    if (new_id) |nid| {
        if (references_new and !new_edge_exists) heap.addCrossBoundaryEdge(obj_id, nid) catch {};
    }
}
