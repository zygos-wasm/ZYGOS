//! Regression tests for the element-segment placeholder index.
//!
//! For expression-form element segments (kinds 4-7) the decoder stores
//! the item expressions in init_exprs and writes a placeholder index 0
//! into the parallel func_indices array for every item that is not a
//! ref.func. validateElements range-checked every non-null entry of
//! func_indices against the module's function count, so an item that
//! reads a defined global (global.get) in a module with zero functions
//! was rejected (0 >= 0), even though the item carries no function
//! index at all. The range check now applies only to index-form
//! segments (kinds 0-3), whose func_indices are real; expression-form
//! items are validated expression by expression by
//! validateConstExprEx, which range-checks ref.func operands itself.
//!
//! The probes were generated from the spec encoding and verified by
//! independent decode-back and by two independent engines (wasmtime
//! 46.0.1 in its spec-suite proposal configuration, and V8); generator,
//! modules and oracle logs are preserved with the front's corpus in
//! the builder workspace.

const std = @import("std");
const zygos = @import("zygos");

// (module (table 1 funcref) (global funcref (ref.null func))
//   (elem (i32.const 0) funcref (item (global.get 0))))
// The preserved 33-byte minimal: an expression-form element item that
// reads a defined global, in a module with ZERO functions. The decoder
// stores placeholder index 0 for the item and the func_indices mesh
// rejected it (0 >= counts.funcs == 0).
const minimal_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x06, 0x06,
    0x01, 0x70, 0x00, 0xd0, 0x70, 0x0b, 0x09, 0x09, 0x01, 0x04, 0x41, 0x00, 0x0b, 0x01, 0x23, 0x00,
    0x0b,
};

// (module (global funcref (ref.null func))
//   (elem funcref (item (global.get 0))))
// Passive expression segment (kind 5), same item shape, no functions.
const passive_expr_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x06, 0x06, 0x01, 0x70, 0x00, 0xd0, 0x70, 0x0b,
    0x09, 0x07, 0x01, 0x05, 0x70, 0x01, 0x23, 0x00, 0x0b,
};

// (module (global funcref (ref.null func))
//   (elem declare funcref (item (global.get 0))))
// Declarative expression segment (kind 7), same item shape.
const declarative_expr_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x06, 0x06, 0x01, 0x70, 0x00, 0xd0, 0x70, 0x0b,
    0x09, 0x07, 0x01, 0x07, 0x70, 0x01, 0x23, 0x00, 0x0b,
};

// (module (table 1 funcref) (global funcref (ref.null func))
//   (elem (table 0) (i32.const 0) funcref (item (global.get 0))))
// Active expression segment with an explicit table index (kind 6).
const active6_expr_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x06, 0x06,
    0x01, 0x70, 0x00, 0xd0, 0x70, 0x0b, 0x09, 0x0b, 0x01, 0x06, 0x00, 0x41, 0x00, 0x0b, 0x70, 0x01,
    0x23, 0x00, 0x0b,
};

// (module (global externref (ref.null extern))
//   (elem externref (item (global.get 0))))
// Passive expression segment over externref (kind 5): the placeholder
// path is not funcref-specific.
const externref_expr_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x06, 0x06, 0x01, 0x6f, 0x00, 0xd0, 0x6f, 0x0b,
    0x09, 0x07, 0x01, 0x05, 0x6f, 0x01, 0x23, 0x00, 0x0b,
};

// (module (type () -> i32) (func (result i32) i32.const 42)
//   (func (result i32) i32.const 43)
//   (func (export "run") (result i32) i32.const 0 (call_indirect))
//   (table 1 funcref) (global funcref (ref.func 1))
//   (elem (i32.const 0) funcref (item (global.get 0))))
// The item expression evaluates to function 1 (returns 43). Reading
// the placeholder as an index would land function 0 (returns 42), so
// run() == 43 pins that instantiation evaluates the item expression.
const functional_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03,
    0x04, 0x03, 0x00, 0x00, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x06, 0x06, 0x01, 0x70, 0x00,
    0xd2, 0x01, 0x0b, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x02, 0x09, 0x09, 0x01, 0x04,
    0x41, 0x00, 0x0b, 0x01, 0x23, 0x00, 0x0b, 0x0a, 0x13, 0x03, 0x04, 0x00, 0x41, 0x2a, 0x0b, 0x04,
    0x00, 0x41, 0x2b, 0x0b, 0x07, 0x00, 0x41, 0x00, 0x11, 0x00, 0x00, 0x0b,
};

// (module (table 1 funcref) (elem (i32.const 0) 0))
// Index-form segment (kind 0) naming function 0 in a module with zero
// functions: out of range, must stay rejected.
const neg_kind0_nofunc_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x09, 0x07,
    0x01, 0x00, 0x41, 0x00, 0x0b, 0x01, 0x00,
};

// (module (func) (table 1 funcref) (elem (i32.const 0) 1))
// Index-form segment (kind 0) naming function 1 in a module with one
// function: out of range, must stay rejected.
const neg_kind0_onefunc_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
    0x01, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x09, 0x07, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x01,
    0x01, 0x0a, 0x04, 0x01, 0x02, 0x00, 0x0b,
};

// (module (elem declare func 0))
// Declarative index-form segment (kind 3), zero functions.
const neg_kind3_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x09, 0x05, 0x01, 0x03, 0x00, 0x01, 0x00,
};

// (module (elem func 0))
// Passive index-form segment (kind 1), zero functions.
const neg_kind1_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x09, 0x05, 0x01, 0x01, 0x00, 0x01, 0x00,
};

// (module (func) (table 1 funcref)
//   (elem (i32.const 0) funcref (item (ref.func 5))))
// Expression-form item naming function 5 in a module with one
// function: out of range, must stay rejected.
const neg_reffunc_oob_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
    0x01, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x09, 0x09, 0x01, 0x04, 0x41, 0x00, 0x0b, 0x01,
    0xd2, 0x05, 0x0b, 0x0a, 0x04, 0x01, 0x02, 0x00, 0x0b,
};

// (module (table 1 funcref) (global funcref (ref.null func))
//   (elem (i32.const 0) funcref (item (global.get 1))))
// Item reads global 1 in a module with one global: out of range.
const neg_globalget_oob_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x06, 0x06,
    0x01, 0x70, 0x00, 0xd0, 0x70, 0x0b, 0x09, 0x09, 0x01, 0x04, 0x41, 0x00, 0x0b, 0x01, 0x23, 0x01,
    0x0b,
};

// (module (table 1 funcref) (global i32 (i32.const 0))
//   (elem (i32.const 0) funcref (item (global.get 0))))
// Item reads an i32 global into a funcref segment: type mismatch.
const neg_globalget_type_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x06, 0x06,
    0x01, 0x7f, 0x00, 0x41, 0x00, 0x0b, 0x09, 0x09, 0x01, 0x04, 0x41, 0x00, 0x0b, 0x01, 0x23, 0x00,
    0x0b,
};

// (module (table 1 funcref) (global (mut funcref) (ref.null func))
//   (elem (i32.const 0) funcref (item (global.get 0))))
// Item reads a MUTABLE global: constant expressions may only read
// immutable globals, must stay rejected.
const neg_globalget_mut_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x06, 0x06,
    0x01, 0x70, 0x01, 0xd0, 0x70, 0x0b, 0x09, 0x09, 0x01, 0x04, 0x41, 0x00, 0x0b, 0x01, 0x23, 0x00,
    0x0b,
};

// (module (table 1 funcref) (elem (table 0) (i32.const 0) func 0))
// Index-form segment with explicit table index (kind 2), zero
// functions: out of range, must stay rejected.
const neg_kind2_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x09, 0x09,
    0x01, 0x02, 0x00, 0x41, 0x00, 0x0b, 0x00, 0x01, 0x00,
};

// (module (table 1 funcref)
//   (elem (i32.const 0) funcref (item (ref.null func))))
// Control: a null item in a module with zero functions passed before
// the correction (the mesh skipped nulls) and must keep passing.
const ctrl_refnull_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x09, 0x09,
    0x01, 0x04, 0x41, 0x00, 0x0b, 0x01, 0xd0, 0x70, 0x0b,
};

// (module (func) (table 1 funcref)
//   (elem (i32.const 0) funcref (item (ref.func 0))))
// Control: an in-range ref.func item passed before and must keep
// passing.
const ctrl_reffunc_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
    0x01, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x09, 0x09, 0x01, 0x04, 0x41, 0x00, 0x0b, 0x01,
    0xd2, 0x00, 0x0b, 0x0a, 0x04, 0x01, 0x02, 0x00, 0x0b,
};

// (module (func) (table 1 funcref) (elem (i32.const 0) 0))
// Control: an in-range index-form item -- the range check's legitimate
// path, pinned positively.
const ctrl_kind0_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
    0x01, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x09, 0x07, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x01,
    0x00, 0x0a, 0x04, 0x01, 0x02, 0x00, 0x0b,
};

fn expectValidatesAndInstantiates(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var mod = try zygos.parseAndValidate(allocator, bytes);
    defer mod.deinit();
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
}

test "elem placeholder: global.get item in a module without functions validates and instantiates" {
    try expectValidatesAndInstantiates(std.testing.allocator, &minimal_bytes);
}

test "elem placeholder: passive expression segment with global.get item validates" {
    try expectValidatesAndInstantiates(std.testing.allocator, &passive_expr_bytes);
}

test "elem placeholder: declarative expression segment with global.get item validates" {
    try expectValidatesAndInstantiates(std.testing.allocator, &declarative_expr_bytes);
}

test "elem placeholder: active kind 6 expression segment with global.get item validates" {
    try expectValidatesAndInstantiates(std.testing.allocator, &active6_expr_bytes);
}

test "elem placeholder: externref expression segment with global.get item validates" {
    try expectValidatesAndInstantiates(std.testing.allocator, &externref_expr_bytes);
}

test "elem placeholder: instantiated item is the evaluated expression, not the placeholder" {
    const allocator = std.testing.allocator;
    var mod = try zygos.parseAndValidate(allocator, &functional_bytes);
    defer mod.deinit();
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    // "run" is function index 2; it call_indirects table[0].
    var out: [1]zygos.Value = .{.{ .i32 = 0 }};
    try inst.invokeFunctionIdx(2, &.{}, &out);
    try std.testing.expectEqual(@as(i32, 43), out[0].i32);
}

test "elem placeholder: kind 0 index out of range without functions stays rejected" {
    try std.testing.expectError(
        error.ValidationError,
        zygos.parseAndValidate(std.testing.allocator, &neg_kind0_nofunc_bytes),
    );
}

test "elem placeholder: kind 0 index out of range with one function stays rejected" {
    try std.testing.expectError(
        error.ValidationError,
        zygos.parseAndValidate(std.testing.allocator, &neg_kind0_onefunc_bytes),
    );
}

test "elem placeholder: kind 3 index out of range stays rejected" {
    try std.testing.expectError(
        error.ValidationError,
        zygos.parseAndValidate(std.testing.allocator, &neg_kind3_bytes),
    );
}

test "elem placeholder: kind 1 index out of range stays rejected" {
    try std.testing.expectError(
        error.ValidationError,
        zygos.parseAndValidate(std.testing.allocator, &neg_kind1_bytes),
    );
}

test "elem placeholder: kind 2 index out of range stays rejected" {
    try std.testing.expectError(
        error.ValidationError,
        zygos.parseAndValidate(std.testing.allocator, &neg_kind2_bytes),
    );
}

test "elem placeholder: ref.func item out of range stays rejected" {
    try std.testing.expectError(
        error.ValidationError,
        zygos.parseAndValidate(std.testing.allocator, &neg_reffunc_oob_bytes),
    );
}

test "elem placeholder: global.get item out of range stays rejected" {
    try std.testing.expectError(
        error.ValidationError,
        zygos.parseAndValidate(std.testing.allocator, &neg_globalget_oob_bytes),
    );
}

test "elem placeholder: global.get item of the wrong type stays rejected" {
    try std.testing.expectError(
        error.TypeMismatch,
        zygos.parseAndValidate(std.testing.allocator, &neg_globalget_type_bytes),
    );
}

test "elem placeholder: global.get item of a mutable global stays rejected" {
    try std.testing.expectError(
        error.ValidationError,
        zygos.parseAndValidate(std.testing.allocator, &neg_globalget_mut_bytes),
    );
}

test "elem placeholder: ref.null item without functions still validates" {
    try expectValidatesAndInstantiates(std.testing.allocator, &ctrl_refnull_bytes);
}

test "elem placeholder: in-range ref.func item still validates" {
    try expectValidatesAndInstantiates(std.testing.allocator, &ctrl_reffunc_bytes);
}

test "elem placeholder: in-range kind 0 index still validates" {
    try expectValidatesAndInstantiates(std.testing.allocator, &ctrl_kind0_bytes);
}
