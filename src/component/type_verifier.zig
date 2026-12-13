const std = @import("std");
const component = @import("../component.zig");
const ComponentType = component.ComponentType;

/// Nominal and Structural Subtyping Verifier for Component Model Interfaces
pub const TypeVerifier = struct {
    pub const max_nesting_depth: usize = 64;

    pub const FuncSignature = struct {
        params: []const ComponentType,
        results: []const ComponentType,
    };

    fn hasDuplicateNames(names: []const []const u8) bool {
        for (names, 0..) |a, i| {
            for (names[i + 1 ..]) |b| {
                if (std.mem.eql(u8, a, b)) return true;
            }
        }
        return false;
    }

    pub fn validateType(comp_type: ComponentType) !void {
        try validateTypeDepth(comp_type, 0);
        _ = comp_type.getLayoutChecked() catch return error.LayoutOverflow;
    }

    fn validateTypeDepth(comp_type: ComponentType, depth: usize) !void {
        if (depth > max_nesting_depth) return error.TypeNestingTooDeep;
        switch (comp_type) {
            .primitive, .own, .borrow => {},
            .list => |l| try validateTypeDepth(l.element.*, depth + 1),
            .option => |o| try validateTypeDepth(o.inner.*, depth + 1),
            .tuple => |t| {
                for (t.fields) |ft| try validateTypeDepth(ft, depth + 1);
            },
            .record => |r| {
                for (r.fields, 0..) |f, i| {
                    for (r.fields[i + 1 ..]) |other| {
                        if (std.mem.eql(u8, f.name, other.name)) return error.DuplicateFieldName;
                    }
                    try validateTypeDepth(f.type, depth + 1);
                }
            },
            .variant => |v| {
                if (v.cases.len == 0) return error.EmptyVariant;
                for (v.cases, 0..) |c, i| {
                    for (v.cases[i + 1 ..]) |other| {
                        if (std.mem.eql(u8, c.name, other.name)) return error.DuplicateVariantCase;
                    }
                    if (c.type) |ct| try validateTypeDepth(ct, depth + 1);
                }
            },
            .result => |res| {
                if (res.ok) |ok_t| try validateTypeDepth(ok_t.*, depth + 1);
                if (res.err) |err_t| try validateTypeDepth(err_t.*, depth + 1);
            },
            .flags => |f| {
                if (hasDuplicateNames(f.names)) return error.DuplicateFlagName;
            },
            .@"enum" => |e| {
                if (e.names.len == 0) return error.EmptyEnum;
                if (hasDuplicateNames(e.names)) return error.DuplicateEnumCase;
            },
        }
    }

    pub fn validateComponent(comp: *const component.Component) !void {
        for (comp.type_defs.items) |td| {
            switch (td) {
                .value => |t| try validateType(t),
                .func => |ft| {
                    for (ft.params) |p| {
                        if (p == .direct) try validateType(p.direct);
                    }
                    for (ft.results) |r| {
                        if (r == .direct) try validateType(r.direct);
                    }
                },
            }
        }
        for (comp.instances.items) |inst| {
            if (inst.module_idx >= comp.modules.items.len) return error.InvalidModuleIndex;
        }
    }

    /// Checks function signature subtyping: contravariant parameters, covariant results.
    pub fn isFuncSubtype(expected: FuncSignature, actual: FuncSignature) bool {
        if (expected.params.len != actual.params.len) return false;
        if (expected.results.len != actual.results.len) return false;
        for (expected.params, actual.params) |ep, ap| {
            validateType(ep) catch return false;
            validateType(ap) catch return false;
            if (!isSubtype(ap, ep)) return false;
        }
        for (expected.results, actual.results) |er, ar| {
            validateType(er) catch return false;
            validateType(ar) catch return false;
            if (!isSubtype(er, ar)) return false;
        }
        return true;
    }

    /// Verifies if expected ComponentType is structurally compatible with provided ComponentType
    pub fn isSubtype(expected: ComponentType, actual: ComponentType) bool {
        return isSubtypeDepth(expected, actual, 0);
    }

    fn isSubtypeDepth(expected: ComponentType, actual: ComponentType, depth: usize) bool {
        if (depth > max_nesting_depth) return false;
        switch (expected) {
            .primitive => |p1| switch (actual) {
                .primitive => |p2| return p1 == p2,
                else => return false,
            },
            .own => |r1| switch (actual) {
                .own => |r2| return r1 == r2,
                else => return false,
            },
            .borrow => |r1| switch (actual) {
                .borrow => |r2| return r1 == r2,
                else => return false,
            },
            .tuple => |t1| switch (actual) {
                .tuple => |t2| {
                    if (t1.fields.len != t2.fields.len) return false;
                    for (t1.fields, t2.fields) |f1, f2| {
                        if (!isSubtypeDepth(f1, f2, depth + 1)) return false;
                    }
                    return true;
                },
                else => return false,
            },
            .record => |r1| switch (actual) {
                .record => |r2| {
                    if (r1.fields.len != r2.fields.len) return false;
                    for (r1.fields, r2.fields) |f1, f2| {
                        if (!std.mem.eql(u8, f1.name, f2.name)) return false;
                        if (!isSubtypeDepth(f1.type, f2.type, depth + 1)) return false;
                    }
                    return true;
                },
                else => return false,
            },
            .variant => |v1| switch (actual) {
                .variant => |v2| {
                    if (v1.cases.len != v2.cases.len) return false;
                    for (v1.cases, v2.cases) |c1, c2| {
                        if (!std.mem.eql(u8, c1.name, c2.name)) return false;
                        if (c1.type != null and c2.type != null) {
                            if (!isSubtypeDepth(c1.type.?, c2.type.?, depth + 1)) return false;
                        } else if (c1.type != null or c2.type != null) {
                            return false;
                        }
                    }
                    return true;
                },
                else => return false,
            },
            .option => |o1| switch (actual) {
                .option => |o2| return isSubtypeDepth(o1.inner.*, o2.inner.*, depth + 1),
                else => return false,
            },
            .result => |res1| switch (actual) {
                .result => |res2| {
                    const ok_compat = if (res1.ok != null and res2.ok != null)
                        isSubtypeDepth(res1.ok.?.*, res2.ok.?.*, depth + 1)
                    else
                        (res1.ok == null and res2.ok == null);
                    const err_compat = if (res1.err != null and res2.err != null)
                        isSubtypeDepth(res1.err.?.*, res2.err.?.*, depth + 1)
                    else
                        (res1.err == null and res2.err == null);
                    return ok_compat and err_compat;
                },
                else => return false,
            },
            .list => |l1| switch (actual) {
                .list => |l2| return isSubtypeDepth(l1.element.*, l2.element.*, depth + 1),
                else => return false,
            },
            .flags => |f1| switch (actual) {
                .flags => |f2| {
                    if (f1.names.len != f2.names.len) return false;
                    for (f1.names, f2.names) |n1, n2| {
                        if (!std.mem.eql(u8, n1, n2)) return false;
                    }
                    return true;
                },
                else => return false,
            },
            .@"enum" => |e1| switch (actual) {
                .@"enum" => |e2| {
                    if (e1.names.len != e2.names.len) return false;
                    for (e1.names, e2.names) |n1, n2| {
                        if (!std.mem.eql(u8, n1, n2)) return false;
                    }
                    return true;
                },
                else => return false,
            },
        }
    }
};

test "TypeVerifier: checks structural compatibility including resources and tuples" {
    const t_i32 = ComponentType{ .primitive = .s32 };
    const t_i32_dup = ComponentType{ .primitive = .s32 };
    const t_u32 = ComponentType{ .primitive = .u32 };

    try std.testing.expect(TypeVerifier.isSubtype(t_i32, t_i32_dup));
    try std.testing.expect(!TypeVerifier.isSubtype(t_i32, t_u32));

    const own1 = ComponentType{ .own = 1 };
    const own1_dup = ComponentType{ .own = 1 };
    const own2 = ComponentType{ .own = 2 };
    const borrow1 = ComponentType{ .borrow = 1 };
    const borrow1_dup = ComponentType{ .borrow = 1 };

    try std.testing.expect(TypeVerifier.isSubtype(own1, own1_dup));
    try std.testing.expect(!TypeVerifier.isSubtype(own1, own2));
    try std.testing.expect(!TypeVerifier.isSubtype(own1, borrow1));
    try std.testing.expect(TypeVerifier.isSubtype(borrow1, borrow1_dup));

    const tup1 = ComponentType{ .tuple = .{ .fields = &.{ t_i32, own1 } } };
    const tup2 = ComponentType{ .tuple = .{ .fields = &.{ t_i32_dup, own1_dup } } };
    const tup3 = ComponentType{ .tuple = .{ .fields = &.{ t_i32, own2 } } };
    try std.testing.expect(TypeVerifier.isSubtype(tup1, tup2));
    try std.testing.expect(!TypeVerifier.isSubtype(tup1, tup3));
}
