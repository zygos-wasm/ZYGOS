// Proof-size scaling for the zkWASM STARK prover in an optimized
// build. The default test gate builds its test binaries unoptimized,
// where a fib(1000) proof costs tens of seconds and the cost grows
// with the load on the machine, so the heavy case timed out on
// loaded shared runners while the verification-time assertion sat
// disabled in that mode. This file is pinned to ReleaseSafe in
// build/tests.zig: the full scaling case and the verification
// budget live here, and the unoptimized gate binary keeps a smaller
// case of the same shape (tests/zkwasm_stark_test.zig, test 3).
//
// Bench record behind the numbers below (ReleaseSafe; quiet / fully
// loaded): prove fib(1000) 7.0 s / 15.4 s; verify minimum over 5
// runs 2.07 ms / 2.81 ms; serialized sizes 206391 B for fib(10) and
// 245223 B for fib(1000), a growth ratio of 1.19 across a 64x
// longer trace. The 10 ms budget is 3.5x the loaded minimum; a
// verification that stopped being succinct would cost orders of
// magnitude more than the budget, not a few milliseconds over it.
const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const zk = zygos.zk;

const PreparedProgram = zk.PreparedProgram;
const LookupTableData = zk.LookupTableData;
const ZkWasmProver = zk.ZkWasmProver;
const ZkWasmVerifier = zk.ZkWasmVerifier;
const fx = @import("zkwasm_stark_fixtures.zig");
const fib_wasm = fx.fib_wasm;
const fibExpectedMod32 = fx.fibExpectedMod32;

extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceFrequency(lpFrequency: *i64) callconv(.winapi) i32;

fn getTimestampNs() u64 {
    if (comptime builtin.os.tag == .windows) {
        var ticks: i64 = undefined;
        var freq: i64 = undefined;
        _ = QueryPerformanceCounter(&ticks);
        _ = QueryPerformanceFrequency(&freq);
        if (freq == 0) return 0;
        return @intCast(@divTrunc(@as(i128, ticks) * 1_000_000_000, freq));
    } else {
        var ts: std.c.timespec = undefined;
        if (std.c.clock_gettime(std.posix.CLOCK.MONOTONIC, &ts) != 0) return 0;
        const ns: i128 = @as(i128, @intCast(ts.sec)) * 1_000_000_000 + @as(i128, @intCast(ts.nsec));
        return if (ns > 0) @intCast(ns) else 0;
    }
}

test "zkWASM STARK scaling: fib(10) and fib(1000) proof sizes, growth ratio, and verify time" {
    // Registered with an optimize override (ReleaseSafe) in
    // build/tests.zig. A Debug build of this file is outside the
    // registered path; fail loudly instead of running the heavy case
    // unoptimized or skipping it in silence.
    try std.testing.expect(builtin.mode != .debug);

    const alloc = std.testing.allocator;
    var prog = try PreparedProgram.compile(alloc, &fib_wasm);
    defer prog.deinit();
    var lkp = try LookupTableData.build(alloc);
    defer lkp.deinit(alloc);

    // Phase timings print as each phase completes, so a timeout
    // leaves the finished phases and their cost in the log instead
    // of a bare overrun.
    const t_prove_10 = getTimestampNs();
    var proof_10 = try ZkWasmProver.provePrepared(alloc, &prog, &lkp, "fib", &.{10});
    defer proof_10.deinit(alloc);
    std.debug.print("[zkwasm-scaling] phase prove fib(10) completed in {d} ms\n", .{(getTimestampNs() -| t_prove_10) / 1_000_000});
    try std.testing.expectEqual(fibExpectedMod32(10), proof_10.public_output);
    const sz_10 = proof_10.serializedSize();
    try std.testing.expect(sz_10 > 0);
    try std.testing.expect(sz_10 < 250 * 1024);

    // Long trace: fib(1000) takes ~16,000+ execution rows (N >= 16,384).
    const exp_1000 = fibExpectedMod32(1000);
    const t_prove_1k = getTimestampNs();
    var proof_1k = try ZkWasmProver.provePrepared(alloc, &prog, &lkp, "fib", &.{1000});
    defer proof_1k.deinit(alloc);
    std.debug.print("[zkwasm-scaling] phase prove fib(1000) completed in {d} ms\n", .{(getTimestampNs() -| t_prove_1k) / 1_000_000});
    try std.testing.expect(proof_1k.exec_domain_len >= 16384);
    try std.testing.expectEqual(exp_1000, proof_1k.public_output);

    const sz_1k = proof_1k.serializedSize();
    try std.testing.expect(sz_1k > 0);
    try std.testing.expect(sz_1k < 250 * 1024);

    // Growth shape: the trace grows 64x (domain 512 -> 32768) while
    // the proof grows by the measured factor of ~1.19. The bound
    // below (1.5x) leaves room for parameter drift; a per-row linear
    // sidecar breaks it together with the absolute cap (16 B/row at
    // this trace length would add 256 KiB on its own).
    try std.testing.expect(sz_1k * 2 <= sz_10 * 3);

    // Warm up, then time preprocessed verification without
    // re-executing Wasm; the budget is derived in the header.
    const t_verify = getTimestampNs();
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &proof_1k, &prog.vk, &lkp, "fib", &.{1000}, exp_1000));
    var min_ns: u64 = std.math.maxInt(u64);
    for (0..5) |_| {
        const t0 = getTimestampNs();
        try std.testing.expect(try ZkWasmVerifier.verify(alloc, &proof_1k, &prog.vk, &lkp, "fib", &.{1000}, exp_1000));
        const elapsed = getTimestampNs() -| t0;
        if (elapsed < min_ns) min_ns = elapsed;
    }
    std.debug.print("[zkwasm-scaling] phase verify completed in {d} ms\n", .{(getTimestampNs() -| t_verify) / 1_000_000});
    std.debug.print("\n[zkwasm-scaling] fib(1000) domain={d} size={d} B verify_min_us={d}\n", .{
        proof_1k.exec_domain_len,
        sz_1k,
        min_ns / 1000,
    });
    try std.testing.expect(min_ns < 10_000_000);
}
