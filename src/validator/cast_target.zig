//! Cast target decoding and operand checking for ref.test / ref.cast.
//!
//! A cast target is a heap type. The operand of the cast must belong
//! to the hierarchy of the target: it is checked against the top
//! reference type of that hierarchy, read as a nullable reference.
//! The cast pushes the target itself with its exact reference
//! metadata, so later instructions see the narrowed type.

const std = @import("std");
const types = @import("../types.zig");
const errors = @import("../errors.zig");
const decoder_mod = @import("../decoder.zig");
const val_types = @import("types.zig");

const ValType = types.ValType;
const WasmError = errors.WasmError;
const ControlFrame = val_types.ControlFrame;
const Decoder = decoder_mod.Decoder;

/// A cast target as read from the instruction stream. The abstract
/// case keeps the exact heap kind of the encoded byte: the bottom
/// types (none, nofunc, noextern, noexn) share a reference type with
/// the top of their hierarchy but bound the operand differently.
pub const CastTarget = union(enum) {
    abstract_type: struct {
        val_type: ValType,
        kind: types.HeapKind,
    },
    concrete: u32,
};

/// A cast target resolved against the module. The operand is checked
/// against (bound_type, bound_kind) read as a nullable reference; the
/// cast pushes (result_type, result_meta).
pub const ResolvedCastTarget = struct {
    bound_type: ValType,
    bound_kind: types.HeapKind,
    result_type: ValType,
    result_meta: types.RefMeta,
};

/// Reads the heap type target of a ref.test or ref.cast instruction.
/// In the binary format a heap type is an s33: a non-negative value is
/// a concrete type index, and a negative value encodes an abstract
/// heap type in its low seven bits (the same normalization the
/// interpreter and the JIT apply in decodeCastHeapType). A negative
/// value below -0x40 cannot encode an abstract heap type, and an
/// abstract byte outside the known set is not a heap type at all.
pub fn readCastTarget(dec: *Decoder) WasmError!CastTarget {
    const ht = try dec.readVarInt(i32);
    if (ht >= 0) return .{ .concrete = @intCast(ht) };
    if (ht < -0x40) return error.ValidationError;
    const byte: u8 = @intCast(@as(u32, @bitCast(ht)) & 0x7F);
    const rt = types.RefType.fromByte(byte) catch return error.ValidationError;
    const kind: types.HeapKind = switch (byte) {
        0x68 => .abs_cont,
        0x69 => .abs_exn,
        0x6A => .abs_array,
        0x6B => .abs_struct,
        0x6C => .abs_i31,
        0x6D => .abs_eq,
        0x6E => .abs_any,
        0x6F => .abs_extern,
        0x70 => .abs_func,
        0x71 => .abs_none,
        0x72 => .abs_noextern,
        0x73 => .abs_nofunc,
        0x74 => .abs_noexn,
        else => return error.ValidationError,
    };
    return .{ .abstract_type = .{ .val_type = rt.toValType(), .kind = kind } };
}

/// Resolves a cast target against the module's type list. A concrete
/// index outside the list is rejected here. The bound of a concrete
/// target is the top of its hierarchy: the func hierarchy for a
/// function type, the any hierarchy for a struct or array type.
pub fn resolveCastTarget(mod_types: []const types.CompositeType, target: CastTarget, nullable: bool) WasmError!ResolvedCastTarget {
    switch (target) {
        .concrete => |type_idx| {
            if (type_idx >= mod_types.len) return error.ValidationError;
            const is_func = mod_types[type_idx].def == .func;
            return .{
                .bound_type = if (is_func) .funcref else .anyref,
                .bound_kind = if (is_func) .abs_func else .abs_any,
                .result_type = switch (mod_types[type_idx].def) {
                    .struct_type => .structref,
                    .array => .arrayref,
                    .func => .funcref,
                },
                .result_meta = .{ .nullable = nullable, .kind = .concrete, .type_idx = type_idx },
            };
        },
        .abstract_type => |abs| {
            const top = topOf(abs.kind);
            return .{
                .bound_type = top.val_type,
                .bound_kind = top.kind,
                .result_type = abs.val_type,
                .result_meta = .{ .nullable = nullable, .kind = abs.kind },
            };
        },
    }
}

const HierarchyTop = struct {
    val_type: ValType,
    kind: types.HeapKind,
};

/// The top of the hierarchy a heap kind belongs to. The GC heap types
/// sit under any, func and nofunc under func, extern and noextern
/// under extern, exn and noexn under exn, and cont under cont.
fn topOf(kind: types.HeapKind) HierarchyTop {
    return switch (kind) {
        .abs_func, .abs_nofunc => .{ .val_type = .funcref, .kind = .abs_func },
        .abs_extern, .abs_noextern => .{ .val_type = .externref, .kind = .abs_extern },
        .abs_exn, .abs_noexn => .{ .val_type = .anyref, .kind = .abs_exn },
        .abs_cont => .{ .val_type = .contref, .kind = .abs_cont },
        else => .{ .val_type = .anyref, .kind = .abs_any },
    };
}

/// Checks the operand on top of the type stack against the bound of
/// the resolved target. A polymorphic value popped in unreachable
/// code passes, as it does for the other operand checks of the
/// validator; a reachable non-reference value is a type mismatch, and
/// so is a reference outside the target's hierarchy.
pub fn checkCastOperand(val: anytype, type_stack: *std.ArrayList(ValType), current_frame: *const ControlFrame, resolved: ResolvedCastTarget) WasmError!void {
    const sv = try val.popTypeEx(type_stack, current_frame);
    if (sv.is_poly) return;
    if (!sv.val.isRef()) return error.TypeMismatch;
    const bound_meta = types.RefMeta{ .nullable = true, .kind = resolved.bound_kind };
    if (!types.isValTypeSubtype(sv.val, sv.meta, resolved.bound_type, bound_meta, val.module.types, val.module.types)) {
        return error.TypeMismatch;
    }
}
/// Pop the operand of br_on_cast / br_on_cast_fail and check it against
/// the exact source reference type of the instruction, nullability
/// included. Returns the popped value so the caller can type the
/// fallthrough path from it.
pub fn popCastOperand(val: anytype, type_stack: *std.ArrayList(ValType), current_frame: *const ControlFrame, src: ResolvedCastTarget) WasmError!val_types.StackVal {
    const sv = try val.popTypeEx(type_stack, current_frame);
    if (sv.is_poly) return sv;
    if (!types.isValTypeSubtype(sv.val, sv.meta, src.result_type, src.result_meta, val.module.types, val.module.types))
        return error.TypeMismatch;
    return sv;
}
