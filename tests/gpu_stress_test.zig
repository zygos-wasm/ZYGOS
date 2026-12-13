const std = @import("std");
const zygos = @import("zygos");

test "GPU Hardware Stress: Persistent Vulkan Cache, Multi-TFLOPS Burst, OpenCL, DX12 & WASI-NN" {
    const dev = zygos.vulkan_compute.probeDevice();
    if (!dev.available) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    std.debug.print("\n[GPU-STRESS] Hammering physical GPU: {s}\n", .{dev.name()});

    // 1. Persistent Vulkan Pipeline Cache inside WasiWebGpuEngine (1 cold miss + 31 cached hits)
    {
        var wgpu_vk = zygos.wasi.WasiWebGpuEngine.init(allocator, .vulkan);
        defer wgpu_vk.deinit();
        const adapter = try wgpu_vk.requestAdapter(.{});
        const device = try wgpu_vk.requestDevice(adapter, .{});

        const n_elem: usize = 262_144;
        const in_data = try allocator.alloc(f32, n_elem);
        defer allocator.free(in_data);
        const out_data = try allocator.alloc(f32, n_elem);
        defer allocator.free(out_data);
        for (in_data, 0..) |*v, idx| v.* = @floatFromInt(idx & 63);
        @memset(out_data, 0.0);

        const cache_wgsl =
            \\@group(0) @binding(0) var<storage, read> src: array<f32>;
            \\@group(0) @binding(1) var<storage, read_write> dst: array<f32>;
            \\@compute @workgroup_size(256, 1, 1)
            \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {
            \\    dst[id.x] = src[id.x] * 2.0 + 1.0;
            \\}
        ;
        const sh = try wgpu_vk.createShaderModule(device, cache_wgsl);
        const pipe = try wgpu_vk.createComputePipeline(device, sh, "main");
        const b_src = try wgpu_vk.createBuffer(device, in_data);
        const b_dst = try wgpu_vk.createBuffer(device, out_data);
        try wgpu_vk.bindBufferAt(0, 0, b_src);
        try wgpu_vk.bindBufferAt(0, 1, b_dst);

        const t_cold0 = zygos.telemetry.getNsTimestamp();
        const sub0 = try wgpu_vk.submitDispatchAsync(pipe, @intCast(n_elem / 256), 1, 1);
        try wgpu_vk.waitSubmission(sub0);
        const cold_ns = @max(1, zygos.telemetry.getNsTimestamp() -| t_cold0);

        const t_warm0 = zygos.telemetry.getNsTimestamp();
        for (0..31) |_| {
            const sub = try wgpu_vk.submitDispatchAsync(pipe, @intCast(n_elem / 256), 1, 1);
            try wgpu_vk.waitSubmission(sub);
        }
        const warm_avg_ns = @max(1, (zygos.telemetry.getNsTimestamp() -| t_warm0) / 31);
        const stats = wgpu_vk.vulkanCacheStats();
        std.debug.print(
            "[GPU-CACHE] WasiWebGpuEngine persistent Vulkan cache: cold={d} ms | warm_avg={d} us | misses={d} | hits={d}\n",
            .{ cold_ns / 1_000_000, warm_avg_ns / 1_000, stats.misses, stats.hits },
        );
        try std.testing.expectEqual(@as(usize, 1), stats.misses);
        try std.testing.expect(stats.hits >= 31);
    }

    // 2. Sustained Multi-TFLOPS Persistent Vulkan Burst (8 independent FMA chains per thread)
    {
        var runner = try zygos.vulkan_compute.PersistentVulkanRunner.init(allocator);
        defer runner.deinit();

        const vec_len: usize = 4_194_304;
        const iters_per_thread: usize = 1024;
        const repeats: u32 = 8;
        const ilp_wgsl =
            \\@group(0) @binding(0) var<storage, read> a: array<f32>;
            \\@group(0) @binding(1) var<storage, read> b: array<f32>;
            \\@group(0) @binding(2) var<storage, read_write> out: array<f32>;
            \\@compute @workgroup_size(256, 1, 1)
            \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {
            \\    let idx = id.x;
            \\    let x = a[idx];
            \\    let y = b[idx];
            \\    var s0: f32 = x;
            \\    var s1: f32 = x + 0.1;
            \\    var s2: f32 = x + 0.2;
            \\    var s3: f32 = x + 0.3;
            \\    var s4: f32 = x + 0.4;
            \\    var s5: f32 = x + 0.5;
            \\    var s6: f32 = x + 0.6;
            \\    var s7: f32 = x + 0.7;
            \\    for (var k: u32 = 0u; k < 1024u; k = k + 1u) {
            \\        s0 = s0 * 1.000001 + y;
            \\        s1 = s1 * 1.000001 + y;
            \\        s2 = s2 * 1.000001 + y;
            \\        s3 = s3 * 1.000001 + y;
            \\        s4 = s4 * 1.000001 + y;
            \\        s5 = s5 * 1.000001 + y;
            \\        s6 = s6 * 1.000001 + y;
            \\        s7 = s7 * 1.000001 + y;
            \\    }
            \\    out[idx] = s0 + s1 + s2 + s3 + s4 + s5 + s6 + s7;
            \\}
        ;

        var parser = try zygos.webgpu.WgslParser.init(allocator, ilp_wgsl);
        var ast_mod = try parser.parseModule();
        defer ast_mod.deinit();

        var spirv_comp = zygos.webgpu.SpirvCompiler.init(allocator);
        defer spirv_comp.deinit();
        const spirv_bytes = try spirv_comp.compileWgsl(&ast_mod);

        const a_buf = try allocator.alloc(f32, vec_len);
        defer allocator.free(a_buf);
        const b_buf = try allocator.alloc(f32, vec_len);
        defer allocator.free(b_buf);
        const out_buf = try allocator.alloc(f32, vec_len);
        defer allocator.free(out_buf);

        for (a_buf, b_buf, 0..) |*av, *bv, idx| {
            av.* = @as(f32, @floatFromInt(idx & 63)) * 0.01;
            bv.* = 0.0001;
        }
        @memset(out_buf, 0.0);

        var vk_bindings = [_]zygos.vulkan_compute.ComputeBinding{
            .{ .group = 0, .binding = 0, .data = std.mem.sliceAsBytes(a_buf) },
            .{ .group = 0, .binding = 1, .data = std.mem.sliceAsBytes(b_buf) },
            .{ .group = 0, .binding = 2, .data = std.mem.sliceAsBytes(out_buf) },
        };

        // Warmup pipeline compile once before sustained throughput measurement
        _ = try runner.executeComputeBurst(spirv_bytes, "main", &vk_bindings, @intCast(vec_len / 256), 1, 1, 1);

        const burst_t0 = zygos.telemetry.getNsTimestamp();
        _ = try runner.executeComputeBurst(spirv_bytes, "main", &vk_bindings, @intCast(vec_len / 256), 1, 1, repeats);
        const burst_ns = @max(1, zygos.telemetry.getNsTimestamp() -| burst_t0);
        const total_flops: f64 = @as(f64, @floatFromInt(@as(u64, vec_len) * @as(u64, iters_per_thread) * 8 * 2 * @as(u64, repeats)));
        const tflops = (total_flops / @as(f64, @floatFromInt(burst_ns))) / 1_000.0;
        std.debug.print(
            "[GPU-STRESS] Vulkan Persistent Burst: {d}x 4.19M-thread dispatches (8-way ILP FMA) in {d} ms -> ~{d:.2} TFLOP/s effective\n",
            .{ repeats, burst_ns / 1_000_000, tflops },
        );
        try std.testing.expect(std.math.isFinite(out_buf[0]) and out_buf[0] > 3.0);
    }

    // 3. OpenCL Compute: 8,388,608 floats * 3 buffers = 96 MB VRAM per round * 6 rounds
    const cl_len: usize = 8_388_608;
    const cl_a = try allocator.alloc(f32, cl_len);
    defer allocator.free(cl_a);
    const cl_b = try allocator.alloc(f32, cl_len);
    defer allocator.free(cl_b);
    const cl_out = try allocator.alloc(f32, cl_len);
    defer allocator.free(cl_out);
    for (cl_a, cl_b, 0..) |*av, *bv, idx| {
        av.* = @as(f32, @floatFromInt(idx & 255));
        bv.* = 2.0;
    }

    var gpu_eng = zygos.gpu_ptx.GpuCodegenEngine.init(allocator, .khronos_spirv);
    defer gpu_eng.deinit();
    if (gpu_eng.opencl_api.clGetPlatformIDs != null) {
        const cl_cold_t0 = zygos.telemetry.getNsTimestamp();
        try std.testing.expect(gpu_eng.tryExecuteOpenClVecAdd(cl_a, cl_b, cl_out));
        const cl_cold_ns = @max(1, zygos.telemetry.getNsTimestamp() -| cl_cold_t0);

        const cl_warm_t0 = zygos.telemetry.getNsTimestamp();
        for (0..5) |_| {
            try std.testing.expect(gpu_eng.tryExecuteOpenClVecAdd(cl_a, cl_b, cl_out));
        }
        const cl_warm_ns = @max(1, zygos.telemetry.getNsTimestamp() -| cl_warm_t0);
        const cl_stats = gpu_eng.cacheStats();
        std.debug.print(
            "[GPU-STRESS] OpenCL Persistent Cache: cold={d} ms | warm_avg={d} us | misses={d} | hits={d}\n",
            .{ cl_cold_ns / 1_000_000, (cl_warm_ns / 5) / 1_000, cl_stats.misses, cl_stats.hits },
        );
        try std.testing.expect(cl_stats.misses >= 1 and cl_stats.hits >= 5);
        try std.testing.expectEqual(cl_a[12345] + 2.0, cl_out[12345]);
    }

    // 4. DirectX 12 Hardware Compute: 262,144 elements * 1024 loop ops/thread * 8 dispatches
    var wgpu_dx12 = zygos.wasi.WasiWebGpuEngine.init(allocator, .directx12);
    defer wgpu_dx12.deinit();
    const dx_adapter = try wgpu_dx12.requestAdapter(.{});
    const dx_device = try wgpu_dx12.requestDevice(dx_adapter, .{});
    const dx_len: usize = 262_144;
    const dx_in = try allocator.alloc(f32, dx_len);
    defer allocator.free(dx_in);
    const dx_out = try allocator.alloc(f32, dx_len);
    defer allocator.free(dx_out);
    for (dx_in, 0..) |*v, idx| v.* = @as(f32, @floatFromInt(idx % 31)) * 0.05;
    @memset(dx_out, 0.0);

    const dx_wgsl =
        \\@group(0) @binding(0) var<storage, read> inp: array<f32>;
        \\@group(0) @binding(1) var<storage, read_write> outp: array<f32>;
        \\@compute @workgroup_size(256, 1, 1)
        \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {
        \\    var acc: f32 = inp[id.x];
        \\    for (var i: u32 = 0u; i < 1024u; i = i + 1u) {
        \\        acc = acc + 0.001;
        \\    }
        \\    outp[id.x] = acc;
        \\}
    ;
    const dx_shader = try wgpu_dx12.createShaderModule(dx_device, dx_wgsl);
    const dx_pipe = try wgpu_dx12.createComputePipeline(dx_device, dx_shader, "main");
    const b_in = try wgpu_dx12.createBuffer(dx_device, dx_in);
    const b_out = try wgpu_dx12.createBuffer(dx_device, dx_out);
    try wgpu_dx12.bindBufferAt(0, 0, b_in);
    try wgpu_dx12.bindBufferAt(0, 1, b_out);

    const dx_t0 = zygos.telemetry.getNsTimestamp();
    const dx_sub0 = try wgpu_dx12.submitDispatchAsync(dx_pipe, @intCast(dx_len / 256), 1, 1);
    try wgpu_dx12.waitSubmission(dx_sub0);
    const dx_cold_ns = @max(1, zygos.telemetry.getNsTimestamp() -| dx_t0);

    const dx_warm_t0 = zygos.telemetry.getNsTimestamp();
    for (0..15) |_| {
        const sub_id = try wgpu_dx12.submitDispatchAsync(dx_pipe, @intCast(dx_len / 256), 1, 1);
        try wgpu_dx12.waitSubmission(sub_id);
    }
    const dx_warm_ns = @max(1, zygos.telemetry.getNsTimestamp() -| dx_warm_t0);
    const dx_stats = wgpu_dx12.gpuCacheStats();
    std.debug.print(
        "[GPU-STRESS] DirectX 12 Persistent Cache: cold={d} ms | warm_avg={d} us | misses={d} | hits={d} | hw_dispatches={d}\n",
        .{ dx_cold_ns / 1_000_000, (dx_warm_ns / 15) / 1_000, dx_stats.misses, dx_stats.hits, wgpu_dx12.hw_gpu_dispatches.load(.acquire) },
    );
    try std.testing.expectEqual(@as(usize, 16), wgpu_dx12.hw_gpu_dispatches.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), dx_stats.misses);
    try std.testing.expectEqual(@as(usize, 15), dx_stats.hits);

    // 5. WASI-NN Vulkan GEMM+SiLU Stress: 256x256 * 256x256 dense neural layer via WasiNnEngine
    const m: usize = 256;
    const mat_in = try allocator.alloc(f32, m * m);
    defer allocator.free(mat_in);
    const mat_weights = try allocator.alloc(f32, m * m);
    defer allocator.free(mat_weights);
    const mat_out = try allocator.alloc(f32, m * m);
    defer allocator.free(mat_out);
    @memset(mat_in, 0.05);
    @memset(mat_weights, 0.05);

    var nn_engine = zygos.wasi.WasiNnEngine.init(allocator);
    defer nn_engine.deinit();
    const graph_id = try nn_engine.load(std.mem.sliceAsBytes(mat_weights), .onnx, .gpu);
    const ctx_id = try nn_engine.initExecutionContext(graph_id);
    const nn_dims = [_]u32{ @intCast(m), @intCast(m) };
    try nn_engine.setInput(ctx_id, 0, &nn_dims, .f32, std.mem.sliceAsBytes(mat_in));

    const nn_cold_t0 = zygos.telemetry.getNsTimestamp();
    try nn_engine.computeAsync(ctx_id);
    _ = try nn_engine.getOutput(ctx_id, 0, std.mem.sliceAsBytes(mat_out));
    const nn_cold_ns = @max(1, zygos.telemetry.getNsTimestamp() -| nn_cold_t0);

    const nn_warm_t0 = zygos.telemetry.getNsTimestamp();
    for (0..4) |_| {
        try nn_engine.computeAsync(ctx_id);
        _ = try nn_engine.getOutput(ctx_id, 0, std.mem.sliceAsBytes(mat_out));
    }
    const nn_warm_ns = @max(1, zygos.telemetry.getNsTimestamp() -| nn_warm_t0);
    const nn_stats = nn_engine.backendCacheStats();
    std.debug.print(
        "[GPU-STRESS] WASI-NN Vulkan Persistent Cache: cold={d} ms | warm_avg={d} us | misses={d} | hits={d} | C[0]={d:.4}\n",
        .{ nn_cold_ns / 1_000_000, (nn_warm_ns / 4) / 1_000, nn_stats.misses, nn_stats.hits, mat_out[0] },
    );
    try std.testing.expectEqual(@as(usize, 5), nn_engine.hw_gpu_dispatches.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), nn_stats.misses);
    try std.testing.expectEqual(@as(usize, 4), nn_stats.hits);
    try std.testing.expect(mat_out[0] > 0.35);
}
