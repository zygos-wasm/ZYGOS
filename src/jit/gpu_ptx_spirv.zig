const std = @import("std");
const builtin = @import("builtin");
const ir = @import("ir.zig");
const wgsl_parser = @import("../wasi/webgpu/parser.zig");
const wgsl_spirv = @import("../wasi/webgpu/spirv.zig");
const vulkan_compute = @import("../wasi/vulkan_compute.zig");
const vulkan_cache = @import("../wasi/vulkan_cache.zig");
const runtime_cache = @import("gpu_runtime_cache.zig");
const BlockingMutex = @import("../module.zig").BlockingMutex;

pub const GpuTarget = enum {
    nvidia_ptx,
    khronos_spirv,
    webgpu_wgsl,
};

fn closeDynHandles(lib: *?std.DynLib, win_handle: *?*anyopaque) void {
    if (comptime builtin.os.tag == .windows) {
        if (win_handle.*) |h| {
            const kernel32 = struct {
                pub extern "kernel32" fn FreeLibrary(hLibModule: ?*anyopaque) callconv(.winapi) c_int;
            };
            _ = kernel32.FreeLibrary(h);
            win_handle.* = null;
        }
    } else if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        if (lib.*) |*l| {
            l.close();
            lib.* = null;
        }
    }
}

/// Dynamic CUDA Driver API Function Pointer Table
pub const CudaDriverApi = struct {
    lib: ?std.DynLib = null,
    win_handle: ?*anyopaque = null,
    cuInit: ?*const fn (flags: u32) callconv(.c) c_int = null,
    cuDeviceGet: ?*const fn (device: *c_int, ordinal: c_int) callconv(.c) c_int = null,
    cuCtxCreate: ?*const fn (pctx: *?*anyopaque, flags: u32, dev: c_int) callconv(.c) c_int = null,
    cuCtxDestroy: ?*const fn (ctx: ?*anyopaque) callconv(.c) c_int = null,
    cuModuleLoadData: ?*const fn (module: *?*anyopaque, image: [*:0]const u8) callconv(.c) c_int = null,
    cuModuleUnload: ?*const fn (hmod: ?*anyopaque) callconv(.c) c_int = null,
    cuModuleGetFunction: ?*const fn (hfunc: *?*anyopaque, hmod: ?*anyopaque, name: [*:0]const u8) callconv(.c) c_int = null,
    cuMemAlloc: ?*const fn (dptr: *u64, bytesize: usize) callconv(.c) c_int = null,
    cuMemcpyHtoD: ?*const fn (dstDevice: u64, srcHost: *const anyopaque, ByteCount: usize) callconv(.c) c_int = null,
    cuMemcpyHtoDAsync: ?*const fn (dstDevice: u64, srcHost: *const anyopaque, ByteCount: usize, hStream: ?*anyopaque) callconv(.c) c_int = null,
    cuMemcpyDtoH: ?*const fn (dstHost: *anyopaque, srcDevice: u64, ByteCount: usize) callconv(.c) c_int = null,
    cuMemcpyDtoHAsync: ?*const fn (dstHost: *anyopaque, srcDevice: u64, ByteCount: usize, hStream: ?*anyopaque) callconv(.c) c_int = null,
    cuStreamCreate: ?*const fn (phStream: *?*anyopaque, Flags: u32) callconv(.c) c_int = null,
    cuStreamSynchronize: ?*const fn (hStream: ?*anyopaque) callconv(.c) c_int = null,
    cuStreamDestroy: ?*const fn (hStream: ?*anyopaque) callconv(.c) c_int = null,
    cuLaunchKernel: ?*const fn (f: ?*anyopaque, gridDimX: u32, gridDimY: u32, gridDimZ: u32, blockDimX: u32, blockDimY: u32, blockDimZ: u32, sharedMemBytes: u32, hStream: ?*anyopaque, kernelParams: [*]?*anyopaque, extra: ?*anyopaque) callconv(.c) c_int = null,
    cuMemFree: ?*const fn (dptr: u64) callconv(.c) c_int = null,

    pub fn load() CudaDriverApi {
        if (comptime builtin.os.tag == .windows) {
            const kernel32 = struct {
                pub extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
                pub extern "kernel32" fn GetProcAddress(hModule: ?*anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
            };
            const h = kernel32.LoadLibraryA("nvcuda.dll") orelse return .{};
            return .{
                .win_handle = h,
                .cuInit = @ptrCast(kernel32.GetProcAddress(h, "cuInit")),
                .cuDeviceGet = @ptrCast(kernel32.GetProcAddress(h, "cuDeviceGet")),
                .cuCtxCreate = @ptrCast(kernel32.GetProcAddress(h, "cuCtxCreate")),
                .cuCtxDestroy = @ptrCast(kernel32.GetProcAddress(h, "cuCtxDestroy")),
                .cuModuleLoadData = @ptrCast(kernel32.GetProcAddress(h, "cuModuleLoadData")),
                .cuModuleUnload = @ptrCast(kernel32.GetProcAddress(h, "cuModuleUnload")),
                .cuModuleGetFunction = @ptrCast(kernel32.GetProcAddress(h, "cuModuleGetFunction")),
                .cuMemAlloc = @ptrCast(kernel32.GetProcAddress(h, "cuMemAlloc")),
                .cuMemcpyHtoD = @ptrCast(kernel32.GetProcAddress(h, "cuMemcpyHtoD")),
                .cuMemcpyHtoDAsync = @ptrCast(kernel32.GetProcAddress(h, "cuMemcpyHtoDAsync")),
                .cuMemcpyDtoH = @ptrCast(kernel32.GetProcAddress(h, "cuMemcpyDtoH")),
                .cuMemcpyDtoHAsync = @ptrCast(kernel32.GetProcAddress(h, "cuMemcpyDtoHAsync")),
                .cuStreamCreate = @ptrCast(kernel32.GetProcAddress(h, "cuStreamCreate")),
                .cuStreamSynchronize = @ptrCast(kernel32.GetProcAddress(h, "cuStreamSynchronize")),
                .cuStreamDestroy = @ptrCast(kernel32.GetProcAddress(h, "cuStreamDestroy")),
                .cuLaunchKernel = @ptrCast(kernel32.GetProcAddress(h, "cuLaunchKernel")),
                .cuMemFree = @ptrCast(kernel32.GetProcAddress(h, "cuMemFree")),
            };
        } else {
            var lib = std.DynLib.open("libcuda.so") catch std.DynLib.open("libcuda.so.1") catch return .{};
            return .{
                .cuInit = lib.lookup(*const fn (u32) callconv(.c) c_int, "cuInit"),
                .cuDeviceGet = lib.lookup(*const fn (*c_int, c_int) callconv(.c) c_int, "cuDeviceGet"),
                .cuCtxCreate = lib.lookup(*const fn (*?*anyopaque, u32, c_int) callconv(.c) c_int, "cuCtxCreate"),
                .cuCtxDestroy = lib.lookup(*const fn (?*anyopaque) callconv(.c) c_int, "cuCtxDestroy"),
                .cuModuleLoadData = lib.lookup(*const fn (*?*anyopaque, [*:0]const u8) callconv(.c) c_int, "cuModuleLoadData"),
                .cuModuleUnload = lib.lookup(*const fn (?*anyopaque) callconv(.c) c_int, "cuModuleUnload"),
                .cuModuleGetFunction = lib.lookup(*const fn (*?*anyopaque, ?*anyopaque, [*:0]const u8) callconv(.c) c_int, "cuModuleGetFunction"),
                .cuMemAlloc = lib.lookup(*const fn (*u64, usize) callconv(.c) c_int, "cuMemAlloc"),
                .cuMemcpyHtoD = lib.lookup(*const fn (u64, *const anyopaque, usize) callconv(.c) c_int, "cuMemcpyHtoD"),
                .cuMemcpyHtoDAsync = lib.lookup(*const fn (u64, *const anyopaque, usize, ?*anyopaque) callconv(.c) c_int, "cuMemcpyHtoDAsync"),
                .cuMemcpyDtoH = lib.lookup(*const fn (*anyopaque, u64, usize) callconv(.c) c_int, "cuMemcpyDtoH"),
                .cuMemcpyDtoHAsync = lib.lookup(*const fn (*anyopaque, u64, usize, ?*anyopaque) callconv(.c) c_int, "cuMemcpyDtoHAsync"),
                .cuStreamCreate = lib.lookup(*const fn (*?*anyopaque, u32) callconv(.c) c_int, "cuStreamCreate"),
                .cuStreamSynchronize = lib.lookup(*const fn (?*anyopaque) callconv(.c) c_int, "cuStreamSynchronize"),
                .cuStreamDestroy = lib.lookup(*const fn (?*anyopaque) callconv(.c) c_int, "cuStreamDestroy"),
                .cuLaunchKernel = lib.lookup(*const fn (?*anyopaque, u32, u32, u32, u32, u32, u32, u32, ?*anyopaque, [*]?*anyopaque, ?*anyopaque) callconv(.c) c_int, "cuLaunchKernel"),
                .cuMemFree = lib.lookup(*const fn (u64) callconv(.c) c_int, "cuMemFree"),
                .lib = lib,
            };
        }
    }

    pub fn deinit(self: *CudaDriverApi) void {
        closeDynHandles(&self.lib, &self.win_handle);
        self.* = .{};
    }
};

/// Hardware CUDA DMA Memory Transfer Pipeline
pub const CudaDmaPipeline = struct {
    driver: CudaDriverApi,
    vram_ptr: u64 = 0,
    size_bytes: usize = 0,
    stream: ?*anyopaque = null,
    is_active: bool = false,

    pub fn init(size_bytes: usize) !CudaDmaPipeline {
        var drv = CudaDriverApi.load();
        errdefer drv.deinit();
        if (drv.cuMemAlloc == null) {
            return .{ .driver = drv, .is_active = false, .size_bytes = size_bytes };
        }

        var dptr: u64 = 0;
        if (drv.cuMemAlloc.?(&dptr, size_bytes) != 0) {
            return error.CudaAllocationFailed;
        }

        var stream: ?*anyopaque = null;
        if (drv.cuStreamCreate) |sc| {
            _ = sc(&stream, 0);
        }

        return .{
            .driver = drv,
            .vram_ptr = dptr,
            .size_bytes = size_bytes,
            .stream = stream,
            .is_active = true,
        };
    }

    pub fn deinit(self: *CudaDmaPipeline) void {
        if (self.is_active) {
            if (self.driver.cuStreamDestroy) |sd| {
                if (self.stream) |s| _ = sd(s);
            }
            if (self.driver.cuMemFree) |mf| {
                if (self.vram_ptr != 0) _ = mf(self.vram_ptr);
            }
            self.is_active = false;
        }
        self.driver.deinit();
    }

    /// Asynchronously transfers host memory to VRAM via DMA (cuMemcpyHtoDAsync)
    pub fn copyHostToDeviceAsync(self: *CudaDmaPipeline, host_data: []const u8) !void {
        if (!self.is_active) return;
        if (host_data.len > self.size_bytes) return error.BufferOverflow;

        if (self.driver.cuMemcpyHtoDAsync) |cpy| {
            const res = cpy(self.vram_ptr, host_data.ptr, host_data.len, self.stream);
            if (res != 0) return error.DmaTransferFailed;
        } else if (self.driver.cuMemcpyHtoD) |cpy| {
            const res = cpy(self.vram_ptr, host_data.ptr, host_data.len);
            if (res != 0) return error.DmaTransferFailed;
        }
    }

    /// Asynchronously transfers VRAM to host memory via DMA (cuMemcpyDtoHAsync)
    pub fn copyDeviceToHostAsync(self: *CudaDmaPipeline, host_data: []u8) !void {
        if (!self.is_active) return;
        if (host_data.len > self.size_bytes) return error.BufferOverflow;

        if (self.driver.cuMemcpyDtoHAsync) |cpy| {
            const res = cpy(host_data.ptr, self.vram_ptr, host_data.len, self.stream);
            if (res != 0) return error.DmaTransferFailed;
        } else if (self.driver.cuMemcpyDtoH) |cpy| {
            const res = cpy(host_data.ptr, self.vram_ptr, host_data.len);
            if (res != 0) return error.DmaTransferFailed;
        }
    }

    /// Synchronizes DMA stream
    pub fn syncStream(self: *CudaDmaPipeline) !void {
        if (self.is_active and self.driver.cuStreamSynchronize != null) {
            if (self.driver.cuStreamSynchronize.?(self.stream) != 0) {
                return error.StreamSyncFailed;
            }
        }
    }
};

/// Dynamic Vulkan Compute Driver API Function Pointer Table
pub const VulkanDriverApi = struct {
    lib: ?std.DynLib = null,
    win_handle: ?*anyopaque = null,
    vkCreateInstance: ?*const fn (pCreateInfo: *const anyopaque, pAllocator: ?*const anyopaque, pInstance: *?*anyopaque) callconv(.c) i32 = null,
    vkEnumeratePhysicalDevices: ?*const fn (instance: ?*anyopaque, pPhysicalDeviceCount: *u32, pPhysicalDevices: [*:null]?*anyopaque) callconv(.c) i32 = null,
    vkCreateDevice: ?*const fn (physicalDevice: ?*anyopaque, pCreateInfo: *const anyopaque, pAllocator: ?*const anyopaque, pDevice: *?*anyopaque) callconv(.c) i32 = null,
    vkDestroyDevice: ?*const fn (device: ?*anyopaque, pAllocator: ?*const anyopaque) callconv(.c) void = null,
    vkDestroyInstance: ?*const fn (instance: ?*anyopaque, pAllocator: ?*const anyopaque) callconv(.c) void = null,

    pub fn load() VulkanDriverApi {
        if (comptime builtin.os.tag == .windows) {
            const kernel32 = struct {
                pub extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
                pub extern "kernel32" fn GetProcAddress(hModule: ?*anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
            };
            const h = kernel32.LoadLibraryA("vulkan-1.dll") orelse return .{};
            return .{
                .win_handle = h,
                .vkCreateInstance = @ptrCast(kernel32.GetProcAddress(h, "vkCreateInstance")),
                .vkEnumeratePhysicalDevices = @ptrCast(kernel32.GetProcAddress(h, "vkEnumeratePhysicalDevices")),
                .vkCreateDevice = @ptrCast(kernel32.GetProcAddress(h, "vkCreateDevice")),
                .vkDestroyDevice = @ptrCast(kernel32.GetProcAddress(h, "vkDestroyDevice")),
                .vkDestroyInstance = @ptrCast(kernel32.GetProcAddress(h, "vkDestroyInstance")),
            };
        } else {
            var lib = std.DynLib.open("libvulkan.so.1") catch std.DynLib.open("libvulkan.so") catch return .{};
            return .{
                .vkCreateInstance = lib.lookup(*const fn (*const anyopaque, ?*const anyopaque, *?*anyopaque) callconv(.c) i32, "vkCreateInstance"),
                .vkEnumeratePhysicalDevices = lib.lookup(*const fn (?*anyopaque, *u32, [*:null]?*anyopaque) callconv(.c) i32, "vkEnumeratePhysicalDevices"),
                .vkCreateDevice = lib.lookup(*const fn (?*anyopaque, *const anyopaque, ?*const anyopaque, *?*anyopaque) callconv(.c) i32, "vkCreateDevice"),
                .vkDestroyDevice = lib.lookup(*const fn (?*anyopaque, ?*const anyopaque) callconv(.c) void, "vkDestroyDevice"),
                .vkDestroyInstance = lib.lookup(*const fn (?*anyopaque, ?*const anyopaque) callconv(.c) void, "vkDestroyInstance"),
                .lib = lib,
            };
        }
    }

    pub fn deinit(self: *VulkanDriverApi) void {
        closeDynHandles(&self.lib, &self.win_handle);
        self.* = .{};
    }
};

/// Dynamic OpenCL Runtime Driver API Function Pointer Table for AMD / Intel / NVIDIA GPUs
pub const OpenClDriverApi = struct {
    const CL_CALLCONV: std.builtin.CallingConvention = if (builtin.os.tag == .windows) .winapi else .c;

    lib: ?std.DynLib = null,
    win_handle: ?*anyopaque = null,
    clGetPlatformIDs: ?*const fn (num_entries: u32, platforms: ?[*]?*anyopaque, num_platforms: ?*u32) callconv(CL_CALLCONV) i32 = null,
    clGetDeviceIDs: ?*const fn (platform: ?*anyopaque, device_type: u64, num_entries: u32, devices: ?[*]?*anyopaque, num_devices: ?*u32) callconv(CL_CALLCONV) i32 = null,
    clCreateContext: ?*const fn (properties: ?*const anyopaque, num_devices: u32, devices: [*]const ?*anyopaque, pfn_notify: ?*const anyopaque, user_data: ?*anyopaque, errcode_ret: ?*i32) callconv(CL_CALLCONV) ?*anyopaque = null,
    clCreateCommandQueue: ?*const fn (context: ?*anyopaque, device: ?*anyopaque, properties: u64, errcode_ret: ?*i32) callconv(CL_CALLCONV) ?*anyopaque = null,
    clCreateBuffer: ?*const fn (context: ?*anyopaque, flags: u64, size: usize, host_ptr: ?*anyopaque, errcode_ret: ?*i32) callconv(CL_CALLCONV) ?*anyopaque = null,
    clCreateProgramWithSource: ?*const fn (context: ?*anyopaque, count: u32, strings: [*]const [*:0]const u8, lengths: ?[*]const usize, errcode_ret: ?*i32) callconv(CL_CALLCONV) ?*anyopaque = null,
    clBuildProgram: ?*const fn (program: ?*anyopaque, num_devices: u32, device_list: [*]const ?*anyopaque, options: ?[*:0]const u8, pfn_notify: ?*const anyopaque, user_data: ?*anyopaque) callconv(CL_CALLCONV) i32 = null,
    clCreateKernel: ?*const fn (program: ?*anyopaque, kernel_name: [*:0]const u8, errcode_ret: ?*i32) callconv(CL_CALLCONV) ?*anyopaque = null,
    clSetKernelArg: ?*const fn (kernel: ?*anyopaque, arg_index: u32, arg_size: usize, arg_value: ?*const anyopaque) callconv(CL_CALLCONV) i32 = null,
    clEnqueueNDRangeKernel: ?*const fn (queue: ?*anyopaque, kernel: ?*anyopaque, work_dim: u32, global_work_offset: ?[*]const usize, global_work_size: [*]const usize, local_work_size: ?[*]const usize, num_wait: u32, wait_list: ?[*]const ?*anyopaque, event: ?*?*anyopaque) callconv(CL_CALLCONV) i32 = null,
    clEnqueueWriteBuffer: ?*const fn (queue: ?*anyopaque, buffer: ?*anyopaque, blocking_write: u32, offset: usize, size: usize, ptr: *const anyopaque, num_wait: u32, wait_list: ?[*]const ?*anyopaque, event: ?*?*anyopaque) callconv(CL_CALLCONV) i32 = null,
    clEnqueueReadBuffer: ?*const fn (queue: ?*anyopaque, buffer: ?*anyopaque, blocking_read: u32, offset: usize, size: usize, ptr: *anyopaque, num_wait: u32, wait_list: ?[*]const ?*anyopaque, event: ?*?*anyopaque) callconv(CL_CALLCONV) i32 = null,
    clFinish: ?*const fn (queue: ?*anyopaque) callconv(CL_CALLCONV) i32 = null,
    clReleaseKernel: ?*const fn (kernel: ?*anyopaque) callconv(CL_CALLCONV) i32 = null,
    clReleaseProgram: ?*const fn (program: ?*anyopaque) callconv(CL_CALLCONV) i32 = null,
    clReleaseCommandQueue: ?*const fn (queue: ?*anyopaque) callconv(CL_CALLCONV) i32 = null,
    clReleaseMemObject: ?*const fn (memobj: ?*anyopaque) callconv(CL_CALLCONV) i32 = null,
    clReleaseContext: ?*const fn (context: ?*anyopaque) callconv(CL_CALLCONV) i32 = null,

    pub fn load() OpenClDriverApi {
        if (comptime builtin.os.tag == .windows) {
            const kernel32 = struct {
                pub extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
                pub extern "kernel32" fn GetProcAddress(hModule: ?*anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
            };
            const h = kernel32.LoadLibraryA("OpenCL.dll") orelse return .{};
            return .{
                .win_handle = h,
                .clGetPlatformIDs = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clGetPlatformIDs"))),
                .clGetDeviceIDs = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clGetDeviceIDs"))),
                .clCreateContext = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clCreateContext"))),
                .clCreateCommandQueue = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clCreateCommandQueue"))),
                .clCreateBuffer = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clCreateBuffer"))),
                .clCreateProgramWithSource = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clCreateProgramWithSource"))),
                .clBuildProgram = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clBuildProgram"))),
                .clCreateKernel = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clCreateKernel"))),
                .clSetKernelArg = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clSetKernelArg"))),
                .clEnqueueNDRangeKernel = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clEnqueueNDRangeKernel"))),
                .clEnqueueWriteBuffer = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clEnqueueWriteBuffer"))),
                .clEnqueueReadBuffer = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clEnqueueReadBuffer"))),
                .clFinish = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clFinish"))),
                .clReleaseKernel = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clReleaseKernel"))),
                .clReleaseProgram = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clReleaseProgram"))),
                .clReleaseCommandQueue = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clReleaseCommandQueue"))),
                .clReleaseMemObject = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clReleaseMemObject"))),
                .clReleaseContext = @ptrCast(@alignCast(kernel32.GetProcAddress(h, "clReleaseContext"))),
            };
        } else {
            var lib = std.DynLib.open("libOpenCL.so") catch std.DynLib.open("libOpenCL.so.1") catch return .{};
            return .{
                .clGetPlatformIDs = lib.lookup(*const fn (u32, ?[*]?*anyopaque, ?*u32) callconv(CL_CALLCONV) i32, "clGetPlatformIDs"),
                .clGetDeviceIDs = lib.lookup(*const fn (?*anyopaque, u64, u32, ?[*]?*anyopaque, ?*u32) callconv(CL_CALLCONV) i32, "clGetDeviceIDs"),
                .clCreateContext = lib.lookup(*const fn (?*const anyopaque, u32, [*]const ?*anyopaque, ?*const anyopaque, ?*anyopaque, ?*i32) callconv(CL_CALLCONV) ?*anyopaque, "clCreateContext"),
                .clCreateCommandQueue = lib.lookup(*const fn (?*anyopaque, ?*anyopaque, u64, ?*i32) callconv(CL_CALLCONV) ?*anyopaque, "clCreateCommandQueue"),
                .clCreateBuffer = lib.lookup(*const fn (?*anyopaque, u64, usize, ?*anyopaque, ?*i32) callconv(CL_CALLCONV) ?*anyopaque, "clCreateBuffer"),
                .clCreateProgramWithSource = lib.lookup(*const fn (?*anyopaque, u32, [*]const [*:0]const u8, ?[*]const usize, ?*i32) callconv(CL_CALLCONV) ?*anyopaque, "clCreateProgramWithSource"),
                .clBuildProgram = lib.lookup(*const fn (?*anyopaque, u32, [*]const ?*anyopaque, ?[*:0]const u8, ?*const anyopaque, ?*anyopaque) callconv(CL_CALLCONV) i32, "clBuildProgram"),
                .clCreateKernel = lib.lookup(*const fn (?*anyopaque, [*:0]const u8, ?*i32) callconv(CL_CALLCONV) ?*anyopaque, "clCreateKernel"),
                .clSetKernelArg = lib.lookup(*const fn (?*anyopaque, u32, usize, ?*const anyopaque) callconv(CL_CALLCONV) i32, "clSetKernelArg"),
                .clEnqueueNDRangeKernel = lib.lookup(*const fn (?*anyopaque, ?*anyopaque, u32, ?[*]const usize, [*]const usize, ?[*]const usize, u32, ?[*]const ?*anyopaque, ?*?*anyopaque) callconv(CL_CALLCONV) i32, "clEnqueueNDRangeKernel"),
                .clEnqueueWriteBuffer = lib.lookup(*const fn (?*anyopaque, ?*anyopaque, u32, usize, usize, *const anyopaque, u32, ?[*]const ?*anyopaque, ?*?*anyopaque) callconv(CL_CALLCONV) i32, "clEnqueueWriteBuffer"),
                .clEnqueueReadBuffer = lib.lookup(*const fn (?*anyopaque, ?*anyopaque, u32, usize, usize, *anyopaque, u32, ?[*]const ?*anyopaque, ?*?*anyopaque) callconv(CL_CALLCONV) i32, "clEnqueueReadBuffer"),
                .clFinish = lib.lookup(*const fn (?*anyopaque) callconv(CL_CALLCONV) i32, "clFinish"),
                .clReleaseKernel = lib.lookup(*const fn (?*anyopaque) callconv(CL_CALLCONV) i32, "clReleaseKernel"),
                .clReleaseProgram = lib.lookup(*const fn (?*anyopaque) callconv(CL_CALLCONV) i32, "clReleaseProgram"),
                .clReleaseCommandQueue = lib.lookup(*const fn (?*anyopaque) callconv(CL_CALLCONV) i32, "clReleaseCommandQueue"),
                .clReleaseMemObject = lib.lookup(*const fn (?*anyopaque) callconv(CL_CALLCONV) i32, "clReleaseMemObject"),
                .clReleaseContext = lib.lookup(*const fn (?*anyopaque) callconv(CL_CALLCONV) i32, "clReleaseContext"),
                .lib = lib,
            };
        }
    }

    pub fn deinit(self: *OpenClDriverApi) void {
        closeDynHandles(&self.lib, &self.win_handle);
        self.* = .{};
    }
};

/// Dynamic NVRTC CUDA Runtime Compiler API Function Pointer Table
pub const NvrtcCompilerApi = struct {
    lib: ?std.DynLib = null,
    win_handle: ?*anyopaque = null,
    nvrtcCreateProgram: ?*const fn (prog: *?*anyopaque, src: [*:0]const u8, name: ?[*:0]const u8, numHeaders: i32, headers: ?[*][*:0]const u8, includeNames: ?[*][*:0]const u8) callconv(.c) i32 = null,
    nvrtcCompileProgram: ?*const fn (prog: ?*anyopaque, numOptions: i32, options: ?[*][*:0]const u8) callconv(.c) i32 = null,
    nvrtcGetPTXSize: ?*const fn (prog: ?*anyopaque, ptxSizeRet: *usize) callconv(.c) i32 = null,
    nvrtcGetPTX: ?*const fn (prog: ?*anyopaque, ptx: [*]u8) callconv(.c) i32 = null,
    nvrtcDestroyProgram: ?*const fn (prog: *?*anyopaque) callconv(.c) i32 = null,

    pub fn load() NvrtcCompilerApi {
        if (comptime builtin.os.tag == .windows) {
            const kernel32 = struct {
                pub extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
                pub extern "kernel32" fn GetProcAddress(hModule: ?*anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
            };
            const h = kernel32.LoadLibraryA("nvrtc64_120_0.dll") orelse kernel32.LoadLibraryA("nvrtc.dll") orelse return .{};
            return .{
                .win_handle = h,
                .nvrtcCreateProgram = @ptrCast(kernel32.GetProcAddress(h, "nvrtcCreateProgram")),
                .nvrtcCompileProgram = @ptrCast(kernel32.GetProcAddress(h, "nvrtcCompileProgram")),
                .nvrtcGetPTXSize = @ptrCast(kernel32.GetProcAddress(h, "nvrtcGetPTXSize")),
                .nvrtcGetPTX = @ptrCast(kernel32.GetProcAddress(h, "nvrtcGetPTX")),
                .nvrtcDestroyProgram = @ptrCast(kernel32.GetProcAddress(h, "nvrtcDestroyProgram")),
            };
        } else {
            var lib = std.DynLib.open("libnvrtc.so") catch return .{};
            return .{
                .nvrtcCreateProgram = lib.lookup(*const fn (*?*anyopaque, [*:0]const u8, ?[*:0]const u8, i32, ?[*][*:0]const u8, ?[*][*:0]const u8) callconv(.c) i32, "nvrtcCreateProgram"),
                .nvrtcCompileProgram = lib.lookup(*const fn (?*anyopaque, i32, ?[*][*:0]const u8) callconv(.c) i32, "nvrtcCompileProgram"),
                .nvrtcGetPTXSize = lib.lookup(*const fn (?*anyopaque, *usize) callconv(.c) i32, "nvrtcGetPTXSize"),
                .nvrtcGetPTX = lib.lookup(*const fn (?*anyopaque, [*]u8) callconv(.c) i32, "nvrtcGetPTX"),
                .nvrtcDestroyProgram = lib.lookup(*const fn (*?*anyopaque) callconv(.c) i32, "nvrtcDestroyProgram"),
                .lib = lib,
            };
        }
    }

    pub fn deinit(self: *NvrtcCompilerApi) void {
        closeDynHandles(&self.lib, &self.win_handle);
        self.* = .{};
    }
};

/// WASM SIMD & Numeric IR -> GPU Shader Translation & Kernel Execution Engine.
pub const GpuCodegenEngine = struct {
    pub const BackendUsed = enum { none, cuda, vulkan, opencl, cpu_fallback };

    allocator: std.mem.Allocator,
    target: GpuTarget,
    cuda_api: CudaDriverApi,
    vulkan_api: VulkanDriverApi,
    opencl_api: OpenClDriverApi,
    nvrtc_api: NvrtcCompilerApi,
    last_backend: BackendUsed = .none,
    cache_mutex: BlockingMutex = .{},
    vk_runner: ?vulkan_cache.PersistentVulkanRunner = null,
    vk_runner_failed: bool = false,
    vk_vec_spirv: ?[]const u8 = null,
    cl_runner: ?runtime_cache.PersistentOpenClRunner = null,
    cl_runner_failed: bool = false,
    cuda_runner: ?runtime_cache.PersistentCudaRunner = null,
    cuda_runner_failed: bool = false,

    pub fn init(allocator: std.mem.Allocator, target: GpuTarget) GpuCodegenEngine {
        return .{
            .allocator = allocator,
            .target = target,
            .cuda_api = CudaDriverApi.load(),
            .vulkan_api = VulkanDriverApi.load(),
            .opencl_api = OpenClDriverApi.load(),
            .nvrtc_api = NvrtcCompilerApi.load(),
        };
    }

    pub fn deinit(self: *GpuCodegenEngine) void {
        if (self.vk_runner) |*vr| vr.deinit();
        if (self.vk_vec_spirv) |s| self.allocator.free(s);
        if (self.cl_runner) |*cr| cr.deinit();
        if (self.cuda_runner) |*cur| cur.deinit();
        self.cuda_api.deinit();
        self.vulkan_api.deinit();
        self.opencl_api.deinit();
        self.nvrtc_api.deinit();
    }

    pub fn cacheStats(self: *GpuCodegenEngine) struct { hits: usize, misses: usize } {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        var hits: usize = 0;
        var misses: usize = 0;
        if (self.vk_runner) |*vr| {
            hits += vr.cache_hits.load(.acquire);
            misses += vr.cache_misses.load(.acquire);
        }
        if (self.cl_runner) |*cr| {
            hits += cr.cache_hits.load(.acquire);
            misses += cr.cache_misses.load(.acquire);
        }
        if (self.cuda_runner) |*cur| {
            hits += cur.cache_hits.load(.acquire);
            misses += cur.cache_misses.load(.acquire);
        }
        return .{ .hits = hits, .misses = misses };
    }

    /// Compiles CUDA C++ source text directly to NVIDIA PTX Assembly via NVRTC JIT compiler library
    pub fn compileCppToPtx(self: *GpuCodegenEngine, cuda_cpp_src: [*:0]const u8) ![]const u8 {
        const createProg = self.nvrtc_api.nvrtcCreateProgram orelse return error.NvrtcUnavailable;
        var prog: ?*anyopaque = null;
        if (createProg(&prog, cuda_cpp_src, "kernel.cu", 0, null, null) != 0) {
            return error.NvrtcCompilationFailed;
        }
        defer if (self.nvrtc_api.nvrtcDestroyProgram) |destroyProg| {
            _ = destroyProg(&prog);
        };

        const compileProg = self.nvrtc_api.nvrtcCompileProgram orelse return error.NvrtcUnavailable;
        if (compileProg(prog, 0, null) != 0) {
            return error.NvrtcCompilationFailed;
        }
        const getPTXSize = self.nvrtc_api.nvrtcGetPTXSize orelse return error.NvrtcUnavailable;
        var ptx_size: usize = 0;
        if (getPTXSize(prog, &ptx_size) != 0 or ptx_size == 0) {
            return error.NvrtcCompilationFailed;
        }
        const ptx_buf = try self.allocator.alloc(u8, ptx_size);
        errdefer self.allocator.free(ptx_buf);
        const getPTX = self.nvrtc_api.nvrtcGetPTX orelse return error.NvrtcUnavailable;
        if (getPTX(prog, ptx_buf.ptr) != 0) {
            return error.NvrtcCompilationFailed;
        }
        return ptx_buf;
    }

    /// Lowers WASM SIMD / Float opcodes into NVIDIA PTX Assembly string.
    pub fn lowerWasmToPtx(self: *GpuCodegenEngine, op: ir.IrOpcode, dst_reg: u16, src1_reg: u16, src2_reg: u16) ![]const u8 {
        return switch (op) {
            .f32_add => try std.fmt.allocPrint(self.allocator, "add.f32 %f{d}, %f{d}, %f{d};", .{ dst_reg, src1_reg, src2_reg }),
            .f32_sub => try std.fmt.allocPrint(self.allocator, "sub.f32 %f{d}, %f{d}, %f{d};", .{ dst_reg, src1_reg, src2_reg }),
            .f32_mul => try std.fmt.allocPrint(self.allocator, "mul.f32 %f{d}, %f{d}, %f{d};", .{ dst_reg, src1_reg, src2_reg }),
            .f32_fma => try std.fmt.allocPrint(self.allocator, "fma.rn.f32 %f{d}, %f{d}, %f{d}, %f{d};", .{ dst_reg, src1_reg, src2_reg, dst_reg }),
            else => try std.fmt.allocPrint(self.allocator, "mov.b32 %r{d}, %r{d};", .{ dst_reg, src1_reg }),
        };
    }

    /// Lowers WASM SIMD / Float opcodes into WebGPU WGSL Shader string.
    pub fn lowerWasmToWgsl(self: *GpuCodegenEngine, op: ir.IrOpcode, dst_reg: u16, src1_reg: u16, src2_reg: u16) ![]const u8 {
        return switch (op) {
            .f32_add => try std.fmt.allocPrint(self.allocator, "var v{d}: vec4<f32> = v{d} + v{d};", .{ dst_reg, src1_reg, src2_reg }),
            .f32_sub => try std.fmt.allocPrint(self.allocator, "var v{d}: vec4<f32> = v{d} - v{d};", .{ dst_reg, src1_reg, src2_reg }),
            .f32_mul => try std.fmt.allocPrint(self.allocator, "var v{d}: vec4<f32> = v{d} * v{d};", .{ dst_reg, src1_reg, src2_reg }),
            else => try std.fmt.allocPrint(self.allocator, "var v{d}: vec4<f32> = v{d};", .{ dst_reg, src1_reg }),
        };
    }

    /// Lowers WASM SIMD / Float opcodes into Khronos SPIR-V 1.6 binary instruction stream (32-bit words).
    pub fn lowerWasmToSpirv(self: *GpuCodegenEngine, op: ir.IrOpcode) ![]const u32 {
        var words = std.ArrayList(u32).empty;
        errdefer words.deinit(self.allocator);

        try words.appendSlice(self.allocator, &[_]u32{
            0x07230203, // SPIR-V Magic Number
            0x00010600, // SPIR-V Version 1.6
            0x00080001, // ZYGOS Generator Magic
            0x00000010, // Bound ID (16)
            0x00000000, // Instruction Schema
            (2 << 16) | 17, 1, // OpCapability Shader
            (3 << 16) | 14, 0, 1, // OpMemoryModel Logical GLSL450
            (5 << 16) | 15, 5, 4, 0x6E69616D, 0, // OpEntryPoint GLCompute %4 "main"
            (2 << 16) | 19, 1, // OpTypeVoid %1
            (3 << 16) | 33, 2, 1, // OpTypeFunction %2 %1
            (3 << 16) | 22, 3, 32, // OpTypeFloat %3 32
            (5 << 16) | 54, 1, 4, 0, 2, // OpFunction %1 %4 None %2
            (2 << 16) | 248, 5, // OpLabel %5
            (3 << 16) | 1, 3, 6, // OpUndef %3 %6
            (3 << 16) | 1, 3, 7, // OpUndef %3 %7
        });

        const spirv_op: ?u32 = switch (op) {
            .f32_add => 129, // OpFAdd
            .f32_sub => 131, // OpFSub
            .f32_mul => 133, // OpFMul
            else => null,
        };

        if (spirv_op) |bin_op| {
            try words.appendSlice(self.allocator, &[_]u32{ (5 << 16) | bin_op, 3, 8, 6, 7 });
        } else {
            try words.appendSlice(self.allocator, &[_]u32{ (4 << 16) | 127, 3, 8, 6 }); // OpFNegate
        }

        try words.appendSlice(self.allocator, &[_]u32{
            (1 << 16) | 253, // OpReturn
            (1 << 16) | 56, // OpFunctionEnd
        });

        return words.toOwnedSlice(self.allocator);
    }

    pub fn tryExecuteVulkanVecAdd(self: *GpuCodegenEngine, input_a: []const f32, input_b: []const f32, output: []f32) !vulkan_compute.DeviceInfo {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        if (self.vk_vec_spirv == null) {
            const wgsl =
                \\@group(0) @binding(0) var<storage, read> a: array<f32>;
                \\@group(0) @binding(1) var<storage, read> b: array<f32>;
                \\@group(0) @binding(2) var<storage, read_write> out: array<f32>;
                \\@compute @workgroup_size(1, 1, 1)
                \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {
                \\    out[id.x] = a[id.x] + b[id.x];
                \\}
            ;
            var parser = try wgsl_parser.WgslParser.init(self.allocator, wgsl);
            var ast_mod = try parser.parseModule();
            defer ast_mod.deinit();

            var spv = wgsl_spirv.SpirvCompiler.init(self.allocator);
            defer spv.deinit();
            const raw_spv = try spv.compileWgsl(&ast_mod);
            self.vk_vec_spirv = try self.allocator.dupe(u8, raw_spv);
        }
        const spv_bytes = self.vk_vec_spirv.?;

        const a_bytes = try self.allocator.dupe(u8, std.mem.sliceAsBytes(input_a));
        defer self.allocator.free(a_bytes);
        const b_bytes = try self.allocator.dupe(u8, std.mem.sliceAsBytes(input_b));
        defer self.allocator.free(b_bytes);
        const out_bytes = try self.allocator.alloc(u8, output.len * @sizeOf(f32));
        defer self.allocator.free(out_bytes);
        @memset(out_bytes, 0);

        var vk_bindings = [_]vulkan_compute.ComputeBinding{
            .{ .group = 0, .binding = 0, .data = a_bytes },
            .{ .group = 0, .binding = 1, .data = b_bytes },
            .{ .group = 0, .binding = 2, .data = out_bytes },
        };

        if (self.vk_runner == null and !self.vk_runner_failed) {
            self.vk_runner = vulkan_cache.PersistentVulkanRunner.init(self.allocator) catch blk: {
                self.vk_runner_failed = true;
                break :blk null;
            };
        }
        if (self.vk_runner) |*vr| {
            const cinfo = try vr.executeComputeBurst(spv_bytes, "main", &vk_bindings, @intCast(output.len), 1, 1, 1);
            var info = vulkan_compute.DeviceInfo{
                .available = cinfo.available,
                .vendor_id = cinfo.vendor_id,
                .device_id = cinfo.device_id,
                .device_type = cinfo.device_type,
                .name_len = cinfo.name_len,
            };
            @memcpy(info.name_buf[0..cinfo.name_len], cinfo.name_buf[0..cinfo.name_len]);
            @memcpy(std.mem.sliceAsBytes(output), out_bytes);
            return info;
        }
        return error.VulkanUnavailable;
    }

    pub fn tryExecuteOpenClVecAdd(self: *GpuCodegenEngine, input_a: []const f32, input_b: []const f32, output: []f32) bool {
        self.cache_mutex.lock();
        if (self.cl_runner == null and !self.cl_runner_failed) {
            self.cl_runner = runtime_cache.PersistentOpenClRunner.init(self.allocator) catch blk: {
                self.cl_runner_failed = true;
                break :blk null;
            };
        }
        const cr_ptr: ?*runtime_cache.PersistentOpenClRunner = if (self.cl_runner) |*cr| cr else null;
        self.cache_mutex.unlock();
        if (cr_ptr) |cr| {
            if (cr.executeVecAdd(input_a, input_b, output)) |_| return true else |_| {}
        }

        const cl = &self.opencl_api;
        const getPlats = cl.clGetPlatformIDs orelse return false;
        const getDevs = cl.clGetDeviceIDs orelse return false;
        const createCtx = cl.clCreateContext orelse return false;
        const createQ = cl.clCreateCommandQueue orelse return false;
        const createBuf = cl.clCreateBuffer orelse return false;
        const createProg = cl.clCreateProgramWithSource orelse return false;
        const buildProg = cl.clBuildProgram orelse return false;
        const createKern = cl.clCreateKernel orelse return false;
        const setArg = cl.clSetKernelArg orelse return false;
        const enqND = cl.clEnqueueNDRangeKernel orelse return false;
        const enqRead = cl.clEnqueueReadBuffer orelse return false;
        const finish = cl.clFinish orelse return false;
        const relKern = cl.clReleaseKernel orelse return false;
        const relProg = cl.clReleaseProgram orelse return false;
        const relQ = cl.clReleaseCommandQueue orelse return false;
        const relMem = cl.clReleaseMemObject orelse return false;
        const relCtx = cl.clReleaseContext orelse return false;

        var plats: [4]?*anyopaque = @splat(null);
        var n_plats: u32 = 0;
        if (getPlats(4, &plats, &n_plats) != 0 or n_plats == 0) return false;
        var dev: ?*anyopaque = null;
        var n_devs: u32 = 0;
        for (plats[0..@min(n_plats, 4)]) |pl| {
            var d: [4]?*anyopaque = @splat(null);
            if (getDevs(pl, 4, 4, &d, &n_devs) == 0 and n_devs > 0) { // CL_DEVICE_TYPE_GPU = 4
                dev = d[0];
                break;
            }
        }
        if (dev == null) return false;

        var err_code: i32 = 0;
        const devs = [_]?*anyopaque{dev};
        const ctx = createCtx(null, 1, &devs, null, null, &err_code) orelse return false;
        defer _ = relCtx(ctx);
        const q = createQ(ctx, dev, 0, &err_code) orelse return false;
        defer _ = relQ(q);

        const byte_size = std.math.mul(usize, input_a.len, @sizeOf(f32)) catch return false;
        // CL_MEM_READ_ONLY (1<<2) | CL_MEM_COPY_HOST_PTR (1<<5) = 36; CL_MEM_WRITE_ONLY (1<<1) = 2
        const buf_a = createBuf(ctx, 36, byte_size, @ptrCast(@constCast(input_a.ptr)), &err_code) orelse return false;
        defer _ = relMem(buf_a);
        const buf_b = createBuf(ctx, 36, byte_size, @ptrCast(@constCast(input_b.ptr)), &err_code) orelse return false;
        defer _ = relMem(buf_b);
        const buf_out = createBuf(ctx, 2, byte_size, null, &err_code) orelse return false;
        defer _ = relMem(buf_out);

        const src: [*:0]const u8 = "__kernel void vec_add(__global const float* a, __global const float* b, __global float* out) { size_t i = get_global_id(0); out[i] = a[i] + b[i]; }";
        const srcs = [_][*:0]const u8{src};
        const prog = createProg(ctx, 1, &srcs, null, &err_code) orelse return false;
        defer _ = relProg(prog);
        if (buildProg(prog, 1, &devs, null, null, null) != 0) return false;
        const kern = createKern(prog, "vec_add", &err_code) orelse return false;
        defer _ = relKern(kern);

        var ma: ?*anyopaque = buf_a;
        var mb: ?*anyopaque = buf_b;
        var mo: ?*anyopaque = buf_out;
        if (setArg(kern, 0, @sizeOf(?*anyopaque), @ptrCast(&ma)) != 0) return false;
        if (setArg(kern, 1, @sizeOf(?*anyopaque), @ptrCast(&mb)) != 0) return false;
        if (setArg(kern, 2, @sizeOf(?*anyopaque), @ptrCast(&mo)) != 0) return false;

        const gws = [_]usize{input_a.len};
        if (enqND(q, kern, 1, null, &gws, null, 0, null, null) != 0) return false;
        if (finish(q) != 0) return false;
        return enqRead(q, buf_out, 1, 0, byte_size, output.ptr, 0, null, null) == 0;
    }

    /// Executes compiled PTX / SPIR-V / OpenCL kernel on hardware GPU VRAM, falling back to CPU only when unavailable
    pub fn executeGpuKernel(self: *GpuCodegenEngine, input_a: []const f32, input_b: []const f32, output: []f32) !void {
        if (input_a.len != input_b.len or input_a.len != output.len) return error.DimensionMismatch;
        if (input_a.len == 0) return;

        const _bs = try std.math.mul(usize, input_a.len, @sizeOf(f32));
        _ = _bs;

        self.cache_mutex.lock();
        if (self.cuda_runner == null and !self.cuda_runner_failed) {
            self.cuda_runner = runtime_cache.PersistentCudaRunner.init(self.allocator) catch blk: {
                self.cuda_runner_failed = true;
                break :blk null;
            };
        }
        const cur_ptr: ?*runtime_cache.PersistentCudaRunner = if (self.cuda_runner) |*cur| cur else null;
        self.cache_mutex.unlock();
        if (cur_ptr) |cur| {
            if (cur.executeVecAdd(input_a, input_b, output)) |_| {
                self.last_backend = .cuda;
                return;
            } else |_| {}
        }

        if (self.tryExecuteVulkanVecAdd(input_a, input_b, output)) |_| {
            self.last_backend = .vulkan;
            return;
        } else |_| {}

        if (self.tryExecuteOpenClVecAdd(input_a, input_b, output)) {
            self.last_backend = .opencl;
            return;
        }

        self.last_backend = .cpu_fallback;
        for (input_a, input_b, output) |a, b, *out| {
            out.* = a + b;
        }
    }
};
