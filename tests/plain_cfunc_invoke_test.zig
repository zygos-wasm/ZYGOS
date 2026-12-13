//! plain_cfunc_invoke_test.zig — Regression tests for the plain c_func
//! wrong-convention defect in invokeInner (346d study, sections 3 and
//! 7.3.2; microfront that preceded the 346d construction).
//!
//! A host function registered with a raw C pointer (c_func) and neither
//! the w3c nor the FFI flag follows the plain C convention: the wasm
//! signature IS the C signature. invokeInner used to route every
//! non-w3c c_func through the FFI branch (zygos_host_fn), calling it as
//! f(store, args, results): outside the JIT hand switch's subclass the
//! function received pointer truncations instead of its arguments and
//! the caller got a pre-filled default result — silently wrong (the
//! study's executed probe on the base: add3(10,20,30) returned 0 with
//! add3_seen = pointer truncations, fadd(1.5,2.5) returned 0.0 with
//! garbage in the xmm registers). These tests pin the fix on every
//! route that reaches invokeInner — the JIT slow-path fallback, the
//! plain interpreter invoke, and a direct invokeFunction — and pin the
//! named refusal (error.UnsupportedHostSignature, target never called)
//! for the signatures the generic route does not cover. The true FFI
//! route is pinned as an untouched control.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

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
    fn dummy(userdata: ?*anyopaque, alloc: std.mem.Allocator, s: *zygos.Store, args: []const zygos.Value, results: []zygos.Value) zygos.errors.WasmError!void {
        _ = userdata;
        _ = alloc;
        _ = s;
        _ = args;
        _ = results;
        return error.UnreachableInstruction;
    }
};

// Same module as the study probe (corpus estudo-346d, generated with
// independent decode-back): types (i32,i32,i32)->i32, (f64,f64)->f64,
// (i32,i32)->i32; imports env.add3/env.fadd/env.add2; exports run3
// (func 3), runf (func 4), run2 (func 5).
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

const Harness = struct {
    mod: zygos.Module,
    store: zygos.Store,
    linker: zygos.Linker,
    inst: *zygos.Instance,

    fn init(allocator: std.mem.Allocator) !Harness {
        var h: Harness = undefined;
        h.mod = try zygos.parseAndValidate(allocator, &probe_wasm);
        errdefer h.mod.deinit();
        h.store = zygos.Store.init(allocator);
        errdefer h.store.deinit();
        h.linker = zygos.Linker.init(allocator);
        errdefer h.linker.deinit();

        const ft3 = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} });
        defer allocator.free(ft3.params);
        defer allocator.free(ft3.results);
        const ftf = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{ .f64, .f64 }, .results = &.{.f64} });
        defer allocator.free(ftf.params);
        defer allocator.free(ftf.results);
        const ft2 = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} });
        defer allocator.free(ft2.params);
        defer allocator.free(ft2.results);

        const a3 = try zygos.vm.createHostFunction(allocator, &h.store, ft3, Probe.dummy, null);
        h.store.funcs.items[a3].host.c_func = @ptrCast(&Probe.add3);
        const af = try zygos.vm.createHostFunction(allocator, &h.store, ftf, Probe.dummy, null);
        h.store.funcs.items[af].host.c_func = @ptrCast(&Probe.fadd);
        const a2 = try zygos.vm.createHostFunction(allocator, &h.store, ft2, Probe.dummy, null);
        h.store.funcs.items[a2].host.c_func = @ptrCast(&Probe.add2);

        try h.linker.define("env", "add3", .{ .func = a3 });
        try h.linker.define("env", "fadd", .{ .func = af });
        try h.linker.define("env", "add2", .{ .func = a2 });

        h.inst = try zygos.instantiate(allocator, &h.store, &h.mod, &h.linker);
        h.store.active_instance = h.inst;
        return h;
    }

    fn deinit(self: *Harness) void {
        self.inst.deinit();
        self.linker.deinit();
        self.store.deinit();
        self.mod.deinit();
    }
};

fn expectProbeResults() !void {
    try std.testing.expectEqual(@as(u32, 1), Probe.add2_calls);
    try std.testing.expectEqual(@as(u32, 1), Probe.add3_calls);
    try std.testing.expectEqual([3]i32{ 10, 20, 30 }, Probe.add3_seen);
    try std.testing.expectEqual(@as(u32, 1), Probe.fadd_calls);
    try std.testing.expectEqual([2]f64{ 1.5, 2.5 }, Probe.fadd_seen);
}

test "plain c_func beyond the hand switch: JIT slow-path route (346d study probe, asserted)" {
    if (!zygos.jit.has_native_jit or builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    Probe.reset();

    var h = try Harness.init(allocator);
    defer h.deinit();

    const disp = try zygos.jit.compileModuleJit(allocator, &h.mod, false);
    disp.attachToStore(&h.store);
    defer disp.detachFromStore(&h.store);

    // Control: add2 (i32,i32)->i32 is inside the JIT hand switch.
    var args2 = [_]i64{ 10, 20 };
    try std.testing.expectEqual(@as(i64, 30), try disp.invoke(&h.store, 5, &args2));

    // add3 (3 params) falls out of the switch into invokeInner.
    var args3 = [_]i64{ 10, 20, 30 };
    try std.testing.expectEqual(@as(i64, 60), try disp.invoke(&h.store, 3, &args3));

    // fadd (float params/result) falls out of the switch into invokeInner.
    var argsf = [_]i64{ @bitCast(@as(f64, 1.5)), @bitCast(@as(f64, 2.5)) };
    const rf = try disp.invoke(&h.store, 4, &argsf);
    try std.testing.expectEqual(@as(f64, 4.0), @as(f64, @bitCast(rf)));

    try expectProbeResults();
}

test "plain c_func beyond the hand switch: interpreter invoke route" {
    if (builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    Probe.reset();

    var h = try Harness.init(allocator);
    defer h.deinit();

    // No JIT at all: interpreted wrappers call the imports through
    // invokeFunction -> invokeInner. On the base even the add2 control
    // was wrong on this route (there is no hand switch here).
    const r2 = try h.inst.invokeFunctionName(allocator, &h.store, "run2", &.{ .{ .i32 = 10 }, .{ .i32 = 20 } });
    defer allocator.free(r2);
    try std.testing.expectEqual(@as(i32, 30), r2[0].i32);

    const r3 = try h.inst.invokeFunctionName(allocator, &h.store, "run3", &.{ .{ .i32 = 10 }, .{ .i32 = 20 }, .{ .i32 = 30 } });
    defer allocator.free(r3);
    try std.testing.expectEqual(@as(i32, 60), r3[0].i32);

    const rf = try h.inst.invokeFunctionName(allocator, &h.store, "runf", &.{ .{ .f64 = 1.5 }, .{ .f64 = 2.5 } });
    defer allocator.free(rf);
    try std.testing.expectEqual(@as(f64, 4.0), rf[0].f64);

    try expectProbeResults();
}

const DirectProbe = struct {
    var sum6_calls: u32 = 0;
    var sum6_seen: [6]i64 = .{ 0, 0, 0, 0, 0, 0 };
    var mix_calls: u32 = 0;
    var mix_seen: [4]u64 = .{ 0, 0, 0, 0 };

    fn sum6(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64) callconv(.c) i64 {
        sum6_calls += 1;
        sum6_seen = .{ a, b, c, d, e, f };
        return a + b + c + d + e + f;
    }
    fn mix(a: f64, b: i32, c: f64, d: i32) callconv(.c) f64 {
        mix_calls += 1;
        mix_seen = .{ @bitCast(a), @as(u64, @as(u32, @bitCast(b))), @bitCast(c), @as(u64, @as(u32, @bitCast(d))) };
        return a + @as(f64, @floatFromInt(b)) + c + @as(f64, @floatFromInt(d));
    }
};

test "plain c_func: stack arguments and interleaved GP/FP positions via direct invoke" {
    if (builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    // Six i64 params: on Win64 the 5th and 6th travel on the stack; on
    // SysV all six still fit the GP registers. The recorded arguments
    // are the evidence the marshalling placed every slot correctly.
    const ft6 = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{ .i64, .i64, .i64, .i64, .i64, .i64 }, .results = &.{.i64} });
    defer allocator.free(ft6.params);
    defer allocator.free(ft6.results);
    const a6 = try zygos.vm.createHostFunction(allocator, &store, ft6, Probe.dummy, null);
    store.funcs.items[a6].host.c_func = @ptrCast(&DirectProbe.sum6);

    const r6 = try zygos.vm.invokeFunction(allocator, &store, a6, &.{ .{ .i64 = 1 }, .{ .i64 = 2 }, .{ .i64 = 3 }, .{ .i64 = 4 }, .{ .i64 = 5 }, .{ .i64 = 6 } });
    defer allocator.free(r6);
    try std.testing.expectEqual(@as(i64, 21), r6[0].i64);
    try std.testing.expectEqual(@as(u32, 1), DirectProbe.sum6_calls);
    try std.testing.expectEqual([6]i64{ 1, 2, 3, 4, 5, 6 }, DirectProbe.sum6_seen);

    // Interleaved float/integer params: on Win64 the class is chosen by
    // position, on SysV by independent counters — the shape that most
    // separates the two ABIs.
    const ftm = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{ .f64, .i32, .f64, .i32 }, .results = &.{.f64} });
    defer allocator.free(ftm.params);
    defer allocator.free(ftm.results);
    const am = try zygos.vm.createHostFunction(allocator, &store, ftm, Probe.dummy, null);
    store.funcs.items[am].host.c_func = @ptrCast(&DirectProbe.mix);

    const rm = try zygos.vm.invokeFunction(allocator, &store, am, &.{ .{ .f64 = 1.5 }, .{ .i32 = 10 }, .{ .f64 = 2.5 }, .{ .i32 = 20 } });
    defer allocator.free(rm);
    try std.testing.expectEqual(@as(f64, 34.0), rm[0].f64);
    try std.testing.expectEqual(@as(u32, 1), DirectProbe.mix_calls);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 1.5))), DirectProbe.mix_seen[0]);
    try std.testing.expectEqual(@as(u64, 10), DirectProbe.mix_seen[1]);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 2.5))), DirectProbe.mix_seen[2]);
    try std.testing.expectEqual(@as(u64, 20), DirectProbe.mix_seen[3]);
}

const TrapProbe = struct {
    var calls: u32 = 0;
    fn target() callconv(.c) void {
        calls += 1;
    }
};

test "plain c_func outside the scalar class: named refusal, target never called" {
    const allocator = std.testing.allocator;

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    // v128 parameter.
    const ftv = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{.v128}, .results = &.{.i32} });
    defer allocator.free(ftv.params);
    defer allocator.free(ftv.results);
    const av = try zygos.vm.createHostFunction(allocator, &store, ftv, Probe.dummy, null);
    store.funcs.items[av].host.c_func = @ptrCast(&TrapProbe.target);

    TrapProbe.calls = 0;
    try std.testing.expectError(error.UnsupportedHostSignature, zygos.vm.invokeFunction(allocator, &store, av, &.{.{ .v128 = 7 }}));
    try std.testing.expectEqual(@as(u32, 0), TrapProbe.calls);

    // Heap-reference (anyref) parameter: refused by name on every
    // route. (funcref/externref parameters are inside the served
    // class since the funnel widening — funnel_ref_widening_test
    // pins their service; a heap reference's raw word is a GC heap
    // pointer and stays refused.)
    const ftf = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{.anyref}, .results = &.{.i32} });
    defer allocator.free(ftf.params);
    defer allocator.free(ftf.results);
    const af = try zygos.vm.createHostFunction(allocator, &store, ftf, Probe.dummy, null);
    store.funcs.items[af].host.c_func = @ptrCast(&TrapProbe.target);

    TrapProbe.calls = 0;
    try std.testing.expectError(error.UnsupportedHostSignature, zygos.vm.invokeFunction(allocator, &store, af, &.{.{ .anyref = null }}));
    try std.testing.expectEqual(@as(u32, 0), TrapProbe.calls);

    // Two results: a plain C function cannot return two values.
    const ft2 = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{.i32}, .results = &.{ .i32, .i32 } });
    defer allocator.free(ft2.params);
    defer allocator.free(ft2.results);
    const a2 = try zygos.vm.createHostFunction(allocator, &store, ft2, Probe.dummy, null);
    store.funcs.items[a2].host.c_func = @ptrCast(&TrapProbe.target);

    TrapProbe.calls = 0;
    try std.testing.expectError(error.UnsupportedHostSignature, zygos.vm.invokeFunction(allocator, &store, a2, &.{.{ .i32 = 5 }}));
    try std.testing.expectEqual(@as(u32, 0), TrapProbe.calls);
}

const FfiProbe = struct {
    var calls: u32 = 0;
    fn add(store: *zygos.Store, args: [*]const zygos.ffi.zygos_value_ffi, results: [*]zygos.ffi.zygos_value_ffi) callconv(.c) void {
        _ = store;
        calls += 1;
        results[0] = .{ .kind = 0, .val = .{ .i32 = args[0].val.i32 + args[1].val.i32 } };
    }
};

test "FFI-flagged c_func keeps the zygos_host_fn route (control)" {
    const allocator = std.testing.allocator;

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const ft = try zygos.vm.cloneFuncType(allocator, .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} });
    defer allocator.free(ft.params);
    defer allocator.free(ft.results);
    const a = try zygos.vm.createHostFunction(allocator, &store, ft, Probe.dummy, null);
    store.funcs.items[a].host.c_func = @ptrCast(&FfiProbe.add);
    store.funcs.items[a].host.c_func_is_ffi = true;

    FfiProbe.calls = 0;
    const r = try zygos.vm.invokeFunction(allocator, &store, a, &.{ .{ .i32 = 10 }, .{ .i32 = 20 } });
    defer allocator.free(r);
    try std.testing.expectEqual(@as(i32, 30), r[0].i32);
    try std.testing.expectEqual(@as(u32, 1), FfiProbe.calls);
}
