const std = @import("std");
const builtin = @import("builtin");
const gpu_codegen = @import("../jit/gpu_ptx_spirv.zig");
const webgpu = @import("webgpu.zig");
const vulkan_compute = @import("vulkan_compute.zig");
const vulkan_cache = @import("vulkan_cache.zig");
const vulkan_graphics = @import("vulkan_graphics.zig");
const dx12_compute = @import("dx12_compute.zig");
pub const dx12_graphics = @import("dx12_graphics.zig");
const dx12_cache = @import("dx12_cache.zig");
const metal_compute = @import("metal_compute.zig");
const BlockingMutex = @import("../module.zig").BlockingMutex;
const WasiFutex = @import("../sync/lockfree.zig").WasiFutex;

/// WebGPU / Native GPU Compute Backend Selector.
///
/// Primary hardware execution:
/// - `.vulkan` / `.webgpu`: compiles WGSL -> SPIR-V 1.5 and dispatches via `vulkan_compute.zig`
///   (`vulkan-1.dll` / `libvulkan.so.1` — validated on physical AMD Radeon RX 6800 XT).
/// - `.directx12`: compiles WGSL -> HLSL (`cs_5_0`) and dispatches via `dx12_compute.zig`
///   (`d3d12.dll` + `d3dcompiler_47.dll` on Windows).
/// - `.metal`: compiles WGSL -> MSL and dispatches via `metal_compute.zig` (`Metal.framework` on macOS).
/// Falls back to `webgpu.engine.executeComputeOnHostBuffers` ONLY when the requested GPU API
/// or hardware device is unavailable or rejects a shader construct.
pub const BackendType = enum(u8) {
    vulkan = 0,
    directx12 = 1,
    metal = 2,
    webgpu = 3,
    null_backend = 4,
};

pub const PowerPreference = enum(u8) {
    low_power = 0,
    high_performance = 1,
};

pub const AdapterOptions = struct {
    power_preference: PowerPreference = .high_performance,
    force_fallback_adapter: bool = false,
};

pub const DeviceDescriptor = struct {
    label: []const u8 = "zygos-webgpu-device",
    backend: BackendType = .vulkan,
};

pub const ShaderModuleDescriptor = struct {
    label: []const u8 = "zygos-shader-module",
    code: []const u8,
    spirv_bytecode: []const u8 = "",
};

pub const ComputePipelineDescriptor = struct {
    label: []const u8 = "zygos-compute-pipeline",
    shader_module_id: u32,
    entry_point: []const u8 = "main",
};

/// Per-pipeline dispatch result tracking for async compute
pub const DispatchResult = struct {
    workgroups_x: u32,
    workgroups_y: u32,
    workgroups_z: u32,
    total_invocations: u64,
    completed: bool,
    status: WasiWebGpuEngine.SubmissionStatus = .pending,
    submission_id: u64 = 0,
};

/// Host-backed GPU storage buffer for WasiWebGpuEngine
pub const StorageBuffer = struct {
    data: []f32,
};

const BindingKey = webgpu.engine.BindingKey;

const BufferSnapshot = struct {
    key: BindingKey,
    buffer_id: u32,
    data: []f32,
};

pub const WebGpuSubmission = struct {
    id: u64,
    pipeline_id: u32,
    workgroups_x: u32,
    workgroups_y: u32,
    workgroups_z: u32,
    total_invocations: u64,
    status: WasiFutex = .{ .value = std.atomic.Value(u32).init(@backingInt(WasiWebGpuEngine.SubmissionStatus.pending)) },
    err: ?anyerror = null,
    shader_code: []u8,
    snapshots: []BufferSnapshot,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *WebGpuSubmission) void {
        self.allocator.free(self.shader_code);
        for (self.snapshots) |s| {
            self.allocator.free(s.data);
        }
        self.allocator.free(self.snapshots);
    }
};

pub const TextureFormat = vulkan_graphics.TextureFormat;
pub const TextureDescriptor = vulkan_graphics.TextureDescriptor;
pub const RenderPipelineDescriptor = vulkan_graphics.RenderPipelineDescriptor;
pub const RenderPassDescriptor = vulkan_graphics.RenderPassDescriptor;

pub const WasiWebGpuEngine = struct {
    pub const SubmissionStatus = enum(u32) {
        pending = 0,
        running = 1,
        completed = 2,
        failed = 3,
    };
    allocator: std.mem.Allocator,
    backend: BackendType,
    next_handle: u32 = 1,
    next_submission_id: u64 = 1,
    adapters: std.AutoHashMap(u32, AdapterOptions),
    devices: std.AutoHashMap(u32, DeviceDescriptor),
    shaders: std.AutoHashMap(u32, ShaderModuleDescriptor),
    pipelines: std.AutoHashMap(u32, ComputePipelineDescriptor),
    buffers: std.AutoHashMap(u32, StorageBuffer),
    bound_buffers: std.AutoHashMap(BindingKey, u32),
    dispatch_results: std.AutoHashMap(u32, DispatchResult),
    submissions: std.AutoHashMap(u64, *WebGpuSubmission),
    submission_queue: std.ArrayListUnmanaged(*WebGpuSubmission) = .empty,
    worker: ?std.Thread = null,
    gpu_engine: gpu_codegen.GpuCodegenEngine,
    graphics: vulkan_graphics.GraphicsState,
    vulkan_runner: ?vulkan_cache.PersistentVulkanRunner = null,
    vulkan_runner_failed: bool = false,
    dx12_runner: ?dx12_cache.PersistentDx12Runner = null,
    dx12_runner_failed: bool = false,
    metal_runner: ?metal_compute.PersistentMetalRunner = null,
    metal_runner_failed: bool = false,
    mutex: BlockingMutex = .{},
    vulkan_mutex: BlockingMutex = .{},
    queue_mutex: BlockingMutex = .{},
    queue_futex: WasiFutex = .{},
    shutting_down: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    hw_gpu_dispatches: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    hw_device_name_len: usize = 0,
    hw_device_name_buf: [256]u8 = @splat(0),

    pub fn vulkanCacheStats(self: *WasiWebGpuEngine) struct { hits: usize, misses: usize } {
        self.vulkan_mutex.lock();
        defer self.vulkan_mutex.unlock();
        if (self.vulkan_runner) |*vr| return .{ .hits = vr.cache_hits.load(.acquire), .misses = vr.cache_misses.load(.acquire) };
        return .{ .hits = 0, .misses = 0 };
    }

    pub fn gpuCacheStats(self: *WasiWebGpuEngine) struct { hits: usize, misses: usize } {
        self.vulkan_mutex.lock();
        defer self.vulkan_mutex.unlock();
        var hits: usize = 0;
        var misses: usize = 0;
        if (self.vulkan_runner) |*vr| {
            hits += vr.cache_hits.load(.acquire);
            misses += vr.cache_misses.load(.acquire);
        }
        if (self.dx12_runner) |*dr| {
            hits += dr.cache_hits.load(.acquire);
            misses += dr.cache_misses.load(.acquire);
        }
        if (self.metal_runner) |*mr| {
            hits += mr.cache_hits.load(.acquire);
            misses += mr.cache_misses.load(.acquire);
        }
        return .{ .hits = hits, .misses = misses };
    }

    pub fn hardwareDeviceName(self: *WasiWebGpuEngine) []const u8 {
        self.lock();
        defer self.unlock();
        return self.hw_device_name_buf[0..self.hw_device_name_len];
    }

    fn lock(self: *WasiWebGpuEngine) void {
        self.mutex.lock();
    }
    fn unlock(self: *WasiWebGpuEngine) void {
        self.mutex.unlock();
    }

    pub fn init(allocator: std.mem.Allocator, backend: BackendType) WasiWebGpuEngine {
        const gpu_target: gpu_codegen.GpuTarget = switch (backend) {
            .vulkan => .khronos_spirv,
            .webgpu => .webgpu_wgsl,
            else => .nvidia_ptx,
        };
        return .{
            .allocator = allocator,
            .backend = backend,
            .adapters = std.AutoHashMap(u32, AdapterOptions).init(allocator),
            .devices = std.AutoHashMap(u32, DeviceDescriptor).init(allocator),
            .shaders = std.AutoHashMap(u32, ShaderModuleDescriptor).init(allocator),
            .pipelines = std.AutoHashMap(u32, ComputePipelineDescriptor).init(allocator),
            .buffers = std.AutoHashMap(u32, StorageBuffer).init(allocator),
            .bound_buffers = std.AutoHashMap(BindingKey, u32).init(allocator),
            .dispatch_results = std.AutoHashMap(u32, DispatchResult).init(allocator),
            .submissions = std.AutoHashMap(u64, *WebGpuSubmission).init(allocator),
            .gpu_engine = gpu_codegen.GpuCodegenEngine.init(allocator, gpu_target),
            .graphics = vulkan_graphics.GraphicsState.init(allocator),
        };
    }

    pub fn deinit(self: *WasiWebGpuEngine) void {
        self.shutting_down.store(true, .release);
        self.queue_mutex.lock();
        _ = self.queue_futex.value.fetchAdd(1, .acq_rel);
        _ = self.queue_futex.notify(std.math.maxInt(u32));
        const th = self.worker;
        self.worker = null;
        self.queue_mutex.unlock();
        if (th) |t| t.join();

        self.lock();
        defer self.unlock();
        self.queue_mutex.lock();
        self.submission_queue.deinit(self.allocator);
        self.queue_mutex.unlock();

        var sub_it = self.submissions.valueIterator();
        while (sub_it.next()) |s_ptr| {
            s_ptr.*.deinit();
            self.allocator.destroy(s_ptr.*);
        }
        self.submissions.deinit();
        self.adapters.deinit();
        self.devices.deinit();

        var s_it = self.shaders.valueIterator();
        while (s_it.next()) |s| {
            self.allocator.free(s.code);
            if (s.spirv_bytecode.len > 0) self.allocator.free(s.spirv_bytecode);
        }
        self.shaders.deinit();

        var p_it = self.pipelines.valueIterator();
        while (p_it.next()) |p| self.allocator.free(p.entry_point);
        self.pipelines.deinit();

        var b_it = self.buffers.valueIterator();
        while (b_it.next()) |b| self.allocator.free(b.data);
        self.buffers.deinit();
        self.bound_buffers.deinit();
        self.dispatch_results.deinit();
        self.gpu_engine.deinit();
        self.graphics.deinit();
        if (self.vulkan_runner) |*vr| vr.deinit();
        if (self.dx12_runner) |*dr| dr.deinit();
        if (self.metal_runner) |*mr| mr.deinit();
    }

    fn workerLoop(self: *WasiWebGpuEngine) void {
        while (true) {
            var maybe_sub: ?*WebGpuSubmission = null;
            self.queue_mutex.lock();
            while (self.submission_queue.items.len == 0 and !self.shutting_down.load(.acquire)) {
                const seq = self.queue_futex.value.load(.acquire);
                self.queue_mutex.unlock();
                _ = self.queue_futex.wait(seq, null) catch {};
                self.queue_mutex.lock();
            }
            if (self.submission_queue.items.len > 0) {
                maybe_sub = self.submission_queue.orderedRemove(0);
            } else if (self.shutting_down.load(.acquire)) {
                self.queue_mutex.unlock();
                return;
            }
            self.queue_mutex.unlock();

            const sub = maybe_sub orelse continue;
            _ = sub.status.value.cmpxchgStrong(
                @backingInt(SubmissionStatus.pending),
                @backingInt(SubmissionStatus.running),
                .acq_rel,
                .acquire,
            );

            self.executeSubmission(sub) catch |err| {
                sub.err = err;
                sub.status.value.store(@backingInt(SubmissionStatus.failed), .release);
                self.lock();
                if (self.dispatch_results.getPtr(sub.pipeline_id)) |dr| {
                    if (dr.submission_id == sub.id) {
                        dr.completed = false;
                        dr.status = .failed;
                    }
                }
                self.unlock();
                _ = sub.status.notify(std.math.maxInt(u32));
                continue;
            };

            sub.status.value.store(@backingInt(SubmissionStatus.completed), .release);
            self.lock();
            if (self.dispatch_results.getPtr(sub.pipeline_id)) |dr| {
                if (dr.submission_id == sub.id) {
                    dr.completed = true;
                    dr.status = .completed;
                }
            }
            self.unlock();
            _ = sub.status.notify(std.math.maxInt(u32));
        }
    }

    fn tryExecuteNativeGpuSubmission(self: *WasiWebGpuEngine, sub: *WebGpuSubmission) !vulkan_compute.DeviceInfo {
        var parser = try webgpu.WgslParser.init(self.allocator, sub.shader_code);
        var ast_mod = try parser.parseModule();
        defer ast_mod.deinit();

        try webgpu.engine.validateAstBufferAccess(&ast_mod);
        if (ast_mod.bindings.len == 0) return error.InvalidArgument;

        const vk_bindings = try self.allocator.alloc(vulkan_compute.ComputeBinding, ast_mod.bindings.len);
        defer self.allocator.free(vk_bindings);

        for (ast_mod.bindings, 0..) |wb, idx| {
            var found: ?[]u8 = null;
            for (sub.snapshots) |snap| {
                if (snap.key.group == wb.group and snap.key.binding == wb.binding) {
                    found = std.mem.sliceAsBytes(snap.data);
                    break;
                }
            }
            vk_bindings[idx] = .{
                .group = wb.group,
                .binding = wb.binding,
                .is_uniform = (wb.address_space == .uniform),
                .data = found orelse return error.MissingBindGroupEntry,
            };
        }

        switch (self.backend) {
            .vulkan, .webgpu => {
                var spirv_comp = webgpu.SpirvCompiler.init(self.allocator);
                defer spirv_comp.deinit();
                const spirv_bytes = try spirv_comp.compileWgsl(&ast_mod);
                {
                    self.vulkan_mutex.lock();
                    defer self.vulkan_mutex.unlock();
                    if (self.vulkan_runner == null and !self.vulkan_runner_failed) {
                        self.vulkan_runner = vulkan_cache.PersistentVulkanRunner.init(self.allocator) catch blk: {
                            self.vulkan_runner_failed = true;
                            break :blk null;
                        };
                    }
                    if (self.vulkan_runner) |*vr| {
                        const ci = try vr.executeComputeBurst(spirv_bytes, ast_mod.entry_point.name, vk_bindings, sub.workgroups_x, sub.workgroups_y, sub.workgroups_z, 1);
                        var di = vulkan_compute.DeviceInfo{ .available = ci.available, .vendor_id = ci.vendor_id, .device_id = ci.device_id, .device_type = ci.device_type, .name_len = ci.name_len };
                        @memcpy(di.name_buf[0..ci.name_len], ci.name_buf[0..ci.name_len]);
                        return di;
                    }
                }
                return try vulkan_compute.executeSpirvCompute(self.allocator, spirv_bytes, ast_mod.entry_point.name, vk_bindings, sub.workgroups_x, sub.workgroups_y, sub.workgroups_z);
            },
            .directx12 => {
                {
                    self.vulkan_mutex.lock();
                    defer self.vulkan_mutex.unlock();
                    if (self.dx12_runner == null and !self.dx12_runner_failed) {
                        self.dx12_runner = dx12_cache.PersistentDx12Runner.init(self.allocator) catch blk: {
                            self.dx12_runner_failed = true;
                            break :blk null;
                        };
                    }
                    if (self.dx12_runner) |*dr| {
                        return try dr.executeComputeBurst(&ast_mod, sub.shader_code, vk_bindings, sub.workgroups_x, sub.workgroups_y, sub.workgroups_z, 1);
                    }
                }
                return try dx12_compute.executeWgslCompute(self.allocator, &ast_mod, vk_bindings, sub.workgroups_x, sub.workgroups_y, sub.workgroups_z);
            },
            .metal => {
                {
                    self.vulkan_mutex.lock();
                    defer self.vulkan_mutex.unlock();
                    if (self.metal_runner == null and !self.metal_runner_failed) {
                        self.metal_runner = metal_compute.PersistentMetalRunner.init(self.allocator) catch blk: {
                            self.metal_runner_failed = true;
                            break :blk null;
                        };
                    }
                    if (self.metal_runner) |*mr| {
                        return try mr.executeComputeBurst(&ast_mod, sub.shader_code, vk_bindings, sub.workgroups_x, sub.workgroups_y, sub.workgroups_z, 1);
                    }
                }
                return try metal_compute.executeWgslCompute(self.allocator, &ast_mod, vk_bindings, sub.workgroups_x, sub.workgroups_y, sub.workgroups_z);
            },
            .null_backend => return error.NullBackendRequested,
        }
    }

    fn executeSubmission(self: *WasiWebGpuEngine, sub: *WebGpuSubmission) !void {
        if (sub.snapshots.len > 0) {
            if (self.backend != .null_backend) {
                if (self.tryExecuteNativeGpuSubmission(sub)) |dev_info| {
                    _ = self.hw_gpu_dispatches.fetchAdd(1, .release);
                    self.lock();
                    const n_name = @min(dev_info.name_len, self.hw_device_name_buf.len);
                    self.hw_device_name_len = n_name;
                    @memcpy(self.hw_device_name_buf[0..n_name], dev_info.name_buf[0..n_name]);
                    for (sub.snapshots) |snap| {
                        if (self.buffers.getPtr(snap.buffer_id)) |buf| {
                            const n = @min(buf.data.len, snap.data.len);
                            @memcpy(buf.data[0..n], snap.data[0..n]);
                        }
                    }
                    self.unlock();
                    return;
                } else |err| switch (err) {
                    error.ReadOnlyBufferWrite, error.MissingBindGroupEntry => return err,
                    else => {},
                }
            }

            var host_map = std.AutoHashMap(BindingKey, []f32).init(self.allocator);
            defer host_map.deinit();
            for (sub.snapshots) |snap| {
                try host_map.put(snap.key, snap.data);
            }

            _ = try webgpu.engine.executeComputeOnHostBuffers(
                self.allocator,
                sub.shader_code,
                &host_map,
                sub.workgroups_x,
                sub.workgroups_y,
                sub.workgroups_z,
            );

            self.lock();
            defer self.unlock();
            for (sub.snapshots) |snap| {
                if (self.buffers.getPtr(snap.buffer_id)) |buf| {
                    const n = @min(buf.data.len, snap.data.len);
                    @memcpy(buf.data[0..n], snap.data[0..n]);
                }
            }
        }
    }

    fn ensureWorkerStartedLocked(self: *WasiWebGpuEngine) !void {
        if (self.worker == null and !self.shutting_down.load(.acquire)) {
            self.worker = try std.Thread.spawn(.{}, workerLoop, .{self});
        }
    }

    fn allocHandleLocked(self: *WasiWebGpuEngine) !u32 {
        if (self.next_handle == std.math.maxInt(u32)) return error.TooManyHandles;
        const id = self.next_handle;
        self.next_handle += 1;
        return id;
    }

    pub fn createBuffer(self: *WasiWebGpuEngine, device_id: u32, initial_data: []const f32) !u32 {
        self.lock();
        defer self.unlock();

        if (!self.devices.contains(device_id)) return error.DeviceNotFound;

        const data_copy = try self.allocator.dupe(f32, initial_data);
        errdefer self.allocator.free(data_copy);
        const id = try self.allocHandleLocked();
        try self.buffers.put(id, .{ .data = data_copy });
        return id;
    }

    pub fn bindBuffer(self: *WasiWebGpuEngine, binding: u32, buffer_id: u32) !void {
        return self.bindBufferAt(0, binding, buffer_id);
    }

    pub fn bindBufferAt(self: *WasiWebGpuEngine, group: u32, binding: u32, buffer_id: u32) !void {
        self.lock();
        defer self.unlock();

        if (!self.buffers.contains(buffer_id)) return error.BufferNotFound;
        try self.bound_buffers.put(.{ .group = group, .binding = binding }, buffer_id);
    }

    pub fn readBuffer(self: *WasiWebGpuEngine, buffer_id: u32, out: []f32) !usize {
        try self.waitAllSubmissions();

        self.lock();
        defer self.unlock();

        const buf = self.buffers.get(buffer_id) orelse return error.BufferNotFound;
        const copy_len = @min(out.len, buf.data.len);
        @memcpy(out[0..copy_len], buf.data[0..copy_len]);
        return copy_len;
    }

    /// Request WebGPU hardware adapter.
    pub fn requestAdapter(self: *WasiWebGpuEngine, options: AdapterOptions) !u32 {
        self.lock();
        defer self.unlock();

        const id = try self.allocHandleLocked();
        try self.adapters.put(id, options);
        return id;
    }

    /// Request logical WebGPU device from adapter.
    pub fn requestDevice(self: *WasiWebGpuEngine, adapter_id: u32, descriptor: DeviceDescriptor) !u32 {
        self.lock();
        defer self.unlock();

        if (!self.adapters.contains(adapter_id)) return error.AdapterNotFound;

        const id = try self.allocHandleLocked();
        try self.devices.put(id, descriptor);
        return id;
    }

    /// Create Shader Module from WGSL/SPIR-V shader source code.
    pub fn createShaderModule(self: *WasiWebGpuEngine, device_id: u32, wgsl_code: []const u8) !u32 {
        self.lock();
        defer self.unlock();

        if (!self.devices.contains(device_id)) return error.DeviceNotFound;

        const has_compute = std.mem.indexOf(u8, wgsl_code, "@compute") != null;
        const has_graphics = std.mem.indexOf(u8, wgsl_code, "@vertex") != null or std.mem.indexOf(u8, wgsl_code, "@fragment") != null;
        if (!has_compute and has_graphics) {
            const code_copy = try self.allocator.dupe(u8, wgsl_code);
            errdefer self.allocator.free(code_copy);
            const id = try self.allocHandleLocked();
            errdefer _ = self.shaders.remove(id);
            try self.graphics.registerShader(id, wgsl_code);
            try self.shaders.put(id, .{ .code = code_copy });
            return id;
        }

        var parser = try webgpu.WgslParser.init(self.allocator, wgsl_code);
        var ast = try parser.parseModule();
        defer ast.deinit();

        var spirv_comp = webgpu.SpirvCompiler.init(self.allocator);
        defer spirv_comp.deinit();
        const compiled = try spirv_comp.compileWgsl(&ast);
        if (compiled.len < 20) return error.InvalidSpirvBytecode;

        const spirv_bytes = try self.allocator.dupe(u8, compiled);
        errdefer self.allocator.free(spirv_bytes);
        const code_copy = try self.allocator.dupe(u8, wgsl_code);
        errdefer self.allocator.free(code_copy);

        const id = try self.allocHandleLocked();
        try self.shaders.put(id, .{ .code = code_copy, .spirv_bytecode = spirv_bytes });
        return id;
    }

    /// Create Compute Pipeline linking shader module and entry point.
    pub fn createComputePipeline(self: *WasiWebGpuEngine, device_id: u32, shader_id: u32, entry_point: []const u8) !u32 {
        self.lock();
        defer self.unlock();

        if (!self.devices.contains(device_id)) return error.DeviceNotFound;
        if (!self.shaders.contains(shader_id)) return error.ShaderNotFound;
        if (entry_point.len == 0) return error.InvalidShaderEntryPoint;

        const ep_copy = try self.allocator.dupe(u8, entry_point);
        errdefer self.allocator.free(ep_copy);

        const id = try self.allocHandleLocked();
        try self.pipelines.put(id, .{
            .shader_module_id = shader_id,
            .entry_point = ep_copy,
        });
        return id;
    }

    /// Non-blocking submission of GPU Compute Workgroups onto background command queue.
    pub fn submitDispatchAsync(self: *WasiWebGpuEngine, pipeline_id: u32, workgroups_x: u32, workgroups_y: u32, workgroups_z: u32) !u64 {
        self.lock();
        defer self.unlock();

        const pipeline = self.pipelines.get(pipeline_id) orelse return error.PipelineNotFound;
        const shader = self.shaders.get(pipeline.shader_module_id) orelse return error.ShaderNotFound;

        if (workgroups_x == 0 or workgroups_y == 0 or workgroups_z == 0) return error.InvalidWorkgroupDimensions;
        if (workgroups_x > 65535 or workgroups_y > 65535 or workgroups_z > 65535) {
            return error.WorkgroupsExceedHardwareLimit;
        }
        if (shader.code.len == 0 or pipeline.entry_point.len == 0) return error.InvalidShaderEntryPoint;
        if (shader.spirv_bytecode.len < 20) return error.InvalidSpirvBytecode;

        var parser = try webgpu.WgslParser.init(self.allocator, shader.code);
        var ast = try parser.parseModule();
        defer ast.deinit();

        const wg_x: u64 = ast.entry_point.workgroup_size[0];
        const wg_y: u64 = ast.entry_point.workgroup_size[1];
        const wg_z: u64 = ast.entry_point.workgroup_size[2];
        var total_invocations = try std.math.mul(u64, workgroups_x, workgroups_y);
        total_invocations = try std.math.mul(u64, total_invocations, workgroups_z);
        total_invocations = try std.math.mul(u64, total_invocations, wg_x);
        total_invocations = try std.math.mul(u64, total_invocations, wg_y);
        total_invocations = try std.math.mul(u64, total_invocations, wg_z);

        try self.ensureWorkerStartedLocked();

        const code_copy = try self.allocator.dupe(u8, shader.code);
        errdefer self.allocator.free(code_copy);

        const snapshots = try self.allocator.alloc(BufferSnapshot, self.bound_buffers.count());
        var snap_idx: usize = 0;
        errdefer {
            for (snapshots[0..snap_idx]) |s| self.allocator.free(s.data);
            self.allocator.free(snapshots);
        }

        var b_it = self.bound_buffers.iterator();
        while (b_it.next()) |entry| {
            const buf = self.buffers.get(entry.value_ptr.*) orelse return error.BufferNotFound;
            snapshots[snap_idx] = .{
                .key = entry.key_ptr.*,
                .buffer_id = entry.value_ptr.*,
                .data = try self.allocator.dupe(f32, buf.data),
            };
            snap_idx += 1;
        }

        const sub = try self.allocator.create(WebGpuSubmission);
        errdefer self.allocator.destroy(sub);
        const sub_id = self.next_submission_id;
        self.next_submission_id += 1;

        sub.* = .{
            .id = sub_id,
            .pipeline_id = pipeline_id,
            .workgroups_x = workgroups_x,
            .workgroups_y = workgroups_y,
            .workgroups_z = workgroups_z,
            .total_invocations = total_invocations,
            .shader_code = code_copy,
            .snapshots = snapshots,
            .allocator = self.allocator,
        };

        try self.submissions.put(sub_id, sub);
        errdefer _ = self.submissions.remove(sub_id);

        try self.dispatch_results.put(pipeline_id, .{
            .workgroups_x = workgroups_x,
            .workgroups_y = workgroups_y,
            .workgroups_z = workgroups_z,
            .total_invocations = total_invocations,
            .completed = false,
            .status = .pending,
            .submission_id = sub_id,
        });

        self.queue_mutex.lock();
        self.submission_queue.append(self.allocator, sub) catch |err| {
            self.queue_mutex.unlock();
            return err;
        };
        _ = self.queue_futex.value.fetchAdd(1, .acq_rel);
        _ = self.queue_futex.notify(1);
        self.queue_mutex.unlock();

        return sub_id;
    }

    /// Asynchronous non-blocking dispatch of GPU Compute Workgroups.
    pub fn dispatchWorkgroupsAsync(self: *WasiWebGpuEngine, pipeline_id: u32, workgroups_x: u32, workgroups_y: u32, workgroups_z: u32) !void {
        _ = try self.submitDispatchAsync(pipeline_id, workgroups_x, workgroups_y, workgroups_z);
    }

    pub fn pollSubmission(self: *WasiWebGpuEngine, sub_id: u64) !SubmissionStatus {
        self.lock();
        defer self.unlock();
        const sub = self.submissions.get(sub_id) orelse return error.SubmissionNotFound;
        return @fromBackingInt(@intCast(sub.status.value.load(.acquire)));
    }

    pub fn waitSubmission(self: *WasiWebGpuEngine, sub_id: u64) !void {
        const sub = blk: {
            self.lock();
            defer self.unlock();
            break :blk self.submissions.get(sub_id) orelse return error.SubmissionNotFound;
        };
        while (true) {
            const cur = sub.status.value.load(.acquire);
            if (cur == @backingInt(SubmissionStatus.completed)) return;
            if (cur == @backingInt(SubmissionStatus.failed)) return sub.err orelse error.DispatchFailed;
            _ = sub.status.wait(cur, null) catch {};
        }
    }

    pub fn waitPipeline(self: *WasiWebGpuEngine, pipeline_id: u32) !void {
        const sub_id = blk: {
            self.lock();
            defer self.unlock();
            const dr = self.dispatch_results.get(pipeline_id) orelse return error.PipelineNotFound;
            break :blk dr.submission_id;
        };
        if (sub_id != 0) try self.waitSubmission(sub_id);
    }

    pub fn waitAllSubmissions(self: *WasiWebGpuEngine) !void {
        var ids = std.ArrayListUnmanaged(u64).empty;
        defer ids.deinit(self.allocator);
        {
            self.lock();
            defer self.unlock();
            var it = self.submissions.keyIterator();
            while (it.next()) |k| {
                try ids.append(self.allocator, k.*);
            }
        }
        for (ids.items) |id| {
            try self.waitSubmission(id);
        }
    }

    /// Query dispatch completion status for a pipeline.
    pub fn getDispatchResult(self: *WasiWebGpuEngine, pipeline_id: u32) ?DispatchResult {
        self.lock();
        defer self.unlock();
        return self.dispatch_results.get(pipeline_id);
    }

    pub fn createTexture(self: *WasiWebGpuEngine, device_id: u32, desc: TextureDescriptor) !u32 {
        self.lock();
        defer self.unlock();
        if (!self.devices.contains(device_id)) return error.DeviceNotFound;
        const id = try self.allocHandleLocked();
        try self.graphics.createTexture(id, desc);
        return id;
    }

    pub fn createRenderPipeline(self: *WasiWebGpuEngine, device_id: u32, desc: RenderPipelineDescriptor) !u32 {
        self.lock();
        defer self.unlock();
        if (!self.devices.contains(device_id)) return error.DeviceNotFound;
        const id = try self.allocHandleLocked();
        try self.graphics.createRenderPipeline(id, desc);
        return id;
    }

    pub fn beginRenderPass(self: *WasiWebGpuEngine, device_id: u32, desc: RenderPassDescriptor) !u32 {
        self.lock();
        defer self.unlock();
        if (!self.devices.contains(device_id)) return error.DeviceNotFound;
        const id = try self.allocHandleLocked();
        try self.graphics.beginRenderPass(id, desc);
        return id;
    }

    pub fn renderPassSetPipeline(self: *WasiWebGpuEngine, pass_id: u32, pipeline_id: u32) !void {
        self.lock();
        defer self.unlock();
        try self.graphics.setPipeline(pass_id, pipeline_id);
    }

    pub fn renderPassDraw(self: *WasiWebGpuEngine, pass_id: u32, vertex_count: u32, instance_count: u32, first_vertex: u32, first_instance: u32) !void {
        self.lock();
        defer self.unlock();
        try self.graphics.draw(pass_id, vertex_count, instance_count, first_vertex, first_instance);
    }

    pub fn endRenderPass(self: *WasiWebGpuEngine, pass_id: u32) !void {
        self.lock();
        defer self.unlock();
        if (self.backend == .directx12) {
            const pass = self.graphics.passes.getPtr(pass_id) orelse return error.RenderPassNotFound;
            if (pass.ended) return error.RenderPassEnded;
            const tex = self.graphics.textures.getPtr(pass.color_texture_id) orelse return error.TextureNotFound;
            if (dx12_graphics.renderPassDx12(self.allocator, tex, pass.clear_color, pass.draws.items, &self.graphics.pipelines, &self.graphics.shaders)) |di| {
                const n_name = @min(di.name_len, self.hw_device_name_buf.len);
                self.hw_device_name_len = n_name;
                @memcpy(self.hw_device_name_buf[0..n_name], di.name_buf[0..n_name]);
                self.graphics.hw_render_dispatches += 1;
                pass.ended = true;
                return;
            } else |_| {}
            try self.graphics.endRenderPass(pass_id, false);
            return;
        }
        try self.graphics.endRenderPass(pass_id, self.backend != .null_backend);
    }

    pub fn readTexturePixels(self: *WasiWebGpuEngine, texture_id: u32, out_rgba8: []u8) !usize {
        self.lock();
        defer self.unlock();
        return try self.graphics.readTexturePixels(texture_id, out_rgba8);
    }
};
