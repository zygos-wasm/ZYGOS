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
//! apart. Inside the heap class the two readings still collide:
//! the sentinel 1 reads as an exception only when no GC object
//! holds id 1, and a heap raw 0 is the heap null even when the
//! slot held the i31 value 0. An operand statically known to be
//! an i31 carries the i31 class in the meta instead (see
//! jitCheckHeapCast), so for it raw 0 is the value 0, never a
//! null.

const std = @import("std");
const types = @import("../types.zig");
const ir = @import("ir.zig");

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
/// ir.cast_target_abstract_mark), bit 32 is the nullable flag, and
/// bits 34..36 hold the static class of the operand (the
/// ir.cast_operand_class_* values), packed by the CFG from the
/// instruction that defined the operand. The answer mirrors the
/// interpreter's checkCast (vm/instructions/gc.zig) class by
/// class: a raw is read by the operand's class - its null
/// convention and its hierarchy - never by the target's, so a
/// value of one hierarchy answers false against every target of
/// another, exactly as the interpreter's tagged values do.
pub fn jitCheckHeapCast(ctx: anytype, meta: u64, ref_raw: i64) bool {
    const target_ht: u32 = @truncate(meta);
    const is_nullable = ((meta >> 32) & 1) != 0;
    const is_abstract = ((meta >> 33) & 1) != 0;
    const op_class = ir.castOperandClassOf(meta);
    const store = ctx.store;

    // Nulls first, by the operand's own class convention: -1 for
    // the func and extern classes, 0 for the heap and cont classes.
    // An i31 raw is the value itself and is never null. A null
    // answers the nullable flag whatever the target, as in the
    // interpreter.
    switch (op_class) {
        ir.cast_operand_class_func, ir.cast_operand_class_extern => {
            if (ref_raw == -1) return is_nullable;
        },
        ir.cast_operand_class_i31 => {},
        else => {
            if (ref_raw == 0) return is_nullable;
        },
    }
    if (ref_raw < 0) return false;

    // GC classification of the operand, meaningful only for a heap
    // raw: the type index of the struct or array object the raw
    // names, or no object at all.
    var obj_type: ?u32 = null;
    var obj_is_array = false;
    if (op_class == ir.cast_operand_class_heap) {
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
    }

    if (is_abstract) {
        switch (target_ht) {
            // The hierarchy tops match a non-null value of their
            // own class only.
            0x70 => return op_class == ir.cast_operand_class_func,
            0x6F => return op_class == ir.cast_operand_class_extern,
            // The bottoms have no non-null value.
            0x71, 0x72, 0x73, 0x74 => return false,
            // The exception value: a heap raw equal to the
            // sentinel, with no GC object at that id (an object
            // there is the object, not an exception).
            0x69 => return op_class == ir.cast_operand_class_heap and
                obj_type == null and ref_raw == exception_ref_raw,
            // A continuation is a host pointer, never a GC object.
            0x68 => return op_class == ir.cast_operand_class_cont,
            // An i31 matches its own class; a heap raw reads as an
            // i31 value when it names no object (a slot of the any
            // hierarchy can hold an i31 value). The sentinel 1 is
            // not excluded here: under this target the raw reads
            // as the i31 value 1, the target-decides half of the
            // collision the header writes.
            0x6C => return ref_raw <= std.math.maxInt(u31) and
                (op_class == ir.cast_operand_class_i31 or
                    (op_class == ir.cast_operand_class_heap and obj_type == null)),
            0x6B => return obj_type != null and !obj_is_array,
            0x6A => return obj_type != null and obj_is_array,
            // any: a value of the any hierarchy - a GC object, an
            // i31, or a host anyref pointer; the exception sentinel
            // is none of those.
            0x6E => return op_class == ir.cast_operand_class_i31 or
                (op_class == ir.cast_operand_class_heap and
                    (obj_type != null or ref_raw != exception_ref_raw)),
            // eq: a GC object or an i31.
            0x6D => return op_class == ir.cast_operand_class_i31 or
                (op_class == ir.cast_operand_class_heap and
                    (obj_type != null or
                        (ref_raw != exception_ref_raw and ref_raw <= std.math.maxInt(u31)))),
            else => return false,
        }
    }

    if (op_class == ir.cast_operand_class_func) {
        // A funcref against a concrete function type, mirroring
        // the interpreter: the function's declared type must be a
        // subtype of the target in the function's own module, or
        // the exact declared type across modules; a host function
        // must equal the target type.
        const instance = store.active_instance orelse return false;
        if (target_ht >= instance.types.len) return false;
        const target_comp = instance.types[target_ht];
        if (target_comp.def != .func) return false;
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
    if (op_class == ir.cast_operand_class_heap) {
        const instance = store.active_instance orelse
            return obj_type != null and obj_type.? == target_ht;
        if (obj_type) |ot| return isGcTypeMatch(instance, ot, target_ht);
    }
    return false;
}
