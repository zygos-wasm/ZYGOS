//! Directed tests for the AMX capability guard (T11-GUARDA-AMX,
//! T11-CORRECAO-AMX-2).
//!
//! The first defect: `executeAmxGemm` issued LDTILECFG gated only on
//! the CPUID AMX-TILE bit, before and independently of OS tile state
//! and permission, so on a host whose CPUID advertises AMX while the
//! OS never enabled tile state the process faulted inside the
//! instruction instead of falling back. These tests pin the layered
//! decision: it is a pure function of the detected capability, a
//! simulated "CPU advertises AMX" layer cannot force the hardware path
//! when the real OS layers are absent, and the fallback result is
//! bit-identical whichever simulated layer selected it.
//!
//! The second defect, proven by cycle 90: every announced layer passed
//! and LDTILECFG still raised #GP, because the tile configuration
//! image placed the row counts in the reserved bytes 32-47 and left
//! the architectural rows field (byte 48) zero — an invalid
//! configuration on any host. The layout is pinned below against the
//! architectural format, and the decision gained an execution layer:
//! bits and OS state are claims, and the capability is only usable
//! once the instruction sequence has actually run on the host under
//! the recoverable probe.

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
        .execution_proven = true,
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

    // Announced layers without the execution proof are not usable:
    // that is the cycle-90 arrangement, where every bit and OS layer
    // passed and the instruction still faulted.
    var no_proof = full;
    no_proof.execution_proven = false;
    try std.testing.expect(!no_proof.usable());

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

test "amx guard: tile config image follows the architectural layout" {
    // Intel SDM (LDTILECFG): palette at byte 0, colsb at byte 16, rows
    // at byte 48, reserved regions zero; an invalid configuration
    // faults with #GP. The engine's struct must produce exactly that
    // image — with rows at any other offset the reserved bytes carry
    // the row counts and the architectural rows stay zero.
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(accel.AmxTileConfig));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(accel.AmxTileConfig, "palette_id"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(accel.AmxTileConfig, "colsb"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(accel.AmxTileConfig, "rows"));

    var cfg = accel.AmxTileConfig{};
    cfg.rows[0] = 16;
    cfg.colsb[0] = 64;
    cfg.rows[1] = 16;
    cfg.colsb[1] = 64;
    cfg.rows[2] = 16;
    cfg.colsb[2] = 64;
    const bytes: *const [64]u8 = @ptrCast(&cfg);
    try std.testing.expectEqual(@as(u8, 1), bytes[0]);
    for (bytes[2..16]) |b| try std.testing.expectEqual(@as(u8, 0), b);
    for (0..3) |t| {
        try std.testing.expectEqual(@as(u8, 64), bytes[16 + 2 * t]);
        try std.testing.expectEqual(@as(u8, 0), bytes[17 + 2 * t]);
        try std.testing.expectEqual(@as(u8, 16), bytes[48 + t]);
    }
    for (bytes[32..48]) |b| try std.testing.expectEqual(@as(u8, 0), b);
    for (bytes[51..64]) |b| try std.testing.expectEqual(@as(u8, 0), b);

    // The probe loads the same image the engine loads.
    try std.testing.expectEqualSlices(u8, bytes, &cap_mod.probeTileConfig());
}

test "amx guard: execution probe verdict is stable and consistent" {
    const first = cap_mod.probeExecution();
    const second = cap_mod.probeExecution();
    try std.testing.expectEqual(first, second);
    // Without the CPUID AMX-TILE bit the sequence cannot execute on
    // any host; the probe must report false — and the process must be
    // alive to say so, which is the recovery proof on a host whose
    // execution faults.
    if (!cap_mod.detectCpuFeatures().tile) try std.testing.expect(!first);
    // Detection may only claim the proof the probe itself produced.
    const detected = cap_mod.detect();
    if (detected.execution_proven) try std.testing.expect(first);
    try std.testing.expectEqual(detected.usable(), Engine.hardwarePathUsable());
}

test "amx guard: announced layers without the execution proof run the fallback" {
    // On a host where AMX is genuinely usable the arrangement cannot
    // be simulated (detection would complete the proof); there the
    // fallback claim is vacuous and the test skips.
    if (Engine.hardwarePathUsable()) return error.SkipZigTest;

    // The cycle-90 arrangement at the decision level: every announced
    // layer true, execution unproven. The GEMM must fall back without
    // issuing an AMX instruction — on a host that cannot execute them,
    // taking the hardware path here is the crash itself.
    const cap = Capability{
        .cpu = .{ .tile = true, .bf16 = true, .int8 = true },
        .tile_state_enabled = true,
        .os_permission = true,
        .execution_proven = false,
    };
    try std.testing.expect(!cap.usable());

    const m = 20;
    const n = 11;
    const k = 33;
    var a: [m * k]f32 = undefined;
    var b: [k * n]f32 = undefined;
    for (&a, 0..) |*v, i| v.* = @sin(@as(f32, @floatFromInt(i)) * 0.21) * 3.0;
    for (&b, 0..) |*v, i| v.* = @cos(@as(f32, @floatFromInt(i)) * 0.47) * 0.5;

    var via_unproven: [m * n]f32 = @splat(0);
    Engine.executeAmxGemmWithCapability(cap, m, n, k, &a, &b, &via_unproven, null);

    var via_absent: [m * n]f32 = @splat(0);
    Engine.executeAmxGemmWithCapability(.{}, m, n, k, &a, &b, &via_absent, null);
    try std.testing.expectEqualSlices(f32, &via_absent, &via_unproven);
}
