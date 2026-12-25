//! LoongArch 64-bit SIMD JIT execution battery (LA-U4).
//!
//! Two levels, mirroring the house precedents. The dispatcher
//! level compiles a module whose every function uses one SIMD
//! form of the surface the CFG builder lowers, and asserts the
//! compiled presence of every function by index -- the LA-U3
//! lesson: without the presence trap, a refused function falls
//! back to the interpreter and value-shaped checks can still
//! pass. The v128 result of a compiled function cannot cross
//! the dispatcher's invoke bridge (the bridge's v128 word is a
//! documented placeholder), so the value level drives the Mach
//! encoder directly with a test-owned JitContext, the shape of
//! the riscv64 live-v128 test: constants are materialized
//! through the pool, operations execute natively under LSX,
//! and the returned pool pointer is dereferenced and compared
//! lane by lane against values computed in the test.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const jit = zygos.jit.impl;
const MachInstr = zygos.jit.instruction_selector.MachInstr;
const MachInstrKind = zygos.jit.instruction_selector.MachInstrKind;

const LA_A0: u8 = 4;
const LA_A1: u8 = 5;
const LA_A2: u8 = 6;
const CTX_SLOT: i32 = -16; // -(num_locals + 1) * 8 with num_locals == 1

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

/// The dispatcher-level module: one function per SIMD form,
/// plus a composed chain. Fourteen defined functions, one
/// memory of one page.
fn buildSimdModule(a: std.mem.Allocator) ![]u8 {
    var wasm = std.ArrayList(u8).empty;
    errdefer wasm.deinit(a);
    try wasm.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });

    var types = std.ArrayList(u8).empty;
    defer types.deinit(a);
    try types.append(a, 4);
    try types.appendSlice(a, &.{ 0x60, 0x02, 0x7B, 0x7B, 0x01, 0x7B }); // (v128, v128) -> v128
    try types.appendSlice(a, &.{ 0x60, 0x01, 0x7B, 0x01, 0x7B }); // (v128) -> v128
    try types.appendSlice(a, &.{ 0x60, 0x00, 0x01, 0x7B }); // () -> v128
    try types.appendSlice(a, &.{ 0x60, 0x01, 0x7F, 0x01, 0x7B }); // (i32) -> v128
    try appendSection(&wasm, a, 1, types.items);

    var funcs = std.ArrayList(u8).empty;
    defer funcs.deinit(a);
    try funcs.append(a, 14);
    for (0..10) |_| try funcs.append(a, 0); // ten binary forms on type 0
    try funcs.appendSlice(a, &.{ 1, 2, 3, 2 }); // not, const, load, chain
    try appendSection(&wasm, a, 3, funcs.items);

    try appendSection(&wasm, a, 5, &.{ 1, 0, 1 }); // memory: 1 page

    var code = std.ArrayList(u8).empty;
    defer code.deinit(a);
    try code.append(a, 14);
    // SIMD opcodes after the 0xFD prefix are LEB128: the forms
    // from 0x8E up take two bytes.
    const binops = [_][]const u8{
        &.{ 0xFD, 0x6E }, // i8x16.add
        &.{ 0xFD, 0x4E }, // v128.and
        &.{ 0xFD, 0x50 }, // v128.or
        &.{ 0xFD, 0x51 }, // v128.xor
        &.{ 0xFD, 0x8E, 0x01 }, // i16x8.add
        &.{ 0xFD, 0x91, 0x01 }, // i16x8.sub
        &.{ 0xFD, 0xAE, 0x01 }, // i32x4.add
        &.{ 0xFD, 0xB1, 0x01 }, // i32x4.sub
        &.{ 0xFD, 0xCE, 0x01 }, // i64x2.add
        &.{ 0xFD, 0xD1, 0x01 }, // i64x2.sub
    };
    for (binops) |op| {
        try code.append(a, @intCast(6 + op.len)); // body size
        try code.appendSlice(a, &.{ 0x00, 0x20, 0x00, 0x20, 0x01 });
        try code.appendSlice(a, op);
        try code.append(a, 0x0B);
    }
    try code.appendSlice(a, &.{ 0x06, 0x00, 0x20, 0x00, 0xFD, 0x4D, 0x0B }); // v128.not
    try code.append(a, 0x14); // v128.const body size (20)
    try code.append(a, 0x00);
    try code.appendSlice(a, &.{ 0xFD, 0x0C });
    try code.appendSlice(a, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 });
    try code.append(a, 0x0B);
    try code.appendSlice(a, &.{ 0x08, 0x00, 0x20, 0x00, 0xFD, 0x00, 0x00, 0x00, 0x0B }); // v128.load
    try code.append(a, 0x2A); // chain body size (42)
    try code.append(a, 0x00);
    try code.appendSlice(a, &.{ 0xFD, 0x0C });
    try code.appendSlice(a, &.{ 0xFF, 0x0F, 0xFF, 0x0F, 0xFF, 0x0F, 0xFF, 0x0F, 0xFF, 0x0F, 0xFF, 0x0F, 0xFF, 0x0F, 0xFF, 0x0F });
    try code.appendSlice(a, &.{ 0xFD, 0x0C });
    try code.appendSlice(a, &.{ 0x0F, 0xF0, 0x0F, 0xF0, 0x0F, 0xF0, 0x0F, 0xF0, 0x0F, 0xF0, 0x0F, 0xF0, 0x0F, 0xF0, 0x0F, 0xF0 });
    try code.appendSlice(a, &.{ 0xFD, 0x6E, 0xFD, 0x4D, 0x0B }); // i8x16.add, v128.not
    try appendSection(&wasm, a, 10, code.items);

    return wasm.toOwnedSlice(a);
}

test "LoongArch 64 SIMD JIT: Compiled Presence of the Whole Surface, by Index" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const a = std.testing.allocator;
    const wasm = try buildSimdModule(a);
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
    try std.testing.expectEqual(@as(usize, 14), disp.compiled_funcs.items.len);
    for (0..14) |idx| {
        var found = false;
        for (disp.compiled_funcs.items) |cf| {
            if (cf.func_idx == idx) found = true;
        }
        try std.testing.expect(found);
    }
    // The load function executes natively through the bridge:
    // in-bounds and boundary addresses complete, the first
    // out-of-bounds address traps with the memory error.
    _ = try disp.invoke(&store, 12, &.{0});
    _ = try disp.invoke(&store, 12, &.{65520});
    try std.testing.expectError(error.MemoryOutOfBounds, disp.invoke(&store, 12, &.{65521}));
    try std.testing.expectError(error.MemoryOutOfBounds, disp.invoke(&store, 12, &.{65536}));
    // The composed chain runs natively end to end as well.
    _ = try disp.invoke(&store, 13, &.{});
    _ = try disp.invoke(&store, 11, &.{});
}

// ----------------------------------------------------------------
// Value level: direct Mach encodings on a test-owned context.
// ----------------------------------------------------------------

const SeqMem = struct { base: [*]u8, size: usize };

fn runSeq(a: std.mem.Allocator, consts: []const u128, seq: []const MachInstr, mem: ?SeqMem) !u128 {
    var store = zygos.Store.init(a);
    defer store.deinit();
    var jit_ctx = jit.JitContext{ .store = &store };
    // The stack limit is taken from an address in this frame
    // with a wide margin: the context itself is tens of
    // kilobytes, so a limit derived from its own address can
    // sit above the stack pointer at the call and fire the
    // overflow path spuriously.
    var stack_marker: u8 = 0;
    jit_ctx.stack_limit = @intFromPtr(&stack_marker) - 1024 * 1024;
    if (mem) |m| {
        jit_ctx.memory_base = m.base;
        jit_ctx.memory_size = m.size;
    }
    var cfg = jit.ControlFlowGraph.init(a);
    defer cfg.deinit();
    for (consts) |c| try cfg.simd_consts.append(c);

    var enc = jit.LoongArch64MachEncoder.init(a);
    defer enc.deinit();
    enc.cfg = &cfg;
    try jit.emitPrologueLoongArch64(&enc, 1);
    try jit.emitLoongArch64ParamSave(&enc, 1, 0);
    for (seq) |mi| try enc.encode(mi);
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFE });
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFF });
    try jit.emitEpilogueLoongArch64(&enc);
    try enc.resolveJumps();

    var code_mem = try jit.JitMemory.alloc(a, enc.code.items.len);
    defer code_mem.deinit();
    _ = try code_mem.writeCode(enc.code.items);
    try code_mem.protectAndFlush();
    const fn_ptr: *const fn (*jit.JitContext) callconv(.c) *const u128 = @ptrCast(@alignCast(code_mem.ptr));
    return fn_ptr(&jit_ctx).*;
}

fn constInstr(rd: u8, idx: i64) MachInstr {
    return .{ .kind = .simd_v128_const_helper, .rd = rd, .imm = idx, .mem_offset = CTX_SLOT };
}

fn checkBinop(a: std.mem.Allocator, kind: MachInstrKind, x: u128, y: u128, expected: u128) !void {
    const seq = [_]MachInstr{
        constInstr(LA_A1, 0),
        constInstr(LA_A2, 1),
        .{ .kind = kind, .rd = LA_A0, .rn = LA_A1, .rm = LA_A2, .mem_offset = CTX_SLOT },
    };
    const got = try runSeq(a, &.{ x, y }, &seq, null);
    try std.testing.expectEqual(expected, got);
}

fn lane(comptime bits: u8, v: u128, i: usize) u64 {
    const mask: u128 = (@as(u128, 1) << bits) - 1;
    return @truncate((v >> (@as(u7, @intCast(bits)) * @as(u7, @intCast(i)))) & mask);
}

fn pack(comptime bits: u8, lanes: []const u64) u128 {
    var v: u128 = 0;
    for (lanes, 0..) |l, i| {
        v |= @as(u128, l) << (@as(u7, @intCast(bits)) * @as(u7, @intCast(i)));
    }
    return v;
}

fn addSub(comptime bits: u8, x: u128, y: u128, is_sub: bool) u128 {
    const n = 128 / bits;
    const mask: u64 = if (bits == 64) ~@as(u64, 0) else (@as(u64, 1) << bits) - 1;
    var lanes: [16]u64 = undefined;
    for (0..n) |i| {
        lanes[i] = if (is_sub)
            (lane(bits, x, i) -% lane(bits, y, i)) & mask
        else
            (lane(bits, x, i) +% lane(bits, y, i)) & mask;
    }
    return pack(bits, lanes[0..n]);
}

test "LoongArch 64 SIMD JIT: Native LSX Values per Lane Width" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const a = std.testing.allocator;
    // Byte lanes with carries inside every lane.
    const x8 = pack(8, &.{ 0x00, 0x7F, 0x80, 0xFF, 0x01, 0xFE, 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x7E, 0x81, 0xC0 });
    const y8 = pack(8, &.{ 0x01, 0x01, 0x80, 0x01, 0xFF, 0x02, 0xF0, 0xE0, 0xD0, 0xC0, 0xB0, 0xA0, 0x90, 0x82, 0x7F, 0x40 });
    try checkBinop(a, .simd_i8x16_add_helper, x8, y8, addSub(8, x8, y8, false));
    try checkBinop(a, .simd_v128_and_helper, x8, y8, x8 & y8);
    try checkBinop(a, .simd_v128_or_helper, x8, y8, x8 | y8);
    try checkBinop(a, .simd_v128_xor_helper, x8, y8, x8 ^ y8);
    // Halfword lanes: borrows and carries that cross byte
    // boundaries, so a byte-wise implementation fails.
    const x16 = pack(16, &.{ 0x0100, 0xFFFF, 0x8000, 0x0001, 0x1234, 0xFF00, 0x00FF, 0x7FFF });
    const y16 = pack(16, &.{ 0x0001, 0x0001, 0x8000, 0x0002, 0x0F0F, 0x00FF, 0xFF00, 0x0001 });
    try checkBinop(a, .simd_i16x8_add_helper, x16, y16, addSub(16, x16, y16, false));
    try checkBinop(a, .simd_i16x8_sub_helper, x16, y16, addSub(16, x16, y16, true));
    // Word lanes with carries across halfword boundaries.
    const x32 = pack(32, &.{ 0x00010000, 0xFFFFFFFF, 0x80000000, 0x0000FFFF });
    const y32 = pack(32, &.{ 0x00000001, 0x00000001, 0x80000000, 0xFFFF0000 });
    try checkBinop(a, .simd_i32x4_add_helper, x32, y32, addSub(32, x32, y32, false));
    try checkBinop(a, .simd_i32x4_sub_helper, x32, y32, addSub(32, x32, y32, true));
    // Doubleword lanes with full-width wrap.
    const x64 = pack(64, &.{ 0xFFFFFFFFFFFFFFFF, 0x0123456789ABCDEF });
    const y64 = pack(64, &.{ 0x0000000000000001, 0xFEDCBA9876543210 });
    try checkBinop(a, .simd_i64x2_add_helper, x64, y64, addSub(64, x64, y64, false));
    try checkBinop(a, .simd_i64x2_sub_helper, x64, y64, addSub(64, x64, y64, true));
    // The unary form, and delivery into / staging out of the FP
    // bank: the constant lands in f5 (encoded 32 + 5), the add
    // consumes it from there.
    {
        const seq = [_]MachInstr{
            constInstr(32 + 5, 0),
            constInstr(LA_A2, 1),
            .{ .kind = .simd_i8x16_add_helper, .rd = LA_A0, .rn = 32 + 5, .rm = LA_A2, .mem_offset = CTX_SLOT },
        };
        const got = try runSeq(a, &.{ x8, y8 }, &seq, null);
        try std.testing.expectEqual(addSub(8, x8, y8, false), got);
    }
    {
        const seq = [_]MachInstr{
            constInstr(LA_A1, 0),
            .{ .kind = .simd_v128_not_helper, .rd = LA_A0, .rn = LA_A1, .mem_offset = CTX_SLOT },
        };
        const got = try runSeq(a, &.{x8}, &seq, null);
        try std.testing.expectEqual(~x8, got);
    }
}

test "LoongArch 64 SIMD JIT: Pool Rotation Keeps Operands Apart" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const a = std.testing.allocator;
    // Three constants and two operations: if the pool index did
    // not advance per operation, a later constant would
    // overwrite an operand that is still live.
    const x: u128 = 0xFF0F_FF0F_FF0F_FF0F_FF0F_FF0F_FF0F_FF0F;
    const y: u128 = 0x0FF0_0FF0_0FF0_0FF0_0FF0_0FF0_0FF0_0FF0;
    const z: u128 = 0x3333_3333_3333_3333_3333_3333_3333_3333;
    const seq = [_]MachInstr{
        constInstr(LA_A1, 0),
        constInstr(LA_A2, 1),
        .{ .kind = .simd_i8x16_add_helper, .rd = LA_A1, .rn = LA_A1, .rm = LA_A2, .mem_offset = CTX_SLOT },
        constInstr(LA_A2, 2),
        .{ .kind = .simd_v128_and_helper, .rd = LA_A0, .rn = LA_A1, .rm = LA_A2, .mem_offset = CTX_SLOT },
    };
    const got = try runSeq(a, &.{ x, y, z }, &seq, null);
    try std.testing.expectEqual(addSub(8, x, y, false) & z, got);
}

test "LoongArch 64 SIMD JIT: Native v128 Load from Context Memory" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const a = std.testing.allocator;
    var buf: [64]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i * 7 + 3);
    const mem: SeqMem = .{ .base = &buf, .size = buf.len };
    // The address operand is a guest address, as in the helper:
    // the sequence adds the context memory base itself.
    {
        const seq = [_]MachInstr{
            .{ .kind = .mov_imm64, .rd = LA_A1, .imm = 0, .op_size = 64 },
            .{ .kind = .simd_v128_load_helper, .rd = LA_A0, .rn = LA_A1, .imm = 8, .mem_offset = CTX_SLOT },
        };
        const got = try runSeq(a, &.{}, &seq, mem);
        var bytes: [16]u8 = undefined;
        @memcpy(&bytes, buf[8..24]);
        try std.testing.expectEqual(@as(u128, @bitCast(bytes)), got);
    }
    {
        const seq = [_]MachInstr{
            .{ .kind = .mov_imm64, .rd = LA_A1, .imm = 16, .op_size = 64 },
            .{ .kind = .simd_v128_load_helper, .rd = LA_A0, .rn = LA_A1, .imm = 32, .mem_offset = CTX_SLOT },
        };
        const got = try runSeq(a, &.{}, &seq, mem);
        var bytes: [16]u8 = undefined;
        @memcpy(&bytes, buf[48..64]);
        try std.testing.expectEqual(@as(u128, @bitCast(bytes)), got);
    }
}

// ----------------------------------------------------------------
// i8x16.shuffle (343d): presence at the dispatcher level and
// values at the encoder level, over the same patterns the host
// battery uses. The reference transcribes the interpreter's
// shuffle (src/vm/instructions/simd.zig, case 13).
// ----------------------------------------------------------------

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
        const ln = lanes[i];
        res[i] = if (ln < 16) xa[ln] else ya[ln - 16];
    }
    return @bitCast(res);
}

fn buildShuffleModule(a: std.mem.Allocator) ![]u8 {
    var wasm = std.ArrayList(u8).empty;
    errdefer wasm.deinit(a);
    try wasm.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    try appendSection(&wasm, a, 1, &.{ 1, 0x60, 0x02, 0x7B, 0x7B, 0x01, 0x7B });
    var funcs = std.ArrayList(u8).empty;
    defer funcs.deinit(a);
    try funcs.append(a, shuffle_patterns.len);
    for (0..shuffle_patterns.len) |_| try funcs.append(a, 0);
    try appendSection(&wasm, a, 3, funcs.items);
    var code = std.ArrayList(u8).empty;
    defer code.deinit(a);
    try code.append(a, shuffle_patterns.len);
    for (shuffle_patterns) |lanes| {
        try code.append(a, 24); // body size
        try code.appendSlice(a, &.{ 0x00, 0x20, 0x00, 0x20, 0x01, 0xFD, 0x0D });
        try code.appendSlice(a, &lanes);
        try code.append(a, 0x0B);
    }
    try appendSection(&wasm, a, 10, code.items);
    return wasm.toOwnedSlice(a);
}

test "LoongArch 64 SIMD JIT: i8x16.shuffle Compiled Presence, by Index" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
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
    try std.testing.expectEqual(@as(usize, shuffle_patterns.len), disp.compiled_funcs.items.len);
    for (0..shuffle_patterns.len) |idx| {
        var found = false;
        for (disp.compiled_funcs.items) |cf| {
            if (cf.func_idx == idx) found = true;
        }
        try std.testing.expect(found);
    }
}

fn checkShuffle(a: std.mem.Allocator, x: u128, y: u128, lanes: [16]u8) !void {
    const seq = [_]MachInstr{
        constInstr(LA_A1, 0),
        constInstr(LA_A2, 1),
        .{ .kind = .simd_i8x16_shuffle_helper, .rd = LA_A0, .rn = LA_A1, .rm = LA_A2, .imm = 2, .mem_offset = CTX_SLOT },
    };
    const got = try runSeq(a, &.{ x, y, @as(u128, @bitCast(lanes)) }, &seq, null);
    try std.testing.expectEqual(refShuffle(x, y, lanes), got);
}

test "LoongArch 64 SIMD JIT: i8x16.shuffle Gather Values per Pattern" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const a = std.testing.allocator;
    const x: u128 = @bitCast([16]u8{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F });
    const y: u128 = @bitCast([16]u8{ 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8, 0xA9, 0xAA, 0xAB, 0xAC, 0xAD, 0xAE, 0xAF });
    for (shuffle_patterns) |lanes| try checkShuffle(a, x, y, lanes);
    const x2: u128 = @bitCast([16]u8{ 0x80, 0x01, 0xFE, 0x40, 0x20, 0xC0, 0x07, 0x88, 0x99, 0xAA, 0x55, 0x33, 0xCC, 0x0F, 0xF0, 0x77 });
    const y2: u128 = @bitCast([16]u8{ 0x11, 0x92, 0x23, 0xB4, 0x35, 0xC6, 0x47, 0xD8, 0x59, 0xEA, 0x6B, 0xFC, 0x7D, 0x0E, 0x8F, 0x60 });
    for (shuffle_patterns) |lanes| try checkShuffle(a, x2, y2, lanes);
    // Operands staged out of the FP bank: the constants land
    // in f5/f6 (encoded 32 + n) -- first one operand, then both,
    // which is the case where the gather's byte temporary has
    // to move out of the staged pointer's way.
    {
        const lanes = shuffle_patterns[3];
        const seq = [_]MachInstr{
            constInstr(32 + 5, 0),
            constInstr(LA_A2, 1),
            .{ .kind = .simd_i8x16_shuffle_helper, .rd = LA_A0, .rn = 32 + 5, .rm = LA_A2, .imm = 2, .mem_offset = CTX_SLOT },
        };
        const got = try runSeq(a, &.{ x, y, @as(u128, @bitCast(lanes)) }, &seq, null);
        try std.testing.expectEqual(refShuffle(x, y, lanes), got);
    }
    {
        const lanes = shuffle_patterns[6];
        const seq = [_]MachInstr{
            constInstr(32 + 5, 0),
            constInstr(32 + 6, 1),
            .{ .kind = .simd_i8x16_shuffle_helper, .rd = LA_A0, .rn = 32 + 5, .rm = 32 + 6, .imm = 2, .mem_offset = CTX_SLOT },
        };
        const got = try runSeq(a, &.{ x, y, @as(u128, @bitCast(lanes)) }, &seq, null);
        try std.testing.expectEqual(refShuffle(x, y, lanes), got);
    }
}

// ----------------------------------------------------------------
// LA-DOT-U1: the dot products. The reference transcriptions
// follow the interpreter's three forms (simd_ext.zig): the
// strict pairwise i16 dot into i32, the relaxed pairwise i8
// dot into wrapping i16, and the relaxed four-lane i8 dot
// into i32. The two-operand _add_s transcription is the
// zero-accumulator case; the compiled form adds the
// accumulator the CFG builder threads through
// cfg.extra_args, proven by the trinop checks below.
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

fn refDotI8x16S(x: u128, y: u128) u128 {
    const a: [16]i8 = @bitCast(x);
    const b: [16]i8 = @bitCast(y);
    var r: [8]i16 = undefined;
    for (0..8) |i| {
        r[i] = @as(i16, a[2 * i]) *% @as(i16, b[2 * i]) +% @as(i16, a[2 * i + 1]) *% @as(i16, b[2 * i + 1]);
    }
    return @bitCast(r);
}

fn refDotI8x16AddS(x: u128, y: u128) u128 {
    const a: [16]i8 = @bitCast(x);
    const b: [16]i8 = @bitCast(y);
    var r: [4]i32 = undefined;
    for (0..4) |i| {
        var d: i32 = 0;
        for (0..4) |j| {
            d +%= @as(i32, a[4 * i + j]) *% @as(i32, b[4 * i + j]);
        }
        r[i] = d;
    }
    return @bitCast(r);
}

fn refDotI8x16AddS3(x: u128, y: u128, c: u128) u128 {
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

test "LoongArch 64 SIMD JIT: Dot Products Compiled Presence, by Index" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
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

test "LoongArch 64 SIMD JIT: Dot Product Values" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const a = std.testing.allocator;
    // Strict form: the wrapping corner (every product 2^30,
    // every sum 2^31), mixed signs, and a zero operand.
    const s_min = pack(16, &.{ 0x8000, 0x8000, 0x8000, 0x8000, 0x8000, 0x8000, 0x8000, 0x8000 });
    try checkBinop(a, .simd_i32x4_dot_i16x8_s_helper, s_min, s_min, refDotI16x8S(s_min, s_min));
    const s_a = pack(16, &.{ 0xFFFC, 0x0003, 0x8000, 0x7FFF, 0xFFFF, 0x0001, 0x4000, 0xC000 });
    const s_b = pack(16, &.{ 0x03E8, 0xF830, 0x0002, 0xFFFE, 0x8000, 0x7FFF, 0xFFFF, 0x0001 });
    try checkBinop(a, .simd_i32x4_dot_i16x8_s_helper, s_a, s_b, refDotI16x8S(s_a, s_b));
    try checkBinop(a, .simd_i32x4_dot_i16x8_s_helper, 0, s_b, refDotI16x8S(0, s_b));
    // Relaxed pairwise form: the wrapping corner (every pair
    // sums to 32768, which wraps to -32768 in i16) and mixed
    // signs across the pairs.
    const p_min = pack(8, &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80 });
    try checkBinop(a, .simd_i32x4_dot_i8x16_s_helper, p_min, p_min, refDotI8x16S(p_min, p_min));
    const p_a = pack(8, &.{ 0x80, 0x7F, 0xFF, 0x01, 0x40, 0xC0, 0x7F, 0x80, 0x00, 0x05, 0xFB, 0x64, 0x9C, 0x02, 0xFE, 0x2A });
    const p_b = pack(8, &.{ 0x7F, 0x7F, 0x80, 0x80, 0x03, 0x03, 0xFE, 0xFE, 0x09, 0xF7, 0x0B, 0xF5, 0x01, 0xFF, 0x7F, 0x80 });
    try checkBinop(a, .simd_i32x4_dot_i8x16_s_helper, p_a, p_b, refDotI8x16S(p_a, p_b));
    // Relaxed four-lane form: the corner where a pairwise
    // 16-bit sum would wrap (pairs of 16384 products, exact
    // group sum 65536), and an asymmetric pattern whose first
    // group separates the pairing (pair sums 32768 and 0).
    try checkBinop(a, .simd_i32x4_dot_i8x16_u_helper, p_min, p_min, refDotI8x16AddS(p_min, p_min));
    const g_a = pack(8, &.{ 0x80, 0x80, 0x00, 0x00, 0x01, 0x02, 0x03, 0x04, 0xFF, 0xFE, 0xFD, 0xFC, 0x7F, 0x7F, 0x7F, 0x7F });
    const g_b = pack(8, &.{ 0x80, 0x80, 0x05, 0x07, 0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01, 0x02, 0x02, 0x02, 0x02 });
    try checkBinop(a, .simd_i32x4_dot_i8x16_u_helper, g_a, g_b, refDotI8x16AddS(g_a, g_b));
    try checkBinop(a, .simd_i32x4_dot_i8x16_u_helper, p_a, p_b, refDotI8x16AddS(p_a, p_b));
    // Delivery into / staging out of the FP bank, as in the
    // LA-U4 value test: the first operand lands in f5
    // (encoded 32 + 5) and the dot consumes it from there.
    {
        const seq = [_]MachInstr{
            constInstr(32 + 5, 0),
            constInstr(LA_A2, 1),
            .{ .kind = .simd_i32x4_dot_i16x8_s_helper, .rd = LA_A0, .rn = 32 + 5, .rm = LA_A2, .mem_offset = CTX_SLOT },
        };
        const got = try runSeq(a, &.{ s_a, s_b }, &seq, null);
        try std.testing.expectEqual(refDotI16x8S(s_a, s_b), got);
    }
}

fn checkTrinop(a: std.mem.Allocator, x: u128, y: u128, c: u128) !void {
    const LA_A3: u8 = 7;
    const seq = [_]MachInstr{
        constInstr(LA_A1, 0),
        constInstr(LA_A2, 1),
        constInstr(LA_A3, 2),
        .{ .kind = .simd_i32x4_dot_i8x16_u_helper, .rd = LA_A0, .rn = LA_A1, .rm = LA_A2, .op_size = LA_A3, .has_index = true, .mem_offset = CTX_SLOT },
    };
    const got = try runSeq(a, &.{ x, y, c }, &seq, null);
    try std.testing.expectEqual(refDotI8x16AddS3(x, y, c), got);
}

test "LoongArch 64 SIMD JIT: Dot Add Accumulator Values" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const a = std.testing.allocator;
    const minv: u128 = @bitCast([16]i8{ -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128 });
    const mixa: u128 = @bitCast([16]i8{ -1, -2, 127, -128, 0, 1, -5, 100, -100, 5, -11, -128, 127, 127, -128, 42 });
    const mixb: u128 = @bitCast([16]i8{ 127, 127, -128, -128, 3, 3, -2, -2, 9, -9, 11, -11, 1, -1, 127, -128 });
    const detb: u128 = @bitCast([16]i8{ 0, 1, 2, 3, 127, 64, 32, 16, 8, 4, 2, 1, 0, 127, 100, 50 });
    try checkTrinop(a, minv, minv, @bitCast([4]i32{ 1, -1, 2147483647, -2147483648 }));
    try checkTrinop(a, minv, minv, 0);
    try checkTrinop(a, mixa, mixb, @bitCast([4]i32{ 100000, -200000, 300000, -400000 }));
    try checkTrinop(a, mixa, detb, @bitCast([4]i32{ 7, -3, 123456789, -987654321 }));
    try checkTrinop(a, mixa, mixb, 0);
    var prng = std.Random.DefaultPrng.init(0x1A2B_3C4D_5E6F_7788);
    const rand = prng.random();
    for (0..128) |_| {
        try checkTrinop(a, rand.int(u128), rand.int(u128), rand.int(u128));
    }
}

test "LoongArch 64 SIMD JIT: Dot Add Selection Carries the Accumulator" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const a = std.testing.allocator;
    var dec = zygos.decoder.Decoder.init(&dot_module_bytes);
    var mod = try dec.decode(a);
    defer mod.deinit();
    var cfg = try jit.buildCfg(a, mod.types[mod.functions[2]].def.func, mod.codes[2], false, &mod, false);
    defer cfg.deinit();
    var acc_vreg: ?u16 = null;
    for (cfg.blocks.items) |*blk| {
        for (blk.instructions.items) |ins| {
            if (ins.arg_len == 1) acc_vreg = cfg.extra_args.items[ins.arg_start];
        }
    }
    try std.testing.expect(acc_vreg != null);
    var reg_map: [256]u8 = undefined;
    for (0..256) |i| reg_map[i] = @intCast(i % 64);
    var mach = try zygos.jit.instruction_selector.selectInstructionsLoongArch64(a, &cfg, &reg_map, 0, 3, 0);
    defer mach.deinit();
    var saw_add = false;
    for (mach.items) |mi| {
        if (mi.kind == .simd_i32x4_dot_i8x16_u_helper) {
            saw_add = true;
            try std.testing.expect(mi.has_index);
            try std.testing.expectEqual(reg_map[acc_vreg.?], mi.op_size);
        }
    }
    try std.testing.expect(saw_add);
}
