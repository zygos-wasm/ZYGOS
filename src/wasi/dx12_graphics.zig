//! dx12_graphics.zig — DirectX 12 Graphics RenderPipeline, Offscreen RGBA8 RenderPass, and Readback.

const std = @import("std");
const builtin = @import("builtin");
const dx12 = @import("dx12_compute.zig");
const vk_gfx = @import("vulkan_graphics.zig");

const ComObj = dx12.ComObj;
const GUID = dx12.GUID;
const comRelease = dx12.comRelease;

pub const IID_IDXGIFactory1 = GUID{ .Data1 = 0x770aae78, .Data2 = 0xf26f, .Data3 = 0x4dba, .Data4 = .{ 0xa8, 0x29, 0x25, 0x3c, 0x83, 0xd1, 0xb3, 0x87 } };
pub const IID_ID3D12DescriptorHeap = GUID{ .Data1 = 0x8efb471d, .Data2 = 0x616c, .Data3 = 0x4f49, .Data4 = .{ 0x90, 0xf7, 0x12, 0x7b, 0xb7, 0x63, 0xfa, 0x51 } };

const DXGI_FORMAT_UNKNOWN: u32 = 0;
const DXGI_FORMAT_R8G8B8A8_UNORM: u32 = 28;
const D3D12_RESOURCE_DIMENSION_BUFFER: u32 = 1;
const D3D12_RESOURCE_DIMENSION_TEXTURE2D: u32 = 3;
const D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET: u32 = 0x1;
const D3D12_RESOURCE_STATE_RENDER_TARGET: u32 = 0x4;
const D3D12_RESOURCE_STATE_COPY_DEST: u32 = 0x400;
const D3D12_RESOURCE_STATE_COPY_SOURCE: u32 = 0x800;
const D3D12_DESCRIPTOR_HEAP_TYPE_RTV: u32 = 2;
const D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE: u32 = 3;
const D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST: u32 = 4;

const DXGI_ADAPTER_DESC1 = extern struct {
    Description: [128]u16 = @splat(0),
    VendorId: u32 = 0,
    DeviceId: u32 = 0,
    SubSysId: u32 = 0,
    Revision: u32 = 0,
    DedicatedVideoMemory: usize = 0,
    DedicatedSystemMemory: usize = 0,
    SharedSystemMemory: usize = 0,
    AdapterLuid: extern struct { LowPart: u32 = 0, HighPart: i32 = 0 } = .{},
    Flags: u32 = 0,
};

const D3D12_DESCRIPTOR_HEAP_DESC = extern struct {
    Type: u32,
    NumDescriptors: u32,
    Flags: u32 = 0,
    NodeMask: u32 = 0,
};

const D3D12_CPU_DESCRIPTOR_HANDLE = extern struct {
    ptr: usize = 0,
};

const D3D12_CLEAR_VALUE = extern struct {
    Format: u32,
    Color: [4]f32,
};

const D3D12_VIEWPORT = extern struct {
    TopLeftX: f32 = 0.0,
    TopLeftY: f32 = 0.0,
    Width: f32,
    Height: f32,
    MinDepth: f32 = 0.0,
    MaxDepth: f32 = 1.0,
};

const D3D12_RECT = extern struct {
    left: i32 = 0,
    top: i32 = 0,
    right: i32,
    bottom: i32,
};

const D3D12_SUBRESOURCE_FOOTPRINT = extern struct {
    Format: u32,
    Width: u32,
    Height: u32,
    Depth: u32 = 1,
    RowPitch: u32,
};

const D3D12_PLACED_SUBRESOURCE_FOOTPRINT = extern struct {
    Offset: u64 = 0,
    Footprint: D3D12_SUBRESOURCE_FOOTPRINT,
};

const D3D12_TEXTURE_COPY_LOCATION = extern struct {
    pResource: *ComObj,
    Type: u32, // 0 = SUBRESOURCE_INDEX, 1 = PLACED_FOOTPRINT
    u: extern union {
        PlacedFootprint: D3D12_PLACED_SUBRESOURCE_FOOTPRINT,
        SubresourceIndex: u32,
    },
};

const D3D12_STREAM_OUTPUT_DESC = extern struct {
    pSODeclaration: ?*const anyopaque = null,
    NumEntries: u32 = 0,
    pBufferStrides: ?[*]const u32 = null,
    NumStrides: u32 = 0,
    RasterizedStream: u32 = 0,
};

const D3D12_RENDER_TARGET_BLEND_DESC = extern struct {
    BlendEnable: i32 = 0,
    LogicOpEnable: i32 = 0,
    SrcBlend: u32 = 2, // ONE
    DestBlend: u32 = 1, // ZERO
    BlendOp: u32 = 1, // ADD
    SrcBlendAlpha: u32 = 2, // ONE
    DestBlendAlpha: u32 = 1, // ZERO
    BlendOpAlpha: u32 = 1, // ADD
    LogicOp: u32 = 4, // NOOP
    RenderTargetWriteMask: u8 = 0x0F,
};

const D3D12_BLEND_DESC = extern struct {
    AlphaToCoverageEnable: i32 = 0,
    IndependentBlendEnable: i32 = 0,
    RenderTarget: [8]D3D12_RENDER_TARGET_BLEND_DESC = @splat(.{}),
};

const D3D12_RASTERIZER_DESC = extern struct {
    FillMode: u32 = 3, // SOLID
    CullMode: u32 = 1, // NONE
    FrontCounterClockwise: i32 = 0,
    DepthBias: i32 = 0,
    DepthBiasClamp: f32 = 0.0,
    SlopeScaledDepthBias: f32 = 0.0,
    DepthClipEnable: i32 = 1,
    MultisampleEnable: i32 = 0,
    AntialiasedLineEnable: i32 = 0,
    ForcedSampleCount: u32 = 0,
    ConservativeRaster: u32 = 0,
};

const D3D12_DEPTH_STENCILOP_DESC = extern struct {
    StencilFailOp: u32 = 1,
    StencilDepthFailOp: u32 = 1,
    StencilPassOp: u32 = 1,
    StencilFunc: u32 = 8,
};

const D3D12_DEPTH_STENCIL_DESC = extern struct {
    DepthEnable: i32 = 0,
    DepthWriteMask: u32 = 0,
    DepthFunc: u32 = 8,
    StencilEnable: i32 = 0,
    StencilReadMask: u8 = 0xFF,
    StencilWriteMask: u8 = 0xFF,
    FrontFace: D3D12_DEPTH_STENCILOP_DESC = .{},
    BackFace: D3D12_DEPTH_STENCILOP_DESC = .{},
};

const D3D12_INPUT_LAYOUT_DESC = extern struct {
    pInputElementDescs: ?*const anyopaque = null,
    NumElements: u32 = 0,
};

const DXGI_SAMPLE_DESC = extern struct {
    Count: u32 = 1,
    Quality: u32 = 0,
};

const D3D12_GRAPHICS_PIPELINE_STATE_DESC = extern struct {
    pRootSignature: ?*ComObj,
    VS: dx12.D3D12_SHADER_BYTECODE,
    PS: dx12.D3D12_SHADER_BYTECODE,
    DS: dx12.D3D12_SHADER_BYTECODE = .{},
    HS: dx12.D3D12_SHADER_BYTECODE = .{},
    GS: dx12.D3D12_SHADER_BYTECODE = .{},
    StreamOutput: D3D12_STREAM_OUTPUT_DESC = .{},
    BlendState: D3D12_BLEND_DESC = .{},
    SampleMask: u32 = 0xFFFF_FFFF,
    RasterizerState: D3D12_RASTERIZER_DESC = .{},
    DepthStencilState: D3D12_DEPTH_STENCIL_DESC = .{},
    InputLayout: D3D12_INPUT_LAYOUT_DESC = .{},
    IBStripCutValue: u32 = 0,
    PrimitiveTopologyType: u32 = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE,
    NumRenderTargets: u32 = 1,
    RTVFormats: [8]u32 = .{ DXGI_FORMAT_R8G8B8A8_UNORM, 0, 0, 0, 0, 0, 0, 0 },
    DSVFormat: u32 = DXGI_FORMAT_UNKNOWN,
    SampleDesc: DXGI_SAMPLE_DESC = .{},
    NodeMask: u32 = 0,
    CachedPSO: dx12.D3D12_CACHED_PIPELINE_STATE = .{},
    Flags: u32 = 0,
};

const SelectedAdapter = struct {
    adapter: ?*ComObj = null,
    info: dx12.DeviceInfo = .{},
};

fn selectHardwareAdapter(h_dxgi: ?*anyopaque) SelectedAdapter {
    var out = SelectedAdapter{};
    const label_fallback = "DirectX 12 Hardware GPU";
    out.info.available = true;
    out.info.device_type = 2;
    out.info.name_len = label_fallback.len;
    @memcpy(out.info.name_buf[0..label_fallback.len], label_fallback);

    const dxgi_mod = h_dxgi orelse return out;
    const kernel32 = struct {
        pub extern "kernel32" fn GetProcAddress(hModule: *anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    };
    const CreateDXGIFactory1Fn = *const fn (*const GUID, *?*ComObj) callconv(.winapi) i32;
    const create_factory: CreateDXGIFactory1Fn = @ptrCast(@alignCast(kernel32.GetProcAddress(dxgi_mod, "CreateDXGIFactory1") orelse return out));

    var factory_opt: ?*ComObj = null;
    if (create_factory(&IID_IDXGIFactory1, &factory_opt) < 0 or factory_opt == null) return out;
    const factory = factory_opt.?;
    defer comRelease(factory);

    const EnumAdapters1Fn = *const fn (*ComObj, u32, *?*ComObj) callconv(.winapi) i32;
    const GetDesc1Fn = *const fn (*ComObj, *DXGI_ADAPTER_DESC1) callconv(.winapi) i32;
    const enum_fn: EnumAdapters1Fn = @ptrCast(@alignCast(factory.vtbl[12]));

    var best_vram: usize = 0;
    var best_is_hw = false;
    var idx: u32 = 0;
    while (idx < 16) : (idx += 1) {
        var adp_opt: ?*ComObj = null;
        if (enum_fn(factory, idx, &adp_opt) < 0 or adp_opt == null) break;
        const adp = adp_opt.?;

        var desc: DXGI_ADAPTER_DESC1 = .{};
        const get_desc1: GetDesc1Fn = @ptrCast(@alignCast(adp.vtbl[10]));
        if (get_desc1(adp, &desc) < 0) {
            comRelease(adp);
            continue;
        }
        const is_sw = (desc.Flags & 2) != 0;
        const is_better = if (out.adapter == null)
            true
        else if (!is_sw and !best_is_hw)
            true
        else
            (!is_sw and best_is_hw and desc.DedicatedVideoMemory > best_vram);

        if (is_better) {
            comRelease(out.adapter);
            out.adapter = adp;
            best_vram = desc.DedicatedVideoMemory;
            best_is_hw = !is_sw;
            out.info.vendor_id = desc.VendorId;
            out.info.device_id = desc.DeviceId;
            out.info.device_type = if (is_sw) 4 else 2;

            var utf16_len: usize = 0;
            while (utf16_len < desc.Description.len and desc.Description[utf16_len] != 0) : (utf16_len += 1) {}
            if (utf16_len > 0) {
                var utf8_buf: [256]u8 = @splat(0);
                if (std.unicode.utf16LeToUtf8(&utf8_buf, desc.Description[0..utf16_len])) |n| {
                    const copy_len = @min(n, out.info.name_buf.len);
                    out.info.name_len = copy_len;
                    @memcpy(out.info.name_buf[0..copy_len], utf8_buf[0..copy_len]);
                } else |_| {}
            }
        } else {
            comRelease(adp);
        }
    }
    return out;
}

/// Emits HLSL vertex shader source matching the parsed WGSL vertex positions.
pub fn emitVertexHlsl(
    allocator: std.mem.Allocator,
    entry_name: []const u8,
    positions: []const [4]f32,
) ![]u8 {
    if (positions.len == 0 or positions.len > 6) return error.InvalidGraphicsShader;
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    try out.print(allocator, "float4 {s}(uint idx : SV_VertexID) : SV_POSITION {{\n", .{entry_name});
    try out.print(allocator, "    static const float4 pos[{d}] = {{\n", .{positions.len});
    for (positions, 0..) |p, i| {
        const comma: []const u8 = if (i + 1 < positions.len) "," else "";
        try out.print(allocator, "        float4({d:.8}, {d:.8}, {d:.8}, {d:.8}){s}\n", .{ p[0], p[1], p[2], p[3], comma });
    }
    try out.appendSlice(allocator, "    };\n");
    try out.print(allocator, "    return pos[idx % {d}u];\n}}\n", .{positions.len});
    return out.toOwnedSlice(allocator);
}

/// Emits HLSL pixel shader source matching the parsed WGSL fragment color.
pub fn emitPixelHlsl(
    allocator: std.mem.Allocator,
    entry_name: []const u8,
    color: [4]f32,
) ![]u8 {
    return try std.fmt.allocPrint(
        allocator,
        "float4 {s}() : SV_TARGET {{\n    return float4({d:.8}, {d:.8}, {d:.8}, {d:.8});\n}}\n",
        .{ entry_name, color[0], color[1], color[2], color[3] },
    );
}

fn compileHlslShader(
    d3d_compile: *const fn (*const anyopaque, usize, ?[*:0]const u8, ?*const anyopaque, ?*const anyopaque, [*:0]const u8, [*:0]const u8, u32, u32, *?*ComObj, *?*ComObj) callconv(.winapi) i32,
    source: []const u8,
    entry_name: []const u8,
    target_profile: [*:0]const u8,
) !*ComObj {
    if (entry_name.len == 0 or entry_name.len >= 256) return error.InvalidShaderEntryPoint;
    var entry_buf: [256]u8 = @splat(0);
    @memcpy(entry_buf[0..entry_name.len], entry_name);
    const entry_z: [*:0]const u8 = @ptrCast(&entry_buf);

    var blob_opt: ?*ComObj = null;
    var err_opt: ?*ComObj = null;
    defer comRelease(err_opt);

    if (d3d_compile(source.ptr, source.len, "zygos_gfx.hlsl", null, null, entry_z, target_profile, 0, 0, &blob_opt, &err_opt) < 0 or blob_opt == null) {
        return error.Dx12ShaderRejected;
    }
    return blob_opt.?;
}

/// Executes a full DirectX 12 graphics render pass on Windows physical GPU hardware
/// and reads back the RGBA8 framebuffer pixels.
pub fn renderPassDx12(
    allocator: std.mem.Allocator,
    tex: *vk_gfx.TextureResource,
    clear_color: [4]f32,
    draws: []const vk_gfx.DrawCommand,
    pipelines: *const std.AutoHashMap(u32, vk_gfx.RenderPipelineResource),
    shaders: *const std.AutoHashMap(u32, vk_gfx.GraphicsShaderData),
) !dx12.DeviceInfo {
    if (comptime builtin.os.tag != .windows) return error.Dx12Unavailable;
    if (tex.width == 0 or tex.height == 0) return error.InvalidArgument;

    const kernel32 = struct {
        pub extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
        pub extern "kernel32" fn FreeLibrary(hLibModule: *anyopaque) callconv(.winapi) i32;
        pub extern "kernel32" fn GetProcAddress(hModule: *anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
        pub extern "kernel32" fn CreateEventA(lpEventAttributes: ?*anyopaque, bManualReset: i32, bInitialState: i32, lpName: ?[*:0]const u8) callconv(.winapi) ?*anyopaque;
        pub extern "kernel32" fn WaitForSingleObject(hHandle: *anyopaque, dwMilliseconds: u32) callconv(.winapi) u32;
        pub extern "kernel32" fn CloseHandle(hObject: *anyopaque) callconv(.winapi) i32;
    };

    const h_d3d12 = kernel32.LoadLibraryA("d3d12.dll") orelse return error.Dx12Unavailable;
    defer _ = kernel32.FreeLibrary(h_d3d12);
    const h_d3dc = kernel32.LoadLibraryA("d3dcompiler_47.dll") orelse return error.Dx12Unavailable;
    defer _ = kernel32.FreeLibrary(h_d3dc);
    const h_dxgi = kernel32.LoadLibraryA("dxgi.dll");
    defer if (h_dxgi) |h| {
        _ = kernel32.FreeLibrary(h);
    };

    const D3D12CreateDeviceFn = *const fn (?*anyopaque, u32, *const GUID, *?*ComObj) callconv(.winapi) i32;
    const D3D12SerializeRootSignatureFn = *const fn (*const dx12.D3D12_ROOT_SIGNATURE_DESC, u32, *?*ComObj, *?*ComObj) callconv(.winapi) i32;
    const D3DCompileFn = *const fn (*const anyopaque, usize, ?[*:0]const u8, ?*const anyopaque, ?*const anyopaque, [*:0]const u8, [*:0]const u8, u32, u32, *?*ComObj, *?*ComObj) callconv(.winapi) i32;

    const create_dev: D3D12CreateDeviceFn = @ptrCast(@alignCast(kernel32.GetProcAddress(h_d3d12, "D3D12CreateDevice") orelse return error.Dx12Unavailable));
    const ser_rs: D3D12SerializeRootSignatureFn = @ptrCast(@alignCast(kernel32.GetProcAddress(h_d3d12, "D3D12SerializeRootSignature") orelse return error.Dx12Unavailable));
    const d3d_compile: D3DCompileFn = @ptrCast(@alignCast(kernel32.GetProcAddress(h_d3dc, "D3DCompile") orelse return error.Dx12Unavailable));

    const selected = selectHardwareAdapter(h_dxgi);
    defer comRelease(selected.adapter);

    var dev_opt: ?*ComObj = null;
    if (create_dev(selected.adapter, 0xb000, &dx12.IID_ID3D12Device, &dev_opt) < 0 or dev_opt == null) {
        return error.Dx12Unavailable;
    }
    const dev = dev_opt.?;
    defer comRelease(dev);

    const CreateCmdQFn = *const fn (*ComObj, *const dx12.D3D12_COMMAND_QUEUE_DESC, *const GUID, *?*ComObj) callconv(.winapi) i32;
    const q_desc = dx12.D3D12_COMMAND_QUEUE_DESC{};
    var queue_opt: ?*ComObj = null;
    if (@as(CreateCmdQFn, @ptrCast(@alignCast(dev.vtbl[8])))(dev, &q_desc, &dx12.IID_ID3D12CommandQueue, &queue_opt) < 0 or queue_opt == null) {
        return error.Dx12DispatchFailed;
    }
    const queue = queue_opt.?;
    defer comRelease(queue);

    const CreateCmdAllocFn = *const fn (*ComObj, u32, *const GUID, *?*ComObj) callconv(.winapi) i32;
    var ca_opt: ?*ComObj = null;
    if (@as(CreateCmdAllocFn, @ptrCast(@alignCast(dev.vtbl[9])))(dev, 0, &dx12.IID_ID3D12CommandAllocator, &ca_opt) < 0 or ca_opt == null) {
        return error.Dx12DispatchFailed;
    }
    const ca = ca_opt.?;
    defer comRelease(ca);

    const rs_desc = dx12.D3D12_ROOT_SIGNATURE_DESC{ .NumParameters = 0, .pParameters = null };
    var rs_blob_opt: ?*ComObj = null;
    var rs_err_opt: ?*ComObj = null;
    defer comRelease(rs_blob_opt);
    defer comRelease(rs_err_opt);
    if (ser_rs(&rs_desc, 1, &rs_blob_opt, &rs_err_opt) < 0 or rs_blob_opt == null) {
        return error.Dx12PipelineCreationFailed;
    }
    const rs_blob = rs_blob_opt.?;
    const blobPtrFn: *const fn (*ComObj) callconv(.winapi) *const anyopaque = @ptrCast(@alignCast(rs_blob.vtbl[3]));
    const blobSizeFn: *const fn (*ComObj) callconv(.winapi) usize = @ptrCast(@alignCast(rs_blob.vtbl[4]));

    const CreateRootSigFn = *const fn (*ComObj, u32, *const anyopaque, usize, *const GUID, *?*ComObj) callconv(.winapi) i32;
    var rs_opt: ?*ComObj = null;
    if (@as(CreateRootSigFn, @ptrCast(@alignCast(dev.vtbl[16])))(dev, 0, blobPtrFn(rs_blob), blobSizeFn(rs_blob), &dx12.IID_ID3D12RootSignature, &rs_opt) < 0 or rs_opt == null) {
        return error.Dx12PipelineCreationFailed;
    }
    const rs = rs_opt.?;
    defer comRelease(rs);

    var built_pipes = std.AutoHashMap(u32, *ComObj).init(allocator);
    defer {
        var it = built_pipes.valueIterator();
        while (it.next()) |p| comRelease(p.*);
        built_pipes.deinit();
    }

    const CreateGraphicsPsoFn = *const fn (*ComObj, *const D3D12_GRAPHICS_PIPELINE_STATE_DESC, *const GUID, *?*ComObj) callconv(.winapi) i32;
    const create_gpso: CreateGraphicsPsoFn = @ptrCast(@alignCast(dev.vtbl[10]));

    for (draws) |d| {
        if (built_pipes.contains(d.pipeline_id)) continue;
        const pipe = pipelines.get(d.pipeline_id) orelse return error.PipelineNotFound;
        const vs = shaders.get(pipe.vertex_shader_id) orelse return error.ShaderNotFound;
        const fs = shaders.get(pipe.fragment_shader_id) orelse return error.ShaderNotFound;

        const vs_hlsl = try emitVertexHlsl(allocator, pipe.vertex_entry_point, vs.vertex_positions[0..vs.vertex_count]);
        defer allocator.free(vs_hlsl);
        const ps_hlsl = try emitPixelHlsl(allocator, pipe.fragment_entry_point, fs.fragment_color);
        defer allocator.free(ps_hlsl);

        const vs_blob = try compileHlslShader(d3d_compile, vs_hlsl, pipe.vertex_entry_point, "vs_5_0");
        defer comRelease(vs_blob);
        const ps_blob = try compileHlslShader(d3d_compile, ps_hlsl, pipe.fragment_entry_point, "ps_5_0");
        defer comRelease(ps_blob);

        const pso_desc = D3D12_GRAPHICS_PIPELINE_STATE_DESC{
            .pRootSignature = rs,
            .VS = .{ .pShaderBytecode = blobPtrFn(vs_blob), .BytecodeLength = blobSizeFn(vs_blob) },
            .PS = .{ .pShaderBytecode = blobPtrFn(ps_blob), .BytecodeLength = blobSizeFn(ps_blob) },
        };
        var pso_opt: ?*ComObj = null;
        if (create_gpso(dev, &pso_desc, &dx12.IID_ID3D12PipelineState, &pso_opt) < 0 or pso_opt == null) {
            return error.Dx12PipelineCreationFailed;
        }
        errdefer comRelease(pso_opt.?);
        try built_pipes.put(d.pipeline_id, pso_opt.?);
    }

    const CreateCommittedResourceFn = *const fn (*ComObj, *const dx12.D3D12_HEAP_PROPERTIES, u32, *const dx12.D3D12_RESOURCE_DESC, u32, ?*const D3D12_CLEAR_VALUE, *const GUID, *?*ComObj) callconv(.winapi) i32;
    const create_res: CreateCommittedResourceFn = @ptrCast(@alignCast(dev.vtbl[27]));

    const rt_heap = dx12.D3D12_HEAP_PROPERTIES{ .Type = 1 }; // DEFAULT
    const rt_desc = dx12.D3D12_RESOURCE_DESC{
        .Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D,
        .Width = tex.width,
        .Height = tex.height,
        .DepthOrArraySize = 1,
        .MipLevels = 1,
        .Format = DXGI_FORMAT_R8G8B8A8_UNORM,
        .Layout = 0, // UNKNOWN
        .Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET,
    };
    const opt_clear = D3D12_CLEAR_VALUE{ .Format = DXGI_FORMAT_R8G8B8A8_UNORM, .Color = clear_color };
    var rt_tex_opt: ?*ComObj = null;
    if (create_res(dev, &rt_heap, 0, &rt_desc, D3D12_RESOURCE_STATE_RENDER_TARGET, &opt_clear, &dx12.IID_ID3D12Resource, &rt_tex_opt) < 0 or rt_tex_opt == null) {
        return error.Dx12AllocationFailed;
    }
    const rt_tex = rt_tex_opt.?;
    defer comRelease(rt_tex);

    const CreateDescHeapFn = *const fn (*ComObj, *const D3D12_DESCRIPTOR_HEAP_DESC, *const GUID, *?*ComObj) callconv(.winapi) i32;
    const rtv_heap_desc = D3D12_DESCRIPTOR_HEAP_DESC{ .Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV, .NumDescriptors = 1 };
    var rtv_heap_opt: ?*ComObj = null;
    if (@as(CreateDescHeapFn, @ptrCast(@alignCast(dev.vtbl[14])))(dev, &rtv_heap_desc, &IID_ID3D12DescriptorHeap, &rtv_heap_opt) < 0 or rtv_heap_opt == null) {
        return error.Dx12AllocationFailed;
    }
    const rtv_heap = rtv_heap_opt.?;
    defer comRelease(rtv_heap);

    const GetCpuStartFn = *const fn (*ComObj, *D3D12_CPU_DESCRIPTOR_HANDLE) callconv(.winapi) *D3D12_CPU_DESCRIPTOR_HANDLE;
    var rtv_handle: D3D12_CPU_DESCRIPTOR_HANDLE = .{};
    _ = @as(GetCpuStartFn, @ptrCast(@alignCast(rtv_heap.vtbl[9])))(rtv_heap, &rtv_handle);

    const CreateRtvFn = *const fn (*ComObj, ?*ComObj, ?*const anyopaque, usize) callconv(.winapi) void;
    @as(CreateRtvFn, @ptrCast(@alignCast(dev.vtbl[20])))(dev, rt_tex, null, rtv_handle.ptr);

    const row_pitch: u32 = ((tex.width * 4) + 255) & ~@as(u32, 255);
    const readback_bytes: u64 = @as(u64, row_pitch) * @as(u64, tex.height);
    const rb_heap = dx12.D3D12_HEAP_PROPERTIES{ .Type = 3 }; // READBACK
    const rb_desc = dx12.D3D12_RESOURCE_DESC{
        .Dimension = D3D12_RESOURCE_DIMENSION_BUFFER,
        .Width = readback_bytes,
        .Height = 1,
        .Format = DXGI_FORMAT_UNKNOWN,
        .Layout = 1, // ROW_MAJOR
        .Flags = 0,
    };
    var rb_buf_opt: ?*ComObj = null;
    if (create_res(dev, &rb_heap, 0, &rb_desc, D3D12_RESOURCE_STATE_COPY_DEST, null, &dx12.IID_ID3D12Resource, &rb_buf_opt) < 0 or rb_buf_opt == null) {
        return error.Dx12AllocationFailed;
    }
    const rb_buf = rb_buf_opt.?;
    defer comRelease(rb_buf);

    const CreateCmdListFn = *const fn (*ComObj, u32, u32, *ComObj, ?*ComObj, *const GUID, *?*ComObj) callconv(.winapi) i32;
    var cl_opt: ?*ComObj = null;
    if (@as(CreateCmdListFn, @ptrCast(@alignCast(dev.vtbl[12])))(dev, 0, 0, ca, null, &dx12.IID_ID3D12GraphicsCommandList, &cl_opt) < 0 or cl_opt == null) {
        return error.Dx12DispatchFailed;
    }
    const cl = cl_opt.?;
    defer comRelease(cl);

    const vp = [_]D3D12_VIEWPORT{.{ .Width = @floatFromInt(tex.width), .Height = @floatFromInt(tex.height) }};
    const sc = [_]D3D12_RECT{.{ .right = @intCast(tex.width), .bottom = @intCast(tex.height) }};

    @as(*const fn (*ComObj, u32, [*]const D3D12_VIEWPORT) callconv(.winapi) void, @ptrCast(@alignCast(cl.vtbl[21])))(cl, 1, &vp);
    @as(*const fn (*ComObj, u32, [*]const D3D12_RECT) callconv(.winapi) void, @ptrCast(@alignCast(cl.vtbl[22])))(cl, 1, &sc);
    @as(*const fn (*ComObj, u32, ?[*]const D3D12_CPU_DESCRIPTOR_HANDLE, i32, ?*const D3D12_CPU_DESCRIPTOR_HANDLE) callconv(.winapi) void, @ptrCast(@alignCast(cl.vtbl[46])))(cl, 1, @ptrCast(&rtv_handle), 0, null);
    @as(*const fn (*ComObj, usize, *const [4]f32, u32, ?*const D3D12_RECT) callconv(.winapi) void, @ptrCast(@alignCast(cl.vtbl[48])))(cl, rtv_handle.ptr, &clear_color, 0, null);
    @as(*const fn (*ComObj, *ComObj) callconv(.winapi) void, @ptrCast(@alignCast(cl.vtbl[30])))(cl, rs);
    @as(*const fn (*ComObj, u32) callconv(.winapi) void, @ptrCast(@alignCast(cl.vtbl[20])))(cl, D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);

    const SetPsoFn = *const fn (*ComObj, *ComObj) callconv(.winapi) void;
    const DrawInstancedFn = *const fn (*ComObj, u32, u32, u32, u32) callconv(.winapi) void;
    const set_pso: SetPsoFn = @ptrCast(@alignCast(cl.vtbl[25]));
    const draw_instanced: DrawInstancedFn = @ptrCast(@alignCast(cl.vtbl[12]));
    for (draws) |d| {
        const pso = built_pipes.get(d.pipeline_id) orelse return error.PipelineNotFound;
        set_pso(cl, pso);
        draw_instanced(cl, d.vertex_count, d.instance_count, d.first_vertex, d.first_instance);
    }

    const barrier = [_]dx12.D3D12_RESOURCE_BARRIER{.{
        .pResource = rt_tex,
        .StateBefore = D3D12_RESOURCE_STATE_RENDER_TARGET,
        .StateAfter = D3D12_RESOURCE_STATE_COPY_SOURCE,
    }};
    @as(*const fn (*ComObj, u32, [*]const dx12.D3D12_RESOURCE_BARRIER) callconv(.winapi) void, @ptrCast(@alignCast(cl.vtbl[26])))(cl, 1, &barrier);

    const src_loc = D3D12_TEXTURE_COPY_LOCATION{
        .pResource = rt_tex,
        .Type = 0, // SUBRESOURCE_INDEX
        .u = .{ .SubresourceIndex = 0 },
    };
    const dst_loc = D3D12_TEXTURE_COPY_LOCATION{
        .pResource = rb_buf,
        .Type = 1, // PLACED_FOOTPRINT
        .u = .{ .PlacedFootprint = .{
            .Offset = 0,
            .Footprint = .{
                .Format = DXGI_FORMAT_R8G8B8A8_UNORM,
                .Width = tex.width,
                .Height = tex.height,
                .Depth = 1,
                .RowPitch = row_pitch,
            },
        } },
    };
    @as(*const fn (*ComObj, *const D3D12_TEXTURE_COPY_LOCATION, u32, u32, u32, *const D3D12_TEXTURE_COPY_LOCATION, ?*const anyopaque) callconv(.winapi) void, @ptrCast(@alignCast(cl.vtbl[16])))(cl, &dst_loc, 0, 0, 0, &src_loc, null);

    if (@as(*const fn (*ComObj) callconv(.winapi) i32, @ptrCast(@alignCast(cl.vtbl[9])))(cl) < 0) {
        return error.Dx12DispatchFailed;
    }

    var fence_opt: ?*ComObj = null;
    if (@as(*const fn (*ComObj, u64, u32, *const GUID, *?*ComObj) callconv(.winapi) i32, @ptrCast(@alignCast(dev.vtbl[36])))(dev, 0, 0, &dx12.IID_ID3D12Fence, &fence_opt) < 0 or fence_opt == null) {
        return error.Dx12DispatchFailed;
    }
    const fence = fence_opt.?;
    defer comRelease(fence);

    const lists = [_]*ComObj{cl};
    @as(*const fn (*ComObj, u32, [*]const *ComObj) callconv(.winapi) void, @ptrCast(@alignCast(queue.vtbl[10])))(queue, 1, &lists);
    if (@as(*const fn (*ComObj, *ComObj, u64) callconv(.winapi) i32, @ptrCast(@alignCast(queue.vtbl[14])))(queue, fence, 1) < 0) {
        return error.Dx12DispatchFailed;
    }

    if (@as(*const fn (*ComObj) callconv(.winapi) u64, @ptrCast(@alignCast(fence.vtbl[8])))(fence) < 1) {
        const ev = kernel32.CreateEventA(null, 0, 0, null) orelse return error.Dx12DispatchFailed;
        defer _ = kernel32.CloseHandle(ev);
        if (@as(*const fn (*ComObj, u64, *anyopaque) callconv(.winapi) i32, @ptrCast(@alignCast(fence.vtbl[9])))(fence, 1, ev) < 0) {
            return error.Dx12DispatchFailed;
        }
        _ = kernel32.WaitForSingleObject(ev, 5000);
    }

    var mapped_ptr: ?*anyopaque = null;
    if (@as(*const fn (*ComObj, u32, ?*const anyopaque, *?*anyopaque) callconv(.winapi) i32, @ptrCast(@alignCast(rb_buf.vtbl[8])))(rb_buf, 0, null, &mapped_ptr) < 0 or mapped_ptr == null) {
        return error.Dx12MapFailed;
    }
    defer @as(*const fn (*ComObj, u32, ?*const anyopaque) callconv(.winapi) void, @ptrCast(@alignCast(rb_buf.vtbl[9])))(rb_buf, 0, null);

    const src_bytes: [*]const u8 = @ptrCast(mapped_ptr.?);
    const dst_stride: usize = @as(usize, tex.width) * 4;
    var row: usize = 0;
    while (row < tex.height) : (row += 1) {
        const src_off = row * @as(usize, row_pitch);
        const dst_off = row * dst_stride;
        @memcpy(tex.pixels[dst_off .. dst_off + dst_stride], src_bytes[src_off .. src_off + dst_stride]);
    }

    return selected.info;
}
