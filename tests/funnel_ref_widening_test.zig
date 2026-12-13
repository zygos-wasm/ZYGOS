//! funnel_ref_widening_test.zig — Regression tests for the funnel
//! widening front: funcref and externref join the class served by
//! the 346d direct-ABI trampolines and by the generic plain-c_func
//! route (host_c_call), under one shared contract.
//!
//! The contract (written in the headers of abi_trampolines.zig and
//! host_c_call.zig): a reference parameter or result travels as one
//! raw word — a funcref is its store address (>= 0) with -1 for
//! null, an externref is its id with -1 for null; address/id 0 is
//! valid in both classes. The C target declares each reference as
//! an opaque integer handle of pointer width; it may store it,
//! compare it (including against -1) and pass it back, and must
//! never dereference it.
//!
//! Three companion decisions ride along:
//!  - The trap-name whitelist in the dispatcher now carries
//!    error.UnsupportedHostSignature, so a named refusal raised
//!    under compiled code reaches the caller with its name instead
//!    of being flattened to MemoryOutOfBounds (test 5).
//!  - The hand switch below the trampoline refuses heap-reference
//!    signatures (anyref and family) by name, like the generic
//!    route: a heap reference's raw word is a GC heap pointer, and
//!    handing it to a C target would create an untracked root and
//!    a forgery channel. funcref/externref are NOT refused there —
//!    their raw word is an integer handle and the switch's service
//!    is their canonical form (test 6).
//!  - i31ref stays outside the funnel class on purpose: its word
//!    is a payload, not a handle, and it waits for the i31
//!    modelling front (test 4 pins the refusal).
//!
//! Modules REFMIX and HEAPREF are generated with independent
//! decode-back (corpus alargamento-funil-const/gen_modules.py);
//! WIDE9 is the study corpus module of the same name. Every shape
//! is pinned by result AND by the arguments the target actually
//! received AND, where the trampoline is the subject, by the hit
//! counter and the cache — a correct result alone cannot
//! distinguish the trampoline from the fallbacks below it.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const abi_trampolines = zygos.jit.abi_trampolines;
const call_helpers = zygos.jit.impl.call_helpers;

fn dummyHostFn(userdata: ?*anyopaque, alloc: std.mem.Allocator, s: *zygos.Store, args: []const zygos.Value, results: []zygos.Value) zygos.errors.WasmError!void {
    _ = userdata;
    _ = alloc;
    _ = s;
    _ = args;
    _ = results;
}

fn makeCFunc(allocator: std.mem.Allocator, store: *zygos.Store, params: []const zygos.types.ValType, results: []const zygos.types.ValType, c_fn: *const anyopaque) !u32 {
    const ft = try zygos.vm.cloneFuncType(allocator, .{ .params = params, .results = results });
    defer allocator.free(ft.params);
    defer allocator.free(ft.results);
    const addr = try zygos.vm.createHostFunction(allocator, store, ft, dummyHostFn, null);
    store.funcs.items[addr].host.c_func = c_fn;
    return addr;
}

fn trampolineHits(store: *const zygos.Store) u64 {
    return store.metrics.jit_trampoline_hits.load(.monotonic);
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

const Targets = struct {
    var fref_calls: u32 = 0;
    var fref_seen: i64 = 0;
    var eref_calls: u32 = 0;
    var eref_seen: i64 = 0;
    var eret_calls: u32 = 0;
    var eret_seen: i64 = 0;
    var mix_calls: u32 = 0;
    var mix_seen_f: f64 = 0;
    var mix_seen_r: i64 = 0;
    var fret_calls: u32 = 0;
    var eget_calls: u32 = 0;
    var late6_calls: u32 = 0;
    var late6_seen: [6]i64 = .{ 0, 0, 0, 0, 0, 0 };
    var late8_calls: u32 = 0;
    var late8_seen: [8]i64 = .{ 0, 0, 0, 0, 0, 0, 0, 0 };
    var sum9_calls: u32 = 0;
    var vtake_calls: u32 = 0;
    var aget_calls: u32 = 0;
    var aref_calls: u32 = 0;
    var aref_seen: i64 = 0;
    var guard_calls: u32 = 0;

    var dummy_obj: u8 = 0;

    fn reset() void {
        fref_calls = 0;
        fref_seen = 0;
        eref_calls = 0;
        eref_seen = 0;
        eret_calls = 0;
        eret_seen = 0;
        mix_calls = 0;
        mix_seen_f = 0;
        mix_seen_r = 0;
        fret_calls = 0;
        eget_calls = 0;
        late6_calls = 0;
        late6_seen = .{ 0, 0, 0, 0, 0, 0 };
        late8_calls = 0;
        late8_seen = .{ 0, 0, 0, 0, 0, 0, 0, 0 };
        sum9_calls = 0;
        vtake_calls = 0;
        aget_calls = 0;
        aref_calls = 0;
        aref_seen = 0;
        guard_calls = 0;
    }

    fn frefId(r: i64) callconv(.c) i64 {
        fref_calls += 1;
        fref_seen = r;
        return r + 1000;
    }
    fn erefId(r: i64) callconv(.c) i64 {
        eref_calls += 1;
        eref_seen = r;
        return r + 1000;
    }
    fn eretId(r: i64) callconv(.c) i64 {
        eret_calls += 1;
        eret_seen = r;
        return r;
    }
    fn mixref(f: f64, r: i64) callconv(.c) i64 {
        mix_calls += 1;
        mix_seen_f = f;
        mix_seen_r = r;
        return r;
    }
    fn fretFn() callconv(.c) i64 {
        fret_calls += 1;
        return 7;
    }
    fn egetFn() callconv(.c) i64 {
        eget_calls += 1;
        return 42;
    }
    fn late6(a: i64, b: i64, c: i64, d: i64, e: i64, r: i64) callconv(.c) i64 {
        late6_calls += 1;
        late6_seen = .{ a, b, c, d, e, r };
        return r;
    }
    fn late8(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64, r: i64) callconv(.c) i64 {
        late8_calls += 1;
        late8_seen = .{ a, b, c, d, e, f, g, r };
        return r;
    }
    fn sum9(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64, h: i64, i: i64) callconv(.c) i64 {
        sum9_calls += 1;
        return a + b + c + d + e + f + g + h + i;
    }
    fn vtake(v: @Vector(2, i64)) callconv(.c) i64 {
        vtake_calls += 1;
        return v[0] + v[1];
    }
    fn agetFn() callconv(.c) *anyopaque {
        aget_calls += 1;
        return @ptrCast(&dummy_obj);
    }
    fn arefId(p: i64) callconv(.c) i64 {
        aref_calls += 1;
        aref_seen = p;
        return p + 1000;
    }
    fn guardTarget() callconv(.c) void {
        guard_calls += 1;
    }
};

// ---------------------------------------------------------------------------
// Test 1: the funnel entry itself — reference shapes are served by
// the generated trampoline (hit counter + cache entry), with the
// exact handle words the canonical convention prescribes.
// ---------------------------------------------------------------------------

test "funnel widening: reference shapes served by the trampoline at the funnel entry" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    Targets.reset();

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const a_fref = try makeCFunc(allocator, &store, &.{.funcref}, &.{.i64}, @ptrCast(&Targets.frefId));
    const a_eref = try makeCFunc(allocator, &store, &.{.externref}, &.{.i64}, @ptrCast(&Targets.erefId));
    const a_eret = try makeCFunc(allocator, &store, &.{.externref}, &.{.externref}, @ptrCast(&Targets.eretId));
    const a_mix = try makeCFunc(allocator, &store, &.{ .f64, .funcref }, &.{.i64}, @ptrCast(&Targets.mixref));
    const a_fret = try makeCFunc(allocator, &store, &.{}, &.{.funcref}, @ptrCast(&Targets.fretFn));
    const a_eget = try makeCFunc(allocator, &store, &.{}, &.{.externref}, @ptrCast(&Targets.egetFn));
    const a_late6 = try makeCFunc(allocator, &store, &.{ .i64, .i64, .i64, .i64, .i64, .funcref }, &.{.i64}, @ptrCast(&Targets.late6));
    const a_late8 = try makeCFunc(allocator, &store, &.{ .i64, .i64, .i64, .i64, .i64, .i64, .i64, .funcref }, &.{.i64}, @ptrCast(&Targets.late8));

    // Class membership first: every shape below must have a
    // signature key (on the base these expects fail before any call
    // is made, so nothing can trap).
    try std.testing.expect(abi_trampolines.signatureKey(.{ .params = &.{.funcref}, .results = &.{.i64} }) != null);
    try std.testing.expect(abi_trampolines.signatureKey(.{ .params = &.{.externref}, .results = &.{.i64} }) != null);
    try std.testing.expect(abi_trampolines.signatureKey(.{ .params = &.{.externref}, .results = &.{.externref} }) != null);
    try std.testing.expect(abi_trampolines.signatureKey(.{ .params = &.{ .f64, .funcref }, .results = &.{.i64} }) != null);
    try std.testing.expect(abi_trampolines.signatureKey(.{ .params = &.{}, .results = &.{.funcref} }) != null);
    try std.testing.expect(abi_trampolines.signatureKey(.{ .params = &.{}, .results = &.{.externref} }) != null);
    try std.testing.expect(abi_trampolines.signatureKey(.{ .params = &.{ .i64, .i64, .i64, .i64, .i64, .funcref }, .results = &.{.i64} }) != null);
    try std.testing.expect(abi_trampolines.signatureKey(.{ .params = &.{ .i64, .i64, .i64, .i64, .i64, .i64, .i64, .funcref }, .results = &.{.i64} }) != null);

    const hits0 = trampolineHits(&store);

    // funcref parameter: the store address itself; -1 for null;
    // 0 is a valid address.
    {
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_fref, store.funcs.items[a_fref], 5, 0, null);
        try std.testing.expectEqual(@as(i64, 1005), r);
        try std.testing.expectEqual(@as(i64, 5), Targets.fref_seen);
        try std.testing.expectEqual(hits0 + 1, trampolineHits(&store));
        try std.testing.expect(abi_trampolines.lookupEntry(&store, .{ .params = &.{.funcref}, .results = &.{.i64} }) != null);
    }
    {
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_fref, store.funcs.items[a_fref], -1, 0, null);
        try std.testing.expectEqual(@as(i64, 999), r);
        try std.testing.expectEqual(@as(i64, -1), Targets.fref_seen);
    }
    {
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_fref, store.funcs.items[a_fref], 0, 0, null);
        try std.testing.expectEqual(@as(i64, 1000), r);
        try std.testing.expectEqual(@as(i64, 0), Targets.fref_seen);
    }

    // externref parameter: the id itself; -1 for null.
    {
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_eref, store.funcs.items[a_eref], 42, 0, null);
        try std.testing.expectEqual(@as(i64, 1042), r);
        try std.testing.expectEqual(@as(i64, 42), Targets.eref_seen);
    }
    {
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_eref, store.funcs.items[a_eref], -1, 0, null);
        try std.testing.expectEqual(@as(i64, 999), r);
        try std.testing.expectEqual(@as(i64, -1), Targets.eref_seen);
    }

    // externref result: the raw handle word comes back untouched.
    {
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_eret, store.funcs.items[a_eret], 42, 0, null);
        try std.testing.expectEqual(@as(i64, 42), r);
        try std.testing.expectEqual(@as(i64, 42), Targets.eret_seen);
    }
    {
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_eret, store.funcs.items[a_eret], -1, 0, null);
        try std.testing.expectEqual(@as(i64, -1), r);
        try std.testing.expectEqual(@as(i64, -1), Targets.eret_seen);
    }

    // Mixed float + funcref: the float travels in a vector
    // register, the handle in a general-purpose one.
    {
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_mix, store.funcs.items[a_mix], @bitCast(@as(f64, 1.5)), 7, null);
        try std.testing.expectEqual(@as(i64, 7), r);
        try std.testing.expectEqual(@as(f64, 1.5), Targets.mix_seen_f);
        try std.testing.expectEqual(@as(i64, 7), Targets.mix_seen_r);
    }

    // Reference results with no parameters at all.
    {
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_fret, store.funcs.items[a_fret], 0, 0, null);
        try std.testing.expectEqual(@as(i64, 7), r);
        try std.testing.expectEqual(@as(u32, 1), Targets.fret_calls);
    }
    {
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_eget, store.funcs.items[a_eget], 0, 0, null);
        try std.testing.expectEqual(@as(i64, 42), r);
        try std.testing.expectEqual(@as(u32, 1), Targets.eget_calls);
    }

    // The funcref in the last slot of 6- and 8-parameter shapes,
    // driven through a fabricated JitContext (the inputs generated
    // code hands the funnel): every position arrives exactly, the
    // late ones through the stack on Win64.
    {
        var ctx = std.mem.zeroes(zygos.jit.JitContext);
        ctx.extra_call_args[2] = 3;
        ctx.extra_call_args[3] = 4;
        ctx.extra_call_args[4] = 5;
        ctx.extra_call_args[5] = 7;
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_late6, store.funcs.items[a_late6], 1, 2, &ctx);
        try std.testing.expectEqual(@as(i64, 7), r);
        try std.testing.expectEqual([6]i64{ 1, 2, 3, 4, 5, 7 }, Targets.late6_seen);
    }
    {
        var ctx = std.mem.zeroes(zygos.jit.JitContext);
        ctx.extra_call_args[2] = 3;
        ctx.extra_call_args[3] = 4;
        ctx.extra_call_args[4] = 5;
        ctx.extra_call_args[5] = 6;
        ctx.extra_call_args[6] = 7;
        ctx.extra_call_args[7] = 7;
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_late8, store.funcs.items[a_late8], 1, 2, &ctx);
        try std.testing.expectEqual(@as(i64, 7), r);
        try std.testing.expectEqual([8]i64{ 1, 2, 3, 4, 5, 6, 7, 7 }, Targets.late8_seen);
    }

    // Every call above went through a generated trampoline:
    // 3 + 2 + 2 + 1 + 1 + 1 + 1 + 1 = 12 hits, none through the
    // switch or the generic route.
    try std.testing.expectEqual(hits0 + 12, trampolineHits(&store));
    try std.testing.expectEqual(@as(u32, 3), Targets.fref_calls);
    try std.testing.expectEqual(@as(u32, 2), Targets.eref_calls);
    try std.testing.expectEqual(@as(u32, 2), Targets.eret_calls);
    try std.testing.expectEqual(@as(u32, 1), Targets.mix_calls);
    try std.testing.expectEqual(@as(u32, 1), Targets.late6_calls);
    try std.testing.expectEqual(@as(u32, 1), Targets.late8_calls);
}

// ---------------------------------------------------------------------------
// Test 2: the generic route (vm.invoke -> host_c_call) serves the
// same class with the same semantics — the two routes agree.
// ---------------------------------------------------------------------------

test "funnel widening: the generic route serves reference shapes with the same semantics" {
    if (builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    Targets.reset();

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const a_fref = try makeCFunc(allocator, &store, &.{.funcref}, &.{.i64}, @ptrCast(&Targets.frefId));
    const a_eref = try makeCFunc(allocator, &store, &.{.externref}, &.{.i64}, @ptrCast(&Targets.erefId));
    const a_eret = try makeCFunc(allocator, &store, &.{.externref}, &.{.externref}, @ptrCast(&Targets.eretId));
    const a_fret = try makeCFunc(allocator, &store, &.{}, &.{.funcref}, @ptrCast(&Targets.fretFn));
    const a_eget = try makeCFunc(allocator, &store, &.{}, &.{.externref}, @ptrCast(&Targets.egetFn));
    const a_late6 = try makeCFunc(allocator, &store, &.{ .i64, .i64, .i64, .i64, .i64, .funcref }, &.{.i64}, @ptrCast(&Targets.late6));
    const a_sum9 = try makeCFunc(allocator, &store, &.{ .i64, .i64, .i64, .i64, .i64, .i64, .i64, .i64, .i64 }, &.{.i64}, @ptrCast(&Targets.sum9));

    {
        const res = try zygos.vm.invokeFunction(allocator, &store, a_fref, &.{.{ .funcref = 5 }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i64, 1005), res[0].i64);
        try std.testing.expectEqual(@as(i64, 5), Targets.fref_seen);
        try std.testing.expectEqual(@as(u32, 1), Targets.fref_calls);
    }
    {
        const res = try zygos.vm.invokeFunction(allocator, &store, a_fref, &.{.{ .funcref = null }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i64, 999), res[0].i64);
        try std.testing.expectEqual(@as(i64, -1), Targets.fref_seen);
    }
    {
        // Address 0 is a valid funcref, not null.
        const res = try zygos.vm.invokeFunction(allocator, &store, a_fref, &.{.{ .funcref = 0 }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i64, 1000), res[0].i64);
        try std.testing.expectEqual(@as(i64, 0), Targets.fref_seen);
    }
    {
        const res = try zygos.vm.invokeFunction(allocator, &store, a_eref, &.{.{ .externref = 42 }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i64, 1042), res[0].i64);
        try std.testing.expectEqual(@as(i64, 42), Targets.eref_seen);
    }
    {
        const res = try zygos.vm.invokeFunction(allocator, &store, a_fret, &.{});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(?u32, 7), res[0].funcref);
        try std.testing.expectEqual(@as(u32, 1), Targets.fret_calls);
    }
    {
        const res = try zygos.vm.invokeFunction(allocator, &store, a_eget, &.{});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(?u32, 42), res[0].externref);
        try std.testing.expectEqual(@as(u32, 1), Targets.eget_calls);
    }
    {
        // externref round trip, value and null.
        const res = try zygos.vm.invokeFunction(allocator, &store, a_eret, &.{.{ .externref = 42 }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(?u32, 42), res[0].externref);
        try std.testing.expectEqual(@as(i64, 42), Targets.eret_seen);
    }
    {
        const res = try zygos.vm.invokeFunction(allocator, &store, a_eret, &.{.{ .externref = null }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(?u32, null), res[0].externref);
        try std.testing.expectEqual(@as(i64, -1), Targets.eret_seen);
    }
    {
        const res = try zygos.vm.invokeFunction(allocator, &store, a_late6, &.{ .{ .i64 = 1 }, .{ .i64 = 2 }, .{ .i64 = 3 }, .{ .i64 = 4 }, .{ .i64 = 5 }, .{ .funcref = 7 } });
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i64, 7), res[0].i64);
        try std.testing.expectEqual([6]i64{ 1, 2, 3, 4, 5, 7 }, Targets.late6_seen);
    }
    {
        // Control: the generic route still serves scalar shapes
        // beyond the funnel's 8-parameter ceiling.
        const res = try zygos.vm.invokeFunction(allocator, &store, a_sum9, &.{ .{ .i64 = 1 }, .{ .i64 = 2 }, .{ .i64 = 3 }, .{ .i64 = 4 }, .{ .i64 = 5 }, .{ .i64 = 6 }, .{ .i64 = 7 }, .{ .i64 = 8 }, .{ .i64 = 9 } });
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i64, 45), res[0].i64);
        try std.testing.expectEqual(@as(u32, 1), Targets.sum9_calls);
    }
}

// ---------------------------------------------------------------------------
// Test 3: compiled call_ref shapes (module REFMIX). The wrappers
// with up to two call arguments are compiled, so their host calls
// ride the trampoline (hit counts); the 6- and 8-parameter
// wrappers are beyond the compiled call reach today and arrive
// through the generic route — same results, same received words.
// ---------------------------------------------------------------------------

const REFMIX_BYTES = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x33, 0x08, 0x60, 0x01, 0x70, 0x01, 0x7E,
    0x60, 0x01, 0x6F, 0x01, 0x7E, 0x60, 0x02, 0x7C,
    0x70, 0x01, 0x7E, 0x60, 0x00, 0x01, 0x70, 0x60,
    0x00, 0x01, 0x6F, 0x60, 0x06, 0x7E, 0x7E, 0x7E,
    0x7E, 0x7E, 0x70, 0x01, 0x7E, 0x60, 0x08, 0x7E,
    0x7E, 0x7E, 0x7E, 0x7E, 0x7E, 0x7E, 0x70, 0x01,
    0x7E, 0x60, 0x00, 0x01, 0x7E, 0x02, 0x58, 0x07,
    0x03, 0x65, 0x6E, 0x76, 0x07, 0x66, 0x72, 0x65,
    0x66, 0x5F, 0x69, 0x64, 0x00, 0x00, 0x03, 0x65,
    0x6E, 0x76, 0x07, 0x65, 0x72, 0x65, 0x66, 0x5F,
    0x69, 0x64, 0x00, 0x01, 0x03, 0x65, 0x6E, 0x76,
    0x06, 0x6D, 0x69, 0x78, 0x72, 0x65, 0x66, 0x00,
    0x02, 0x03, 0x65, 0x6E, 0x76, 0x04, 0x66, 0x72,
    0x65, 0x74, 0x00, 0x03, 0x03, 0x65, 0x6E, 0x76,
    0x04, 0x65, 0x67, 0x65, 0x74, 0x00, 0x04, 0x03,
    0x65, 0x6E, 0x76, 0x05, 0x6C, 0x61, 0x74, 0x65,
    0x36, 0x00, 0x05, 0x03, 0x65, 0x6E, 0x76, 0x05,
    0x6C, 0x61, 0x74, 0x65, 0x38, 0x00, 0x06, 0x03,
    0x09, 0x08, 0x07, 0x07, 0x07, 0x07, 0x07, 0x07,
    0x07, 0x07, 0x07, 0x55, 0x08, 0x05, 0x64, 0x75,
    0x6D, 0x6D, 0x79, 0x00, 0x07, 0x0B, 0x77, 0x5F,
    0x66, 0x72, 0x65, 0x66, 0x5F, 0x61, 0x64, 0x64,
    0x72, 0x00, 0x08, 0x0B, 0x77, 0x5F, 0x66, 0x72,
    0x65, 0x66, 0x5F, 0x6E, 0x75, 0x6C, 0x6C, 0x00,
    0x09, 0x05, 0x77, 0x5F, 0x6D, 0x69, 0x78, 0x00,
    0x0A, 0x06, 0x77, 0x5F, 0x66, 0x72, 0x65, 0x74,
    0x00, 0x0B, 0x08, 0x77, 0x5F, 0x65, 0x63, 0x68,
    0x61, 0x69, 0x6E, 0x00, 0x0C, 0x07, 0x77, 0x5F,
    0x6C, 0x61, 0x74, 0x65, 0x36, 0x00, 0x0D, 0x07,
    0x77, 0x5F, 0x6C, 0x61, 0x74, 0x65, 0x38, 0x00,
    0x0E, 0x09, 0x0C, 0x01, 0x03, 0x00, 0x08, 0x00,
    0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x0A,
    0x6B, 0x08, 0x05, 0x00, 0x42, 0xCD, 0x00, 0x0B,
    0x08, 0x00, 0xD2, 0x07, 0xD2, 0x00, 0x14, 0x00,
    0x0B, 0x08, 0x00, 0xD0, 0x70, 0xD2, 0x00, 0x14,
    0x00, 0x0B, 0x11, 0x00, 0x44, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0xF8, 0x3F, 0xD2, 0x07, 0xD2,
    0x02, 0x14, 0x02, 0x0B, 0x0A, 0x00, 0xD2, 0x03,
    0x14, 0x03, 0xD2, 0x00, 0x14, 0x00, 0x0B, 0x0A,
    0x00, 0xD2, 0x04, 0x14, 0x04, 0xD2, 0x01, 0x14,
    0x01, 0x0B, 0x12, 0x00, 0x42, 0x01, 0x42, 0x02,
    0x42, 0x03, 0x42, 0x04, 0x42, 0x05, 0xD2, 0x07,
    0xD2, 0x05, 0x14, 0x05, 0x0B, 0x16, 0x00, 0x42,
    0x01, 0x42, 0x02, 0x42, 0x03, 0x42, 0x04, 0x42,
    0x05, 0x42, 0x06, 0x42, 0x07, 0xD2, 0x07, 0xD2,
    0x06, 0x14, 0x06, 0x0B,
};

test "funnel widening: compiled call_ref shapes for funcref and externref" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    Targets.reset();

    var mod = try zygos.parseAndValidate(allocator, &REFMIX_BYTES);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const a_fref = try makeCFunc(allocator, &store, &.{.funcref}, &.{.i64}, @ptrCast(&Targets.frefId));
    const a_eref = try makeCFunc(allocator, &store, &.{.externref}, &.{.i64}, @ptrCast(&Targets.erefId));
    const a_mix = try makeCFunc(allocator, &store, &.{ .f64, .funcref }, &.{.i64}, @ptrCast(&Targets.mixref));
    const a_fret = try makeCFunc(allocator, &store, &.{}, &.{.funcref}, @ptrCast(&Targets.fretFn));
    const a_eget = try makeCFunc(allocator, &store, &.{}, &.{.externref}, @ptrCast(&Targets.egetFn));
    const a_late6 = try makeCFunc(allocator, &store, &.{ .i64, .i64, .i64, .i64, .i64, .funcref }, &.{.i64}, @ptrCast(&Targets.late6));
    const a_late8 = try makeCFunc(allocator, &store, &.{ .i64, .i64, .i64, .i64, .i64, .i64, .i64, .funcref }, &.{.i64}, @ptrCast(&Targets.late8));
    try linker.define("env", "fref_id", .{ .func = a_fref });
    try linker.define("env", "eref_id", .{ .func = a_eref });
    try linker.define("env", "mixref", .{ .func = a_mix });
    try linker.define("env", "fret", .{ .func = a_fret });
    try linker.define("env", "eget", .{ .func = a_eget });
    try linker.define("env", "late6", .{ .func = a_late6 });
    try linker.define("env", "late8", .{ .func = a_late8 });

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;
    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    // The five small wrappers are compiled code.
    for (8..13) |fi| {
        try std.testing.expect(disp.jit_code_ptrs[fi].load(.acquire) != 0);
    }
    const dummy_addr: i64 = @intCast(inst.func_addrs[7]);
    const hits0 = trampolineHits(&store);
    var noargs = [_]i64{};

    // ref.func of the defined dummy: the target receives the
    // dummy's store address, and answers address + 1000.
    try std.testing.expectEqual(dummy_addr + 1000, try disp.invoke(&store, 8, &noargs));
    try std.testing.expectEqual(dummy_addr, Targets.fref_seen);
    try std.testing.expectEqual(hits0 + 1, trampolineHits(&store));

    // ref.null func: the target receives -1.
    try std.testing.expectEqual(@as(i64, 999), try disp.invoke(&store, 9, &noargs));
    try std.testing.expectEqual(@as(i64, -1), Targets.fref_seen);
    try std.testing.expectEqual(hits0 + 2, trampolineHits(&store));

    // (f64, funcref) mixed: float exact, handle exact.
    try std.testing.expectEqual(dummy_addr, try disp.invoke(&store, 10, &noargs));
    try std.testing.expectEqual(@as(f64, 1.5), Targets.mix_seen_f);
    try std.testing.expectEqual(dummy_addr, Targets.mix_seen_r);
    try std.testing.expectEqual(hits0 + 3, trampolineHits(&store));

    // A funcref RESULT rides the trampoline back into compiled
    // code and straight into the next call: fret answers handle 7,
    // fref_id receives exactly 7.
    try std.testing.expectEqual(@as(i64, 1007), try disp.invoke(&store, 11, &noargs));
    try std.testing.expectEqual(@as(i64, 7), Targets.fref_seen);
    try std.testing.expectEqual(hits0 + 5, trampolineHits(&store));

    // The two-host externref chain: eget produces id 42, eref_id
    // receives exactly 42 — both calls on the trampoline.
    try std.testing.expectEqual(@as(i64, 1042), try disp.invoke(&store, 12, &noargs));
    try std.testing.expectEqual(@as(i64, 42), Targets.eref_seen);
    try std.testing.expectEqual(@as(u32, 1), Targets.eget_calls);
    try std.testing.expectEqual(hits0 + 7, trampolineHits(&store));

    // The wide wrappers: same results and received words through
    // the generic route (no trampoline hits — the compiled call
    // reach is a separate, named ceiling).
    try std.testing.expectEqual(dummy_addr, try disp.invoke(&store, 13, &noargs));
    try std.testing.expectEqual([6]i64{ 1, 2, 3, 4, 5, dummy_addr }, Targets.late6_seen);
    try std.testing.expectEqual(dummy_addr, try disp.invoke(&store, 14, &noargs));
    try std.testing.expectEqual([8]i64{ 1, 2, 3, 4, 5, 6, 7, dummy_addr }, Targets.late8_seen);
    try std.testing.expectEqual(hits0 + 7, trampolineHits(&store));
}

// ---------------------------------------------------------------------------
// Test 4: the shapes that stay outside the class are refused by
// name on the generic route, and the target is never called.
// ---------------------------------------------------------------------------

test "funnel widening: shapes outside the class keep the named refusal" {
    if (builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    Targets.reset();

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const a_vparam = try makeCFunc(allocator, &store, &.{.v128}, &.{.i64}, @ptrCast(&Targets.guardTarget));
    const a_vresult = try makeCFunc(allocator, &store, &.{.i32}, &.{.v128}, @ptrCast(&Targets.guardTarget));
    const a_two = try makeCFunc(allocator, &store, &.{.i32}, &.{ .i32, .i32 }, @ptrCast(&Targets.guardTarget));
    const a_i31 = try makeCFunc(allocator, &store, &.{.i31ref}, &.{.i64}, @ptrCast(&Targets.guardTarget));
    const a_any = try makeCFunc(allocator, &store, &.{.anyref}, &.{.i64}, @ptrCast(&Targets.guardTarget));
    const a_struct = try makeCFunc(allocator, &store, &.{.structref}, &.{.i64}, @ptrCast(&Targets.guardTarget));
    const a_anyres = try makeCFunc(allocator, &store, &.{}, &.{.anyref}, @ptrCast(&Targets.guardTarget));

    try std.testing.expectError(error.UnsupportedHostSignature, zygos.vm.invokeFunction(allocator, &store, a_vparam, &.{.{ .v128 = 7 }}));
    try std.testing.expectError(error.UnsupportedHostSignature, zygos.vm.invokeFunction(allocator, &store, a_vresult, &.{.{ .i32 = 5 }}));
    try std.testing.expectError(error.UnsupportedHostSignature, zygos.vm.invokeFunction(allocator, &store, a_two, &.{.{ .i32 = 5 }}));
    try std.testing.expectError(error.UnsupportedHostSignature, zygos.vm.invokeFunction(allocator, &store, a_i31, &.{.{ .i31ref = 5 }}));
    try std.testing.expectError(error.UnsupportedHostSignature, zygos.vm.invokeFunction(allocator, &store, a_any, &.{.{ .anyref = null }}));
    try std.testing.expectError(error.UnsupportedHostSignature, zygos.vm.invokeFunction(allocator, &store, a_struct, &.{.{ .structref = null }}));
    try std.testing.expectError(error.UnsupportedHostSignature, zygos.vm.invokeFunction(allocator, &store, a_anyres, &.{}));
    try std.testing.expectEqual(@as(u32, 0), Targets.guard_calls);
}

// ---------------------------------------------------------------------------
// Test 5: the trap name survives compiled code. Module WIDE9's cv
// wrapper calls a (v128) -> i64 host target: the generic route
// refuses it by name under compiled code, and the caller now sees
// that name — before the whitelist line it arrived flattened as
// MemoryOutOfBounds.
// ---------------------------------------------------------------------------

const WIDE9_BYTES = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x17, 0x03, 0x60, 0x09, 0x7E, 0x7E, 0x7E,
    0x7E, 0x7E, 0x7E, 0x7E, 0x7E, 0x7E, 0x01, 0x7E,
    0x60, 0x00, 0x01, 0x7E, 0x60, 0x01, 0x7B, 0x01,
    0x7E, 0x02, 0x18, 0x02, 0x03, 0x65, 0x6E, 0x76,
    0x04, 0x73, 0x75, 0x6D, 0x39, 0x00, 0x00, 0x03,
    0x65, 0x6E, 0x76, 0x05, 0x76, 0x74, 0x61, 0x6B,
    0x65, 0x00, 0x02, 0x03, 0x04, 0x03, 0x01, 0x01,
    0x01, 0x07, 0x11, 0x03, 0x03, 0x63, 0x72, 0x39,
    0x00, 0x02, 0x02, 0x64, 0x39, 0x00, 0x03, 0x02,
    0x63, 0x76, 0x00, 0x04, 0x09, 0x06, 0x01, 0x03,
    0x00, 0x02, 0x00, 0x01, 0x0A, 0x4A, 0x03, 0x18,
    0x00, 0x42, 0x01, 0x42, 0x02, 0x42, 0x03, 0x42,
    0x04, 0x42, 0x05, 0x42, 0x06, 0x42, 0x07, 0x42,
    0x08, 0x42, 0x09, 0xD2, 0x00, 0x14, 0x00, 0x0B,
    0x16, 0x00, 0x42, 0x01, 0x42, 0x02, 0x42, 0x03,
    0x42, 0x04, 0x42, 0x05, 0x42, 0x06, 0x42, 0x07,
    0x42, 0x08, 0x42, 0x09, 0x10, 0x00, 0x0B, 0x18,
    0x00, 0xFD, 0x0C, 0x6F, 0x00, 0x00, 0x00, 0xDE,
    0x00, 0x00, 0x00, 0x4D, 0x01, 0x00, 0x00, 0xBC,
    0x01, 0x00, 0x00, 0xD2, 0x01, 0x14, 0x02, 0x0B,
};

test "funnel widening: a named refusal under compiled code keeps its name" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    Targets.reset();

    var mod = try zygos.parseAndValidate(allocator, &WIDE9_BYTES);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const a_sum9 = try makeCFunc(allocator, &store, &.{ .i64, .i64, .i64, .i64, .i64, .i64, .i64, .i64, .i64 }, &.{.i64}, @ptrCast(&Targets.sum9));
    const a_vtake = try makeCFunc(allocator, &store, &.{.v128}, &.{.i64}, @ptrCast(&Targets.vtake));
    try linker.define("env", "sum9", .{ .func = a_sum9 });
    try linker.define("env", "vtake", .{ .func = a_vtake });

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;
    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    var noargs = [_]i64{};
    // Control: the 9-scalar call_ref shape still serves 45.
    try std.testing.expectEqual(@as(i64, 45), try disp.invoke(&store, 2, &noargs));
    // The v128 shape: named refusal, target never called.
    try std.testing.expectError(error.UnsupportedHostSignature, disp.invoke(&store, 4, &noargs));
    try std.testing.expectEqual(@as(u32, 0), Targets.vtake_calls);
}

// ---------------------------------------------------------------------------
// Test 6: heap references are refused by name on the switch path
// too — the two routes agree. (a) through compiled code (module
// HEAPREF), (b) at the funnel entry with the trampoline cache
// poisoned, which forces the switch/generic degradation, caught
// on the test's own setjmp like the v128 switch regression.
// funcref through the same poisoned cache stays served (control).
// ---------------------------------------------------------------------------

const HEAPREF_BYTES = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x0E, 0x03, 0x60, 0x00, 0x01, 0x6E, 0x60,
    0x01, 0x6E, 0x01, 0x7E, 0x60, 0x00, 0x01, 0x7E,
    0x02, 0x17, 0x02, 0x03, 0x65, 0x6E, 0x76, 0x04,
    0x61, 0x67, 0x65, 0x74, 0x00, 0x00, 0x03, 0x65,
    0x6E, 0x76, 0x04, 0x61, 0x72, 0x65, 0x66, 0x00,
    0x01, 0x03, 0x02, 0x01, 0x02, 0x07, 0x0A, 0x01,
    0x06, 0x77, 0x5F, 0x68, 0x65, 0x61, 0x70, 0x00,
    0x02, 0x09, 0x06, 0x01, 0x03, 0x00, 0x02, 0x00,
    0x01, 0x0A, 0x0C, 0x01, 0x0A, 0x00, 0xD2, 0x00,
    0x14, 0x00, 0xD2, 0x01, 0x14, 0x01, 0x0B,
};

test "funnel widening: heap references refused by name on the compiled path" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    Targets.reset();

    var mod = try zygos.parseAndValidate(allocator, &HEAPREF_BYTES);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const a_aget = try makeCFunc(allocator, &store, &.{}, &.{.anyref}, @ptrCast(&Targets.agetFn));
    const a_aref = try makeCFunc(allocator, &store, &.{.anyref}, &.{.i64}, @ptrCast(&Targets.arefId));
    try linker.define("env", "aget", .{ .func = a_aget });
    try linker.define("env", "aref", .{ .func = a_aref });

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;
    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    // The wrapper IS compiled: the refusal below is the compiled
    // funnel's own answer, not an interpreter fallback.
    try std.testing.expect(disp.jit_code_ptrs[2].load(.acquire) != 0);
    var noargs = [_]i64{};
    try std.testing.expectError(error.UnsupportedHostSignature, disp.invoke(&store, 2, &noargs));
    try std.testing.expectEqual(@as(u32, 0), Targets.aget_calls);
    try std.testing.expectEqual(@as(u32, 0), Targets.aref_calls);
}

test "funnel widening: heap references refused by name on the switch path" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    Targets.reset();
    const traps = zygos.vm.traps;

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const a_aget = try makeCFunc(allocator, &store, &.{}, &.{.anyref}, @ptrCast(&Targets.agetFn));
    const a_aref = try makeCFunc(allocator, &store, &.{.anyref}, &.{.i64}, @ptrCast(&Targets.arefId));
    const a_fref = try makeCFunc(allocator, &store, &.{.funcref}, &.{.i64}, @ptrCast(&Targets.frefId));

    try poisonTrampolineCache(allocator, &store);
    const hits0 = trampolineHits(&store);
    const dummy_bits: i64 = @bitCast(@as(u64, @intFromPtr(&Targets.dummy_obj)));

    // (anyref) -> i64 with the trampoline unavailable: the switch
    // refuses the shape, the generic route raises the named error,
    // and the target is never called. Before the guard, the switch
    // called the target with the raw heap pointer.
    {
        traps.pending_trap_error = null;
        const setjmp_res = traps.zygosSetJmp(&traps.active_jmp_buf);
        if (setjmp_res == 0) {
            _ = call_helpers.invokeHostOrStoreFunc(&store, a_aref, store.funcs.items[a_aref], dummy_bits, 0, null);
            return error.ExpectedNamedRefusal;
        }
        try std.testing.expectEqual(@as(i32, 1), setjmp_res);
        try std.testing.expectEqual(error.UnsupportedHostSignature, traps.pending_trap_error.?);
        traps.pending_trap_error = null;
        try std.testing.expectEqual(@as(u32, 0), Targets.aref_calls);
    }

    // () -> anyref: a heap-reference result is refused the same way.
    {
        traps.pending_trap_error = null;
        const setjmp_res = traps.zygosSetJmp(&traps.active_jmp_buf);
        if (setjmp_res == 0) {
            _ = call_helpers.invokeHostOrStoreFunc(&store, a_aget, store.funcs.items[a_aget], 0, 0, null);
            return error.ExpectedNamedRefusal;
        }
        try std.testing.expectEqual(@as(i32, 1), setjmp_res);
        try std.testing.expectEqual(error.UnsupportedHostSignature, traps.pending_trap_error.?);
        traps.pending_trap_error = null;
        try std.testing.expectEqual(@as(u32, 0), Targets.aget_calls);
    }

    // Control: a funcref through the same poisoned cache is still
    // served by the switch — handle references were not refused.
    {
        const r = call_helpers.invokeHostOrStoreFunc(&store, a_fref, store.funcs.items[a_fref], 5, 0, null);
        try std.testing.expectEqual(@as(i64, 1005), r);
        try std.testing.expectEqual(@as(i64, 5), Targets.fref_seen);
        try std.testing.expectEqual(@as(u32, 1), Targets.fref_calls);
    }

    // The trampoline never served any of these calls.
    try std.testing.expectEqual(hits0, trampolineHits(&store));
}
