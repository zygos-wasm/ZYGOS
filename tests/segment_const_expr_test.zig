//! Regression tests for the constant-expression context of data and
//! element segment validation.
//!
//! Spec 3.0 validates the offset expressions of data and element
//! segments, and the item expressions of element segments, in the full
//! module context: a constant expression there may read any immutable
//! global of the module, imported or defined. The validator applied the
//! imported-only limit at those three sites, so spec-valid modules
//! whose segment offsets or element items read one of their own globals
//! were rejected (W3C data.wast.9/.10, elem.wast.11/.12 and
//! global.wast.50 in the characterization corpus). Table initializers
//! keep the imported-only limit and global initializers keep
//! imported-or-previously-defined; the negative controls below pin both
//! rules, plus the mutability rule, so widening the segment context
//! cannot silently widen anything else.
//!
//! The official modules are byte-identical to the W3C suite files
//! (tests/w3c_official_spec). The hand-built probes were generated from
//! the spec encoding and verified by independent decode-back; generator
//! and modules are preserved with the front's corpus in the builder
//! workspace.

const std = @import("std");
const zygos = @import("zygos");

// (module (memory 1) (global i32 (i32.const 0))
//   (data (global.get 0) "a"))
// Official data.wast binary module 9: data offset reads a defined
// immutable global.
const data9_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x06, 0x06, 0x01,
    0x7f, 0x00, 0x41, 0x00, 0x0b, 0x0b, 0x07, 0x01, 0x00, 0x23, 0x00, 0x0b, 0x01, 0x61,
};

// (module (import "spectest" "memory" (memory 1 2))
//   (import "spectest" "global_i32" (global i32))
//   (data (global.get 0) "a" "b" "cc" "ddd" "eeee" "ffffff"))
// Official data.wast binary module 8: data offset reads an IMPORTED
// global. Control: passed before the correction and must keep passing.
const data8_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x02, 0x2b, 0x02, 0x08, 0x73, 0x70, 0x65, 0x63,
    0x74, 0x65, 0x73, 0x74, 0x0a, 0x67, 0x6c, 0x6f, 0x62, 0x61, 0x6c, 0x5f, 0x69, 0x33, 0x32, 0x03,
    0x7f, 0x00, 0x08, 0x73, 0x70, 0x65, 0x63, 0x74, 0x65, 0x73, 0x74, 0x06, 0x6d, 0x65, 0x6d, 0x6f,
    0x72, 0x79, 0x02, 0x00, 0x01, 0x0b, 0x07, 0x01, 0x00, 0x23, 0x00, 0x0b, 0x01, 0x61, 0x00, 0x0b,
    0x04, 0x6e, 0x61, 0x6d, 0x65, 0x07, 0x04, 0x01, 0x00, 0x01, 0x67,
};

// Same shape as data.wast.9 but the offset is i32.const 0 instead of
// global.get 0. Control: passed before the correction and must keep
// passing.
const data9_const_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x06, 0x06, 0x01,
    0x7f, 0x00, 0x41, 0x00, 0x0b, 0x0b, 0x07, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x01, 0x61,
};

// (module (func $f) (table 1 funcref) (global i32 (i32.const 1))
//   (elem (global.get 0) $f))
// Official elem.wast binary module 11: element offset reads a defined
// immutable global.
const elem11_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
    0x01, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x06, 0x06, 0x01, 0x7f, 0x00, 0x41, 0x00, 0x0b,
    0x09, 0x07, 0x01, 0x00, 0x23, 0x00, 0x0b, 0x01, 0x00, 0x0a, 0x04, 0x01, 0x02, 0x00, 0x0b, 0x00,
    0x0b, 0x04, 0x6e, 0x61, 0x6d, 0x65, 0x01, 0x04, 0x01, 0x00, 0x01, 0x66,
};

// (module (func) (global funcref (ref.null func)) (table 1 funcref)
//   (elem (i32.const 0) funcref (item (global.get 0))))
// Hand-built: the element ITEM expression reads a defined immutable
// global. Isolates the elem item site from the offset sites.
const elem_items_defined_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
    0x01, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x06, 0x06, 0x01, 0x70, 0x00, 0xd0, 0x70, 0x0b,
    0x09, 0x09, 0x01, 0x04, 0x41, 0x00, 0x0b, 0x01, 0x23, 0x00, 0x0b, 0x0a, 0x04, 0x01, 0x02, 0x00,
    0x0b,
};

// Official global.wast binary module 50. In the .wast flow the import
// "G"."g" is registered with value 4 (global.wast:630); the file's own
// assert_returns then pin get-data(4) = 0x44444444 and get-data(8) =
// 0x88888888, where 8 is the defined global $g1 read through $g3. The
// module exercises every widened site at once: two data offsets
// (global.get 2 and 3), two element offsets (same), and one element
// item read through the defined funcref global $gf (global.get 4).
const global50_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x0e, 0x03, 0x60, 0x00, 0x00, 0x60, 0x01,
    0x7f, 0x01, 0x70, 0x60, 0x01, 0x7f, 0x01, 0x7f, 0x02, 0x08, 0x01, 0x01, 0x47, 0x01, 0x67, 0x03,
    0x7f, 0x00, 0x03, 0x04, 0x03, 0x00, 0x01, 0x02, 0x04, 0x09, 0x01, 0x40, 0x00, 0x70, 0x00, 0x0a,
    0xd0, 0x70, 0x0b, 0x05, 0x03, 0x01, 0x00, 0x01, 0x06, 0x15, 0x04, 0x7f, 0x00, 0x41, 0x08, 0x0b,
    0x7f, 0x00, 0x23, 0x00, 0x0b, 0x7f, 0x00, 0x23, 0x01, 0x0b, 0x70, 0x00, 0xd2, 0x00, 0x0b, 0x07,
    0x17, 0x02, 0x08, 0x67, 0x65, 0x74, 0x2d, 0x65, 0x6c, 0x65, 0x6d, 0x00, 0x01, 0x08, 0x67, 0x65,
    0x74, 0x2d, 0x64, 0x61, 0x74, 0x61, 0x00, 0x02, 0x09, 0x15, 0x02, 0x06, 0x00, 0x23, 0x02, 0x0b,
    0x70, 0x01, 0xd2, 0x00, 0x0b, 0x06, 0x00, 0x23, 0x03, 0x0b, 0x70, 0x01, 0x23, 0x04, 0x0b, 0x0a,
    0x13, 0x03, 0x02, 0x00, 0x0b, 0x06, 0x00, 0x20, 0x00, 0x25, 0x00, 0x0b, 0x07, 0x00, 0x20, 0x00,
    0x28, 0x02, 0x00, 0x0b, 0x0b, 0x13, 0x02, 0x00, 0x23, 0x02, 0x0b, 0x04, 0x44, 0x44, 0x44, 0x44,
    0x00, 0x23, 0x03, 0x0b, 0x04, 0x88, 0x88, 0x88, 0x88, 0x00, 0x3b, 0x04, 0x6e, 0x61, 0x6d, 0x65,
    0x01, 0x04, 0x01, 0x00, 0x01, 0x66, 0x02, 0x0b, 0x02, 0x01, 0x01, 0x00, 0x01, 0x69, 0x02, 0x01,
    0x00, 0x01, 0x69, 0x05, 0x04, 0x01, 0x00, 0x01, 0x74, 0x06, 0x04, 0x01, 0x00, 0x01, 0x6d, 0x07,
    0x15, 0x05, 0x00, 0x02, 0x67, 0x30, 0x01, 0x02, 0x67, 0x31, 0x02, 0x02, 0x67, 0x32, 0x03, 0x02,
    0x67, 0x33, 0x04, 0x02, 0x67, 0x66,
};

// (module (memory 1) (global (mut i32) (i32.const 0))
//   (data (global.get 0) "a"))
// Hand-built negative control: a data offset may only read IMMUTABLE
// globals; a defined mutable global must stay rejected.
const neg_mutable_data_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x06, 0x06, 0x01,
    0x7f, 0x01, 0x41, 0x00, 0x0b, 0x0b, 0x07, 0x01, 0x00, 0x23, 0x00, 0x0b, 0x01, 0x61,
};

// (module (table 1 funcref) (global (mut i32) (i32.const 0))
//   (elem (global.get 0)))
// Hand-built negative control: same mutability rule on the element
// offset path.
const neg_mutable_elem_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x06, 0x06,
    0x01, 0x7f, 0x01, 0x41, 0x00, 0x0b, 0x09, 0x06, 0x01, 0x00, 0x23, 0x00, 0x0b, 0x00,
};

// (module (global i32 (global.get 1)) (global i32 (i32.const 7)))
// Hand-built negative control: a global initializer may only read
// imported or PREVIOUSLY defined globals. Widening the segment context
// must not widen this rule (the inverse case is the assert_invalid at
// global.wast:665).
const neg_later_global_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x06, 0x0b, 0x02, 0x7f, 0x00, 0x23, 0x01, 0x0b,
    0x7f, 0x00, 0x41, 0x07, 0x0b,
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

fn defineGlobal(
    allocator: std.mem.Allocator,
    store: *zygos.vm.Store,
    linker: *zygos.Linker,
    module_name: []const u8,
    name: []const u8,
    value: zygos.Value,
) !void {
    const addr: u32 = @intCast(store.globals.items.len);
    try store.globals.append(allocator, zygos.vm.GlobalInstance.init(value, false));
    try linker.define(module_name, name, .{ .global = addr });
}

test "segment const expr: data.wast.9 data offset reads a defined global" {
    try expectValidatesAndInstantiates(std.testing.allocator, &data9_bytes);
}

test "segment const expr: elem.wast.11 elem offset reads a defined global" {
    try expectValidatesAndInstantiates(std.testing.allocator, &elem11_bytes);
}

test "segment const expr: elem item expression reads a defined global" {
    try expectValidatesAndInstantiates(std.testing.allocator, &elem_items_defined_bytes);
}

test "segment const expr: global.wast.50 loads, instantiates and answers its assert_returns" {
    const allocator = std.testing.allocator;
    var mod = try zygos.parseAndValidate(allocator, &global50_bytes);
    defer mod.deinit();
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    // The registering module of the .wast flow exports g = 4.
    try defineGlobal(allocator, &store, &linker, "G", "g", .{ .i32 = 4 });
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    // get-data is function index 2 in the module.
    var out: [1]zygos.Value = .{.{ .i32 = 0 }};
    try inst.invokeFunctionIdx(2, &.{.{ .i32 = 4 }}, &out);
    try std.testing.expectEqual(@as(u32, 0x44444444), @as(u32, @bitCast(out[0].i32)));
    try inst.invokeFunctionIdx(2, &.{.{ .i32 = 8 }}, &out);
    try std.testing.expectEqual(@as(u32, 0x88888888), @as(u32, @bitCast(out[0].i32)));
}

test "segment const expr: data.wast.8 offset via imported global still passes" {
    const allocator = std.testing.allocator;
    var mod = try zygos.parseAndValidate(allocator, &data8_bytes);
    defer mod.deinit();
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    try defineGlobal(allocator, &store, &linker, "spectest", "global_i32", .{ .i32 = 666 });
    const mem_addr: u32 = @intCast(store.mems.items.len);
    const mem = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 2 });
    try store.mems.append(allocator, mem);
    try linker.define("spectest", "memory", .{ .memory = mem_addr });
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
}

test "segment const expr: data offset via defined mutable global stays rejected" {
    try std.testing.expectError(
        error.ValidationError,
        zygos.parseAndValidate(std.testing.allocator, &neg_mutable_data_bytes),
    );
}

test "segment const expr: elem offset via defined mutable global stays rejected" {
    try std.testing.expectError(
        error.ValidationError,
        zygos.parseAndValidate(std.testing.allocator, &neg_mutable_elem_bytes),
    );
}

test "segment const expr: global initializer reading a later global stays rejected" {
    try std.testing.expectError(
        error.ValidationError,
        zygos.parseAndValidate(std.testing.allocator, &neg_later_global_bytes),
    );
}

test "segment const expr: data.wast.9 shape with i32.const offset still passes" {
    try expectValidatesAndInstantiates(std.testing.allocator, &data9_const_bytes);
}
