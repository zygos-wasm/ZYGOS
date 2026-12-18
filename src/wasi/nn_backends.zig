const std = @import("std");
const builtin = @import("builtin");
const webgpu = @import("webgpu.zig");
const vulkan_compute = @import("vulkan_compute.zig");
const vulkan_cache = @import("vulkan_cache.zig");
const gpu_codegen = @import("../jit/gpu_ptx_spirv.zig");
const gpu_runtime_cache = @import("../jit/gpu_runtime_cache.zig");
const nn_runtimes = @import("nn_runtimes.zig");
const BlockingMutex = @import("../module.zig").BlockingMutex;

pub const AcceleratorUsed = enum {
    cpu_simd,
    vulkan_gpu,
    cuda_ptx,
    tensorrt_runtime,
    onnx_runtime,
    openvino_runtime,
    coreml_metal,
};

pub const tryOnnxRuntimeRun = nn_runtimes.tryOnnxRuntimeRun;
pub const tryOpenVinoRun = nn_runtimes.tryOpenVinoRun;

pub const RuntimeProbeResult = struct {
    available: bool = false,
    lib_name: []const u8 = "",
};

fn tryOpenAny(comptime names: []const [*:0]const u8) bool {
    if (comptime builtin.os.tag == .windows) {
        const kernel32 = struct {
            pub extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
            pub extern "kernel32" fn FreeLibrary(hLibModule: *anyopaque) callconv(.winapi) i32;
        };
        inline for (names) |n| {
            if (kernel32.LoadLibraryA(n)) |h| {
                _ = kernel32.FreeLibrary(h);
                return true;
            }
        }
        return false;
    } else if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        inline for (names) |n| {
            if (std.DynLib.open(std.mem.span(n))) |lib| {
                var mut_lib = lib;
                mut_lib.close();
                return true;
            } else |_| {}
        }
        return false;
    }
    return false;
}

pub fn probeTensorRt() bool {
    return switch (builtin.os.tag) {
        .windows => tryOpenAny(&.{ "nvinfer_10.dll", "nvinfer_8.dll", "nvinfer.dll" }),
        .linux => tryOpenAny(&.{ "libnvinfer.so.10", "libnvinfer.so.8", "libnvinfer.so" }),
        else => false,
    };
}

pub fn probeOnnxRuntime() bool {
    return switch (builtin.os.tag) {
        .windows => tryOpenAny(&.{"onnxruntime.dll"}),
        .linux => tryOpenAny(&.{ "libonnxruntime.so.1", "libonnxruntime.so" }),
        .macos => tryOpenAny(&.{"libonnxruntime.dylib"}),
        else => false,
    };
}

pub fn probeOpenVino() bool {
    return switch (builtin.os.tag) {
        .windows => tryOpenAny(&.{"openvino_c.dll"}),
        .linux => tryOpenAny(&.{ "libopenvino_c.so", "libopenvino.so" }),
        .macos => tryOpenAny(&.{"libopenvino_c.dylib"}),
        else => false,
    };
}

pub fn probeCoreMl() bool {
    if (comptime builtin.os.tag != .macos) return false;
    return tryOpenAny(&.{ "/System/Library/Frameworks/CoreML.framework/CoreML", "/System/Library/Frameworks/Accelerate.framework/Accelerate" });
}

/// Dispatches dense `C = SiLU(A * B)` on physical Vulkan GPU using `SpirvCompiler`.
/// Falls back cleanly to CPU only when Vulkan hardware is unavailable or shader compilation fails.
pub fn tryVulkanGemmSilu(
    allocator: std.mem.Allocator,
    m: usize,
    n: usize,
    k: usize,
    a: []const f32,
    b: []const f32,
    out_c: []f32,
) !vulkan_compute.DeviceInfo {
    const wgsl_src = try std.fmt.allocPrint(
        allocator,
        \\@group(0) @binding(0) var<storage, read> a: array<f32>;
        \\@group(0) @binding(1) var<storage, read> b: array<f32>;
        \\@group(0) @binding(2) var<storage, read_write> c: array<f32>;
        \\@compute @workgroup_size(1, 1, 1)
        \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {{
        \\    let row = id.y;
        \\    let col = id.x;
        \\    var sum: f32 = 0.0;
        \\    for (var p: u32 = 0u; p < {d}u; p = p + 1u) {{
        \\        sum = sum + a[row * {d}u + p] * b[p * {d}u + col];
        \\    }}
        \\    c[row * {d}u + col] = sum;
        \\}}
    ,
        .{ k, k, n, n },
    );
    defer allocator.free(wgsl_src);

    var parser = try webgpu.WgslParser.init(allocator, wgsl_src);
    var ast_mod = try parser.parseModule();
    defer ast_mod.deinit();

    var spirv_comp = webgpu.SpirvCompiler.init(allocator);
    defer spirv_comp.deinit();
    const spirv_bytes = try spirv_comp.compileWgsl(&ast_mod);

    const a_bytes = try allocator.dupe(u8, std.mem.sliceAsBytes(a));
    defer allocator.free(a_bytes);
    const b_bytes = try allocator.dupe(u8, std.mem.sliceAsBytes(b));
    defer allocator.free(b_bytes);
    const c_bytes = try allocator.alloc(u8, out_c.len * @sizeOf(f32));
    defer allocator.free(c_bytes);
    @memset(c_bytes, 0);

    var vk_bindings = [_]vulkan_compute.ComputeBinding{
        .{ .group = 0, .binding = 0, .data = a_bytes },
        .{ .group = 0, .binding = 1, .data = b_bytes },
        .{ .group = 0, .binding = 2, .data = c_bytes },
    };

    const info = try vulkan_compute.executeSpirvCompute(
        allocator,
        spirv_bytes,
        "main",
        &vk_bindings,
        @intCast(n),
        @intCast(m),
        1,
    );

    const out_bytes = std.mem.sliceAsBytes(out_c);
    @memcpy(out_bytes, c_bytes);
    for (out_c) |*val| {
        const clamped = std.math.clamp(val.*, -80.0, 80.0);
        val.* = val.* / (1.0 + std.math.exp(-clamped));
    }
    return info;
}

/// Dispatches dense `C = SiLU(A * B)` on NVIDIA CUDA GPU via Driver API PTX kernel (`cuLaunchKernel`).
pub fn tryCudaGemmSilu(
    m: usize,
    n: usize,
    k: usize,
    a: []const f32,
    b: []const f32,
    out_c: []f32,
) bool {
    var api = gpu_codegen.CudaDriverApi.load();
    defer api.deinit();

    const cuInit = api.cuInit orelse return false;
    const cuDeviceGet = api.cuDeviceGet orelse return false;
    const cuCtxCreate = api.cuCtxCreate orelse return false;
    const cuMemAlloc = api.cuMemAlloc orelse return false;
    const cuMemcpyHtoD = api.cuMemcpyHtoD orelse return false;
    const cuMemcpyDtoH = api.cuMemcpyDtoH orelse return false;
    const cuModuleLoadData = api.cuModuleLoadData orelse return false;
    const cuModuleGetFunction = api.cuModuleGetFunction orelse return false;
    const cuLaunchKernel = api.cuLaunchKernel orelse return false;
    if (m == 0 or n == 0 or k == 0) return false;
    if (cuInit(0) != 0) return false;

    var dev: c_int = 0;
    if (cuDeviceGet(&dev, 0) != 0) return false;
    var ctx: ?*anyopaque = null;
    if (cuCtxCreate(&ctx, 0, dev) != 0 or ctx == null) return false;
    defer if (api.cuCtxDestroy) |d| {
        _ = d(ctx);
    };

    var d_a: u64 = 0;
    var d_b: u64 = 0;
    var d_c: u64 = 0;
    var ok_a = false;
    var ok_b = false;
    var ok_c = false;
    defer if (api.cuMemFree) |f| {
        if (ok_c) _ = f(d_c);
        if (ok_b) _ = f(d_b);
        if (ok_a) _ = f(d_a);
    };
    ok_a = cuMemAlloc(&d_a, a.len * @sizeOf(f32)) == 0;
    if (ok_a) ok_b = cuMemAlloc(&d_b, b.len * @sizeOf(f32)) == 0;
    if (ok_b) ok_c = cuMemAlloc(&d_c, out_c.len * @sizeOf(f32)) == 0;
    if (!(ok_a and ok_b and ok_c)) return false;

    if (cuMemcpyHtoD(d_a, a.ptr, a.len * @sizeOf(f32)) != 0) return false;
    if (cuMemcpyHtoD(d_b, b.ptr, b.len * @sizeOf(f32)) != 0) return false;

    const ptx_gemm =
        \\.version 7.0
        \\.target sm_50
        \\.address_size 64
        \\.visible .entry gemm_raw(
        \\    .param .u64 pa, .param .u64 pb, .param .u64 pc,
        \\    .param .u32 pm, .param .u32 pn, .param .u32 pk
        \\) {
        \\    .reg .b32 %r<8>; .reg .f32 %f<5>; .reg .b64 %rd<10>; .reg .pred %p<4>;
        \\    mov.u32 %r0, %ctaid.x;
        \\    mov.u32 %r1, %ctaid.y;
        \\    ld.param.u32 %r2, [pm];
        \\    ld.param.u32 %r3, [pn];
        \\    ld.param.u32 %r4, [pk];
        \\    setp.ge.u32 %p0, %r1, %r2;
        \\    setp.ge.u32 %p1, %r0, %r3;
        \\    @%p0 bra END;
        \\    @%p1 bra END;
        \\    ld.param.u64 %rd0, [pa];
        \\    ld.param.u64 %rd1, [pb];
        \\    ld.param.u64 %rd2, [pc];
        \\    mov.f32 %f0, 0f00000000;
        \\    mov.u32 %r5, 0;
        \\LOOP:
        \\    setp.ge.u32 %p2, %r5, %r4;
        \\    @%p2 bra STORE;
        \\    mad.lo.u32 %r6, %r1, %r4, %r5;
        \\    mad.lo.u32 %r7, %r5, %r3, %r0;
        \\    mul.wide.u32 %rd3, %r6, 4;
        \\    mul.wide.u32 %rd4, %r7, 4;
        \\    add.u64 %rd5, %rd0, %rd3;
        \\    add.u64 %rd6, %rd1, %rd4;
        \\    ld.global.f32 %f1, [%rd5];
        \\    ld.global.f32 %f2, [%rd6];
        \\    fma.rn.f32 %f0, %f1, %f2, %f0;
        \\    add.u32 %r5, %r5, 1;
        \\    bra LOOP;
        \\STORE:
        \\    mad.lo.u32 %r6, %r1, %r3, %r0;
        \\    mul.wide.u32 %rd7, %r6, 4;
        \\    add.u64 %rd8, %rd2, %rd7;
        \\    st.global.f32 [%rd8], %f0;
        \\END:
        \\    ret;
        \\}
    ;

    var hmod: ?*anyopaque = null;
    if (cuModuleLoadData(&hmod, ptx_gemm) != 0 or hmod == null) return false;
    defer if (api.cuModuleUnload) |u| {
        _ = u(hmod);
    };
    var hfunc: ?*anyopaque = null;
    if (cuModuleGetFunction(&hfunc, hmod, "gemm_raw") != 0) return false;

    var mu: u32 = @intCast(m);
    var nu: u32 = @intCast(n);
    var ku: u32 = @intCast(k);
    var args = [_]?*anyopaque{ &d_a, &d_b, &d_c, &mu, &nu, &ku };
    if (cuLaunchKernel(hfunc, nu, mu, 1, 1, 1, 1, 0, null, &args, null) != 0) return false;
    if (cuMemcpyDtoH(out_c.ptr, d_c, out_c.len * @sizeOf(f32)) != 0) return false;

    for (out_c) |*val| {
        const clamped = std.math.clamp(val.*, -80.0, 80.0);
        val.* = val.* / (1.0 + std.math.exp(-clamped));
    }
    return true;
}

/// Calls Apple `Accelerate.framework` (`cblas_sgemm`, which routes to Apple AMX on M-series silicon)
/// when available on macOS ARM64; returns `false` on other platforms so callers fall back cleanly.
pub fn tryAppleAccelerateSgemm(
    m: usize,
    n: usize,
    k: usize,
    a: []align(1) const f32,
    b: []align(1) const f32,
    c: []align(1) f32,
    bias: ?[]align(1) const f32,
) bool {
    if (comptime builtin.os.tag != .macos) return false;
    var lib = std.DynLib.open("/System/Library/Frameworks/Accelerate.framework/Accelerate") catch return false;
    defer lib.close();

    const CblasSgemmFn = *const fn (
        order: c_int,
        trans_a: c_int,
        trans_b: c_int,
        m: c_int,
        n: c_int,
        k: c_int,
        alpha: f32,
        a: [*]const f32,
        lda: c_int,
        b: [*]const f32,
        ldb: c_int,
        beta: f32,
        c: [*]f32,
        ldc: c_int,
    ) callconv(.c) void;

    const sgemm = lib.lookup(CblasSgemmFn, "cblas_sgemm") orelse return false;
    const mi = std.math.cast(c_int, m) orelse return false;
    const ni = std.math.cast(c_int, n) orelse return false;
    const ki = std.math.cast(c_int, k) orelse return false;
    if (mi <= 0 or ni <= 0 or ki <= 0) return false;

    const page_alloc = std.heap.page_allocator;
    const a_buf = page_alloc.alloc(f32, m * k) catch return false;
    defer page_alloc.free(a_buf);
    const b_buf = page_alloc.alloc(f32, k * n) catch return false;
    defer page_alloc.free(b_buf);
    const c_buf = page_alloc.alloc(f32, m * n) catch return false;
    defer page_alloc.free(c_buf);

    for (a_buf, 0..) |*dst, idx| dst.* = a[idx];
    for (b_buf, 0..) |*dst, idx| dst.* = b[idx];
    @memset(c_buf, 0);

    sgemm(101, 111, 111, mi, ni, ki, 1.0, a_buf.ptr, ki, b_buf.ptr, ni, 0.0, c_buf.ptr, ni);
    if (bias) |bs| {
        for (0..m) |row| {
            for (0..n) |col| {
                c[row * n + col] = c_buf[row * n + col] + bs[col];
            }
        }
    } else {
        for (c_buf, 0..) |val, idx| c[idx] = val;
    }
    return true;
}

/// Applies the SiLU activation to GEMM results in place: each value is
/// clamped to [-80, 80] for the exponential and mapped through
/// x / (1 + exp(-x)). Every GEMM+SiLU dispatch path in this module
/// applies this epilogue to its output; the Vulkan and CUDA paths run
/// the same loop after copying results back to host memory, and the
/// Apple Accelerate path runs it on the sgemm output, which carries no
/// activation of its own.
pub fn applySiluEpilogue(out_c: []f32) void {
    for (out_c) |*val| {
        const clamped = std.math.clamp(val.*, -80.0, 80.0);
        val.* = val.* / (1.0 + std.math.exp(-clamped));
    }
}

/// Dispatches native NN graph runtime (ONNX Runtime / OpenVINO) first when applicable.
pub fn tryRunSerializedGraph(
    allocator: std.mem.Allocator,
    encoding_int: u8,
    prefer_gpu: bool,
    model_bytes: []const u8,
    dimensions: []const u32,
    in_floats: []const f32,
    out_floats: []f32,
) ?AcceleratorUsed {
    if (encoding_int == 1) {
        if (tryOnnxRuntimeRun(allocator, model_bytes, dimensions, in_floats, out_floats)) return .onnx_runtime;
    } else if (encoding_int == 0) {
        if (tryOpenVinoRun(allocator, model_bytes, dimensions, in_floats, out_floats, prefer_gpu)) return .openvino_runtime;
    }
    return null;
}

/// Dispatches dense `C = SiLU(A * B)` across CUDA PTX -> Vulkan SPIR-V -> Apple Accelerate AMX.
pub fn tryRunGemmSiluAccelerated(
    allocator: std.mem.Allocator,
    target_int: u8,
    m: usize,
    n: usize,
    k: usize,
    a: []const f32,
    b: []const f32,
    out_c: []f32,
) ?AcceleratorUsed {
    if (target_int == 4 or target_int == 1 or target_int == 3) {
        if (tryCudaGemmSilu(m, n, k, a, b, out_c)) return .cuda_ptx;
    }
    if (target_int != 0) {
        if (tryVulkanGemmSilu(allocator, m, n, k, a, b, out_c)) |_| {
            return .vulkan_gpu;
        } else |_| {}
    }
    if (target_int == 5) {
        if (tryAppleAccelerateSgemm(m, n, k, a, b, out_c, null)) {
            applySiluEpilogue(out_c);
            return .coreml_metal;
        }
    }
    return null;
}

/// Persistent WASI-NN accelerator cache owning compiled Vulkan SPIR-V pipelines,
/// CUDA PTX modules, and ONNX Runtime / OpenVINO inference sessions across runs.
pub const NnBackendCache = struct {
    allocator: std.mem.Allocator,
    mutex: BlockingMutex = .{},
    vk_runner: ?vulkan_cache.PersistentVulkanRunner = null,
    vk_failed: bool = false,
    vk_spirv_cache: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    cuda_runner: ?gpu_runtime_cache.PersistentCudaRunner = null,
    cuda_failed: bool = false,
    runtimes: nn_runtimes.PersistentNnRuntimes,

    pub fn init(allocator: std.mem.Allocator) NnBackendCache {
        return .{
            .allocator = allocator,
            .runtimes = nn_runtimes.PersistentNnRuntimes.init(allocator),
        };
    }

    pub fn deinit(self: *NnBackendCache) void {
        self.mutex.lock();
        var spv_it = self.vk_spirv_cache.valueIterator();
        while (spv_it.next()) |bytes| {
            self.allocator.free(bytes.*);
        }
        self.vk_spirv_cache.deinit(self.allocator);
        if (self.vk_runner) |*vr| vr.deinit();
        if (self.cuda_runner) |*cr| cr.deinit();
        self.mutex.unlock();
        self.runtimes.deinit();
    }

    pub const CacheStats = struct { hits: usize, misses: usize };

    pub fn cacheStats(self: *NnBackendCache) CacheStats {
        self.mutex.lock();
        var hits = self.runtimes.cache_hits.load(.acquire);
        var misses = self.runtimes.cache_misses.load(.acquire);
        if (self.vk_runner) |*vr| {
            hits += vr.cache_hits.load(.acquire);
            misses += vr.cache_misses.load(.acquire);
        }
        if (self.cuda_runner) |*cr| {
            hits += cr.cache_hits.load(.acquire);
            misses += cr.cache_misses.load(.acquire);
        }
        self.mutex.unlock();
        return .{ .hits = hits, .misses = misses };
    }

    pub fn runSerializedGraph(
        self: *NnBackendCache,
        encoding_int: u8,
        prefer_gpu: bool,
        model_bytes: []const u8,
        dimensions: []const u32,
        in_floats: []const f32,
        out_floats: []f32,
    ) ?AcceleratorUsed {
        if (encoding_int == 1) {
            if (self.runtimes.tryRunOnnx(model_bytes, dimensions, in_floats, out_floats)) return .onnx_runtime;
        } else if (encoding_int == 0) {
            if (self.runtimes.tryRunOpenVino(model_bytes, dimensions, in_floats, out_floats, prefer_gpu)) return .openvino_runtime;
        }
        return null;
    }

    fn getOrCompileGemmSpirvLocked(self: *NnBackendCache, m: usize, n: usize, k: usize) ![]const u8 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&m));
        hasher.update(std.mem.asBytes(&n));
        hasher.update(std.mem.asBytes(&k));
        const key = hasher.final();
        if (self.vk_spirv_cache.get(key)) |spv| return spv;

        const wgsl_src = try std.fmt.allocPrint(
            self.allocator,
            \\@group(0) @binding(0) var<storage, read> a: array<f32>;
            \\@group(0) @binding(1) var<storage, read> b: array<f32>;
            \\@group(0) @binding(2) var<storage, read_write> c: array<f32>;
            \\@compute @workgroup_size(1, 1, 1)
            \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {{
            \\    let row = id.y;
            \\    let col = id.x;
            \\    var sum: f32 = 0.0;
            \\    for (var p: u32 = 0u; p < {d}u; p = p + 1u) {{
            \\        sum = sum + a[row * {d}u + p] * b[p * {d}u + col];
            \\    }}
            \\    c[row * {d}u + col] = sum;
            \\}}
        ,
            .{ k, k, n, n },
        );
        defer self.allocator.free(wgsl_src);

        var parser = try webgpu.WgslParser.init(self.allocator, wgsl_src);
        var ast_mod = try parser.parseModule();
        defer ast_mod.deinit();

        var spirv_comp = webgpu.SpirvCompiler.init(self.allocator);
        defer spirv_comp.deinit();
        const raw_spv = try spirv_comp.compileWgsl(&ast_mod);
        const duped_spv = try self.allocator.dupe(u8, raw_spv);
        errdefer self.allocator.free(duped_spv);
        try self.vk_spirv_cache.put(self.allocator, key, duped_spv);
        return duped_spv;
    }

    pub fn runGemmSiluAccelerated(
        self: *NnBackendCache,
        target_int: u8,
        m: usize,
        n: usize,
        k: usize,
        a: []const f32,
        b: []const f32,
        out_c: []f32,
    ) ?AcceleratorUsed {
        if (target_int == 4 or target_int == 1 or target_int == 3) {
            self.mutex.lock();
            if (self.cuda_runner == null and !self.cuda_failed) {
                self.cuda_runner = gpu_runtime_cache.PersistentCudaRunner.init(self.allocator) catch blk: {
                    self.cuda_failed = true;
                    break :blk null;
                };
            }
            const cur_ptr: ?*gpu_runtime_cache.PersistentCudaRunner = if (self.cuda_runner) |*cr| cr else null;
            self.mutex.unlock();
            if (cur_ptr) |cr| {
                if (cr.executeGemmSilu(m, n, k, a, b, out_c)) |_| return .cuda_ptx else |_| {}
            }
        }
        if (target_int != 0) {
            self.mutex.lock();
            const vk_ok = blk: {
                if (self.vk_runner == null and !self.vk_failed) {
                    self.vk_runner = vulkan_cache.PersistentVulkanRunner.init(self.allocator) catch init_fail: {
                        self.vk_failed = true;
                        break :init_fail null;
                    };
                }
                const vr = &(self.vk_runner orelse break :blk false);
                const spv_bytes = self.getOrCompileGemmSpirvLocked(m, n, k) catch break :blk false;
                const a_bytes = self.allocator.dupe(u8, std.mem.sliceAsBytes(a)) catch break :blk false;
                defer self.allocator.free(a_bytes);
                const b_bytes = self.allocator.dupe(u8, std.mem.sliceAsBytes(b)) catch break :blk false;
                defer self.allocator.free(b_bytes);
                const c_bytes = self.allocator.alloc(u8, out_c.len * @sizeOf(f32)) catch break :blk false;
                defer self.allocator.free(c_bytes);
                @memset(c_bytes, 0);

                var vk_bindings = [_]vulkan_compute.ComputeBinding{
                    .{ .group = 0, .binding = 0, .data = a_bytes },
                    .{ .group = 0, .binding = 1, .data = b_bytes },
                    .{ .group = 0, .binding = 2, .data = c_bytes },
                };
                _ = vr.executeComputeBurst(spv_bytes, "main", &vk_bindings, @intCast(n), @intCast(m), 1, 1) catch break :blk false;
                @memcpy(std.mem.sliceAsBytes(out_c), c_bytes);
                for (out_c) |*val| {
                    const clamped = std.math.clamp(val.*, -80.0, 80.0);
                    val.* = val.* / (1.0 + std.math.exp(-clamped));
                }
                break :blk true;
            };
            self.mutex.unlock();
            if (vk_ok) return .vulkan_gpu;
        }
        if (target_int == 5) {
            if (tryAppleAccelerateSgemm(m, n, k, a, b, out_c, null)) {
                applySiluEpilogue(out_c);
                return .coreml_metal;
            }
        }
        return null;
    }
};

/// Weights of a graph already quantized to int8, with the scale used.
pub const QuantizedWeights = struct {
    weights: []i8,
    scale: f32,
};

/// Quantizes the f32 weights (little-endian) of a graph to int8 with the
/// WeightQuantizer, with the scale derived from the largest absolute weight.
/// Returns null when there is nothing to quantize or memory runs out.
pub fn quantizeGraphWeights(allocator: std.mem.Allocator, bytes: []const u8) ?QuantizedWeights {
    if (bytes.len < @sizeOf(f32)) return null;
    const n = bytes.len / @sizeOf(f32);
    const floats = allocator.alloc(f32, n) catch return null;
    defer allocator.free(floats);
    var max_abs: f32 = 0;
    for (0..n) |i| {
        floats[i] = @bitCast(std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little));
        if (std.math.isFinite(floats[i])) max_abs = @max(max_abs, @abs(floats[i]));
    }
    if (max_abs == 0) return null;
    const out = allocator.alloc(i8, n) catch return null;
    const scale = max_abs / 127.0;
    wasi_nn_accel.WeightQuantizer.quantizeFp32ToInt8(floats, out, scale);
    return .{ .weights = out, .scale = scale };
}

const wasi_nn_accel = @import("../jit/wasi_nn_accel.zig");
