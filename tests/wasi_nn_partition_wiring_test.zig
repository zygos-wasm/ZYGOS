const std = @import("std");
const zygos = @import("zygos");
const ops = zygos.wasi_nn_accel.MultidimensionalTensorOps;
const Engine = zygos.wasi.WasiNnEngine;

fn floatsToBytes(allocator: std.mem.Allocator, values: []const f32) ![]u8 {
    const bytes = try allocator.alloc(u8, values.len * @sizeOf(f32));
    @memcpy(bytes, std.mem.sliceAsBytes(values));
    return bytes;
}

fn randomFloats(allocator: std.mem.Allocator, count: usize, seed: u64, scale: f32) ![]f32 {
    const values = try allocator.alloc(f32, count);
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    for (values) |*v| v.* = rand.float(f32) * 2.0 * scale - scale;
    return values;
}

/// Builds an engine with the partitioned-kernel switch in the given
/// state and a graph whose model bytes are the given weights.
fn makeEngine(allocator: std.mem.Allocator, partitioned: bool, model_bytes: []const u8) !struct { engine: Engine, graph_id: u32 } {
    var engine = Engine.init(allocator);
    errdefer engine.deinit();
    engine.enable_partitioned_kernels = partitioned;
    const graph_id = try engine.load(model_bytes, .onnx, .cpu);
    return .{ .engine = engine, .graph_id = graph_id };
}

/// Runs one f32 input through the engine's synchronous compute door and
/// returns the raw output bytes.
fn computeOne(allocator: std.mem.Allocator, engine: *Engine, graph_id: u32, dims: []const u32, input: []const f32) ![]u8 {
    const ctx_id = try engine.initExecutionContext(graph_id);
    const in_bytes = try floatsToBytes(allocator, input);
    defer allocator.free(in_bytes);
    try engine.setInput(ctx_id, 0, dims, .f32, in_bytes);
    try engine.computeAsync(ctx_id);
    const out = try allocator.alloc(u8, input.len * @sizeOf(f32));
    errdefer allocator.free(out);
    const written = try engine.getOutput(ctx_id, 0, out);
    try std.testing.expectEqual(out.len, written);
    return out;
}

fn expectBitIdentical(expected: []const u8, actual: []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual, 0..) |e, a, i| {
        if (e != a) {
            std.debug.print("first differing byte at {d}: expected {d}, got {d}\n", .{ i, e, a });
            return error.NotBitIdentical;
        }
    }
}

test "wiring: engine GEMM path is bit-identical with the switch on and off" {
    const allocator = std.testing.allocator;

    // Weights are 32x32; with dimensions {64, 32} the engine derives
    // m = 64, k = 32, n = 32, so compute is SiLU(input * weights) and
    // m = 64 is above the partition threshold.
    const weights = try randomFloats(allocator, 32 * 32, 0x529, 2.0);
    defer allocator.free(weights);
    const model_bytes = try floatsToBytes(allocator, weights);
    defer allocator.free(model_bytes);
    const input = try randomFloats(allocator, 64 * 32, 0xbeef, 2.0);
    defer allocator.free(input);
    const dims = [_]u32{ 64, 32 };

    var off = try makeEngine(allocator, false, model_bytes);
    defer off.engine.deinit();
    const out_off = try computeOne(allocator, &off.engine, off.graph_id, &dims, input);
    defer allocator.free(out_off);
    try std.testing.expectEqual(@as(usize, 0), off.engine.partitioned_kernel_dispatches.load(.monotonic));

    var on = try makeEngine(allocator, true, model_bytes);
    defer on.engine.deinit();
    const out_on = try computeOne(allocator, &on.engine, on.graph_id, &dims, input);
    defer allocator.free(out_on);
    try std.testing.expect(on.engine.partitioned_kernel_dispatches.load(.monotonic) >= 1);

    try expectBitIdentical(out_off, out_on);

    // The engine output must also match the sequential fused kernel run
    // directly on the same operands.
    const ref = try allocator.alloc(f32, 64 * 32);
    defer allocator.free(ref);
    ops.fuseGemm(64, 32, 32, input, weights, null, .silu, ref);
    for (ref, 0..) |r, i| {
        const got: f32 = @bitCast(std.mem.readInt(u32, out_on[i * 4 ..][0..4], .little));
        try std.testing.expectEqual(@as(u32, @bitCast(r)), @as(u32, @bitCast(got)));
    }
}

test "wiring: engine softmax path is bit-identical with the switch on and off" {
    const allocator = std.testing.allocator;

    // A model shorter than 16 bytes skips the GEMM branch, so compute
    // is the identity copy followed by softmax over {64, 128}.
    const model_bytes = [_]u8{ 0x01, 0x02, 0x03, 0x04 };
    const input = try randomFloats(allocator, 64 * 128, 0xf00d, 8.0);
    defer allocator.free(input);
    const dims = [_]u32{ 64, 128 };

    var off = try makeEngine(allocator, false, &model_bytes);
    defer off.engine.deinit();
    const out_off = try computeOne(allocator, &off.engine, off.graph_id, &dims, input);
    defer allocator.free(out_off);
    try std.testing.expectEqual(@as(usize, 0), off.engine.partitioned_kernel_dispatches.load(.monotonic));

    var on = try makeEngine(allocator, true, &model_bytes);
    defer on.engine.deinit();
    const out_on = try computeOne(allocator, &on.engine, on.graph_id, &dims, input);
    defer allocator.free(out_on);
    try std.testing.expect(on.engine.partitioned_kernel_dispatches.load(.monotonic) >= 1);

    try expectBitIdentical(out_off, out_on);

    const ref = try allocator.dupe(f32, input);
    defer allocator.free(ref);
    ops.softmax(ref, 64, 128);
    for (ref, 0..) |r, i| {
        const got: f32 = @bitCast(std.mem.readInt(u32, out_on[i * 4 ..][0..4], .little));
        try std.testing.expectEqual(@as(u32, @bitCast(r)), @as(u32, @bitCast(got)));
    }
}

test "wiring: below the row threshold the switch changes nothing" {
    const allocator = std.testing.allocator;

    // Same GEMM model as the first test but m = 2 rows, below the
    // partition threshold: the partitioned kernels must not run and the
    // output must be the sequential one.
    const weights = try randomFloats(allocator, 32 * 32, 0x529, 2.0);
    defer allocator.free(weights);
    const model_bytes = try floatsToBytes(allocator, weights);
    defer allocator.free(model_bytes);
    const input = try randomFloats(allocator, 2 * 32, 0x1234, 2.0);
    defer allocator.free(input);
    const dims = [_]u32{ 2, 32 };

    var off = try makeEngine(allocator, false, model_bytes);
    defer off.engine.deinit();
    const out_off = try computeOne(allocator, &off.engine, off.graph_id, &dims, input);
    defer allocator.free(out_off);

    var on = try makeEngine(allocator, true, model_bytes);
    defer on.engine.deinit();
    const out_on = try computeOne(allocator, &on.engine, on.graph_id, &dims, input);
    defer allocator.free(out_on);
    try std.testing.expectEqual(@as(usize, 0), on.engine.partitioned_kernel_dispatches.load(.monotonic));

    try expectBitIdentical(out_off, out_on);
}

test "wiring: inputs of one task run in parallel and stay bit-identical" {
    const allocator = std.testing.allocator;

    // One context holding four independent inputs of the same GEMM
    // graph. With the switch on, the task must compute its inputs on
    // more than one thread; with it off, never.
    const weights = try randomFloats(allocator, 32 * 32, 0x529, 2.0);
    defer allocator.free(weights);
    const model_bytes = try floatsToBytes(allocator, weights);
    defer allocator.free(model_bytes);
    const dims = [_]u32{ 32, 32 };

    var inputs: [4][]f32 = undefined;
    for (&inputs, 0..) |*slot, i| {
        slot.* = try randomFloats(allocator, 32 * 32, 0xa000 + @as(u64, @intCast(i)), 2.0);
    }
    defer for (inputs) |slot| allocator.free(slot);

    const Run = struct {
        outputs: [4][]u8,
        batches: usize,
        dispatches: usize,
    };
    const run = struct {
        fn go(alloc: std.mem.Allocator, partitioned: bool, model: []const u8, ds: []const u32, ins: []const []f32) !Run {
            var made = try makeEngine(alloc, partitioned, model);
            defer made.engine.deinit();
            const ctx_id = try made.engine.initExecutionContext(made.graph_id);
            for (ins, 0..) |input, i| {
                const in_bytes = try floatsToBytes(alloc, input);
                defer alloc.free(in_bytes);
                try made.engine.setInput(ctx_id, @intCast(i), ds, .f32, in_bytes);
            }
            const batches_before = made.engine.parallel_tensor_batches.load(.monotonic);
            const task_id = try made.engine.submitComputeAsync(ctx_id);
            try made.engine.awaitComputeTask(task_id);
            var result: Run = .{
                .outputs = undefined,
                .batches = made.engine.parallel_tensor_batches.load(.monotonic) - batches_before,
                .dispatches = made.engine.partitioned_kernel_dispatches.load(.monotonic),
            };
            for (&result.outputs, 0..) |*slot, i| {
                const buf = try alloc.alloc(u8, ins[i].len * @sizeOf(f32));
                errdefer alloc.free(buf);
                const written = try made.engine.getOutput(ctx_id, @intCast(i), buf);
                try std.testing.expectEqual(buf.len, written);
                slot.* = buf;
            }
            return result;
        }
    }.go;

    const input_slices: []const []f32 = &inputs;
    const off = try run(allocator, false, model_bytes, &dims, input_slices);
    defer for (off.outputs) |slot| allocator.free(slot);
    const on = try run(allocator, true, model_bytes, &dims, input_slices);
    defer for (on.outputs) |slot| allocator.free(slot);

    try std.testing.expectEqual(@as(usize, 0), off.batches);
    try std.testing.expectEqual(@as(usize, 0), off.dispatches);
    try std.testing.expectEqual(@as(usize, 1), on.batches);
    try std.testing.expect(on.dispatches >= 4);
    for (off.outputs, on.outputs) |expected, actual| {
        try expectBitIdentical(expected, actual);
    }
}

// The bench below prints samples and asserts nothing about time; the
// correctness of every measured shape is asserted bit for bit inside
// the bench itself. Run it through the step's test binary with
// ZYGOS_NN_PARTITION_BENCH=1 for the full-size configuration.

const BenchConfig = struct {
    gemm_dim: usize,
    multi_dim: usize,
    multi_inputs: usize,
    softmax_rows: usize,
    softmax_cols: usize,
    warmup_calls: usize,
    measured_calls: usize,
    reps: usize,
};

fn benchConfig() BenchConfig {
    if (std.c.getenv("ZYGOS_NN_PARTITION_BENCH") != null) {
        return .{
            .gemm_dim = 512,
            .multi_dim = 256,
            .multi_inputs = 4,
            .softmax_rows = 2048,
            .softmax_cols = 1024,
            .warmup_calls = 1,
            .measured_calls = 3,
            .reps = 5,
        };
    }
    return .{
        .gemm_dim = 160,
        .multi_dim = 128,
        .multi_inputs = 4,
        .softmax_rows = 512,
        .softmax_cols = 512,
        .warmup_calls = 1,
        .measured_calls = 2,
        .reps = 3,
    };
}

fn medianOf(samples: []u64) u64 {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    return samples[samples.len / 2];
}

/// A prepared workload: one engine, one graph, one context with all
/// inputs set. Timing loops call `computeAsync` on the context, which
/// re-runs the whole task each time.
const BenchWorkload = struct {
    engine: Engine,
    ctx_id: u32,

    fn prepare(allocator: std.mem.Allocator, partitioned: bool, model_bytes: []const u8, dims: []const u32, inputs: []const []const f32) !BenchWorkload {
        var made = try makeEngine(allocator, partitioned, model_bytes);
        errdefer made.engine.deinit();
        const ctx_id = try made.engine.initExecutionContext(made.graph_id);
        for (inputs, 0..) |input, i| {
            const in_bytes = try floatsToBytes(allocator, input);
            defer allocator.free(in_bytes);
            try made.engine.setInput(ctx_id, @intCast(i), dims, .f32, in_bytes);
        }
        return .{ .engine = made.engine, .ctx_id = ctx_id };
    }

    fn deinit(self: *BenchWorkload) void {
        self.engine.deinit();
    }

    fn timeCalls(self: *BenchWorkload, cfg: BenchConfig) !u64 {
        for (0..cfg.warmup_calls) |_| try self.engine.computeAsync(self.ctx_id);
        const t0 = zygos.telemetry.getNsTimestamp();
        for (0..cfg.measured_calls) |_| try self.engine.computeAsync(self.ctx_id);
        const t1 = zygos.telemetry.getNsTimestamp();
        return @as(u64, @intCast(t1 - t0)) / cfg.measured_calls;
    }

    fn output(self: *BenchWorkload, allocator: std.mem.Allocator, index: u32, len: usize) ![]u8 {
        const buf = try allocator.alloc(u8, len * @sizeOf(f32));
        errdefer allocator.free(buf);
        const written = try self.engine.getOutput(self.ctx_id, index, buf);
        try std.testing.expectEqual(buf.len, written);
        return buf;
    }
};

fn benchShape(
    allocator: std.mem.Allocator,
    label: []const u8,
    cfg: BenchConfig,
    model_bytes: []const u8,
    dims: []const u32,
    inputs: []const []const f32,
) !void {
    // Correctness of the measured shape, once per switch state.
    {
        var off = try BenchWorkload.prepare(allocator, false, model_bytes, dims, inputs);
        defer off.deinit();
        var on = try BenchWorkload.prepare(allocator, true, model_bytes, dims, inputs);
        defer on.deinit();
        try off.engine.computeAsync(off.ctx_id);
        try on.engine.computeAsync(on.ctx_id);
        for (inputs, 0..) |input, i| {
            const expected = try off.output(allocator, @intCast(i), input.len);
            defer allocator.free(expected);
            const actual = try on.output(allocator, @intCast(i), input.len);
            defer allocator.free(actual);
            try expectBitIdentical(expected, actual);
        }
    }

    var on_samples: [5]u64 = @splat(0);
    var off_samples: [5]u64 = @splat(0);
    for (0..cfg.reps) |rep| {
        // Alternate which configuration runs first on each rep.
        if (rep % 2 == 0) {
            var on = try BenchWorkload.prepare(allocator, true, model_bytes, dims, inputs);
            defer on.deinit();
            on_samples[rep] = try on.timeCalls(cfg);
            var off = try BenchWorkload.prepare(allocator, false, model_bytes, dims, inputs);
            defer off.deinit();
            off_samples[rep] = try off.timeCalls(cfg);
        } else {
            var off = try BenchWorkload.prepare(allocator, false, model_bytes, dims, inputs);
            defer off.deinit();
            off_samples[rep] = try off.timeCalls(cfg);
            var on = try BenchWorkload.prepare(allocator, true, model_bytes, dims, inputs);
            defer on.deinit();
            on_samples[rep] = try on.timeCalls(cfg);
        }
    }
    const on_med = medianOf(on_samples[0..cfg.reps]);
    const off_med = medianOf(off_samples[0..cfg.reps]);
    std.debug.print("[nn-partition-bench] {s}: reps={d} calls_per_sample={d}\n", .{ label, cfg.reps, cfg.measured_calls });
    for (0..cfg.reps) |rep| {
        std.debug.print("[nn-partition-bench] {s} rep {d}: on={d} ns/call off={d} ns/call\n", .{ label, rep, on_samples[rep], off_samples[rep] });
    }
    std.debug.print("[nn-partition-bench] {s} median: on={d} ns/call off={d} ns/call delta={d} ns/call\n", .{ label, on_med, off_med, @as(i64, @intCast(off_med)) - @as(i64, @intCast(on_med)) });
}

test "wiring bench: partitioned on vs off (printed samples, no timing assertions)" {
    const allocator = std.testing.allocator;
    const cfg = benchConfig();

    // GEMM: square weights and one square input; compute is the fused
    // GEMM + SiLU kernel.
    {
        const gd = cfg.gemm_dim;
        const weights = try randomFloats(allocator, gd * gd, 0x529, 2.0);
        defer allocator.free(weights);
        const model_bytes = try floatsToBytes(allocator, weights);
        defer allocator.free(model_bytes);
        const input = try randomFloats(allocator, gd * gd, 0xbeef, 2.0);
        defer allocator.free(input);
        const dims = [_]u32{ @intCast(gd), @intCast(gd) };
        const inputs = [_][]const f32{input};
        try benchShape(allocator, "gemm", cfg, model_bytes, &dims, &inputs);
    }

    // Multi-input GEMM: several independent inputs in one context, so
    // the on state also exercises parallel input execution.
    {
        const md = cfg.multi_dim;
        const weights = try randomFloats(allocator, md * md, 0x529, 2.0);
        defer allocator.free(weights);
        const model_bytes = try floatsToBytes(allocator, weights);
        defer allocator.free(model_bytes);
        var owned: [4][]f32 = undefined;
        var slices: [4][]const f32 = undefined;
        for (0..cfg.multi_inputs) |i| {
            owned[i] = try randomFloats(allocator, md * md, 0xb000 + @as(u64, @intCast(i)), 2.0);
            slices[i] = owned[i];
        }
        defer for (owned[0..cfg.multi_inputs]) |slot| allocator.free(slot);
        const dims = [_]u32{ @intCast(md), @intCast(md) };
        try benchShape(allocator, "gemm-multi-input", cfg, model_bytes, &dims, slices[0..cfg.multi_inputs]);
    }

    // Softmax: a short model keeps compute on the softmax fallback.
    {
        const model_bytes = [_]u8{ 0x01, 0x02, 0x03, 0x04 };
        const input = try randomFloats(allocator, cfg.softmax_rows * cfg.softmax_cols, 0xf00d, 8.0);
        defer allocator.free(input);
        const dims = [_]u32{ @intCast(cfg.softmax_rows), @intCast(cfg.softmax_cols) };
        const inputs = [_][]const f32{input};
        try benchShape(allocator, "softmax", cfg, &model_bytes, &dims, &inputs);
    }
}
