const std = @import("std");
const zygos = @import("zygos");
const wasi_nn_accel = zygos.wasi_nn_accel;
const gpu_ptx = zygos.gpu_ptx;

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
