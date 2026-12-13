const std = @import("std");
const zygos = @import("zygos");
const replay = zygos.debug.replay;
const record_replay = zygos.vm.record_replay;

// Deterministic Replay & Time-Travel Debugging Test Suite

fn runParityModule(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    seed: u64,
    arg_i32: i32,
    arg_f64: f64,
    out_recorder: *replay.TraceReplayRecorder,
    tier: enum { interpreter, baseline_jit, ssa_jit },
) !struct { result_bits: u64, mem_digest: u64 } {
    try out_recorder.setSeed(seed);
    const prng_val = out_recorder.nextPrngU64();
    try out_recorder.recordEvent(.host_input, prng_val ^ @as(u64, @bitCast(@as(i64, arg_i32))));

    var mod = try zygos.parseAndValidate(allocator, wasm_bytes);
    defer mod.deinit();

    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const mem_addr = inst.mem_addrs[0];
    const args = [_]zygos.Value{ .{ .i32 = arg_i32 }, .{ .f64 = arg_f64 } };

    var res_bits: u64 = 0;
    if (tier == .interpreter or !zygos.has_native_jit) {
        const res = try zygos.invoke(allocator, &store, inst.func_addrs[0], &args);
        defer allocator.free(res);
        res_bits = try out_recorder.recordFloatResult64(res[0].f64);
    } else {
        var dispatcher = try zygos.jit.compileModuleJit(allocator, &mod, store.constant_time);
        defer {
            dispatcher.deinit();
            allocator.destroy(dispatcher);
        }
        store.active_instance = inst;
        store.jit_dispatcher = dispatcher;
        defer store.jit_dispatcher = null;

        const func_idx: u32 = 0;
        if (tier == .ssa_jit) {
            try dispatcher.optimizeFunction(&store, func_idx);
        }
        const jit_args = [_]i64{ @as(i64, arg_i32), @bitCast(arg_f64) };
        const raw = try dispatcher.invoke(&store, func_idx, &jit_args);
        const f_res: f64 = @bitCast(raw);
        res_bits = try out_recorder.recordFloatResult64(f_res);
    }

    const mem_digest = try out_recorder.recordExecutionDigest(.wasi_syscall, store.mems.items[mem_addr].data);
    return .{ .result_bits = res_bits, .mem_digest = mem_digest };
}

test "DeterministicReplay: bit-by-bit NaN canonicalization" {
    const raw_bits32: u32 = 0x7F800001;
    const input32: f32 = @bitCast(raw_bits32);
    const result32: f32 = zygos.vm.canonicalizeNaN32(input32);
    const res_bits32: u32 = @bitCast(result32);

    const raw_bits64: u64 = 0x7FF0000000000001;
    const input64: f64 = @bitCast(raw_bits64);
    const result64: f64 = zygos.vm.canonicalizeNaN64(input64);
    const res_bits64: u64 = @bitCast(result64);

    try std.testing.expectEqual(@as(u32, 0x7FC00000), res_bits32);
    try std.testing.expectEqual(@as(u64, 0x7FF8000000000000), res_bits64);

    const neg_nan64: f64 = @bitCast(@as(u64, 0xFFF8000000000042));
    try std.testing.expectEqual(@as(u64, 0x7FF8000000000000), @as(u64, @bitCast(zygos.vm.canonicalizeNaN64(neg_nan64))));
}

test "DeterministicReplay: verify identical trace logs and divergence detection" {
    const allocator = std.testing.allocator;

    var log1 = replay.TraceReplayRecorder.init(allocator);
    defer log1.deinit();

    var log2 = replay.TraceReplayRecorder.init(allocator);
    defer log2.deinit();

    try log1.setSeed(0xDEADBEEF);
    try log2.setSeed(0xDEADBEEF);
    try std.testing.expectEqual(log1.nextPrngU64(), log2.nextPrngU64());

    _ = try log1.recordFloatResult32(@bitCast(@as(u32, 0x7F800001)));
    _ = try log2.recordFloatResult32(@bitCast(@as(u32, 0xFFA00005)));
    try std.testing.expect(log1.verifyReplay(&log2));

    try log2.recordEvent(.host_input, 0x9999);
    const diff = log1.verifyReplayDetailed(&log2);
    try std.testing.expect(!diff.matched);
    try std.testing.expectEqualStrings("event_count_mismatch", diff.reason);
}

test "DeterministicReplay: Interpreter vs Baseline JIT vs SSA JIT trace parity" {
    const allocator = std.testing.allocator;

    // Function (param i32 f64) (result f64):
    //   local.get 0; local.get 0; i32.mul; i32.store offset=0 (addr=0)
    //   local.get 1; f64.sqrt (tests normal floats and negative -> NaN)
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7c, 0x01, 0x7c, // (i32, f64) -> f64
        0x03, 0x02, 0x01, 0x00,
        0x05, 0x03, 0x01, 0x00, 0x01, // 1 page memory
        0x07, 0x0a, 0x01, 0x06, 'r',
        'e',  'p',  'l',  'a',  'y',
        0x00, 0x00, 0x0a, 0x11, 0x01,
        0x0f, 0x00, // body len=15, 0 locals
        0x41, 0x00, // i32.const 0
        0x20, 0x00, // local.get 0
        0x20, 0x00, // local.get 0
        0x6c, // i32.mul
        0x36, 0x02, 0x00, // i32.store align=2 offset=0
        0x20, 0x01, // local.get 1
        0x9f, // f64.sqrt
        0x0b, // end
    };

    const cases = [_]struct { seed: u64, arg_i: i32, arg_f: f64 }{
        .{ .seed = 0x1122334455667788, .arg_i = 17, .arg_f = 625.0 },
        .{ .seed = 0x99AABBCCDDEEFF00, .arg_i = -12, .arg_f = -4.0 }, // NaN output
        .{ .seed = 0x0102030405060708, .arg_i = 0, .arg_f = @bitCast(@as(u64, 0x7FF0000000000001)) }, // sNaN input
    };

    for (cases) |c| {
        var r_interp = replay.TraceReplayRecorder.init(allocator);
        defer r_interp.deinit();
        const interp_out = try runParityModule(allocator, &wasm, c.seed, c.arg_i, c.arg_f, &r_interp, .interpreter);

        if (comptime zygos.has_native_jit) {
            var r_base = replay.TraceReplayRecorder.init(allocator);
            defer r_base.deinit();
            const base_out = try runParityModule(allocator, &wasm, c.seed, c.arg_i, c.arg_f, &r_base, .baseline_jit);
            try std.testing.expect(r_interp.verifyReplay(&r_base));
            try std.testing.expectEqual(interp_out.result_bits, base_out.result_bits);
            try std.testing.expectEqual(interp_out.mem_digest, base_out.mem_digest);

            var r_ssa = replay.TraceReplayRecorder.init(allocator);
            defer r_ssa.deinit();
            const ssa_out = try runParityModule(allocator, &wasm, c.seed, c.arg_i, c.arg_f, &r_ssa, .ssa_jit);
            try std.testing.expect(r_interp.verifyReplay(&r_ssa));
            try std.testing.expectEqual(interp_out.result_bits, ssa_out.result_bits);
            try std.testing.expectEqual(interp_out.mem_digest, ssa_out.mem_digest);
        }
    }
}

test "DeterministicReplay: RecordReplayManager WASI clock, random, and read replay" {
    const allocator = std.testing.allocator;

    const mgr = try record_replay.RecordReplayManager.init(allocator, .record);
    defer mgr.deinit();

    var prng = std.Random.DefaultPrng.init(0x5EED5EED);
    var rand_bytes: [16]u8 = undefined;
    prng.random().bytes(&rand_bytes);

    try mgr.recordClock(1_700_000_000);
    try mgr.recordRandom(&rand_bytes);
    try mgr.recordRead(3, "deterministic_payload");

    // Switch same recorded log into replay mode and verify exact sequence
    mgr.mode = .replay;
    mgr.current_replay_idx = 0;

    try std.testing.expectEqual(@as(u64, 1_700_000_000), try mgr.replayClock());
    var replayed_rand: [16]u8 = undefined;
    try mgr.replayRandom(&replayed_rand);
    try std.testing.expectEqualSlices(u8, &rand_bytes, &replayed_rand);

    var replayed_read: [32]u8 = undefined;
    const read_len = try mgr.replayRead(3, &replayed_read);
    try std.testing.expectEqualStrings("deterministic_payload", replayed_read[0..read_len]);
}
