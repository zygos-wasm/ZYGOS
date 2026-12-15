//! Runtime cast classification for the JIT ref.test / ref.cast
//! helpers, sliced out of runtime_helpers.zig.
//!
//! Compiled code passes references as raw i64 words, and the raw
//! form depends on the class of the value (the canonical table is
//! valueToI64 / i64ToValue in dispatcher/value_conv.zig): a funcref
//! is a function-store index with -1 for null (index 0 is a real
//! function), an externref is a host id with -1 for null (id 0 is a
//! real reference), a heap reference is a GC object id with 0 for
//! null (object ids start at 1), an i31ref is the value itself, an
//! exception value is the sentinel 1 (the same sentinel the
//! interpreter checks, from eh.exception_ref_sentinel), and a
//! contref is a continuation pointer with 0 for null. Two readings
//! collide in this encoding and are settled by the classification
//! order below, where the interpreter's tagged values keep them
//! apart: the sentinel 1 reads as an exception only when no GC
//! object holds id 1, and the i31 value 0 reads as the i31 null.

const std = @import("std");
const types = @import("../types.zig");

/// The exception value in raw form: catch_ref pushes the sentinel
/// pointer 1 for a caught exception (vm/eh.zig), the same value the
/// interpreter's checkCast tests for its exn class.
const exception_ref_raw: i64 = 1;

/// Whether a value of type `actual_type_idx` matches a cast to
/// `expected_type_idx` inside one module: exact match, or a declared
/// subtype (GC subtyping is module-local).
pub fn isGcTypeMatch(instance: anytype, actual_type_idx: u32, expected_type_idx: u32) bool {
    if (actual_type_idx == expected_type_idx) return true;
    if (actual_type_idx >= instance.types.len or expected_type_idx >= instance.types.len) return false;
    return instance.types[actual_type_idx].isSubtypeOf(instance.types[expected_type_idx], instance.types);
}

/// Classifies a raw reference against a cast target packed in
/// `meta`: bits 0..31 hold the target (a concrete type index, or an
/// abstract heap type byte marked in bit 33, the
/// ir.cast_target_abstract_mark), bit 32 is the nullable flag. The
/// answer mirrors the interpreter's checkCast
/// (vm/instructions/gc.zig) class by class; where the validator has
/// already confined the operand to the target's hierarchy, a raw
/// the classification cannot place is read by the target's class.
pub fn jitCheckHeapCast(ctx: anytype, meta: u64, ref_raw: i64) bool {
    const target_ht: u32 = @truncate(meta);
    const is_nullable = ((meta >> 32) & 1) != 0;
    const is_abstract = ((meta >> 33) & 1) != 0;
    const store = ctx.store;

    // The func and extern hierarchies are the classes whose null is
    // -1 and whose 0 is a value; every other class reads 0 as null.
    // A concrete target is in the func hierarchy exactly when its
    // definition is a function type.
    var func_class = false;
    var extern_class = false;
    if (is_abstract) {
        func_class = target_ht == 0x70 or target_ht == 0x73;
        extern_class = target_ht == 0x6F or target_ht == 0x72;
    } else if (store.active_instance) |inst| {
        if (target_ht < inst.types.len) func_class = inst.types[target_ht].def == .func;
    }

    // Nulls first, each by its own class convention; a null answers
    // the nullable flag whatever the target, as in the interpreter.
    if (ref_raw == -1) return is_nullable;
    if (ref_raw == 0 and !func_class and !extern_class) return is_nullable;
    if (ref_raw < 0) return false;

    // GC classification of the operand: the type index of the
    // struct or array object the raw names, or no object at all.
    var obj_type: ?u32 = null;
    var obj_is_array = false;
    if (store.gc_heap.getStruct(@intCast(ref_raw))) |item| {
        obj_type = item.type_idx;
    } else |_| {
        const seg: usize = @intCast(@divTrunc(ref_raw, 65536));
        const ent: usize = @intCast(@mod(ref_raw, 65536));
        if (seg < 1024) {
            if (store.gc_heap.segments[seg]) |slice| {
                if (slice[ent]) |git| {
                    if (git.object == .array) {
                        obj_type = git.object.array.type_idx;
                        obj_is_array = true;
                    }
                }
            }
        }
    }

    if (is_abstract) {
        switch (target_ht) {
            // The hierarchy tops: any non-null value of the class
            // matches, and 0 was already read as a value above.
            0x70, 0x6F => return true,
            // The bottoms have no non-null value.
            0x71, 0x72, 0x73, 0x74 => return false,
            0x69 => return ref_raw == exception_ref_raw,
            // A continuation is a host pointer, never a GC object.
            0x68 => return obj_type == null,
            // An i31 is its own raw value; a GC object is not one.
            0x6C => return obj_type == null and ref_raw <= std.math.maxInt(u31),
            0x6B => return obj_type != null and !obj_is_array,
            0x6A => return obj_type != null and obj_is_array,
            // any: a GC object, an i31, or a host anyref pointer;
            // the exception sentinel is none of those.
            0x6E => return obj_type != null or ref_raw != exception_ref_raw,
            // eq: a GC object or an i31.
            0x6D => return obj_type != null or
                (ref_raw != exception_ref_raw and ref_raw <= std.math.maxInt(u31)),
            else => return false,
        }
    }

    const instance = store.active_instance orelse
        return obj_type != null and obj_type.? == target_ht;
    if (func_class) {
        // A funcref against a concrete function type, mirroring the
        // interpreter: the function's declared type must be a
        // subtype of the target in the function's own module, or
        // the exact declared type across modules; a host function
        // must equal the target type.
        if (target_ht >= instance.types.len) return false;
        const target_comp = instance.types[target_ht];
        const func_addr: u32 = @intCast(ref_raw);
        if (func_addr >= store.funcs.items.len) return false;
        return switch (store.funcs.items[func_addr]) {
            .wasm => |w| blk: {
                if (w.type_idx >= w.module_instance.types.len) break :blk false;
                const val_comp = w.module_instance.types[w.type_idx];
                if (w.module_instance.types.ptr == instance.types.ptr and
                    w.module_instance.types.len == instance.types.len)
                {
                    break :blk val_comp.isSubtypeOf(target_comp, instance.types);
                }
                break :blk types.CompositeType.areRecTypesEquivalent(
                    instance.types,
                    target_ht,
                    w.module_instance.types,
                    w.type_idx,
                );
            },
            .host => |h| switch (target_comp.def) {
                .func => |f| f.equals(h.type),
                else => false,
            },
        };
    }
    if (obj_type) |ot| return isGcTypeMatch(instance, ot, target_ht);
    return false;
}
