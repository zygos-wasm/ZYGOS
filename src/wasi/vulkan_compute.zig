const std = @import("std");
const builtin = @import("builtin");
pub const abi = @import("vulkan_abi.zig");
pub const cache = @import("vulkan_cache.zig");
pub const PersistentVulkanRunner = cache.PersistentVulkanRunner;

pub const VK_CALLCONV = abi.VK_CALLCONV;
pub const VkInstance = abi.VkInstance;
pub const VkPhysicalDevice = abi.VkPhysicalDevice;
pub const VkDevice = abi.VkDevice;
pub const VkQueue = abi.VkQueue;
pub const VkCommandBuffer = abi.VkCommandBuffer;
pub const VkBuffer = abi.VkBuffer;
pub const VkDeviceMemory = abi.VkDeviceMemory;
pub const VkShaderModule = abi.VkShaderModule;
pub const VkDescriptorSetLayout = abi.VkDescriptorSetLayout;
pub const VkPipelineLayout = abi.VkPipelineLayout;
pub const VkPipeline = abi.VkPipeline;
pub const VkDescriptorPool = abi.VkDescriptorPool;
pub const VkDescriptorSet = abi.VkDescriptorSet;
pub const VkCommandPool = abi.VkCommandPool;
pub const VkFence = abi.VkFence;

const VK_SUCCESS = abi.VK_SUCCESS;
const VK_QUEUE_COMPUTE_BIT = abi.VK_QUEUE_COMPUTE_BIT;
const VK_BUFFER_USAGE_STORAGE_BUFFER_BIT = abi.VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
const VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT = abi.VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT;
const VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT = abi.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
const VK_MEMORY_PROPERTY_HOST_COHERENT_BIT = abi.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
const VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER = abi.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
const VK_DESCRIPTOR_TYPE_STORAGE_BUFFER = abi.VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
const VK_SHADER_STAGE_COMPUTE_BIT = abi.VK_SHADER_STAGE_COMPUTE_BIT;
const VK_PIPELINE_BIND_POINT_COMPUTE = abi.VK_PIPELINE_BIND_POINT_COMPUTE;
const VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU = abi.VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU;
const VkApplicationInfo = abi.VkApplicationInfo;
const VkInstanceCreateInfo = abi.VkInstanceCreateInfo;
const VkDeviceQueueCreateInfo = abi.VkDeviceQueueCreateInfo;
const VkDeviceCreateInfo = abi.VkDeviceCreateInfo;
const VkPhysicalDeviceProperties = abi.VkPhysicalDeviceProperties;
const VkQueueFamilyProperties = abi.VkQueueFamilyProperties;
const VkPhysicalDeviceMemoryProperties = abi.VkPhysicalDeviceMemoryProperties;
const VkBufferCreateInfo = abi.VkBufferCreateInfo;
const VkMemoryRequirements = abi.VkMemoryRequirements;
const VkMemoryAllocateInfo = abi.VkMemoryAllocateInfo;
const VkShaderModuleCreateInfo = abi.VkShaderModuleCreateInfo;
const VkDescriptorSetLayoutBinding = abi.VkDescriptorSetLayoutBinding;
const VkDescriptorSetLayoutCreateInfo = abi.VkDescriptorSetLayoutCreateInfo;
const VkPipelineLayoutCreateInfo = abi.VkPipelineLayoutCreateInfo;
const VkPipelineShaderStageCreateInfo = abi.VkPipelineShaderStageCreateInfo;
const VkComputePipelineCreateInfo = abi.VkComputePipelineCreateInfo;
const VkDescriptorPoolSize = abi.VkDescriptorPoolSize;
const VkDescriptorPoolCreateInfo = abi.VkDescriptorPoolCreateInfo;
const VkDescriptorSetAllocateInfo = abi.VkDescriptorSetAllocateInfo;
const VkDescriptorBufferInfo = abi.VkDescriptorBufferInfo;
const VkWriteDescriptorSet = abi.VkWriteDescriptorSet;
const VkCommandPoolCreateInfo = abi.VkCommandPoolCreateInfo;
const VkCommandBufferAllocateInfo = abi.VkCommandBufferAllocateInfo;
const VkCommandBufferBeginInfo = abi.VkCommandBufferBeginInfo;
const VkSubmitInfo = abi.VkSubmitInfo;
const VkFenceCreateInfo = abi.VkFenceCreateInfo;

const LoaderFns = struct {
    lib: ?std.DynLib = null,
    win_handle: ?*anyopaque = null,

    vkGetInstanceProcAddr: *const fn (VkInstance, [*:0]const u8) callconv(VK_CALLCONV) ?*const anyopaque,
    vkCreateInstance: *const fn (*const VkInstanceCreateInfo, ?*const anyopaque, *VkInstance) callconv(VK_CALLCONV) i32,
    vkDestroyInstance: *const fn (VkInstance, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkEnumeratePhysicalDevices: *const fn (VkInstance, *u32, ?[*]VkPhysicalDevice) callconv(VK_CALLCONV) i32,
    vkGetPhysicalDeviceProperties: *const fn (VkPhysicalDevice, *VkPhysicalDeviceProperties) callconv(VK_CALLCONV) void,
    vkGetPhysicalDeviceQueueFamilyProperties: *const fn (VkPhysicalDevice, *u32, ?[*]VkQueueFamilyProperties) callconv(VK_CALLCONV) void,
    vkGetPhysicalDeviceMemoryProperties: *const fn (VkPhysicalDevice, *VkPhysicalDeviceMemoryProperties) callconv(VK_CALLCONV) void,
    vkCreateDevice: *const fn (VkPhysicalDevice, *const VkDeviceCreateInfo, ?*const anyopaque, *VkDevice) callconv(VK_CALLCONV) i32,
    vkDestroyDevice: *const fn (VkDevice, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkGetDeviceProcAddr: *const fn (VkDevice, [*:0]const u8) callconv(VK_CALLCONV) ?*const anyopaque,
    vkEnumerateDeviceExtensionProperties: ?*const fn (VkPhysicalDevice, ?[*:0]const u8, *u32, ?[*]abi.VkExtensionProperties) callconv(VK_CALLCONV) i32 = null,
    vkGetPhysicalDeviceProperties2: ?*const fn (VkPhysicalDevice, *abi.VkPhysicalDeviceProperties2) callconv(VK_CALLCONV) void = null,

    fn close(self: *LoaderFns) void {
        if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            if (self.lib) |*l| l.close();
        }
        if (comptime builtin.os.tag == .windows) {
            if (self.win_handle) |h| {
                const kernel32 = struct {
                    pub extern "kernel32" fn FreeLibrary(hLibModule: *anyopaque) callconv(.winapi) i32;
                };
                _ = kernel32.FreeLibrary(h);
            }
        }
        self.* = undefined;
    }

    fn lookupRaw(lib: *?std.DynLib, win_h: ?*anyopaque, comptime name: [*:0]const u8) ?*const anyopaque {
        if (comptime builtin.os.tag == .windows) {
            const kernel32 = struct {
                pub extern "kernel32" fn GetProcAddress(hModule: *anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
            };
            return kernel32.GetProcAddress(win_h orelse return null, name);
        }
        if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            return lib.*.?.lookup(*const anyopaque, std.mem.span(name));
        }
        return null;
    }

    fn load() !LoaderFns {
        var lib: ?std.DynLib = null;
        var win_h: ?*anyopaque = null;
        if (comptime builtin.os.tag == .windows) {
            const kernel32 = struct {
                pub extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
                pub extern "kernel32" fn FreeLibrary(hLibModule: *anyopaque) callconv(.winapi) i32;
            };
            win_h = kernel32.LoadLibraryA("vulkan-1.dll") orelse return error.VulkanUnavailable;
            errdefer if (win_h) |h| {
                _ = kernel32.FreeLibrary(h);
            };
        } else if (comptime builtin.os.tag == .linux) {
            lib = std.DynLib.open("libvulkan.so.1") catch std.DynLib.open("libvulkan.so") catch return error.VulkanUnavailable;
        } else {
            return error.VulkanUnavailable;
        }
        errdefer if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            if (lib) |*l| l.close();
        };

        const gipa_raw = lookupRaw(&lib, win_h, "vkGetInstanceProcAddr") orelse return error.VulkanUnavailable;
        const gipa: *const fn (VkInstance, [*:0]const u8) callconv(VK_CALLCONV) ?*const anyopaque = @ptrCast(@alignCast(gipa_raw));

        return .{
            .lib = lib,
            .win_handle = win_h,
            .vkGetInstanceProcAddr = gipa,
            .vkCreateInstance = @ptrCast(@alignCast(gipa(null, "vkCreateInstance") orelse lookupRaw(&lib, win_h, "vkCreateInstance") orelse return error.VulkanUnavailable)),
            .vkDestroyInstance = @ptrCast(@alignCast(lookupRaw(&lib, win_h, "vkDestroyInstance") orelse return error.VulkanUnavailable)),
            .vkEnumeratePhysicalDevices = @ptrCast(@alignCast(lookupRaw(&lib, win_h, "vkEnumeratePhysicalDevices") orelse return error.VulkanUnavailable)),
            .vkGetPhysicalDeviceProperties = @ptrCast(@alignCast(lookupRaw(&lib, win_h, "vkGetPhysicalDeviceProperties") orelse return error.VulkanUnavailable)),
            .vkGetPhysicalDeviceQueueFamilyProperties = @ptrCast(@alignCast(lookupRaw(&lib, win_h, "vkGetPhysicalDeviceQueueFamilyProperties") orelse return error.VulkanUnavailable)),
            .vkGetPhysicalDeviceMemoryProperties = @ptrCast(@alignCast(lookupRaw(&lib, win_h, "vkGetPhysicalDeviceMemoryProperties") orelse return error.VulkanUnavailable)),
            .vkCreateDevice = @ptrCast(@alignCast(lookupRaw(&lib, win_h, "vkCreateDevice") orelse return error.VulkanUnavailable)),
            .vkDestroyDevice = @ptrCast(@alignCast(lookupRaw(&lib, win_h, "vkDestroyDevice") orelse return error.VulkanUnavailable)),
            .vkGetDeviceProcAddr = @ptrCast(@alignCast(lookupRaw(&lib, win_h, "vkGetDeviceProcAddr") orelse return error.VulkanUnavailable)),
            .vkEnumerateDeviceExtensionProperties = if (lookupRaw(&lib, win_h, "vkEnumerateDeviceExtensionProperties")) |p| @ptrCast(@alignCast(p)) else null,
            .vkGetPhysicalDeviceProperties2 = if (lookupRaw(&lib, win_h, "vkGetPhysicalDeviceProperties2")) |p| @ptrCast(@alignCast(p)) else null,
        };
    }
};

const DeviceFns = struct {
    vkGetDeviceQueue: *const fn (VkDevice, u32, u32, *VkQueue) callconv(VK_CALLCONV) void,
    vkCreateBuffer: *const fn (VkDevice, *const VkBufferCreateInfo, ?*const anyopaque, *VkBuffer) callconv(VK_CALLCONV) i32,
    vkDestroyBuffer: *const fn (VkDevice, VkBuffer, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkGetBufferMemoryRequirements: *const fn (VkDevice, VkBuffer, *VkMemoryRequirements) callconv(VK_CALLCONV) void,
    vkAllocateMemory: *const fn (VkDevice, *const VkMemoryAllocateInfo, ?*const anyopaque, *VkDeviceMemory) callconv(VK_CALLCONV) i32,
    vkFreeMemory: *const fn (VkDevice, VkDeviceMemory, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkBindBufferMemory: *const fn (VkDevice, VkBuffer, VkDeviceMemory, u64) callconv(VK_CALLCONV) i32,
    vkMapMemory: *const fn (VkDevice, VkDeviceMemory, u64, u64, u32, *?*anyopaque) callconv(VK_CALLCONV) i32,
    vkUnmapMemory: *const fn (VkDevice, VkDeviceMemory) callconv(VK_CALLCONV) void,
    vkCreateShaderModule: *const fn (VkDevice, *const VkShaderModuleCreateInfo, ?*const anyopaque, *VkShaderModule) callconv(VK_CALLCONV) i32,
    vkDestroyShaderModule: *const fn (VkDevice, VkShaderModule, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkCreateDescriptorSetLayout: *const fn (VkDevice, *const VkDescriptorSetLayoutCreateInfo, ?*const anyopaque, *VkDescriptorSetLayout) callconv(VK_CALLCONV) i32,
    vkDestroyDescriptorSetLayout: *const fn (VkDevice, VkDescriptorSetLayout, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkCreatePipelineLayout: *const fn (VkDevice, *const VkPipelineLayoutCreateInfo, ?*const anyopaque, *VkPipelineLayout) callconv(VK_CALLCONV) i32,
    vkDestroyPipelineLayout: *const fn (VkDevice, VkPipelineLayout, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkCreateComputePipelines: *const fn (VkDevice, u64, u32, [*]const VkComputePipelineCreateInfo, ?*const anyopaque, [*]VkPipeline) callconv(VK_CALLCONV) i32,
    vkDestroyPipeline: *const fn (VkDevice, VkPipeline, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkCreateDescriptorPool: *const fn (VkDevice, *const VkDescriptorPoolCreateInfo, ?*const anyopaque, *VkDescriptorPool) callconv(VK_CALLCONV) i32,
    vkDestroyDescriptorPool: *const fn (VkDevice, VkDescriptorPool, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkAllocateDescriptorSets: *const fn (VkDevice, *const VkDescriptorSetAllocateInfo, [*]VkDescriptorSet) callconv(VK_CALLCONV) i32,
    vkUpdateDescriptorSets: *const fn (VkDevice, u32, [*]const VkWriteDescriptorSet, u32, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkCreateCommandPool: *const fn (VkDevice, *const VkCommandPoolCreateInfo, ?*const anyopaque, *VkCommandPool) callconv(VK_CALLCONV) i32,
    vkDestroyCommandPool: *const fn (VkDevice, VkCommandPool, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkAllocateCommandBuffers: *const fn (VkDevice, *const VkCommandBufferAllocateInfo, [*]VkCommandBuffer) callconv(VK_CALLCONV) i32,
    vkBeginCommandBuffer: *const fn (VkCommandBuffer, *const VkCommandBufferBeginInfo) callconv(VK_CALLCONV) i32,
    vkEndCommandBuffer: *const fn (VkCommandBuffer) callconv(VK_CALLCONV) i32,
    vkCmdBindPipeline: *const fn (VkCommandBuffer, u32, VkPipeline) callconv(VK_CALLCONV) void,
    vkCmdBindDescriptorSets: *const fn (VkCommandBuffer, u32, VkPipelineLayout, u32, u32, [*]const VkDescriptorSet, u32, ?[*]const u32) callconv(VK_CALLCONV) void,
    vkCmdDispatch: *const fn (VkCommandBuffer, u32, u32, u32) callconv(VK_CALLCONV) void,
    vkCreateFence: *const fn (VkDevice, *const VkFenceCreateInfo, ?*const anyopaque, *VkFence) callconv(VK_CALLCONV) i32,
    vkDestroyFence: *const fn (VkDevice, VkFence, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkGetFenceStatus: abi.VkGetFenceStatusFn,
    vkWaitForFences: *const fn (VkDevice, u32, [*]const VkFence, u32, u64) callconv(VK_CALLCONV) i32,
    vkQueueSubmit: *const fn (VkQueue, u32, [*]const VkSubmitInfo, VkFence) callconv(VK_CALLCONV) i32,

    fn load(loader: LoaderFns, dev: VkDevice) !DeviceFns {
        const helper = struct {
            fn sym(l: LoaderFns, d: VkDevice, comptime T: type, comptime n: [*:0]const u8) !T {
                const p = l.vkGetDeviceProcAddr(d, n) orelse return error.VulkanUnavailable;
                return @ptrCast(@alignCast(p));
            }
        };
        return .{
            .vkGetDeviceQueue = try helper.sym(loader, dev, *const fn (VkDevice, u32, u32, *VkQueue) callconv(VK_CALLCONV) void, "vkGetDeviceQueue"),
            .vkCreateBuffer = try helper.sym(loader, dev, *const fn (VkDevice, *const VkBufferCreateInfo, ?*const anyopaque, *VkBuffer) callconv(VK_CALLCONV) i32, "vkCreateBuffer"),
            .vkDestroyBuffer = try helper.sym(loader, dev, *const fn (VkDevice, VkBuffer, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyBuffer"),
            .vkGetBufferMemoryRequirements = try helper.sym(loader, dev, *const fn (VkDevice, VkBuffer, *VkMemoryRequirements) callconv(VK_CALLCONV) void, "vkGetBufferMemoryRequirements"),
            .vkAllocateMemory = try helper.sym(loader, dev, *const fn (VkDevice, *const VkMemoryAllocateInfo, ?*const anyopaque, *VkDeviceMemory) callconv(VK_CALLCONV) i32, "vkAllocateMemory"),
            .vkFreeMemory = try helper.sym(loader, dev, *const fn (VkDevice, VkDeviceMemory, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkFreeMemory"),
            .vkBindBufferMemory = try helper.sym(loader, dev, *const fn (VkDevice, VkBuffer, VkDeviceMemory, u64) callconv(VK_CALLCONV) i32, "vkBindBufferMemory"),
            .vkMapMemory = try helper.sym(loader, dev, *const fn (VkDevice, VkDeviceMemory, u64, u64, u32, *?*anyopaque) callconv(VK_CALLCONV) i32, "vkMapMemory"),
            .vkUnmapMemory = try helper.sym(loader, dev, *const fn (VkDevice, VkDeviceMemory) callconv(VK_CALLCONV) void, "vkUnmapMemory"),
            .vkCreateShaderModule = try helper.sym(loader, dev, *const fn (VkDevice, *const VkShaderModuleCreateInfo, ?*const anyopaque, *VkShaderModule) callconv(VK_CALLCONV) i32, "vkCreateShaderModule"),
            .vkDestroyShaderModule = try helper.sym(loader, dev, *const fn (VkDevice, VkShaderModule, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyShaderModule"),
            .vkCreateDescriptorSetLayout = try helper.sym(loader, dev, *const fn (VkDevice, *const VkDescriptorSetLayoutCreateInfo, ?*const anyopaque, *VkDescriptorSetLayout) callconv(VK_CALLCONV) i32, "vkCreateDescriptorSetLayout"),
            .vkDestroyDescriptorSetLayout = try helper.sym(loader, dev, *const fn (VkDevice, VkDescriptorSetLayout, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyDescriptorSetLayout"),
            .vkCreatePipelineLayout = try helper.sym(loader, dev, *const fn (VkDevice, *const VkPipelineLayoutCreateInfo, ?*const anyopaque, *VkPipelineLayout) callconv(VK_CALLCONV) i32, "vkCreatePipelineLayout"),
            .vkDestroyPipelineLayout = try helper.sym(loader, dev, *const fn (VkDevice, VkPipelineLayout, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyPipelineLayout"),
            .vkCreateComputePipelines = try helper.sym(loader, dev, *const fn (VkDevice, u64, u32, [*]const VkComputePipelineCreateInfo, ?*const anyopaque, [*]VkPipeline) callconv(VK_CALLCONV) i32, "vkCreateComputePipelines"),
            .vkDestroyPipeline = try helper.sym(loader, dev, *const fn (VkDevice, VkPipeline, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyPipeline"),
            .vkCreateDescriptorPool = try helper.sym(loader, dev, *const fn (VkDevice, *const VkDescriptorPoolCreateInfo, ?*const anyopaque, *VkDescriptorPool) callconv(VK_CALLCONV) i32, "vkCreateDescriptorPool"),
            .vkDestroyDescriptorPool = try helper.sym(loader, dev, *const fn (VkDevice, VkDescriptorPool, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyDescriptorPool"),
            .vkAllocateDescriptorSets = try helper.sym(loader, dev, *const fn (VkDevice, *const VkDescriptorSetAllocateInfo, [*]VkDescriptorSet) callconv(VK_CALLCONV) i32, "vkAllocateDescriptorSets"),
            .vkUpdateDescriptorSets = try helper.sym(loader, dev, *const fn (VkDevice, u32, [*]const VkWriteDescriptorSet, u32, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkUpdateDescriptorSets"),
            .vkCreateCommandPool = try helper.sym(loader, dev, *const fn (VkDevice, *const VkCommandPoolCreateInfo, ?*const anyopaque, *VkCommandPool) callconv(VK_CALLCONV) i32, "vkCreateCommandPool"),
            .vkDestroyCommandPool = try helper.sym(loader, dev, *const fn (VkDevice, VkCommandPool, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyCommandPool"),
            .vkAllocateCommandBuffers = try helper.sym(loader, dev, *const fn (VkDevice, *const VkCommandBufferAllocateInfo, [*]VkCommandBuffer) callconv(VK_CALLCONV) i32, "vkAllocateCommandBuffers"),
            .vkBeginCommandBuffer = try helper.sym(loader, dev, *const fn (VkCommandBuffer, *const VkCommandBufferBeginInfo) callconv(VK_CALLCONV) i32, "vkBeginCommandBuffer"),
            .vkEndCommandBuffer = try helper.sym(loader, dev, *const fn (VkCommandBuffer) callconv(VK_CALLCONV) i32, "vkEndCommandBuffer"),
            .vkCmdBindPipeline = try helper.sym(loader, dev, *const fn (VkCommandBuffer, u32, VkPipeline) callconv(VK_CALLCONV) void, "vkCmdBindPipeline"),
            .vkCmdBindDescriptorSets = try helper.sym(loader, dev, *const fn (VkCommandBuffer, u32, VkPipelineLayout, u32, u32, [*]const VkDescriptorSet, u32, ?[*]const u32) callconv(VK_CALLCONV) void, "vkCmdBindDescriptorSets"),
            .vkCmdDispatch = try helper.sym(loader, dev, *const fn (VkCommandBuffer, u32, u32, u32) callconv(VK_CALLCONV) void, "vkCmdDispatch"),
            .vkCreateFence = try helper.sym(loader, dev, *const fn (VkDevice, *const VkFenceCreateInfo, ?*const anyopaque, *VkFence) callconv(VK_CALLCONV) i32, "vkCreateFence"),
            .vkDestroyFence = try helper.sym(loader, dev, *const fn (VkDevice, VkFence, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyFence"),
            .vkGetFenceStatus = try helper.sym(loader, dev, abi.VkGetFenceStatusFn, "vkGetFenceStatus"),
            .vkWaitForFences = try helper.sym(loader, dev, *const fn (VkDevice, u32, [*]const VkFence, u32, u64) callconv(VK_CALLCONV) i32, "vkWaitForFences"),
            .vkQueueSubmit = try helper.sym(loader, dev, *const fn (VkQueue, u32, [*]const VkSubmitInfo, VkFence) callconv(VK_CALLCONV) i32, "vkQueueSubmit"),
        };
    }
};

pub const ComputeBinding = struct {
    group: u32 = 0,
    binding: u32,
    is_uniform: bool = false,
    data: []u8,
};

const MAX_DESCRIPTOR_SETS: usize = 8;

pub const DeviceInfo = struct {
    available: bool = false,
    vendor_id: u32 = 0,
    device_id: u32 = 0,
    device_type: u32 = 0,
    name_len: usize = 0,
    name_buf: [256]u8 = @splat(0),

    pub fn name(self: *const DeviceInfo) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

const SelectedDevice = struct {
    loader: LoaderFns,
    instance: VkInstance,
    phys: VkPhysicalDevice,
    queue_family: u32,
    mem_props: VkPhysicalDeviceMemoryProperties,
    info: DeviceInfo,

    fn deinit(self: *SelectedDevice) void {
        self.loader.vkDestroyInstance(self.instance, null);
        self.loader.close();
    }
};

fn openBestComputeDevice() !SelectedDevice {
    var loader = try LoaderFns.load();
    errdefer loader.close();

    const app_info = VkApplicationInfo{};
    const inst_ci = VkInstanceCreateInfo{ .pApplicationInfo = &app_info };
    var instance: VkInstance = null;
    if (loader.vkCreateInstance(&inst_ci, null, &instance) != VK_SUCCESS or instance == null) {
        return error.VulkanUnavailable;
    }
    errdefer loader.vkDestroyInstance(instance, null);

    var count: u32 = 0;
    if (loader.vkEnumeratePhysicalDevices(instance, &count, null) != VK_SUCCESS or count == 0) {
        return error.VulkanUnavailable;
    }
    var devs_buf: [16]VkPhysicalDevice = @splat(null);
    var capped: u32 = @min(count, 16);
    if (loader.vkEnumeratePhysicalDevices(instance, &capped, &devs_buf) != VK_SUCCESS or capped == 0) {
        return error.VulkanUnavailable;
    }

    var chosen_phys: VkPhysicalDevice = null;
    var chosen_qf: u32 = 0;
    var chosen_props: VkPhysicalDeviceProperties = .{};
    var chosen_is_discrete = false;

    for (devs_buf[0..capped]) |phys| {
        if (phys == null) continue;
        var props: VkPhysicalDeviceProperties = .{};
        loader.vkGetPhysicalDeviceProperties(phys, &props);

        var qf_count: u32 = 0;
        loader.vkGetPhysicalDeviceQueueFamilyProperties(phys, &qf_count, null);
        if (qf_count == 0) continue;
        var qf_buf: [32]VkQueueFamilyProperties = @splat(.{});
        var qf_cap: u32 = @min(qf_count, 32);
        loader.vkGetPhysicalDeviceQueueFamilyProperties(phys, &qf_cap, &qf_buf);

        var found_qf: ?u32 = null;
        for (qf_buf[0..qf_cap], 0..) |qf, idx| {
            if ((qf.queueFlags & VK_QUEUE_COMPUTE_BIT) != 0 and qf.queueCount > 0) {
                found_qf = @intCast(idx);
                break;
            }
        }
        if (found_qf) |qf_idx| {
            const is_disc = props.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU;
            if (chosen_phys == null or (is_disc and !chosen_is_discrete)) {
                chosen_phys = phys;
                chosen_qf = qf_idx;
                chosen_props = props;
                chosen_is_discrete = is_disc;
            }
        }
    }

    if (chosen_phys == null) return error.VulkanUnavailable;

    var mem_props: VkPhysicalDeviceMemoryProperties = .{};
    loader.vkGetPhysicalDeviceMemoryProperties(chosen_phys, &mem_props);

    var info = DeviceInfo{
        .available = true,
        .vendor_id = chosen_props.vendorID,
        .device_id = chosen_props.deviceID,
        .device_type = chosen_props.deviceType,
    };
    const end_idx = std.mem.indexOfScalar(u8, &chosen_props.deviceName, 0) orelse chosen_props.deviceName.len;
    info.name_len = end_idx;
    @memcpy(info.name_buf[0..end_idx], chosen_props.deviceName[0..end_idx]);

    return .{
        .loader = loader,
        .instance = instance,
        .phys = chosen_phys,
        .queue_family = chosen_qf,
        .mem_props = mem_props,
        .info = info,
    };
}

fn findHostVisibleMemoryType(mem_props: *const VkPhysicalDeviceMemoryProperties, type_bits: u32) ?u32 {
    if (abi.findPreferredHostVisibleMemoryType(mem_props, type_bits)) |pref| {
        return pref.index;
    }
    return null;
}

pub const MemoryAllocMode = enum(u8) {
    rebar_zero_copy = 0,
    external_host_ptr = 1,
    host_coherent_mapped = 2,
};

/// Persistent host-shared Vulkan buffer preferring VK_EXT_external_memory_host (zero-copy import)
/// or DEVICE_LOCAL | HOST_VISIBLE | HOST_COHERENT (Resizable BAR / Smart Access Memory).
pub const SharedVulkanBuffer = struct {
    sel: SelectedDevice,
    vk_dev: VkDevice,
    fns: DeviceFns,
    buffer: VkBuffer,
    memory: VkDeviceMemory,
    host_ptr: [*]u8,
    size: usize,
    mapped_ptr: ?[*]u8,
    alloc_mode: MemoryAllocMode,
    external_host_supported: bool,
    min_host_alignment: u64,

    fn supportsExtExternalMemoryHost(sel: *const SelectedDevice) bool {
        const enum_fn = sel.loader.vkEnumerateDeviceExtensionProperties orelse return false;
        var count: u32 = 0;
        if (enum_fn(sel.phys, null, &count, null) != VK_SUCCESS or count == 0) return false;
        var props: [256]abi.VkExtensionProperties = @splat(.{});
        var cap: u32 = @min(count, 256);
        if (enum_fn(sel.phys, null, &cap, &props) != VK_SUCCESS) return false;
        const target_name = "VK_EXT_external_memory_host";
        for (props[0..cap]) |p| {
            const len = std.mem.indexOfScalar(u8, &p.extensionName, 0) orelse p.extensionName.len;
            if (std.mem.eql(u8, p.extensionName[0..len], target_name)) return true;
        }
        return false;
    }

    pub fn init(host_ptr: [*]u8, size: usize) !SharedVulkanBuffer {
        if (size == 0) return error.InvalidArgument;
        var sel = try openBestComputeDevice();
        errdefer sel.deinit();

        const has_ext_host = supportsExtExternalMemoryHost(&sel);
        var min_align: u64 = 4096;
        if (has_ext_host) {
            if (sel.loader.vkGetPhysicalDeviceProperties2) |get_p2| {
                var host_props = abi.VkPhysicalDeviceExternalMemoryHostPropertiesEXT{};
                var p2 = abi.VkPhysicalDeviceProperties2{ .pNext = &host_props };
                get_p2(sel.phys, &p2);
                if (host_props.minImportedHostPointerAlignment != 0) {
                    min_align = host_props.minImportedHostPointerAlignment;
                }
            }
        }

        const q_prio = [_]f32{1.0};
        const q_ci = [_]VkDeviceQueueCreateInfo{.{ .queueFamilyIndex = sel.queue_family, .queueCount = 1, .pQueuePriorities = &q_prio }};
        const ext_names = [_][*:0]const u8{abi.VK_EXT_EXTERNAL_MEMORY_HOST_EXTENSION_NAME};
        const dev_ci = VkDeviceCreateInfo{
            .queueCreateInfoCount = 1,
            .pQueueCreateInfos = &q_ci,
            .enabledExtensionCount = if (has_ext_host) 1 else 0,
            .ppEnabledExtensionNames = if (has_ext_host) &ext_names else null,
        };
        var vk_dev: VkDevice = null;
        if (sel.loader.vkCreateDevice(sel.phys, &dev_ci, null, &vk_dev) != VK_SUCCESS or vk_dev == null) {
            return error.VulkanDeviceCreationFailed;
        }
        errdefer sel.loader.vkDestroyDevice(vk_dev, null);
        const fns = try DeviceFns.load(sel.loader, vk_dev);

        const host_addr = @intFromPtr(host_ptr);
        const aligned_for_import = has_ext_host and min_align > 0 and (host_addr % min_align == 0) and (size >= min_align) and (size % min_align == 0);

        if (aligned_for_import) {
            const ext_buf_ci = abi.VkExternalMemoryBufferCreateInfo{};
            const buf_ci = VkBufferCreateInfo{
                .pNext = &ext_buf_ci,
                .size = @intCast(size),
                .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
            };
            var buffer: VkBuffer = 0;
            if (fns.vkCreateBuffer(vk_dev, &buf_ci, null, &buffer) == VK_SUCCESS and buffer != 0) {
                errdefer fns.vkDestroyBuffer(vk_dev, buffer, null);
                var mem_req: VkMemoryRequirements = .{};
                fns.vkGetBufferMemoryRequirements(vk_dev, buffer, &mem_req);
                if (sel.loader.vkGetDeviceProcAddr(vk_dev, "vkGetMemoryHostPointerPropertiesEXT")) |raw_fn| {
                    const get_hp: *const fn (VkDevice, u32, *const anyopaque, *abi.VkMemoryHostPointerPropertiesEXT) callconv(VK_CALLCONV) i32 = @ptrCast(@alignCast(raw_fn));
                    var hp_props = abi.VkMemoryHostPointerPropertiesEXT{};
                    if (get_hp(vk_dev, abi.VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT, host_ptr, &hp_props) == VK_SUCCESS) {
                        const compat_bits = mem_req.memoryTypeBits & hp_props.memoryTypeBits;
                        if (abi.findPreferredHostVisibleMemoryType(&sel.mem_props, compat_bits)) |pref| {
                            const import_info = abi.VkImportMemoryHostPointerInfoEXT{ .pHostPointer = host_ptr };
                            const mem_ai = VkMemoryAllocateInfo{
                                .pNext = &import_info,
                                .allocationSize = @max(mem_req.size, @as(u64, @intCast(size))),
                                .memoryTypeIndex = pref.index,
                            };
                            var memory: VkDeviceMemory = 0;
                            if (fns.vkAllocateMemory(vk_dev, &mem_ai, null, &memory) == VK_SUCCESS and memory != 0) {
                                if (fns.vkBindBufferMemory(vk_dev, buffer, memory, 0) == VK_SUCCESS) {
                                    return .{
                                        .sel = sel,
                                        .vk_dev = vk_dev,
                                        .fns = fns,
                                        .buffer = buffer,
                                        .memory = memory,
                                        .host_ptr = host_ptr,
                                        .size = size,
                                        .mapped_ptr = host_ptr,
                                        .alloc_mode = .external_host_ptr,
                                        .external_host_supported = true,
                                        .min_host_alignment = min_align,
                                    };
                                }
                                fns.vkFreeMemory(vk_dev, memory, null);
                            }
                        }
                    }
                }
                fns.vkDestroyBuffer(vk_dev, buffer, null);
            }
        }

        const alloc_bytes: u64 = @max(@as(u64, 16), @as(u64, @intCast(size)));
        const buf_ci = VkBufferCreateInfo{ .size = alloc_bytes, .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT };
        var buffer: VkBuffer = 0;
        if (fns.vkCreateBuffer(vk_dev, &buf_ci, null, &buffer) != VK_SUCCESS or buffer == 0) return error.VulkanAllocationFailed;
        errdefer fns.vkDestroyBuffer(vk_dev, buffer, null);

        var mem_req: VkMemoryRequirements = .{};
        fns.vkGetBufferMemoryRequirements(vk_dev, buffer, &mem_req);
        const pref = abi.findPreferredHostVisibleMemoryType(&sel.mem_props, mem_req.memoryTypeBits) orelse return error.VulkanAllocationFailed;
        var memory: VkDeviceMemory = 0;
        const mem_ai = VkMemoryAllocateInfo{ .allocationSize = mem_req.size, .memoryTypeIndex = pref.index };
        if (fns.vkAllocateMemory(vk_dev, &mem_ai, null, &memory) != VK_SUCCESS or memory == 0) return error.VulkanAllocationFailed;
        errdefer fns.vkFreeMemory(vk_dev, memory, null);
        if (fns.vkBindBufferMemory(vk_dev, buffer, memory, 0) != VK_SUCCESS) return error.VulkanAllocationFailed;

        var mapped_raw: ?*anyopaque = null;
        if (fns.vkMapMemory(vk_dev, memory, 0, alloc_bytes, 0, &mapped_raw) != VK_SUCCESS or mapped_raw == null) return error.VulkanMapFailed;
        const mapped_ptr: [*]u8 = @ptrCast(mapped_raw.?);
        @memcpy(mapped_ptr[0..size], host_ptr[0..size]);

        return .{
            .sel = sel,
            .vk_dev = vk_dev,
            .fns = fns,
            .buffer = buffer,
            .memory = memory,
            .host_ptr = host_ptr,
            .size = size,
            .mapped_ptr = mapped_ptr,
            .alloc_mode = if (pref.is_rebar) .rebar_zero_copy else .host_coherent_mapped,
            .external_host_supported = has_ext_host,
            .min_host_alignment = min_align,
        };
    }

    pub fn syncHostToDevice(self: *SharedVulkanBuffer) void {
        if (self.alloc_mode == .external_host_ptr) return;
        if (self.mapped_ptr) |dst| @memcpy(dst[0..self.size], self.host_ptr[0..self.size]);
    }

    pub fn syncDeviceToHost(self: *SharedVulkanBuffer) void {
        if (self.alloc_mode == .external_host_ptr) return;
        if (self.mapped_ptr) |src| @memcpy(self.host_ptr[0..self.size], src[0..self.size]);
    }

    pub fn deinit(self: *SharedVulkanBuffer) void {
        if (self.alloc_mode != .external_host_ptr and self.mapped_ptr != null) {
            self.fns.vkUnmapMemory(self.vk_dev, self.memory);
        }
        if (self.buffer != 0) self.fns.vkDestroyBuffer(self.vk_dev, self.buffer, null);
        if (self.memory != 0) self.fns.vkFreeMemory(self.vk_dev, self.memory, null);
        self.sel.loader.vkDestroyDevice(self.vk_dev, null);
        self.sel.deinit();
    }
};

/// Probes the host Vulkan ICD and returns physical GPU metadata if a compute-capable GPU exists.
pub fn probeDevice() DeviceInfo {
    var dev = openBestComputeDevice() catch return .{};
    defer dev.deinit();
    return dev.info;
}

const GpuBufAlloc = struct {
    buffer: VkBuffer = 0,
    memory: VkDeviceMemory = 0,
    byte_len: usize = 0,
};

/// Executes compiled SPIR-V compute bytecode on physical Vulkan GPU hardware.
/// Copies host storage/uniform slices into host-visible coherent GPU buffers, dispatches
/// `workgroups_x * workgroups_y * workgroups_z`, waits on the hardware fence, and reads results back.
pub fn executeSpirvCompute(
    allocator: std.mem.Allocator,
    spirv_bytes: []const u8,
    entry_point: []const u8,
    bindings: []ComputeBinding,
    workgroups_x: u32,
    workgroups_y: u32,
    workgroups_z: u32,
) !DeviceInfo {
    if (spirv_bytes.len < 20 or (spirv_bytes.len % 4) != 0) return error.InvalidSpirvBytecode;
    if (bindings.len == 0 or workgroups_x == 0 or workgroups_y == 0 or workgroups_z == 0) {
        return error.InvalidArgument;
    }
    if (entry_point.len == 0 or entry_point.len >= 256) return error.InvalidArgument;
    var entry_buf: [256]u8 = @splat(0);
    @memcpy(entry_buf[0..entry_point.len], entry_point);
    const entry_z: [*:0]const u8 = @ptrCast(&entry_buf);

    var sel = try openBestComputeDevice();
    defer sel.deinit();

    const q_prio: [1]f32 = .{1.0};
    const q_ci = [_]VkDeviceQueueCreateInfo{.{
        .queueFamilyIndex = sel.queue_family,
        .queueCount = 1,
        .pQueuePriorities = &q_prio,
    }};
    const dev_ci = VkDeviceCreateInfo{
        .queueCreateInfoCount = 1,
        .pQueueCreateInfos = &q_ci,
    };
    var vk_dev: VkDevice = null;
    if (sel.loader.vkCreateDevice(sel.phys, &dev_ci, null, &vk_dev) != VK_SUCCESS or vk_dev == null) {
        return error.VulkanDeviceCreationFailed;
    }
    defer sel.loader.vkDestroyDevice(vk_dev, null);

    const fns = try DeviceFns.load(sel.loader, vk_dev);
    var queue: VkQueue = null;
    fns.vkGetDeviceQueue(vk_dev, sel.queue_family, 0, &queue);
    if (queue == null) return error.VulkanDeviceCreationFailed;

    const aligned_code = try allocator.alloc(u32, spirv_bytes.len / 4);
    defer allocator.free(aligned_code);
    for (aligned_code, 0..) |*w, i| {
        w.* = std.mem.readInt(u32, spirv_bytes[i * 4 ..][0..4], .little);
    }

    var shader_mod: VkShaderModule = 0;
    const sm_ci = VkShaderModuleCreateInfo{ .codeSize = spirv_bytes.len, .pCode = aligned_code.ptr };
    if (fns.vkCreateShaderModule(vk_dev, &sm_ci, null, &shader_mod) != VK_SUCCESS or shader_mod == 0) {
        return error.VulkanShaderRejected;
    }
    defer fns.vkDestroyShaderModule(vk_dev, shader_mod, null);

    const gpu_bufs = try allocator.alloc(GpuBufAlloc, bindings.len);
    defer {
        for (gpu_bufs) |gb| {
            if (gb.buffer != 0) fns.vkDestroyBuffer(vk_dev, gb.buffer, null);
            if (gb.memory != 0) fns.vkFreeMemory(vk_dev, gb.memory, null);
        }
        allocator.free(gpu_bufs);
    }
    @memset(gpu_bufs, .{});

    const layout_bindings = try allocator.alloc(VkDescriptorSetLayoutBinding, bindings.len);
    defer allocator.free(layout_bindings);
    const pool_sizes = try allocator.alloc(VkDescriptorPoolSize, bindings.len);
    defer allocator.free(pool_sizes);
    const buf_infos = try allocator.alloc(VkDescriptorBufferInfo, bindings.len);
    defer allocator.free(buf_infos);

    for (bindings, 0..) |b, idx| {
        const desc_ty: u32 = if (b.is_uniform) VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER else VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
        const usage: u32 = if (b.is_uniform) VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT else VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
        const alloc_bytes: u64 = @max(@as(u64, 16), @as(u64, b.data.len));

        const buf_ci = VkBufferCreateInfo{ .size = alloc_bytes, .usage = usage };
        if (fns.vkCreateBuffer(vk_dev, &buf_ci, null, &gpu_bufs[idx].buffer) != VK_SUCCESS) {
            return error.VulkanAllocationFailed;
        }
        var mem_req: VkMemoryRequirements = .{};
        fns.vkGetBufferMemoryRequirements(vk_dev, gpu_bufs[idx].buffer, &mem_req);
        const mem_ty = findHostVisibleMemoryType(&sel.mem_props, mem_req.memoryTypeBits) orelse return error.VulkanAllocationFailed;
        const mem_ai = VkMemoryAllocateInfo{ .allocationSize = mem_req.size, .memoryTypeIndex = mem_ty };
        if (fns.vkAllocateMemory(vk_dev, &mem_ai, null, &gpu_bufs[idx].memory) != VK_SUCCESS) {
            return error.VulkanAllocationFailed;
        }
        if (fns.vkBindBufferMemory(vk_dev, gpu_bufs[idx].buffer, gpu_bufs[idx].memory, 0) != VK_SUCCESS) {
            return error.VulkanAllocationFailed;
        }
        gpu_bufs[idx].byte_len = b.data.len;

        if (b.data.len > 0) {
            var mapped: ?*anyopaque = null;
            if (fns.vkMapMemory(vk_dev, gpu_bufs[idx].memory, 0, alloc_bytes, 0, &mapped) != VK_SUCCESS or mapped == null) {
                return error.VulkanMapFailed;
            }
            const dst: [*]u8 = @ptrCast(mapped.?);
            @memcpy(dst[0..b.data.len], b.data);
            fns.vkUnmapMemory(vk_dev, gpu_bufs[idx].memory);
        }

        layout_bindings[idx] = .{ .binding = b.binding, .descriptorType = desc_ty };
        pool_sizes[idx] = .{ .type = desc_ty, .descriptorCount = 1 };
        buf_infos[idx] = .{ .buffer = gpu_bufs[idx].buffer, .range = alloc_bytes };
    }

    var max_group: u32 = 0;
    for (bindings) |b| {
        if (b.group >= MAX_DESCRIPTOR_SETS) return error.InvalidArgument;
        if (b.group > max_group) max_group = b.group;
    }
    const num_sets: usize = @as(usize, max_group) + 1;

    var set_layouts: [MAX_DESCRIPTOR_SETS]VkDescriptorSetLayout = @splat(0);
    defer {
        for (set_layouts[0..num_sets]) |sl| {
            if (sl != 0) fns.vkDestroyDescriptorSetLayout(vk_dev, sl, null);
        }
    }
    for (0..num_sets) |set_idx| {
        var group_bindings = try allocator.alloc(VkDescriptorSetLayoutBinding, bindings.len);
        defer allocator.free(group_bindings);
        var g_count: usize = 0;
        for (bindings, 0..) |b, idx| {
            if (b.group == set_idx) {
                group_bindings[g_count] = layout_bindings[idx];
                g_count += 1;
            }
        }
        const dsl_ci = VkDescriptorSetLayoutCreateInfo{
            .bindingCount = @intCast(g_count),
            .pBindings = if (g_count > 0) group_bindings.ptr else null,
        };
        if (fns.vkCreateDescriptorSetLayout(vk_dev, &dsl_ci, null, &set_layouts[set_idx]) != VK_SUCCESS) {
            return error.VulkanPipelineCreationFailed;
        }
    }

    var pipe_layout: VkPipelineLayout = 0;
    const pl_ci = VkPipelineLayoutCreateInfo{ .setLayoutCount = @intCast(num_sets), .pSetLayouts = &set_layouts };
    if (fns.vkCreatePipelineLayout(vk_dev, &pl_ci, null, &pipe_layout) != VK_SUCCESS) {
        return error.VulkanPipelineCreationFailed;
    }
    defer fns.vkDestroyPipelineLayout(vk_dev, pipe_layout, null);

    var pipeline: VkPipeline = 0;
    const pipe_cis = [_]VkComputePipelineCreateInfo{.{
        .stage = .{ .module = shader_mod, .pName = entry_z },
        .layout = pipe_layout,
    }};
    var pipes_out = [_]VkPipeline{0};
    if (fns.vkCreateComputePipelines(vk_dev, 0, 1, &pipe_cis, null, &pipes_out) != VK_SUCCESS or pipes_out[0] == 0) {
        return error.VulkanPipelineCreationFailed;
    }
    pipeline = pipes_out[0];
    defer fns.vkDestroyPipeline(vk_dev, pipeline, null);

    var desc_pool: VkDescriptorPool = 0;
    const dp_ci = VkDescriptorPoolCreateInfo{
        .maxSets = @intCast(num_sets),
        .poolSizeCount = @intCast(pool_sizes.len),
        .pPoolSizes = pool_sizes.ptr,
    };
    if (fns.vkCreateDescriptorPool(vk_dev, &dp_ci, null, &desc_pool) != VK_SUCCESS) {
        return error.VulkanPipelineCreationFailed;
    }
    defer fns.vkDestroyDescriptorPool(vk_dev, desc_pool, null);

    var desc_sets: [MAX_DESCRIPTOR_SETS]VkDescriptorSet = @splat(0);
    const dsa_ai = VkDescriptorSetAllocateInfo{
        .descriptorPool = desc_pool,
        .descriptorSetCount = @intCast(num_sets),
        .pSetLayouts = &set_layouts,
    };
    if (fns.vkAllocateDescriptorSets(vk_dev, &dsa_ai, &desc_sets) != VK_SUCCESS) {
        return error.VulkanPipelineCreationFailed;
    }

    const writes = try allocator.alloc(VkWriteDescriptorSet, bindings.len);
    defer allocator.free(writes);
    for (bindings, 0..) |b, idx| {
        writes[idx] = .{
            .dstSet = desc_sets[b.group],
            .dstBinding = b.binding,
            .descriptorType = if (b.is_uniform) VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER else VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
            .pBufferInfo = buf_infos[idx..].ptr,
        };
    }
    fns.vkUpdateDescriptorSets(vk_dev, @intCast(writes.len), writes.ptr, 0, null);

    var cmd_pool: VkCommandPool = 0;
    const cp_ci = VkCommandPoolCreateInfo{ .queueFamilyIndex = sel.queue_family };
    if (fns.vkCreateCommandPool(vk_dev, &cp_ci, null, &cmd_pool) != VK_SUCCESS) {
        return error.VulkanDispatchFailed;
    }
    defer fns.vkDestroyCommandPool(vk_dev, cmd_pool, null);

    var cmd_bufs = [_]VkCommandBuffer{null};
    const cb_ai = VkCommandBufferAllocateInfo{ .commandPool = cmd_pool, .commandBufferCount = 1 };
    if (fns.vkAllocateCommandBuffers(vk_dev, &cb_ai, &cmd_bufs) != VK_SUCCESS or cmd_bufs[0] == null) {
        return error.VulkanDispatchFailed;
    }
    const cb = cmd_bufs[0];
    const begin_info = VkCommandBufferBeginInfo{};
    if (fns.vkBeginCommandBuffer(cb, &begin_info) != VK_SUCCESS) return error.VulkanDispatchFailed;
    fns.vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline);
    fns.vkCmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pipe_layout, 0, @intCast(num_sets), &desc_sets, 0, null);
    fns.vkCmdDispatch(cb, workgroups_x, workgroups_y, workgroups_z);
    if (fns.vkEndCommandBuffer(cb) != VK_SUCCESS) return error.VulkanDispatchFailed;

    var fence: VkFence = 0;
    const f_ci = VkFenceCreateInfo{};
    if (fns.vkCreateFence(vk_dev, &f_ci, null, &fence) != VK_SUCCESS) return error.VulkanDispatchFailed;
    defer fns.vkDestroyFence(vk_dev, fence, null);

    const submit_infos = [_]VkSubmitInfo{.{ .pCommandBuffers = &cmd_bufs }};
    if (fns.vkQueueSubmit(queue, 1, &submit_infos, fence) != VK_SUCCESS) return error.VulkanDispatchFailed;
    const fences = [_]VkFence{fence};
    if (fns.vkWaitForFences(vk_dev, 1, &fences, 1, 5_000_000_000) != VK_SUCCESS) return error.VulkanDispatchFailed;

    for (bindings, 0..) |b, idx| {
        if (!b.is_uniform and b.data.len > 0) {
            var mapped: ?*anyopaque = null;
            const alloc_bytes: u64 = @max(@as(u64, 16), @as(u64, b.data.len));
            if (fns.vkMapMemory(vk_dev, gpu_bufs[idx].memory, 0, alloc_bytes, 0, &mapped) != VK_SUCCESS or mapped == null) {
                return error.VulkanMapFailed;
            }
            const src: [*]const u8 = @ptrCast(mapped.?);
            @memcpy(b.data, src[0..b.data.len]);
            fns.vkUnmapMemory(vk_dev, gpu_bufs[idx].memory);
        }
    }

    return sel.info;
}
