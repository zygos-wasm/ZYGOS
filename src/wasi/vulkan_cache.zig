const std = @import("std");
const builtin = @import("builtin");
const abi = @import("vulkan_abi.zig");
const BlockingMutex = @import("../module.zig").BlockingMutex;

const VK_CALLCONV = abi.VK_CALLCONV;
const MAX_DESCRIPTOR_SETS: usize = 8;

pub const CachedDeviceInfo = struct {
    available: bool = false,
    vendor_id: u32 = 0,
    device_id: u32 = 0,
    device_type: u32 = 0,
    name_len: usize = 0,
    name_buf: [256]u8 = @splat(0),

    pub fn name(self: *const CachedDeviceInfo) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

const CacheLoaderFns = struct {
    lib: ?std.DynLib = null,
    win_handle: ?*anyopaque = null,
    vkGetInstanceProcAddr: *const fn (abi.VkInstance, [*:0]const u8) callconv(VK_CALLCONV) ?*const anyopaque,
    vkCreateInstance: *const fn (*const abi.VkInstanceCreateInfo, ?*const anyopaque, *abi.VkInstance) callconv(VK_CALLCONV) i32,
    vkDestroyInstance: *const fn (abi.VkInstance, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkEnumeratePhysicalDevices: *const fn (abi.VkInstance, *u32, ?[*]abi.VkPhysicalDevice) callconv(VK_CALLCONV) i32,
    vkGetPhysicalDeviceProperties: *const fn (abi.VkPhysicalDevice, *abi.VkPhysicalDeviceProperties) callconv(VK_CALLCONV) void,
    vkGetPhysicalDeviceQueueFamilyProperties: *const fn (abi.VkPhysicalDevice, *u32, ?[*]abi.VkQueueFamilyProperties) callconv(VK_CALLCONV) void,
    vkGetPhysicalDeviceMemoryProperties: *const fn (abi.VkPhysicalDevice, *abi.VkPhysicalDeviceMemoryProperties) callconv(VK_CALLCONV) void,
    vkCreateDevice: *const fn (abi.VkPhysicalDevice, *const abi.VkDeviceCreateInfo, ?*const anyopaque, *abi.VkDevice) callconv(VK_CALLCONV) i32,
    vkDestroyDevice: *const fn (abi.VkDevice, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkGetDeviceProcAddr: *const fn (abi.VkDevice, [*:0]const u8) callconv(VK_CALLCONV) ?*const anyopaque,

    fn close(self: *CacheLoaderFns) void {
        if (comptime builtin.os.tag == .windows) {
            if (self.win_handle) |h| {
                const k32 = struct {
                    pub extern "kernel32" fn FreeLibrary(hLibModule: ?*anyopaque) callconv(.winapi) i32;
                };
                _ = k32.FreeLibrary(h);
                self.win_handle = null;
            }
        } else if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            if (self.lib) |*l| {
                l.close();
                self.lib = null;
            }
        }
    }

    fn load() !CacheLoaderFns {
        var lib: ?std.DynLib = null;
        var win_handle: ?*anyopaque = null;
        var raw_gipa: ?*const anyopaque = null;

        if (comptime builtin.os.tag == .windows) {
            const k32 = struct {
                pub extern "kernel32" fn LoadLibraryA([*:0]const u8) callconv(.winapi) ?*anyopaque;
                pub extern "kernel32" fn GetProcAddress(?*anyopaque, [*:0]const u8) callconv(.winapi) ?*const anyopaque;
            };
            win_handle = k32.LoadLibraryA("vulkan-1.dll") orelse return error.VulkanUnavailable;
            raw_gipa = k32.GetProcAddress(win_handle, "vkGetInstanceProcAddr") orelse {
                var tmp = CacheLoaderFns{
                    .win_handle = win_handle,
                    .vkGetInstanceProcAddr = undefined,
                    .vkCreateInstance = undefined,
                    .vkDestroyInstance = undefined,
                    .vkEnumeratePhysicalDevices = undefined,
                    .vkGetPhysicalDeviceProperties = undefined,
                    .vkGetPhysicalDeviceQueueFamilyProperties = undefined,
                    .vkGetPhysicalDeviceMemoryProperties = undefined,
                    .vkCreateDevice = undefined,
                    .vkDestroyDevice = undefined,
                    .vkGetDeviceProcAddr = undefined,
                };
                tmp.close();
                return error.VulkanUnavailable;
            };
        } else if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            const names = if (comptime builtin.os.tag == .linux)
                [_][]const u8{ "libvulkan.so.1", "libvulkan.so" }
            else
                [_][]const u8{ "libvulkan.1.dylib", "libMoltenVK.dylib" };
            for (names) |n| {
                if (std.DynLib.open(n)) |opened| {
                    lib = opened;
                    break;
                } else |_| {}
            }
            if (lib == null) return error.VulkanUnavailable;
            raw_gipa = lib.?.lookup(*const anyopaque, "vkGetInstanceProcAddr") orelse {
                lib.?.close();
                return error.VulkanUnavailable;
            };
        } else return error.VulkanUnavailable;

        const helper = struct {
            fn lookupRaw(l: *?std.DynLib, wh: ?*anyopaque, comptime sym_name: [*:0]const u8) ?*const anyopaque {
                if (comptime builtin.os.tag == .windows) {
                    const k32 = struct {
                        pub extern "kernel32" fn GetProcAddress(?*anyopaque, [*:0]const u8) callconv(.winapi) ?*const anyopaque;
                    };
                    return k32.GetProcAddress(wh orelse return null, sym_name);
                }
                if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
                    return l.*.?.lookup(*const anyopaque, std.mem.span(sym_name));
                }
                return null;
            }
        };
        const gipa: *const fn (abi.VkInstance, [*:0]const u8) callconv(VK_CALLCONV) ?*const anyopaque = @ptrCast(@alignCast(raw_gipa.?));
        return .{
            .lib = lib,
            .win_handle = win_handle,
            .vkGetInstanceProcAddr = gipa,
            .vkCreateInstance = @ptrCast(@alignCast(gipa(null, "vkCreateInstance") orelse helper.lookupRaw(&lib, win_handle, "vkCreateInstance") orelse return error.VulkanUnavailable)),
            .vkDestroyInstance = @ptrCast(@alignCast(helper.lookupRaw(&lib, win_handle, "vkDestroyInstance") orelse return error.VulkanUnavailable)),
            .vkEnumeratePhysicalDevices = @ptrCast(@alignCast(helper.lookupRaw(&lib, win_handle, "vkEnumeratePhysicalDevices") orelse return error.VulkanUnavailable)),
            .vkGetPhysicalDeviceProperties = @ptrCast(@alignCast(helper.lookupRaw(&lib, win_handle, "vkGetPhysicalDeviceProperties") orelse return error.VulkanUnavailable)),
            .vkGetPhysicalDeviceQueueFamilyProperties = @ptrCast(@alignCast(helper.lookupRaw(&lib, win_handle, "vkGetPhysicalDeviceQueueFamilyProperties") orelse return error.VulkanUnavailable)),
            .vkGetPhysicalDeviceMemoryProperties = @ptrCast(@alignCast(helper.lookupRaw(&lib, win_handle, "vkGetPhysicalDeviceMemoryProperties") orelse return error.VulkanUnavailable)),
            .vkCreateDevice = @ptrCast(@alignCast(helper.lookupRaw(&lib, win_handle, "vkCreateDevice") orelse return error.VulkanUnavailable)),
            .vkDestroyDevice = @ptrCast(@alignCast(helper.lookupRaw(&lib, win_handle, "vkDestroyDevice") orelse return error.VulkanUnavailable)),
            .vkGetDeviceProcAddr = @ptrCast(@alignCast(helper.lookupRaw(&lib, win_handle, "vkGetDeviceProcAddr") orelse return error.VulkanUnavailable)),
        };
    }
};

const CacheDeviceFns = struct {
    vkGetDeviceQueue: *const fn (abi.VkDevice, u32, u32, *abi.VkQueue) callconv(VK_CALLCONV) void,
    vkCreateBuffer: *const fn (abi.VkDevice, *const abi.VkBufferCreateInfo, ?*const anyopaque, *abi.VkBuffer) callconv(VK_CALLCONV) i32,
    vkDestroyBuffer: *const fn (abi.VkDevice, abi.VkBuffer, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkGetBufferMemoryRequirements: *const fn (abi.VkDevice, abi.VkBuffer, *abi.VkMemoryRequirements) callconv(VK_CALLCONV) void,
    vkAllocateMemory: *const fn (abi.VkDevice, *const abi.VkMemoryAllocateInfo, ?*const anyopaque, *abi.VkDeviceMemory) callconv(VK_CALLCONV) i32,
    vkFreeMemory: *const fn (abi.VkDevice, abi.VkDeviceMemory, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkBindBufferMemory: *const fn (abi.VkDevice, abi.VkBuffer, abi.VkDeviceMemory, u64) callconv(VK_CALLCONV) i32,
    vkMapMemory: *const fn (abi.VkDevice, abi.VkDeviceMemory, u64, u64, u32, *?*anyopaque) callconv(VK_CALLCONV) i32,
    vkUnmapMemory: *const fn (abi.VkDevice, abi.VkDeviceMemory) callconv(VK_CALLCONV) void,
    vkCreateShaderModule: *const fn (abi.VkDevice, *const abi.VkShaderModuleCreateInfo, ?*const anyopaque, *abi.VkShaderModule) callconv(VK_CALLCONV) i32,
    vkDestroyShaderModule: *const fn (abi.VkDevice, abi.VkShaderModule, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkCreateDescriptorSetLayout: *const fn (abi.VkDevice, *const abi.VkDescriptorSetLayoutCreateInfo, ?*const anyopaque, *abi.VkDescriptorSetLayout) callconv(VK_CALLCONV) i32,
    vkDestroyDescriptorSetLayout: *const fn (abi.VkDevice, abi.VkDescriptorSetLayout, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkCreatePipelineLayout: *const fn (abi.VkDevice, *const abi.VkPipelineLayoutCreateInfo, ?*const anyopaque, *abi.VkPipelineLayout) callconv(VK_CALLCONV) i32,
    vkDestroyPipelineLayout: *const fn (abi.VkDevice, abi.VkPipelineLayout, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkCreateComputePipelines: *const fn (abi.VkDevice, u64, u32, [*]const abi.VkComputePipelineCreateInfo, ?*const anyopaque, [*]abi.VkPipeline) callconv(VK_CALLCONV) i32,
    vkDestroyPipeline: *const fn (abi.VkDevice, abi.VkPipeline, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkCreateDescriptorPool: *const fn (abi.VkDevice, *const abi.VkDescriptorPoolCreateInfo, ?*const anyopaque, *abi.VkDescriptorPool) callconv(VK_CALLCONV) i32,
    vkDestroyDescriptorPool: *const fn (abi.VkDevice, abi.VkDescriptorPool, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkAllocateDescriptorSets: *const fn (abi.VkDevice, *const abi.VkDescriptorSetAllocateInfo, [*]abi.VkDescriptorSet) callconv(VK_CALLCONV) i32,
    vkUpdateDescriptorSets: *const fn (abi.VkDevice, u32, [*]const abi.VkWriteDescriptorSet, u32, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkCreateCommandPool: *const fn (abi.VkDevice, *const abi.VkCommandPoolCreateInfo, ?*const anyopaque, *abi.VkCommandPool) callconv(VK_CALLCONV) i32,
    vkDestroyCommandPool: *const fn (abi.VkDevice, abi.VkCommandPool, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkResetCommandPool: *const fn (abi.VkDevice, abi.VkCommandPool, u32) callconv(VK_CALLCONV) i32,
    vkAllocateCommandBuffers: *const fn (abi.VkDevice, *const abi.VkCommandBufferAllocateInfo, [*]abi.VkCommandBuffer) callconv(VK_CALLCONV) i32,
    vkFreeCommandBuffers: *const fn (abi.VkDevice, abi.VkCommandPool, u32, [*]const abi.VkCommandBuffer) callconv(VK_CALLCONV) void,
    vkBeginCommandBuffer: *const fn (abi.VkCommandBuffer, *const abi.VkCommandBufferBeginInfo) callconv(VK_CALLCONV) i32,
    vkEndCommandBuffer: *const fn (abi.VkCommandBuffer) callconv(VK_CALLCONV) i32,
    vkCmdBindPipeline: *const fn (abi.VkCommandBuffer, u32, abi.VkPipeline) callconv(VK_CALLCONV) void,
    vkCmdBindDescriptorSets: *const fn (abi.VkCommandBuffer, u32, abi.VkPipelineLayout, u32, u32, [*]const abi.VkDescriptorSet, u32, ?[*]const u32) callconv(VK_CALLCONV) void,
    vkCmdDispatch: *const fn (abi.VkCommandBuffer, u32, u32, u32) callconv(VK_CALLCONV) void,
    vkCreateFence: *const fn (abi.VkDevice, *const abi.VkFenceCreateInfo, ?*const anyopaque, *abi.VkFence) callconv(VK_CALLCONV) i32,
    vkDestroyFence: *const fn (abi.VkDevice, abi.VkFence, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkGetFenceStatus: abi.VkGetFenceStatusFn,
    vkResetFences: *const fn (abi.VkDevice, u32, [*]const abi.VkFence) callconv(VK_CALLCONV) i32,
    vkWaitForFences: *const fn (abi.VkDevice, u32, [*]const abi.VkFence, u32, u64) callconv(VK_CALLCONV) i32,
    vkQueueSubmit: *const fn (abi.VkQueue, u32, [*]const abi.VkSubmitInfo, abi.VkFence) callconv(VK_CALLCONV) i32,

    fn load(loader: CacheLoaderFns, dev: abi.VkDevice) !CacheDeviceFns {
        const helper = struct {
            fn sym(l: CacheLoaderFns, d: abi.VkDevice, comptime T: type, comptime n: [*:0]const u8) !T {
                return @ptrCast(@alignCast(l.vkGetDeviceProcAddr(d, n) orelse return error.VulkanUnavailable));
            }
        };
        return .{
            .vkGetDeviceQueue = try helper.sym(loader, dev, *const fn (abi.VkDevice, u32, u32, *abi.VkQueue) callconv(VK_CALLCONV) void, "vkGetDeviceQueue"),
            .vkCreateBuffer = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkBufferCreateInfo, ?*const anyopaque, *abi.VkBuffer) callconv(VK_CALLCONV) i32, "vkCreateBuffer"),
            .vkDestroyBuffer = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkBuffer, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyBuffer"),
            .vkGetBufferMemoryRequirements = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkBuffer, *abi.VkMemoryRequirements) callconv(VK_CALLCONV) void, "vkGetBufferMemoryRequirements"),
            .vkAllocateMemory = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkMemoryAllocateInfo, ?*const anyopaque, *abi.VkDeviceMemory) callconv(VK_CALLCONV) i32, "vkAllocateMemory"),
            .vkFreeMemory = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkDeviceMemory, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkFreeMemory"),
            .vkBindBufferMemory = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkBuffer, abi.VkDeviceMemory, u64) callconv(VK_CALLCONV) i32, "vkBindBufferMemory"),
            .vkMapMemory = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkDeviceMemory, u64, u64, u32, *?*anyopaque) callconv(VK_CALLCONV) i32, "vkMapMemory"),
            .vkUnmapMemory = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkDeviceMemory) callconv(VK_CALLCONV) void, "vkUnmapMemory"),
            .vkCreateShaderModule = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkShaderModuleCreateInfo, ?*const anyopaque, *abi.VkShaderModule) callconv(VK_CALLCONV) i32, "vkCreateShaderModule"),
            .vkDestroyShaderModule = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkShaderModule, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyShaderModule"),
            .vkCreateDescriptorSetLayout = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkDescriptorSetLayoutCreateInfo, ?*const anyopaque, *abi.VkDescriptorSetLayout) callconv(VK_CALLCONV) i32, "vkCreateDescriptorSetLayout"),
            .vkDestroyDescriptorSetLayout = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkDescriptorSetLayout, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyDescriptorSetLayout"),
            .vkCreatePipelineLayout = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkPipelineLayoutCreateInfo, ?*const anyopaque, *abi.VkPipelineLayout) callconv(VK_CALLCONV) i32, "vkCreatePipelineLayout"),
            .vkDestroyPipelineLayout = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkPipelineLayout, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyPipelineLayout"),
            .vkCreateComputePipelines = try helper.sym(loader, dev, *const fn (abi.VkDevice, u64, u32, [*]const abi.VkComputePipelineCreateInfo, ?*const anyopaque, [*]abi.VkPipeline) callconv(VK_CALLCONV) i32, "vkCreateComputePipelines"),
            .vkDestroyPipeline = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkPipeline, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyPipeline"),
            .vkCreateDescriptorPool = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkDescriptorPoolCreateInfo, ?*const anyopaque, *abi.VkDescriptorPool) callconv(VK_CALLCONV) i32, "vkCreateDescriptorPool"),
            .vkDestroyDescriptorPool = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkDescriptorPool, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyDescriptorPool"),
            .vkAllocateDescriptorSets = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkDescriptorSetAllocateInfo, [*]abi.VkDescriptorSet) callconv(VK_CALLCONV) i32, "vkAllocateDescriptorSets"),
            .vkUpdateDescriptorSets = try helper.sym(loader, dev, *const fn (abi.VkDevice, u32, [*]const abi.VkWriteDescriptorSet, u32, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkUpdateDescriptorSets"),
            .vkCreateCommandPool = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkCommandPoolCreateInfo, ?*const anyopaque, *abi.VkCommandPool) callconv(VK_CALLCONV) i32, "vkCreateCommandPool"),
            .vkDestroyCommandPool = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkCommandPool, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyCommandPool"),
            .vkResetCommandPool = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkCommandPool, u32) callconv(VK_CALLCONV) i32, "vkResetCommandPool"),
            .vkAllocateCommandBuffers = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkCommandBufferAllocateInfo, [*]abi.VkCommandBuffer) callconv(VK_CALLCONV) i32, "vkAllocateCommandBuffers"),
            .vkFreeCommandBuffers = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkCommandPool, u32, [*]const abi.VkCommandBuffer) callconv(VK_CALLCONV) void, "vkFreeCommandBuffers"),
            .vkBeginCommandBuffer = try helper.sym(loader, dev, *const fn (abi.VkCommandBuffer, *const abi.VkCommandBufferBeginInfo) callconv(VK_CALLCONV) i32, "vkBeginCommandBuffer"),
            .vkEndCommandBuffer = try helper.sym(loader, dev, *const fn (abi.VkCommandBuffer) callconv(VK_CALLCONV) i32, "vkEndCommandBuffer"),
            .vkCmdBindPipeline = try helper.sym(loader, dev, *const fn (abi.VkCommandBuffer, u32, abi.VkPipeline) callconv(VK_CALLCONV) void, "vkCmdBindPipeline"),
            .vkCmdBindDescriptorSets = try helper.sym(loader, dev, *const fn (abi.VkCommandBuffer, u32, abi.VkPipelineLayout, u32, u32, [*]const abi.VkDescriptorSet, u32, ?[*]const u32) callconv(VK_CALLCONV) void, "vkCmdBindDescriptorSets"),
            .vkCmdDispatch = try helper.sym(loader, dev, *const fn (abi.VkCommandBuffer, u32, u32, u32) callconv(VK_CALLCONV) void, "vkCmdDispatch"),
            .vkCreateFence = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkFenceCreateInfo, ?*const anyopaque, *abi.VkFence) callconv(VK_CALLCONV) i32, "vkCreateFence"),
            .vkDestroyFence = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkFence, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyFence"),
            .vkGetFenceStatus = try helper.sym(loader, dev, abi.VkGetFenceStatusFn, "vkGetFenceStatus"),
            .vkResetFences = try helper.sym(loader, dev, *const fn (abi.VkDevice, u32, [*]const abi.VkFence) callconv(VK_CALLCONV) i32, "vkResetFences"),
            .vkWaitForFences = try helper.sym(loader, dev, *const fn (abi.VkDevice, u32, [*]const abi.VkFence, u32, u64) callconv(VK_CALLCONV) i32, "vkWaitForFences"),
            .vkQueueSubmit = try helper.sym(loader, dev, *const fn (abi.VkQueue, u32, [*]const abi.VkSubmitInfo, abi.VkFence) callconv(VK_CALLCONV) i32, "vkQueueSubmit"),
        };
    }
};

const CachedPipeline = struct {
    shader_mod: abi.VkShaderModule = 0,
    set_layouts: [MAX_DESCRIPTOR_SETS]abi.VkDescriptorSetLayout = @splat(0),
    num_sets: usize = 0,
    pipe_layout: abi.VkPipelineLayout = 0,
    pipeline: abi.VkPipeline = 0,
};

const GpuBufAlloc = struct {
    buffer: abi.VkBuffer = 0,
    memory: abi.VkDeviceMemory = 0,
};

/// Persistent Vulkan Compute Session & Pipeline Cache.
/// Keeps `VkInstance`, `VkDevice`, `VkQueue`, `VkCommandPool`, `VkFence`, and compiled
/// `(SPIR-V, entry_point, binding layout) -> VkPipeline` entries alive across dispatches.
pub const PersistentVulkanRunner = struct {
    allocator: std.mem.Allocator,
    loader: CacheLoaderFns,
    instance: abi.VkInstance,
    phys: abi.VkPhysicalDevice,
    queue_family: u32,
    mem_props: abi.VkPhysicalDeviceMemoryProperties,
    info: CachedDeviceInfo,
    vk_dev: abi.VkDevice,
    fns: CacheDeviceFns,
    queue: abi.VkQueue,
    cmd_pool: abi.VkCommandPool,
    cmd_buf: abi.VkCommandBuffer,
    fence: abi.VkFence,
    pipelines: std.AutoHashMapUnmanaged(u64, CachedPipeline) = .empty,
    mutex: BlockingMutex = .{},
    cache_hits: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    cache_misses: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    pub fn init(allocator: std.mem.Allocator) !PersistentVulkanRunner {
        var loader = try CacheLoaderFns.load();
        errdefer loader.close();

        const app_info = abi.VkApplicationInfo{};
        const inst_ci = abi.VkInstanceCreateInfo{ .pApplicationInfo = &app_info };
        var instance: abi.VkInstance = null;
        if (loader.vkCreateInstance(&inst_ci, null, &instance) != abi.VK_SUCCESS or instance == null) {
            return error.VulkanUnavailable;
        }
        errdefer loader.vkDestroyInstance(instance, null);

        var count: u32 = 0;
        if (loader.vkEnumeratePhysicalDevices(instance, &count, null) != abi.VK_SUCCESS or count == 0) {
            return error.VulkanUnavailable;
        }
        var devs: [16]abi.VkPhysicalDevice = @splat(null);
        var cap: u32 = @min(count, 16);
        if (loader.vkEnumeratePhysicalDevices(instance, &cap, &devs) != abi.VK_SUCCESS or cap == 0) {
            return error.VulkanUnavailable;
        }

        var chosen_phys: abi.VkPhysicalDevice = null;
        var chosen_qf: u32 = 0;
        var chosen_props: abi.VkPhysicalDeviceProperties = .{};
        var chosen_disc = false;
        for (devs[0..cap]) |phys| {
            if (phys == null) continue;
            var props: abi.VkPhysicalDeviceProperties = .{};
            loader.vkGetPhysicalDeviceProperties(phys, &props);
            var qf_count: u32 = 0;
            loader.vkGetPhysicalDeviceQueueFamilyProperties(phys, &qf_count, null);
            if (qf_count == 0) continue;
            var qfs: [32]abi.VkQueueFamilyProperties = @splat(.{});
            var qf_cap: u32 = @min(qf_count, 32);
            loader.vkGetPhysicalDeviceQueueFamilyProperties(phys, &qf_cap, &qfs);
            for (qfs[0..qf_cap], 0..) |qf, idx| {
                if ((qf.queueFlags & abi.VK_QUEUE_COMPUTE_BIT) != 0 and qf.queueCount > 0) {
                    const is_disc = props.deviceType == abi.VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU;
                    if (chosen_phys == null or (is_disc and !chosen_disc)) {
                        chosen_phys = phys;
                        chosen_qf = @intCast(idx);
                        chosen_props = props;
                        chosen_disc = is_disc;
                    }
                    break;
                }
            }
        }
        if (chosen_phys == null) return error.VulkanUnavailable;

        var mem_props: abi.VkPhysicalDeviceMemoryProperties = .{};
        loader.vkGetPhysicalDeviceMemoryProperties(chosen_phys, &mem_props);

        var info = CachedDeviceInfo{
            .available = true,
            .vendor_id = chosen_props.vendorID,
            .device_id = chosen_props.deviceID,
            .device_type = chosen_props.deviceType,
        };
        const end_idx = std.mem.indexOfScalar(u8, &chosen_props.deviceName, 0) orelse chosen_props.deviceName.len;
        info.name_len = end_idx;
        @memcpy(info.name_buf[0..end_idx], chosen_props.deviceName[0..end_idx]);

        const q_prio = [_]f32{1.0};
        const q_ci = [_]abi.VkDeviceQueueCreateInfo{.{ .queueFamilyIndex = chosen_qf, .queueCount = 1, .pQueuePriorities = &q_prio }};
        const dev_ci = abi.VkDeviceCreateInfo{ .queueCreateInfoCount = 1, .pQueueCreateInfos = &q_ci };
        var vk_dev: abi.VkDevice = null;
        if (loader.vkCreateDevice(chosen_phys, &dev_ci, null, &vk_dev) != abi.VK_SUCCESS or vk_dev == null) {
            return error.VulkanDeviceCreationFailed;
        }
        errdefer loader.vkDestroyDevice(vk_dev, null);

        const fns = try CacheDeviceFns.load(loader, vk_dev);
        var queue: abi.VkQueue = null;
        fns.vkGetDeviceQueue(vk_dev, chosen_qf, 0, &queue);
        if (queue == null) return error.VulkanDeviceCreationFailed;

        var cmd_pool: abi.VkCommandPool = 0;
        const cp_ci = abi.VkCommandPoolCreateInfo{ .queueFamilyIndex = chosen_qf };
        if (fns.vkCreateCommandPool(vk_dev, &cp_ci, null, &cmd_pool) != abi.VK_SUCCESS) return error.VulkanDispatchFailed;
        errdefer fns.vkDestroyCommandPool(vk_dev, cmd_pool, null);

        var cmd_bufs = [_]abi.VkCommandBuffer{null};
        const cb_ai = abi.VkCommandBufferAllocateInfo{ .commandPool = cmd_pool, .commandBufferCount = 1 };
        if (fns.vkAllocateCommandBuffers(vk_dev, &cb_ai, &cmd_bufs) != abi.VK_SUCCESS or cmd_bufs[0] == null) return error.VulkanDispatchFailed;

        var fence: abi.VkFence = 0;
        const f_ci = abi.VkFenceCreateInfo{};
        if (fns.vkCreateFence(vk_dev, &f_ci, null, &fence) != abi.VK_SUCCESS) return error.VulkanDispatchFailed;

        return .{
            .allocator = allocator,
            .loader = loader,
            .instance = instance,
            .phys = chosen_phys,
            .queue_family = chosen_qf,
            .mem_props = mem_props,
            .info = info,
            .vk_dev = vk_dev,
            .fns = fns,
            .queue = queue,
            .cmd_pool = cmd_pool,
            .cmd_buf = cmd_bufs[0],
            .fence = fence,
        };
    }

    pub fn deinit(self: *PersistentVulkanRunner) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var it = self.pipelines.valueIterator();
        while (it.next()) |cp| {
            if (cp.pipeline != 0) self.fns.vkDestroyPipeline(self.vk_dev, cp.pipeline, null);
            if (cp.pipe_layout != 0) self.fns.vkDestroyPipelineLayout(self.vk_dev, cp.pipe_layout, null);
            for (cp.set_layouts[0..cp.num_sets]) |sl| {
                if (sl != 0) self.fns.vkDestroyDescriptorSetLayout(self.vk_dev, sl, null);
            }
            if (cp.shader_mod != 0) self.fns.vkDestroyShaderModule(self.vk_dev, cp.shader_mod, null);
        }
        self.pipelines.deinit(self.allocator);
        if (self.fence != 0) self.fns.vkDestroyFence(self.vk_dev, self.fence, null);
        if (self.cmd_pool != 0) self.fns.vkDestroyCommandPool(self.vk_dev, self.cmd_pool, null);
        self.loader.vkDestroyDevice(self.vk_dev, null);
        self.loader.vkDestroyInstance(self.instance, null);
        self.loader.close();
    }

    fn computePipelineKey(spirv_bytes: []const u8, entry_point: []const u8, bindings: anytype) u64 {
        var h = std.hash.Wyhash.init(0x9E37_79B9_7F4A_7C15);
        h.update(spirv_bytes);
        h.update(entry_point);
        for (bindings) |b| {
            var meta: [12]u8 = undefined;
            std.mem.writeInt(u32, meta[0..4], b.group, .little);
            std.mem.writeInt(u32, meta[4..8], b.binding, .little);
            std.mem.writeInt(u32, meta[8..12], if (b.is_uniform) @as(u32, 1) else 0, .little);
            h.update(&meta);
        }
        return h.final();
    }

    fn getOrCreatePipeline(
        self: *PersistentVulkanRunner,
        spirv_bytes: []const u8,
        entry_point: []const u8,
        bindings: anytype,
        num_sets: usize,
    ) !CachedPipeline {
        const key = computePipelineKey(spirv_bytes, entry_point, bindings);
        if (self.pipelines.get(key)) |cached| {
            _ = self.cache_hits.fetchAdd(1, .release);
            return cached;
        }
        _ = self.cache_misses.fetchAdd(1, .release);

        var entry_buf: [256]u8 = @splat(0);
        @memcpy(entry_buf[0..entry_point.len], entry_point);
        const entry_z: [*:0]const u8 = @ptrCast(&entry_buf);

        const aligned_code = try self.allocator.alloc(u32, spirv_bytes.len / 4);
        defer self.allocator.free(aligned_code);
        for (aligned_code, 0..) |*w, i| {
            w.* = std.mem.readInt(u32, spirv_bytes[i * 4 ..][0..4], .little);
        }

        var cp = CachedPipeline{ .num_sets = num_sets };
        errdefer {
            if (cp.pipeline != 0) self.fns.vkDestroyPipeline(self.vk_dev, cp.pipeline, null);
            if (cp.pipe_layout != 0) self.fns.vkDestroyPipelineLayout(self.vk_dev, cp.pipe_layout, null);
            for (cp.set_layouts[0..num_sets]) |sl| {
                if (sl != 0) self.fns.vkDestroyDescriptorSetLayout(self.vk_dev, sl, null);
            }
            if (cp.shader_mod != 0) self.fns.vkDestroyShaderModule(self.vk_dev, cp.shader_mod, null);
        }

        const sm_ci = abi.VkShaderModuleCreateInfo{ .codeSize = spirv_bytes.len, .pCode = aligned_code.ptr };
        if (self.fns.vkCreateShaderModule(self.vk_dev, &sm_ci, null, &cp.shader_mod) != abi.VK_SUCCESS) {
            return error.VulkanShaderRejected;
        }

        const group_bindings = try self.allocator.alloc(abi.VkDescriptorSetLayoutBinding, bindings.len);
        defer self.allocator.free(group_bindings);
        for (0..num_sets) |set_idx| {
            var g_count: usize = 0;
            for (bindings) |b| {
                if (b.group == set_idx) {
                    group_bindings[g_count] = .{
                        .binding = b.binding,
                        .descriptorType = if (b.is_uniform) abi.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER else abi.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
                    };
                    g_count += 1;
                }
            }
            const dsl_ci = abi.VkDescriptorSetLayoutCreateInfo{
                .bindingCount = @intCast(g_count),
                .pBindings = if (g_count > 0) group_bindings.ptr else null,
            };
            if (self.fns.vkCreateDescriptorSetLayout(self.vk_dev, &dsl_ci, null, &cp.set_layouts[set_idx]) != abi.VK_SUCCESS) {
                return error.VulkanPipelineCreationFailed;
            }
        }

        const pl_ci = abi.VkPipelineLayoutCreateInfo{ .setLayoutCount = @intCast(num_sets), .pSetLayouts = &cp.set_layouts };
        if (self.fns.vkCreatePipelineLayout(self.vk_dev, &pl_ci, null, &cp.pipe_layout) != abi.VK_SUCCESS) {
            return error.VulkanPipelineCreationFailed;
        }

        const pipe_cis = [_]abi.VkComputePipelineCreateInfo{.{
            .stage = .{ .module = cp.shader_mod, .pName = entry_z },
            .layout = cp.pipe_layout,
        }};
        var pipes_out = [_]abi.VkPipeline{0};
        if (self.fns.vkCreateComputePipelines(self.vk_dev, 0, 1, &pipe_cis, null, &pipes_out) != abi.VK_SUCCESS or pipes_out[0] == 0) {
            return error.VulkanPipelineCreationFailed;
        }
        cp.pipeline = pipes_out[0];
        try self.pipelines.put(self.allocator, key, cp);
        return cp;
    }

    pub fn executeComputeBurst(
        self: *PersistentVulkanRunner,
        spirv_bytes: []const u8,
        entry_point: []const u8,
        bindings: anytype,
        workgroups_x: u32,
        workgroups_y: u32,
        workgroups_z: u32,
        dispatch_repeats: u32,
    ) !CachedDeviceInfo {
        if (spirv_bytes.len < 20 or (spirv_bytes.len % 4) != 0) return error.InvalidSpirvBytecode;
        if (bindings.len == 0 or workgroups_x == 0 or workgroups_y == 0 or workgroups_z == 0 or dispatch_repeats == 0) return error.InvalidArgument;
        if (entry_point.len == 0 or entry_point.len >= 256) return error.InvalidArgument;

        self.mutex.lock();
        defer self.mutex.unlock();

        var max_group: u32 = 0;
        for (bindings) |b| {
            if (b.group >= MAX_DESCRIPTOR_SETS) return error.InvalidArgument;
            if (b.group > max_group) max_group = b.group;
        }
        const num_sets: usize = @as(usize, max_group) + 1;
        const cp = try self.getOrCreatePipeline(spirv_bytes, entry_point, bindings, num_sets);

        const gpu_bufs = try self.allocator.alloc(GpuBufAlloc, bindings.len);
        defer {
            for (gpu_bufs) |gb| {
                if (gb.buffer != 0) self.fns.vkDestroyBuffer(self.vk_dev, gb.buffer, null);
                if (gb.memory != 0) self.fns.vkFreeMemory(self.vk_dev, gb.memory, null);
            }
            self.allocator.free(gpu_bufs);
        }
        @memset(gpu_bufs, .{});

        const pool_sizes = try self.allocator.alloc(abi.VkDescriptorPoolSize, bindings.len);
        defer self.allocator.free(pool_sizes);
        const buf_infos = try self.allocator.alloc(abi.VkDescriptorBufferInfo, bindings.len);
        defer self.allocator.free(buf_infos);

        for (bindings, 0..) |b, idx| {
            const desc_ty: u32 = if (b.is_uniform) abi.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER else abi.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
            const usage: u32 = if (b.is_uniform) abi.VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT else abi.VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
            const alloc_bytes: u64 = @max(@as(u64, 16), @as(u64, b.data.len));
            const buf_ci = abi.VkBufferCreateInfo{ .size = alloc_bytes, .usage = usage };
            if (self.fns.vkCreateBuffer(self.vk_dev, &buf_ci, null, &gpu_bufs[idx].buffer) != abi.VK_SUCCESS) return error.VulkanAllocationFailed;
            var mem_req: abi.VkMemoryRequirements = .{};
            self.fns.vkGetBufferMemoryRequirements(self.vk_dev, gpu_bufs[idx].buffer, &mem_req);
            const pref = abi.findPreferredHostVisibleMemoryType(&self.mem_props, mem_req.memoryTypeBits) orelse return error.VulkanAllocationFailed;
            const mem_ai = abi.VkMemoryAllocateInfo{ .allocationSize = mem_req.size, .memoryTypeIndex = pref.index };
            if (self.fns.vkAllocateMemory(self.vk_dev, &mem_ai, null, &gpu_bufs[idx].memory) != abi.VK_SUCCESS) return error.VulkanAllocationFailed;
            if (self.fns.vkBindBufferMemory(self.vk_dev, gpu_bufs[idx].buffer, gpu_bufs[idx].memory, 0) != abi.VK_SUCCESS) return error.VulkanAllocationFailed;
            if (b.data.len > 0) {
                var mapped: ?*anyopaque = null;
                if (self.fns.vkMapMemory(self.vk_dev, gpu_bufs[idx].memory, 0, alloc_bytes, 0, &mapped) != abi.VK_SUCCESS or mapped == null) return error.VulkanMapFailed;
                @memcpy(@as([*]u8, @ptrCast(mapped.?))[0..b.data.len], b.data);
                self.fns.vkUnmapMemory(self.vk_dev, gpu_bufs[idx].memory);
            }
            pool_sizes[idx] = .{ .type = desc_ty, .descriptorCount = 1 };
            buf_infos[idx] = .{ .buffer = gpu_bufs[idx].buffer, .range = alloc_bytes };
        }

        var desc_pool: abi.VkDescriptorPool = 0;
        const dp_ci = abi.VkDescriptorPoolCreateInfo{ .maxSets = @intCast(num_sets), .poolSizeCount = @intCast(pool_sizes.len), .pPoolSizes = pool_sizes.ptr };
        if (self.fns.vkCreateDescriptorPool(self.vk_dev, &dp_ci, null, &desc_pool) != abi.VK_SUCCESS) return error.VulkanPipelineCreationFailed;
        defer self.fns.vkDestroyDescriptorPool(self.vk_dev, desc_pool, null);

        var desc_sets: [MAX_DESCRIPTOR_SETS]abi.VkDescriptorSet = @splat(0);
        const dsa_ai = abi.VkDescriptorSetAllocateInfo{ .descriptorPool = desc_pool, .descriptorSetCount = @intCast(num_sets), .pSetLayouts = &cp.set_layouts };
        if (self.fns.vkAllocateDescriptorSets(self.vk_dev, &dsa_ai, &desc_sets) != abi.VK_SUCCESS) return error.VulkanPipelineCreationFailed;

        const writes = try self.allocator.alloc(abi.VkWriteDescriptorSet, bindings.len);
        defer self.allocator.free(writes);
        for (bindings, 0..) |b, idx| {
            writes[idx] = .{
                .dstSet = desc_sets[b.group],
                .dstBinding = b.binding,
                .descriptorType = if (b.is_uniform) abi.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER else abi.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
                .pBufferInfo = buf_infos[idx..].ptr,
            };
        }
        self.fns.vkUpdateDescriptorSets(self.vk_dev, @intCast(writes.len), writes.ptr, 0, null);

        _ = self.fns.vkResetCommandPool(self.vk_dev, self.cmd_pool, 0);
        const begin_info = abi.VkCommandBufferBeginInfo{};
        if (self.fns.vkBeginCommandBuffer(self.cmd_buf, &begin_info) != abi.VK_SUCCESS) return error.VulkanDispatchFailed;
        self.fns.vkCmdBindPipeline(self.cmd_buf, abi.VK_PIPELINE_BIND_POINT_COMPUTE, cp.pipeline);
        self.fns.vkCmdBindDescriptorSets(self.cmd_buf, abi.VK_PIPELINE_BIND_POINT_COMPUTE, cp.pipe_layout, 0, @intCast(num_sets), &desc_sets, 0, null);
        for (0..dispatch_repeats) |_| {
            self.fns.vkCmdDispatch(self.cmd_buf, workgroups_x, workgroups_y, workgroups_z);
        }
        if (self.fns.vkEndCommandBuffer(self.cmd_buf) != abi.VK_SUCCESS) return error.VulkanDispatchFailed;

        const fences = [_]abi.VkFence{self.fence};
        if (self.fns.vkResetFences(self.vk_dev, 1, &fences) != abi.VK_SUCCESS) return error.VulkanDispatchFailed;
        const cbs = [_]abi.VkCommandBuffer{self.cmd_buf};
        const submit_infos = [_]abi.VkSubmitInfo{.{ .pCommandBuffers = &cbs }};
        if (self.fns.vkQueueSubmit(self.queue, 1, &submit_infos, self.fence) != abi.VK_SUCCESS) return error.VulkanDispatchFailed;
        if (self.fns.vkWaitForFences(self.vk_dev, 1, &fences, 1, 15_000_000_000) != abi.VK_SUCCESS) return error.VulkanDispatchFailed;

        for (bindings, 0..) |b, idx| {
            if (!b.is_uniform and b.data.len > 0) {
                var mapped: ?*anyopaque = null;
                const alloc_bytes: u64 = @max(@as(u64, 16), @as(u64, b.data.len));
                if (self.fns.vkMapMemory(self.vk_dev, gpu_bufs[idx].memory, 0, alloc_bytes, 0, &mapped) != abi.VK_SUCCESS or mapped == null) return error.VulkanMapFailed;
                @memcpy(b.data, @as([*]const u8, @ptrCast(mapped.?))[0..b.data.len]);
                self.fns.vkUnmapMemory(self.vk_dev, gpu_bufs[idx].memory);
            }
        }
        return self.info;
    }
};
