const std = @import("std");
const zygos = @import("zygos");
const types = zygos.types;
const Value = types.Value;

pub const SpecNanKind = enum {
    canonical,
    arithmetic,
};

pub const SpecValue = union(enum) {
    i32: i32,
    i64: i64,
    f32: union(enum) {
        val: f32,
        nan: SpecNanKind,
    },
    f64: union(enum) {
        val: f64,
        nan: SpecNanKind,
    },
    v128: u128,
    null_ref: types.RefType,
    func_ref: ?u32,
    extern_ref: ?u32,
    /// Spec JSON assertion pattern for `(ref.null)`: a null reference of
    /// any kind. The JSON form carries neither a value nor a heap type.
    any_null_ref: void,
    /// Spec JSON assertion pattern for `(ref.func)`: any non-null function
    /// reference. The concrete function cannot be named across instances,
    /// so the JSON form carries no value.
    any_func_ref: void,
    /// What `{"type": "exnref", "value": "null"}`, a valued
    /// `{"type": "nullexnref", "value": "null"}` and a bare
    /// `{"type": "nullexnref"}` all denote: the null of the exception
    /// hierarchy. Exception references are represented at runtime as a
    /// null `anyref` value, so comparisons go through that form.
    any_exn_ref: void,
    /// What a bare `{"type": "nullref"}` and a valued
    /// `{"type": "nullref", "value": "null"}` denote: the null of the
    /// `none` bottom type. The heap-type decoder boxes the bottom
    /// types by hierarchy (none -> anyref, nofunc -> funcref,
    /// noextern -> externref), so this null is an `anyref` null at
    /// runtime, and the comparison names exactly that -- a null of
    /// another hierarchy does not match.
    null_none_ref: void,
};

pub const JsonValueSpec = struct {
    type: []const u8,
    lane_type: ?[]const u8 = null,
    value: ?std.json.Value = null,
};

pub const JsonActionSpec = struct {
    type: []const u8,
    field: ?[]const u8 = null,
    module: ?[]const u8 = null,
    args: ?[]const JsonValueSpec = null,
};

pub const JsonCommandSpec = struct {
    type: []const u8,
    line: ?u32 = null,
    name: ?[]const u8 = null,
    filename: ?[]const u8 = null,
    module_type: ?[]const u8 = null,
    text: ?[]const u8 = null,
    as: ?[]const u8 = null,
    module: ?[]const u8 = null,
    instance: ?[]const u8 = null,
    action: ?JsonActionSpec = null,
    expected: ?[]const JsonValueSpec = null,
};

pub const JsonSpecManifest = struct {
    source_filename: ?[]const u8 = null,
    commands: []const JsonCommandSpec = &.{},
};

pub fn parseJsonSpecValue(spec: JsonValueSpec) !SpecValue {
    const vstr: ?[]const u8 = if (spec.value) |v| (if (v == .string) v.string else null) else null;
    if (std.mem.eql(u8, spec.type, "i32")) {
        const str = vstr orelse return error.MissingValue;
        if (std.mem.startsWith(u8, str, "-")) {
            const v = try std.fmt.parseInt(i32, str, 10);
            return SpecValue{ .i32 = v };
        }
        if (std.mem.startsWith(u8, str, "0x")) {
            const v = try std.fmt.parseInt(u32, str[2..], 16);
            return SpecValue{ .i32 = @bitCast(v) };
        }
        const v = try std.fmt.parseInt(u32, str, 10);
        return SpecValue{ .i32 = @bitCast(v) };
    } else if (std.mem.eql(u8, spec.type, "i64")) {
        const str = vstr orelse return error.MissingValue;
        if (std.mem.startsWith(u8, str, "-")) {
            const v = try std.fmt.parseInt(i64, str, 10);
            return SpecValue{ .i64 = v };
        }
        if (std.mem.startsWith(u8, str, "0x")) {
            const v = try std.fmt.parseInt(u64, str[2..], 16);
            return SpecValue{ .i64 = @bitCast(v) };
        }
        const v = try std.fmt.parseInt(u64, str, 10);
        return SpecValue{ .i64 = @bitCast(v) };
    } else if (std.mem.eql(u8, spec.type, "f32")) {
        const str = vstr orelse return error.MissingValue;
        if (std.mem.eql(u8, str, "nan:canonical")) {
            return SpecValue{ .f32 = .{ .nan = .canonical } };
        }
        if (std.mem.eql(u8, str, "nan:arithmetic")) {
            return SpecValue{ .f32 = .{ .nan = .arithmetic } };
        }
        if (std.mem.startsWith(u8, str, "0x")) {
            const bits = try std.fmt.parseInt(u32, str[2..], 16);
            return SpecValue{ .f32 = .{ .val = @bitCast(bits) } };
        }
        if (std.fmt.parseInt(u32, str, 10)) |bits| {
            return SpecValue{ .f32 = .{ .val = @bitCast(bits) } };
        } else |_| {
            const v = try std.fmt.parseFloat(f32, str);
            return SpecValue{ .f32 = .{ .val = v } };
        }
    } else if (std.mem.eql(u8, spec.type, "f64")) {
        const str = vstr orelse return error.MissingValue;
        if (std.mem.eql(u8, str, "nan:canonical")) {
            return SpecValue{ .f64 = .{ .nan = .canonical } };
        }
        if (std.mem.eql(u8, str, "nan:arithmetic")) {
            return SpecValue{ .f64 = .{ .nan = .arithmetic } };
        }
        if (std.mem.startsWith(u8, str, "0x")) {
            const bits = try std.fmt.parseInt(u64, str[2..], 16);
            return SpecValue{ .f64 = .{ .val = @bitCast(bits) } };
        }
        if (std.fmt.parseInt(u64, str, 10)) |bits| {
            return SpecValue{ .f64 = .{ .val = @bitCast(bits) } };
        } else |_| {
            const v = try std.fmt.parseFloat(f64, str);
            return SpecValue{ .f64 = .{ .val = v } };
        }
    } else if (std.mem.eql(u8, spec.type, "v128")) {
        const lanes = if (spec.value) |v| (if (v == .array) v.array.items else return error.MissingValue) else return error.MissingValue;
        const lane_name = spec.lane_type orelse return error.MissingValue;
        const lane_bits: u8 = if (std.mem.eql(u8, lane_name, "i8"))
            8
        else if (std.mem.eql(u8, lane_name, "i16"))
            16
        else if (std.mem.eql(u8, lane_name, "i32") or std.mem.eql(u8, lane_name, "f32"))
            32
        else if (std.mem.eql(u8, lane_name, "i64") or std.mem.eql(u8, lane_name, "f64"))
            64
        else
            return error.UnsupportedType;
        if (lanes.len * lane_bits != 128) return error.UnsupportedType;
        var packed_value: u128 = 0;
        for (lanes, 0..) |item, idx| {
            if (item != .string) return error.UnsupportedType;
            if (std.mem.startsWith(u8, item.string, "nan:")) return error.UnsupportedType;
            const lane_val = try std.fmt.parseInt(u64, item.string, 10);
            if (lane_bits < 64 and (lane_val >> @intCast(lane_bits)) != 0) return error.UnsupportedType;
            packed_value |= @as(u128, lane_val) << @intCast(idx * lane_bits);
        }
        return SpecValue{ .v128 = packed_value };
    } else if (std.mem.eql(u8, spec.type, "refnull")) {
        // The `(ref.null)` assertion pattern: a null reference of any
        // kind. The JSON form names no heap type; a value, when one is
        // present at all, can only be "null".
        if (vstr) |str| {
            if (!std.mem.eql(u8, str, "null")) return error.UnsupportedType;
        }
        return SpecValue{ .any_null_ref = {} };
    } else if (std.mem.eql(u8, spec.type, "exnref")) {
        // `exnref` has no bare pattern in the spec JSON: the value is
        // always present, and "null" is the only representable one --
        // the runner has no host exception references to hand out.
        const str = vstr orelse return error.MissingValue;
        if (!std.mem.eql(u8, str, "null")) return error.UnsupportedType;
        return SpecValue{ .any_exn_ref = {} };
    } else if (std.mem.eql(u8, spec.type, "nullexnref")) {
        // Bare `nullexnref` is the `(ref.null exn)` pattern; with a
        // value present it must be "null", like `refnull` above.
        if (vstr) |str| {
            if (!std.mem.eql(u8, str, "null")) return error.UnsupportedType;
        }
        return SpecValue{ .any_exn_ref = {} };
    } else if (std.mem.eql(u8, spec.type, "anyref")) {
        // `anyref` has no bare pattern in the spec JSON: the value is
        // always present, and "null" is the only representable one --
        // the runner has no host any references to hand out.
        const str = vstr orelse return error.MissingValue;
        if (!std.mem.eql(u8, str, "null")) return error.UnsupportedType;
        return SpecValue{ .null_ref = .anyref };
    } else if (std.mem.eql(u8, spec.type, "nullref")) {
        // Bare `nullref` is the `(ref.null none)` pattern; with a
        // value present it must be "null", like `refnull` above.
        if (vstr) |str| {
            if (!std.mem.eql(u8, str, "null")) return error.UnsupportedType;
        }
        return SpecValue{ .null_none_ref = {} };
    } else if (std.mem.eql(u8, spec.type, "nullfuncref")) {
        // Bare `nullfuncref` is the `(ref.null nofunc)` pattern; the
        // decoder boxes it as a funcref, so it shares the `.null_ref`
        // funcref form. A value, when present, must be "null".
        if (vstr) |str| {
            if (!std.mem.eql(u8, str, "null")) return error.UnsupportedType;
        }
        return SpecValue{ .null_ref = .funcref };
    } else if (std.mem.eql(u8, spec.type, "nullexternref")) {
        // Bare `nullexternref` is the `(ref.null noextern)` pattern;
        // the decoder boxes it as an externref, so it shares the
        // `.null_ref` externref form. A value, when present, must be
        // "null".
        if (vstr) |str| {
            if (!std.mem.eql(u8, str, "null")) return error.UnsupportedType;
        }
        return SpecValue{ .null_ref = .externref };
    } else if (std.mem.eql(u8, spec.type, "externref")) {
        const str = vstr orelse return error.MissingValue;
        if (std.mem.eql(u8, str, "null")) {
            return SpecValue{ .null_ref = .externref };
        }
        if (std.fmt.parseInt(u32, str, 10)) |val| {
            return SpecValue{ .extern_ref = val };
        } else |_| {
            return SpecValue{ .null_ref = .externref };
        }
    } else if (std.mem.eql(u8, spec.type, "funcref")) {
        // No value at all is the `(ref.func)` assertion pattern: any
        // non-null function reference.
        const str = vstr orelse return SpecValue{ .any_func_ref = {} };
        if (std.mem.eql(u8, str, "null")) {
            return SpecValue{ .null_ref = .funcref };
        }
        if (std.fmt.parseInt(u32, str, 10)) |val| {
            return SpecValue{ .func_ref = val };
        } else |_| {
            return SpecValue{ .null_ref = .funcref };
        }
    }
    return error.UnsupportedType;
}

pub fn compareValues(act: Value, exp: SpecValue) bool {
    switch (exp) {
        .i32 => |v| return act == .i32 and act.i32 == v,
        .i64 => |v| return act == .i64 and act.i64 == v,
        .f32 => |v| {
            if (act != .f32) return false;
            switch (v) {
                .val => |f| {
                    if (std.math.isNan(f)) return std.math.isNan(act.f32);
                    return @as(u32, @bitCast(act.f32)) == @as(u32, @bitCast(f));
                },
                .nan => |nan_kind| {
                    if (!std.math.isNan(act.f32)) return false;
                    const bits = @as(u32, @bitCast(act.f32));
                    const is_quiet = (bits & 0x00400000) != 0;
                    if (nan_kind == .canonical) {
                        return is_quiet and (bits & 0x003FFFFF) == 0;
                    } else {
                        return is_quiet;
                    }
                },
            }
        },
        .f64 => |v| {
            if (act != .f64) return false;
            switch (v) {
                .val => |f| {
                    if (std.math.isNan(f)) return std.math.isNan(act.f64);
                    return @as(u64, @bitCast(act.f64)) == @as(u64, @bitCast(f));
                },
                .nan => |nan_kind| {
                    if (!std.math.isNan(act.f64)) return false;
                    const bits = @as(u64, @bitCast(act.f64));
                    const is_quiet = (bits & 0x0008000000000000) != 0;
                    if (nan_kind == .canonical) {
                        return is_quiet and (bits & 0x0007FFFFFFFFFFFF) == 0;
                    } else {
                        return is_quiet;
                    }
                },
            }
        },
        .v128 => |v| return act == .v128 and act.v128 == v,
        .null_ref => |r| {
            return switch (r) {
                .funcref => act == .funcref and act.funcref == null,
                .externref => act == .externref and act.externref == null,
                .anyref => act == .anyref and act.anyref == null,
                .eqref => act == .eqref and act.eqref == null,
                .i31ref => act == .i31ref and act.i31ref == 0,
                .structref => act == .structref and act.structref == null,
                .arrayref => act == .arrayref and act.arrayref == null,
                .contref => act == .contref and act.contref == null,
            };
        },
        .any_null_ref => {
            return switch (act) {
                .funcref => act.funcref == null,
                .externref => act.externref == null,
                .anyref => act.anyref == null,
                .eqref => act.eqref == null,
                .i31ref => act.i31ref == 0,
                .structref => act.structref == null,
                .arrayref => act.arrayref == null,
                .contref => act.contref == null,
                else => false,
            };
        },
        .any_func_ref => {
            return act == .funcref and act.funcref != null;
        },
        .any_exn_ref => {
            return act == .anyref and act.anyref == null;
        },
        .null_none_ref => {
            return act == .anyref and act.anyref == null;
        },
        .func_ref => |maybe_addr| {
            return act == .funcref and act.funcref == maybe_addr;
        },
        .extern_ref => |maybe_addr| {
            return act == .externref and act.externref == maybe_addr;
        },
    }
}

pub fn toRuntimeValue(spec_val: SpecValue) Value {
    return switch (spec_val) {
        .i32 => |v| .{ .i32 = v },
        .i64 => |v| .{ .i64 = v },
        .f32 => |v| .{ .f32 = switch (v) {
            .val => |f| f,
            .nan => @bitCast(@as(u32, 0x7FC00000)),
        } },
        .f64 => |v| .{ .f64 = switch (v) {
            .val => |f| f,
            .nan => @bitCast(@as(u64, 0x7FF8000000000000)),
        } },
        .v128 => |v| .{ .v128 = v },
        // Each hierarchy converts to its own null -- the same table
        // `compareValues` matches against. The switch is exhaustive
        // on purpose: a future RefType variant must name its null
        // here instead of falling through to another hierarchy's.
        .null_ref => |r| switch (r) {
            .funcref => .{ .funcref = null },
            .externref => .{ .externref = null },
            .anyref => .{ .anyref = null },
            .eqref => .{ .eqref = null },
            .i31ref => .{ .i31ref = 0 },
            .structref => .{ .structref = null },
            .arrayref => .{ .arrayref = null },
            .contref => .{ .contref = null },
        },
        .func_ref => |addr| .{ .funcref = addr },
        .extern_ref => |addr| .{ .externref = addr },
        // Assertion patterns are not concrete values and never appear in
        // argument position in the spec JSON (arguments always carry a
        // value); the conversion stays total by mapping each pattern to
        // the null reference of its hierarchy, like the `.null_ref` arm
        // above.
        .any_null_ref => .{ .funcref = null },
        .any_func_ref => .{ .funcref = null },
        .any_exn_ref => .{ .anyref = null },
        .null_none_ref => .{ .anyref = null },
    };
}
