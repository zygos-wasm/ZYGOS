//! vulkan_graphics.zig — Vulkan Graphics Render Pass, Offscreen RGBA8 Framebuffer,
//! SPIR-V 1.3 Vertex/Fragment Shader Compiler, and Deterministic Software Rasterizer Fallback.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("vulkan_abi.zig");
pub const spirv = @import("vulkan_graphics_spirv.zig");
pub const GraphicsShaderData = spirv.GraphicsShaderData;
pub const compileVertexSpirv13 = spirv.compileVertexSpirv13;
pub const compileFragmentSpirv13 = spirv.compileFragmentSpirv13;
pub const compileGraphicsWgsl = spirv.compileGraphicsWgsl;

const VK_CALLCONV = abi.VK_CALLCONV;

pub const TextureFormat = enum(u8) {
    rgba8_unorm = 0,
};

pub const TextureDescriptor = struct {
    label: []const u8 = "zygos-texture",
    width: u32,
    height: u32,
    format: TextureFormat = .rgba8_unorm,
};

pub const RenderPipelineDescriptor = struct {
    label: []const u8 = "zygos-render-pipeline",
    vertex_shader_id: u32,
    vertex_entry_point: []const u8 = "vs_main",
    fragment_shader_id: u32,
    fragment_entry_point: []const u8 = "fs_main",
    color_format: TextureFormat = .rgba8_unorm,
};

pub const RenderPassDescriptor = struct {
    color_texture_id: u32,
    clear_color: [4]f32 = .{ 0.0, 0.0, 0.0, 1.0 },
};

pub const TextureResource = struct {
    width: u32,
    height: u32,
    format: TextureFormat,
    pixels: []u8,
};

pub const RenderPipelineResource = struct {
    vertex_shader_id: u32,
    vertex_entry_point: []u8,
    fragment_shader_id: u32,
    fragment_entry_point: []u8,
    color_format: TextureFormat,
};

pub const DrawCommand = struct {
    pipeline_id: u32,
    vertex_count: u32,
    instance_count: u32,
    first_vertex: u32,
    first_instance: u32,
};

pub const RenderPassRecorder = struct {
    color_texture_id: u32,
    clear_color: [4]f32,
    current_pipeline_id: ?u32 = null,
    draws: std.ArrayListUnmanaged(DrawCommand) = .empty,
    ended: bool = false,
};

const LoaderFns = struct {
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

    fn close(self: *LoaderFns) void {
        if (comptime builtin.os.tag == .windows) {
            if (self.win_handle) |h| {
                const k32 = struct {
                    pub extern "kernel32" fn FreeLibrary(?*anyopaque) callconv(.winapi) i32;
                };
                _ = k32.FreeLibrary(h);
            }
        } else if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            if (self.lib) |*l| l.close();
        }
        self.* = undefined;
    }

    fn lookupRaw(lib: *?std.DynLib, win_h: ?*anyopaque, comptime name: [*:0]const u8) ?*const anyopaque {
        if (comptime builtin.os.tag == .windows) {
            const k32 = struct {
                pub extern "kernel32" fn GetProcAddress(?*anyopaque, [*:0]const u8) callconv(.winapi) ?*const anyopaque;
            };
            return k32.GetProcAddress(win_h orelse return null, name);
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
            const k32 = struct {
                pub extern "kernel32" fn LoadLibraryA([*:0]const u8) callconv(.winapi) ?*anyopaque;
                pub extern "kernel32" fn FreeLibrary(?*anyopaque) callconv(.winapi) i32;
            };
            win_h = k32.LoadLibraryA("vulkan-1.dll") orelse return error.VulkanUnavailable;
            errdefer if (win_h) |h| {
                _ = k32.FreeLibrary(h);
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
        const gipa: *const fn (abi.VkInstance, [*:0]const u8) callconv(VK_CALLCONV) ?*const anyopaque = @ptrCast(@alignCast(gipa_raw));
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
        };
    }
};

const GraphicsDeviceFns = struct {
    vkGetDeviceQueue: *const fn (abi.VkDevice, u32, u32, *abi.VkQueue) callconv(VK_CALLCONV) void,
    vkCreateBuffer: *const fn (abi.VkDevice, *const abi.VkBufferCreateInfo, ?*const anyopaque, *abi.VkBuffer) callconv(VK_CALLCONV) i32,
    vkDestroyBuffer: *const fn (abi.VkDevice, abi.VkBuffer, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkGetBufferMemoryRequirements: *const fn (abi.VkDevice, abi.VkBuffer, *abi.VkMemoryRequirements) callconv(VK_CALLCONV) void,
    vkAllocateMemory: *const fn (abi.VkDevice, *const abi.VkMemoryAllocateInfo, ?*const anyopaque, *abi.VkDeviceMemory) callconv(VK_CALLCONV) i32,
    vkFreeMemory: *const fn (abi.VkDevice, abi.VkDeviceMemory, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkBindBufferMemory: *const fn (abi.VkDevice, abi.VkBuffer, abi.VkDeviceMemory, u64) callconv(VK_CALLCONV) i32,
    vkMapMemory: *const fn (abi.VkDevice, abi.VkDeviceMemory, u64, u64, u32, *?*anyopaque) callconv(VK_CALLCONV) i32,
    vkUnmapMemory: *const fn (abi.VkDevice, abi.VkDeviceMemory) callconv(VK_CALLCONV) void,
    vkCreateImage: *const fn (abi.VkDevice, *const abi.VkImageCreateInfo, ?*const anyopaque, *abi.VkImage) callconv(VK_CALLCONV) i32,
    vkDestroyImage: *const fn (abi.VkDevice, abi.VkImage, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkGetImageMemoryRequirements: *const fn (abi.VkDevice, abi.VkImage, *abi.VkMemoryRequirements) callconv(VK_CALLCONV) void,
    vkBindImageMemory: *const fn (abi.VkDevice, abi.VkImage, abi.VkDeviceMemory, u64) callconv(VK_CALLCONV) i32,
    vkCreateImageView: *const fn (abi.VkDevice, *const abi.VkImageViewCreateInfo, ?*const anyopaque, *abi.VkImageView) callconv(VK_CALLCONV) i32,
    vkDestroyImageView: *const fn (abi.VkDevice, abi.VkImageView, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkCreateRenderPass: *const fn (abi.VkDevice, *const abi.VkRenderPassCreateInfo, ?*const anyopaque, *abi.VkRenderPass) callconv(VK_CALLCONV) i32,
    vkDestroyRenderPass: *const fn (abi.VkDevice, abi.VkRenderPass, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkCreateFramebuffer: *const fn (abi.VkDevice, *const abi.VkFramebufferCreateInfo, ?*const anyopaque, *abi.VkFramebuffer) callconv(VK_CALLCONV) i32,
    vkDestroyFramebuffer: *const fn (abi.VkDevice, abi.VkFramebuffer, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkCreateShaderModule: *const fn (abi.VkDevice, *const abi.VkShaderModuleCreateInfo, ?*const anyopaque, *abi.VkShaderModule) callconv(VK_CALLCONV) i32,
    vkDestroyShaderModule: *const fn (abi.VkDevice, abi.VkShaderModule, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkCreatePipelineLayout: *const fn (abi.VkDevice, *const abi.VkPipelineLayoutCreateInfo, ?*const anyopaque, *abi.VkPipelineLayout) callconv(VK_CALLCONV) i32,
    vkDestroyPipelineLayout: *const fn (abi.VkDevice, abi.VkPipelineLayout, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkCreateGraphicsPipelines: *const fn (abi.VkDevice, u64, u32, [*]const abi.VkGraphicsPipelineCreateInfo, ?*const anyopaque, [*]abi.VkPipeline) callconv(VK_CALLCONV) i32,
    vkDestroyPipeline: *const fn (abi.VkDevice, abi.VkPipeline, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkCreateCommandPool: *const fn (abi.VkDevice, *const abi.VkCommandPoolCreateInfo, ?*const anyopaque, *abi.VkCommandPool) callconv(VK_CALLCONV) i32,
    vkDestroyCommandPool: *const fn (abi.VkDevice, abi.VkCommandPool, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkAllocateCommandBuffers: *const fn (abi.VkDevice, *const abi.VkCommandBufferAllocateInfo, [*]abi.VkCommandBuffer) callconv(VK_CALLCONV) i32,
    vkBeginCommandBuffer: *const fn (abi.VkCommandBuffer, *const abi.VkCommandBufferBeginInfo) callconv(VK_CALLCONV) i32,
    vkEndCommandBuffer: *const fn (abi.VkCommandBuffer) callconv(VK_CALLCONV) i32,
    vkCmdBeginRenderPass: *const fn (abi.VkCommandBuffer, *const abi.VkRenderPassBeginInfo, u32) callconv(VK_CALLCONV) void,
    vkCmdBindPipeline: *const fn (abi.VkCommandBuffer, u32, abi.VkPipeline) callconv(VK_CALLCONV) void,
    vkCmdSetViewport: *const fn (abi.VkCommandBuffer, u32, u32, [*]const abi.VkViewport) callconv(VK_CALLCONV) void,
    vkCmdSetScissor: *const fn (abi.VkCommandBuffer, u32, u32, [*]const abi.VkRect2D) callconv(VK_CALLCONV) void,
    vkCmdDraw: *const fn (abi.VkCommandBuffer, u32, u32, u32, u32) callconv(VK_CALLCONV) void,
    vkCmdEndRenderPass: *const fn (abi.VkCommandBuffer) callconv(VK_CALLCONV) void,
    vkCmdPipelineBarrier: *const fn (abi.VkCommandBuffer, u32, u32, u32, u32, ?*const anyopaque, u32, ?*const anyopaque, u32, ?[*]const abi.VkImageMemoryBarrier) callconv(VK_CALLCONV) void,
    vkCmdCopyImageToBuffer: *const fn (abi.VkCommandBuffer, abi.VkImage, u32, abi.VkBuffer, u32, [*]const abi.VkBufferImageCopy) callconv(VK_CALLCONV) void,
    vkCreateFence: *const fn (abi.VkDevice, *const abi.VkFenceCreateInfo, ?*const anyopaque, *abi.VkFence) callconv(VK_CALLCONV) i32,
    vkDestroyFence: *const fn (abi.VkDevice, abi.VkFence, ?*const anyopaque) callconv(VK_CALLCONV) void,
    vkWaitForFences: *const fn (abi.VkDevice, u32, [*]const abi.VkFence, u32, u64) callconv(VK_CALLCONV) i32,
    vkQueueSubmit: *const fn (abi.VkQueue, u32, [*]const abi.VkSubmitInfo, abi.VkFence) callconv(VK_CALLCONV) i32,

    fn load(loader: LoaderFns, dev: abi.VkDevice) !GraphicsDeviceFns {
        const helper = struct {
            fn sym(l: LoaderFns, d: abi.VkDevice, comptime T: type, comptime n: [*:0]const u8) !T {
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
            .vkCreateImage = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkImageCreateInfo, ?*const anyopaque, *abi.VkImage) callconv(VK_CALLCONV) i32, "vkCreateImage"),
            .vkDestroyImage = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkImage, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyImage"),
            .vkGetImageMemoryRequirements = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkImage, *abi.VkMemoryRequirements) callconv(VK_CALLCONV) void, "vkGetImageMemoryRequirements"),
            .vkBindImageMemory = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkImage, abi.VkDeviceMemory, u64) callconv(VK_CALLCONV) i32, "vkBindImageMemory"),
            .vkCreateImageView = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkImageViewCreateInfo, ?*const anyopaque, *abi.VkImageView) callconv(VK_CALLCONV) i32, "vkCreateImageView"),
            .vkDestroyImageView = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkImageView, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyImageView"),
            .vkCreateRenderPass = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkRenderPassCreateInfo, ?*const anyopaque, *abi.VkRenderPass) callconv(VK_CALLCONV) i32, "vkCreateRenderPass"),
            .vkDestroyRenderPass = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkRenderPass, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyRenderPass"),
            .vkCreateFramebuffer = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkFramebufferCreateInfo, ?*const anyopaque, *abi.VkFramebuffer) callconv(VK_CALLCONV) i32, "vkCreateFramebuffer"),
            .vkDestroyFramebuffer = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkFramebuffer, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyFramebuffer"),
            .vkCreateShaderModule = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkShaderModuleCreateInfo, ?*const anyopaque, *abi.VkShaderModule) callconv(VK_CALLCONV) i32, "vkCreateShaderModule"),
            .vkDestroyShaderModule = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkShaderModule, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyShaderModule"),
            .vkCreatePipelineLayout = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkPipelineLayoutCreateInfo, ?*const anyopaque, *abi.VkPipelineLayout) callconv(VK_CALLCONV) i32, "vkCreatePipelineLayout"),
            .vkDestroyPipelineLayout = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkPipelineLayout, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyPipelineLayout"),
            .vkCreateGraphicsPipelines = try helper.sym(loader, dev, *const fn (abi.VkDevice, u64, u32, [*]const abi.VkGraphicsPipelineCreateInfo, ?*const anyopaque, [*]abi.VkPipeline) callconv(VK_CALLCONV) i32, "vkCreateGraphicsPipelines"),
            .vkDestroyPipeline = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkPipeline, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyPipeline"),
            .vkCreateCommandPool = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkCommandPoolCreateInfo, ?*const anyopaque, *abi.VkCommandPool) callconv(VK_CALLCONV) i32, "vkCreateCommandPool"),
            .vkDestroyCommandPool = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkCommandPool, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyCommandPool"),
            .vkAllocateCommandBuffers = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkCommandBufferAllocateInfo, [*]abi.VkCommandBuffer) callconv(VK_CALLCONV) i32, "vkAllocateCommandBuffers"),
            .vkBeginCommandBuffer = try helper.sym(loader, dev, *const fn (abi.VkCommandBuffer, *const abi.VkCommandBufferBeginInfo) callconv(VK_CALLCONV) i32, "vkBeginCommandBuffer"),
            .vkEndCommandBuffer = try helper.sym(loader, dev, *const fn (abi.VkCommandBuffer) callconv(VK_CALLCONV) i32, "vkEndCommandBuffer"),
            .vkCmdBeginRenderPass = try helper.sym(loader, dev, *const fn (abi.VkCommandBuffer, *const abi.VkRenderPassBeginInfo, u32) callconv(VK_CALLCONV) void, "vkCmdBeginRenderPass"),
            .vkCmdBindPipeline = try helper.sym(loader, dev, *const fn (abi.VkCommandBuffer, u32, abi.VkPipeline) callconv(VK_CALLCONV) void, "vkCmdBindPipeline"),
            .vkCmdSetViewport = try helper.sym(loader, dev, *const fn (abi.VkCommandBuffer, u32, u32, [*]const abi.VkViewport) callconv(VK_CALLCONV) void, "vkCmdSetViewport"),
            .vkCmdSetScissor = try helper.sym(loader, dev, *const fn (abi.VkCommandBuffer, u32, u32, [*]const abi.VkRect2D) callconv(VK_CALLCONV) void, "vkCmdSetScissor"),
            .vkCmdDraw = try helper.sym(loader, dev, *const fn (abi.VkCommandBuffer, u32, u32, u32, u32) callconv(VK_CALLCONV) void, "vkCmdDraw"),
            .vkCmdEndRenderPass = try helper.sym(loader, dev, *const fn (abi.VkCommandBuffer) callconv(VK_CALLCONV) void, "vkCmdEndRenderPass"),
            .vkCmdPipelineBarrier = try helper.sym(loader, dev, *const fn (abi.VkCommandBuffer, u32, u32, u32, u32, ?*const anyopaque, u32, ?*const anyopaque, u32, ?[*]const abi.VkImageMemoryBarrier) callconv(VK_CALLCONV) void, "vkCmdPipelineBarrier"),
            .vkCmdCopyImageToBuffer = try helper.sym(loader, dev, *const fn (abi.VkCommandBuffer, abi.VkImage, u32, abi.VkBuffer, u32, [*]const abi.VkBufferImageCopy) callconv(VK_CALLCONV) void, "vkCmdCopyImageToBuffer"),
            .vkCreateFence = try helper.sym(loader, dev, *const fn (abi.VkDevice, *const abi.VkFenceCreateInfo, ?*const anyopaque, *abi.VkFence) callconv(VK_CALLCONV) i32, "vkCreateFence"),
            .vkDestroyFence = try helper.sym(loader, dev, *const fn (abi.VkDevice, abi.VkFence, ?*const anyopaque) callconv(VK_CALLCONV) void, "vkDestroyFence"),
            .vkWaitForFences = try helper.sym(loader, dev, *const fn (abi.VkDevice, u32, [*]const abi.VkFence, u32, u64) callconv(VK_CALLCONV) i32, "vkWaitForFences"),
            .vkQueueSubmit = try helper.sym(loader, dev, *const fn (abi.VkQueue, u32, [*]const abi.VkSubmitInfo, abi.VkFence) callconv(VK_CALLCONV) i32, "vkQueueSubmit"),
        };
    }
};

fn floatToUnorm8(v: f32) u8 {
    const clamped = @min(@as(f32, 1.0), @max(@as(f32, 0.0), v));
    return @intFromFloat(@round(clamped * 255.0));
}

fn renderPassSoftwareFallback(
    tex: *TextureResource,
    clear_color: [4]f32,
    draws: []const DrawCommand,
    pipelines: *const std.AutoHashMap(u32, RenderPipelineResource),
    shaders: *const std.AutoHashMap(u32, GraphicsShaderData),
) !void {
    const clear_rgba = [4]u8{
        floatToUnorm8(clear_color[0]),
        floatToUnorm8(clear_color[1]),
        floatToUnorm8(clear_color[2]),
        floatToUnorm8(clear_color[3]),
    };
    var p_idx: usize = 0;
    while (p_idx < tex.pixels.len) : (p_idx += 4) {
        @memcpy(tex.pixels[p_idx..][0..4], &clear_rgba);
    }

    const wf: f32 = @floatFromInt(tex.width);
    const hf: f32 = @floatFromInt(tex.height);

    for (draws) |d| {
        const pipe = pipelines.get(d.pipeline_id) orelse return error.PipelineNotFound;
        const vs = shaders.get(pipe.vertex_shader_id) orelse return error.ShaderNotFound;
        const fs = shaders.get(pipe.fragment_shader_id) orelse return error.ShaderNotFound;
        const frag_rgba = [4]u8{
            floatToUnorm8(fs.fragment_color[0]),
            floatToUnorm8(fs.fragment_color[1]),
            floatToUnorm8(fs.fragment_color[2]),
            floatToUnorm8(fs.fragment_color[3]),
        };

        var v_base = d.first_vertex;
        const v_end = d.first_vertex + d.vertex_count;
        while (v_base + 2 < v_end) : (v_base += 3) {
            const p0 = vs.vertex_positions[v_base % vs.vertex_count];
            const p1 = vs.vertex_positions[(v_base + 1) % vs.vertex_count];
            const p2 = vs.vertex_positions[(v_base + 2) % vs.vertex_count];
            const x0 = (p0[0] + 1.0) * 0.5 * wf;
            const y0 = (p0[1] + 1.0) * 0.5 * hf;
            const x1 = (p1[0] + 1.0) * 0.5 * wf;
            const y1 = (p1[1] + 1.0) * 0.5 * hf;
            const x2 = (p2[0] + 1.0) * 0.5 * wf;
            const y2 = (p2[1] + 1.0) * 0.5 * hf;

            const min_x: u32 = @intFromFloat(@max(@as(f32, 0.0), @floor(@min(x0, @min(x1, x2)))));
            const max_x: u32 = @min(tex.width, @as(u32, @intFromFloat(@max(@as(f32, 0.0), @ceil(@max(x0, @max(x1, x2)))))));
            const min_y: u32 = @intFromFloat(@max(@as(f32, 0.0), @floor(@min(y0, @min(y1, y2)))));
            const max_y: u32 = @min(tex.height, @as(u32, @intFromFloat(@max(@as(f32, 0.0), @ceil(@max(y0, @max(y1, y2)))))));

            const area = (x1 - x0) * (y2 - y0) - (y1 - y0) * (x2 - x0);
            if (@abs(area) < 1e-6) continue;
            const sign: f32 = if (area > 0.0) 1.0 else -1.0;

            var py = min_y;
            while (py < max_y) : (py += 1) {
                const cy: f32 = @as(f32, @floatFromInt(py)) + 0.5;
                var px = min_x;
                while (px < max_x) : (px += 1) {
                    const cx: f32 = @as(f32, @floatFromInt(px)) + 0.5;
                    const e0 = ((x1 - x0) * (cy - y0) - (y1 - y0) * (cx - x0)) * sign;
                    const e1 = ((x2 - x1) * (cy - y1) - (y2 - y1) * (cx - x1)) * sign;
                    const e2 = ((x0 - x2) * (cy - y2) - (y0 - y2) * (cx - x2)) * sign;
                    if (e0 >= 0.0 and e1 >= 0.0 and e2 >= 0.0) {
                        const off = (@as(usize, py) * tex.width + px) * 4;
                        @memcpy(tex.pixels[off..][0..4], &frag_rgba);
                    }
                }
            }
        }
    }
}

fn renderPassVulkan(
    allocator: std.mem.Allocator,
    tex: *TextureResource,
    clear_color: [4]f32,
    draws: []const DrawCommand,
    pipelines: *const std.AutoHashMap(u32, RenderPipelineResource),
    shaders: *const std.AutoHashMap(u32, GraphicsShaderData),
) !void {
    var loader = try LoaderFns.load();
    defer loader.close();

    const app_info = abi.VkApplicationInfo{};
    const inst_ci = abi.VkInstanceCreateInfo{ .pApplicationInfo = &app_info };
    var instance: abi.VkInstance = null;
    if (loader.vkCreateInstance(&inst_ci, null, &instance) != abi.VK_SUCCESS or instance == null) return error.VulkanUnavailable;
    defer loader.vkDestroyInstance(instance, null);

    var count: u32 = 0;
    if (loader.vkEnumeratePhysicalDevices(instance, &count, null) != abi.VK_SUCCESS or count == 0) return error.VulkanUnavailable;
    var devs: [16]abi.VkPhysicalDevice = @splat(null);
    var cap: u32 = @min(count, 16);
    if (loader.vkEnumeratePhysicalDevices(instance, &cap, &devs) != abi.VK_SUCCESS or cap == 0) return error.VulkanUnavailable;

    var chosen_phys: abi.VkPhysicalDevice = null;
    var chosen_qf: u32 = 0;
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
            if ((qf.queueFlags & abi.VK_QUEUE_GRAPHICS_BIT) != 0 and qf.queueCount > 0) {
                const is_disc = props.deviceType == abi.VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU;
                if (chosen_phys == null or (is_disc and !chosen_disc)) {
                    chosen_phys = phys;
                    chosen_qf = @intCast(idx);
                    chosen_disc = is_disc;
                }
                break;
            }
        }
    }
    if (chosen_phys == null) return error.VulkanUnavailable;

    var mem_props: abi.VkPhysicalDeviceMemoryProperties = .{};
    loader.vkGetPhysicalDeviceMemoryProperties(chosen_phys, &mem_props);

    const q_prio = [_]f32{1.0};
    const q_ci = [_]abi.VkDeviceQueueCreateInfo{.{ .queueFamilyIndex = chosen_qf, .queueCount = 1, .pQueuePriorities = &q_prio }};
    const dev_ci = abi.VkDeviceCreateInfo{ .queueCreateInfoCount = 1, .pQueueCreateInfos = &q_ci };
    var vk_dev: abi.VkDevice = null;
    if (loader.vkCreateDevice(chosen_phys, &dev_ci, null, &vk_dev) != abi.VK_SUCCESS or vk_dev == null) return error.VulkanDeviceCreationFailed;
    defer loader.vkDestroyDevice(vk_dev, null);

    const fns = try GraphicsDeviceFns.load(loader, vk_dev);
    var queue: abi.VkQueue = null;
    fns.vkGetDeviceQueue(vk_dev, chosen_qf, 0, &queue);
    if (queue == null) return error.VulkanDeviceCreationFailed;

    var image: abi.VkImage = 0;
    const img_ci = abi.VkImageCreateInfo{
        .extent = .{ .width = tex.width, .height = tex.height, .depth = 1 },
        .usage = abi.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | abi.VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
    };
    if (fns.vkCreateImage(vk_dev, &img_ci, null, &image) != abi.VK_SUCCESS) return error.VulkanAllocationFailed;
    defer fns.vkDestroyImage(vk_dev, image, null);

    var img_req: abi.VkMemoryRequirements = .{};
    fns.vkGetImageMemoryRequirements(vk_dev, image, &img_req);
    const img_mem_ty = abi.findDeviceLocalMemoryType(&mem_props, img_req.memoryTypeBits) orelse return error.VulkanAllocationFailed;
    var img_mem: abi.VkDeviceMemory = 0;
    const img_ai = abi.VkMemoryAllocateInfo{ .allocationSize = img_req.size, .memoryTypeIndex = img_mem_ty };
    if (fns.vkAllocateMemory(vk_dev, &img_ai, null, &img_mem) != abi.VK_SUCCESS) return error.VulkanAllocationFailed;
    defer fns.vkFreeMemory(vk_dev, img_mem, null);
    if (fns.vkBindImageMemory(vk_dev, image, img_mem, 0) != abi.VK_SUCCESS) return error.VulkanAllocationFailed;

    var img_view: abi.VkImageView = 0;
    const iv_ci = abi.VkImageViewCreateInfo{ .image = image };
    if (fns.vkCreateImageView(vk_dev, &iv_ci, null, &img_view) != abi.VK_SUCCESS) return error.VulkanAllocationFailed;
    defer fns.vkDestroyImageView(vk_dev, img_view, null);

    const attach_desc = [_]abi.VkAttachmentDescription{.{}};
    const color_ref = [_]abi.VkAttachmentReference{.{}};
    const subpass = [_]abi.VkSubpassDescription{.{ .pColorAttachments = &color_ref }};
    const dep = [_]abi.VkSubpassDependency{.{
        .srcSubpass = 0xFFFF_FFFF,
        .dstSubpass = 0,
        .srcStageMask = abi.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
        .dstStageMask = abi.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
        .srcAccessMask = 0,
        .dstAccessMask = abi.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
    }};
    var render_pass: abi.VkRenderPass = 0;
    const rp_ci = abi.VkRenderPassCreateInfo{
        .attachmentCount = 1,
        .pAttachments = &attach_desc,
        .subpassCount = 1,
        .pSubpasses = &subpass,
        .dependencyCount = 1,
        .pDependencies = &dep,
    };
    if (fns.vkCreateRenderPass(vk_dev, &rp_ci, null, &render_pass) != abi.VK_SUCCESS) return error.VulkanPipelineCreationFailed;
    defer fns.vkDestroyRenderPass(vk_dev, render_pass, null);

    var fb: abi.VkFramebuffer = 0;
    const views = [_]abi.VkImageView{img_view};
    const fb_ci = abi.VkFramebufferCreateInfo{
        .renderPass = render_pass,
        .attachmentCount = 1,
        .pAttachments = &views,
        .width = tex.width,
        .height = tex.height,
    };
    if (fns.vkCreateFramebuffer(vk_dev, &fb_ci, null, &fb) != abi.VK_SUCCESS) return error.VulkanPipelineCreationFailed;
    defer fns.vkDestroyFramebuffer(vk_dev, fb, null);

    const pixel_bytes: u64 = @as(u64, tex.width) * @as(u64, tex.height) * 4;
    var read_buf: abi.VkBuffer = 0;
    const rb_ci = abi.VkBufferCreateInfo{ .size = pixel_bytes, .usage = abi.VK_BUFFER_USAGE_TRANSFER_DST_BIT };
    if (fns.vkCreateBuffer(vk_dev, &rb_ci, null, &read_buf) != abi.VK_SUCCESS) return error.VulkanAllocationFailed;
    defer fns.vkDestroyBuffer(vk_dev, read_buf, null);

    var rb_req: abi.VkMemoryRequirements = .{};
    fns.vkGetBufferMemoryRequirements(vk_dev, read_buf, &rb_req);
    const rb_ty = abi.findPreferredHostVisibleMemoryType(&mem_props, rb_req.memoryTypeBits) orelse return error.VulkanAllocationFailed;
    var rb_mem: abi.VkDeviceMemory = 0;
    const rb_ai = abi.VkMemoryAllocateInfo{ .allocationSize = rb_req.size, .memoryTypeIndex = rb_ty.index };
    if (fns.vkAllocateMemory(vk_dev, &rb_ai, null, &rb_mem) != abi.VK_SUCCESS) return error.VulkanAllocationFailed;
    defer fns.vkFreeMemory(vk_dev, rb_mem, null);
    if (fns.vkBindBufferMemory(vk_dev, read_buf, rb_mem, 0) != abi.VK_SUCCESS) return error.VulkanAllocationFailed;

    var pipe_layout: abi.VkPipelineLayout = 0;
    const pl_ci = abi.VkPipelineLayoutCreateInfo{ .setLayoutCount = 0, .pSetLayouts = null };
    if (fns.vkCreatePipelineLayout(vk_dev, &pl_ci, null, &pipe_layout) != abi.VK_SUCCESS) return error.VulkanPipelineCreationFailed;
    defer fns.vkDestroyPipelineLayout(vk_dev, pipe_layout, null);

    var built_pipes = std.AutoHashMap(u32, abi.VkPipeline).init(allocator);
    defer {
        var it = built_pipes.valueIterator();
        while (it.next()) |p| fns.vkDestroyPipeline(vk_dev, p.*, null);
        built_pipes.deinit();
    }

    for (draws) |d| {
        if (built_pipes.contains(d.pipeline_id)) continue;
        const pipe = pipelines.get(d.pipeline_id) orelse return error.PipelineNotFound;
        const vs = shaders.get(pipe.vertex_shader_id) orelse return error.ShaderNotFound;
        const fs = shaders.get(pipe.fragment_shader_id) orelse return error.ShaderNotFound;
        if (vs.vertex_spirv.len < 20 or fs.fragment_spirv.len < 20) return error.InvalidSpirvBytecode;

        const vs_words = try allocator.alloc(u32, vs.vertex_spirv.len / 4);
        defer allocator.free(vs_words);
        for (vs_words, 0..) |*w, i| w.* = std.mem.readInt(u32, vs.vertex_spirv[i * 4 ..][0..4], .little);
        const fs_words = try allocator.alloc(u32, fs.fragment_spirv.len / 4);
        defer allocator.free(fs_words);
        for (fs_words, 0..) |*w, i| w.* = std.mem.readInt(u32, fs.fragment_spirv[i * 4 ..][0..4], .little);

        var vs_mod: abi.VkShaderModule = 0;
        const vs_ci = abi.VkShaderModuleCreateInfo{ .codeSize = vs.vertex_spirv.len, .pCode = vs_words.ptr };
        if (fns.vkCreateShaderModule(vk_dev, &vs_ci, null, &vs_mod) != abi.VK_SUCCESS) return error.VulkanShaderRejected;
        defer fns.vkDestroyShaderModule(vk_dev, vs_mod, null);

        var fs_mod: abi.VkShaderModule = 0;
        const fs_ci = abi.VkShaderModuleCreateInfo{ .codeSize = fs.fragment_spirv.len, .pCode = fs_words.ptr };
        if (fns.vkCreateShaderModule(vk_dev, &fs_ci, null, &fs_mod) != abi.VK_SUCCESS) return error.VulkanShaderRejected;
        defer fns.vkDestroyShaderModule(vk_dev, fs_mod, null);

        var vs_ep_buf: [256]u8 = @splat(0);
        @memcpy(vs_ep_buf[0..pipe.vertex_entry_point.len], pipe.vertex_entry_point);
        var fs_ep_buf: [256]u8 = @splat(0);
        @memcpy(fs_ep_buf[0..pipe.fragment_entry_point.len], pipe.fragment_entry_point);

        const stages = [_]abi.VkPipelineShaderStageCreateInfo{
            .{ .stage = abi.VK_SHADER_STAGE_VERTEX_BIT, .module = vs_mod, .pName = @ptrCast(&vs_ep_buf) },
            .{ .stage = abi.VK_SHADER_STAGE_FRAGMENT_BIT, .module = fs_mod, .pName = @ptrCast(&fs_ep_buf) },
        };
        const vi_state = abi.VkPipelineVertexInputStateCreateInfo{};
        const ia_state = abi.VkPipelineInputAssemblyStateCreateInfo{};
        const vp_state = abi.VkPipelineViewportStateCreateInfo{};
        const rs_state = abi.VkPipelineRasterizationStateCreateInfo{};
        const ms_state = abi.VkPipelineMultisampleStateCreateInfo{};
        const cb_attach = [_]abi.VkPipelineColorBlendAttachmentState{.{}};
        const cb_state = abi.VkPipelineColorBlendStateCreateInfo{ .pAttachments = &cb_attach };
        const dyn_states = [_]u32{ abi.VK_DYNAMIC_STATE_VIEWPORT, abi.VK_DYNAMIC_STATE_SCISSOR };
        const dyn_state = abi.VkPipelineDynamicStateCreateInfo{ .dynamicStateCount = 2, .pDynamicStates = &dyn_states };

        const gp_ci = [_]abi.VkGraphicsPipelineCreateInfo{.{
            .stageCount = 2,
            .pStages = &stages,
            .pVertexInputState = &vi_state,
            .pInputAssemblyState = &ia_state,
            .pViewportState = &vp_state,
            .pRasterizationState = &rs_state,
            .pMultisampleState = &ms_state,
            .pColorBlendState = &cb_state,
            .pDynamicState = &dyn_state,
            .layout = pipe_layout,
            .renderPass = render_pass,
        }};
        var vk_pipe = [_]abi.VkPipeline{0};
        if (fns.vkCreateGraphicsPipelines(vk_dev, 0, 1, &gp_ci, null, &vk_pipe) != abi.VK_SUCCESS or vk_pipe[0] == 0) {
            return error.VulkanPipelineCreationFailed;
        }
        try built_pipes.put(d.pipeline_id, vk_pipe[0]);
    }

    var cmd_pool: abi.VkCommandPool = 0;
    const cp_ci = abi.VkCommandPoolCreateInfo{ .queueFamilyIndex = chosen_qf };
    if (fns.vkCreateCommandPool(vk_dev, &cp_ci, null, &cmd_pool) != abi.VK_SUCCESS) return error.VulkanDispatchFailed;
    defer fns.vkDestroyCommandPool(vk_dev, cmd_pool, null);

    var cmd_bufs = [_]abi.VkCommandBuffer{null};
    const cb_ai = abi.VkCommandBufferAllocateInfo{ .commandPool = cmd_pool, .commandBufferCount = 1 };
    if (fns.vkAllocateCommandBuffers(vk_dev, &cb_ai, &cmd_bufs) != abi.VK_SUCCESS or cmd_bufs[0] == null) return error.VulkanDispatchFailed;
    const cb = cmd_bufs[0];

    if (fns.vkBeginCommandBuffer(cb, &.{}) != abi.VK_SUCCESS) return error.VulkanDispatchFailed;
    const clear_vals = [_]abi.VkClearValue{.{ .color = .{ .float32 = clear_color } }};
    const rp_begin = abi.VkRenderPassBeginInfo{
        .renderPass = render_pass,
        .framebuffer = fb,
        .renderArea = .{ .extent = .{ .width = tex.width, .height = tex.height } },
        .clearValueCount = 1,
        .pClearValues = &clear_vals,
    };
    fns.vkCmdBeginRenderPass(cb, &rp_begin, abi.VK_SUBPASS_CONTENTS_INLINE);
    const vp = [_]abi.VkViewport{.{ .width = @floatFromInt(tex.width), .height = @floatFromInt(tex.height) }};
    const sc = [_]abi.VkRect2D{.{ .extent = .{ .width = tex.width, .height = tex.height } }};
    fns.vkCmdSetViewport(cb, 0, 1, &vp);
    fns.vkCmdSetScissor(cb, 0, 1, &sc);
    for (draws) |d| {
        const vk_pipe = built_pipes.get(d.pipeline_id) orelse return error.PipelineNotFound;
        fns.vkCmdBindPipeline(cb, abi.VK_PIPELINE_BIND_POINT_GRAPHICS, vk_pipe);
        fns.vkCmdDraw(cb, d.vertex_count, d.instance_count, d.first_vertex, d.first_instance);
    }
    fns.vkCmdEndRenderPass(cb);

    const barrier = [_]abi.VkImageMemoryBarrier{.{
        .srcAccessMask = abi.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
        .dstAccessMask = abi.VK_ACCESS_TRANSFER_READ_BIT,
        .oldLayout = abi.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
        .newLayout = abi.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
        .image = image,
    }};
    fns.vkCmdPipelineBarrier(
        cb,
        abi.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
        abi.VK_PIPELINE_STAGE_TRANSFER_BIT,
        0,
        0,
        null,
        0,
        null,
        1,
        &barrier,
    );

    const copy_region = [_]abi.VkBufferImageCopy{.{
        .imageExtent = .{ .width = tex.width, .height = tex.height, .depth = 1 },
    }};
    fns.vkCmdCopyImageToBuffer(cb, image, abi.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, read_buf, 1, &copy_region);
    if (fns.vkEndCommandBuffer(cb) != abi.VK_SUCCESS) return error.VulkanDispatchFailed;

    var fence: abi.VkFence = 0;
    if (fns.vkCreateFence(vk_dev, &.{}, null, &fence) != abi.VK_SUCCESS) return error.VulkanDispatchFailed;
    defer fns.vkDestroyFence(vk_dev, fence, null);
    const submits = [_]abi.VkSubmitInfo{.{ .pCommandBuffers = &cmd_bufs }};
    if (fns.vkQueueSubmit(queue, 1, &submits, fence) != abi.VK_SUCCESS) return error.VulkanDispatchFailed;
    const fences = [_]abi.VkFence{fence};
    if (fns.vkWaitForFences(vk_dev, 1, &fences, 1, 5_000_000_000) != abi.VK_SUCCESS) return error.VulkanDispatchFailed;

    var mapped: ?*anyopaque = null;
    if (fns.vkMapMemory(vk_dev, rb_mem, 0, pixel_bytes, 0, &mapped) != abi.VK_SUCCESS or mapped == null) return error.VulkanMapFailed;
    @memcpy(tex.pixels, @as([*]const u8, @ptrCast(mapped.?))[0..tex.pixels.len]);
    fns.vkUnmapMemory(vk_dev, rb_mem);
}

pub const GraphicsState = struct {
    allocator: std.mem.Allocator,
    textures: std.AutoHashMap(u32, TextureResource),
    shaders: std.AutoHashMap(u32, GraphicsShaderData),
    pipelines: std.AutoHashMap(u32, RenderPipelineResource),
    passes: std.AutoHashMap(u32, RenderPassRecorder),
    hw_render_dispatches: usize = 0,

    pub fn init(allocator: std.mem.Allocator) GraphicsState {
        return .{
            .allocator = allocator,
            .textures = std.AutoHashMap(u32, TextureResource).init(allocator),
            .shaders = std.AutoHashMap(u32, GraphicsShaderData).init(allocator),
            .pipelines = std.AutoHashMap(u32, RenderPipelineResource).init(allocator),
            .passes = std.AutoHashMap(u32, RenderPassRecorder).init(allocator),
        };
    }

    pub fn deinit(self: *GraphicsState) void {
        var t_it = self.textures.valueIterator();
        while (t_it.next()) |t| self.allocator.free(t.pixels);
        self.textures.deinit();

        var s_it = self.shaders.valueIterator();
        while (s_it.next()) |s| {
            if (s.vertex_spirv.len > 0) self.allocator.free(s.vertex_spirv);
            if (s.fragment_spirv.len > 0) self.allocator.free(s.fragment_spirv);
        }
        self.shaders.deinit();

        var p_it = self.pipelines.valueIterator();
        while (p_it.next()) |p| {
            self.allocator.free(p.vertex_entry_point);
            self.allocator.free(p.fragment_entry_point);
        }
        self.pipelines.deinit();

        var rp_it = self.passes.valueIterator();
        while (rp_it.next()) |rp| rp.draws.deinit(self.allocator);
        self.passes.deinit();
    }

    pub fn registerShader(self: *GraphicsState, id: u32, wgsl_code: []const u8) !void {
        const compiled = try compileGraphicsWgsl(self.allocator, wgsl_code);
        errdefer {
            if (compiled.vertex_spirv.len > 0) self.allocator.free(compiled.vertex_spirv);
            if (compiled.fragment_spirv.len > 0) self.allocator.free(compiled.fragment_spirv);
        }
        try self.shaders.put(id, compiled);
    }

    pub fn createTexture(self: *GraphicsState, id: u32, desc: TextureDescriptor) !void {
        if (desc.width == 0 or desc.height == 0 or desc.width > 8192 or desc.height > 8192) return error.InvalidArgument;
        const byte_len = try std.math.mul(usize, @as(usize, desc.width) * @as(usize, desc.height), 4);
        const pixels = try self.allocator.alloc(u8, byte_len);
        errdefer self.allocator.free(pixels);
        @memset(pixels, 0);
        try self.textures.put(id, .{
            .width = desc.width,
            .height = desc.height,
            .format = desc.format,
            .pixels = pixels,
        });
    }

    pub fn createRenderPipeline(self: *GraphicsState, id: u32, desc: RenderPipelineDescriptor) !void {
        const vs = self.shaders.get(desc.vertex_shader_id) orelse return error.ShaderNotFound;
        const fs = self.shaders.get(desc.fragment_shader_id) orelse return error.ShaderNotFound;
        if (!vs.has_vertex or !fs.has_fragment) return error.InvalidGraphicsShader;
        if (desc.vertex_entry_point.len == 0 or desc.fragment_entry_point.len == 0) return error.InvalidShaderEntryPoint;

        const vep = try self.allocator.dupe(u8, desc.vertex_entry_point);
        errdefer self.allocator.free(vep);
        const fep = try self.allocator.dupe(u8, desc.fragment_entry_point);
        errdefer self.allocator.free(fep);
        try self.pipelines.put(id, .{
            .vertex_shader_id = desc.vertex_shader_id,
            .vertex_entry_point = vep,
            .fragment_shader_id = desc.fragment_shader_id,
            .fragment_entry_point = fep,
            .color_format = desc.color_format,
        });
    }

    pub fn beginRenderPass(self: *GraphicsState, id: u32, desc: RenderPassDescriptor) !void {
        if (!self.textures.contains(desc.color_texture_id)) return error.TextureNotFound;
        try self.passes.put(id, .{
            .color_texture_id = desc.color_texture_id,
            .clear_color = desc.clear_color,
        });
    }

    pub fn setPipeline(self: *GraphicsState, pass_id: u32, pipeline_id: u32) !void {
        const pass = self.passes.getPtr(pass_id) orelse return error.RenderPassNotFound;
        if (pass.ended) return error.RenderPassEnded;
        if (!self.pipelines.contains(pipeline_id)) return error.PipelineNotFound;
        pass.current_pipeline_id = pipeline_id;
    }

    pub fn draw(self: *GraphicsState, pass_id: u32, vertex_count: u32, instance_count: u32, first_vertex: u32, first_instance: u32) !void {
        const pass = self.passes.getPtr(pass_id) orelse return error.RenderPassNotFound;
        if (pass.ended) return error.RenderPassEnded;
        const pipe_id = pass.current_pipeline_id orelse return error.PipelineNotBound;
        if (vertex_count == 0 or instance_count == 0) return error.InvalidArgument;
        try pass.draws.append(self.allocator, .{
            .pipeline_id = pipe_id,
            .vertex_count = vertex_count,
            .instance_count = instance_count,
            .first_vertex = first_vertex,
            .first_instance = first_instance,
        });
    }

    pub fn endRenderPass(self: *GraphicsState, pass_id: u32, allow_hardware: bool) !void {
        const pass = self.passes.getPtr(pass_id) orelse return error.RenderPassNotFound;
        if (pass.ended) return error.RenderPassEnded;
        const tex = self.textures.getPtr(pass.color_texture_id) orelse return error.TextureNotFound;

        if (allow_hardware) {
            if (renderPassVulkan(self.allocator, tex, pass.clear_color, pass.draws.items, &self.pipelines, &self.shaders)) |_| {
                self.hw_render_dispatches += 1;
                pass.ended = true;
                return;
            } else |_| {}
        }

        try renderPassSoftwareFallback(tex, pass.clear_color, pass.draws.items, &self.pipelines, &self.shaders);
        pass.ended = true;
    }

    pub fn readTexturePixels(self: *const GraphicsState, texture_id: u32, out_rgba8: []u8) !usize {
        const tex = self.textures.get(texture_id) orelse return error.TextureNotFound;
        const n = @min(out_rgba8.len, tex.pixels.len);
        @memcpy(out_rgba8[0..n], tex.pixels[0..n]);
        return n;
    }
};
