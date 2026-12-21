//! host_c_call_aapcs64_test.zig — Directed tests for the AAPCS64
//! marshalling of the plain C host route (src/vm/store/host_c_call.zig).
//!
//! The route serves a plain C host function (raw `c_func`, neither
//! w3c nor FFI) by marshalling the wasm signature into the
//! NativeCallArgs descriptor consumed by the target's traps stub.
//! On x86_64 the marshalling is the SysV/Win64 layout; on aarch64 it
//! is AAPCS64: eight integer registers and eight float registers,
//! the two sequences advancing independently, overflow to the stack
//! in parameter order. The two POSIX layouts differ exactly at the
//! seventh integer argument and at the independence of the two
//! sequences, so the shapes below pin those points — by the
//! arguments the C target actually receives and by the result,
//! never by the result alone.
//!
//! Before this unit the route refused every non-x86_64 target with
//! error.UnsupportedHostSignature, so on aarch64 every test below
//! failed with that named error; the x86_64 run is the control.
//! Targets without a trampoline for the route (Windows ARM64 among
//! them) keep the named refusal and skip here.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const route_supported = builtin.cpu.arch == .x86_64 or
    (builtin.cpu.arch == .aarch64 and builtin.os.tag != .windows);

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

const Targets = struct {
    var wsum9_seen: [9]i64 = @splat(0);
    var wfsum9_seen: [9]f64 = @splat(0);
    var mix_gp_seen: [6]i64 = @splat(0);
    var mix_fp_seen: [5]f64 = @splat(0);
    var gp_spill_stack: i64 = 0;
    var gp_spill_fp: f64 = 0;
    var fp_spill_stack: f64 = 0;
    var fp_spill_gp: i64 = 0;
    var eref_seen: i64 = 0;

    fn reset() void {
        wsum9_seen = @splat(0);
        wfsum9_seen = @splat(0);
        mix_gp_seen = @splat(0);
        mix_fp_seen = @splat(0);
        gp_spill_stack = 0;
        gp_spill_fp = 0;
        fp_spill_stack = 0;
        fp_spill_gp = 0;
        eref_seen = 0;
    }

    fn wsum9(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64, h: i64, i: i64) callconv(.c) i64 {
        wsum9_seen = .{ a, b, c, d, e, f, g, h, i };
        return a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * f + 7 * g + 8 * h + 9 * i;
    }

    fn wfsum9(a: f64, b: f64, c: f64, d: f64, e: f64, f: f64, g: f64, h: f64, i: f64) callconv(.c) f64 {
        wfsum9_seen = .{ a, b, c, d, e, f, g, h, i };
        return a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * f + 7 * g + 8 * h + 9 * i;
    }

    fn mixSeq(a: i64, b: f64, c: i64, d: f64, e: i64, f: f64, g: i64, h: f64, i: i64, j: f64, k: i64) callconv(.c) i64 {
        mix_gp_seen = .{ a, c, e, g, i, k };
        mix_fp_seen = .{ b, d, f, h, j };
        const gp_sum = a + c + e + g + i + k;
        const fp_sum = b + d + f + h + j;
        return gp_sum * 1000 + @as(i64, @intFromFloat(fp_sum));
    }

    fn gpSpill(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64, h: i64, i: i64, x: f64) callconv(.c) f64 {
        _ = .{ a, b, c, d, e, f, g, h };
        gp_spill_stack = i;
        gp_spill_fp = x;
        return x;
    }

    fn fpSpill(a: f64, b: f64, c: f64, d: f64, e: f64, f: f64, g: f64, h: f64, i: f64, x: i64) callconv(.c) i64 {
        _ = .{ a, b, c, d, e, f, g, h };
        fp_spill_stack = i;
        fp_spill_gp = x;
        return x;
    }

    fn f32Add(a: f32, b: f32) callconv(.c) f32 {
        return a + b;
    }

    fn erefEcho(r: i64) callconv(.c) i64 {
        eref_seen = r;
        return r;
    }
};

test "plain C host route: nine integer arguments arrive in order across the stack spill" {
    if (!route_supported) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    Targets.reset();

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const a_wsum9 = try makeCFunc(allocator, &store, &.{ .i64, .i64, .i64, .i64, .i64, .i64, .i64, .i64, .i64 }, &.{.i64}, @ptrCast(&Targets.wsum9));
    const res = try zygos.vm.invokeFunction(allocator, &store, a_wsum9, &.{ .{ .i64 = 10 }, .{ .i64 = 20 }, .{ .i64 = 30 }, .{ .i64 = 40 }, .{ .i64 = 50 }, .{ .i64 = 60 }, .{ .i64 = 70 }, .{ .i64 = 80 }, .{ .i64 = 90 } });
    defer allocator.free(res);
    try std.testing.expectEqual(@as(i64, 2850), res[0].i64);
    try std.testing.expectEqual([9]i64{ 10, 20, 30, 40, 50, 60, 70, 80, 90 }, Targets.wsum9_seen);
}

test "plain C host route: nine float arguments arrive in order across the stack spill" {
    if (!route_supported) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    Targets.reset();

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const a_wfsum9 = try makeCFunc(allocator, &store, &.{ .f64, .f64, .f64, .f64, .f64, .f64, .f64, .f64, .f64 }, &.{.f64}, @ptrCast(&Targets.wfsum9));
    const res = try zygos.vm.invokeFunction(allocator, &store, a_wfsum9, &.{ .{ .f64 = 1 }, .{ .f64 = 2 }, .{ .f64 = 3 }, .{ .f64 = 4 }, .{ .f64 = 5 }, .{ .f64 = 6 }, .{ .f64 = 7 }, .{ .f64 = 8 }, .{ .f64 = 9 } });
    defer allocator.free(res);
    try std.testing.expectEqual(@as(f64, 285), res[0].f64);
    try std.testing.expectEqual([9]f64{ 1, 2, 3, 4, 5, 6, 7, 8, 9 }, Targets.wfsum9_seen);
}

test "plain C host route: integer and float register sequences advance independently" {
    if (!route_supported) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    Targets.reset();

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const a_mix = try makeCFunc(allocator, &store, &.{ .i64, .f64, .i64, .f64, .i64, .f64, .i64, .f64, .i64, .f64, .i64 }, &.{.i64}, @ptrCast(&Targets.mixSeq));
    {
        const res = try zygos.vm.invokeFunction(allocator, &store, a_mix, &.{ .{ .i64 = 11 }, .{ .f64 = 1 }, .{ .i64 = 22 }, .{ .f64 = 2 }, .{ .i64 = 33 }, .{ .f64 = 3 }, .{ .i64 = 44 }, .{ .f64 = 4 }, .{ .i64 = 55 }, .{ .f64 = 5 }, .{ .i64 = 66 } });
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i64, 231015), res[0].i64);
        try std.testing.expectEqual([6]i64{ 11, 22, 33, 44, 55, 66 }, Targets.mix_gp_seen);
        try std.testing.expectEqual([5]f64{ 1, 2, 3, 4, 5 }, Targets.mix_fp_seen);
    }

    // The integer sequence spills while the float sequence still
    // has registers: the float argument rides its own register and
    // the ninth integer arrives from the first stack slot.
    const a_gps = try makeCFunc(allocator, &store, &.{ .i64, .i64, .i64, .i64, .i64, .i64, .i64, .i64, .i64, .f64 }, &.{.f64}, @ptrCast(&Targets.gpSpill));
    {
        const res = try zygos.vm.invokeFunction(allocator, &store, a_gps, &.{ .{ .i64 = 1 }, .{ .i64 = 2 }, .{ .i64 = 3 }, .{ .i64 = 4 }, .{ .i64 = 5 }, .{ .i64 = 6 }, .{ .i64 = 7 }, .{ .i64 = 8 }, .{ .i64 = 9 }, .{ .f64 = 7.5 } });
        defer allocator.free(res);
        try std.testing.expectEqual(@as(f64, 7.5), res[0].f64);
        try std.testing.expectEqual(@as(i64, 9), Targets.gp_spill_stack);
        try std.testing.expectEqual(@as(f64, 7.5), Targets.gp_spill_fp);
    }

    // The mirror image: the float sequence spills, the integer
    // argument still rides the first integer register.
    const a_fps = try makeCFunc(allocator, &store, &.{ .f64, .f64, .f64, .f64, .f64, .f64, .f64, .f64, .f64, .i64 }, &.{.i64}, @ptrCast(&Targets.fpSpill));
    {
        const res = try zygos.vm.invokeFunction(allocator, &store, a_fps, &.{ .{ .f64 = 1 }, .{ .f64 = 2 }, .{ .f64 = 3 }, .{ .f64 = 4 }, .{ .f64 = 5 }, .{ .f64 = 6 }, .{ .f64 = 7 }, .{ .f64 = 8 }, .{ .f64 = 9 }, .{ .i64 = 4242 } });
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i64, 4242), res[0].i64);
        try std.testing.expectEqual(@as(f64, 9), Targets.fp_spill_stack);
        try std.testing.expectEqual(@as(i64, 4242), Targets.fp_spill_gp);
    }
}

test "plain C host route: f32 and externref travel the same descriptor" {
    if (!route_supported) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    Targets.reset();

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const a_f32 = try makeCFunc(allocator, &store, &.{ .f32, .f32 }, &.{.f32}, @ptrCast(&Targets.f32Add));
    {
        const res = try zygos.vm.invokeFunction(allocator, &store, a_f32, &.{ .{ .f32 = 1.5 }, .{ .f32 = 2.25 } });
        defer allocator.free(res);
        try std.testing.expectEqual(@as(f32, 3.75), res[0].f32);
    }

    const a_eref = try makeCFunc(allocator, &store, &.{.externref}, &.{.externref}, @ptrCast(&Targets.erefEcho));
    {
        const res = try zygos.vm.invokeFunction(allocator, &store, a_eref, &.{.{ .externref = 42 }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(?u32, 42), res[0].externref);
        try std.testing.expectEqual(@as(i64, 42), Targets.eref_seen);
    }
    {
        const res = try zygos.vm.invokeFunction(allocator, &store, a_eref, &.{.{ .externref = null }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(?u32, null), res[0].externref);
        try std.testing.expectEqual(@as(i64, -1), Targets.eref_seen);
    }
}
