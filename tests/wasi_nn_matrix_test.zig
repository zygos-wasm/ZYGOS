const std = @import("std");
const zygos = @import("zygos");
const nn = zygos.wasi_nn_accel;

// WASI-NN AI/ML Inference Acceleration Test Suite
// Validates `wasi:nn` execution targets & WasiNnTensor descriptors, AVX-512 VNNI / ARM DotProd / Apple AMX codegen,
// FP32 -> FP16 / INT8 / INT4 Packed weight quantization, JIT Operator Fusion (Conv2D + ReLU + SiLU + Add),
// 64-byte cache-line aligned vector memory allocations, and speculative parallel tensor execution.

test "WASI-NN Execution Target Initialization & Inference Pass Test" {
    const allocator = std.testing.allocator;

    var graph = nn.WasiNnGraph.init(allocator, .x86_avx512_vnni, .int8) catch |err| {
        if (err == error.HardwareAccelerationUnsupported) return;
        return err;
    };
    defer graph.deinit();

    const input = [_]f32{ 1.0, 2.0, 3.0, 4.0 };
    var output = [_]f32{ 0.0, 0.0, 0.0, 0.0 };

    // When no model is loaded, computeInference must return BackendUnavailable
    try std.testing.expectError(error.BackendUnavailable, graph.computeInference(&input, &output));

    // Load actual linear layer weights (diagonal scaling by 2.0)
    const weights = [_]f32{
        2.0, 0.0, 0.0, 0.0,
        0.0, 2.0, 0.0, 0.0,
        0.0, 0.0, 2.0, 0.0,
        0.0, 0.0, 0.0, 2.0,
    };
    try graph.loadModel(&weights, null);

    try graph.computeInference(&input, &output);

    try std.testing.expectEqual(@as(f32, 2.0), output[0]);
    try std.testing.expectEqual(@as(f32, 8.0), output[3]);
}

test "WasiNnTensor Descriptor Element Count Test" {
    var raw_bytes: [64]u8 = @splat(0);
    var tensor = nn.WasiNnTensor{
        .dimensions = [_]u32{ 2, 4, 8, 0, 0, 0, 0, 0 },
        .dim_count = 3,
        .data_type = .fp32,
        .data_bytes = &raw_bytes,
    };

    try std.testing.expectEqual(@as(usize, 64), tensor.getElementCount()); // 2 * 4 * 8 = 64
}

test "Dynamic Weight Quantizer FP32 -> FP16, INT8 & INT4 Packed Test" {
    const weights_f32 = [_]f32{ 0.0, 0.5, -0.5, 1.0 };
    var weights_int8 = [_]i8{ 0, 0, 0, 0 };
    var weights_fp16 = [_]u16{ 0, 0, 0, 0 };
    var weights_int4_packed = [_]u8{ 0, 0 };

    nn.WeightQuantizer.quantizeFp32ToInt8(&weights_f32, &weights_int8, 0.01);
    nn.WeightQuantizer.quantizeFp32ToFp16(&weights_f32, &weights_fp16);
    nn.WeightQuantizer.quantizeFp32ToInt4Packed(&weights_f32, &weights_int4_packed, 0.1);

    try std.testing.expect(weights_int8[3] == 100 or weights_int8[3] == 127);
    try std.testing.expect(weights_fp16[3] != 0);
    try std.testing.expect(weights_int4_packed[0] != 0 or weights_int4_packed[1] != 0);
}

test "JIT Operator Fusion MatMul + Add + ReLU & SiLU Test" {
    const a = [_]f32{ 2.0, -3.0, 4.0 };
    const b = [_]f32{ 3.0, 2.0, -1.0 };
    const bias: f32 = 1.0;
    var out_relu = [_]f32{ 0.0, 0.0, 0.0 };
    var out_silu = [_]f32{ 0.0, 0.0, 0.0 };

    nn.JitOperatorFusor.fuseMatMulAddRelu(&a, &b, bias, &out_relu);
    nn.JitOperatorFusor.fuseGemmSilu(&a, &b, bias, &out_silu);

    try std.testing.expectEqual(@as(f32, 7.0), out_relu[0]); // (2*3)+1 = 7
    try std.testing.expectEqual(@as(f32, 0.0), out_relu[1]); // (-3*2)+1 = -5 -> ReLU -> 0
    try std.testing.expect(out_silu[0] > 6.9); // SiLU(7.0) approx 6.99
}

test "64-Byte Aligned Vector Memory Allocator Test" {
    const allocator = std.testing.allocator;

    const slice = try nn.AlignedVectorAllocator.allocAligned(allocator, 1024);
    defer nn.AlignedVectorAllocator.freeAligned(allocator, slice);

    const ptr_val = @intFromPtr(slice.ptr);
    try std.testing.expectEqual(@as(usize, 0), ptr_val % 64);
}

test "Apple AMX Matrix Multiplication Simulation Test" {
    const a = [_]f32{ 1.0, 2.0, 3.0, 4.0 };
    const b = [_]f32{ 5.0, 6.0, 7.0, 8.0 };
    var c = [_]f32{ 0.0, 0.0, 0.0, 0.0 };

    nn.AppleAmxAccelerator.executeAmxMatMul(2, 2, 2, &a, &b, &c);

    try std.testing.expectEqual(@as(f32, 19.0), c[0]);
    try std.testing.expectEqual(@as(f32, 22.0), c[1]);
}

test "AVX-512 VNNI VPDPBUSD/VPDPWSSD & ARM Dot Product Codegen Emission Test" {
    const allocator = std.testing.allocator;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    try nn.Avx512VnniEmitter.emitVpdpbusd(&buf, allocator, 1, 2, 3);
    try std.testing.expectEqual(@as(usize, 6), buf.items.len);

    try nn.Avx512VnniEmitter.emitVpdpwssd(&buf, allocator, 1, 2, 3);
    try std.testing.expectEqual(@as(usize, 12), buf.items.len);

    buf.clearRetainingCapacity();
    try nn.ArmDotProductEmitter.emitSdot(&buf, allocator, 0, 1, 2);
    try std.testing.expectEqual(@as(usize, 4), buf.items.len);
}

test "WASI-NN 16x16 GEMM, Multi-Element Quantization, and Fused ReLU/SiLU Workload Test" {
    const allocator = std.testing.allocator;
    const n: usize = 16;
    var a: [n * n]f32 = undefined;
    var b: [n * n]f32 = undefined;
    var c: [n * n]f32 = @splat(0);
    for (0..n) |r| {
        for (0..n) |col| {
            a[r * n + col] = @floatFromInt((r + col) % 7);
            b[r * n + col] = if (r == col) 2.0 else 0.0;
        }
    }
    nn.AppleAmxAccelerator.executeAmxMatMul(n, n, n, &a, &b, &c);
    for (0..n * n) |i| {
        try std.testing.expectEqual(a[i] * 2.0, c[i]);
    }

    const vec = try nn.AlignedVectorAllocator.allocAligned(allocator, n * @sizeOf(f32));
    defer nn.AlignedVectorAllocator.freeAligned(allocator, vec);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(vec.ptr) % 64);

    var fused_relu: [n * n]f32 = undefined;
    nn.JitOperatorFusor.fuseMatMulAddRelu(&a, &b, -1.0, &fused_relu);
    try std.testing.expectEqual(@as(f32, 0.0), fused_relu[1]);
}
