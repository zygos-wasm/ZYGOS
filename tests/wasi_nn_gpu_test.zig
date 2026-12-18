const std = @import("std");
const zygos = @import("zygos");

test "WASI-NN Hardware-Accelerated Model Load & Zero-Copy Tensor Inference" {
    const allocator = std.testing.allocator;

    var nn_engine = zygos.wasi.WasiNnEngine.init(allocator);
    defer nn_engine.deinit();

    // Synthetic ONNX model bytes
    const model_bytes = &[_]u8{ 0x08, 0x01, 0x12, 0x04, 'M', 'O', 'D', 'L' };

    // Load graph model
    const graph_id = try nn_engine.load(model_bytes, .onnx, .autodetect);
    try std.testing.expect(graph_id > 0);

    // Initialize execution context
    const ctx_id = try nn_engine.initExecutionContext(graph_id);
    try std.testing.expect(ctx_id > 0);

    // Prepare zero-copy guest memory input tensor
    var guest_input = [_]u8{ 10, 20, 30, 40 };
    const dimensions = [_]u32{ 1, 4 };

    try nn_engine.setInput(ctx_id, 0, &dimensions, .u8, &guest_input);

    // Perform asynchronous non-blocking compute inference
    try nn_engine.computeAsync(ctx_id);

    // Retrieve output tensor into guest buffer
    var guest_output: [4]u8 = undefined;
    const copied = try nn_engine.getOutput(ctx_id, 0, &guest_output);

    try std.testing.expectEqual(@as(usize, 4), copied);
    // Softmax over quantized [10, 20, 30, 40] yields strictly monotonic probabilities summing ~255
    try std.testing.expect(guest_output[0] < guest_output[1]);
    try std.testing.expect(guest_output[1] < guest_output[2]);
    try std.testing.expect(guest_output[2] < guest_output[3]);
    const total_prob: u16 = @as(u16, guest_output[0]) + guest_output[1] + guest_output[2] + guest_output[3];
    try std.testing.expect(total_prob >= 250 and total_prob <= 258);
}

test "WASI-NN Multi-Backend Target Selection (TensorRT, OpenVINO, CoreML)" {
    const allocator = std.testing.allocator;

    var nn_engine = zygos.wasi.WasiNnEngine.init(allocator);
    defer nn_engine.deinit();

    const dummy_model = &[_]u8{ 0x01, 0x02, 0x03, 0x04 };

    const trt_id = try nn_engine.load(dummy_model, .onnx, .tensorrt);
    try std.testing.expect(trt_id > 0);

    const ov_id = try nn_engine.load(dummy_model, .openvino, .autodetect);
    try std.testing.expect(ov_id > 0);

    const cml_id = try nn_engine.load(dummy_model, .pytorch, .coreml);
    try std.testing.expect(cml_id > 0);
}

test "WASI-WebGPU Compute Shader & Hardware Pipeline Dispatch" {
    const allocator = std.testing.allocator;

    var webgpu_engine = zygos.wasi.WasiWebGpuEngine.init(allocator, .vulkan);
    defer webgpu_engine.deinit();

    // Request hardware adapter
    const adapter_id = try webgpu_engine.requestAdapter(.{
        .power_preference = .high_performance,
    });
    try std.testing.expect(adapter_id > 0);

    // Request logical device
    const device_id = try webgpu_engine.requestDevice(adapter_id, .{
        .backend = .vulkan,
    });
    try std.testing.expect(device_id > 0);

    // Create WGSL compute shader module
    const wgsl_code =
        \\ @group(0) @binding(0) var<storage, read_write> data: array<u32>;
        \\ @compute @workgroup_size(64)
        \\ fn main(@builtin(global_invocation_id) global_id: vec3<u32>) {
        \\     data[global_id.x] = data[global_id.x] * 2u;
        \\ }
    ;

    const shader_id = try webgpu_engine.createShaderModule(device_id, wgsl_code);
    try std.testing.expect(shader_id > 0);

    // Create compute pipeline
    const pipeline_id = try webgpu_engine.createComputePipeline(device_id, shader_id, "main");
    try std.testing.expect(pipeline_id > 0);

    // Asynchronous non-blocking dispatch of GPU workgroups
    try webgpu_engine.dispatchWorkgroupsAsync(pipeline_id, 4, 1, 1);
}

test "WASI-NN GPU Target: Hardware Vulkan GEMM + SiLU Dispatch Verification" {
    const allocator = std.testing.allocator;
    var nn_engine = zygos.wasi.WasiNnEngine.init(allocator);
    defer nn_engine.deinit();

    // 4-element float32 weight matrix (2x2 identity) serialized as little-endian bytes
    var weights_bytes: [16]u8 = undefined;
    const weights = [_]f32{ 1.0, 0.0, 0.0, 1.0 };
    for (weights, 0..) |w, i| {
        std.mem.writeInt(u32, weights_bytes[i * 4 ..][0..4], @bitCast(w), .little);
    }

    const graph_id = try nn_engine.load(&weights_bytes, .onnx, .gpu);
    const ctx_id = try nn_engine.initExecutionContext(graph_id);

    const input_floats = [_]f32{ 2.0, -1.0, 0.5, 3.0 };
    const dims = [_]u32{ 2, 2 };
    try nn_engine.setInput(ctx_id, 0, &dims, .f32, std.mem.sliceAsBytes(&input_floats));
    try nn_engine.computeAsync(ctx_id);

    var out_floats: [4]f32 = undefined;
    var copied = try nn_engine.getOutput(ctx_id, 0, std.mem.sliceAsBytes(&out_floats));
    try std.testing.expectEqual(@as(usize, 16), copied);
    try nn_engine.computeAsync(ctx_id);
    copied = try nn_engine.getOutput(ctx_id, 0, std.mem.sliceAsBytes(&out_floats));
    try std.testing.expectEqual(@as(usize, 16), copied);
    for (input_floats, out_floats) |inp, got| {
        const expected = inp / (1.0 + std.math.exp(-inp));
        try std.testing.expectApproxEqAbs(expected, got, 1e-4);
    }

    if (zygos.vulkan_compute.probeDevice().available) {
        const nn_stats = nn_engine.backendCacheStats();
        std.debug.print("\n[WASI-NN-GPU] Executed GEMM+SiLU on GPU: {s} (dispatches={d}, cache hits={d})\n", .{
            zygos.vulkan_compute.probeDevice().name(),
            nn_engine.hw_gpu_dispatches.load(.acquire),
            nn_stats.hits,
        });
        try std.testing.expect(nn_engine.hw_gpu_dispatches.load(.acquire) >= 2);
        try std.testing.expect(nn_stats.hits >= 1);
    }
}

test "WASI-NN Runtime Parity: OpenVINO, TensorRT, CoreML & Multi-Accelerator Dispatch" {
    const allocator = std.testing.allocator;
    var weights_bytes: [16]u8 = undefined;
    const weights = [_]f32{ 1.0, 0.0, 0.0, 1.0 };
    for (weights, 0..) |w, i| {
        std.mem.writeInt(u32, weights_bytes[i * 4 ..][0..4], @bitCast(w), .little);
    }

    const cases = .{
        .{ .enc = .openvino, .tgt = .autodetect },
        .{ .enc = .onnx, .tgt = .tensorrt },
        .{ .enc = .pytorch, .tgt = .coreml },
    };
    const input_floats = [_]f32{ 1.0, -2.0, 0.25, 2.0 };
    const dims = [_]u32{ 2, 2 };

    inline for (cases) |c| {
        var nn_engine = zygos.wasi.WasiNnEngine.init(allocator);
        defer nn_engine.deinit();
        const graph_id = try nn_engine.load(&weights_bytes, c.enc, c.tgt);
        const ctx_id = try nn_engine.initExecutionContext(graph_id);
        try nn_engine.setInput(ctx_id, 0, &dims, .f32, std.mem.sliceAsBytes(&input_floats));
        try nn_engine.computeAsync(ctx_id);

        var out_floats: [4]f32 = undefined;
        const copied = try nn_engine.getOutput(ctx_id, 0, std.mem.sliceAsBytes(&out_floats));
        try std.testing.expectEqual(@as(usize, 16), copied);
        for (input_floats, out_floats) |inp, got| {
            const expected = inp / (1.0 + std.math.exp(-inp));
            try std.testing.expectApproxEqAbs(expected, got, 1e-4);
        }
    }

    var dummy_out: [4]f32 = undefined;
    try std.testing.expectEqual(@as(?zygos.nn_backends.AcceleratorUsed, null), zygos.nn_backends.tryRunSerializedGraph(allocator, 0, false, &weights_bytes, &dims, &input_floats, &dummy_out));
}

test "WASI-NN SiLU epilogue: shared activation of the GEMM dispatch paths" {
    // Every GEMM+SiLU dispatch path promises SiLU(A * B). The Vulkan and
    // CUDA paths apply the activation after copying results back; the
    // Apple Accelerate path applies this shared epilogue to the raw
    // sgemm output. Feeding the epilogue the pre-activation values of an
    // identity GEMM must yield the same numbers the multi-accelerator
    // parity test above expects from a full dispatch.
    const pre = [_]f32{ 1.0, -2.0, 0.25, 2.0 };
    var buf = pre;
    zygos.nn_backends.applySiluEpilogue(&buf);
    for (pre, buf) |inp, got| {
        const expected = inp / (1.0 + std.math.exp(-inp));
        try std.testing.expectApproxEqAbs(expected, got, 1e-5);
    }

    // Large magnitudes saturate through the clamp instead of
    // overflowing the exponential.
    var big = [_]f32{ 1000.0, -1000.0 };
    zygos.nn_backends.applySiluEpilogue(&big);
    try std.testing.expectApproxEqAbs(@as(f32, 1000.0), big[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), big[1], 1e-3);
}
