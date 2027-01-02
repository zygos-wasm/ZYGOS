const std = @import("std");
const equiv = @import("types_equiv.zig");

/// Binary representation of WASM value types (according to specification).
pub const ValType = enum(u8) {
    i32 = 0x7F,
    i64 = 0x7E,
    f32 = 0x7D,
    f64 = 0x7C,
    v128 = 0x7B,
    funcref = 0x70,
    externref = 0x6F,
    anyref = 0x6E,
    eqref = 0x6D,
    i31ref = 0x6C,
    structref = 0x6B,
    arrayref = 0x6A,
    contref = 0x68,

    pub fn isNumber(self: ValType) bool {
        return switch (self) {
            .i32, .i64, .f32, .f64, .v128 => true,
            else => false,
        };
    }

    pub fn isSubtypeOf(self: ValType, super: ValType) bool {
        if (self == super) return true;
        if (super == .anyref) {
            return switch (self) {
                .anyref, .eqref, .i31ref, .structref, .arrayref => true,
                else => false,
            };
        }
        if (super == .eqref) {
            return self == .structref or self == .arrayref or self == .i31ref;
        }
        return false;
    }

    pub fn isRef(self: ValType) bool {
        return switch (self) {
            .funcref, .externref, .anyref, .eqref, .i31ref, .structref, .arrayref, .contref => true,
            else => false,
        };
    }

    pub fn defaultValue(self: ValType) Value {
        return switch (self) {
            .i32 => .{ .i32 = 0 },
            .i64 => .{ .i64 = 0 },
            .f32 => .{ .f32 = 0.0 },
            .f64 => .{ .f64 = 0.0 },
            .v128 => .{ .v128 = 0 },
            .funcref => .{ .funcref = null },
            .externref => .{ .externref = null },
            .anyref => .{ .anyref = null },
            .eqref => .{ .eqref = null },
            .i31ref => .{ .i31ref = 0 },
            .structref => .{ .structref = null },
            .arrayref => .{ .arrayref = null },
            .contref => .{ .contref = null },
        };
    }
};

/// WASM reference types.
pub const RefType = enum(u8) {
    funcref = 0x70,
    externref = 0x6F,
    anyref = 0x6E,
    eqref = 0x6D,
    i31ref = 0x6C,
    structref = 0x6B,
    arrayref = 0x6A,
    contref = 0x68,

    pub fn fromByte(byte: u8) !RefType {
        return switch (byte) {
            0x70, 0x73 => .funcref,
            0x6F, 0x72 => .externref,
            0x6E, 0x71, 0x74, 0x69 => .anyref,
            0x6D => .eqref,
            0x6C => .i31ref,
            0x6B => .structref,
            0x6A => .arrayref,
            0x68 => .contref,
            else => error.ValidationError,
        };
    }

    pub fn toValType(self: RefType) ValType {
        return @fromBackingInt(@intCast(@backingInt(self)));
    }

    pub fn fromValType(vt: ValType) ?RefType {
        return switch (vt) {
            .funcref => .funcref,
            .externref => .externref,
            .anyref => .anyref,
            .eqref => .eqref,
            .i31ref => .i31ref,
            .structref => .structref,
            .arrayref => .arrayref,
            .contref => .contref,
            else => null,
        };
    }
};

/// WebAssembly 3.0 heap type classification for typed references.
pub const HeapKind = enum(u8) {
    unspecified = 0,
    abs_func,
    abs_extern,
    abs_any,
    abs_eq,
    abs_i31,
    abs_struct,
    abs_array,
    abs_cont,
    abs_exn,
    abs_nofunc,
    abs_noextern,
    abs_none,
    abs_noexn,
    concrete,
};

/// Metadata distinguishing nullable vs non-nullable and concrete type indices for references.
pub const RefMeta = struct {
    nullable: bool = true,
    kind: HeapKind = .unspecified,
    type_idx: u32 = 0,

    pub fn fromValType(vt: ValType) RefMeta {
        return switch (vt) {
            .funcref => .{ .nullable = true, .kind = .abs_func },
            .externref => .{ .nullable = true, .kind = .abs_extern },
            .anyref => .{ .nullable = true, .kind = .abs_any },
            .eqref => .{ .nullable = true, .kind = .abs_eq },
            .i31ref => .{ .nullable = true, .kind = .abs_i31 },
            .structref => .{ .nullable = true, .kind = .abs_struct },
            .arrayref => .{ .nullable = true, .kind = .abs_array },
            .contref => .{ .nullable = true, .kind = .abs_cont },
            else => .{ .nullable = true, .kind = .unspecified },
        };
    }

    pub fn fromRefType(rt: RefType) RefMeta {
        return fromValType(rt.toValType());
    }

    pub fn resolve(vt: ValType, meta: RefMeta) RefMeta {
        if (meta.kind != .unspecified) return meta;
        var out = fromValType(vt);
        out.nullable = meta.nullable;
        return out;
    }

    pub fn isDefaultable(vt: ValType, raw_meta: RefMeta) bool {
        if (!vt.isRef()) return true;
        return resolve(vt, raw_meta).nullable;
    }

    pub fn isEqual(self: RefMeta, vt_self: ValType, other: RefMeta, vt_other: ValType) bool {
        if (vt_self != vt_other and (!vt_self.isRef() or !vt_other.isRef())) return false;
        if (!vt_self.isRef() and !vt_other.isRef()) return vt_self == vt_other;
        const a = resolve(vt_self, self);
        const b = resolve(vt_other, other);
        if (a.nullable != b.nullable or a.kind != b.kind) return false;
        if (a.kind == .concrete) return a.type_idx == b.type_idx;
        return true;
    }
};

pub fn isValTypeEquivalent(
    types_a: []const CompositeType,
    vt_a: ValType,
    meta_a_raw: RefMeta,
    start_a: usize,
    end_a: usize,
    types_b: []const CompositeType,
    vt_b: ValType,
    meta_b_raw: RefMeta,
    start_b: usize,
    end_b: usize,
) bool {
    return equiv.isValTypeEquivalentBounded(types_a, vt_a, meta_a_raw, start_a, end_a, types_b, vt_b, meta_b_raw, start_b, end_b, max_equivalence_depth);
}

fn isSameConcreteHierarchy(kind: HeapKind, ct: CompositeType) bool {
    return switch (kind) {
        .abs_func => ct.def == .func,
        .abs_any => ct.def == .struct_type or ct.def == .array,
        .abs_eq => ct.def == .struct_type or ct.def == .array,
        .abs_struct => ct.def == .struct_type,
        .abs_array => ct.def == .array,
        else => false,
    };
}

fn isConcreteNominalSubtype(
    types_a: []const CompositeType,
    idx_a: u32,
    types_b: []const CompositeType,
    idx_b: u32,
    remaining_depth: u32,
) bool {
    if (CompositeType.areRecTypesEquivalentBounded(types_a, idx_a, types_b, idx_b, max_equivalence_depth)) return true;
    if (remaining_depth == 0 or idx_a >= types_a.len) return false;
    for (types_a[idx_a].super_types) |st_idx| {
        if (isConcreteNominalSubtype(types_a, st_idx, types_b, idx_b, remaining_depth - 1)) return true;
    }
    return false;
}

pub fn isValTypeSubtype(
    vt_a: ValType,
    meta_a_raw: RefMeta,
    vt_b: ValType,
    meta_b_raw: RefMeta,
    types_a: []const CompositeType,
    types_b: []const CompositeType,
) bool {
    if (!vt_a.isRef() and !vt_b.isRef()) return vt_a == vt_b;
    if (vt_a.isRef() != vt_b.isRef()) return false;
    const ma = RefMeta.resolve(vt_a, meta_a_raw);
    const mb = RefMeta.resolve(vt_b, meta_b_raw);
    if (ma.nullable and !mb.nullable) return false;
    return switch (ma.kind) {
        .abs_none => switch (mb.kind) {
            .abs_none, .abs_any, .abs_eq, .abs_i31, .abs_struct, .abs_array => true,
            .concrete => if (mb.type_idx < types_b.len) types_b[mb.type_idx].def != .func else false,
            else => false,
        },
        .abs_nofunc => switch (mb.kind) {
            .abs_nofunc, .abs_func => true,
            .concrete => if (mb.type_idx < types_b.len) types_b[mb.type_idx].def == .func else false,
            else => false,
        },
        .abs_noextern => mb.kind == .abs_noextern or mb.kind == .abs_extern,
        .abs_noexn => mb.kind == .abs_noexn or mb.kind == .abs_exn,
        .abs_i31 => mb.kind == .abs_i31 or mb.kind == .abs_eq or mb.kind == .abs_any,
        .abs_struct => mb.kind == .abs_struct or mb.kind == .abs_eq or mb.kind == .abs_any,
        .abs_array => mb.kind == .abs_array or mb.kind == .abs_eq or mb.kind == .abs_any,
        .abs_eq => mb.kind == .abs_eq or mb.kind == .abs_any,
        .abs_any => mb.kind == .abs_any,
        .abs_func => mb.kind == .abs_func,
        .abs_extern => mb.kind == .abs_extern,
        .abs_cont => mb.kind == .abs_cont,
        .abs_exn => mb.kind == .abs_exn,
        .concrete => switch (mb.kind) {
            .concrete => isConcreteNominalSubtype(types_a, ma.type_idx, types_b, mb.type_idx, 64),
            else => if (ma.type_idx < types_a.len) isSameConcreteHierarchy(mb.kind, types_a[ma.type_idx]) else false,
        },
        .unspecified => vt_a.isSubtypeOf(vt_b),
    };
}

/// Storage types for GC fields (i8, i16, or ValType).
pub const StorageType = union(enum) {
    i8,
    i16,
    val: ValType,
};

/// Definition of a field in a struct or an element in an array.
pub const FieldType = struct {
    storage: StorageType,
    mutable: bool,
    ref_meta: RefMeta = .{},

    pub fn effectiveMeta(self: FieldType) RefMeta {
        return switch (self.storage) {
            .val => |vt| RefMeta.resolve(vt, self.ref_meta),
            .i8, .i16 => .{},
        };
    }

    pub fn isDefaultable(self: FieldType) bool {
        return switch (self.storage) {
            .val => |vt| RefMeta.isDefaultable(vt, self.ref_meta),
            .i8, .i16 => true,
        };
    }
};

/// Function signature (parameters -> results).
pub const FuncType = struct {
    params: []const ValType,
    results: []const ValType,
    param_metas: []const RefMeta = &.{},
    result_metas: []const RefMeta = &.{},

    pub fn paramMetaAt(self: FuncType, i: usize) RefMeta {
        if (i < self.param_metas.len) return RefMeta.resolve(self.params[i], self.param_metas[i]);
        return RefMeta.fromValType(self.params[i]);
    }

    pub fn resultMetaAt(self: FuncType, i: usize) RefMeta {
        if (i < self.result_metas.len) return RefMeta.resolve(self.results[i], self.result_metas[i]);
        return RefMeta.fromValType(self.results[i]);
    }

    pub fn deinit(self: *FuncType, allocator: std.mem.Allocator) void {
        allocator.free(self.params);
        allocator.free(self.results);
        if (self.param_metas.len > 0) allocator.free(self.param_metas);
        if (self.result_metas.len > 0) allocator.free(self.result_metas);
        self.params = &.{};
        self.results = &.{};
        self.param_metas = &.{};
        self.result_metas = &.{};
    }

    pub fn equals(self: FuncType, other: FuncType) bool {
        if (self.params.len != other.params.len or self.results.len != other.results.len) return false;
        for (self.params, 0..) |p, i| {
            if (!self.paramMetaAt(i).isEqual(p, other.paramMetaAt(i), other.params[i])) return false;
        }
        for (self.results, 0..) |r, i| {
            if (!self.resultMetaAt(i).isEqual(r, other.resultMetaAt(i), other.results[i])) return false;
        }
        return true;
    }
};

/// Struct definition (WASM GC).
pub const StructType = struct {
    fields: []const FieldType,

    pub fn deinit(self: *StructType, allocator: std.mem.Allocator) void {
        allocator.free(self.fields);
        self.fields = &.{};
    }
};

/// Array definition (WASM GC).
pub const ArrayType = struct {
    element: FieldType,
};

/// Maximum number of nested recursive-group descents a single type
/// equivalence or subtyping query may perform. Every descent into a
/// referenced recursive group consumes one unit of this budget before
/// it happens; a query that would descend deeper is refused (the types
/// are reported as not equivalent), so a crafted module cannot exhaust
/// the host stack by chaining recursive types. The equivalence check
/// itself runs iteratively over a fixed array of small per-level
/// frames (see types_equiv.zig), so the stack the budget can consume
/// is bounded independently of the build profile: a chain at this
/// ceiling validates, and a far deeper chain is refused, on a thread
/// with a 1 MiB stack in Debug and ReleaseSafe builds alike, which
/// the validator tests exercise directly. The value matches the
/// function validator's control-flow depth ceiling and sits far above
/// the chains real modules use.
pub const max_equivalence_depth: u32 = 1024;

/// Composite Type (Function, Struct, or Array union).
pub const CompositeType = struct {
    def: union(enum) {
        func: FuncType,
        struct_type: StructType,
        array: ArrayType,
    },
    super_types: []const u32,
    display_vector: []const u32 = &.{},
    is_final: bool,
    rec_group_id: u32,

    pub fn deinit(self: *CompositeType, allocator: std.mem.Allocator) void {
        switch (self.def) {
            .func => |*f| f.deinit(allocator),
            .struct_type => |*s| s.deinit(allocator),
            .array => {},
        }
        allocator.free(self.super_types);
        if (self.display_vector.len > 0) {
            allocator.free(self.display_vector);
        }
        self.super_types = &.{};
        self.display_vector = &.{};
    }

    pub fn equals(self: CompositeType, other: FuncType) bool {
        return switch (self.def) {
            .func => |f| f.equals(other),
            else => false,
        };
    }

    pub fn equalsComposite(self: CompositeType, other: CompositeType) bool {
        switch (self.def) {
            .func => |f| {
                if (other.def != .func) return false;
                return f.equals(other.def.func);
            },
            .struct_type => |s| {
                if (other.def != .struct_type) return false;
                const o_s = other.def.struct_type;
                if (s.fields.len != o_s.fields.len) return false;
                for (s.fields, 0..) |f, i| {
                    if (f.mutable != o_s.fields[i].mutable) return false;
                    if (!std.meta.eql(f.storage, o_s.fields[i].storage)) return false;
                    if (f.storage == .val and !f.effectiveMeta().isEqual(f.storage.val, o_s.fields[i].effectiveMeta(), o_s.fields[i].storage.val)) return false;
                }
                return true;
            },
            .array => |a| {
                if (other.def != .array) return false;
                const o_a = other.def.array;
                return a.element.mutable == o_a.element.mutable and
                    std.meta.eql(a.element.storage, o_a.element.storage) and
                    (a.element.storage != .val or a.element.effectiveMeta().isEqual(a.element.storage.val, o_a.element.effectiveMeta(), o_a.element.storage.val));
            },
        }
    }

    pub fn areRecTypesEquivalent(
        types_a: []const CompositeType,
        idx_a: u32,
        types_b: []const CompositeType,
        idx_b: u32,
    ) bool {
        return equiv.areRecTypesEquivalentBounded(types_a, idx_a, types_b, idx_b, max_equivalence_depth);
    }

    pub fn areRecTypesEquivalentBounded(
        types_a: []const CompositeType,
        idx_a: u32,
        types_b: []const CompositeType,
        idx_b: u32,
        remaining_depth: u32,
    ) bool {
        return equiv.areRecTypesEquivalentBounded(types_a, idx_a, types_b, idx_b, remaining_depth);
    }

    pub fn matchesSupertypeStructurally(self: CompositeType, target: CompositeType, all_types: []const CompositeType) bool {
        switch (self.def) {
            .struct_type => |val_struct| {
                if (target.def != .struct_type) return false;
                const target_struct = target.def.struct_type;
                if (val_struct.fields.len < target_struct.fields.len) return false;
                for (target_struct.fields, 0..) |target_field, idx| {
                    const val_field = val_struct.fields[idx];
                    if (target_field.mutable) {
                        if (!val_field.mutable) return false;
                        switch (target_field.storage) {
                            .val => |vt| {
                                if (val_field.storage != .val) return false;
                                if (!isValTypeEquivalent(all_types, val_field.storage.val, val_field.ref_meta, 0, 0, all_types, vt, target_field.ref_meta, 0, 0)) return false;
                            },
                            .i8 => if (val_field.storage != .i8) return false,
                            .i16 => if (val_field.storage != .i16) return false,
                        }
                    } else {
                        if (val_field.mutable) return false;
                        switch (target_field.storage) {
                            .val => |target_vt| {
                                if (val_field.storage != .val) return false;
                                if (!isValTypeSubtype(val_field.storage.val, val_field.ref_meta, target_vt, target_field.ref_meta, all_types, all_types)) return false;
                            },
                            .i8 => if (val_field.storage != .i8) return false,
                            .i16 => if (val_field.storage != .i16) return false,
                        }
                    }
                }
                return true;
            },
            .array => |val_arr| {
                if (target.def != .array) return false;
                const target_arr = target.def.array;
                if (target_arr.element.mutable) {
                    if (!val_arr.element.mutable) return false;
                    switch (target_arr.element.storage) {
                        .val => |vt| {
                            if (val_arr.element.storage != .val) return false;
                            return isValTypeEquivalent(all_types, val_arr.element.storage.val, val_arr.element.ref_meta, 0, 0, all_types, vt, target_arr.element.ref_meta, 0, 0);
                        },
                        .i8 => return val_arr.element.storage == .i8,
                        .i16 => return val_arr.element.storage == .i16,
                    }
                } else {
                    if (val_arr.element.mutable) return false;
                    switch (target_arr.element.storage) {
                        .val => |target_vt| {
                            if (val_arr.element.storage != .val) return false;
                            return isValTypeSubtype(val_arr.element.storage.val, val_arr.element.ref_meta, target_vt, target_arr.element.ref_meta, all_types, all_types);
                        },
                        .i8 => return val_arr.element.storage == .i8,
                        .i16 => return val_arr.element.storage == .i16,
                    }
                }
            },
            .func => |val_func| {
                if (target.def != .func) return false;
                const target_func = target.def.func;
                if (val_func.params.len != target_func.params.len or val_func.results.len != target_func.results.len) return false;
                for (target_func.params, 0..) |t_param, i| {
                    if (!isValTypeSubtype(t_param, target_func.paramMetaAt(i), val_func.params[i], val_func.paramMetaAt(i), all_types, all_types)) return false;
                }
                for (val_func.results, 0..) |v_res, i| {
                    if (!isValTypeSubtype(v_res, val_func.resultMetaAt(i), target_func.results[i], target_func.resultMetaAt(i), all_types, all_types)) return false;
                }
                return true;
            },
        }
    }

    pub fn isSubtypeOf(self: CompositeType, target: CompositeType, all_types: []const CompositeType) bool {
        return self.isSubtypeOfBounded(target, all_types, 64);
    }

    fn isSubtypeOfBounded(self: CompositeType, target: CompositeType, all_types: []const CompositeType, remaining_depth: u32) bool {
        if (self.equalsComposite(target)) return true;

        // O(1) Display Vector Check
        if (self.display_vector.len > 0 and target.display_vector.len > 0) {
            const target_depth = target.display_vector.len - 1;
            if (self.display_vector.len > target_depth) {
                if (self.display_vector[target_depth] == target.display_vector[target_depth]) {
                    return true;
                }
            }
        }

        if (remaining_depth > 0) {
            for (self.super_types) |st_idx| {
                if (st_idx < all_types.len) {
                    if (all_types[st_idx].isSubtypeOfBounded(target, all_types, remaining_depth - 1)) return true;
                }
            }
        }
        return false;
    }
};

/// Control block types.
pub const BlockType = union(enum) {
    empty,
    type: ValType,
    index: u32,
};

/// Representation of runtime values.
pub const Value = union(enum) {
    i32: i32,
    i64: i64,
    f32: f32,
    f64: f64,
    v128: u128,
    funcref: ?u32,
    externref: ?u32,
    anyref: ?*anyopaque,
    eqref: ?*anyopaque,
    i31ref: u31,
    structref: ?*anyopaque,
    arrayref: ?*anyopaque,
    contref: ?*anyopaque,

    pub fn getType(self: Value) ValType {
        return switch (self) {
            .i32 => .i32,
            .i64 => .i64,
            .f32 => .f32,
            .f64 => .f64,
            .v128 => .v128,
            .funcref => .funcref,
            .externref => .externref,
            .anyref => .anyref,
            .eqref => .eqref,
            .i31ref => .i31ref,
            .structref => .structref,
            .arrayref => .arrayref,
            .contref => .contref,
        };
    }
};
