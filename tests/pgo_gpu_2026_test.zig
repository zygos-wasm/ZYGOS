const std = @import("std");
const zygos = @import("zygos");

test "PGO JIT - Profile-Guided Optimization Branch Profiling & Block Reordering" {
    const allocator = std.testing.allocator;

    var profiler = zygos.jit.pgo_profiler.PgoProfiler.init(allocator);
    defer profiler.deinit();

    // Record branch profiling: 100 true executions, 10 false executions (90.9% true ratio)
    for (0..100) |_| {
        try profiler.recordBranch(0, 1, true);
    }
    for (0..10) |_| {
        try profiler.recordBranch(0, 1, false);
    }

    const weights = profiler.getPgoBranchWeights(0, 1);
    try std.testing.expectEqual(@as(u32, 100), weights.true_weight);
    try std.testing.expectEqual(@as(u32, 10), weights.false_weight);

    var cfg = zygos.jit.ir.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const b0 = try cfg.newBlock();
    const b1 = try cfg.newBlock();
    const b2 = try cfg.newBlock();

    cfg.blocks.items[b1].successors[0] = b0;
    cfg.blocks.items[b1].successors[1] = b2;

    profiler.applyPgoBlockReordering(0, &cfg);

    // Verify successors were swapped to put the hot true branch (b2) as fallthrough successor[0]
    try std.testing.expectEqual(b2, cfg.blocks.items[b1].successors[0].?);
    try std.testing.expectEqual(b0, cfg.blocks.items[b1].successors[1].?);
}

test "GPU Native Codegen - WASM SIMD to PTX Assembly Lowering" {
    const allocator = std.testing.allocator;

    var gpu_engine = zygos.jit.gpu_ptx_spirv.GpuCodegenEngine.init(allocator, .nvidia_ptx);

    const ptx_code = try gpu_engine.lowerWasmToPtx(.f32_add, 3, 1, 2);
    defer allocator.free(ptx_code);

    try std.testing.expectEqualStrings("add.f32 %f3, %f1, %f2;", ptx_code);
}

test "GPU Native Codegen - WASM SIMD to Khronos SPIR-V Binary Lowering" {
    const allocator = std.testing.allocator;

    var gpu_engine = zygos.jit.gpu_ptx_spirv.GpuCodegenEngine.init(allocator, .khronos_spirv);

    const spirv_words = try gpu_engine.lowerWasmToSpirv(.f32_add);
    defer allocator.free(spirv_words);

    try std.testing.expect(spirv_words.len >= 5);
    try std.testing.expectEqual(@as(u32, 0x07230203), spirv_words[0]); // Magic header
}

test "GPU Native Codegen - WASM SIMD to WebGPU WGSL Compute Shader Lowering" {
    const allocator = std.testing.allocator;

    var gpu_engine = zygos.jit.gpu_ptx_spirv.GpuCodegenEngine.init(allocator, .webgpu_wgsl);

    const wgsl_code = try gpu_engine.lowerWasmToWgsl(.f32_add, 3, 1, 2);
    defer allocator.free(wgsl_code);

    try std.testing.expectEqualStrings("var v3: vec4<f32> = v1 + v2;", wgsl_code);
}
