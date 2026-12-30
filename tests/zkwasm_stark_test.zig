const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const zk = zygos.zk;
const zk_bridge = zygos.zk_bridge;
const goldilocks = zk.goldilocks;

const Fp = zk.Fp;
const Fp2 = zk.Fp2;
const PreparedProgram = zk.PreparedProgram;
const LookupTableData = zk.LookupTableData;
const MultiChipTrace = zk.MultiChipTrace;
const StarkProof = zk.StarkProof;
const ZkWasmProver = zk.ZkWasmProver;
const ZkWasmVerifier = zk.ZkWasmVerifier;
const AsyncProverJob = zk.AsyncProverJob;
const fx = @import("zkwasm_stark_fixtures.zig");
const fib_wasm = fx.fib_wasm;
const mem_arith_wasm = fx.mem_arith_wasm;
const arith64_wasm = fx.arith64_wasm;
const call_return_wasm = fx.call_return_wasm;
const ext_ops_wasm = fx.ext_ops_wasm;
const lt_s_wasm = fx.lt_s_wasm;
const store_load_wasm = fx.store_load_wasm;
const data_seg_wasm = fx.data_seg_wasm;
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

test "1. Goldilocks field arithmetic, Fp2 extension, NTT/INTT, and structural succinctness" {
    const alloc = std.testing.allocator;
    const a = Fp.init(1234567890123);
    const b = Fp.init(9876543210987);
    try std.testing.expect(a.mul(a.inv()).eql(Fp.ONE));
    try std.testing.expect(a.add(b).sub(b).eql(a));

    const ext_a = Fp2.init(Fp.init(17), Fp.init(42));
    const ext_b = Fp2.init(Fp.init(99), Fp.init(7));
    try std.testing.expect(ext_a.mul(ext_a.inv()).eql(Fp2.ONE));
    try std.testing.expect(ext_a.add(ext_b).sub(ext_b).eql(ext_a));

    var lkp = try LookupTableData.build(alloc);
    defer lkp.deinit(alloc);
    var lkp2 = try LookupTableData.build(alloc);
    defer lkp2.deinit(alloc);
    try std.testing.expectEqualSlices(u8, &lkp.root, &lkp2.root);

    // Ensure zero O(T) linear sidecar fields exist on StarkProof.
    comptime {
        std.debug.assert(!@hasField(StarkProof, "wasm_bytes"));
        std.debug.assert(!@hasField(StarkProof, "rom_entries"));
        std.debug.assert(!@hasField(StarkProof, "mem_entries"));
        std.debug.assert(!@hasField(StarkProof, "step_witness"));
    }
}

test "2. Wasm modules with fib, memory, call/return, and 64-bit arithmetic produce verified proofs" {
    const alloc = std.testing.allocator;
    var lkp = try LookupTableData.build(alloc);
    defer lkp.deinit(alloc);

    const cases = [_]struct { wasm: []const u8, exp: []const u8, args: []const i64, out: i64 }{
        .{ .wasm = &fib_wasm, .exp = "fib", .args = &.{10}, .out = 55 },
        .{ .wasm = &mem_arith_wasm, .exp = "compute", .args = &.{ 12, 7 }, .out = 89 },
        .{ .wasm = &arith64_wasm, .exp = "arith64", .args = &.{ 10, 4 }, .out = 45 },
        .{ .wasm = &call_return_wasm, .exp = "compute", .args = &.{10}, .out = 37 },
    };
    for (cases) |tc| {
        var prog = try PreparedProgram.compile(alloc, tc.wasm);
        defer prog.deinit();
        var proof = try ZkWasmProver.provePrepared(alloc, &prog, &lkp, tc.exp, tc.args);
        defer proof.deinit(alloc);
        try std.testing.expectEqual(tc.out, proof.public_output);
        try std.testing.expect(try ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &lkp, tc.exp, tc.args, tc.out));
    }
}

test "3. End-to-End O(log^2 T) scaling: sublinear proof size and verifier faster than prover" {
    const alloc = std.testing.allocator;
    var prog = try PreparedProgram.compile(alloc, &fib_wasm);
    defer prog.deinit();
    var lkp = try LookupTableData.build(alloc);
    defer lkp.deinit(alloc);

    // Phase timings print as each phase completes, so a timeout leaves the
    // finished phases and their cost in the log instead of a bare overrun.
    const exp_10 = fibExpectedMod32(10);
    const t_prove_10 = getTimestampNs();
    var proof_10 = try ZkWasmProver.provePrepared(alloc, &prog, &lkp, "fib", &.{10});
    defer proof_10.deinit(alloc);
    std.debug.print("[zkwasm-test] phase prove fib(10) completed in {d} ms\n", .{(getTimestampNs() -| t_prove_10) / 1_000_000});
    try std.testing.expectEqual(exp_10, proof_10.public_output);
    const sz_10 = proof_10.serializedSize();
    try std.testing.expect(sz_10 > 0);
    try std.testing.expect(sz_10 < 250 * 1024);
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &proof_10, &prog.vk, &lkp, "fib", &.{10}, exp_10));

    // Debug mode proves a mid-sized trace (N >= 4096) to stay far below the CI timeout under load;
    // optimized builds keep the full fib(1000) trace (N >= 16384).
    const large_n: i64 = if (builtin.mode == .debug) 260 else 1000;
    const min_large_domain: usize = if (builtin.mode == .debug) 4096 else 16384;
    const exp_large = fibExpectedMod32(@intCast(large_n));
    const t_prove_large = getTimestampNs();
    var proof_large = try ZkWasmProver.provePrepared(alloc, &prog, &lkp, "fib", &.{large_n});
    defer proof_large.deinit(alloc);
    const prove_large_ns = getTimestampNs() -| t_prove_large;
    std.debug.print("[zkwasm-test] phase prove fib({d}) completed in {d} ms\n", .{ large_n, prove_large_ns / 1_000_000 });
    try std.testing.expect(proof_large.exec_domain_len >= min_large_domain);
    try std.testing.expectEqual(exp_large, proof_large.public_output);

    const sz_large = proof_large.serializedSize();
    try std.testing.expect(sz_large > 0);
    try std.testing.expect(sz_large < 250 * 1024);

    // Sublinear O(log^2 T) proof-size scaling check: growth must stay below 1/4 of linear trace growth.
    const domain_ratio = proof_large.exec_domain_len / proof_10.exec_domain_len;
    try std.testing.expect(domain_ratio >= 16);
    try std.testing.expect(sz_large * 4 < sz_10 * domain_ratio);

    // Warm up then time preprocessed verification relative to the same-run prover cost.
    const t_verify = getTimestampNs();
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &proof_large, &prog.vk, &lkp, "fib", &.{large_n}, exp_large));
    var verify_samples: [5]u64 = undefined;
    for (&verify_samples) |*sample| {
        const t0 = getTimestampNs();
        try std.testing.expect(try ZkWasmVerifier.verify(alloc, &proof_large, &prog.vk, &lkp, "fib", &.{large_n}, exp_large));
        sample.* = getTimestampNs() -| t0;
    }
    std.sort.insertion(u64, &verify_samples, {}, std.sort.asc(u64));
    const verify_med_ns = verify_samples[verify_samples.len / 2];
    std.debug.print("[zkwasm-test] phase verify completed in {d} ms\n", .{(getTimestampNs() -| t_verify) / 1_000_000});
    std.debug.print("\n[zkwasm-test] fib(10) domain={d} size={d} B | fib({d}) domain={d} size={d} B ratio={d}x prove_ms={d} verify_med_us={d}\n", .{
        proof_10.exec_domain_len,
        sz_10,
        large_n,
        proof_large.exec_domain_len,
        sz_large,
        domain_ratio,
        prove_large_ns / 1_000_000,
        verify_med_ns / 1000,
    });
    try std.testing.expect(verify_med_ns < prove_large_ns);
}

test "4. Cryptographic soundness: corrupting commitments, FRI, OOD, args, or export fails" {
    const alloc = std.testing.allocator;
    var prog = try PreparedProgram.compile(alloc, &mem_arith_wasm);
    defer prog.deinit();
    var lkp = try LookupTableData.build(alloc);
    defer lkp.deinit(alloc);

    var proof = try ZkWasmProver.provePrepared(alloc, &prog, &lkp, "compute", &.{ 12, 7 });
    defer proof.deinit(alloc);
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &lkp, "compute", &.{ 12, 7 }, 89));

    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &lkp, "compute", &.{ 12, 7 }, 90));
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &lkp, "compute", &.{ 13, 7 }, 89));
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &lkp, "wrong", &.{ 12, 7 }, 89));

    var bad_vk = prog.vk;
    bad_vk.vk_digest[0] ^= 0x01;
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &proof, &bad_vk, &lkp, "compute", &.{ 12, 7 }, 89));

    var bad_lkp = lkp;
    bad_lkp.root[0] ^= 0x01;
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &bad_lkp, "compute", &.{ 12, 7 }, 89));

    if (proof.fri_proof.layer_roots.len > 0) {
        proof.fri_proof.layer_roots[0][0] ^= 0x80;
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &lkp, "compute", &.{ 12, 7 }, 89));
        proof.fri_proof.layer_roots[0][0] ^= 0x80;
    }

    proof.fri_proof.remainder_coeffs[0].c0.val +%= 1;
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &lkp, "compute", &.{ 12, 7 }, 89));
    proof.fri_proof.remainder_coeffs[0].c0.val -%= 1;

    proof.ood.exec_main_curr[0].c0.val +%= 1;
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &lkp, "compute", &.{ 12, 7 }, 89));
    proof.ood.exec_main_curr[0].c0.val -%= 1;

    proof.phase1_open.exec_main.fp_a[0].val +%= 1;
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &lkp, "compute", &.{ 12, 7 }, 89));
    proof.phase1_open.exec_main.fp_a[0].val -%= 1;

    proof.rom_const_open.rows[0].val +%= 1;
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &lkp, "compute", &.{ 12, 7 }, 89));
    proof.rom_const_open.rows[0].val -%= 1;

    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &lkp, "compute", &.{ 12, 7 }, 89));
}

test "5. Asynchronous STARK proof generation via AsyncProverJob" {
    const alloc = std.testing.allocator;
    const job1 = try AsyncProverJob.spawn(alloc, &arith64_wasm, "arith64", &.{ 123, 21 });
    defer job1.destroy();
    const job2 = try AsyncProverJob.spawn(alloc, &fib_wasm, "fib", &.{9});
    defer job2.destroy();

    var p1 = try job1.waitAndTakeProof();
    defer p1.deinit(alloc);
    var p2 = try job2.waitAndTakeProof();
    defer p2.deinit(alloc);

    try std.testing.expectEqual(@as(i64, 2701), p1.public_output);
    try std.testing.expectEqual(@as(i64, 34), p2.public_output);
    try std.testing.expect(try ZkWasmVerifier.verifyFromWasmBytes(alloc, &p1, &arith64_wasm, "arith64", &.{ 123, 21 }, 2701));
    try std.testing.expect(try ZkWasmVerifier.verifyFromWasmBytes(alloc, &p2, &fib_wasm, "fib", &.{9}, 34));
}

test "6. Extended Wasm opcodes, data segments, and forged-witness rejection" {
    const alloc = std.testing.allocator;
    var lkp = try LookupTableData.build(alloc);
    defer lkp.deinit(alloc);

    // 6a. Extended opcodes: globals, bitwise, div/rem_u, select, i64 mem
    {
        var prog = try PreparedProgram.compile(alloc, &ext_ops_wasm);
        defer prog.deinit();
        var proof = try ZkWasmProver.provePrepared(alloc, &prog, &lkp, "ext_ops", &.{ 42, 5 });
        defer proof.deinit(alloc);
        try std.testing.expectEqual(@as(i64, 1004), proof.public_output);
        try std.testing.expect(try ZkWasmVerifier.verify(alloc, &proof, &prog.vk, &lkp, "ext_ops", &.{ 42, 5 }, 1004));
    }

    // 6b. Active data section + forged load rejection
    {
        var prog = try PreparedProgram.compile(alloc, &data_seg_wasm);
        defer prog.deinit();
        var ok = try ZkWasmProver.provePrepared(alloc, &prog, &lkp, "read_data", &.{});
        defer ok.deinit(alloc);
        try std.testing.expectEqual(@as(i64, 77), ok.public_output);
        try std.testing.expect(try ZkWasmVerifier.verify(alloc, &ok, &prog.vk, &lkp, "read_data", &.{}, 77));

        var exec = try zk.wasm_trace_vm.TraceVm.executeExport(alloc, &prog, "read_data", &.{});
        defer exec.deinit();
        var tr = try MultiChipTrace.build(alloc, &prog, &exec);
        defer tr.deinit();
        tr.exec_cols[zk.trace_schema.CpuCol.OUT0][tr.exec_domain_len - 1] = Fp.init(88);
        var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &prog, &lkp, &tr, "read_data", &.{}, 88);
        defer forged.deinit(alloc);
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &prog.vk, &lkp, "read_data", &.{}, 88));
    }

    // 6c. Comparison and RAW memory witness tampering
    {
        var prog = try PreparedProgram.compile(alloc, &lt_s_wasm);
        defer prog.deinit();
        var exec = try zk.wasm_trace_vm.TraceVm.executeExport(alloc, &prog, "lt_s", &.{ -5, 3 });
        defer exec.deinit();
        var tr = try MultiChipTrace.build(alloc, &prog, &exec);
        defer tr.deinit();
        tr.exec_cols[zk.trace_schema.CpuCol.DST0][1].val +%= 1;
        var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &prog, &lkp, &tr, "lt_s", &.{ -5, 3 }, 1);
        defer forged.deinit(alloc);
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &prog.vk, &lkp, "lt_s", &.{ -5, 3 }, 1));
    }
    {
        var prog = try PreparedProgram.compile(alloc, &store_load_wasm);
        defer prog.deinit();
        var exec = try zk.wasm_trace_vm.TraceVm.executeExport(alloc, &prog, "sl", &.{36});
        defer exec.deinit();
        var tr = try MultiChipTrace.build(alloc, &prog, &exec);
        defer tr.deinit();
        tr.exec_cols[zk.trace_schema.CpuCol.DST0][tr.exec_domain_len - 1] = Fp.init(999);
        tr.exec_cols[zk.trace_schema.CpuCol.OUT0][tr.exec_domain_len - 1] = Fp.init(999);
        var forged = try ZkWasmProver.proveTraceUnchecked(alloc, &prog, &lkp, &tr, "sl", &.{36}, 999);
        defer forged.deinit(alloc);
        try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged, &prog.vk, &lkp, "sl", &.{36}, 999));
    }
}

test "7. Runtime bridge E2E: ZYGOS VM Interpreter and JIT Dispatcher execution with STARK verification" {
    const alloc = std.testing.allocator;
    var prog = try PreparedProgram.compile(alloc, &fib_wasm);
    defer prog.deinit();
    var lkp = try LookupTableData.build(alloc);
    defer lkp.deinit(alloc);

    var vm_res = try zk_bridge.proveVmExecution(alloc, &fib_wasm, "fib", &.{10});
    defer vm_res.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 55), vm_res.output);
    try std.testing.expect(vm_res.proof.serializedSize() < 250 * 1024);
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &vm_res.proof, &prog.vk, &lkp, "fib", &.{10}, 55));

    var jit_res = try zk_bridge.proveJitExecution(alloc, &fib_wasm, "fib", &.{10});
    defer jit_res.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 55), jit_res.output);
    try std.testing.expect(jit_res.proof.serializedSize() < 250 * 1024);
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &jit_res.proof, &prog.vk, &lkp, "fib", &.{10}, 55));

    var pvm_res = try zk_bridge.provePreparedVmExecution(alloc, &fib_wasm, &prog, &lkp, "fib", &.{10});
    defer pvm_res.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 55), pvm_res.output);
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &pvm_res.proof, &prog.vk, &lkp, "fib", &.{10}, 55));

    var pjit_res = try zk_bridge.provePreparedJitExecution(alloc, &fib_wasm, &prog, &lkp, "fib", &.{10});
    defer pjit_res.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 55), pjit_res.output);
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &pjit_res.proof, &prog.vk, &lkp, "fib", &.{10}, 55));
}

test "8. Expanded Wasm E2E: call_indirect, sub-word mem (all 15 ops), sign-ext, select_t, and global.get init" {
    const alloc = std.testing.allocator;
    var prog = try PreparedProgram.compile(alloc, &fx.expanded_wasm);
    defer prog.deinit();
    var lkp = try LookupTableData.build(alloc);
    defer lkp.deinit(alloc);

    var r0 = try zk_bridge.provePreparedVmExecution(alloc, &fx.expanded_wasm, &prog, &lkp, "eval", &.{ 0, -10 });
    defer r0.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 130508), r0.output);
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &r0.proof, &prog.vk, &lkp, "eval", &.{ 0, -10 }, 130508));

    var r1 = try zk_bridge.provePreparedJitExecution(alloc, &fx.expanded_wasm, &prog, &lkp, "eval", &.{ 1, -10 });
    defer r1.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 64736), r1.output);
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &r1.proof, &prog.vk, &lkp, "eval", &.{ 1, -10 }, 64736));

    // Verify ProgramVk mismatch rejection on mismatched wasm_bytes.
    try std.testing.expectError(error.ProgramVkMismatch, zk_bridge.provePreparedVmExecution(alloc, &fib_wasm, &prog, &lkp, "fib", &.{5}));
    try std.testing.expectError(error.ProgramVkMismatch, zk_bridge.provePreparedJitExecution(alloc, &fib_wasm, &prog, &lkp, "fib", &.{5}));
}

test "9. Sparse/multi-sig call_indirect, Element mode 4, page boundary 0xFFFF, select_t i64, and PreparedRuntimeBridge" {
    const alloc = std.testing.allocator;
    var bridge = try zk_bridge.PreparedRuntimeBridge.init(alloc, &fx.edge_wasm);
    defer bridge.deinit();
    try std.testing.expectEqual(@as(?u32, null), bridge.prog.table_elems[0]);

    var p_vm = try bridge.proveVm("run_edge", &.{ 1, 254 });
    defer p_vm.deinit(alloc);
    try std.testing.expectEqual(@as(i64, -392), p_vm.output);
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &p_vm.proof, &bridge.prog.vk, &bridge.lookup_data, "run_edge", &.{ 1, 254 }, -392));

    var p_jit = try bridge.proveJit("run_edge", &.{ 0, 254 });
    defer p_jit.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 55), p_jit.output);
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &p_jit.proof, &bridge.prog.vk, &bridge.lookup_data, "run_edge", &.{ 0, 254 }, 55));
}

test "10. SHA-256 bitmix kernel E2E (bulk-memory, DataCount, rotl/rotr, clz/ctz/popcnt) via VM+JIT + validator rejection" {
    const alloc = std.testing.allocator;

    const shaOracle = struct {
        fn eval(x: u32, y_in: u64) i64 {
            const w: u32 = 0x096A096A ^ x;
            const big0 = std.math.rotr(u32, w, 2) ^ std.math.rotr(u32, w, 13) ^ std.math.rotr(u32, w, 22);
            const sml0 = std.math.rotr(u32, w, 7) ^ std.math.rotr(u32, w, 18) ^ (w >> 3);
            const h: u32 = std.math.rotl(u32, big0 +% sml0, 5);
            const bc32: u64 = @as(u64, @clz(h)) + @as(u64, @ctz(h)) + @as(u64, @popCount(h));
            const s64: u64 = std.math.rotr(u64, y_in, 14) ^ std.math.rotr(u64, y_in, 18) ^ std.math.rotr(u64, y_in, 41) ^ std.math.rotl(u64, y_in, 11);
            const bc64: u64 = @as(u64, @clz(s64)) + @as(u64, @ctz(s64)) + @as(u64, @popCount(s64));
            const res: u64 = (bc32 +% bc64) +% (s64 ^ (@as(u64, h) << 16));
            return @bitCast(res);
        }
    }.eval;

    var bridge = try zk_bridge.PreparedRuntimeBridge.init(alloc, &fx.sha_wasm);
    defer bridge.deinit();

    const x1: u32 = 0x1234_5678;
    const y1: u64 = 0xDEAD_BEEF_CAFE_BABE;
    const exp1 = shaOracle(x1, y1);
    var p_vm = try bridge.proveVm("sha_round", &.{ @as(i64, @as(i32, @bitCast(x1))), @bitCast(y1) });
    defer p_vm.deinit(alloc);
    try std.testing.expectEqual(exp1, p_vm.output);
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &p_vm.proof, &bridge.prog.vk, &bridge.lookup_data, "sha_round", &.{ @as(i64, @as(i32, @bitCast(x1))), @bitCast(y1) }, exp1));

    const exp0 = shaOracle(0, 0);
    var p_jit = try bridge.proveJit("sha_round", &.{ 0, 0 });
    defer p_jit.deinit(alloc);
    try std.testing.expectEqual(exp0, p_jit.output);
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &p_jit.proof, &bridge.prog.vk, &bridge.lookup_data, "sha_round", &.{ 0, 0 }, exp0));

    // Direct PreparedProgram.compile validation rejections independent of runtime_bridge.
    const bad_stack = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x06, 0x01, 0x04, 0x00, 0x42, 0x01, 0x0B };
    try std.testing.expectError(error.TypeMismatch, PreparedProgram.compile(alloc, &bad_stack));
    const bad_dc = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x0C, 0x01, 0x01 };
    try std.testing.expectError(error.DataCountMismatch, PreparedProgram.compile(alloc, &bad_dc));
}

test "11. FriConfig high-security parameterization, binary wire serialization, and VM/JIT full-state bridge equivalence" {
    const alloc = std.testing.allocator;

    var prog = try PreparedProgram.compile(alloc, &fib_wasm);
    defer prog.deinit();
    var lkp = try LookupTableData.build(alloc);
    defer lkp.deinit(alloc);

    // 1. ProgramVk binary serialization round-trip and adversarial rejection.
    const vk_wire = try prog.vk.toBytes(alloc);
    defer alloc.free(vk_wire);
    var vk_dec = try zk.ProgramVk.fromBytes(alloc, vk_wire);
    defer vk_dec.deinit(alloc);
    try std.testing.expectEqualSlices(u8, &prog.vk.vk_digest, &vk_dec.vk_digest);
    try std.testing.expect(vk_dec.findExport("fib") != null);

    var bad_vk = try alloc.dupe(u8, vk_wire);
    defer alloc.free(bad_vk);
    bad_vk[10] ^= 0x01;
    try std.testing.expectError(error.InvalidProgramVk, zk.ProgramVk.fromBytes(alloc, bad_vk));
    try std.testing.expectError(error.InvalidWireFormat, zk.ProgramVk.fromBytes(alloc, vk_wire[0 .. vk_wire.len - 1]));

    const trailing_vk = try std.mem.concat(alloc, u8, &.{ vk_wire, &[_]u8{0x00} });
    defer alloc.free(trailing_vk);
    try std.testing.expectError(error.InvalidWireFormat, zk.ProgramVk.fromBytes(alloc, trailing_vk));

    // Crafted export count OOM check
    var oom_vk = try alloc.dupe(u8, vk_wire);
    defer alloc.free(oom_vk);
    std.mem.writeInt(u32, oom_vk[126..130], 0xFFFF_FFFE, .little);
    try std.testing.expectError(error.InvalidWireFormat, zk.ProgramVk.fromBytes(alloc, oom_vk));

    // 2. High-security FriConfig proof generation, strict policy verification, and downgrade rejection.
    const hi_cfg = zk.stark_types.friConfigHighSecurity();
    const std_cfg = zk.stark_types.friConfig();
    var hi_proof = try ZkWasmProver.provePreparedWithConfig(alloc, &prog, &lkp, "fib", &[_]i64{7}, hi_cfg);
    defer hi_proof.deinit(alloc);
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &hi_proof, &vk_dec, &lkp, "fib", &[_]i64{7}, 13));
    try std.testing.expect(try ZkWasmVerifier.verifyWithConfig(alloc, &hi_proof, &vk_dec, &lkp, "fib", &[_]i64{7}, 13, hi_cfg));
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verifyWithConfig(alloc, &hi_proof, &vk_dec, &lkp, "fib", &[_]i64{7}, 13, std_cfg));

    var weak_cfg = std_cfg;
    weak_cfg.num_queries = 4;
    try std.testing.expectError(error.InvalidFriConfig, ZkWasmProver.provePreparedWithConfig(alloc, &prog, &lkp, "fib", &[_]i64{7}, weak_cfg));

    var exec_fib = try zk.wasm_trace_vm.TraceVm.executeExport(alloc, &prog, "fib", &[_]i64{7});
    defer exec_fib.deinit();
    var tr_fib = try MultiChipTrace.build(alloc, &prog, &exec_fib);
    defer tr_fib.deinit();
    var forged_weak = try ZkWasmProver.proveTraceUncheckedWithConfig(alloc, &prog, &lkp, &tr_fib, "fib", &[_]i64{7}, exec_fib.output, weak_cfg);
    defer forged_weak.deinit(alloc);
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(alloc, &forged_weak, &vk_dec, &lkp, "fib", &[_]i64{7}, 13));

    // 3. StarkProof binary wire serialization round-trip and adversarial rejection.
    const proof_wire = try hi_proof.toBytes(alloc);
    defer alloc.free(proof_wire);
    try std.testing.expectEqual(hi_proof.serializedSize(), proof_wire.len);

    var dec_proof = try StarkProof.fromBytes(alloc, proof_wire);
    defer dec_proof.deinit(alloc);
    try std.testing.expect(try ZkWasmVerifier.verifyWithConfig(alloc, &dec_proof, &vk_dec, &lkp, "fib", &[_]i64{7}, 13, hi_cfg));
    try std.testing.expectError(error.InvalidWireFormat, StarkProof.fromBytes(alloc, proof_wire[0 .. proof_wire.len - 1]));

    const trailing_proof = try std.mem.concat(alloc, u8, &.{ proof_wire, &[_]u8{0xAA} });
    defer alloc.free(trailing_proof);
    try std.testing.expectError(error.InvalidWireFormat, StarkProof.fromBytes(alloc, trailing_proof));

    // Inject non-canonical Goldilocks limb (>= MODULUS) into fri_config.domain_offset
    var non_canon_proof = try alloc.dupe(u8, proof_wire);
    defer alloc.free(non_canon_proof);
    std.mem.writeInt(u64, non_canon_proof[127..135], goldilocks.MODULUS, .little);
    try std.testing.expectError(error.InvalidWireFormat, StarkProof.fromBytes(alloc, non_canon_proof));

    // 4. Runtime bridge verifies not only scalar output, but also final linear memory + mutable global state.
    var bridge = try zk_bridge.PreparedRuntimeBridge.init(alloc, &fx.mem_global_wasm);
    defer bridge.deinit();

    var p_vm = try bridge.proveVm("mut", &.{ 12, 100 }); // global = 7, return = 107, 2 pages
    defer p_vm.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 107), p_vm.output);
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &p_vm.proof, &bridge.prog.vk, &bridge.lookup_data, "mut", &.{ 12, 100 }, 107));

    var p_jit = try bridge.proveJit("mut", &.{ 12, 100 });
    defer p_jit.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 107), p_jit.output);
    try std.testing.expect(try ZkWasmVerifier.verify(alloc, &p_jit.proof, &bridge.prog.vk, &bridge.lookup_data, "mut", &.{ 12, 100 }, 107));

    // Wrong memory/global digest triggers StateMismatch even with matching scalar output
    var bad_digest: [32]u8 = @splat(0x5A);
    try std.testing.expectError(
        error.StateMismatch,
        ZkWasmProver.provePreparedCheckingState(alloc, &bridge.prog, &bridge.lookup_data, "mut", &.{ 12, 100 }, std_cfg, 107, 2, bad_digest),
    );
    _ = &bad_digest;
}

test "12. O(sites+|table|) call_indirect, start section E2E, runtime_bridge High-Security, and configurable max_trace_steps" {
    const alloc = std.testing.allocator;

    // 1. O(sites + |table|) call_indirect: 8 call sites x 8 compatible functions must NOT emit 64 ROM rows.
    {
        var mi_prog = try PreparedProgram.compile(alloc, &fx.multi_indirect_wasm);
        defer mi_prog.deinit();
        // 8 sites + 8 table entries would be 64+ extra ROM rows before decoupling; now only 8 0x11 ROM rows exist.
        var rom_0x11_count: usize = 0;
        for (mi_prog.rom_rows) |rr| {
            if (rr[zk.wasm_program_vk.RomCol.SEL].val == 1 and rr[zk.wasm_program_vk.RomCol.OPCODE].val == 0x11) {
                rom_0x11_count += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 8), rom_0x11_count);
        try std.testing.expectEqual(@as(usize, 64), mi_prog.vk.rom_domain_len);

        var lkp = try LookupTableData.build(alloc);
        defer lkp.deinit(alloc);
        // x=10 => sum_{k=1}^8 (10+k) = 80 + 36 = 116
        var mi_proof = try ZkWasmProver.provePrepared(alloc, &mi_prog, &lkp, "call", &.{10});
        defer mi_proof.deinit(alloc);
        try std.testing.expectEqual(@as(i64, 116), mi_proof.public_output);
        try std.testing.expect(try ZkWasmVerifier.verify(alloc, &mi_proof, &mi_prog.vk, &lkp, "call", &.{10}, 116));
    }

    // 2. Start section (sec_id=8): init grows memory, mutates global, writes RAM; export reads all of them across VM+JIT.
    {
        var bridge = try zk_bridge.PreparedRuntimeBridge.init(alloc, &fx.start_wasm);
        defer bridge.deinit();
        const hi_cfg = zk.stark_types.friConfigHighSecurity();

        var p_vm = try bridge.proveVmWithConfig("read", &.{}, hi_cfg);
        defer p_vm.deinit(alloc);
        try std.testing.expectEqual(@as(i64, 84), p_vm.output);
        try std.testing.expect(try ZkWasmVerifier.verifyWithConfig(alloc, &p_vm.proof, &bridge.prog.vk, &bridge.lookup_data, "read", &.{}, 84, hi_cfg));

        var p_jit = try bridge.proveJitWithConfig("read", &.{}, hi_cfg);
        defer p_jit.deinit(alloc);
        try std.testing.expectEqual(@as(i64, 84), p_jit.output);
        try std.testing.expect(try ZkWasmVerifier.verifyWithConfig(alloc, &p_jit.proof, &bridge.prog.vk, &bridge.lookup_data, "read", &.{}, 84, hi_cfg));
    }

    // 3. Configurable max_trace_steps via ProverOptions
    try std.testing.expectError(
        error.TraceLimitExceeded,
        ZkWasmProver.proveModuleExecutionWithOptions(alloc, &fib_wasm, "fib", &.{20}, .{ .max_trace_steps = 10 }),
    );

    // 4. JIT bridge parity: call_indirect with attached store, i32 upper-bit truncation, 5-arg function, and decoder bounds
    {
        var ci_bridge = try zk_bridge.PreparedRuntimeBridge.init(alloc, &fx.multi_indirect_wasm);
        defer ci_bridge.deinit();
        var ci_jit = try ci_bridge.proveJit("call", &.{@as(i64, @bitCast(@as(u64, 0xCAFE_0000_0000_000A)))});
        defer ci_jit.deinit(alloc);
        try std.testing.expectEqual(@as(i64, 116), ci_jit.output);
        try std.testing.expect(try ZkWasmVerifier.verifyFromWasmBytesWithConfig(alloc, &ci_jit.proof, &fx.multi_indirect_wasm, "call", &.{10}, 116, zk.stark_types.friConfig()));

        var p5 = try zk_bridge.proveJitExecutionWithOptions(alloc, &fx.five_arg_wasm, "sum", &.{ 1, 2, 3, 4, 5 }, .{});
        defer p5.deinit(alloc);
        try std.testing.expectEqual(@as(i64, 15), p5.output);
        try std.testing.expectError(error.TypeMismatch, zk_bridge.proveJitExecution(alloc, &fx.five_arg_wasm, "sum", &.{ 1, 2, 3, 4, 5, 6 }));

        // Memory max > 65536 rejected per Wasm32 spec; duplicate non-func export rejected.
        try std.testing.expectError(error.MemoryLimitExceeded, zk.wasm_decoder.ParsedModule.parse(alloc, &fx.bad_mem_wasm));
        try std.testing.expectError(error.DuplicateExport, zk.wasm_decoder.ParsedModule.parse(alloc, &fx.dup_exp_wasm));

        // 13. Transitive direct-call JIT fallback: caller -> mid -> callee (2-arg call_indirect) -> add2
        var fallback_res = try zk_bridge.proveJitExecution(alloc, &fx.transitive_fallback_wasm, "caller", &.{ 19, 23 });
        defer fallback_res.deinit(alloc);
        try std.testing.expectEqual(@as(i64, 42), fallback_res.output);
        try std.testing.expect(try ZkWasmVerifier.verifyFromWasmBytes(alloc, &fallback_res.proof, &fx.transitive_fallback_wasm, "caller", &.{ 19, 23 }, 42));
    }
}
