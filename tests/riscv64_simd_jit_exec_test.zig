const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const jit = zygos.jit.impl;
const RV64Enc = zygos.jit.codegen_riscv64.RiscV64Encoder;

// ----------------------------------------------------------------
// i8x16.shuffle (343d): presence at the dispatcher level and
// values at the encoder level. The reference transcribes the
// interpreter's shuffle (src/vm/instructions/simd.zig,
// case 13).
// ----------------------------------------------------------------

const MachInstr = zygos.jit.instruction_selector.MachInstr;

const shuffle_patterns = [_][16]u8{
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

fn appendSectionRv(list: *std.ArrayList(u8), a: std.mem.Allocator, id: u8, payload: []const u8) !void {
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

fn buildShuffleModuleRv(a: std.mem.Allocator) ![]u8 {
    var wasm = std.ArrayList(u8).empty;
    errdefer wasm.deinit(a);
    try wasm.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    try appendSectionRv(&wasm, a, 1, &.{ 1, 0x60, 0x02, 0x7B, 0x7B, 0x01, 0x7B });
    var funcs = std.ArrayList(u8).empty;
    defer funcs.deinit(a);
    try funcs.append(a, shuffle_patterns.len);
    for (0..shuffle_patterns.len) |_| try funcs.append(a, 0);
    try appendSectionRv(&wasm, a, 3, funcs.items);
    var code = std.ArrayList(u8).empty;
    defer code.deinit(a);
    try code.append(a, shuffle_patterns.len);
    for (shuffle_patterns) |lanes| {
        try code.append(a, 24); // body size
        try code.appendSlice(a, &.{ 0x00, 0x20, 0x00, 0x20, 0x01, 0xFD, 0x0D });
        try code.appendSlice(a, &lanes);
        try code.append(a, 0x0B);
    }
    try appendSectionRv(&wasm, a, 10, code.items);
    return wasm.toOwnedSlice(a);
}

test "RISC-V 64 SIMD JIT Execution: i8x16.shuffle Compiled Presence, by Index" {
    if (comptime builtin.cpu.arch != .riscv64) return;
    const a = std.testing.allocator;
    const wasm = try buildShuffleModuleRv(a);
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
    try std.testing.expectEqual(@as(usize, shuffle_patterns.len), disp.compiled_funcs.items.len);
    for (0..shuffle_patterns.len) |idx| {
        var found = false;
        for (disp.compiled_funcs.items) |cf| {
            if (cf.func_idx == idx) found = true;
        }
        try std.testing.expect(found);
    }
}

fn runShuffleRv(a: std.mem.Allocator, x: u128, y: u128, lanes: [16]u8) !u128 {
    var store = zygos.Store.init(a);
    defer store.deinit();
    var jit_ctx = jit.JitContext{ .store = &store };
    var stack_marker: u8 = 0;
    jit_ctx.stack_limit = @intFromPtr(&stack_marker) - 1024 * 1024;
    var cfg = jit.ControlFlowGraph.init(a);
    defer cfg.deinit();
    try cfg.simd_consts.append(x);
    try cfg.simd_consts.append(y);
    try cfg.simd_consts.append(@as(u128, @bitCast(lanes)));
    var enc = RV64Enc.init(a);
    defer enc.deinit();
    enc.cfg = &cfg;
    try jit.emitPrologueRiscV64(&enc, 1);
    try jit.emitRiscV64ParamSave(&enc, 1, 0);
    const ctx_slot: i32 = -16;
    try enc.encode(.{ .kind = .simd_v128_const_helper, .rd = 11, .imm = 0, .mem_offset = ctx_slot });
    try enc.encode(.{ .kind = .simd_v128_const_helper, .rd = 12, .imm = 1, .mem_offset = ctx_slot });
    try enc.encode(.{ .kind = .simd_i8x16_shuffle_helper, .rd = 10, .rn = 11, .rm = 12, .imm = 2, .mem_offset = ctx_slot });
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFE });
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFF });
    try jit.emitEpilogueRiscV64(&enc);
    try enc.resolveJumps();
    var mem = try jit.JitMemory.alloc(a, enc.code.items.len);
    defer mem.deinit();
    _ = try mem.writeCode(enc.code.items);
    try mem.protectAndFlush();
    const fn_ptr: *const fn (*jit.JitContext) callconv(.c) *const u128 = @ptrCast(@alignCast(mem.ptr));
    return fn_ptr(&jit_ctx).*;
}

test "RISC-V 64 SIMD JIT Execution: i8x16.shuffle Helper Values per Pattern" {
    if (comptime builtin.cpu.arch != .riscv64) return;
    const a = std.testing.allocator;
    const x: u128 = @bitCast([16]u8{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F });
    const y: u128 = @bitCast([16]u8{ 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8, 0xA9, 0xAA, 0xAB, 0xAC, 0xAD, 0xAE, 0xAF });
    for (shuffle_patterns) |lanes| {
        try std.testing.expectEqual(refShuffle(x, y, lanes), try runShuffleRv(a, x, y, lanes));
    }
    const x2: u128 = @bitCast([16]u8{ 0x80, 0x01, 0xFE, 0x40, 0x20, 0xC0, 0x07, 0x88, 0x99, 0xAA, 0x55, 0x33, 0xCC, 0x0F, 0xF0, 0x77 });
    const y2: u128 = @bitCast([16]u8{ 0x11, 0x92, 0x23, 0xB4, 0x35, 0xC6, 0x47, 0xD8, 0x59, 0xEA, 0x6B, 0xFC, 0x7D, 0x0E, 0x8F, 0x60 });
    for (shuffle_patterns) |lanes| {
        try std.testing.expectEqual(refShuffle(x2, y2, lanes), try runShuffleRv(a, x2, y2, lanes));
    }
}
