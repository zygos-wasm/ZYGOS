const std = @import("std");
const zygos = @import("zygos");
const wasi_nn_accel = zygos.wasi_nn_accel;
const gpu_ptx = zygos.gpu_ptx;

// Reference models for the two GEMM contracts the fused tests below pin
// down. The fused kernel always accumulates in f32; the AMX hardware
// path that gemm takes when it is usable rounds every input to bf16 and
// accumulates with the tile dot-product instruction. Each model is an
// independent implementation of one contract, so a defect in either
// engine path diverges from its model bit for bit.

/// Round an f32 to the nearest bf16 value (round to nearest, ties to
/// even) and back, from the bit pattern.
fn modelBf16(x: f32) f32 {
    const bits: u32 = @bitCast(x);
    const lsb: u32 = (bits >> 16) & 1;
    const rounded = bits +% 0x7fff +% lsb;
    return @bitCast(@as(u32, rounded & 0xffff_0000));
}

/// The fused kernel's contract: plain f32 products accumulated into the
/// bias, in ascending k order.
fn modelF32Gemm(m: usize, n: usize, k: usize, a: []const f32, b: []const f32, bias: ?[]const f32, out: []f32) void {
    for (0..m) |i| {
        for (0..n) |j| {
            var acc: f32 = if (bias) |bs| bs[j] else 0.0;
            for (0..k) |p| {
                acc += a[i * k + p] * b[p * n + j];
            }
            out[i * n + j] = acc;
        }
    }
}

/// The hardware path's contract, following the published operation of
/// the tile dot-product instruction: the inputs are rounded to bf16,
/// the products accumulate in f32 in two parity lanes of sequential
/// additions (even k in one lane, odd k in the other), the lanes are
/// combined once, and the bias — the instruction's destination — is
/// added last. The engine issues one instruction per 32-wide k chunk;
/// every shape in the fused tests has k <= 16, so a single chunk
/// applies and the chunked form is not modelled here.
fn modelHwGemm(m: usize, n: usize, k: usize, a: []const f32, b: []const f32, bias: ?[]const f32, out: []f32) void {
    for (0..m) |i| {
        for (0..n) |j| {
            var even: f32 = 0.0;
            var odd: f32 = 0.0;
            var p: usize = 0;
            while (p < k) : (p += 2) {
                even += modelBf16(a[i * k + p]) * modelBf16(b[p * n + j]);
                if (p + 1 < k) {
                    odd += modelBf16(a[i * k + p + 1]) * modelBf16(b[(p + 1) * n + j]);
                }
            }
            const dest: f32 = if (bias) |bs| bs[j] else 0.0;
            out[i * n + j] = dest + (even + odd);
        }
    }
}

test "WASI-NN: Multidimensional Tensor Shape and Strides Verification" {
    // 4D Tensor: Batch=2, Channels=3, Height=32, Width=32
    const dims = [_]u32{ 2, 3, 32, 32 };
    const shape = wasi_nn_accel.TensorShape.init(&dims);

    try std.testing.expectEqual(@as(usize, 4), shape.rank);
    // 2 * 3 * 32 * 32 = 6144 elements
    try std.testing.expectEqual(@as(usize, 6144), shape.totalElements());

    var strides: [8]usize = undefined;
    shape.computeStrides(&strides);

    try std.testing.expectEqual(@as(usize, 1), strides[3]); // W stride
    try std.testing.expectEqual(@as(usize, 32), strides[2]); // H stride
    try std.testing.expectEqual(@as(usize, 32 * 32), strides[1]); // C stride
    try std.testing.expectEqual(@as(usize, 3 * 32 * 32), strides[0]); // B stride
}

test "WASI-NN: Mathematical GEMM Matrix Multiplication Verification" {
    // A: 2x3 matrix:
    // [[1, 2, 3],
    //  [4, 5, 6]]
    const a = [_]f32{ 1.0, 2.0, 3.0, 4.0, 5.0, 6.0 };

    // B: 3x2 matrix:
    // [[7, 8],
    //  [9, 1],
    //  [2, 3]]
    const b = [_]f32{ 7.0, 8.0, 9.0, 1.0, 2.0, 3.0 };

    // Bias: [10, 20]
    const bias = [_]f32{ 10.0, 20.0 };

    var c = [_]f32{ 0.0, 0.0, 0.0, 0.0 };

    wasi_nn_accel.MultidimensionalTensorOps.gemm(2, 2, 3, &a, &b, &c, &bias);

    // C[0,0] = 1*7 + 2*9 + 3*2 + 10 = 7 + 18 + 6 + 10 = 41
    // C[0,1] = 1*8 + 2*1 + 3*3 + 20 = 8 + 2 + 9 + 20 = 39
    // C[1,0] = 4*7 + 5*9 + 6*2 + 10 = 28 + 45 + 12 + 10 = 95
    // C[1,1] = 4*8 + 5*1 + 6*3 + 20 = 32 + 5 + 18 + 20 = 75
    try std.testing.expectEqual(@as(f32, 41.0), c[0]);
    try std.testing.expectEqual(@as(f32, 39.0), c[1]);
    try std.testing.expectEqual(@as(f32, 95.0), c[2]);
    try std.testing.expectEqual(@as(f32, 75.0), c[3]);
}

test "WASI-NN: 2D Convolution (Conv2D) Tensor Math Verification" {
    // Input 1x1 image of size 3x3:
    // [[1, 2, 3],
    //  [4, 5, 6],
    //  [7, 8, 9]]
    const input = [_]f32{ 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0 };

    // Kernel 1x1 of size 2x2:
    // [[1, 0],
    //  [0, 1]]
    const weight = [_]f32{ 1.0, 0.0, 0.0, 1.0 };

    // Output 1x1 of size 2x2:
    // (0,0): 1*1 + 5*1 = 6
    // (0,1): 2*1 + 6*1 = 8
    // (1,0): 4*1 + 8*1 = 12
    // (1,1): 5*1 + 9*1 = 14
    var output = [_]f32{ 0.0, 0.0, 0.0, 0.0 };

    wasi_nn_accel.MultidimensionalTensorOps.conv2d(1, 1, 3, 3, 1, 2, 2, &input, &weight, &output);

    try std.testing.expectEqual(@as(f32, 6.0), output[0]);
    try std.testing.expectEqual(@as(f32, 8.0), output[1]);
    try std.testing.expectEqual(@as(f32, 12.0), output[2]);
    try std.testing.expectEqual(@as(f32, 14.0), output[3]);
}

test "WASI-NN: Non-linear Activation Functions (SiLU & Softmax)" {
    // Test SiLU: 0 * sigmoid(0) = 0
    var silu_val = [_]f32{ 0.0, 2.0 };
    wasi_nn_accel.MultidimensionalTensorOps.silu(&silu_val);
    try std.testing.expectEqual(@as(f32, 0.0), silu_val[0]);
    try std.testing.expect(silu_val[1] > 1.7); // 2.0 * sigmoid(2.0) ≈ 1.7616

    // Test Softmax: [0.0, 0.0] -> [0.5, 0.5]
    var softmax_val = [_]f32{ 0.0, 0.0 };
    wasi_nn_accel.MultidimensionalTensorOps.softmax(&softmax_val, 1, 2);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), softmax_val[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), softmax_val[1], 0.001);
}

test "Intel AMX: Tile Configuration Struct Alignment & Architecture Compliance" {
    // Intel AMX Architecture requires AmxTileConfig to be exactly 64 bytes
    // and aligned to 64 bytes.
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(wasi_nn_accel.AmxTileConfig));
    try std.testing.expectEqual(@as(usize, 64), @alignOf(wasi_nn_accel.AmxTileConfig));

    const cfg = wasi_nn_accel.AmxTileConfig{};
    try std.testing.expectEqual(@as(u8, 1), cfg.palette_id);
    try std.testing.expectEqual(@as(u8, 0), cfg.start_row);
}

test "CUDA DMA Pipeline: Asynchronous VRAM Allocation and DMA Transfer API" {
    var pipeline = try gpu_ptx.CudaDmaPipeline.init(4096);
    defer pipeline.deinit();

    const host_data = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD };
    // Should execute or cleanly fall back if nvcuda.dll is absent
    try pipeline.copyHostToDeviceAsync(&host_data);
    try pipeline.syncStream();
}

test "WASI-NN: Async Worker Queue (submitComputeAsync / pollComputeTask / awaitComputeTask)" {
    const allocator = std.testing.allocator;
    var nn = zygos.wasi.WasiNnEngine.init(allocator);
    defer nn.deinit();

    // 2x2 identity matrix weights (16 bytes -> triggers GEMM + SiLU path)
    const weights = [_]f32{ 1.0, 0.0, 0.0, 1.0 };
    var model_bytes: [16]u8 = undefined;
    for (weights, 0..) |w, i| {
        std.mem.writeInt(u32, model_bytes[i * 4 ..][0..4], @bitCast(w), .little);
    }

    const graph_id = try nn.load(&model_bytes, .onnx, .cpu);
    const ctx1 = try nn.initExecutionContext(graph_id);
    const ctx2 = try nn.initExecutionContext(graph_id);

    const dims = [_]u32{ 1, 2 };
    var in1_bytes: [8]u8 = undefined;
    std.mem.writeInt(u32, in1_bytes[0..4], @bitCast(@as(f32, 2.0)), .little);
    std.mem.writeInt(u32, in1_bytes[4..8], @bitCast(@as(f32, 4.0)), .little);
    try nn.setInput(ctx1, 0, &dims, .f32, &in1_bytes);

    var in2_bytes: [8]u8 = undefined;
    std.mem.writeInt(u32, in2_bytes[0..4], @bitCast(@as(f32, 1.0)), .little);
    std.mem.writeInt(u32, in2_bytes[4..8], @bitCast(@as(f32, 3.0)), .little);
    try nn.setInput(ctx2, 0, &dims, .f32, &in2_bytes);

    const task1 = try nn.submitComputeAsync(ctx1);
    const task2 = try nn.submitComputeAsync(ctx2);

    const st1 = try nn.pollComputeTask(task1);
    try std.testing.expect(st1 == .pending or st1 == .running or st1 == .completed);

    try nn.awaitComputeTask(task1);
    try nn.awaitComputeTask(task2);
    try std.testing.expectEqual(zygos.wasi.WasiNnEngine.ComputeTaskStatus.completed, try nn.pollComputeTask(task1));
    _ = try nn.pollComputeTask(task2);

    var out1: [8]u8 = undefined;
    const n1 = try nn.getOutput(ctx1, 0, &out1);
    try std.testing.expectEqual(@as(usize, 8), n1);
    const out1_f0: f32 = @bitCast(std.mem.readInt(u32, out1[0..4], .little));
    const out1_f1: f32 = @bitCast(std.mem.readInt(u32, out1[4..8], .little));
    try std.testing.expect(out1_f0 > 1.7 and out1_f0 < 1.85); // SiLU(2.0)
    try std.testing.expect(out1_f1 > 3.9 and out1_f1 < 4.0); // SiLU(4.0)
}

test "WASI-NN: Zero-Copy Guest Linear Memory View (f32, f16, i8) & Strict Bounds" {
    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    const mem_inst = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);
    const mem = store.mems.items[0].data;

    var nn = zygos.wasi.WasiNnEngine.init(allocator);
    defer nn.deinit();

    const model_bytes = [_]u8{ 0x01, 0x02, 0x03, 0x04 };
    const graph_id = try nn.load(&model_bytes, .onnx, .autodetect);
    const ctx_id = try nn.initExecutionContext(graph_id);

    // Aligned f32 slice at guest offset 64
    const f32_vals = [_]f32{ 1.0, 2.0, 3.0, 4.0 };
    for (f32_vals, 0..) |v, i| {
        std.mem.writeInt(u32, mem[64 + i * 4 ..][0..4], @bitCast(v), .little);
    }
    const dims = [_]u32{ 1, 4 };
    try nn.setInputFromGuestMemory(ctx_id, 0, &dims, .f32, &store, 64, 16);

    // Verify true zero-copy: stored slice points directly into Store linear memory
    {
        const ctx_ptr = nn.contexts.getPtr(ctx_id).?;
        const t = ctx_ptr.inputs.get(0).?;
        try std.testing.expect(!t.owns_data);
        try std.testing.expectEqual(@intFromPtr(mem[64..].ptr), @intFromPtr(t.data.ptr));
    }

    // Aligned i8 slice at guest offset 128
    const i8_vals = [_]i8{ -10, 0, 10, 20 };
    for (i8_vals, 0..) |v, i| mem[128 + i] = @bitCast(v);
    try nn.setInputFromGuestMemory(ctx_id, 1, &dims, .i8, &store, 128, 4);
    {
        const ctx_ptr = nn.contexts.getPtr(ctx_id).?;
        const t = ctx_ptr.inputs.get(1).?;
        try std.testing.expect(!t.owns_data);
        try std.testing.expectEqual(@intFromPtr(mem[128..].ptr), @intFromPtr(t.data.ptr));
    }

    // Aligned f16 slice at guest offset 256
    for (f32_vals, 0..) |v, i| {
        const h: f16 = @floatCast(v);
        std.mem.writeInt(u16, mem[256 + i * 2 ..][0..2], @bitCast(h), .little);
    }
    try nn.setInputFromGuestMemory(ctx_id, 2, &dims, .f16, &store, 256, 8);
    {
        const ctx_ptr = nn.contexts.getPtr(ctx_id).?;
        const t = ctx_ptr.inputs.get(2).?;
        try std.testing.expect(!t.owns_data);
        try std.testing.expectEqual(@intFromPtr(mem[256..].ptr), @intFromPtr(t.data.ptr));
    }

    // Out-of-bounds must be rejected strictly
    try std.testing.expectError(error.MemoryOutOfBounds, nn.setInputFromGuestMemory(ctx_id, 0, &dims, .f32, &store, @intCast(mem.len - 4), 16));

    try nn.computeAsync(ctx_id);
    var out_f32_bytes: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 16), try nn.getOutput(ctx_id, 0, &out_f32_bytes));
}

test "WASI-NN Preview 2 Bindings: wasi:nn/graph, tensor, inference End-to-End" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var el = zygos.async_net.EventLoop.init(allocator);
    defer el.deinit();
    var fw = try zygos.async_net.Firewall.init(allocator, .{});
    defer fw.deinit();
    var ctx = zygos.preview2.Preview2Context.init(allocator, &el, &fw);
    defer ctx.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.vm.Linker.init(allocator);
    defer linker.deinit();

    try ctx.registerImports(&store, &linker);
    const mem_inst = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);
    const mem = store.mems.items[0].data;

    // Guest memory: [0..8] model bytes, [32..40] dims [1, 4], [64..80] f32 inputs, [128..144] f32 outputs
    @memcpy(mem[0..8], "TESTMODL");
    std.mem.writeInt(u32, mem[32..36], 1, .little);
    std.mem.writeInt(u32, mem[36..40], 4, .little);
    const vals = [_]f32{ 1.0, 2.0, 3.0, 4.0 };
    for (vals, 0..) |v, i| std.mem.writeInt(u32, mem[64 + i * 4 ..][0..4], @bitCast(v), .little);

    var res: [1]zygos.types.Value = undefined;
    try zygos.preview2.nnGraphLoadHostFn(&ctx, allocator, &store, &.{ .{ .i32 = 0 }, .{ .i32 = 8 }, .{ .i32 = 1 }, .{ .i32 = 0 } }, &res);
    const g_handle = res[0].i32;
    try std.testing.expect(g_handle > 0);

    try zygos.preview2.nnGraphInitExecCtxHostFn(&ctx, allocator, &store, &.{.{ .i32 = g_handle }}, &res);
    const c_handle = res[0].i32;
    try std.testing.expect(c_handle > 0);

    try zygos.preview2.nnTensorNewHostFn(&ctx, allocator, &store, &.{ .{ .i32 = 32 }, .{ .i32 = 2 }, .{ .i32 = 1 }, .{ .i32 = 64 }, .{ .i32 = 16 } }, &res);
    const t_handle = res[0].i32;
    try std.testing.expect(t_handle > 0);

    try zygos.preview2.nnInferenceSetInputHostFn(&ctx, allocator, &store, &.{ .{ .i32 = c_handle }, .{ .i32 = 0 }, .{ .i32 = t_handle } }, &res);
    try std.testing.expectEqual(@as(i32, 0), res[0].i32);

    try zygos.preview2.nnInferenceComputeAsyncHostFn(&ctx, allocator, &store, &.{.{ .i32 = c_handle }}, &res);
    const task_handle = res[0].i32;
    try std.testing.expect(task_handle > 0);

    try zygos.preview2.nnInferenceAwaitComputeHostFn(&ctx, allocator, &store, &.{.{ .i32 = task_handle }}, &res);
    try std.testing.expectEqual(@as(i32, 0), res[0].i32);

    try zygos.preview2.nnInferenceGetOutputHostFn(&ctx, allocator, &store, &.{ .{ .i32 = c_handle }, .{ .i32 = 0 }, .{ .i32 = 128 }, .{ .i32 = 16 } }, &res);
    try std.testing.expectEqual(@as(i32, 16), res[0].i32);

    const p0: f32 = @bitCast(std.mem.readInt(u32, mem[128..132], .little));
    const p3: f32 = @bitCast(std.mem.readInt(u32, mem[140..144], .little));
    try std.testing.expect(p0 > 0.0 and p3 > p0);
}

test "WASI-NN: fused GEMM epilogue matches separate gemm + silu bit for bit" {
    const allocator = std.testing.allocator;
    const ops = wasi_nn_accel.MultidimensionalTensorOps;

    // Shapes as (m, n, k): degenerate, the path's own derivation shapes,
    // m > k, n below/at/above the vector block width of gemm, and k = 0.
    const shapes = [_][3]usize{
        .{ 1, 1, 1 },
        .{ 2, 2, 3 },
        .{ 4, 2, 2 },
        .{ 5, 3, 2 },
        .{ 3, 5, 4 },
        .{ 2, 8, 3 },
        .{ 2, 9, 7 },
        .{ 1, 16, 16 },
        .{ 7, 1, 5 },
        .{ 1, 4, 1 },
        .{ 2, 3, 0 },
    };

    var prng = std.Random.DefaultPrng.init(0x527);
    const rand = prng.random();

    // Decided by the same capability check the engine consults: with
    // the AMX hardware path usable, gemm takes it and the fused kernel
    // does not, so each side is pinned to the model of its own
    // contract; otherwise the two are compared directly, as before.
    const amx_usable = wasi_nn_accel.IntelAmxEngine.hardwarePathUsable();

    for (shapes) |shape| {
        const m = shape[0];
        const n = shape[1];
        const k = shape[2];

        const a = try allocator.alloc(f32, m * k);
        defer allocator.free(a);
        const b = try allocator.alloc(f32, k * n);
        defer allocator.free(b);
        for (a) |*v| v.* = rand.float(f32) * 4.0 - 2.0;
        for (b) |*v| v.* = rand.float(f32) * 4.0 - 2.0;

        const bias = try allocator.alloc(f32, n);
        defer allocator.free(bias);
        for (bias) |*v| v.* = rand.float(f32) * 2.0 - 1.0;

        for ([_]bool{ false, true }) |use_bias| {
            const bias_arg: ?[]const f32 = if (use_bias) bias else null;

            const ref = try allocator.alloc(f32, m * n);
            defer allocator.free(ref);
            ops.gemm(m, n, k, a, b, ref, bias_arg);
            ops.silu(ref);

            const got = try allocator.alloc(f32, m * n);
            defer allocator.free(got);
            for (got) |*v| v.* = 999.0;
            ops.fuseGemm(m, n, k, a, b, bias_arg, .silu, got);

            if (amx_usable) {
                const hw = try allocator.alloc(f32, m * n);
                defer allocator.free(hw);
                modelHwGemm(m, n, k, a, b, bias_arg, hw);
                ops.silu(hw);
                for (ref, hw) |r, h| {
                    try std.testing.expectEqual(@as(u32, @bitCast(r)), @as(u32, @bitCast(h)));
                }
                const plain = try allocator.alloc(f32, m * n);
                defer allocator.free(plain);
                modelF32Gemm(m, n, k, a, b, bias_arg, plain);
                ops.silu(plain);
                for (plain, got) |e, g| {
                    try std.testing.expectEqual(@as(u32, @bitCast(e)), @as(u32, @bitCast(g)));
                }
            } else {
                // Bit-exact: the fused kernel accumulates in the same
                // order gemm does (bias first, then ascending k), so
                // every element must be identical, and no sentinel may
                // survive.
                for (ref, got) |r, g| {
                    try std.testing.expectEqual(@as(u32, @bitCast(r)), @as(u32, @bitCast(g)));
                }
            }
        }
    }
}

test "WASI-NN: fused GEMM epilogue none and relu activations" {
    const allocator = std.testing.allocator;
    const ops = wasi_nn_accel.MultidimensionalTensorOps;

    const m: usize = 3;
    const n: usize = 4;
    const k: usize = 5;

    var prng = std.Random.DefaultPrng.init(0x9e37);
    const rand = prng.random();

    // Same capability check the engine consults; see the silu test.
    const amx_usable = wasi_nn_accel.IntelAmxEngine.hardwarePathUsable();

    const a = try allocator.alloc(f32, m * k);
    defer allocator.free(a);
    const b = try allocator.alloc(f32, k * n);
    defer allocator.free(b);
    for (a) |*v| v.* = rand.float(f32) * 4.0 - 2.0;
    for (b) |*v| v.* = rand.float(f32) * 4.0 - 2.0;
    const bias = try allocator.alloc(f32, n);
    defer allocator.free(bias);
    for (bias) |*v| v.* = rand.float(f32) * 2.0 - 1.0;

    // .none must reproduce gemm alone, bit for bit.
    const ref_none = try allocator.alloc(f32, m * n);
    defer allocator.free(ref_none);
    ops.gemm(m, n, k, a, b, ref_none, bias);
    const got_none = try allocator.alloc(f32, m * n);
    defer allocator.free(got_none);
    ops.fuseGemm(m, n, k, a, b, bias, .none, got_none);
    if (amx_usable) {
        const hw = try allocator.alloc(f32, m * n);
        defer allocator.free(hw);
        modelHwGemm(m, n, k, a, b, bias, hw);
        for (ref_none, hw) |r, h| {
            try std.testing.expectEqual(@as(u32, @bitCast(r)), @as(u32, @bitCast(h)));
        }
        const plain = try allocator.alloc(f32, m * n);
        defer allocator.free(plain);
        modelF32Gemm(m, n, k, a, b, bias, plain);
        for (plain, got_none) |e, g| {
            try std.testing.expectEqual(@as(u32, @bitCast(e)), @as(u32, @bitCast(g)));
        }
    } else {
        for (ref_none, got_none) |r, g| {
            try std.testing.expectEqual(@as(u32, @bitCast(r)), @as(u32, @bitCast(g)));
        }
    }

    // .relu must reproduce gemm followed by the relu epilogue
    // (v > 0 ? v : 0, the same form the elementwise fusor applies).
    const ref_relu = try allocator.alloc(f32, m * n);
    defer allocator.free(ref_relu);
    ops.gemm(m, n, k, a, b, ref_relu, bias);
    for (ref_relu) |*v| v.* = if (v.* > 0) v.* else 0;
    const got_relu = try allocator.alloc(f32, m * n);
    defer allocator.free(got_relu);
    ops.fuseGemm(m, n, k, a, b, bias, .relu, got_relu);
    if (amx_usable) {
        const hw = try allocator.alloc(f32, m * n);
        defer allocator.free(hw);
        modelHwGemm(m, n, k, a, b, bias, hw);
        for (hw) |*v| v.* = if (v.* > 0) v.* else 0;
        for (ref_relu, hw) |r, h| {
            try std.testing.expectEqual(@as(u32, @bitCast(r)), @as(u32, @bitCast(h)));
        }
        const plain = try allocator.alloc(f32, m * n);
        defer allocator.free(plain);
        modelF32Gemm(m, n, k, a, b, bias, plain);
        for (plain) |*v| v.* = if (v.* > 0) v.* else 0;
        for (plain, got_relu) |e, g| {
            try std.testing.expectEqual(@as(u32, @bitCast(e)), @as(u32, @bitCast(g)));
        }
    } else {
        for (ref_relu, got_relu) |r, g| {
            try std.testing.expectEqual(@as(u32, @bitCast(r)), @as(u32, @bitCast(g)));
        }
    }
}

test "WASI-NN: fused GEMM buffer guard is a silent no-op like gemm" {
    const ops = wasi_nn_accel.MultidimensionalTensorOps;

    var out = [_]f32{ 999.0, 999.0, 999.0, 999.0 };
    const short_a = [_]f32{1.0};
    const b = [_]f32{ 1.0, 0.0, 0.0, 1.0 };

    const before = ops.fused_gemm_dispatches.load(.monotonic);
    // a too short for m * k = 4 elements.
    ops.fuseGemm(2, 2, 2, &short_a, &b, null, .silu, &out);
    // m == 0 is rejected by the shared buffer validation.
    ops.fuseGemm(0, 2, 2, &short_a, &b, null, .silu, &out);
    try std.testing.expectEqual(before, ops.fused_gemm_dispatches.load(.monotonic));
    for (out) |v| try std.testing.expectEqual(@as(f32, 999.0), v);
}

test "WASI-NN: engine compute dispatches the fused GEMM + SiLU kernel" {
    const allocator = std.testing.allocator;
    const ops = wasi_nn_accel.MultidimensionalTensorOps;
    var nn = zygos.wasi.WasiNnEngine.init(allocator);
    defer nn.deinit();

    // Weights are a 3x2 matrix; with dimensions {2, 3} the engine derives
    // m = 2, k = 3, n = 2, so compute is SiLU(input * weights).
    const weights = [_]f32{ 0.5, -1.0, 1.5, 0.25, -0.75, 2.0 };
    var model_bytes: [24]u8 = undefined;
    for (weights, 0..) |w, i| {
        std.mem.writeInt(u32, model_bytes[i * 4 ..][0..4], @bitCast(w), .little);
    }
    const graph_id = try nn.load(&model_bytes, .onnx, .cpu);
    const ctx_id = try nn.initExecutionContext(graph_id);

    const input = [_]f32{ 1.0, -2.0, 0.5, 3.0, -0.25, 1.25 };
    var in_bytes: [24]u8 = undefined;
    for (input, 0..) |v, i| {
        std.mem.writeInt(u32, in_bytes[i * 4 ..][0..4], @bitCast(v), .little);
    }
    const dims = [_]u32{ 2, 3 };
    try nn.setInput(ctx_id, 0, &dims, .f32, &in_bytes);

    // The .cpu target makes the accelerated dispatch decline
    // unconditionally, so this compute must take the fused CPU kernel
    // exactly once for the single input tensor.
    const before = ops.fused_gemm_dispatches.load(.monotonic);
    const task_id = try nn.submitComputeAsync(ctx_id);
    try nn.awaitComputeTask(task_id);
    try std.testing.expectEqual(before + 1, ops.fused_gemm_dispatches.load(.monotonic));

    var ref: [4]f32 = undefined;
    ops.gemm(2, 2, 3, &input, &weights, &ref, null);
    ops.silu(&ref);

    var out_bytes: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 16), try nn.getOutput(ctx_id, 0, &out_bytes));
    for (ref, 0..) |r, i| {
        const got: f32 = @bitCast(std.mem.readInt(u32, out_bytes[i * 4 ..][0..4], .little));
        try std.testing.expectEqual(@as(u32, @bitCast(r)), @as(u32, @bitCast(got)));
    }
}
