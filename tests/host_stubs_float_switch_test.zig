//! host_stubs_float_switch_test.zig — Regression tests for the fused
//! host-stub / float-switch front (346d report, sections 5.1 and 5.2).
//!
//! Defect 1 (host stubs): the per-import host stub generated for a
//! plain c_func used to be a bare jump to the target's address, so
//! compiled call_indirect code entered the C function with the JIT's
//! own calling convention (context pointer in the first argument
//! register, wasm arguments as raw bits behind it) instead of the
//! target's C ABI. Executed in the 346d wave: add3 received
//! (-1625433360, 10, 20) — the first "argument" is the truncated
//! context pointer — and fadd received register garbage. The stub is
//! now a generated per-signature marshaling stub that converts the
//! JIT convention to the real C ABI; signatures outside the
//! marshaling class (non-scalar, or more than four parameters — the
//! JIT convention carries exactly four argument slots past the
//! context) get no stub at all and keep the honest funnel fallback.
//!
//! Defect 2 (float switch): the hand-written switch inside
//! invokeHostOrStoreFunc — the degradation path below the 346d
//! trampoline — only ever served integer signatures correctly: it
//! passes every argument in a general-purpose register and reads
//! the result from rax, so a signature with an f32/f64 parameter or
//! result was answered with a silent 0 (measured in the 346d
//! mutation runs on both ABIs). Float signatures now skip the
//! switch and fall through to the generic route, which calls the
//! target with its real C ABI (or refuses it with a named error).
//! The guard later grew to v128 on the auditor's executed probe:
//! a (v128) -> i64 plain c_func served by the switch received
//! register garbage in its vector register - the target saw
//! (139844691722784, 1) for the vector (111, 222) and answered
//! 139844691722785 instead of 333, in silence. v128 parameters
//! and results now skip the switch too; the generic route
//! refuses them with error.UnsupportedHostSignature and the
//! target is never called (test 4).
//! The switch tests below poison the store's trampoline cache —
//! the documented generation-failure degradation, in which
//! getOrGenerate returns null for the life of the store — so the
//! funnel is forced onto the switch/generic path deterministically;
//! the trampoline-hit counter staying at zero proves the trampoline
//! did not serve these calls.
//!
//! Modules are generated with independent decode-back (corpus
//! correcao-stubs-float/gen_modules.py): STUBCI carries the
//! call_indirect shapes; CALLREF is byte-identical to the
//! construcao-346d corpus module of the same name.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const abi_trampolines = zygos.jit.abi_trampolines;
const call_helpers = zygos.jit.impl.call_helpers;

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

/// Forces the store's trampoline cache into its poisoned
/// (generation-failed) state: getOrGenerate returns null from then
/// on, so every funnel call degrades to the hand switch and the
/// generic route. Creates the cache first if the store has none.
fn poisonTrampolineCache(allocator: std.mem.Allocator, store: *zygos.Store) !void {
    if (store.jit_abi_trampolines == null) {
        const ft = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} });
        defer allocator.free(ft.params);
        defer allocator.free(ft.results);
        _ = abi_trampolines.getOrGenerate(store, ft);
    }
    const cache = @as(*abi_trampolines.TrampolineCache, @ptrCast(@alignCast(store.jit_abi_trampolines.?)));
    cache.arena_poisoned = true;
}

// ---------------------------------------------------------------------------
// Test 1: host stubs — call_indirect to plain c_func targets must
// arrive in the target's real C ABI, on the slow path and on the
// PIC hit path (each wrapper is called twice).
// ---------------------------------------------------------------------------

const StubProbe = struct {
    var add3_calls: u32 = 0;
    var add3_seen: [3]i32 = .{ 0, 0, 0 };
    var fadd_calls: u32 = 0;
    var fadd_seen: [2]f64 = .{ 0, 0 };
    var mix4_calls: u32 = 0;
    var mix4_seen: [4]u64 = .{ 0, 0, 0, 0 };
    var fadd32_calls: u32 = 0;
    var fadd32_seen: [2]u32 = .{ 0, 0 };
    var sum6_calls: u32 = 0;
    var sum6_seen: [6]i64 = .{ 0, 0, 0, 0, 0, 0 };
    var sink1_calls: u32 = 0;
    var sink1_seen: f64 = 0;

    fn reset() void {
        add3_calls = 0;
        add3_seen = .{ 0, 0, 0 };
        fadd_calls = 0;
        fadd_seen = .{ 0, 0 };
        mix4_calls = 0;
        mix4_seen = .{ 0, 0, 0, 0 };
        fadd32_calls = 0;
        fadd32_seen = .{ 0, 0 };
        sum6_calls = 0;
        sum6_seen = .{ 0, 0, 0, 0, 0, 0 };
        sink1_calls = 0;
        sink1_seen = 0;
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
    fn mix4(a: f64, b: i32, c: f64, d: i32) callconv(.c) f64 {
        mix4_calls += 1;
        mix4_seen = .{ @bitCast(a), @as(u64, @as(u32, @bitCast(b))), @bitCast(c), @as(u64, @as(u32, @bitCast(d))) };
        return a + @as(f64, @floatFromInt(b)) + c + @as(f64, @floatFromInt(d));
    }
    fn fadd32(a: f32, b: f32) callconv(.c) f32 {
        fadd32_calls += 1;
        fadd32_seen = .{ @bitCast(a), @bitCast(b) };
        return a + b;
    }
    fn sum6(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64) callconv(.c) i64 {
        sum6_calls += 1;
        sum6_seen = .{ a, b, c, d, e, f };
        return a + b + c + d + e + f;
    }
    fn sink1(a: f64) callconv(.c) void {
        sink1_calls += 1;
        sink1_seen = a;
    }
};

const stubci_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x2A, 0x06, 0x60, 0x03, 0x7F, 0x7F, 0x7F,
    0x01, 0x7F, 0x60, 0x02, 0x7C, 0x7C, 0x01, 0x7C,
    0x60, 0x04, 0x7C, 0x7F, 0x7C, 0x7F, 0x01, 0x7C,
    0x60, 0x02, 0x7D, 0x7D, 0x01, 0x7D, 0x60, 0x06,
    0x7E, 0x7E, 0x7E, 0x7E, 0x7E, 0x7E, 0x01, 0x7E,
    0x60, 0x01, 0x7C, 0x00, 0x02, 0x46, 0x06, 0x03,
    0x65, 0x6E, 0x76, 0x04, 0x61, 0x64, 0x64, 0x33,
    0x00, 0x00, 0x03, 0x65, 0x6E, 0x76, 0x04, 0x66,
    0x61, 0x64, 0x64, 0x00, 0x01, 0x03, 0x65, 0x6E,
    0x76, 0x04, 0x6D, 0x69, 0x78, 0x34, 0x00, 0x02,
    0x03, 0x65, 0x6E, 0x76, 0x06, 0x66, 0x61, 0x64,
    0x64, 0x33, 0x32, 0x00, 0x03, 0x03, 0x65, 0x6E,
    0x76, 0x04, 0x73, 0x75, 0x6D, 0x36, 0x00, 0x04,
    0x03, 0x65, 0x6E, 0x76, 0x05, 0x73, 0x69, 0x6E,
    0x6B, 0x31, 0x00, 0x05, 0x03, 0x07, 0x06, 0x00,
    0x01, 0x02, 0x03, 0x04, 0x05, 0x04, 0x04, 0x01,
    0x70, 0x00, 0x06, 0x07, 0x40, 0x06, 0x07, 0x63,
    0x69, 0x5F, 0x61, 0x64, 0x64, 0x33, 0x00, 0x06,
    0x07, 0x63, 0x69, 0x5F, 0x66, 0x61, 0x64, 0x64,
    0x00, 0x07, 0x07, 0x63, 0x69, 0x5F, 0x6D, 0x69,
    0x78, 0x34, 0x00, 0x08, 0x09, 0x63, 0x69, 0x5F,
    0x66, 0x61, 0x64, 0x64, 0x33, 0x32, 0x00, 0x09,
    0x07, 0x63, 0x69, 0x5F, 0x73, 0x75, 0x6D, 0x36,
    0x00, 0x0A, 0x08, 0x63, 0x69, 0x5F, 0x73, 0x69,
    0x6E, 0x6B, 0x31, 0x00, 0x0B, 0x09, 0x0C, 0x01,
    0x00, 0x41, 0x00, 0x0B, 0x06, 0x00, 0x01, 0x02,
    0x03, 0x04, 0x05, 0x0A, 0x55, 0x06, 0x0D, 0x00,
    0x20, 0x00, 0x20, 0x01, 0x20, 0x02, 0x41, 0x00,
    0x11, 0x00, 0x00, 0x0B, 0x0B, 0x00, 0x20, 0x00,
    0x20, 0x01, 0x41, 0x01, 0x11, 0x01, 0x00, 0x0B,
    0x0F, 0x00, 0x20, 0x00, 0x20, 0x01, 0x20, 0x02,
    0x20, 0x03, 0x41, 0x02, 0x11, 0x02, 0x00, 0x0B,
    0x0B, 0x00, 0x20, 0x00, 0x20, 0x01, 0x41, 0x03,
    0x11, 0x03, 0x00, 0x0B, 0x13, 0x00, 0x20, 0x00,
    0x20, 0x01, 0x20, 0x02, 0x20, 0x03, 0x20, 0x04,
    0x20, 0x05, 0x41, 0x04, 0x11, 0x04, 0x00, 0x0B,
    0x09, 0x00, 0x20, 0x00, 0x41, 0x05, 0x11, 0x05,
    0x00, 0x0B,
};

test "host stubs: call_indirect reaches plain c_func targets in their real C ABI" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    StubProbe.reset();

    var mod = try zygos.parseAndValidate(allocator, &stubci_wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const a_add3 = try makeCFunc(allocator, &store, &.{ .i32, .i32, .i32 }, &.{.i32}, @ptrCast(&StubProbe.add3));
    const a_fadd = try makeCFunc(allocator, &store, &.{ .f64, .f64 }, &.{.f64}, @ptrCast(&StubProbe.fadd));
    const a_mix4 = try makeCFunc(allocator, &store, &.{ .f64, .i32, .f64, .i32 }, &.{.f64}, @ptrCast(&StubProbe.mix4));
    const a_fadd32 = try makeCFunc(allocator, &store, &.{ .f32, .f32 }, &.{.f32}, @ptrCast(&StubProbe.fadd32));
    const a_sum6 = try makeCFunc(allocator, &store, &.{ .i64, .i64, .i64, .i64, .i64, .i64 }, &.{.i64}, @ptrCast(&StubProbe.sum6));
    const a_sink1 = try makeCFunc(allocator, &store, &.{.f64}, &.{}, @ptrCast(&StubProbe.sink1));
    try linker.define("env", "add3", .{ .func = a_add3 });
    try linker.define("env", "fadd", .{ .func = a_fadd });
    try linker.define("env", "mix4", .{ .func = a_mix4 });
    try linker.define("env", "fadd32", .{ .func = a_fadd32 });
    try linker.define("env", "sum6", .{ .func = a_sum6 });
    try linker.define("env", "sink1", .{ .func = a_sink1 });

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    // Normal attach order: the host functions already exist, so the
    // dispatcher generates its per-import host stubs at attach time.
    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    // Each wrapper runs twice: the first call resolves through the
    // slow path, the second through the populated PIC slot — both
    // enter the target through the stub.
    for (0..2) |_| {
        var a3 = [_]i64{ 10, 20, 30 };
        try std.testing.expectEqual(@as(i64, 60), try disp.invoke(&store, 6, &a3));
        try std.testing.expectEqual([3]i32{ 10, 20, 30 }, StubProbe.add3_seen);

        var af = [_]i64{ @bitCast(@as(f64, 1.5)), @bitCast(@as(f64, 2.5)) };
        const rf = try disp.invoke(&store, 7, &af);
        try std.testing.expectEqual(@as(f64, 4.0), @as(f64, @bitCast(rf)));
        try std.testing.expectEqual([2]f64{ 1.5, 2.5 }, StubProbe.fadd_seen);

        var am4 = [_]i64{ @bitCast(@as(f64, 1.5)), 10, @bitCast(@as(f64, 2.5)), 20 };
        const rm4 = try disp.invoke(&store, 8, &am4);
        try std.testing.expectEqual(@as(f64, 34.0), @as(f64, @bitCast(rm4)));
        try std.testing.expectEqual([4]u64{ @bitCast(@as(f64, 1.5)), 10, @bitCast(@as(f64, 2.5)), 20 }, StubProbe.mix4_seen);

        var af32 = [_]i64{ @as(u32, @bitCast(@as(f32, 1.5))), @as(u32, @bitCast(@as(f32, 2.25))) };
        const rf32 = try disp.invoke(&store, 9, &af32);
        try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 3.75))), @as(u32, @truncate(@as(u64, @bitCast(rf32)))));
        try std.testing.expectEqual([2]u32{ @bitCast(@as(f32, 1.5)), @bitCast(@as(f32, 2.25)) }, StubProbe.fadd32_seen);

        var as1 = [_]i64{@bitCast(@as(f64, 2.5))};
        try std.testing.expectEqual(@as(i64, 0), try disp.invoke(&store, 11, &as1));
        try std.testing.expectEqual(@as(f64, 2.5), StubProbe.sink1_seen);

        // Control: the out-of-class target (no stub) stays correct
        // through the honest fallback on both calls.
        var a6 = [_]i64{ 1, 2, 3, 4, 5, 6 };
        try std.testing.expectEqual(@as(i64, 21), try disp.invoke(&store, 10, &a6));
        try std.testing.expectEqual([6]i64{ 1, 2, 3, 4, 5, 6 }, StubProbe.sum6_seen);
    }
    // Path evidence (checked after the calls, so a behavioral
    // failure surfaces first): stubs exist for exactly the in-class targets.
    // sum6 (six parameters) is outside the marshaling class and must
    // have no stub — the funnel serves it instead.
    const stubs_ptr = store.jit_host_stubs orelse return error.NoHostStubsGenerated;
    const StubsMap = std.AutoHashMap(u32, ?*const anyopaque);
    const stubs = @as(*const StubsMap, @ptrCast(@alignCast(stubs_ptr)));
    try std.testing.expect(stubs.contains(a_add3));
    try std.testing.expect(stubs.contains(a_fadd));
    try std.testing.expect(stubs.contains(a_mix4));
    try std.testing.expect(stubs.contains(a_fadd32));
    try std.testing.expect(stubs.contains(a_sink1));
    try std.testing.expect(!stubs.contains(a_sum6));

    try std.testing.expectEqual(@as(u32, 2), StubProbe.add3_calls);
    try std.testing.expectEqual(@as(u32, 2), StubProbe.fadd_calls);
    try std.testing.expectEqual(@as(u32, 2), StubProbe.mix4_calls);
    try std.testing.expectEqual(@as(u32, 2), StubProbe.fadd32_calls);
    try std.testing.expectEqual(@as(u32, 2), StubProbe.sink1_calls);
    try std.testing.expectEqual(@as(u32, 2), StubProbe.sum6_calls);
}

// ---------------------------------------------------------------------------
// Test 2: the float switch — with the trampoline cache poisoned, the
// funnel degrades to the hand switch + generic route. Float shapes
// must still come back correct; the integer control keeps the
// switch's own path.
// ---------------------------------------------------------------------------

const SwitchProbe = struct {
    var fadd_seen: [2]f64 = .{ 0, 0 };
    var fadd32_seen: [2]u32 = .{ 0, 0 };
    var i2f_seen: [2]i32 = .{ 0, 0 };
    var f2i_seen: f64 = 0;
    var add2_calls: u32 = 0;

    fn fadd(a: f64, b: f64) callconv(.c) f64 {
        fadd_seen = .{ a, b };
        return a + b;
    }
    fn fadd32(a: f32, b: f32) callconv(.c) f32 {
        fadd32_seen = .{ @bitCast(a), @bitCast(b) };
        return a + b;
    }
    fn i2f(a: i32, b: i32) callconv(.c) f64 {
        i2f_seen = .{ a, b };
        return @floatFromInt(a + b);
    }
    fn f2i(a: f64) callconv(.c) i32 {
        f2i_seen = a;
        return @as(i32, @intFromFloat(a)) + 1;
    }
    fn add2(a: i32, b: i32) callconv(.c) i32 {
        add2_calls += 1;
        return a + b;
    }
};

test "float switch: funnel float shapes stay correct when the trampoline cannot serve" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const a_fadd = try makeCFunc(allocator, &store, &.{ .f64, .f64 }, &.{.f64}, @ptrCast(&SwitchProbe.fadd));
    const a_fadd32 = try makeCFunc(allocator, &store, &.{ .f32, .f32 }, &.{.f32}, @ptrCast(&SwitchProbe.fadd32));
    const a_i2f = try makeCFunc(allocator, &store, &.{ .i32, .i32 }, &.{.f64}, @ptrCast(&SwitchProbe.i2f));
    const a_f2i = try makeCFunc(allocator, &store, &.{.f64}, &.{.i32}, @ptrCast(&SwitchProbe.f2i));
    const a_add2 = try makeCFunc(allocator, &store, &.{ .i32, .i32 }, &.{.i32}, @ptrCast(&SwitchProbe.add2));

    try poisonTrampolineCache(allocator, &store);
    const hits0 = trampolineHits(&store);

    // (f64, f64) -> f64: float parameters AND a float result.
    {
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_fadd, store.funcs.items[a_fadd], @bitCast(@as(f64, 1.5)), @bitCast(@as(f64, 2.5)), null);
        try std.testing.expectEqual(@as(f64, 4.0), @as(f64, @bitCast(r)));
        try std.testing.expectEqual([2]f64{ 1.5, 2.5 }, SwitchProbe.fadd_seen);
    }
    // (f32, f32) -> f32: the result rides the low 32 bits.
    {
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_fadd32, store.funcs.items[a_fadd32], @as(u32, @bitCast(@as(f32, 1.5))), @as(u32, @bitCast(@as(f32, 2.25))), null);
        try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 3.75))), @as(u32, @truncate(@as(u64, @bitCast(r)))));
        try std.testing.expectEqual([2]u32{ @bitCast(@as(f32, 1.5)), @bitCast(@as(f32, 2.25)) }, SwitchProbe.fadd32_seen);
    }
    // (i32, i32) -> f64: integer parameters, float result — the
    // switch used to read the result from rax instead of xmm0.
    {
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_i2f, store.funcs.items[a_i2f], 10, 20, null);
        try std.testing.expectEqual(@as(f64, 30.0), @as(f64, @bitCast(r)));
        try std.testing.expectEqual([2]i32{ 10, 20 }, SwitchProbe.i2f_seen);
    }
    // (f64) -> i32: float parameter, integer result — the switch
    // used to pass the argument in a GP register instead of xmm0.
    {
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_f2i, store.funcs.items[a_f2i], @bitCast(@as(f64, 41.5)), 0, null);
        try std.testing.expectEqual(@as(i64, 42), r);
        try std.testing.expectEqual(@as(f64, 41.5), SwitchProbe.f2i_seen);
    }
    // Integer control: the switch's own subclass, unchanged.
    {
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_add2, store.funcs.items[a_add2], 10, 20, null);
        try std.testing.expectEqual(@as(i64, 30), r);
        try std.testing.expectEqual(@as(u32, 1), SwitchProbe.add2_calls);
    }

    // The trampoline never served any of these calls.
    try std.testing.expectEqual(@as(u64, 0), trampolineHits(&store) - hits0);
}

// ---------------------------------------------------------------------------
// Test 3: the float switch through compiled code — call_ref and
// call_indirect shapes with the trampoline cache poisoned and no
// host stubs (dispatcher attached before the host functions exist,
// the 346d test-5 arrangement), so both routes land in the funnel's
// degradation path.
// ---------------------------------------------------------------------------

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

const CrProbe2 = struct {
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

test "float switch: compiled call_ref/call_indirect float shapes stay correct when the trampoline cannot serve" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    CrProbe2.reset();

    var mod = try zygos.parseAndValidate(allocator, &callref_wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    // Attach BEFORE any host function exists: no host stubs are
    // generated, so call_indirect falls through to the funnel.
    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    const a3 = try makeCFunc(allocator, &store, &.{ .i32, .i32, .i32 }, &.{.i32}, @ptrCast(&CrProbe2.add3));
    const af = try makeCFunc(allocator, &store, &.{ .f64, .f64 }, &.{.f64}, @ptrCast(&CrProbe2.fadd));
    try linker.define("env", "add3", .{ .func = a3 });
    try linker.define("env", "fadd", .{ .func = af });

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    try poisonTrampolineCache(allocator, &store);
    const hits0 = trampolineHits(&store);

    // call_indirect (funcs 3 and 4): integer control, then float.
    var a3v = [_]i64{ 10, 20, 30 };
    try std.testing.expectEqual(@as(i64, 60), try disp.invoke(&store, 3, &a3v));
    try std.testing.expectEqual([3]i32{ 10, 20, 30 }, CrProbe2.add3_seen);
    var afv = [_]i64{ @bitCast(@as(f64, 1.5)), @bitCast(@as(f64, 2.5)) };
    const cif_r = try disp.invoke(&store, 4, &afv);
    try std.testing.expectEqual(@as(f64, 4.0), @as(f64, @bitCast(cif_r)));
    try std.testing.expectEqual([2]f64{ 1.5, 2.5 }, CrProbe2.fadd_seen);

    // call_ref (funcs 5 and 6): integer control, then float.
    try std.testing.expectEqual(@as(i64, 60), try disp.invoke(&store, 5, &a3v));
    const crf_r = try disp.invoke(&store, 6, &afv);
    try std.testing.expectEqual(@as(f64, 4.0), @as(f64, @bitCast(crf_r)));
    try std.testing.expectEqual([2]f64{ 1.5, 2.5 }, CrProbe2.fadd_seen);

    try std.testing.expectEqual(@as(u32, 2), CrProbe2.add3_calls);
    try std.testing.expectEqual(@as(u32, 2), CrProbe2.fadd_calls);
    try std.testing.expectEqual(@as(u64, 0), trampolineHits(&store) - hits0);
}

// ---------------------------------------------------------------------------
// Test 4: the v128 extension of the switch guard. A v128 travels
// in a vector register as two 64-bit lanes, which the hand
// switch's one-general-purpose-register-per-argument convention
// cannot carry: before the guard extension, a (v128) -> i64
// target called through the switch read register garbage in its
// vector register and answered a wrong sum in silence (auditor
// probe: the vector (111, 222) arrived as (139844691722784, 1)
// and the answer was 139844691722785 instead of 333). With the
// guard, v128 shapes skip the switch exactly like float shapes
// and land on the generic route, which refuses them with
// error.UnsupportedHostSignature - observed here through the
// funnel's trap surface (the pending trap error, caught on the
// test's own setjmp) - without ever calling the target.
// ---------------------------------------------------------------------------

const V128Probe = struct {
    var vsum_calls: u32 = 0;
    var vsum_seen: [2]i64 = .{ 0, 0 };
    var vmake_calls: u32 = 0;
    var vmake_seen: i32 = 0;

    fn vsum(v: @Vector(2, i64)) callconv(.c) i64 {
        vsum_calls += 1;
        vsum_seen = .{ v[0], v[1] };
        return v[0] + v[1];
    }
    fn vmake(a: i32) callconv(.c) @Vector(2, i64) {
        vmake_calls += 1;
        vmake_seen = a;
        return .{ 111, 222 };
    }
};

test "v128 switch: funnel v128 shapes are refused by the generic route, never served by the hand switch" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    const traps = zygos.vm.traps;

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const a_vsum = try makeCFunc(allocator, &store, &.{.v128}, &.{.i64}, @ptrCast(&V128Probe.vsum));
    const a_vmake = try makeCFunc(allocator, &store, &.{.i32}, &.{.v128}, @ptrCast(&V128Probe.vmake));

    try poisonTrampolineCache(allocator, &store);
    const hits0 = trampolineHits(&store);

    // (v128) -> i64: a v128 parameter. The funnel must refuse the
    // shape through the generic route's named error - which
    // surfaces here as the pending trap error after the longjmp -
    // and the target must never be called. Before the guard, the
    // switch called it through an integer cast and it answered
    // from register garbage, returning normally.
    {
        traps.pending_trap_error = null;
        const setjmp_res = traps.zygosSetJmp(&traps.active_jmp_buf);
        if (setjmp_res == 0) {
            _ = call_helpers.invokeHostOrStoreFunc(&store, a_vsum, store.funcs.items[a_vsum], 111, 0, null);
            return error.ExpectedNamedRefusal;
        }
        try std.testing.expectEqual(@as(i32, 1), setjmp_res);
        try std.testing.expectEqual(error.UnsupportedHostSignature, traps.pending_trap_error.?);
        traps.pending_trap_error = null;
        try std.testing.expectEqual(@as(u32, 0), V128Probe.vsum_calls);
    }
    // (i32) -> v128: a v128 result, refused the same way. The
    // switch used to read the "result" back from rax while the
    // target left it in a vector register.
    {
        traps.pending_trap_error = null;
        const setjmp_res = traps.zygosSetJmp(&traps.active_jmp_buf);
        if (setjmp_res == 0) {
            _ = call_helpers.invokeHostOrStoreFunc(&store, a_vmake, store.funcs.items[a_vmake], 7, 0, null);
            return error.ExpectedNamedRefusal;
        }
        try std.testing.expectEqual(@as(i32, 1), setjmp_res);
        try std.testing.expectEqual(error.UnsupportedHostSignature, traps.pending_trap_error.?);
        traps.pending_trap_error = null;
        try std.testing.expectEqual(@as(u32, 0), V128Probe.vmake_calls);
    }

    // The trampoline never served any of these calls.
    try std.testing.expectEqual(@as(u64, 0), trampolineHits(&store) - hits0);
}
