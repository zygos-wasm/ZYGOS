//! Relaxed dot product execution battery (host levels).
//!
//! The reference is the interpreter (src/vm/instructions/
//! simd_ext.zig, executeRelaxedSimd): both relaxed forms read
//! both operands as signed bytes -- the pairwise form sums the
//! products into wrapping i16 lanes, the four-lane form sums
//! them in i32 and adds the third operand, the accumulator.
//! Three levels. The engine level runs the dot module through
//! the interpreter by name and compares against the
//! transcriptions below, pinning the reference itself. The
//! compiled-presence level asserts the optimizing JIT compiles
//! all three functions on the host. The Mach level executes the
//! helper kinds the X64 selector emits, on the host encoder with
//! a test-owned JitContext (the avx512_sve pattern), over corner
//! vectors and a seeded random sweep.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const X64Encoder = zygos.jit_impl.X64Encoder;
const X64Reg = zygos.jit_impl.X64Reg;
const JitContext = zygos.jit_impl.JitContext;
const MachInstrKind = zygos.jit.instruction_selector.MachInstrKind;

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

const corner_a = [_][16]i8{
    .{ -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128 },
    .{ 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127 },
    .{ -1, -2, 127, -128, 0, 1, -5, 100, -100, 5, -11, -128, 127, 127, -128, 42 },
    .{ -1, -2, 127, -128, 0, 1, -5, 100, -100, 5, -11, -128, 127, 127, -128, 42 },
    .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127 },
};
const corner_b = [_][16]i8{
    .{ -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128 },
    .{ -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128 },
    .{ 127, 127, -128, -128, 3, 3, -2, -2, 9, -9, 11, -11, 1, -1, 127, -128 },
    .{ 0, 1, 2, 3, 127, 64, 32, 16, 8, 4, 2, 1, 0, 127, 100, 50 },
    .{ -1, -2, 127, -128, 0, 1, -5, 100, -100, 5, -11, -128, 127, 127, -128, 42 },
    .{ -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128 },
};
const corner_c = [_][4]i32{
    .{ 0, 0, 0, 0 },
    .{ 1, -1, 2147483647, -2147483648 },
    .{ 100000, -200000, 300000, -400000 },
    .{ -2147483648, 2147483647, -1, 1 },
    .{ 7, -3, 123456789, -987654321 },
    .{ 0, 0, 0, 0 },
};

test "Relaxed dot products: interpreter end-to-end values" {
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

    const Case = struct { x: u128, y: u128, c: u128 };
    var cases: [corner_a.len + 128]Case = undefined;
    for (corner_a, corner_b, corner_c, 0..) |ca, cb, cc, i| {
        cases[i] = .{ .x = @bitCast(ca), .y = @bitCast(cb), .c = @bitCast(cc) };
    }
    var prng = std.Random.DefaultPrng.init(0xA5A5_1234_5EED_0001);
    const rand = prng.random();
    for (corner_a.len..cases.len) |i| {
        cases[i] = .{ .x = rand.int(u128), .y = rand.int(u128), .c = rand.int(u128) };
    }
    for (cases) |case| {
        const rs = try instance.invokeFunctionName(a, &store, "dot_s", &.{ .{ .v128 = case.x }, .{ .v128 = case.y } });
        defer a.free(rs);
        try std.testing.expectEqual(@as(usize, 1), rs.len);
        try std.testing.expectEqual(refDotI16x8S(case.x, case.y), rs[0].v128);
        const rp = try instance.invokeFunctionName(a, &store, "dot_pair", &.{ .{ .v128 = case.x }, .{ .v128 = case.y } });
        defer a.free(rp);
        try std.testing.expectEqual(refRelaxedPair(case.x, case.y), rp[0].v128);
        const ra = try instance.invokeFunctionName(a, &store, "dot_add", &.{ .{ .v128 = case.x }, .{ .v128 = case.y }, .{ .v128 = case.c } });
        defer a.free(ra);
        try std.testing.expectEqual(refRelaxedAdd(case.x, case.y, case.c), ra[0].v128);
    }
}

test "Relaxed dot products: compiled presence on the host, by index" {
    if (comptime builtin.cpu.arch != .x86_64) return;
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
    const disp = try zygos.jit.impl.compileModuleJit(a, &module, false);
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

fn runMach(a: std.mem.Allocator, kind: MachInstrKind, x: u128, y: u128, acc: ?u128) !u128 {
    var store = zygos.vm.Store.init(a);
    defer store.deinit();
    var ctx = JitContext{ .store = &store };
    const arg1 = if (builtin.os.tag == .windows) @backingInt(X64Reg.rdx) else @backingInt(X64Reg.rsi);
    const arg2 = if (builtin.os.tag == .windows) @backingInt(X64Reg.r8) else @backingInt(X64Reg.rdx);
    const arg3 = if (builtin.os.tag == .windows) @backingInt(X64Reg.r9) else @backingInt(X64Reg.rcx);
    const used_saved = [_]u8{ @backingInt(X64Reg.rbx), @backingInt(X64Reg.r12), @backingInt(X64Reg.r13) };
    var enc = X64Encoder.init(a);
    defer enc.deinit();
    try zygos.jit_impl.emitPrologueX64(&enc, 0, 0, &used_saved);
    try enc.emitMovRegReg(@backingInt(X64Reg.rbx), arg1, 64);
    try enc.emitMovRegReg(@backingInt(X64Reg.r12), arg2, 64);
    try enc.emitMovRegReg(@backingInt(X64Reg.r13), arg3, 64);
    try enc.encode(.{
        .kind = kind,
        .rd = @backingInt(X64Reg.rax),
        .rn = @backingInt(X64Reg.rbx),
        .rm = @backingInt(X64Reg.r12),
        .op_size = @backingInt(X64Reg.r13),
        .has_index = acc != null,
    });
    try zygos.jit_impl.emitEpilogueX64(&enc, &used_saved);
    var mem = try zygos.jit.JitMemory.alloc(a, 4096);
    defer mem.deinit();
    _ = try mem.writeCode(enc.getCode());
    try mem.protectAndFlush();
    const VecPtrFn = *const fn (*JitContext, [*]const u8, [*]const u8, [*]const u8) callconv(.c) usize;
    const fn_ptr: VecPtrFn = @ptrCast(mem.getExecutablePtr());
    const xb align(16) = x;
    const yb align(16) = y;
    const cb align(16) = acc orelse 0;
    const out: *const u128 = @ptrFromInt(fn_ptr(&ctx, @ptrCast(&xb), @ptrCast(&yb), @ptrCast(&cb)));
    return out.*;
}

test "Relaxed dot products: X64 Mach values" {
    if (comptime builtin.cpu.arch != .x86_64) return;
    const a = std.testing.allocator;
    // Corners first: the all -128 pair is the wrapping corner of
    // the pairwise form (every pair sums to 32768) and the
    // accumulator corners carry i32 extremes.
    for (corner_a, corner_b, corner_c) |ca, cb, cc| {
        const x: u128 = @bitCast(ca);
        const y: u128 = @bitCast(cb);
        const c: u128 = @bitCast(cc);
        try std.testing.expectEqual(refDotI16x8S(x, y), try runMach(a, .avx512_vpmaddwd_helper, x, y, null));
        try std.testing.expectEqual(refRelaxedPair(x, y), try runMach(a, .simd_i32x4_dot_i8x16_s_helper, x, y, null));
        try std.testing.expectEqual(refRelaxedAdd(x, y, c), try runMach(a, .simd_i32x4_dot_i8x16_u_helper, x, y, c));
        try std.testing.expectEqual(refRelaxedAdd(x, y, 0), try runMach(a, .simd_i32x4_dot_i8x16_u_helper, x, y, null));
    }
    var prng = std.Random.DefaultPrng.init(0xA5A5_1234_5EED_0001);
    const rand = prng.random();
    for (0..256) |_| {
        const x = rand.int(u128);
        const y = rand.int(u128);
        const c = rand.int(u128);
        try std.testing.expectEqual(refDotI16x8S(x, y), try runMach(a, .avx512_vpmaddwd_helper, x, y, null));
        try std.testing.expectEqual(refRelaxedPair(x, y), try runMach(a, .simd_i32x4_dot_i8x16_s_helper, x, y, null));
        try std.testing.expectEqual(refRelaxedAdd(x, y, c), try runMach(a, .simd_i32x4_dot_i8x16_u_helper, x, y, c));
    }
}

test "Relaxed dot products: X64 selection binds kinds to opcodes" {
    if (comptime builtin.cpu.arch != .x86_64) return;
    const a = std.testing.allocator;
    var dec = zygos.decoder.Decoder.init(&dot_module_bytes);
    var mod = try dec.decode(a);
    defer mod.deinit();
    var reg_map = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31 };
    // Function 1 is dot_pair: the pairwise kind, never the add kind.
    {
        var cfg = try zygos.jit.impl.buildCfg(a, mod.types[mod.functions[1]].def.func, mod.codes[1], false, &mod, false);
        defer cfg.deinit();
        var mach = try zygos.jit.impl.selectInstructionsX64(a, &cfg, &reg_map, 0, 0, 0, 0);
        defer mach.deinit();
        var saw_pair = false;
        for (mach.items) |mi| {
            try std.testing.expect(mi.kind != .simd_i32x4_dot_i8x16_u_helper);
            if (mi.kind == .simd_i32x4_dot_i8x16_s_helper) saw_pair = true;
        }
        try std.testing.expect(saw_pair);
    }
    // Function 2 is dot_add: the add kind carrying the
    // accumulator (has_index), never the pairwise kind.
    {
        var cfg = try zygos.jit.impl.buildCfg(a, mod.types[mod.functions[2]].def.func, mod.codes[2], false, &mod, false);
        defer cfg.deinit();
        var mach = try zygos.jit.impl.selectInstructionsX64(a, &cfg, &reg_map, 0, 0, 0, 0);
        defer mach.deinit();
        var saw_add = false;
        for (mach.items) |mi| {
            try std.testing.expect(mi.kind != .simd_i32x4_dot_i8x16_s_helper);
            if (mi.kind == .simd_i32x4_dot_i8x16_u_helper) {
                saw_add = true;
                try std.testing.expect(mi.has_index);
            }
        }
        try std.testing.expect(saw_add);
    }
}
