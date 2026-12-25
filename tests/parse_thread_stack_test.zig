//! Regression coverage for the parallel function-body decode workers in
//! decoder/sections.zig: their stacks are capped, and decoding modules at
//! the decoder's own limits must still succeed under the cap. Every module
//! below has enough functions to engage the threaded decode path.

const std = @import("std");
const zygos = @import("zygos");

const Decoder = zygos.Decoder;

fn appendLeb128(list: *std.ArrayList(u8), allocator: std.mem.Allocator, value: usize) !void {
    var v = value;
    while (true) {
        const b: u8 = @intCast(v & 0x7f);
        v >>= 7;
        if (v == 0) {
            try list.append(allocator, b);
            return;
        }
        try list.append(allocator, b | 0x80);
    }
}

/// Builds a module with one () -> () type and one function per given body.
fn buildModule(allocator: std.mem.Allocator, bodies: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // Type section: one type, () -> ().
    try out.append(allocator, 0x01);
    try appendLeb128(&out, allocator, 4);
    try appendLeb128(&out, allocator, 1);
    try out.appendSlice(allocator, &.{ 0x60, 0x00, 0x00 });
    // Function section: every function uses type 0.
    var func_sec: std.ArrayList(u8) = .empty;
    defer func_sec.deinit(allocator);
    try appendLeb128(&func_sec, allocator, bodies.len);
    for (bodies) |_| try func_sec.append(allocator, 0x00);
    try out.append(allocator, 0x03);
    try appendLeb128(&out, allocator, func_sec.items.len);
    try out.appendSlice(allocator, func_sec.items);
    // Code section: the bodies, size-prefixed.
    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(allocator);
    try appendLeb128(&code_sec, allocator, bodies.len);
    for (bodies) |b| {
        try appendLeb128(&code_sec, allocator, b.len);
        try code_sec.appendSlice(allocator, b);
    }
    try out.append(allocator, 0x0a);
    try appendLeb128(&out, allocator, code_sec.items.len);
    try out.appendSlice(allocator, code_sec.items);
    return out.toOwnedSlice(allocator);
}

test "parallel decode under the stack cap: bodies at the per-body locals limit" {
    const allocator = std.testing.allocator;

    // One body declaring 10,000 local blocks of one i32 each (the
    // decoder's per-body cap), then end.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    try appendLeb128(&body, allocator, 10000);
    for (0..10000) |_| try body.appendSlice(allocator, &.{ 0x01, 0x7f });
    try body.append(allocator, 0x0b);

    var bodies: [64][]const u8 = undefined;
    for (&bodies) |*b| b.* = body.items;
    const wasm = try buildModule(allocator, &bodies);
    defer allocator.free(wasm);

    var dec = Decoder.init(wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();
    try std.testing.expectEqual(@as(usize, 64), mod.codes.len);
    try std.testing.expectEqual(@as(usize, 10000), mod.codes[0].locals.len);
    try std.testing.expectEqual(@as(usize, 10000), mod.codes[63].locals.len);
}

test "parallel decode under the stack cap: deeply nested bodies" {
    const allocator = std.testing.allocator;

    // One body with 100,000 nested blocks.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    try body.append(allocator, 0x00); // zero local blocks
    for (0..100000) |_| try body.appendSlice(allocator, &.{ 0x02, 0x40 });
    for (0..100001) |_| try body.append(allocator, 0x0b);

    var bodies: [32][]const u8 = undefined;
    for (&bodies) |*b| b.* = body.items;
    const wasm = try buildModule(allocator, &bodies);
    defer allocator.free(wasm);

    var dec = Decoder.init(wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();
    try std.testing.expectEqual(@as(usize, 32), mod.codes.len);
}

test "parallel decode under the stack cap: body count at the code-section limit" {
    const allocator = std.testing.allocator;

    // 100,000 trivial bodies (the decoder's code-section count cap).
    const trivial = [_]u8{ 0x00, 0x0b };
    var bodies: [100000][]const u8 = undefined;
    for (&bodies) |*b| b.* = &trivial;
    const wasm = try buildModule(allocator, &bodies);
    defer allocator.free(wasm);

    var dec = Decoder.init(wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();
    try std.testing.expectEqual(@as(usize, 100000), mod.codes.len);
}
