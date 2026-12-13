const std = @import("std");
const builtin = @import("builtin");

pub const VK_CALLCONV: std.builtin.CallingConvention = if (builtin.os.tag == .windows) .winapi else .c;

pub const VkInstance = ?*anyopaque;
pub const VkPhysicalDevice = ?*anyopaque;
pub const VkDevice = ?*anyopaque;
pub const VkQueue = ?*anyopaque;
pub const VkCommandBuffer = ?*anyopaque;

pub const VkBuffer = u64;
pub const VkDeviceMemory = u64;
pub const VkShaderModule = u64;
pub const VkDescriptorSetLayout = u64;
pub const VkPipelineLayout = u64;
pub const VkPipeline = u64;
pub const VkDescriptorPool = u64;
pub const VkDescriptorSet = u64;
pub const VkCommandPool = u64;
pub const VkFence = u64;
pub const VkImage = u64;
pub const VkImageView = u64;
pub const VkRenderPass = u64;
pub const VkFramebuffer = u64;

pub const VK_SUCCESS: i32 = 0;
pub const VK_NOT_READY: i32 = 1;
pub const VK_QUEUE_GRAPHICS_BIT: u32 = 0x0000_0001;
pub const VK_QUEUE_COMPUTE_BIT: u32 = 0x0000_0002;
pub const VK_BUFFER_USAGE_TRANSFER_SRC_BIT: u32 = 0x0000_0001;
pub const VK_BUFFER_USAGE_TRANSFER_DST_BIT: u32 = 0x0000_0002;
pub const VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT: u32 = 0x0000_0010;
pub const VK_BUFFER_USAGE_STORAGE_BUFFER_BIT: u32 = 0x0000_0020;
pub const VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT: u32 = 0x0000_0001;
pub const VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT: u32 = 0x0000_0002;
pub const VK_MEMORY_PROPERTY_HOST_COHERENT_BIT: u32 = 0x0000_0004;
pub const VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER: u32 = 6;
pub const VK_DESCRIPTOR_TYPE_STORAGE_BUFFER: u32 = 7;
pub const VK_SHADER_STAGE_VERTEX_BIT: u32 = 0x0000_0001;
pub const VK_SHADER_STAGE_FRAGMENT_BIT: u32 = 0x0000_0010;
pub const VK_SHADER_STAGE_COMPUTE_BIT: u32 = 0x0000_0020;
pub const VK_PIPELINE_BIND_POINT_GRAPHICS: u32 = 0;
pub const VK_PIPELINE_BIND_POINT_COMPUTE: u32 = 1;
pub const VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU: u32 = 2;

pub const VK_FORMAT_R8G8B8A8_UNORM: u32 = 37;
pub const VK_IMAGE_TYPE_2D: u32 = 1;
pub const VK_IMAGE_VIEW_TYPE_2D: u32 = 1;
pub const VK_IMAGE_TILING_OPTIMAL: u32 = 0;
pub const VK_IMAGE_USAGE_TRANSFER_SRC_BIT: u32 = 0x0000_0001;
pub const VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT: u32 = 0x0000_0010;
pub const VK_IMAGE_LAYOUT_UNDEFINED: u32 = 0;
pub const VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL: u32 = 2;
pub const VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL: u32 = 6;
pub const VK_IMAGE_ASPECT_COLOR_BIT: u32 = 0x0000_0001;
pub const VK_SAMPLE_COUNT_1_BIT: u32 = 1;
pub const VK_ATTACHMENT_LOAD_OP_CLEAR: u32 = 1;
pub const VK_ATTACHMENT_LOAD_OP_DONT_CARE: u32 = 2;
pub const VK_ATTACHMENT_STORE_OP_STORE: u32 = 0;
pub const VK_ATTACHMENT_STORE_OP_DONT_CARE: u32 = 1;
pub const VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST: u32 = 3;
pub const VK_DYNAMIC_STATE_VIEWPORT: u32 = 0;
pub const VK_DYNAMIC_STATE_SCISSOR: u32 = 1;
pub const VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT: u32 = 0x0000_0001;
pub const VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT: u32 = 0x0000_0400;
pub const VK_PIPELINE_STAGE_TRANSFER_BIT: u32 = 0x0000_1000;
pub const VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT: u32 = 0x0000_0100;
pub const VK_ACCESS_TRANSFER_READ_BIT: u32 = 0x0000_0800;
pub const VK_SUBPASS_CONTENTS_INLINE: u32 = 0;
pub const VK_QUEUE_FAMILY_IGNORED: u32 = 0xFFFF_FFFF;

pub const VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT: u32 = 0x0000_0080;
pub const VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_BUFFER_CREATE_INFO: u32 = 1000072000;
pub const VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2: u32 = 1000059001;
pub const VK_STRUCTURE_TYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT: u32 = 1000178000;
pub const VK_STRUCTURE_TYPE_MEMORY_HOST_POINTER_PROPERTIES_EXT: u32 = 1000178001;
pub const VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_MEMORY_HOST_PROPERTIES_EXT: u32 = 1000178002;
pub const VK_EXT_EXTERNAL_MEMORY_HOST_EXTENSION_NAME: [*:0]const u8 = "VK_EXT_external_memory_host";

pub const VkGetFenceStatusFn = *const fn (VkDevice, VkFence) callconv(VK_CALLCONV) i32;

pub const PreferredMemoryType = struct {
    index: u32,
    is_rebar: bool,
};

/// Selects a host-visible coherent memory type, preferring DEVICE_LOCAL | HOST_VISIBLE | HOST_COHERENT (ReBAR/SAM).
pub fn findPreferredHostVisibleMemoryType(mem_props: *const VkPhysicalDeviceMemoryProperties, type_bits: u32) ?PreferredMemoryType {
    const rebar_flags = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    for (0..mem_props.memoryTypeCount) |i| {
        const bit = @as(u32, 1) << @intCast(i);
        if ((type_bits & bit) != 0 and (mem_props.memoryTypes[i].propertyFlags & rebar_flags) == rebar_flags) {
            return .{ .index = @intCast(i), .is_rebar = true };
        }
    }
    const host_flags = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    for (0..mem_props.memoryTypeCount) |i| {
        const bit = @as(u32, 1) << @intCast(i);
        if ((type_bits & bit) != 0 and (mem_props.memoryTypes[i].propertyFlags & host_flags) == host_flags) {
            return .{ .index = @intCast(i), .is_rebar = false };
        }
    }
    return null;
}

pub fn findDeviceLocalMemoryType(mem_props: *const VkPhysicalDeviceMemoryProperties, type_bits: u32) ?u32 {
    for (0..mem_props.memoryTypeCount) |i| {
        const bit = @as(u32, 1) << @intCast(i);
        if ((type_bits & bit) != 0 and (mem_props.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) != 0) {
            return @intCast(i);
        }
    }
    if (findPreferredHostVisibleMemoryType(mem_props, type_bits)) |m| return m.index;
    return null;
}

pub const VkApplicationInfo = extern struct {
    sType: u32 = 0,
    pNext: ?*const anyopaque = null,
    pApplicationName: ?[*:0]const u8 = "zygos",
    applicationVersion: u32 = 1,
    pEngineName: ?[*:0]const u8 = "zygos-webgpu",
    engineVersion: u32 = 1,
    apiVersion: u32 = (1 << 22) | (2 << 12),
};

pub const VkInstanceCreateInfo = extern struct {
    sType: u32 = 1,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    pApplicationInfo: ?*const VkApplicationInfo = null,
    enabledLayerCount: u32 = 0,
    ppEnabledLayerNames: ?[*]const [*:0]const u8 = null,
    enabledExtensionCount: u32 = 0,
    ppEnabledExtensionNames: ?[*]const [*:0]const u8 = null,
};

pub const VkDeviceQueueCreateInfo = extern struct {
    sType: u32 = 2,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    queueFamilyIndex: u32,
    queueCount: u32 = 1,
    pQueuePriorities: [*]const f32,
};

pub const VkDeviceCreateInfo = extern struct {
    sType: u32 = 3,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    queueCreateInfoCount: u32,
    pQueueCreateInfos: [*]const VkDeviceQueueCreateInfo,
    enabledLayerCount: u32 = 0,
    ppEnabledLayerNames: ?[*]const [*:0]const u8 = null,
    enabledExtensionCount: u32 = 0,
    ppEnabledExtensionNames: ?[*]const [*:0]const u8 = null,
    pEnabledFeatures: ?*const anyopaque = null,
};

pub const VkPhysicalDeviceProperties = extern struct {
    apiVersion: u32 = 0,
    driverVersion: u32 = 0,
    vendorID: u32 = 0,
    deviceID: u32 = 0,
    deviceType: u32 = 0,
    deviceName: [256]u8 = @splat(0),
    pipelineCacheUUID: [16]u8 = @splat(0),
    limits_and_sparse_tail: [640]u8 align(8) = @splat(0),
};

pub const VkQueueFamilyProperties = extern struct {
    queueFlags: u32 = 0,
    queueCount: u32 = 0,
    timestampValidBits: u32 = 0,
    minImageTransferGranularity: [3]u32 = @splat(0),
};

pub const VkMemoryType = extern struct {
    propertyFlags: u32 = 0,
    heapIndex: u32 = 0,
};

pub const VkMemoryHeap = extern struct {
    size: u64 = 0,
    flags: u32 = 0,
};

pub const VkPhysicalDeviceMemoryProperties = extern struct {
    memoryTypeCount: u32 = 0,
    memoryTypes: [32]VkMemoryType = @splat(.{}),
    memoryHeapCount: u32 = 0,
    memoryHeaps: [16]VkMemoryHeap = @splat(.{}),
};

pub const VkBufferCreateInfo = extern struct {
    sType: u32 = 12,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    size: u64,
    usage: u32,
    sharingMode: u32 = 0,
    queueFamilyIndexCount: u32 = 0,
    pQueueFamilyIndices: ?[*]const u32 = null,
};

pub const VkMemoryRequirements = extern struct {
    size: u64 = 0,
    alignment: u64 = 0,
    memoryTypeBits: u32 = 0,
};

pub const VkMemoryAllocateInfo = extern struct {
    sType: u32 = 5,
    pNext: ?*const anyopaque = null,
    allocationSize: u64,
    memoryTypeIndex: u32,
};

pub const VkShaderModuleCreateInfo = extern struct {
    sType: u32 = 16,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    codeSize: usize,
    pCode: [*]const u32,
};

pub const VkDescriptorSetLayoutBinding = extern struct {
    binding: u32,
    descriptorType: u32,
    descriptorCount: u32 = 1,
    stageFlags: u32 = VK_SHADER_STAGE_COMPUTE_BIT,
    pImmutableSamplers: ?*const anyopaque = null,
};

pub const VkDescriptorSetLayoutCreateInfo = extern struct {
    sType: u32 = 32,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    bindingCount: u32,
    pBindings: ?[*]const VkDescriptorSetLayoutBinding,
};

pub const VkPipelineLayoutCreateInfo = extern struct {
    sType: u32 = 30,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    setLayoutCount: u32,
    pSetLayouts: ?[*]const VkDescriptorSetLayout,
    pushConstantRangeCount: u32 = 0,
    pPushConstantRanges: ?*const anyopaque = null,
};

pub const VkPipelineShaderStageCreateInfo = extern struct {
    sType: u32 = 18,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    stage: u32 = VK_SHADER_STAGE_COMPUTE_BIT,
    module: VkShaderModule,
    pName: [*:0]const u8,
    pSpecializationInfo: ?*const anyopaque = null,
};

pub const VkComputePipelineCreateInfo = extern struct {
    sType: u32 = 29,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    stage: VkPipelineShaderStageCreateInfo,
    layout: VkPipelineLayout,
    basePipelineHandle: VkPipeline = 0,
    basePipelineIndex: i32 = -1,
};

pub const VkDescriptorPoolSize = extern struct {
    type: u32,
    descriptorCount: u32,
};

pub const VkDescriptorPoolCreateInfo = extern struct {
    sType: u32 = 33,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    maxSets: u32,
    poolSizeCount: u32,
    pPoolSizes: [*]const VkDescriptorPoolSize,
};

pub const VkDescriptorSetAllocateInfo = extern struct {
    sType: u32 = 34,
    pNext: ?*const anyopaque = null,
    descriptorPool: VkDescriptorPool,
    descriptorSetCount: u32,
    pSetLayouts: [*]const VkDescriptorSetLayout,
};

pub const VkDescriptorBufferInfo = extern struct {
    buffer: VkBuffer,
    offset: u64 = 0,
    range: u64,
};

pub const VkWriteDescriptorSet = extern struct {
    sType: u32 = 35,
    pNext: ?*const anyopaque = null,
    dstSet: VkDescriptorSet,
    dstBinding: u32,
    dstArrayElement: u32 = 0,
    descriptorCount: u32 = 1,
    descriptorType: u32,
    pImageInfo: ?*const anyopaque = null,
    pBufferInfo: ?[*]const VkDescriptorBufferInfo,
    pTexelBufferView: ?*const anyopaque = null,
};

pub const VkCommandPoolCreateInfo = extern struct {
    sType: u32 = 39,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    queueFamilyIndex: u32,
};

pub const VkCommandBufferAllocateInfo = extern struct {
    sType: u32 = 40,
    pNext: ?*const anyopaque = null,
    commandPool: VkCommandPool,
    level: u32 = 0,
    commandBufferCount: u32 = 1,
};

pub const VkCommandBufferBeginInfo = extern struct {
    sType: u32 = 42,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0x0000_0001,
    pInheritanceInfo: ?*const anyopaque = null,
};

pub const VkSubmitInfo = extern struct {
    sType: u32 = 4,
    pNext: ?*const anyopaque = null,
    waitSemaphoreCount: u32 = 0,
    pWaitSemaphores: ?*const u64 = null,
    pWaitDstStageMask: ?*const u32 = null,
    commandBufferCount: u32 = 1,
    pCommandBuffers: [*]const VkCommandBuffer,
    signalSemaphoreCount: u32 = 0,
    pSignalSemaphores: ?*const u64 = null,
};

pub const VkFenceCreateInfo = extern struct {
    sType: u32 = 8,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
};

pub const VkExtensionProperties = extern struct {
    extensionName: [256]u8 = @splat(0),
    specVersion: u32 = 0,
};

pub const VkExternalMemoryBufferCreateInfo = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_BUFFER_CREATE_INFO,
    pNext: ?*const anyopaque = null,
    handleTypes: u32 = VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT,
};

pub const VkImportMemoryHostPointerInfoEXT = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT,
    pNext: ?*const anyopaque = null,
    handleType: u32 = VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT,
    pHostPointer: ?*anyopaque = null,
};

pub const VkMemoryHostPointerPropertiesEXT = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_MEMORY_HOST_POINTER_PROPERTIES_EXT,
    pNext: ?*anyopaque = null,
    memoryTypeBits: u32 = 0,
};

pub const VkPhysicalDeviceExternalMemoryHostPropertiesEXT = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_MEMORY_HOST_PROPERTIES_EXT,
    pNext: ?*anyopaque = null,
    minImportedHostPointerAlignment: u64 = 0,
};

pub const VkPhysicalDeviceProperties2 = extern struct {
    sType: u32 = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2,
    pNext: ?*anyopaque = null,
    properties: VkPhysicalDeviceProperties = .{},
};

pub const VkOffset2D = extern struct { x: i32 = 0, y: i32 = 0 };
pub const VkOffset3D = extern struct { x: i32 = 0, y: i32 = 0, z: i32 = 0 };
pub const VkExtent2D = extern struct { width: u32 = 0, height: u32 = 0 };
pub const VkExtent3D = extern struct { width: u32 = 0, height: u32 = 0, depth: u32 = 1 };
pub const VkRect2D = extern struct { offset: VkOffset2D = .{}, extent: VkExtent2D = .{} };
pub const VkViewport = extern struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    width: f32 = 0.0,
    height: f32 = 0.0,
    minDepth: f32 = 0.0,
    maxDepth: f32 = 1.0,
};

pub const VkComponentMapping = extern struct { r: u32 = 0, g: u32 = 0, b: u32 = 0, a: u32 = 0 };

pub const VkImageSubresourceRange = extern struct {
    aspectMask: u32 = VK_IMAGE_ASPECT_COLOR_BIT,
    baseMipLevel: u32 = 0,
    levelCount: u32 = 1,
    baseArrayLayer: u32 = 0,
    layerCount: u32 = 1,
};

pub const VkImageSubresourceLayers = extern struct {
    aspectMask: u32 = VK_IMAGE_ASPECT_COLOR_BIT,
    mipLevel: u32 = 0,
    baseArrayLayer: u32 = 0,
    layerCount: u32 = 1,
};

pub const VkImageCreateInfo = extern struct {
    sType: u32 = 14,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    imageType: u32 = VK_IMAGE_TYPE_2D,
    format: u32 = VK_FORMAT_R8G8B8A8_UNORM,
    extent: VkExtent3D,
    mipLevels: u32 = 1,
    arrayLayers: u32 = 1,
    samples: u32 = VK_SAMPLE_COUNT_1_BIT,
    tiling: u32 = VK_IMAGE_TILING_OPTIMAL,
    usage: u32,
    sharingMode: u32 = 0,
    queueFamilyIndexCount: u32 = 0,
    pQueueFamilyIndices: ?[*]const u32 = null,
    initialLayout: u32 = VK_IMAGE_LAYOUT_UNDEFINED,
};

pub const VkImageViewCreateInfo = extern struct {
    sType: u32 = 15,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    image: VkImage,
    viewType: u32 = VK_IMAGE_VIEW_TYPE_2D,
    format: u32 = VK_FORMAT_R8G8B8A8_UNORM,
    components: VkComponentMapping = .{},
    subresourceRange: VkImageSubresourceRange = .{},
};

pub const VkAttachmentDescription = extern struct {
    flags: u32 = 0,
    format: u32 = VK_FORMAT_R8G8B8A8_UNORM,
    samples: u32 = VK_SAMPLE_COUNT_1_BIT,
    loadOp: u32 = VK_ATTACHMENT_LOAD_OP_CLEAR,
    storeOp: u32 = VK_ATTACHMENT_STORE_OP_STORE,
    stencilLoadOp: u32 = VK_ATTACHMENT_LOAD_OP_DONT_CARE,
    stencilStoreOp: u32 = VK_ATTACHMENT_STORE_OP_DONT_CARE,
    initialLayout: u32 = VK_IMAGE_LAYOUT_UNDEFINED,
    finalLayout: u32 = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
};

pub const VkAttachmentReference = extern struct {
    attachment: u32 = 0,
    layout: u32 = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
};

pub const VkSubpassDescription = extern struct {
    flags: u32 = 0,
    pipelineBindPoint: u32 = VK_PIPELINE_BIND_POINT_GRAPHICS,
    inputAttachmentCount: u32 = 0,
    pInputAttachments: ?*const VkAttachmentReference = null,
    colorAttachmentCount: u32 = 1,
    pColorAttachments: ?[*]const VkAttachmentReference = null,
    pResolveAttachments: ?*const VkAttachmentReference = null,
    pDepthStencilAttachment: ?*const VkAttachmentReference = null,
    preserveAttachmentCount: u32 = 0,
    pPreserveAttachments: ?[*]const u32 = null,
};

pub const VkSubpassDependency = extern struct {
    srcSubpass: u32,
    dstSubpass: u32,
    srcStageMask: u32,
    dstStageMask: u32,
    srcAccessMask: u32,
    dstAccessMask: u32,
    dependencyFlags: u32 = 0,
};

pub const VkRenderPassCreateInfo = extern struct {
    sType: u32 = 38,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    attachmentCount: u32,
    pAttachments: [*]const VkAttachmentDescription,
    subpassCount: u32,
    pSubpasses: [*]const VkSubpassDescription,
    dependencyCount: u32 = 0,
    pDependencies: ?[*]const VkSubpassDependency = null,
};

pub const VkFramebufferCreateInfo = extern struct {
    sType: u32 = 37,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    renderPass: VkRenderPass,
    attachmentCount: u32,
    pAttachments: [*]const VkImageView,
    width: u32,
    height: u32,
    layers: u32 = 1,
};

pub const VkPipelineVertexInputStateCreateInfo = extern struct {
    sType: u32 = 19,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    vertexBindingDescriptionCount: u32 = 0,
    pVertexBindingDescriptions: ?*const anyopaque = null,
    vertexAttributeDescriptionCount: u32 = 0,
    pVertexAttributeDescriptions: ?*const anyopaque = null,
};

pub const VkPipelineInputAssemblyStateCreateInfo = extern struct {
    sType: u32 = 20,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    topology: u32 = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
    primitiveRestartEnable: u32 = 0,
};

pub const VkPipelineViewportStateCreateInfo = extern struct {
    sType: u32 = 22,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    viewportCount: u32 = 1,
    pViewports: ?[*]const VkViewport = null,
    scissorCount: u32 = 1,
    pScissors: ?[*]const VkRect2D = null,
};

pub const VkPipelineRasterizationStateCreateInfo = extern struct {
    sType: u32 = 23,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    depthClampEnable: u32 = 0,
    rasterizerDiscardEnable: u32 = 0,
    polygonMode: u32 = 0,
    cullMode: u32 = 0,
    frontFace: u32 = 0,
    depthBiasEnable: u32 = 0,
    depthBiasConstantFactor: f32 = 0.0,
    depthBiasClamp: f32 = 0.0,
    depthBiasSlopeFactor: f32 = 0.0,
    lineWidth: f32 = 1.0,
};

pub const VkPipelineMultisampleStateCreateInfo = extern struct {
    sType: u32 = 24,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    rasterizationSamples: u32 = VK_SAMPLE_COUNT_1_BIT,
    sampleShadingEnable: u32 = 0,
    minSampleShading: f32 = 1.0,
    pSampleMask: ?*const u32 = null,
    alphaToCoverageEnable: u32 = 0,
    alphaToOneEnable: u32 = 0,
};

pub const VkPipelineColorBlendAttachmentState = extern struct {
    blendEnable: u32 = 0,
    srcColorBlendFactor: u32 = 1,
    dstColorBlendFactor: u32 = 0,
    colorBlendOp: u32 = 0,
    srcAlphaBlendFactor: u32 = 1,
    dstAlphaBlendFactor: u32 = 0,
    alphaBlendOp: u32 = 0,
    colorWriteMask: u32 = 0x0000_000F,
};

pub const VkPipelineColorBlendStateCreateInfo = extern struct {
    sType: u32 = 26,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    logicOpEnable: u32 = 0,
    logicOp: u32 = 3,
    attachmentCount: u32 = 1,
    pAttachments: [*]const VkPipelineColorBlendAttachmentState,
    blendConstants: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 },
};

pub const VkPipelineDynamicStateCreateInfo = extern struct {
    sType: u32 = 27,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    dynamicStateCount: u32 = 0,
    pDynamicStates: ?[*]const u32 = null,
};

pub const VkGraphicsPipelineCreateInfo = extern struct {
    sType: u32 = 28,
    pNext: ?*const anyopaque = null,
    flags: u32 = 0,
    stageCount: u32,
    pStages: [*]const VkPipelineShaderStageCreateInfo,
    pVertexInputState: ?*const VkPipelineVertexInputStateCreateInfo,
    pInputAssemblyState: ?*const VkPipelineInputAssemblyStateCreateInfo,
    pTessellationState: ?*const anyopaque = null,
    pViewportState: ?*const VkPipelineViewportStateCreateInfo,
    pRasterizationState: ?*const VkPipelineRasterizationStateCreateInfo,
    pMultisampleState: ?*const VkPipelineMultisampleStateCreateInfo,
    pDepthStencilState: ?*const anyopaque = null,
    pColorBlendState: ?*const VkPipelineColorBlendStateCreateInfo,
    pDynamicState: ?*const VkPipelineDynamicStateCreateInfo,
    layout: VkPipelineLayout,
    renderPass: VkRenderPass,
    subpass: u32 = 0,
    basePipelineHandle: VkPipeline = 0,
    basePipelineIndex: i32 = -1,
};

pub const VkClearValue = extern union {
    color: extern union {
        float32: [4]f32,
        int32: [4]i32,
        uint32: [4]u32,
    },
    depthStencil: extern struct {
        depth: f32,
        stencil: u32,
    },
};

pub const VkRenderPassBeginInfo = extern struct {
    sType: u32 = 43,
    pNext: ?*const anyopaque = null,
    renderPass: VkRenderPass,
    framebuffer: VkFramebuffer,
    renderArea: VkRect2D,
    clearValueCount: u32,
    pClearValues: [*]const VkClearValue,
};

pub const VkBufferImageCopy = extern struct {
    bufferOffset: u64 = 0,
    bufferRowLength: u32 = 0,
    bufferImageHeight: u32 = 0,
    imageSubresource: VkImageSubresourceLayers = .{},
    imageOffset: VkOffset3D = .{},
    imageExtent: VkExtent3D,
};

pub const VkImageMemoryBarrier = extern struct {
    sType: u32 = 45,
    pNext: ?*const anyopaque = null,
    srcAccessMask: u32,
    dstAccessMask: u32,
    oldLayout: u32,
    newLayout: u32,
    srcQueueFamilyIndex: u32 = VK_QUEUE_FAMILY_IGNORED,
    dstQueueFamilyIndex: u32 = VK_QUEUE_FAMILY_IGNORED,
    image: VkImage,
    subresourceRange: VkImageSubresourceRange = .{},
};
