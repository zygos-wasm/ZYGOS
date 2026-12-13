//! direct_abi_trampoline_test.zig — Regression tests for the Direct
//! ABI trampolines (item 346d).
//!
//! The claim under test is a mechanism, not a speed: for a plain
//! c_func host target in the scalar class (0-8 parameters in
//! {i32, i64, f32, f64}, 0-1 results in the same set), a call from
//! JIT code must go through the generated per-signature trampoline —
//! no [8]Value boxing, no round trip through vm.invoke — and the
//! target must receive its arguments in its real C ABI positions.
//! Since the generic fallback is honest since the residue microfront
//! (it calls the same targets correctly through the descriptor
//! stub), a correct result alone cannot prove the trampoline path:
//! these tests assert the path evidence — the store's
//! jit_trampoline_hits counter and the per-signature cache entries
//! with their use counts — alongside results and the arguments the
//! instrumented targets actually received.
//!
//! The modules are generated with independent decode-back (corpus
//! construcao-346d/gen_modules.py): MATRIX exercises the ABI
//! position matrix (register fills, stack arguments, interleaved
//! GP/FP, the 8-parameter class ceiling, f32 and void results);
//! CALLREF exercises the call_ref and call_indirect funnels. The
//! dispatcher entry point caps at 6 parameters, so the 7- and
//! 8-parameter wrappers take a prefix of their arguments as
//! parameters and supply the rest as wasm constants — the trampoline
//! still has to place every position.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const abi_trampolines = zygos.jit.abi_trampolines;

fn trampolineHits(store: *const zygos.Store) u64 {
    return store.metrics.jit_trampoline_hits.load(.monotonic);
}

fn dummyHostFn(userdata: ?*anyopaque, alloc: std.mem.Allocator, s: *zygos.Store, args: []const zygos.Value, results: []zygos.Value) zygos.errors.WasmError!void {
    _ = userdata;
    _ = alloc;
    _ = s;
    _ = args;
    _ = results;
    return error.UnreachableInstruction;
}

fn makeCFunc(allocator: std.mem.Allocator, store: *zygos.Store, params: []const zygos.types.ValType, results: []const zygos.types.ValType, c_fn: *const anyopaque) !u32 {
    const ft = try zygos.vm.cloneFuncType(allocator, .{ .params = params, .results = results });
    defer allocator.free(ft.params);
    defer allocator.free(ft.results);
    const addr = try zygos.vm.createHostFunction(allocator, store, ft, dummyHostFn, null);
    store.funcs.items[addr].host.c_func = c_fn;
    return addr;
}

// ---------------------------------------------------------------------------
// Test 1: the 346d study probe, promoted — results, received
// arguments, and the trampoline path evidence.
// ---------------------------------------------------------------------------

const Probe = struct {
    var add3_calls: u32 = 0;
    var add3_seen: [3]i32 = .{ 0, 0, 0 };
    var fadd_calls: u32 = 0;
    var fadd_seen: [2]f64 = .{ 0, 0 };
    var add2_calls: u32 = 0;

    fn reset() void {
        add3_calls = 0;
        add3_seen = .{ 0, 0, 0 };
        fadd_calls = 0;
        fadd_seen = .{ 0, 0 };
        add2_calls = 0;
    }

    fn add3(a: i32, b: i32, c: i32) callconv(.c) i32 {
        add3_calls += 1;
        add3_seen = .{ a, b, c };
        return a + b + c;
    }
    fn fadd(a: f64, b: f64) callconv(.c) f64 {
        fadd_calls += 1;
        fadd_seen = .{ a, b };
        return a + b;
    }
    fn add2(a: i32, b: i32) callconv(.c) i32 {
        add2_calls += 1;
        return a + b;
    }
};

// Same module as the 346d study probe (corpus estudo-346d, generated
// with independent decode-back): types (i32,i32,i32)->i32,
// (f64,f64)->f64, (i32,i32)->i32; imports env.add3/env.fadd/env.add2;
// exports run3 (func 3), runf (func 4), run2 (func 5).
const probe_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x14, 0x03, 0x60, 0x03, 0x7F, 0x7F, 0x7F,
    0x01, 0x7F, 0x60, 0x02, 0x7C, 0x7C, 0x01, 0x7C,
    0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F, 0x02, 0x22,
    0x03, 0x03, 0x65, 0x6E, 0x76, 0x04, 0x61, 0x64,
    0x64, 0x33, 0x00, 0x00, 0x03, 0x65, 0x6E, 0x76,
    0x04, 0x66, 0x61, 0x64, 0x64, 0x00, 0x01, 0x03,
    0x65, 0x6E, 0x76, 0x04, 0x61, 0x64, 0x64, 0x32,
    0x00, 0x02, 0x03, 0x04, 0x03, 0x00, 0x01, 0x02,
    0x07, 0x16, 0x03, 0x04, 0x72, 0x75, 0x6E, 0x33,
    0x00, 0x03, 0x04, 0x72, 0x75, 0x6E, 0x66, 0x00,
    0x04, 0x04, 0x72, 0x75, 0x6E, 0x32, 0x00, 0x05,
    0x0A, 0x1E, 0x03, 0x0A, 0x00, 0x20, 0x00, 0x20,
    0x01, 0x20, 0x02, 0x10, 0x00, 0x0B, 0x08, 0x00,
    0x20, 0x00, 0x20, 0x01, 0x10, 0x01, 0x0B, 0x08,
    0x00, 0x20, 0x00, 0x20, 0x01, 0x10, 0x02, 0x0B,
};

test "346d: study probe via JIT — results, received args, trampoline path evidence" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    Probe.reset();

    var mod = try zygos.parseAndValidate(allocator, &probe_wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const a3 = try makeCFunc(allocator, &store, &.{ .i32, .i32, .i32 }, &.{.i32}, @ptrCast(&Probe.add3));
    const af = try makeCFunc(allocator, &store, &.{ .f64, .f64 }, &.{.f64}, @ptrCast(&Probe.fadd));
    const a2 = try makeCFunc(allocator, &store, &.{ .i32, .i32 }, &.{.i32}, @ptrCast(&Probe.add2));
    try linker.define("env", "add3", .{ .func = a3 });
    try linker.define("env", "fadd", .{ .func = af });
    try linker.define("env", "add2", .{ .func = a2 });

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    const hits0 = trampolineHits(&store);
    try std.testing.expectEqual(@as(usize, 0), abi_trampolines.entryCount(&store));

    var args2 = [_]i64{ 10, 20 };
    try std.testing.expectEqual(@as(i64, 30), try disp.invoke(&store, 5, &args2));
    var args3 = [_]i64{ 10, 20, 30 };
    try std.testing.expectEqual(@as(i64, 60), try disp.invoke(&store, 3, &args3));
    var argsf = [_]i64{ @bitCast(@as(f64, 1.5)), @bitCast(@as(f64, 2.5)) };
    const rf = try disp.invoke(&store, 4, &argsf);
    try std.testing.expectEqual(@as(f64, 4.0), @as(f64, @bitCast(rf)));

    try std.testing.expectEqual(@as(u32, 1), Probe.add2_calls);
    try std.testing.expectEqual(@as(u32, 1), Probe.add3_calls);
    try std.testing.expectEqual([3]i32{ 10, 20, 30 }, Probe.add3_seen);
    try std.testing.expectEqual(@as(u32, 1), Probe.fadd_calls);
    try std.testing.expectEqual([2]f64{ 1.5, 2.5 }, Probe.fadd_seen);

    // Path evidence — and a measured fact about the JIT's reach: of
    // the three direct calls, only run2 -> add2 takes the compiled
    // fast-host path (the x86_64 selector emits call_fast_host only
    // for pure-integer imports with at most two parameters —
    // isPurePrimitiveImport in selector/control.zig). The other two
    // direct calls (3 parameters; float parameters) are emitted as a
    // deopt trap and executed by the interpreter through the honest
    // generic route: correct results above, but the funnel is never
    // consulted, so the counter does not move for them and no cache
    // entries exist for their signatures. Exactly one trampoline
    // hit and one cache entry is the truthful expectation here; the
    // full signature matrix is driven through the funnel by the
    // call_ref matrix test below.
    try std.testing.expectEqual(@as(u64, 1), trampolineHits(&store) - hits0);
    try std.testing.expectEqual(@as(usize, 1), abi_trampolines.entryCount(&store));

    const ft2 = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} });
    defer allocator.free(ft2.params);
    defer allocator.free(ft2.results);
    const e2 = abi_trampolines.lookupEntry(&store, ft2).?;
    try std.testing.expectEqual(@as(u64, 1), e2.use_count);

    const ft3 = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} });
    defer allocator.free(ft3.params);
    defer allocator.free(ft3.results);
    try std.testing.expect(abi_trampolines.lookupEntry(&store, ft3) == null);

    const ftf = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{ .f64, .f64 }, .results = &.{.f64} });
    defer allocator.free(ftf.params);
    defer allocator.free(ftf.results);
    try std.testing.expect(abi_trampolines.lookupEntry(&store, ftf) == null);
}

// ---------------------------------------------------------------------------
// Test 2: the ABI position matrix. The wrappers reach the host targets
// through ref.func + call_ref: the compiled call_ref slow path always
// lands in the invokeHostOrStoreFunc funnel (a direct call would deopt
// for most of these shapes — see test 1). Module MATRIXCR: same types,
// imports and exports as the direct-call MATRIX module, generated with
// independent decode-back (corpus construcao-346d).
// ---------------------------------------------------------------------------

const MatrixProbe = struct {
    var add3_seen: [3]i32 = .{ 0, 0, 0 };
    var sub3_seen: [3]i32 = .{ 0, 0, 0 };
    var sum6_seen: [6]i64 = .{ 0, 0, 0, 0, 0, 0 };
    var sum7_seen: [7]i64 = .{ 0, 0, 0, 0, 0, 0, 0 };
    var mix4_seen: [4]u64 = .{ 0, 0, 0, 0 };
    var mix8_seen: [8]u64 = .{ 0, 0, 0, 0, 0, 0, 0, 0 };
    var fadd32_seen: [2]u32 = .{ 0, 0 };
    var sink1_calls: u32 = 0;
    var sink1_seen: f64 = 0;

    fn add3(a: i32, b: i32, c: i32) callconv(.c) i32 {
        add3_seen = .{ a, b, c };
        return a + b + c;
    }
    fn sub3(a: i32, b: i32, c: i32) callconv(.c) i32 {
        sub3_seen = .{ a, b, c };
        return a - b - c;
    }
    fn sum6(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64) callconv(.c) i64 {
        sum6_seen = .{ a, b, c, d, e, f };
        return a + b + c + d + e + f;
    }
    fn sum7(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64) callconv(.c) i64 {
        sum7_seen = .{ a, b, c, d, e, f, g };
        return a + b + c + d + e + f + g;
    }
    fn mix4(a: f64, b: i32, c: f64, d: i32) callconv(.c) f64 {
        mix4_seen = .{ @bitCast(a), @as(u64, @as(u32, @bitCast(b))), @bitCast(c), @as(u64, @as(u32, @bitCast(d))) };
        return a + @as(f64, @floatFromInt(b)) + c + @as(f64, @floatFromInt(d));
    }
    fn mix8(a: i64, b: f64, c: i32, d: f32, e: i64, f: f64, g: i32, h: f64) callconv(.c) f64 {
        mix8_seen = .{ @bitCast(a), @bitCast(b), @as(u64, @as(u32, @bitCast(c))), @as(u64, @as(u32, @bitCast(d))), @bitCast(e), @bitCast(f), @as(u64, @as(u32, @bitCast(g))), @bitCast(h) };
        return @as(f64, @floatFromInt(a)) + b + @as(f64, @floatFromInt(c)) + @as(f64, d) + @as(f64, @floatFromInt(e)) + f + @as(f64, @floatFromInt(g)) + h;
    }
    fn fadd32(a: f32, b: f32) callconv(.c) f32 {
        fadd32_seen = .{ @bitCast(a), @bitCast(b) };
        return a + b;
    }
    fn sink1(a: f64) callconv(.c) void {
        sink1_calls += 1;
        sink1_seen = a;
    }
};

const matrixcr_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x49, 0x09, 0x60, 0x03, 0x7F, 0x7F, 0x7F,
    0x01, 0x7F, 0x60, 0x06, 0x7E, 0x7E, 0x7E, 0x7E,
    0x7E, 0x7E, 0x01, 0x7E, 0x60, 0x07, 0x7E, 0x7E,
    0x7E, 0x7E, 0x7E, 0x7E, 0x7E, 0x01, 0x7E, 0x60,
    0x04, 0x7C, 0x7F, 0x7C, 0x7F, 0x01, 0x7C, 0x60,
    0x08, 0x7E, 0x7C, 0x7F, 0x7D, 0x7E, 0x7C, 0x7F,
    0x7C, 0x01, 0x7C, 0x60, 0x02, 0x7D, 0x7D, 0x01,
    0x7D, 0x60, 0x01, 0x7C, 0x00, 0x60, 0x02, 0x7E,
    0x7E, 0x01, 0x7E, 0x60, 0x04, 0x7E, 0x7C, 0x7F,
    0x7D, 0x01, 0x7C, 0x02, 0x5C, 0x08, 0x03, 0x65,
    0x6E, 0x76, 0x04, 0x61, 0x64, 0x64, 0x33, 0x00,
    0x00, 0x03, 0x65, 0x6E, 0x76, 0x04, 0x73, 0x75,
    0x6D, 0x36, 0x00, 0x01, 0x03, 0x65, 0x6E, 0x76,
    0x04, 0x73, 0x75, 0x6D, 0x37, 0x00, 0x02, 0x03,
    0x65, 0x6E, 0x76, 0x04, 0x6D, 0x69, 0x78, 0x34,
    0x00, 0x03, 0x03, 0x65, 0x6E, 0x76, 0x04, 0x6D,
    0x69, 0x78, 0x38, 0x00, 0x04, 0x03, 0x65, 0x6E,
    0x76, 0x06, 0x66, 0x61, 0x64, 0x64, 0x33, 0x32,
    0x00, 0x05, 0x03, 0x65, 0x6E, 0x76, 0x05, 0x73,
    0x69, 0x6E, 0x6B, 0x31, 0x00, 0x06, 0x03, 0x65,
    0x6E, 0x76, 0x04, 0x73, 0x75, 0x62, 0x33, 0x00,
    0x00, 0x03, 0x09, 0x08, 0x00, 0x01, 0x07, 0x03,
    0x08, 0x05, 0x06, 0x00, 0x04, 0x04, 0x01, 0x70,
    0x00, 0x08, 0x07, 0x4C, 0x08, 0x06, 0x77, 0x5F,
    0x61, 0x64, 0x64, 0x33, 0x00, 0x08, 0x06, 0x77,
    0x5F, 0x73, 0x75, 0x6D, 0x36, 0x00, 0x09, 0x06,
    0x77, 0x5F, 0x73, 0x75, 0x6D, 0x37, 0x00, 0x0A,
    0x06, 0x77, 0x5F, 0x6D, 0x69, 0x78, 0x34, 0x00,
    0x0B, 0x06, 0x77, 0x5F, 0x6D, 0x69, 0x78, 0x38,
    0x00, 0x0C, 0x08, 0x77, 0x5F, 0x66, 0x61, 0x64,
    0x64, 0x33, 0x32, 0x00, 0x0D, 0x07, 0x77, 0x5F,
    0x73, 0x69, 0x6E, 0x6B, 0x31, 0x00, 0x0E, 0x06,
    0x77, 0x5F, 0x73, 0x75, 0x62, 0x33, 0x00, 0x0F,
    0x09, 0x0E, 0x01, 0x00, 0x41, 0x00, 0x0B, 0x08,
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
    0x0A, 0x8C, 0x01, 0x08, 0x0C, 0x00, 0x20, 0x00,
    0x20, 0x01, 0x20, 0x02, 0xD2, 0x00, 0x14, 0x00,
    0x0B, 0x12, 0x00, 0x20, 0x00, 0x20, 0x01, 0x20,
    0x02, 0x20, 0x03, 0x20, 0x04, 0x20, 0x05, 0xD2,
    0x01, 0x14, 0x01, 0x0B, 0x14, 0x00, 0x20, 0x00,
    0x20, 0x01, 0x42, 0x03, 0x42, 0x04, 0x42, 0x05,
    0x42, 0x06, 0x42, 0x07, 0xD2, 0x02, 0x14, 0x02,
    0x0B, 0x0E, 0x00, 0x20, 0x00, 0x20, 0x01, 0x20,
    0x02, 0x20, 0x03, 0xD2, 0x03, 0x14, 0x03, 0x0B,
    0x25, 0x00, 0x20, 0x00, 0x20, 0x01, 0x20, 0x02,
    0x20, 0x03, 0x42, 0xC8, 0x01, 0x44, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0xD0, 0x3F, 0x41, 0x03,
    0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x40, 0xD2, 0x04, 0x14, 0x04, 0x0B, 0x0A, 0x00,
    0x20, 0x00, 0x20, 0x01, 0xD2, 0x05, 0x14, 0x05,
    0x0B, 0x08, 0x00, 0x20, 0x00, 0xD2, 0x06, 0x14,
    0x06, 0x0B, 0x0C, 0x00, 0x20, 0x00, 0x20, 0x01,
    0x20, 0x02, 0xD2, 0x07, 0x14, 0x00, 0x0B,
};

test "346d: ABI position matrix via JIT (registers, stack, interleaved GP/FP, class ceiling)" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;

    var mod = try zygos.parseAndValidate(allocator, &matrixcr_wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const a_add3 = try makeCFunc(allocator, &store, &.{ .i32, .i32, .i32 }, &.{.i32}, @ptrCast(&MatrixProbe.add3));
    const a_sum6 = try makeCFunc(allocator, &store, &.{ .i64, .i64, .i64, .i64, .i64, .i64 }, &.{.i64}, @ptrCast(&MatrixProbe.sum6));
    const a_sum7 = try makeCFunc(allocator, &store, &.{ .i64, .i64, .i64, .i64, .i64, .i64, .i64 }, &.{.i64}, @ptrCast(&MatrixProbe.sum7));
    const a_mix4 = try makeCFunc(allocator, &store, &.{ .f64, .i32, .f64, .i32 }, &.{.f64}, @ptrCast(&MatrixProbe.mix4));
    const a_mix8 = try makeCFunc(allocator, &store, &.{ .i64, .f64, .i32, .f32, .i64, .f64, .i32, .f64 }, &.{.f64}, @ptrCast(&MatrixProbe.mix8));
    const a_fadd32 = try makeCFunc(allocator, &store, &.{ .f32, .f32 }, &.{.f32}, @ptrCast(&MatrixProbe.fadd32));
    const a_sink1 = try makeCFunc(allocator, &store, &.{.f64}, &.{}, @ptrCast(&MatrixProbe.sink1));
    const a_sub3 = try makeCFunc(allocator, &store, &.{ .i32, .i32, .i32 }, &.{.i32}, @ptrCast(&MatrixProbe.sub3));
    try linker.define("env", "add3", .{ .func = a_add3 });
    try linker.define("env", "sum6", .{ .func = a_sum6 });
    try linker.define("env", "sum7", .{ .func = a_sum7 });
    try linker.define("env", "mix4", .{ .func = a_mix4 });
    try linker.define("env", "mix8", .{ .func = a_mix8 });
    try linker.define("env", "fadd32", .{ .func = a_fadd32 });
    try linker.define("env", "sink1", .{ .func = a_sink1 });
    try linker.define("env", "sub3", .{ .func = a_sub3 });

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    const hits0 = trampolineHits(&store);

    // w_add3 (func 8) and w_sub3 (func 15) share one signature: one
    // cache entry must serve both targets.
    var a3 = [_]i64{ 10, 20, 30 };
    try std.testing.expectEqual(@as(i64, 60), try disp.invoke(&store, 8, &a3));
    try std.testing.expectEqual([3]i32{ 10, 20, 30 }, MatrixProbe.add3_seen);
    var s3 = [_]i64{ 50, 20, 5 };
    try std.testing.expectEqual(@as(i64, 25), try disp.invoke(&store, 15, &s3));
    try std.testing.expectEqual([3]i32{ 50, 20, 5 }, MatrixProbe.sub3_seen);

    // w_sum6 (func 9): six GP parameters fill the SysV GP registers;
    // on Win64 the 5th and 6th travel on the stack.
    var a6 = [_]i64{ 1, 2, 3, 4, 5, 6 };
    try std.testing.expectEqual(@as(i64, 21), try disp.invoke(&store, 9, &a6));
    try std.testing.expectEqual([6]i64{ 1, 2, 3, 4, 5, 6 }, MatrixProbe.sum6_seen);

    // w_sum7 (func 10): the wrapper passes (10, 20) and synthesizes
    // 3..7 as constants; the 7th argument is a stack argument on SysV
    // and the 5th-7th are stack arguments on Win64.
    var a7 = [_]i64{ 10, 20 };
    try std.testing.expectEqual(@as(i64, 55), try disp.invoke(&store, 10, &a7));
    try std.testing.expectEqual([7]i64{ 10, 20, 3, 4, 5, 6, 7 }, MatrixProbe.sum7_seen);

    // w_mix4 (func 11): interleaved float/integer — independent
    // counters on SysV, single positions on Win64.
    var am4 = [_]i64{ @bitCast(@as(f64, 1.5)), 10, @bitCast(@as(f64, 2.5)), 20 };
    const rm4 = try disp.invoke(&store, 11, &am4);
    try std.testing.expectEqual(@as(f64, 34.0), @as(f64, @bitCast(rm4)));
    try std.testing.expectEqual([4]u64{ @bitCast(@as(f64, 1.5)), 10, @bitCast(@as(f64, 2.5)), 20 }, MatrixProbe.mix4_seen);

    // w_mix8 (func 12): the 8-parameter ceiling of the class, mixed
    // GP/FP; the wrapper passes (100, 0.5, 7, 1.25) and synthesizes
    // (200, 0.25, 3, 2.0).
    var am8 = [_]i64{ 100, @bitCast(@as(f64, 0.5)), 7, @as(u32, @bitCast(@as(f32, 1.25))) };
    const rm8 = try disp.invoke(&store, 12, &am8);
    try std.testing.expectEqual(@as(f64, 314.0), @as(f64, @bitCast(rm8)));
    try std.testing.expectEqual([8]u64{
        100, @bitCast(@as(f64, 0.5)),  7, @as(u32, @bitCast(@as(f32, 1.25))),
        200, @bitCast(@as(f64, 0.25)), 3, @bitCast(@as(f64, 2.0)),
    }, MatrixProbe.mix8_seen);

    // w_fadd32 (func 13): f32 parameters and an f32 result (the low
    // 32 bits of the returned u64 carry the result).
    var af32 = [_]i64{ @as(u32, @bitCast(@as(f32, 1.5))), @as(u32, @bitCast(@as(f32, 2.25))) };
    const rf32 = try disp.invoke(&store, 13, &af32);
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 3.75))), @as(u32, @truncate(@as(u64, @bitCast(rf32)))));
    try std.testing.expectEqual([2]u32{ @bitCast(@as(f32, 1.5)), @bitCast(@as(f32, 2.25)) }, MatrixProbe.fadd32_seen);

    // w_sink1 (func 14): void result with a float parameter.
    var as1 = [_]i64{@bitCast(@as(f64, 2.5))};
    try std.testing.expectEqual(@as(i64, 0), try disp.invoke(&store, 14, &as1));
    try std.testing.expectEqual(@as(u32, 1), MatrixProbe.sink1_calls);
    try std.testing.expectEqual(@as(f64, 2.5), MatrixProbe.sink1_seen);

    // Path evidence, measured per shape: the compiled call_ref slow
    // path reaches the funnel for targets with up to four parameters
    // (add3, sub3, mix4, fadd32, sink1 — five hits, four entries, the
    // shared (i32,i32,i32) entry used twice). The 6-, 7- and
    // 8-parameter call_ref sites deopt instead: the interpreter
    // executes those calls through the honest generic route (the
    // results and received arguments above are still correct), the
    // funnel is never consulted, and no cache entries exist for
    // their signatures. The stack-argument shapes are driven through
    // the funnel directly by the next test.
    //
    // The counts above hold on both ABIs: with baseline spill
    // support the compiled mix4 wrapper (func 11) also compiles on
    // SysV, so its call_ref site reaches the funnel there too.
    const expected_hits: u64 = 5;
    const expected_entries: usize = 4;
    try std.testing.expectEqual(expected_hits, trampolineHits(&store) - hits0);
    try std.testing.expectEqual(expected_entries, abi_trampolines.entryCount(&store));

    const ft0 = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} });
    defer allocator.free(ft0.params);
    defer allocator.free(ft0.results);
    const e0 = abi_trampolines.lookupEntry(&store, ft0).?;
    try std.testing.expectEqual(@as(u64, 2), e0.use_count);

    const ft6 = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{ .i64, .i64, .i64, .i64, .i64, .i64 }, .results = &.{.i64} });
    defer allocator.free(ft6.params);
    defer allocator.free(ft6.results);
    try std.testing.expect(abi_trampolines.lookupEntry(&store, ft6) == null);

    const ft7 = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{ .i64, .i64, .i64, .i64, .i64, .i64, .i64 }, .results = &.{.i64} });
    defer allocator.free(ft7.params);
    defer allocator.free(ft7.results);
    try std.testing.expect(abi_trampolines.lookupEntry(&store, ft7) == null);

    const ft8 = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{ .i64, .f64, .i32, .f32, .i64, .f64, .i32, .f64 }, .results = &.{.f64} });
    defer allocator.free(ft8.params);
    defer allocator.free(ft8.results);
    try std.testing.expect(abi_trampolines.lookupEntry(&store, ft8) == null);
}

// ---------------------------------------------------------------------------
// Test 2b: the stack-argument shapes, driven through the funnel
// directly. Compiled call sites deopt for targets with more than
// four parameters (test 2), so this test calls the funnel's host
// entry with a fabricated JitContext carrying extra_call_args —
// exactly the inputs generated code would hand it — and the
// trampoline still has to place every register and stack position.
// ---------------------------------------------------------------------------

test "346d: stack-argument shapes through the funnel entry directly" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const a_sum6 = try makeCFunc(allocator, &store, &.{ .i64, .i64, .i64, .i64, .i64, .i64 }, &.{.i64}, @ptrCast(&MatrixProbe.sum6));
    const a_sum7 = try makeCFunc(allocator, &store, &.{ .i64, .i64, .i64, .i64, .i64, .i64, .i64 }, &.{.i64}, @ptrCast(&MatrixProbe.sum7));
    const a_mix8 = try makeCFunc(allocator, &store, &.{ .i64, .f64, .i32, .f32, .i64, .f64, .i32, .f64 }, &.{.f64}, @ptrCast(&MatrixProbe.mix8));

    const call_helpers = zygos.jit.impl.call_helpers;
    const hits0 = trampolineHits(&store);

    // sum6: (1,2,3,4,5,6) — the 5th and 6th arguments are stack
    // arguments under Win64.
    {
        var ctx = std.mem.zeroes(zygos.jit.JitContext);
        ctx.extra_call_args[2] = 3;
        ctx.extra_call_args[3] = 4;
        ctx.extra_call_args[4] = 5;
        ctx.extra_call_args[5] = 6;
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_sum6, store.funcs.items[a_sum6], 1, 2, &ctx);
        try std.testing.expectEqual(@as(i64, 21), r);
        try std.testing.expectEqual([6]i64{ 1, 2, 3, 4, 5, 6 }, MatrixProbe.sum6_seen);
    }

    // sum7: (10,20,3,4,5,6,7) — stack arguments under both ABIs
    // (the 7th on SysV, the 5th-7th on Win64).
    {
        var ctx = std.mem.zeroes(zygos.jit.JitContext);
        ctx.extra_call_args[2] = 3;
        ctx.extra_call_args[3] = 4;
        ctx.extra_call_args[4] = 5;
        ctx.extra_call_args[5] = 6;
        ctx.extra_call_args[6] = 7;
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_sum7, store.funcs.items[a_sum7], 10, 20, &ctx);
        try std.testing.expectEqual(@as(i64, 55), r);
        try std.testing.expectEqual([7]i64{ 10, 20, 3, 4, 5, 6, 7 }, MatrixProbe.sum7_seen);
    }

    // mix8: the 8-parameter ceiling, mixed GP/FP — positions 5-8 are
    // stack arguments under Win64; under SysV the GP and FP counters
    // interleave independently.
    {
        var ctx = std.mem.zeroes(zygos.jit.JitContext);
        ctx.extra_call_args[2] = 7;
        ctx.extra_call_args[3] = @as(u32, @bitCast(@as(f32, 1.25)));
        ctx.extra_call_args[4] = 200;
        ctx.extra_call_args[5] = @bitCast(@as(f64, 0.25));
        ctx.extra_call_args[6] = 3;
        ctx.extra_call_args[7] = @bitCast(@as(f64, 2.0));
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_mix8, store.funcs.items[a_mix8], 100, @bitCast(@as(f64, 0.5)), &ctx);
        try std.testing.expectEqual(@as(f64, 314.0), @as(f64, @bitCast(r)));
        try std.testing.expectEqual([8]u64{
            100, @bitCast(@as(f64, 0.5)),  7, @as(u32, @bitCast(@as(f32, 1.25))),
            200, @bitCast(@as(f64, 0.25)), 3, @bitCast(@as(f64, 2.0)),
        }, MatrixProbe.mix8_seen);
    }

    try std.testing.expectEqual(@as(u64, 3), trampolineHits(&store) - hits0);
    try std.testing.expectEqual(@as(usize, 3), abi_trampolines.entryCount(&store));
}

// ---------------------------------------------------------------------------
// Test 3: out of the trampoline's territory — a Zig HostFn target
// (c_func == null) keeps the generic Value path: correct result,
// counter untouched, no cache entry.
// ---------------------------------------------------------------------------

const HostFnProbe = struct {
    var calls: u32 = 0;
    var seen: [3]i32 = .{ 0, 0, 0 };

    fn add3Host(userdata: ?*anyopaque, alloc: std.mem.Allocator, s: *zygos.Store, args: []const zygos.Value, results: []zygos.Value) zygos.errors.WasmError!void {
        _ = userdata;
        _ = alloc;
        _ = s;
        calls += 1;
        seen = .{ args[0].i32, args[1].i32, args[2].i32 };
        results[0] = .{ .i32 = args[0].i32 + args[1].i32 + args[2].i32 };
    }
    fn neverCalled() callconv(.c) void {}
};

test "346d: Zig HostFn target stays on the Value path (counter untouched)" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    HostFnProbe.calls = 0;

    var mod = try zygos.parseAndValidate(allocator, &matrixcr_wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    // add3 as a Zig HostFn (no c_func): outside the trampoline class.
    const ft3 = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} });
    defer allocator.free(ft3.params);
    defer allocator.free(ft3.results);
    const a_add3 = try zygos.vm.createHostFunction(allocator, &store, ft3, HostFnProbe.add3Host, null);
    try linker.define("env", "add3", .{ .func = a_add3 });

    // The remaining imports are never called by this test; they only
    // need to exist for instantiation.
    const a_sum6 = try makeCFunc(allocator, &store, &.{ .i64, .i64, .i64, .i64, .i64, .i64 }, &.{.i64}, @ptrCast(&HostFnProbe.neverCalled));
    const a_sum7 = try makeCFunc(allocator, &store, &.{ .i64, .i64, .i64, .i64, .i64, .i64, .i64 }, &.{.i64}, @ptrCast(&HostFnProbe.neverCalled));
    const a_mix4 = try makeCFunc(allocator, &store, &.{ .f64, .i32, .f64, .i32 }, &.{.f64}, @ptrCast(&HostFnProbe.neverCalled));
    const a_mix8 = try makeCFunc(allocator, &store, &.{ .i64, .f64, .i32, .f32, .i64, .f64, .i32, .f64 }, &.{.f64}, @ptrCast(&HostFnProbe.neverCalled));
    const a_fadd32 = try makeCFunc(allocator, &store, &.{ .f32, .f32 }, &.{.f32}, @ptrCast(&HostFnProbe.neverCalled));
    const a_sink1 = try makeCFunc(allocator, &store, &.{.f64}, &.{}, @ptrCast(&HostFnProbe.neverCalled));
    const a_sub3 = try makeCFunc(allocator, &store, &.{ .i32, .i32, .i32 }, &.{.i32}, @ptrCast(&HostFnProbe.neverCalled));
    try linker.define("env", "sum6", .{ .func = a_sum6 });
    try linker.define("env", "sum7", .{ .func = a_sum7 });
    try linker.define("env", "mix4", .{ .func = a_mix4 });
    try linker.define("env", "mix8", .{ .func = a_mix8 });
    try linker.define("env", "fadd32", .{ .func = a_fadd32 });
    try linker.define("env", "sink1", .{ .func = a_sink1 });
    try linker.define("env", "sub3", .{ .func = a_sub3 });

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    const hits0 = trampolineHits(&store);
    var a3 = [_]i64{ 10, 20, 30 };
    try std.testing.expectEqual(@as(i64, 60), try disp.invoke(&store, 8, &a3));
    try std.testing.expectEqual(@as(u32, 1), HostFnProbe.calls);
    try std.testing.expectEqual([3]i32{ 10, 20, 30 }, HostFnProbe.seen);
    try std.testing.expectEqual(@as(u64, 0), trampolineHits(&store) - hits0);
    try std.testing.expectEqual(@as(usize, 0), abi_trampolines.entryCount(&store));
}
// ---------------------------------------------------------------------------
// Tests 4-5: the indirect routes into the funnel. call_ref always lands
// in the funnel's slow path. call_indirect normally prefers the
// per-import host stub (see the report's section 7.3 note: the stub
// jumps to the target with the JIT's own calling convention — wrong
// for a plain c_func); when the dispatcher is attached before any host
// function exists, no stubs are generated and call_indirect falls
// through to the same funnel, which is what test 5 pins down.
// ---------------------------------------------------------------------------

const CrProbe = struct {
    var add3_calls: u32 = 0;
    var add3_seen: [3]i32 = .{ 0, 0, 0 };
    var fadd_calls: u32 = 0;
    var fadd_seen: [2]f64 = .{ 0, 0 };

    fn reset() void {
        add3_calls = 0;
        add3_seen = .{ 0, 0, 0 };
        fadd_calls = 0;
        fadd_seen = .{ 0, 0 };
    }

    fn add3(a: i32, b: i32, c: i32) callconv(.c) i32 {
        add3_calls += 1;
        add3_seen = .{ a, b, c };
        return a + b + c;
    }
    fn fadd(a: f64, b: f64) callconv(.c) f64 {
        fadd_calls += 1;
        fadd_seen = .{ a, b };
        return a + b;
    }
};

const callref_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x13, 0x03, 0x60, 0x03, 0x7F, 0x7F, 0x7F,
    0x01, 0x7F, 0x60, 0x02, 0x7C, 0x7C, 0x01, 0x7C,
    0x60, 0x01, 0x7F, 0x01, 0x7F, 0x02, 0x17, 0x02,
    0x03, 0x65, 0x6E, 0x76, 0x04, 0x61, 0x64, 0x64,
    0x33, 0x00, 0x00, 0x03, 0x65, 0x6E, 0x76, 0x04,
    0x66, 0x61, 0x64, 0x64, 0x00, 0x01, 0x03, 0x07,
    0x06, 0x02, 0x00, 0x01, 0x00, 0x01, 0x02, 0x04,
    0x04, 0x01, 0x70, 0x00, 0x02, 0x07, 0x25, 0x06,
    0x03, 0x69, 0x6E, 0x63, 0x00, 0x02, 0x03, 0x63,
    0x69, 0x33, 0x00, 0x03, 0x03, 0x63, 0x69, 0x66,
    0x00, 0x04, 0x03, 0x63, 0x72, 0x33, 0x00, 0x05,
    0x03, 0x63, 0x72, 0x66, 0x00, 0x06, 0x03, 0x63,
    0x72, 0x77, 0x00, 0x07, 0x09, 0x08, 0x01, 0x00,
    0x41, 0x00, 0x0B, 0x02, 0x00, 0x01, 0x0A, 0x44,
    0x06, 0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6A,
    0x0B, 0x0D, 0x00, 0x20, 0x00, 0x20, 0x01, 0x20,
    0x02, 0x41, 0x00, 0x11, 0x00, 0x00, 0x0B, 0x0B,
    0x00, 0x20, 0x00, 0x20, 0x01, 0x41, 0x01, 0x11,
    0x01, 0x00, 0x0B, 0x0C, 0x00, 0x20, 0x00, 0x20,
    0x01, 0x20, 0x02, 0xD2, 0x00, 0x14, 0x00, 0x0B,
    0x0A, 0x00, 0x20, 0x00, 0x20, 0x01, 0xD2, 0x01,
    0x14, 0x01, 0x0B, 0x08, 0x00, 0x20, 0x00, 0xD2,
    0x02, 0x14, 0x02, 0x0B,
};

test "346d: call_ref host calls are served by the trampoline funnel" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    CrProbe.reset();

    var mod = try zygos.parseAndValidate(allocator, &callref_wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const a3 = try makeCFunc(allocator, &store, &.{ .i32, .i32, .i32 }, &.{.i32}, @ptrCast(&CrProbe.add3));
    const af = try makeCFunc(allocator, &store, &.{ .f64, .f64 }, &.{.f64}, @ptrCast(&CrProbe.fadd));
    try linker.define("env", "add3", .{ .func = a3 });
    try linker.define("env", "fadd", .{ .func = af });

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    const hits0 = trampolineHits(&store);

    // call_ref (funcs 5 and 6) to the host imports.
    var a3v = [_]i64{ 10, 20, 30 };
    try std.testing.expectEqual(@as(i64, 60), try disp.invoke(&store, 5, &a3v));
    try std.testing.expectEqual([3]i32{ 10, 20, 30 }, CrProbe.add3_seen);
    var afv = [_]i64{ @bitCast(@as(f64, 1.5)), @bitCast(@as(f64, 2.5)) };
    const crf_r = try disp.invoke(&store, 6, &afv);
    try std.testing.expectEqual(@as(f64, 4.0), @as(f64, @bitCast(crf_r)));
    try std.testing.expectEqual([2]f64{ 1.5, 2.5 }, CrProbe.fadd_seen);

    // call_ref (func 7) to a compiled wasm target: no host call, no
    // trampoline — the direct compiled path serves it.
    var a41 = [_]i64{41};
    try std.testing.expectEqual(@as(i64, 42), try disp.invoke(&store, 7, &a41));

    try std.testing.expectEqual(@as(u32, 1), CrProbe.add3_calls);
    try std.testing.expectEqual(@as(u32, 1), CrProbe.fadd_calls);

    // Path evidence: exactly the two host call_refs moved the counter
    // and created the two cache entries; the wasm call_ref did not.
    try std.testing.expectEqual(@as(u64, 2), trampolineHits(&store) - hits0);
    try std.testing.expectEqual(@as(usize, 2), abi_trampolines.entryCount(&store));
}

test "346d: call_indirect reaches the funnel when no host stubs exist" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    CrProbe.reset();

    var mod = try zygos.parseAndValidate(allocator, &callref_wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    // Attach BEFORE any host function exists in the store: the
    // dispatcher generates its per-import host stubs from the store's
    // function list at attach time, so an empty store means no stubs,
    // and the call_indirect slow path falls through to the funnel.
    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    const a3 = try makeCFunc(allocator, &store, &.{ .i32, .i32, .i32 }, &.{.i32}, @ptrCast(&CrProbe.add3));
    const af = try makeCFunc(allocator, &store, &.{ .f64, .f64 }, &.{.f64}, @ptrCast(&CrProbe.fadd));
    try linker.define("env", "add3", .{ .func = a3 });
    try linker.define("env", "fadd", .{ .func = af });

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const hits0 = trampolineHits(&store);

    // call_indirect (funcs 3 and 4) to the host imports.
    var a3v = [_]i64{ 10, 20, 30 };
    try std.testing.expectEqual(@as(i64, 60), try disp.invoke(&store, 3, &a3v));
    try std.testing.expectEqual([3]i32{ 10, 20, 30 }, CrProbe.add3_seen);
    var afv = [_]i64{ @bitCast(@as(f64, 1.5)), @bitCast(@as(f64, 2.5)) };
    const cif_r = try disp.invoke(&store, 4, &afv);
    try std.testing.expectEqual(@as(f64, 4.0), @as(f64, @bitCast(cif_r)));
    try std.testing.expectEqual([2]f64{ 1.5, 2.5 }, CrProbe.fadd_seen);

    try std.testing.expectEqual(@as(u32, 1), CrProbe.add3_calls);
    try std.testing.expectEqual(@as(u32, 1), CrProbe.fadd_calls);
    try std.testing.expectEqual(@as(u64, 2), trampolineHits(&store) - hits0);
    try std.testing.expectEqual(@as(usize, 2), abi_trampolines.entryCount(&store));
}
