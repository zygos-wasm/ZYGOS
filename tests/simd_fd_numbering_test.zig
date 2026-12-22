const std = @import("std");
const zygos = @import("zygos");

// Regression corpus for the FD sub-opcode 126 (0x7E).
//
// In the spec, FD 126 is i32x4.extadd_pairwise_i16x8_s, a unary
// instruction: it widens the eight i16 lanes of one v128 to i32 and
// adds the adjacent pairs. i8x16.add is FD 110 (0x6E). The engine
// used to classify 126 as i8x16.add in three places that agreed with
// each other and disagreed with the spec: the validator listed it
// among the binary [v128, v128] -> [v128] shapes, the interpreter
// executed it as a lane-wise i8 add of two operands, and the
// optimizing CFG carried an arm for it under the comment i8x16.add.
//
// The measured consequences, against the V8 oracle: a module with
// two operands and FD 0x7E validated and ran as an add, and the
// optimizing tier compiled it; the same byte with one operand - the
// only shape the spec allows - was rejected by the validator, and
// the optimizing tier compiled the function with the instruction
// silently dropped (the arm's two-operand guard skipped it and
// nothing was emitted). The real i8x16.add, at its spec byte 0x6E,
// was refused by the optimizing tier as an unsupported opcode.
//
// The study probes of the numbering front did not see the CFG arm
// fire: every SIMD probe ended in FD 0x15 (i8x16.extract_lane_s),
// which has no arm in the CFG at all, so the whole function failed
// with the same UnsupportedOpcode whether or not the 0x7E arm had
// fired on the way.
//
// These pins encode the spec reading end to end. FD 0x7E is the
// unary extadd in the validator and the interpreter; the optimizing
// tier refuses it by name, like its neighbours 124, 125 and 127,
// which have no CFG arm either; and the i8x16.add arm now sits at
// 0x6E. The house fixtures that used FD 0x7E as an add were
// regenerated to 0x6E with the same intent. All modules below were
// built byte by byte and decoded back against the spec table by an
// independent decoder, and the extadd expectations were cross-checked
// against V8.

// v128.const [1 x16]; v128.const [2 x16]; FD 0x7E; end.
// Two operands for a unary instruction: the spec module is invalid.
// Before the correction this validated, ran as [3 x16] and compiled
// in the optimizing tier.
const a2_two_operands = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7B, 0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x74, 0x00, 0x00, 0x0A, 0x2A, 0x01, 0x28, 0x00, 0xFD, 0x0C, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0xFD, 0x0C, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0xFD, 0x7E, 0x0B };

// v128.const with i16 lanes [1000, -2000, 300, -400, 5000, 6000,
// -7000, 8000]; FD 0x7E; end. The spec reading is
// i32x4.extadd_pairwise_i16x8_s: lanes [-1000, -100, 11000, 1000].
// Before the correction the validator rejected this module and the
// optimizing tier compiled it with the instruction dropped.
const b1_extadd = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7B, 0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x74, 0x00, 0x00, 0x0A, 0x18, 0x01, 0x16, 0x00, 0xFD, 0x0C, 0xE8, 0x03, 0x30, 0xF8, 0x2C, 0x01, 0x70, 0xFE, 0x88, 0x13, 0x70, 0x17, 0xA8, 0xE4, 0x40, 0x1F, 0xFD, 0x7E, 0x0B };

// b1_extadd followed by i32x4.extract_lane 0. Spec answer: -1000.
const b1_lane0 = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x74, 0x00, 0x00, 0x0A, 0x1B, 0x01, 0x19, 0x00, 0xFD, 0x0C, 0xE8, 0x03, 0x30, 0xF8, 0x2C, 0x01, 0x70, 0xFE, 0x88, 0x13, 0x70, 0x17, 0xA8, 0xE4, 0x40, 0x1F, 0xFD, 0x7E, 0xFD, 0x1B, 0x00, 0x0B };

// b1_extadd followed by i32x4.extract_lane 2. Spec answer: 11000.
const b1_lane2 = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x74, 0x00, 0x00, 0x0A, 0x1B, 0x01, 0x19, 0x00, 0xFD, 0x0C, 0xE8, 0x03, 0x30, 0xF8, 0x2C, 0x01, 0x70, 0xFE, 0x88, 0x13, 0x70, 0x17, 0xA8, 0xE4, 0x40, 0x1F, 0xFD, 0x7E, 0xFD, 0x1B, 0x02, 0x0B };

// v128.const [1 x16]; v128.const [2 x16]; FD 0x6E; end. i8x16.add at
// its spec byte: [3 x16]. Before the correction the optimizing tier
// refused this function with UnsupportedOpcode.
const c2_add = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7B, 0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x74, 0x00, 0x00, 0x0A, 0x2A, 0x01, 0x28, 0x00, 0xFD, 0x0C, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0xFD, 0x0C, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0xFD, 0x6E, 0x0B };

// c2_add followed by i8x16.extract_lane_s 0. Spec answer: 3.
const c2_lane0 = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x74, 0x00, 0x00, 0x0A, 0x2D, 0x01, 0x2B, 0x00, 0xFD, 0x0C, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0xFD, 0x0C, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0xFD, 0x6E, 0xFD, 0x15, 0x00, 0x0B };

// v128.const [1..16]; FD 0x7C; end. i16x8.extadd_pairwise_i8x16_s,
// the neighbour below: i16 lanes [3, 7, 11, 15, 19, 23, 27, 31].
// Control: this reading was already correct and must not move.
const d124_pairwise = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7B, 0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x74, 0x00, 0x00, 0x0A, 0x18, 0x01, 0x16, 0x00, 0xFD, 0x0C, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0xFD, 0x7C, 0x0B };

// Same constant as b1_extadd; FD 0x7F; end.
// i32x4.extadd_pairwise_i16x8_u, the neighbour above: u32 lanes
// [64536, 65436, 11000, 66536]. Control, as above.
const d127_pairwise = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7B, 0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x74, 0x00, 0x00, 0x0A, 0x18, 0x01, 0x16, 0x00, 0xFD, 0x0C, 0xE8, 0x03, 0x30, 0xF8, 0x2C, 0x01, 0x70, 0xFE, 0x88, 0x13, 0x70, 0x17, 0xA8, 0xE4, 0x40, 0x1F, 0xFD, 0x7F, 0x0B };

fn expectValid(bytes: []const u8) !void {
    var mod = try zygos.parseAndValidate(std.testing.allocator, bytes);
    defer mod.deinit();
}

fn runValidatedV128(allocator: std.mem.Allocator, bytes: []const u8) !u128 {
    var mod = try zygos.parseAndValidate(allocator, bytes);
    defer mod.deinit();
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.vm.instantiateUnchecked(allocator, &store, &mod, &linker);
    defer inst.deinit();
    const res = try inst.invokeFunctionName(allocator, &store, "t", &.{});
    defer allocator.free(res);
    return res[0].v128;
}

fn runValidatedI32(allocator: std.mem.Allocator, bytes: []const u8) !i32 {
    var mod = try zygos.parseAndValidate(allocator, bytes);
    defer mod.deinit();
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.vm.instantiateUnchecked(allocator, &store, &mod, &linker);
    defer inst.deinit();
    const res = try inst.invokeFunctionName(allocator, &store, "t", &.{});
    defer allocator.free(res);
    return res[0].i32;
}

// Compiles function 0 through the optimizing tier without validation,
// the route the derivation probes used. Returns whether the entry
// found by func_idx search carries the optimizing tier; an
// UnsupportedOpcode from the CFG propagates as the error.
fn optimizeTierIsOptimizing(allocator: std.mem.Allocator, bytes: []const u8) !bool {
    var dec = zygos.decoder.Decoder.init(bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.vm.instantiateUnchecked(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;
    const disp = try zygos.jit.compileModuleJitUnchecked(allocator, &mod, false, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);
    try disp.optimizeFunction(&store, 0);
    disp.lock();
    defer disp.unlock();
    for (disp.compiled_funcs.items) |f| {
        if (f.func_idx == 0) return f.tier == .optimizing;
    }
    return false;
}

test "FD 0x7E with two operands fails validation and is refused by the optimizing tier" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.TypeMismatch, zygos.parseAndValidate(allocator, &a2_two_operands));
    try std.testing.expectError(error.UnsupportedOpcode, optimizeTierIsOptimizing(allocator, &a2_two_operands));
}

test "FD 0x7E with one operand runs as i32x4.extadd_pairwise_i16x8_s" {
    const allocator = std.testing.allocator;
    try expectValid(&b1_extadd);
    const lanes: [4]i32 = @bitCast(try runValidatedV128(allocator, &b1_extadd));
    try std.testing.expectEqual([4]i32{ -1000, -100, 11000, 1000 }, lanes);
    try std.testing.expectEqual(@as(i32, -1000), try runValidatedI32(allocator, &b1_lane0));
    try std.testing.expectEqual(@as(i32, 11000), try runValidatedI32(allocator, &b1_lane2));
}

test "FD 0x7E is refused by name in the optimizing tier" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedOpcode, optimizeTierIsOptimizing(allocator, &b1_extadd));
}

test "i8x16.add at FD 0x6E validates, runs and compiles in the optimizing tier" {
    const allocator = std.testing.allocator;
    try expectValid(&c2_add);
    const bytes: [16]u8 = @bitCast(try runValidatedV128(allocator, &c2_add));
    try std.testing.expectEqual([16]u8{ 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3 }, bytes);
    try std.testing.expectEqual(@as(i32, 3), try runValidatedI32(allocator, &c2_lane0));
    try std.testing.expect(try optimizeTierIsOptimizing(allocator, &c2_add));
}

test "extadd neighbours FD 0x7C and FD 0x7F keep their readings" {
    const allocator = std.testing.allocator;
    try expectValid(&d124_pairwise);
    const lanes16: [8]i16 = @bitCast(try runValidatedV128(allocator, &d124_pairwise));
    try std.testing.expectEqual([8]i16{ 3, 7, 11, 15, 19, 23, 27, 31 }, lanes16);
    try expectValid(&d127_pairwise);
    const lanes32: [4]u32 = @bitCast(try runValidatedV128(allocator, &d127_pairwise));
    try std.testing.expectEqual([4]u32{ 64536, 65436, 11000, 66536 }, lanes32);
}
