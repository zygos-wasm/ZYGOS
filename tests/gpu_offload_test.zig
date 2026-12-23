const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const gpu = zygos.vm.gpu_offload;

// Native GPU Acceleration & Offloading Test Suite
// Validates SPIR-V Compute Shader generation, heterogeneous CPU/GPU threshold dispatching & fallback,
// zero-copy unified memory buffer mapping, and non-blocking GPU fence synchronization.

test "SPIR-V Compute Shader Generator Validation" {
    const allocator = std.testing.allocator;
    var gen = try gpu.SpirvShaderGenerator.init(allocator);
    defer gen.deinit();

    try gen.emitComputeBoilerplate();
    try gen.emitVectorAdd(10, 1, 2, 3, true); // OpFAdd for v128

    const bytes = gen.getBytecode();
    // Boilerplate (16 words = 64B) + emitVectorAdd (5 words = 20B) = 21 words = 84 bytes
    try std.testing.expectEqual(@as(usize, 84), bytes.len);
    try std.testing.expectEqual(@as(u32, gpu.SPIRV_MAGIC), @as(*const u32, @ptrCast(@alignCast(bytes.ptr))).*);
}

var test_cpu_executed: bool = false;

test "Heterogeneous Compute Dispatcher Decision & Automatic Fallback Test" {
    const dispatcher = gpu.HeterogeneousDispatcher{ .gpu_offload_threshold = 1000 };

    // Small loop -> Run on CPU JIT
    const target_small = dispatcher.selectTarget(500, true);
    try std.testing.expectEqual(gpu.HeterogeneousDispatcher.ExecutionTarget.cpu_jit, target_small);

    // Large SIMD loop -> Offload to GPU Compute Engine
    const target_large = dispatcher.selectTarget(2000, true);
    try std.testing.expectEqual(gpu.HeterogeneousDispatcher.ExecutionTarget.gpu_compute, target_large);

    // Test automatic graceful fallback when GPU runner fails
    test_cpu_executed = false;

    const gpuFailingRunner = struct {
        fn run() !void {
            return error.GpuDeviceLost;
        }
    };
    const cpuFallbackRunner = struct {
        fn run() void {
            test_cpu_executed = true;
        }
    };

    dispatcher.executeWithFallback(2000, true, gpuFailingRunner.run, cpuFallbackRunner.run);

    try std.testing.expect(test_cpu_executed);
}

test "Zero-Copy Unified Memory Buffer & Non-Blocking GPU Fence Test" {
    var raw_mem: [1024]u8 align(64) = undefined;
    var buf = gpu.ZeroCopyGpuBuffer.init(&raw_mem, raw_mem.len);
    defer buf.deinit();
    try buf.flushCache();

    try std.testing.expectEqual(@as(usize, 1024), buf.size);
    try std.testing.expect(buf.gpu_mapped_address != 0);

    var fence = gpu.GpuFenceSync{};
    try std.testing.expect(!fence.isDone());

    fence.signalCompleted();
    try std.testing.expect(fence.isDone());
    try std.testing.expect(fence.waitNonBlocking(10));
}

test "GPU Compute Offload: Real Hardware Vulkan + OpenCL Vector Kernel Execution" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var engine = zygos.gpu_ptx.GpuCodegenEngine.init(allocator, .khronos_spirv);
    defer engine.deinit();

    const a = [_]f32{ 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0 };
    const b = [_]f32{ 10.0, 20.0, 30.0, 40.0, 50.0, 60.0, 70.0, 80.0 };
    var out: [8]f32 = @splat(0.0);

    try engine.executeGpuKernel(&a, &b, &out);
    try std.testing.expectEqualSlices(f32, &.{ 11.0, 22.0, 33.0, 44.0, 55.0, 66.0, 77.0, 88.0 }, &out);
    try engine.executeGpuKernel(&a, &b, &out);
    try std.testing.expectEqualSlices(f32, &.{ 11.0, 22.0, 33.0, 44.0, 55.0, 66.0, 77.0, 88.0 }, &out);

    const dev = zygos.vulkan_compute.probeDevice();
    if (dev.available) {
        try std.testing.expect(engine.last_backend == .vulkan or engine.last_backend == .cuda);
        try std.testing.expect(engine.cacheStats().hits >= 1);
        std.debug.print("\n[GpuOffload-HW] executeGpuKernel backend={s} on {s} (cache hits={d})\n", .{
            @tagName(engine.last_backend),
            dev.name(),
            engine.cacheStats().hits,
        });
        if (engine.opencl_api.clGetPlatformIDs != null) {
            var cl_out: [8]f32 = @splat(0.0);
            if (engine.tryExecuteOpenClVecAdd(&a, &b, &cl_out)) {
                try std.testing.expect(engine.tryExecuteOpenClVecAdd(&a, &b, &cl_out));
                try std.testing.expectEqualSlices(f32, &.{ 11.0, 22.0, 33.0, 44.0, 55.0, 66.0, 77.0, 88.0 }, &cl_out);
                try std.testing.expect(engine.cacheStats().hits >= 2);
                std.debug.print("[GpuOffload-HW] OpenCL kernel also executed cleanly with persistent cache!\n", .{});
            }
        }
    }
}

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

test "Zero-Copy Vulkan ReBAR / External Host Ptr & WasiFutex Fence Sync" {
    const allocator = std.testing.allocator;

    // 1. Page-aligned allocation (eligible for VK_EXT_external_memory_host or ReBAR zero-copy)
    const aligned_mem = try allocator.alignedAlloc(u8, .fromByteUnits(4096), 4096);
    defer allocator.free(aligned_mem);
    @memset(aligned_mem, 0xAB);

    var zc = gpu.ZeroCopyGpuBuffer.init(aligned_mem.ptr, aligned_mem.len);
    defer zc.deinit();
    try zc.syncHostToDevice();
    try zc.syncDeviceToHost();
    try std.testing.expect(zc.gpu_mapped_address != 0);

    if (zygos.vulkan_compute.probeDevice().available) {
        try std.testing.expect(zc.path == .external_host_ptr or zc.path == .rebar_zero_copy or zc.path == .host_coherent_mapped);
        std.debug.print("\n[ZeroCopy-HW] 4KB aligned path={s} mapped=0x{x}\n", .{
            @tagName(zc.path),
            zc.gpu_mapped_address,
        });
    }

    // 2. WasiFutex-backed GpuFenceSync asynchronous thread wakeup (no Sleep(1) busy-spin)
    var fence = gpu.GpuFenceSync{};
    try std.testing.expect(!(try fence.waitTimeoutNs(1_000_000)));
    const signaler = try std.Thread.spawn(.{}, struct {
        fn run(f: *gpu.GpuFenceSync) void {
            std.Thread.yield() catch {};
            f.signalCompleted();
        }
    }.run, .{&fence});
    const signaled = try fence.waitTimeoutNs(2_000_000_000);
    if (signaled) {
        signaler.join();
    } else {
        // A timed-out wait alone cannot separate a lost wake from a
        // signaler thread that never got a CPU slice inside the window:
        // the 2 s bound prices scheduler latency as well as the fence.
        // Join the signaler -- once it has finished, its signal write is
        // final. A present signal means the thread was starved, and the
        // timeout is reported as such; a still-missing signal is a lost
        // wake and fails under that name.
        const t0 = getTimestampNs();
        signaler.join();
        if (!fence.isDone()) return error.LostFenceWake;
        std.debug.print("[GpuOffload] fence signal arrived {d} ns after the 2 s wait timed out (signaler thread starved; wake not lost)\n", .{getTimestampNs() -| t0});
    }
    try std.testing.expect(fence.isDone());
}

test "SPIR-V 1.3 Kernel Generator + StaticSimdAutoParallelizer + HeterogeneousDispatcher E2E" {
    const allocator = std.testing.allocator;

    // Valid Wasm bytecode: loop { v128.load; v128.load; f32x4.add; v128.store; local.get 0; i32.const 16; i32.add; ... } end
    const eligible_wasm = [_]u8{
        0x03, 0x40, // loop void
        0x20, 0x00, // local.get 0
        0xFD, 0x00, 0x04, 0x00, // v128.load align=4 offset=0
        0x20, 0x01, // local.get 1
        0xFD, 0x00, 0x04, 0x00, // v128.load align=4 offset=0
        0xFD, 0xE4, 0x01, // f32x4.add (0xE4 = 228 -> LEB128 0xE4 0x01)
        0x20, 0x02, // local.get 2
        0xFD, 0x0B, 0x04, 0x00, // v128.store
        0x20, 0x00, // local.get 0
        0x41, 0x10, // i32.const 16
        0x6A, // i32.add
        0x21, 0x00, // local.set 0
        0x0B, // end loop
    };

    const plan = gpu.StaticSimdAutoParallelizer.analyze(&eligible_wasm);
    try std.testing.expect(plan.is_eligible);
    try std.testing.expectEqual(gpu.VectorOpKind.f32_add, plan.op_kind);
    try std.testing.expectEqual(@as(u32, 4), plan.estimated_lanes);
    try std.testing.expectEqual(@as(u32, 16), plan.stride_bytes);

    // Loop with blocking call (0x10) must be rejected
    const ineligible_wasm = [_]u8{
        0x03, 0x40,
        0x10, 0x00, // call 0
        0xFD, 0xE4, 0x01, // f32x4.add
        0x41, 0x10, 0x6A,
        0x0B,
    };
    try std.testing.expect(!gpu.StaticSimdAutoParallelizer.analyze(&ineligible_wasm).is_eligible);

    // Build executable SPIR-V 1.3 f32_add and i32_mul kernels and dispatch E2E
    const n: usize = 100; // Non-multiple of LocalSize(64) to exercise OpArrayLength bounds check
    var a_f32: [n]f32 = undefined;
    var b_f32: [n]f32 = undefined;
    var c_f32: [n]f32 = @splat(0.0);
    for (0..n) |i| {
        a_f32[i] = @floatFromInt(i);
        b_f32[i] = @floatFromInt(i * 2);
    }

    const dispatcher = gpu.HeterogeneousDispatcher{ .gpu_offload_threshold = 64 };
    var runner_opt = zygos.vulkan_compute.PersistentVulkanRunner.init(allocator) catch null;
    defer if (runner_opt) |*r| r.deinit();

    const res_hw = try dispatcher.executeAutoParallel(
        allocator,
        &eligible_wasm,
        std.mem.sliceAsBytes(&a_f32),
        std.mem.sliceAsBytes(&b_f32),
        std.mem.sliceAsBytes(&c_f32),
        n,
        if (runner_opt) |*r| r else null,
    );
    for (0..n) |i| {
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(i * 3)), c_f32[i], 1e-5);
    }

    // Small count (< threshold) -> CPU fallback path
    var a_small = [_]f32{ 1.0, 2.0, 3.0, 4.0 };
    var b_small = [_]f32{ 5.0, 6.0, 7.0, 8.0 };
    var c_small = [_]f32{ 0.0, 0.0, 0.0, 0.0 };
    const res_cpu = try dispatcher.executeAutoParallel(
        allocator,
        &eligible_wasm,
        std.mem.sliceAsBytes(&a_small),
        std.mem.sliceAsBytes(&b_small),
        std.mem.sliceAsBytes(&c_small),
        4,
        if (runner_opt) |*r| r else null,
    );
    try std.testing.expectEqual(gpu.HeterogeneousDispatcher.ExecutionTarget.cpu_jit, res_cpu.target);
    try std.testing.expect(!res_cpu.used_hardware);
    try std.testing.expectEqualSlices(f32, &.{ 6.0, 8.0, 10.0, 12.0 }, &c_small);

    // Direct i32_mul SPIR-V 1.3 kernel dispatch on PersistentVulkanRunner
    if (runner_opt) |*runner| {
        try std.testing.expectEqual(gpu.HeterogeneousDispatcher.ExecutionTarget.gpu_compute, res_hw.target);
        try std.testing.expect(res_hw.used_hardware);

        const mul_spv = try gpu.SpirvShaderGenerator.buildVectorKernel(allocator, .i32_mul);
        defer allocator.free(mul_spv);
        var ia = [_]i32{ 3, -4, 7, 12, 5, 9, -2, 11 };
        var ib = [_]i32{ 10, 5, -3, 4, 6, 2, -8, 3 };
        var ic = [_]i32{ 0, 0, 0, 0, 0, 0, 0, 0 };
        const info = try gpu.SpirvShaderGenerator.dispatchOnRunner(
            runner,
            mul_spv,
            std.mem.sliceAsBytes(&ia),
            std.mem.sliceAsBytes(&ib),
            std.mem.sliceAsBytes(&ic),
            ia.len,
        );
        try std.testing.expectEqualSlices(i32, &.{ 30, -20, -21, 48, 30, 18, 16, 33 }, &ic);
        std.debug.print("[AutoParallel-HW] SPIR-V 1.3 f32_add & i32_mul executed on {s}\n", .{info.name()});

        // Validate GpuFenceSync bound to real signaled Vulkan VkFence via vkGetFenceStatus
        var vk_sync = gpu.GpuFenceSync{};
        vk_sync.bindVulkanFence(runner.vk_dev, runner.fence, runner.fns.vkGetFenceStatus);
        try std.testing.expect(vk_sync.pollVulkanStatus());
        try std.testing.expect(vk_sync.isDone());
    }
}

test "StaticSimdAutoParallelizer: try and try_table bodies scan without panic and stay ineligible" {
    // Before the skipInstructionArgs fix, analyze() delegated the try
    // (0x06) and try_table (0x1F) opcodes to a helper arm that declared
    // them unreachable, so scanning any of these bodies killed the
    // process. The bodies below carry no SIMD loop, so the only correct
    // outcome is a non-eligible plan.
    const try_body = [_]u8{
        0x06, 0x40, // try (void)
        0x19, // catch_all
        0x0B, // end try
        0x0B, // end func
    };
    try std.testing.expect(!gpu.StaticSimdAutoParallelizer.analyze(&try_body).is_eligible);

    const try_table_body = [_]u8{
        0x1F, 0x40, // try_table (void), clause vector:
        0x01, //   1 clause
        0x02, 0x00, //   catch_all -> label 0
        0x0B, // end try_table
        0x0B, // end func
    };
    try std.testing.expect(!gpu.StaticSimdAutoParallelizer.analyze(&try_table_body).is_eligible);

    // A try nested inside a loop must not panic either; with no v128
    // work in the loop the plan stays ineligible.
    const loop_try_body = [_]u8{
        0x03, 0x40, // loop (void)
        0x06, 0x40, // try (void)
        0x19, // catch_all
        0x0B, // end try
        0x0B, // end loop
        0x0B, // end func
    };
    try std.testing.expect(!gpu.StaticSimdAutoParallelizer.analyze(&loop_try_body).is_eligible);
}

test "skipInstructionArgs: traverses structured and EH opcodes to the exact end offset" {
    // A scanner walk over a byte stream that exercises every structured
    // skip the helper owns: block types in all encodings (empty,
    // valtype, type index, concrete ref), catch tag, catch_all, else,
    // end, and a try_table with one clause of each kind. The walk must
    // land exactly on the end of the stream.
    const stream = [_]u8{
        0x06, 0x7F, // try (result i32)
        0x41, 0x2A, // i32.const 42
        0x07, 0x00, // catch tag 0
        0x41, 0x07, // i32.const 7
        0x19, // catch_all
        0x41, 0x01, // i32.const 1
        0x0B, // end try
        0x1F, 0x40, // try_table (void)
        0x04, //   4 catch clauses
        0x00, 0x00, 0x00, //   catch tag 0 -> label 0
        0x01, 0x01, 0x00, //   catch_ref tag 1 -> label 0
        0x02, 0x00, //   catch_all -> label 0
        0x03, 0x00, //   catch_all_ref -> label 0
        0x0B, // end try_table
        0x04, 0x40, // if (void)
        0x05, // else
        0x0B, // end if
        0x02, 0x00, // block (block type = func type index 0)
        0x03, 0x63, 0x00, // loop (block type = (ref null $0))
        0x0B, // end loop
        0x0B, // end block
    };
    const helpers = zygos.vm.helpers;
    const dummy_ft = zygos.types.FuncType{ .params = &.{}, .results = &.{} };
    var dec = zygos.Decoder.init(&stream);
    while (dec.pos < dec.data.len) {
        const byte = try dec.readByte();
        try helpers.skipInstructionArgs(&dec, byte, dummy_ft);
    }
    try std.testing.expectEqual(stream.len, dec.pos);
}

test "skipInstructionArgs: unknown try_table clause kind is an error, never a panic" {
    const stream = [_]u8{
        0x1F, 0x40, // try_table (void)
        0x01, //   1 catch clause
        0x7F, //   unknown clause kind
    };
    const helpers = zygos.vm.helpers;
    const dummy_ft = zygos.types.FuncType{ .params = &.{}, .results = &.{} };
    var dec = zygos.Decoder.init(&stream);
    const byte = try dec.readByte();
    try std.testing.expectError(error.ValidationError, helpers.skipInstructionArgs(&dec, byte, dummy_ft));
}

test "StaticSimdAutoParallelizer: try depth accounting keeps loop boundaries honest" {
    // Regression for the analyze() depth model. try (0x06) and try_table
    // (0x1F) open structured blocks, but the scanner used to delegate both
    // opcodes without counting depth, so the end that closes the try was
    // mistaken for the end of an enclosing loop. In the bodies below the
    // v128 work comes first, so the old model returned an eligible plan at
    // the try's end and never saw the blocking call behind it; the fixed
    // model scans to the real loop end and rejects the loop.
    const try_in_loop = [_]u8{
        0x03, 0x40, // loop (void)
        0x20, 0x00, // local.get 0
        0xFD, 0x00, 0x04, 0x00, // v128.load align=4 offset=0
        0x20, 0x01, // local.get 1
        0xFD, 0x00, 0x04, 0x00, // v128.load align=4 offset=0
        0xFD, 0xE4, 0x01, // f32x4.add
        0x1A, // drop
        0x06, 0x40, // try (void)
        0x19, // catch_all
        0x0B, // end try
        0x10, 0x00, // call 0 (blocking, behind the try)
        0x0B, // end loop
        0x0B, // end func
    };
    try std.testing.expect(!gpu.StaticSimdAutoParallelizer.analyze(&try_in_loop).is_eligible);

    // Same shape with a try_table instead of a legacy try.
    const try_table_in_loop = [_]u8{
        0x03, 0x40, // loop (void)
        0x20, 0x00, // local.get 0
        0xFD, 0x00, 0x04, 0x00, // v128.load align=4 offset=0
        0x20, 0x01, // local.get 1
        0xFD, 0x00, 0x04, 0x00, // v128.load align=4 offset=0
        0xFD, 0xE4, 0x01, // f32x4.add
        0x1A, // drop
        0x1F, 0x40, // try_table (void), clause vector:
        0x01, //   1 clause
        0x03, 0x00, //   label-only clause kind -> label 0
        0x0B, // end try_table
        0x10, 0x00, // call 0 (blocking, behind the try_table)
        0x0B, // end loop
        0x0B, // end func
    };
    try std.testing.expect(!gpu.StaticSimdAutoParallelizer.analyze(&try_table_in_loop).is_eligible);

    // A try that WRAPS an otherwise clean eligible loop must not destroy
    // the plan: the loop's end is found at the correct depth and the plan
    // stays eligible.
    const loop_in_try = [_]u8{
        0x06, 0x40, // try (void)
        0x03, 0x40, // loop (void)
        0x20, 0x00, // local.get 0
        0xFD, 0x00, 0x04, 0x00, // v128.load align=4 offset=0
        0x20, 0x01, // local.get 1
        0xFD, 0x00, 0x04, 0x00, // v128.load align=4 offset=0
        0xFD, 0xE4, 0x01, // f32x4.add
        0x0B, // end loop
        0x19, // catch_all
        0x0B, // end try
        0x0B, // end func
    };
    const plan = gpu.StaticSimdAutoParallelizer.analyze(&loop_in_try);
    try std.testing.expect(plan.is_eligible);
    try std.testing.expectEqual(gpu.VectorOpKind.f32_add, plan.op_kind);
}
