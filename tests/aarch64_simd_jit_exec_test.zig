//! AArch64 SIMD JIT execution battery (343d).
//!
//! Born with the i8x16.shuffle front: the arm64 backend had no
//! encoder-level execution battery (the riscv64 and LoongArch
//! batteries are the precedents). Two levels, like theirs. The
//! dispatcher level compiles a module whose functions each
//! perform one shuffle pattern and asserts the compiled
//! presence of every function by index -- without the presence
//! trap, a refused function falls back to the interpreter and
//! value-shaped checks can still pass. The v128 result of a
//! compiled function cannot cross the dispatcher's invoke
//! bridge (the bridge's v128 word is a documented
//! placeholder), so the value level drives the Mach encoder
//! directly with a test-owned JitContext and compares lane by
//! lane against the reference below, which transcribes the
//! interpreter's shuffle (src/vm/instructions/simd.zig,
//! case 13).

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const jit = zygos.jit.impl;
const MachInstr = zygos.jit.instruction_selector.MachInstr;
const Arm64Encoder = jit.Arm64Encoder;

const CTX_SLOT: i32 = -16; // -(num_locals + 1) * 8 with num_locals == 1

const patterns = [_][16]u8{
    .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 }, // identity
    .{ 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0 }, // reverse
    .{ 0, 16, 1, 17, 2, 18, 3, 19, 4, 20, 5, 21, 6, 22, 7, 23 }, // interleave low
    .{ 8, 24, 9, 25, 10, 26, 11, 27, 12, 28, 13, 29, 14, 30, 15, 31 }, // interleave high
    .{ 16, 17, 18, 19, 20, 21, 22, 23, 0, 1, 2, 3, 4, 5, 6, 7 }, // low halves swapped
    .{ 31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16 }, // all from the second operand, reversed
    .{ 5, 5, 21, 5, 21, 0, 31, 16, 7, 23, 7, 23, 3, 19, 29, 13 }, // arbitrary, with repeats
};

fn refShuffle(x: u128, y: u128, lanes: [16]u8) u128 {
    const xa: [16]u8 = @bitCast(x);
    const ya: [16]u8 = @bitCast(y);
    var res: [16]u8 = undefined;
    for (0..16) |i| {
        const lane = lanes[i];
        res[i] = if (lane < 16) xa[lane] else ya[lane - 16];
    }
    return @bitCast(res);
}

fn appendSection(list: *std.ArrayList(u8), a: std.mem.Allocator, id: u8, payload: []const u8) !void {
    try list.append(a, id);
    var n: usize = payload.len;
    while (true) {
        const byte: u8 = @intCast(n & 0x7F);
        n >>= 7;
        if (n == 0) {
            try list.append(a, byte);
            break;
        }
        try list.append(a, byte | 0x80);
    }
    try list.appendSlice(a, payload);
}

fn buildShuffleModule(a: std.mem.Allocator) ![]u8 {
    var wasm = std.ArrayList(u8).empty;
    errdefer wasm.deinit(a);
    try wasm.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    try appendSection(&wasm, a, 1, &.{ 1, 0x60, 0x02, 0x7B, 0x7B, 0x01, 0x7B });
    var funcs = std.ArrayList(u8).empty;
    defer funcs.deinit(a);
    try funcs.append(a, patterns.len);
    for (0..patterns.len) |_| try funcs.append(a, 0);
    try appendSection(&wasm, a, 3, funcs.items);
    var code = std.ArrayList(u8).empty;
    defer code.deinit(a);
    try code.append(a, patterns.len);
    for (patterns) |lanes| {
        try code.append(a, 24); // body size
        try code.appendSlice(a, &.{ 0x00, 0x20, 0x00, 0x20, 0x01, 0xFD, 0x0D });
        try code.appendSlice(a, &lanes);
        try code.append(a, 0x0B);
    }
    try appendSection(&wasm, a, 10, code.items);
    return wasm.toOwnedSlice(a);
}

test "AArch64 SIMD JIT: i8x16.shuffle Compiled Presence, by Index" {
    if (comptime builtin.cpu.arch != .aarch64) return;
    const a = std.testing.allocator;
    const wasm = try buildShuffleModule(a);
    defer a.free(wasm);
    var module = try zygos.parseAndValidate(a, wasm);
    defer module.deinit();
    var store = zygos.Store.init(a);
    defer store.deinit();
    var linker = zygos.Linker.init(a);
    defer linker.deinit();
    const instance = try zygos.instantiate(a, &store, &module, &linker);
    defer instance.deinit();
    store.active_instance = instance;
    const disp = try jit.compileModuleJit(a, &module, false);
    defer {
        disp.detachFromStore(&store);
        if (disp.decRef()) {
            disp.deinit();
            a.destroy(disp);
        }
    }
    disp.attachToStore(&store);
    try std.testing.expect(!disp.jit_mem.interpreter_fallback);
    try std.testing.expectEqual(@as(usize, patterns.len), disp.compiled_funcs.items.len);
    for (0..patterns.len) |idx| {
        var found = false;
        for (disp.compiled_funcs.items) |cf| {
            if (cf.func_idx == idx) found = true;
        }
        try std.testing.expect(found);
    }
}

fn runShuffle(a: std.mem.Allocator, x: u128, y: u128, lanes: [16]u8) !u128 {
    var store = zygos.Store.init(a);
    defer store.deinit();
    var jit_ctx = jit.JitContext{ .store = &store };
    var stack_marker: u8 = 0;
    jit_ctx.stack_limit = @intFromPtr(&stack_marker) - 1024 * 1024;
    var cfg = jit.ControlFlowGraph.init(a);
    defer cfg.deinit();
    // A call in the CFG keeps the prologue off its leaf path:
    // the leaf prologue builds no frame and never homes the
    // context pointer the helper sequences read.
    const b0 = try cfg.newBlock();
    try cfg.blocks.items[b0].addInstr(.{ .op = .call, .extra = 1 });
    try cfg.simd_consts.append(x);
    try cfg.simd_consts.append(y);
    try cfg.simd_consts.append(@as(u128, @bitCast(lanes)));
    var enc = Arm64Encoder.init(a);
    defer enc.deinit();
    enc.cfg = &cfg;
    try jit.emitPrologueArm64(&enc, 1);
    try jit.emitArm64ParamSave(&enc, 1, 0);
    try enc.encode(.{ .kind = .simd_v128_const_helper, .rd = 5, .imm = 0, .mem_offset = CTX_SLOT });
    try enc.encode(.{ .kind = .simd_v128_const_helper, .rd = 6, .imm = 1, .mem_offset = CTX_SLOT });
    try enc.encode(.{ .kind = .simd_i8x16_shuffle_helper, .rd = 0, .rn = 5, .rm = 6, .imm = 2, .mem_offset = CTX_SLOT });
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFE });
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFF });
    try jit.emitEpilogueArm64(&enc);
    try enc.resolveJumps();
    var mem = try jit.JitMemory.alloc(a, enc.code.items.len);
    defer mem.deinit();
    _ = try mem.writeCode(enc.code.items);
    try mem.protectAndFlush();
    const fn_ptr: *const fn (*jit.JitContext) callconv(.c) *const u128 = @ptrCast(@alignCast(mem.ptr));
    return fn_ptr(&jit_ctx).*;
}

test "AArch64 SIMD JIT: i8x16.shuffle Helper Values per Pattern" {
    if (comptime builtin.cpu.arch != .aarch64) return;
    const a = std.testing.allocator;
    const x: u128 = @bitCast([16]u8{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F });
    const y: u128 = @bitCast([16]u8{ 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8, 0xA9, 0xAA, 0xAB, 0xAC, 0xAD, 0xAE, 0xAF });
    for (patterns) |lanes| {
        try std.testing.expectEqual(refShuffle(x, y, lanes), try runShuffle(a, x, y, lanes));
    }
    const x2: u128 = @bitCast([16]u8{ 0x80, 0x01, 0xFE, 0x40, 0x20, 0xC0, 0x07, 0x88, 0x99, 0xAA, 0x55, 0x33, 0xCC, 0x0F, 0xF0, 0x77 });
    const y2: u128 = @bitCast([16]u8{ 0x11, 0x92, 0x23, 0xB4, 0x35, 0xC6, 0x47, 0xD8, 0x59, 0xEA, 0x6B, 0xFC, 0x7D, 0x0E, 0x8F, 0x60 });
    for (patterns) |lanes| {
        try std.testing.expectEqual(refShuffle(x2, y2, lanes), try runShuffle(a, x2, y2, lanes));
    }
}

// ----------------------------------------------------------------
// The relaxed dot products. Both forms lower to runtime
// helpers on this backend (the shuffle pattern): NEON has no
// pairwise i16 form for the i8 pairwise dot, and its group
// dot (SDOT/UDOT) fixes the accumulator to the destination
// and, for UDOT, the wrong signedness. The references
// transcribe the interpreter (simd_ext.zig, executeRelaxedSimd).
// ----------------------------------------------------------------

fn refDotI16x8S(x: u128, y: u128) u128 {
    const a: [8]i16 = @bitCast(x);
    const b: [8]i16 = @bitCast(y);
    var r: [4]i32 = undefined;
    for (0..4) |i| {
        r[i] = @as(i32, a[2 * i]) *% @as(i32, b[2 * i]) +% @as(i32, a[2 * i + 1]) *% @as(i32, b[2 * i + 1]);
    }
    return @bitCast(r);
}

fn refRelaxedPair(x: u128, y: u128) u128 {
    const a: [16]i8 = @bitCast(x);
    const b: [16]i8 = @bitCast(y);
    var r: [8]i16 = undefined;
    for (0..8) |i| {
        r[i] = @as(i16, a[2 * i]) *% @as(i16, b[2 * i]) +% @as(i16, a[2 * i + 1]) *% @as(i16, b[2 * i + 1]);
    }
    return @bitCast(r);
}

fn refRelaxedAdd(x: u128, y: u128, c: u128) u128 {
    const a: [16]i8 = @bitCast(x);
    const b: [16]i8 = @bitCast(y);
    const acc: [4]i32 = @bitCast(c);
    var r: [4]i32 = undefined;
    for (0..4) |i| {
        var d: i32 = acc[i];
        for (0..4) |j| {
            d +%= @as(i32, a[4 * i + j]) *% @as(i32, b[4 * i + j]);
        }
        r[i] = d;
    }
    return @bitCast(r);
}

// (module
//   (memory 1)
//   (func (export "dot_s") (param v128 v128) (result v128)
//     local.get 0 local.get 1 i32x4.dot_i16x8_s)
//   (func (export "dot_pair") (param v128 v128) (result v128)
//     local.get 0 local.get 1 i32x4.relaxed_dot_i8x16_i7x16_s)
//   (func (export "dot_add") (param v128 v128 v128)
//     (result v128) local.get 0 local.get 1 local.get 2
//     i32x4.relaxed_dot_i8x16_i7x16_add_s))
const dot_module_bytes = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x0E, 0x02, 0x60, 0x02, 0x7B, 0x7B, 0x01,
    0x7B, 0x60, 0x03, 0x7B, 0x7B, 0x7B, 0x01, 0x7B,
    0x03, 0x04, 0x03, 0x00, 0x00, 0x01, 0x07, 0x1E,
    0x03, 0x05, 0x64, 0x6F, 0x74, 0x5F, 0x73, 0x00,
    0x00, 0x08, 0x64, 0x6F, 0x74, 0x5F, 0x70, 0x61,
    0x69, 0x72, 0x00, 0x01, 0x07, 0x64, 0x6F, 0x74,
    0x5F, 0x61, 0x64, 0x64, 0x00, 0x02, 0x0A, 0x21,
    0x03, 0x09, 0x00, 0x20, 0x00, 0x20, 0x01, 0xFD,
    0xBA, 0x01, 0x0B, 0x09, 0x00, 0x20, 0x00, 0x20,
    0x01, 0xFD, 0x92, 0x02, 0x0B, 0x0B, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x20, 0x02, 0xFD, 0x93, 0x02,
    0x0B,
};

fn runDotSeq(a: std.mem.Allocator, consts: []const u128, dot: MachInstr) !u128 {
    var store = zygos.Store.init(a);
    defer store.deinit();
    var jit_ctx = jit.JitContext{ .store = &store };
    var stack_marker: u8 = 0;
    jit_ctx.stack_limit = @intFromPtr(&stack_marker) - 1024 * 1024;
    var cfg = jit.ControlFlowGraph.init(a);
    defer cfg.deinit();
    const b0 = try cfg.newBlock();
    try cfg.blocks.items[b0].addInstr(.{ .op = .call, .extra = 1 });
    for (consts) |c| try cfg.simd_consts.append(c);
    var enc = Arm64Encoder.init(a);
    defer enc.deinit();
    enc.cfg = &cfg;
    try jit.emitPrologueArm64(&enc, 1);
    try jit.emitArm64ParamSave(&enc, 1, 0);
    for (0..consts.len) |i| {
        try enc.encode(.{ .kind = .simd_v128_const_helper, .rd = @intCast(5 + i), .imm = @intCast(i), .mem_offset = CTX_SLOT });
    }
    try enc.encode(dot);
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFE });
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFF });
    try jit.emitEpilogueArm64(&enc);
    try enc.resolveJumps();
    var mem = try jit.JitMemory.alloc(a, enc.code.items.len);
    defer mem.deinit();
    _ = try mem.writeCode(enc.code.items);
    try mem.protectAndFlush();
    const fn_ptr: *const fn (*jit.JitContext) callconv(.c) *const u128 = @ptrCast(@alignCast(mem.ptr));
    return fn_ptr(&jit_ctx).*;
}

test "AArch64 SIMD JIT: Dot Products Compiled Presence, by Index" {
    if (comptime builtin.cpu.arch != .aarch64) return;
    const a = std.testing.allocator;
    var module = try zygos.parseAndValidate(a, &dot_module_bytes);
    defer module.deinit();
    var store = zygos.Store.init(a);
    defer store.deinit();
    var linker = zygos.Linker.init(a);
    defer linker.deinit();
    const instance = try zygos.instantiate(a, &store, &module, &linker);
    defer instance.deinit();
    store.active_instance = instance;
    const disp = try jit.compileModuleJit(a, &module, false);
    defer {
        disp.detachFromStore(&store);
        if (disp.decRef()) {
            disp.deinit();
            a.destroy(disp);
        }
    }
    disp.attachToStore(&store);
    try std.testing.expect(!disp.jit_mem.interpreter_fallback);
    try std.testing.expectEqual(@as(usize, 3), disp.compiled_funcs.items.len);
    for (0..3) |idx| {
        var found = false;
        for (disp.compiled_funcs.items) |cf| {
            if (cf.func_idx == idx) found = true;
        }
        try std.testing.expect(found);
    }
}

test "AArch64 SIMD JIT: Relaxed Dot Helper Values" {
    if (comptime builtin.cpu.arch != .aarch64) return;
    const a = std.testing.allocator;
    const minv: u128 = @bitCast([16]i8{ -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128 });
    const mixa: u128 = @bitCast([16]i8{ -1, -2, 127, -128, 0, 1, -5, 100, -100, 5, -11, -128, 127, 127, -128, 42 });
    const mixb: u128 = @bitCast([16]i8{ 127, 127, -128, -128, 3, 3, -2, -2, 9, -9, 11, -11, 1, -1, 127, -128 });
    const detb: u128 = @bitCast([16]i8{ 0, 1, 2, 3, 127, 64, 32, 16, 8, 4, 2, 1, 0, 127, 100, 50 });
    const corners = [_][2]u128{ .{ minv, minv }, .{ mixa, mixb }, .{ mixa, detb }, .{ minv, mixb } };
    const accs = [_]u128{ @bitCast([4]i32{ 1, -1, 2147483647, -2147483648 }), 0, @bitCast([4]i32{ 100000, -200000, 300000, -400000 }), @bitCast([4]i32{ 7, -3, 123456789, -987654321 }) };
    for (corners, accs) |xy, c| {
        try std.testing.expectEqual(refRelaxedPair(xy[0], xy[1]), try runDotSeq(a, &.{ xy[0], xy[1] }, .{ .kind = .simd_i32x4_dot_i8x16_s_helper, .rd = 0, .rn = 5, .rm = 6, .mem_offset = CTX_SLOT }));
        try std.testing.expectEqual(refRelaxedAdd(xy[0], xy[1], c), try runDotSeq(a, &.{ xy[0], xy[1], c }, .{ .kind = .simd_i32x4_dot_i8x16_u_helper, .rd = 0, .rn = 5, .rm = 6, .op_size = 7, .has_index = true, .mem_offset = CTX_SLOT }));
    }
    var prng = std.Random.DefaultPrng.init(0x9E37_79B9_7F4A_7C15);
    const rand = prng.random();
    for (0..128) |_| {
        const x = rand.int(u128);
        const y = rand.int(u128);
        const c = rand.int(u128);
        try std.testing.expectEqual(refRelaxedPair(x, y), try runDotSeq(a, &.{ x, y }, .{ .kind = .simd_i32x4_dot_i8x16_s_helper, .rd = 0, .rn = 5, .rm = 6, .mem_offset = CTX_SLOT }));
        try std.testing.expectEqual(refRelaxedAdd(x, y, c), try runDotSeq(a, &.{ x, y, c }, .{ .kind = .simd_i32x4_dot_i8x16_u_helper, .rd = 0, .rn = 5, .rm = 6, .op_size = 7, .has_index = true, .mem_offset = CTX_SLOT }));
    }
}

test "AArch64 SIMD JIT: Strict Dot Helper Values" {
    if (comptime builtin.cpu.arch != .aarch64) return;
    const a = std.testing.allocator;
    // The strict dot shares the helper route: SDOT accumulates
    // into its destination and this backend never loads the
    // operands into vector registers or zeroes the destination
    // on the native path (selection probe, this unit).
    const minv: u128 = @bitCast([16]i8{ -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128 });
    const mixa: u128 = @bitCast([16]i8{ -1, -2, 127, -128, 0, 1, -5, 100, -100, 5, -11, -128, 127, 127, -128, 42 });
    const mixb: u128 = @bitCast([16]i8{ 127, 127, -128, -128, 3, 3, -2, -2, 9, -9, 11, -11, 1, -1, 127, -128 });
    try std.testing.expectEqual(refDotI16x8S(minv, minv), try runDotSeq(a, &.{ minv, minv }, .{ .kind = .simd_i32x4_dot_i16x8_s_helper, .rd = 0, .rn = 5, .rm = 6, .mem_offset = CTX_SLOT }));
    try std.testing.expectEqual(refDotI16x8S(mixa, mixb), try runDotSeq(a, &.{ mixa, mixb }, .{ .kind = .simd_i32x4_dot_i16x8_s_helper, .rd = 0, .rn = 5, .rm = 6, .mem_offset = CTX_SLOT }));
    var prng = std.Random.DefaultPrng.init(0x27D4_EBA2_F31D_5A17);
    const rand = prng.random();
    for (0..128) |_| {
        const x = rand.int(u128);
        const y = rand.int(u128);
        try std.testing.expectEqual(refDotI16x8S(x, y), try runDotSeq(a, &.{ x, y }, .{ .kind = .simd_i32x4_dot_i16x8_s_helper, .rd = 0, .rn = 5, .rm = 6, .mem_offset = CTX_SLOT }));
    }
}

// ----------------------------------------------------------------
// i32x4.add. The operands of a compiled function live in the
// context pool, addressed by pointer; the SVE form of this add
// reads vector registers and a predicate that nothing on the
// selection path loads or sets, and its result register is
// never stored back, so selection routes the add to the
// runtime helper, like the shuffle and the dots above. The
// reference transcribes the interpreter's wrapping lane add.
// ----------------------------------------------------------------

fn refAddI32x4(x: u128, y: u128) u128 {
    const a: [4]u32 = @bitCast(x);
    const b: [4]u32 = @bitCast(y);
    var r: [4]u32 = undefined;
    for (0..4) |i| r[i] = a[i] +% b[i];
    return @bitCast(r);
}

test "AArch64 SIMD JIT: i32x4.add Selection Routes to the Helper" {
    if (comptime builtin.cpu.arch != .aarch64) return;
    const a = std.testing.allocator;
    var cfg = jit.ControlFlowGraph.init(a);
    defer cfg.deinit();
    const b0 = try cfg.newBlock();
    try cfg.blocks.items[b0].addInstr(.{
        .op = .other,
        .dst = .{ .vreg = 0 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
        .alignment = zygos.jit.instruction_selector.IrOtherTag.simd_i32x4_add,
    });
    var reg_map = [_]u8{ 0, 1, 2 };
    var mach = try zygos.jit.instruction_selector.selectInstructionsArm64(a, &cfg, &reg_map, 0, 0, 0);
    defer mach.deinit();
    var found = false;
    for (mach.items) |mi| {
        if (mi.kind == .simd_i32x4_add_helper) found = true;
        try std.testing.expect(mi.kind != .sve_add_vec);
    }
    try std.testing.expect(found);
}

fn buildAddModule(a: std.mem.Allocator) ![]u8 {
    var wasm = std.ArrayList(u8).empty;
    errdefer wasm.deinit(a);
    try wasm.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    try appendSection(&wasm, a, 1, &.{ 1, 0x60, 0x02, 0x7B, 0x7B, 0x01, 0x7B });
    try appendSection(&wasm, a, 3, &.{ 1, 0 });
    // (func (param v128 v128) (result v128)
    //   local.get 0 local.get 1 i32x4.add)
    try appendSection(&wasm, a, 10, &.{ 1, 9, 0x00, 0x20, 0x00, 0x20, 0x01, 0xFD, 0xAE, 0x01, 0x0B });
    return wasm.toOwnedSlice(a);
}

test "AArch64 SIMD JIT: i32x4.add Compiled Presence" {
    if (comptime builtin.cpu.arch != .aarch64) return;
    const a = std.testing.allocator;
    const wasm = try buildAddModule(a);
    defer a.free(wasm);
    var module = try zygos.parseAndValidate(a, wasm);
    defer module.deinit();
    var store = zygos.Store.init(a);
    defer store.deinit();
    var linker = zygos.Linker.init(a);
    defer linker.deinit();
    const instance = try zygos.instantiate(a, &store, &module, &linker);
    defer instance.deinit();
    store.active_instance = instance;
    const disp = try jit.compileModuleJit(a, &module, false);
    defer {
        disp.detachFromStore(&store);
        if (disp.decRef()) {
            disp.deinit();
            a.destroy(disp);
        }
    }
    disp.attachToStore(&store);
    try std.testing.expect(!disp.jit_mem.interpreter_fallback);
    try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);
    try std.testing.expectEqual(@as(usize, 0), disp.compiled_funcs.items[0].func_idx);
}

test "AArch64 SIMD JIT: i32x4.add Helper Values" {
    if (comptime builtin.cpu.arch != .aarch64) return;
    const a = std.testing.allocator;
    const corners = [_][2]u128{
        .{ @bitCast([4]u32{ 0xFFFFFFFF, 1, 0x7FFFFFFF, 0x80000000 }), @bitCast([4]u32{ 1, 0xFFFFFFFF, 1, 0x80000000 }) },
        .{ @bitCast([4]u32{ 0, 0, 0, 0 }), @bitCast([4]u32{ 0, 0, 0, 0 }) },
        .{ @bitCast([4]i32{ -1, -2147483648, 2147483647, 123456789 }), @bitCast([4]i32{ 1, -1, 1, -987654321 }) },
    };
    for (corners) |xy| {
        try std.testing.expectEqual(refAddI32x4(xy[0], xy[1]), try runDotSeq(a, &.{ xy[0], xy[1] }, .{ .kind = .simd_i32x4_add_helper, .rd = 0, .rn = 5, .rm = 6, .mem_offset = CTX_SLOT }));
    }
    var prng = std.Random.DefaultPrng.init(0x3C6E_F372_FE94_F82B);
    const rand = prng.random();
    for (0..128) |_| {
        const x = rand.int(u128);
        const y = rand.int(u128);
        try std.testing.expectEqual(refAddI32x4(x, y), try runDotSeq(a, &.{ x, y }, .{ .kind = .simd_i32x4_add_helper, .rd = 0, .rn = 5, .rm = 6, .mem_offset = CTX_SLOT }));
    }
}

test "AArch64 SIMD JIT: i8x16.add Helper Values" {
    if (comptime builtin.cpu.arch != .aarch64) return;
    const a = std.testing.allocator;
    // The byte lanes wrap by the spec; lanes at and above
    // 0x80 summed with themselves are the discriminating
    // cases (a checked add panics on them in safety builds).
    const corners = [_][2]u128{
        .{ @bitCast([16]u8{ 0x80, 0xFF, 0x40, 0x01, 0x80, 0xFF, 0x40, 0x01, 0x80, 0xFF, 0x40, 0x01, 0x80, 0xFF, 0x40, 0x01 }), @bitCast([16]u8{ 0x80, 0x01, 0x40, 0xFF, 0x80, 0x01, 0x40, 0xFF, 0x80, 0x01, 0x40, 0xFF, 0x80, 0x01, 0x40, 0xFF }) },
        .{ @bitCast([16]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 }), @bitCast([16]u8{ 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31 }) },
    };
    for (corners) |xy| {
        try std.testing.expectEqual(refAddI8x16(xy[0], xy[1]), try runDotSeq(a, &.{ xy[0], xy[1] }, .{ .kind = .simd_i8x16_add_helper, .rd = 0, .rn = 5, .rm = 6, .mem_offset = CTX_SLOT }));
    }
    var prng = std.Random.DefaultPrng.init(0xB529_7A4D_3F84_D5B5);
    const rand = prng.random();
    for (0..128) |_| {
        const x = rand.int(u128);
        const y = rand.int(u128);
        try std.testing.expectEqual(refAddI8x16(x, y), try runDotSeq(a, &.{ x, y }, .{ .kind = .simd_i8x16_add_helper, .rd = 0, .rn = 5, .rm = 6, .mem_offset = CTX_SLOT }));
    }
}

fn refAddI8x16(x: u128, y: u128) u128 {
    const a: [16]u8 = @bitCast(x);
    const b: [16]u8 = @bitCast(y);
    var r: [16]u8 = undefined;
    for (0..16) |i| r[i] = a[i] +% b[i];
    return @bitCast(r);
}
