//! Directed tests for the AMX capability guard (T11-GUARDA-AMX).
//!
//! The defect: `executeAmxGemm` issued LDTILECFG gated only on the
//! CPUID AMX-TILE bit, before and independently of OS tile state and
//! permission, so on a host whose CPUID advertises AMX while the OS
//! never enabled tile state the process faulted inside the instruction
//! instead of falling back. These tests pin the layered decision: it is
//! a pure function of the detected capability, a simulated
//! "CPU advertises AMX" layer cannot force the hardware path when the
//! real OS layers are absent, and the fallback result is bit-identical
//! whichever simulated layer selected it.

const std = @import("std");
const zygos = @import("zygos");
const accel = zygos.wasi_nn_accel;
const cap_mod = accel.amx_capability;
const Engine = accel.IntelAmxEngine;
const Capability = Engine.Capability;

fn naiveGemm(m: usize, n: usize, k: usize, a: []const f32, b: []const f32, bias: ?[]const f32, out: []f32) void {
    for (0..m) |i| {
        for (0..n) |j| {
            var acc: f32 = if (bias) |bs| bs[j] else 0.0;
            for (0..k) |p| acc += a[i * k + p] * b[p * n + j];
            out[i * n + j] = acc;
        }
    }
}

test "amx guard: usable requires every capability layer" {
    const full = Capability{
        .cpu = .{ .tile = true, .bf16 = true, .int8 = true },
        .tile_state_enabled = true,
        .os_permission = true,
    };
    try std.testing.expect(full.usable());

    var no_bf16 = full;
    no_bf16.cpu.bf16 = false;
    try std.testing.expect(!no_bf16.usable());

    var no_tile = full;
    no_tile.cpu.tile = false;
    try std.testing.expect(!no_tile.usable());

    var no_state = full;
    no_state.tile_state_enabled = false;
    try std.testing.expect(!no_state.usable());

    var no_perm = full;
    no_perm.os_permission = false;
    try std.testing.expect(!no_perm.usable());

    // INT8 is not executed by the BF16 GEMM path, so it is not required.
    var no_int8 = full;
    no_int8.cpu.int8 = false;
    try std.testing.expect(no_int8.usable());

    try std.testing.expect(!(Capability{}).usable());
}

test "amx guard: engine gate is the detected capability decision" {
    const detected = cap_mod.detect();
    try std.testing.expectEqual(detected.usable(), Engine.hardwarePathUsable());
    // A CPU layer without AMX-TILE can never be usable.
    if (!detected.cpu.tile) try std.testing.expect(!detected.usable());
    // The raw predicate stays exactly the CPUID-TILE layer.
    try std.testing.expectEqual(detected.cpu.tile, Engine.isAmxSupported());
}

test "amx guard: absent capability runs the fallback and matches the naive result" {
    // Shape crosses tile blocks (16) and the hardware k step (32).
    const m = 17;
    const n = 13;
    const k = 9;
    var a: [m * k]f32 = undefined;
    var b: [k * n]f32 = undefined;
    var bias: [n]f32 = undefined;
    for (&a, 0..) |*v, i| v.* = @sin(@as(f32, @floatFromInt(i)) * 0.37) * 2.0;
    for (&b, 0..) |*v, i| v.* = @cos(@as(f32, @floatFromInt(i)) * 0.53) * 1.5;
    for (&bias, 0..) |*v, i| v.* = @as(f32, @floatFromInt(i)) * 0.25 - 1.0;

    var got: [m * n]f32 = @splat(0);
    Engine.executeAmxGemmWithCapability(.{}, m, n, k, &a, &b, &got, &bias);

    var want: [m * n]f32 = undefined;
    naiveGemm(m, n, k, &a, &b, &bias, &want);
    for (got, want) |g, w| try std.testing.expectApproxEqAbs(w, g, 1e-4);
}

test "amx guard: simulated present CPU is blocked when the OS layers are absent" {
    // On a host where AMX is genuinely usable this arrangement cannot
    // be simulated (the real OS layers would complete the capability);
    // there the fallback claim is vacuous and the test skips.
    if (Engine.hardwarePathUsable()) return error.SkipZigTest;

    const cap = cap_mod.detectWithCpu(.{ .tile = true, .bf16 = true, .int8 = true });
    // The CPU layer lies, the OS layers tell the truth: not usable.
    try std.testing.expect(cap.cpu.tile and cap.cpu.bf16);
    try std.testing.expect(!cap.usable());

    const m = 20;
    const n = 11;
    const k = 33;
    var a: [m * k]f32 = undefined;
    var b: [k * n]f32 = undefined;
    for (&a, 0..) |*v, i| v.* = @sin(@as(f32, @floatFromInt(i)) * 0.21) * 3.0;
    for (&b, 0..) |*v, i| v.* = @cos(@as(f32, @floatFromInt(i)) * 0.47) * 0.5;

    var via_blocked: [m * n]f32 = @splat(0);
    Engine.executeAmxGemmWithCapability(cap, m, n, k, &a, &b, &via_blocked, null);

    // Reaching this line at all is the guard's proof on a machine with
    // no usable AMX: the unguarded entry issued LDTILECFG here and the
    // process died. The result must equal the absent-capability run
    // bit for bit, since both take the same fallback.
    var via_absent: [m * n]f32 = @splat(0);
    Engine.executeAmxGemmWithCapability(.{}, m, n, k, &a, &b, &via_absent, null);
    try std.testing.expectEqualSlices(f32, &via_absent, &via_blocked);
}
