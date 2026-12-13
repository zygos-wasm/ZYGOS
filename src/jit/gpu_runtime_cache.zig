const std = @import("std");
const gpu_api = @import("gpu_ptx_spirv.zig");
const BlockingMutex = @import("../module.zig").BlockingMutex;

const CachedOpenClKernel = struct {
    prog: *anyopaque,
    kern: *anyopaque,
};

/// Thread-safe persistent OpenCL runner caching GPU context, command queue,
/// compiled OpenCL programs/kernels, and reusable device buffers across calls.
pub const PersistentOpenClRunner = struct {
    allocator: std.mem.Allocator,
    api: gpu_api.OpenClDriverApi,
    dev: *anyopaque,
    ctx: *anyopaque,
    queue: *anyopaque,
    buf_a: ?*anyopaque = null,
    buf_b: ?*anyopaque = null,
    buf_out: ?*anyopaque = null,
    buf_cap_bytes: usize = 0,
    mutex: BlockingMutex = .{},
    kernels: std.AutoHashMapUnmanaged(u64, CachedOpenClKernel) = .empty,
    cache_hits: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    cache_misses: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    pub fn init(allocator: std.mem.Allocator) !PersistentOpenClRunner {
        var api = gpu_api.OpenClDriverApi.load();
        errdefer api.deinit();

        const getPlats = api.clGetPlatformIDs orelse return error.OpenClUnavailable;
        const getDevs = api.clGetDeviceIDs orelse return error.OpenClUnavailable;
        const createCtx = api.clCreateContext orelse return error.OpenClUnavailable;
        const createQ = api.clCreateCommandQueue orelse return error.OpenClUnavailable;
        if (api.clCreateBuffer == null or api.clCreateProgramWithSource == null or
            api.clBuildProgram == null or api.clCreateKernel == null or
            api.clSetKernelArg == null or api.clEnqueueNDRangeKernel == null or
            api.clEnqueueReadBuffer == null or api.clFinish == null or
            api.clReleaseKernel == null or api.clReleaseProgram == null or
            api.clReleaseCommandQueue == null or api.clReleaseMemObject == null or
            api.clReleaseContext == null)
        {
            return error.OpenClUnavailable;
        }

        var plats: [4]?*anyopaque = @splat(null);
        var n_plats: u32 = 0;
        if (getPlats(4, &plats, &n_plats) != 0 or n_plats == 0) return error.OpenClUnavailable;

        var dev_opt: ?*anyopaque = null;
        var n_devs: u32 = 0;
        for (plats[0..@min(n_plats, 4)]) |pl| {
            var d: [4]?*anyopaque = @splat(null);
            if (getDevs(pl, 4, 4, &d, &n_devs) == 0 and n_devs > 0) {
                dev_opt = d[0];
                break;
            }
        }
        const dev = dev_opt orelse return error.OpenClUnavailable;

        var err_code: i32 = 0;
        const devs = [_]?*anyopaque{dev};
        const ctx = createCtx(null, 1, &devs, null, null, &err_code) orelse return error.OpenClUnavailable;
        errdefer _ = api.clReleaseContext.?(ctx);
        const queue = createQ(ctx, dev, 0, &err_code) orelse return error.OpenClUnavailable;

        return .{
            .allocator = allocator,
            .api = api,
            .dev = dev,
            .ctx = ctx,
            .queue = queue,
        };
    }

    pub fn deinit(self: *PersistentOpenClRunner) void {
        self.mutex.lock();
        if (self.buf_out) |b| _ = self.api.clReleaseMemObject.?(b);
        if (self.buf_b) |b| _ = self.api.clReleaseMemObject.?(b);
        if (self.buf_a) |b| _ = self.api.clReleaseMemObject.?(b);
        var it = self.kernels.valueIterator();
        while (it.next()) |ck| {
            _ = self.api.clReleaseKernel.?(ck.kern);
            _ = self.api.clReleaseProgram.?(ck.prog);
        }
        self.kernels.deinit(self.allocator);
        _ = self.api.clReleaseCommandQueue.?(self.queue);
        _ = self.api.clReleaseContext.?(self.ctx);
        self.api.deinit();
        self.mutex.unlock();
    }

    fn getOrBuildKernel(self: *PersistentOpenClRunner, src: [*:0]const u8, entry: [*:0]const u8) !CachedOpenClKernel {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.span(entry));
        hasher.update(&.{0});
        hasher.update(std.mem.span(src));
        const key = hasher.final();

        if (self.kernels.get(key)) |cached| {
            _ = self.cache_hits.fetchAdd(1, .release);
            return cached;
        }
        _ = self.cache_misses.fetchAdd(1, .release);

        var err_code: i32 = 0;
        const srcs = [_][*:0]const u8{src};
        const prog = self.api.clCreateProgramWithSource.?(self.ctx, 1, &srcs, null, &err_code) orelse return error.OpenClCompileFailed;
        errdefer _ = self.api.clReleaseProgram.?(prog);
        const devs = [_]?*anyopaque{self.dev};
        if (self.api.clBuildProgram.?(prog, 1, &devs, null, null, null) != 0) return error.OpenClCompileFailed;
        const kern = self.api.clCreateKernel.?(prog, entry, &err_code) orelse return error.OpenClCompileFailed;
        errdefer _ = self.api.clReleaseKernel.?(kern);

        const ck = CachedOpenClKernel{ .prog = prog, .kern = kern };
        try self.kernels.put(self.allocator, key, ck);
        return ck;
    }

    fn ensureBuffers(self: *PersistentOpenClRunner, byte_size: usize) !void {
        if (byte_size <= self.buf_cap_bytes and self.buf_a != null and self.buf_b != null and self.buf_out != null) {
            return;
        }
        if (self.buf_out) |b| {
            _ = self.api.clReleaseMemObject.?(b);
            self.buf_out = null;
        }
        if (self.buf_b) |b| {
            _ = self.api.clReleaseMemObject.?(b);
            self.buf_b = null;
        }
        if (self.buf_a) |b| {
            _ = self.api.clReleaseMemObject.?(b);
            self.buf_a = null;
        }
        self.buf_cap_bytes = 0;

        var err_code: i32 = 0;
        // CL_MEM_READ_ONLY = 4, CL_MEM_WRITE_ONLY = 2
        const a = self.api.clCreateBuffer.?(self.ctx, 4, byte_size, null, &err_code) orelse return error.OpenClAllocFailed;
        errdefer _ = self.api.clReleaseMemObject.?(a);
        const b = self.api.clCreateBuffer.?(self.ctx, 4, byte_size, null, &err_code) orelse return error.OpenClAllocFailed;
        errdefer _ = self.api.clReleaseMemObject.?(b);
        const o = self.api.clCreateBuffer.?(self.ctx, 2, byte_size, null, &err_code) orelse return error.OpenClAllocFailed;

        self.buf_a = a;
        self.buf_b = b;
        self.buf_out = o;
        self.buf_cap_bytes = byte_size;
    }

    pub fn executeVecAdd(self: *PersistentOpenClRunner, input_a: []const f32, input_b: []const f32, output: []f32) !void {
        if (input_a.len == 0 or input_a.len != input_b.len or input_a.len != output.len) return error.DimensionMismatch;
        const enqWrite = self.api.clEnqueueWriteBuffer orelse return error.OpenClUnavailable;
        const byte_size = try std.math.mul(usize, input_a.len, @sizeOf(f32));

        self.mutex.lock();
        defer self.mutex.unlock();

        const src: [*:0]const u8 = "__kernel void vec_add(__global const float* a, __global const float* b, __global float* out) { size_t i = get_global_id(0); out[i] = a[i] + b[i]; }";
        const ck = try self.getOrBuildKernel(src, "vec_add");
        try self.ensureBuffers(byte_size);

        if (enqWrite(self.queue, self.buf_a.?, 1, 0, byte_size, input_a.ptr, 0, null, null) != 0) return error.OpenClDispatchFailed;
        if (enqWrite(self.queue, self.buf_b.?, 1, 0, byte_size, input_b.ptr, 0, null, null) != 0) return error.OpenClDispatchFailed;

        var ma: ?*anyopaque = self.buf_a;
        var mb: ?*anyopaque = self.buf_b;
        var mo: ?*anyopaque = self.buf_out;
        if (self.api.clSetKernelArg.?(ck.kern, 0, @sizeOf(?*anyopaque), @ptrCast(&ma)) != 0) return error.OpenClDispatchFailed;
        if (self.api.clSetKernelArg.?(ck.kern, 1, @sizeOf(?*anyopaque), @ptrCast(&mb)) != 0) return error.OpenClDispatchFailed;
        if (self.api.clSetKernelArg.?(ck.kern, 2, @sizeOf(?*anyopaque), @ptrCast(&mo)) != 0) return error.OpenClDispatchFailed;

        const gws = [_]usize{input_a.len};
        if (self.api.clEnqueueNDRangeKernel.?(self.queue, ck.kern, 1, null, &gws, null, 0, null, null) != 0) return error.OpenClDispatchFailed;
        if (self.api.clFinish.?(self.queue) != 0) return error.OpenClDispatchFailed;
        if (self.api.clEnqueueReadBuffer.?(self.queue, self.buf_out.?, 1, 0, byte_size, output.ptr, 0, null, null) != 0) return error.OpenClDispatchFailed;
    }
};

const CachedCudaModule = struct {
    hmod: *anyopaque,
    hfunc: *anyopaque,
};

/// Thread-safe persistent CUDA Driver runner caching the primary CUcontext and loaded PTX modules.
pub const PersistentCudaRunner = struct {
    allocator: std.mem.Allocator,
    api: gpu_api.CudaDriverApi,
    ctx: *anyopaque,
    mutex: BlockingMutex = .{},
    modules: std.AutoHashMapUnmanaged(u64, CachedCudaModule) = .empty,
    cache_hits: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    cache_misses: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    pub fn init(allocator: std.mem.Allocator) !PersistentCudaRunner {
        var api = gpu_api.CudaDriverApi.load();
        errdefer api.deinit();

        const cuInit = api.cuInit orelse return error.CudaUnavailable;
        const cuDeviceGet = api.cuDeviceGet orelse return error.CudaUnavailable;
        const cuCtxCreate = api.cuCtxCreate orelse return error.CudaUnavailable;
        if (api.cuCtxDestroy == null or api.cuModuleLoadData == null or
            api.cuModuleUnload == null or api.cuModuleGetFunction == null or
            api.cuMemAlloc == null or api.cuMemFree == null or
            api.cuMemcpyHtoD == null or api.cuMemcpyDtoH == null or
            api.cuLaunchKernel == null)
        {
            return error.CudaUnavailable;
        }

        if (cuInit(0) != 0) return error.CudaUnavailable;
        var dev: c_int = 0;
        if (cuDeviceGet(&dev, 0) != 0) return error.CudaUnavailable;
        var ctx_opt: ?*anyopaque = null;
        if (cuCtxCreate(&ctx_opt, 0, dev) != 0 or ctx_opt == null) return error.CudaUnavailable;

        return .{
            .allocator = allocator,
            .api = api,
            .ctx = ctx_opt.?,
        };
    }

    pub fn deinit(self: *PersistentCudaRunner) void {
        self.mutex.lock();
        var it = self.modules.valueIterator();
        while (it.next()) |cm| {
            _ = self.api.cuModuleUnload.?(cm.hmod);
        }
        self.modules.deinit(self.allocator);
        _ = self.api.cuCtxDestroy.?(self.ctx);
        self.api.deinit();
        self.mutex.unlock();
    }

    pub fn getOrLoadFunction(self: *PersistentCudaRunner, ptx_src: [*:0]const u8, entry: [*:0]const u8) !*anyopaque {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.span(entry));
        hasher.update(&.{0});
        hasher.update(std.mem.span(ptx_src));
        const key = hasher.final();

        if (self.modules.get(key)) |cached| {
            _ = self.cache_hits.fetchAdd(1, .release);
            return cached.hfunc;
        }
        _ = self.cache_misses.fetchAdd(1, .release);

        var hmod_opt: ?*anyopaque = null;
        if (self.api.cuModuleLoadData.?(&hmod_opt, ptx_src) != 0 or hmod_opt == null) return error.CudaModuleLoadFailed;
        const hmod = hmod_opt.?;
        errdefer _ = self.api.cuModuleUnload.?(hmod);

        var hfunc_opt: ?*anyopaque = null;
        if (self.api.cuModuleGetFunction.?(&hfunc_opt, hmod, entry) != 0 or hfunc_opt == null) return error.CudaModuleLoadFailed;

        try self.modules.put(self.allocator, key, .{ .hmod = hmod, .hfunc = hfunc_opt.? });
        return hfunc_opt.?;
    }

    pub fn executeVecAdd(self: *PersistentCudaRunner, input_a: []const f32, input_b: []const f32, output: []f32) !void {
        if (input_a.len == 0 or input_a.len != input_b.len or input_a.len != output.len) return error.DimensionMismatch;
        if (input_a.len > std.math.maxInt(u32)) return error.InvalidArgument;
        const byte_size = try std.math.mul(usize, input_a.len, @sizeOf(f32));

        self.mutex.lock();
        defer self.mutex.unlock();

        const ptx_src =
            \\.version 7.0
            \\.target sm_50
            \\.address_size 64
            \\.visible .entry vec_add(
            \\    .param .u64 param_a,
            \\    .param .u64 param_b,
            \\    .param .u64 param_out,
            \\    .param .u32 param_n
            \\) {
            \\    .reg .b32 %r<5>; .reg .f32 %f<3>; .reg .b64 %rd<8>; .reg .pred %p<2>;
            \\    mov.u32 %r0, %ctaid.x; mov.u32 %r1, %ntid.x; mov.u32 %r2, %tid.x;
            \\    mad.lo.u32 %r3, %r0, %r1, %r2; ld.param.u32 %r4, [param_n];
            \\    setp.ge.u32 %p1, %r3, %r4; @%p1 bra DONE;
            \\    ld.param.u64 %rd0, [param_a]; ld.param.u64 %rd1, [param_b]; ld.param.u64 %rd2, [param_out];
            \\    mul.wide.u32 %rd3, %r3, 4;
            \\    add.u64 %rd4, %rd0, %rd3; add.u64 %rd5, %rd1, %rd3; add.u64 %rd6, %rd2, %rd3;
            \\    ld.global.f32 %f0, [%rd4]; ld.global.f32 %f1, [%rd5];
            \\    add.f32 %f2, %f0, %f1; st.global.f32 [%rd6], %f2;
            \\DONE: ret;
            \\}
        ;
        const hfunc = try self.getOrLoadFunction(ptx_src, "vec_add");

        var d_a: u64 = 0;
        var d_b: u64 = 0;
        var d_out: u64 = 0;
        if (self.api.cuMemAlloc.?(&d_a, byte_size) != 0) return error.CudaAllocationFailed;
        defer _ = self.api.cuMemFree.?(d_a);
        if (self.api.cuMemAlloc.?(&d_b, byte_size) != 0) return error.CudaAllocationFailed;
        defer _ = self.api.cuMemFree.?(d_b);
        if (self.api.cuMemAlloc.?(&d_out, byte_size) != 0) return error.CudaAllocationFailed;
        defer _ = self.api.cuMemFree.?(d_out);

        if (self.api.cuMemcpyHtoD.?(d_a, input_a.ptr, byte_size) != 0) return error.CudaDispatchFailed;
        if (self.api.cuMemcpyHtoD.?(d_b, input_b.ptr, byte_size) != 0) return error.CudaDispatchFailed;

        var n_elem: u32 = @intCast(input_a.len);
        var args = [_]?*anyopaque{ &d_a, &d_b, &d_out, &n_elem };
        const block_dim: u32 = 256;
        const grid_dim: u32 = (n_elem + block_dim - 1) / block_dim;
        if (self.api.cuLaunchKernel.?(hfunc, grid_dim, 1, 1, block_dim, 1, 1, 0, null, &args, null) != 0) return error.CudaDispatchFailed;
        if (self.api.cuMemcpyDtoH.?(output.ptr, d_out, byte_size) != 0) return error.CudaDispatchFailed;
    }

    pub fn executeGemmSilu(
        self: *PersistentCudaRunner,
        m: usize,
        n: usize,
        k: usize,
        a: []const f32,
        b: []const f32,
        out_c: []f32,
    ) !void {
        if (m == 0 or n == 0 or k == 0) return error.InvalidArgument;

        self.mutex.lock();
        defer self.mutex.unlock();

        const ptx_gemm =
            \\.version 7.0
            \\.target sm_50
            \\.address_size 64
            \\.visible .entry gemm_raw(
            \\    .param .u64 pa, .param .u64 pb, .param .u64 pc,
            \\    .param .u32 pm, .param .u32 pn, .param .u32 pk
            \\) {
            \\    .reg .b32 %r<8>; .reg .f32 %f<5>; .reg .b64 %rd<10>; .reg .pred %p<4>;
            \\    mov.u32 %r0, %ctaid.x; mov.u32 %r1, %ctaid.y;
            \\    ld.param.u32 %r2, [pm]; ld.param.u32 %r3, [pn]; ld.param.u32 %r4, [pk];
            \\    setp.ge.u32 %p0, %r1, %r2; setp.ge.u32 %p1, %r0, %r3;
            \\    @%p0 bra END; @%p1 bra END;
            \\    ld.param.u64 %rd0, [pa]; ld.param.u64 %rd1, [pb]; ld.param.u64 %rd2, [pc];
            \\    mov.f32 %f0, 0f00000000; mov.u32 %r5, 0;
            \\LOOP:
            \\    setp.ge.u32 %p2, %r5, %r4; @%p2 bra STORE;
            \\    mad.lo.u32 %r6, %r1, %r4, %r5; mad.lo.u32 %r7, %r5, %r3, %r0;
            \\    mul.wide.u32 %rd3, %r6, 4; mul.wide.u32 %rd4, %r7, 4;
            \\    add.u64 %rd5, %rd0, %rd3; add.u64 %rd6, %rd1, %rd4;
            \\    ld.global.f32 %f1, [%rd5]; ld.global.f32 %f2, [%rd6];
            \\    fma.rn.f32 %f0, %f1, %f2, %f0; add.u32 %r5, %r5, 1; bra LOOP;
            \\STORE:
            \\    mad.lo.u32 %r6, %r1, %r3, %r0; mul.wide.u32 %rd7, %r6, 4;
            \\    add.u64 %rd8, %rd2, %rd7; st.global.f32 [%rd8], %f0;
            \\END: ret;
            \\}
        ;
        const hfunc = try self.getOrLoadFunction(ptx_gemm, "gemm_raw");

        var d_a: u64 = 0;
        var d_b: u64 = 0;
        var d_c: u64 = 0;
        if (self.api.cuMemAlloc.?(&d_a, a.len * @sizeOf(f32)) != 0) return error.CudaAllocationFailed;
        defer _ = self.api.cuMemFree.?(d_a);
        if (self.api.cuMemAlloc.?(&d_b, b.len * @sizeOf(f32)) != 0) return error.CudaAllocationFailed;
        defer _ = self.api.cuMemFree.?(d_b);
        if (self.api.cuMemAlloc.?(&d_c, out_c.len * @sizeOf(f32)) != 0) return error.CudaAllocationFailed;
        defer _ = self.api.cuMemFree.?(d_c);

        if (self.api.cuMemcpyHtoD.?(d_a, a.ptr, a.len * @sizeOf(f32)) != 0) return error.CudaDispatchFailed;
        if (self.api.cuMemcpyHtoD.?(d_b, b.ptr, b.len * @sizeOf(f32)) != 0) return error.CudaDispatchFailed;

        var mu: u32 = @intCast(m);
        var nu: u32 = @intCast(n);
        var ku: u32 = @intCast(k);
        var args = [_]?*anyopaque{ &d_a, &d_b, &d_c, &mu, &nu, &ku };
        if (self.api.cuLaunchKernel.?(hfunc, nu, mu, 1, 1, 1, 1, 0, null, &args, null) != 0) return error.CudaDispatchFailed;
        if (self.api.cuMemcpyDtoH.?(out_c.ptr, d_c, out_c.len * @sizeOf(f32)) != 0) return error.CudaDispatchFailed;

        for (out_c) |*val| {
            const clamped = std.math.clamp(val.*, -80.0, 80.0);
            val.* = val.* / (1.0 + std.math.exp(-clamped));
        }
    }
};
