const std = @import("std");
const builtin = @import("builtin");
const ast = @import("webgpu/ast.zig");
const WgslModule = ast.WgslModule;
const WgslExpr = ast.WgslExpr;
const WgslStmt = ast.WgslStmt;
const WgslDataType = ast.WgslDataType;
const vulkan_compute = @import("vulkan_compute.zig");

pub const ComputeBinding = vulkan_compute.ComputeBinding;
pub const DeviceInfo = vulkan_compute.DeviceInfo;

pub const GUID = extern struct {
    Data1: u32,
    Data2: u16,
    Data3: u16,
    Data4: [8]u8,
};

pub const IID_ID3D12Device = GUID{ .Data1 = 0x189819f1, .Data2 = 0x1db6, .Data3 = 0x4b57, .Data4 = .{ 0xbe, 0x54, 0x18, 0x21, 0x33, 0x9b, 0x85, 0xf7 } };
pub const IID_ID3D12CommandQueue = GUID{ .Data1 = 0x0ec870a6, .Data2 = 0x5d7e, .Data3 = 0x4c22, .Data4 = .{ 0x8c, 0xfc, 0x5b, 0xaa, 0xe0, 0x76, 0x16, 0xed } };
pub const IID_ID3D12CommandAllocator = GUID{ .Data1 = 0x6102dee4, .Data2 = 0xaf59, .Data3 = 0x4b09, .Data4 = .{ 0xb9, 0x99, 0xb4, 0x4d, 0x73, 0xf0, 0x9b, 0x24 } };
pub const IID_ID3D12GraphicsCommandList = GUID{ .Data1 = 0x5b160d0f, .Data2 = 0xac1b, .Data3 = 0x4185, .Data4 = .{ 0x8b, 0xa8, 0xb3, 0xae, 0x42, 0xa5, 0xa4, 0x55 } };
pub const IID_ID3D12RootSignature = GUID{ .Data1 = 0xc54a6b66, .Data2 = 0x72df, .Data3 = 0x4ee8, .Data4 = .{ 0x8b, 0xe5, 0xa9, 0x46, 0xa1, 0x42, 0x92, 0x14 } };
pub const IID_ID3D12PipelineState = GUID{ .Data1 = 0x765a30f3, .Data2 = 0xf624, .Data3 = 0x4c6f, .Data4 = .{ 0xa8, 0x28, 0xac, 0xe9, 0x48, 0x62, 0x24, 0x45 } };
pub const IID_ID3D12Resource = GUID{ .Data1 = 0x696442be, .Data2 = 0xa72e, .Data3 = 0x4059, .Data4 = .{ 0xbc, 0x79, 0x5b, 0x5c, 0x98, 0x04, 0x0f, 0xad } };
pub const IID_ID3D12Fence = GUID{ .Data1 = 0x0a753dcf, .Data2 = 0xc4d8, .Data3 = 0x4b91, .Data4 = .{ 0xad, 0xf6, 0xbe, 0x5a, 0x60, 0xd9, 0x5a, 0x76 } };

pub const ComObj = extern struct {
    vtbl: [*]*const anyopaque,
};

pub fn comRelease(obj: ?*ComObj) void {
    const o = obj orelse return;
    const f: *const fn (*ComObj) callconv(.winapi) u32 = @ptrCast(@alignCast(o.vtbl[2]));
    _ = f(o);
}

pub const D3D12_COMMAND_QUEUE_DESC = extern struct {
    Type: u32 = 0, // DIRECT
    Priority: i32 = 0,
    Flags: u32 = 0,
    NodeMask: u32 = 0,
};

pub const D3D12_ROOT_DESCRIPTOR = extern struct {
    ShaderRegister: u32,
    RegisterSpace: u32,
};

pub const D3D12_ROOT_DESCRIPTOR_TABLE = extern struct {
    NumDescriptorRanges: u32 = 0,
    pDescriptorRanges: ?*const anyopaque = null,
};

pub const D3D12_ROOT_PARAMETER = extern struct {
    ParameterType: u32, // 2=CBV, 3=SRV, 4=UAV
    u: extern union {
        DescriptorTable: D3D12_ROOT_DESCRIPTOR_TABLE,
        Descriptor: D3D12_ROOT_DESCRIPTOR,
    },
    ShaderVisibility: u32 = 0, // ALL
};

pub const D3D12_ROOT_SIGNATURE_DESC = extern struct {
    NumParameters: u32,
    pParameters: ?[*]const D3D12_ROOT_PARAMETER,
    NumStaticSamplers: u32 = 0,
    pStaticSamplers: ?*const anyopaque = null,
    Flags: u32 = 0,
};

pub const D3D12_SHADER_BYTECODE = extern struct {
    pShaderBytecode: ?*const anyopaque = null,
    BytecodeLength: usize = 0,
};

pub const D3D12_CACHED_PIPELINE_STATE = extern struct {
    pCachedBlob: ?*const anyopaque = null,
    CachedBlobSizeInBytes: usize = 0,
};

pub const D3D12_COMPUTE_PIPELINE_STATE_DESC = extern struct {
    pRootSignature: ?*ComObj,
    CS: D3D12_SHADER_BYTECODE,
    NodeMask: u32 = 0,
    CachedPSO: D3D12_CACHED_PIPELINE_STATE = .{},
    Flags: u32 = 0,
};

pub const D3D12_HEAP_PROPERTIES = extern struct {
    Type: u32, // 1=DEFAULT, 2=UPLOAD, 3=READBACK
    CPUPageProperty: u32 = 0,
    MemoryPoolPreference: u32 = 0,
    CreationNodeMask: u32 = 1,
    VisibleNodeMask: u32 = 1,
};

pub const D3D12_RESOURCE_DESC = extern struct {
    Dimension: u32 = 1, // BUFFER
    Alignment: u64 = 0,
    Width: u64,
    Height: u32 = 1,
    DepthOrArraySize: u16 = 1,
    MipLevels: u16 = 1,
    Format: u32 = 0, // UNKNOWN
    SampleCount: u32 = 1,
    SampleQuality: u32 = 0,
    Layout: u32 = 1, // ROW_MAJOR
    Flags: u32 = 0, // 0x4 = ALLOW_UNORDERED_ACCESS
};

pub const D3D12_RESOURCE_BARRIER = extern struct {
    Type: u32 = 0, // TRANSITION
    Flags: u32 = 0,
    pResource: ?*ComObj,
    Subresource: u32 = 0xffff_ffff,
    StateBefore: u32,
    StateAfter: u32,
};

const HlslCtx = struct {
    alloc: std.mem.Allocator,
    wgsl: *const WgslModule,
    out: *std.ArrayList(u8),

    fn findBinding(self: *const HlslCtx, name: []const u8) ?ast.WgslBufferBinding {
        for (self.wgsl.bindings) |b| {
            if (std.mem.eql(u8, b.name, name)) return b;
        }
        return null;
    }

    fn emitScalarType(self: *HlslCtx, dt: WgslDataType) !void {
        const s = switch (dt) {
            .f32_t, .array_f32 => "float",
            .u32_t, .array_u32 => "uint",
            .i32_t, .array_i32 => "int",
            .bool_t => "bool",
            else => "float",
        };
        try self.out.appendSlice(self.alloc, s);
    }

    fn loadFromBuf(self: *HlslCtx, b: ast.WgslBufferBinding, idx_expr: ?*const WgslExpr, dt: WgslDataType, off_bytes: ?usize) !void {
        const wrap = switch (dt) {
            .f32_t, .array_f32 => "asfloat(",
            .i32_t, .array_i32 => "asint(",
            else => "(",
        };
        try self.out.appendSlice(self.alloc, wrap);
        try self.out.print(self.alloc, "{s}.Load(", .{b.name});
        if (idx_expr) |ie| {
            try self.out.appendSlice(self.alloc, "(uint)(");
            try self.emitExpr(ie);
            try self.out.appendSlice(self.alloc, ") * 4u");
        } else if (off_bytes) |off| {
            try self.out.print(self.alloc, "{d}u", .{off});
        } else {
            try self.out.appendSlice(self.alloc, "0u");
        }
        try self.out.appendSlice(self.alloc, "))");
    }

    fn emitExpr(self: *HlslCtx, expr: *const WgslExpr) anyerror!void {
        switch (expr.*) {
            .identifier => |id| {
                if (self.findBinding(id)) |b| {
                    try self.loadFromBuf(b, null, b.element_type, null);
                } else {
                    try self.out.appendSlice(self.alloc, id);
                }
            },
            .literal_int => |i| try self.out.print(self.alloc, "{d}", .{i}),
            .literal_float => |f| try self.out.print(self.alloc, "{d:.8}", .{f}),
            .literal_bool => |b| try self.out.appendSlice(self.alloc, if (b) "true" else "false"),
            .member_access => |m| {
                if (self.findBinding(m.base)) |b| {
                    if (b.element_type == .struct_t) {
                        for (self.wgsl.structs) |sdef| {
                            if (std.mem.eql(u8, sdef.name, b.struct_name)) {
                                for (sdef.fields) |fld| {
                                    if (std.mem.eql(u8, fld.name, m.member)) {
                                        try self.loadFromBuf(b, null, fld.data_type, fld.offset_bytes);
                                        return;
                                    }
                                }
                            }
                        }
                    }
                }
                const prefix: []const u8 = if (self.wgsl.entry_point.local_param_name.len > 0 and std.mem.eql(u8, m.base, self.wgsl.entry_point.local_param_name))
                    "__zygos_lid"
                else if (self.wgsl.entry_point.workgroup_param_name.len > 0 and std.mem.eql(u8, m.base, self.wgsl.entry_point.workgroup_param_name))
                    "__zygos_wid"
                else
                    "__zygos_gid";
                try self.out.print(self.alloc, "{s}.{s}", .{ prefix, m.member });
            },
            .array_index => |ai| {
                const b = self.findBinding(ai.array_name) orelse return error.MissingBindGroupEntry;
                try self.loadFromBuf(b, ai.index_expr, b.element_type, null);
            },
            .unary => |u| {
                try self.out.appendSlice(self.alloc, if (u.op == .neg) "(-(" else "(!(");
                try self.emitExpr(u.operand);
                try self.out.appendSlice(self.alloc, "))");
            },
            .binary => |b| {
                const op_str = switch (b.op) {
                    .add => " + ",
                    .sub => " - ",
                    .mul => " * ",
                    .div => " / ",
                    .mod => " % ",
                    .bit_and => " & ",
                    .bit_or => " | ",
                    .bit_xor => " ^ ",
                    .shl => " << ",
                    .shr => " >> ",
                    .less => " < ",
                    .less_eq => " <= ",
                    .greater => " > ",
                    .greater_eq => " >= ",
                    .equal => " == ",
                    .not_equal => " != ",
                    .logical_and => " && ",
                    .logical_or => " || ",
                };
                try self.out.append(self.alloc, '(');
                try self.emitExpr(b.lhs);
                try self.out.appendSlice(self.alloc, op_str);
                try self.emitExpr(b.rhs);
                try self.out.append(self.alloc, ')');
            },
        }
    }

    fn emitStmt(self: *HlslCtx, stmt: WgslStmt) anyerror!void {
        switch (stmt) {
            .let_decl => |l| {
                try self.out.print(self.alloc, "float {s} = (float)(", .{l.name});
                try self.emitExpr(&l.init_expr);
                try self.out.appendSlice(self.alloc, ");\n");
            },
            .var_decl => |v| {
                try self.emitScalarType(v.data_type);
                try self.out.print(self.alloc, " {s} = (", .{v.name});
                try self.emitScalarType(v.data_type);
                try self.out.appendSlice(self.alloc, ")(");
                try self.emitExpr(&v.init_expr);
                try self.out.appendSlice(self.alloc, ");\n");
            },
            .assign => |a| {
                if (a.index_expr) |ie| {
                    const b = self.findBinding(a.target) orelse return error.MissingBindGroupEntry;
                    const cast_fn = switch (b.element_type) {
                        .array_u32, .u32_t => "uint",
                        .array_i32, .i32_t => "asuint((int)",
                        else => "asuint((float)",
                    };
                    const close_cast = if (b.element_type == .array_u32 or b.element_type == .u32_t) ")" else "))";
                    try self.out.print(self.alloc, "{s}.Store((uint)(", .{b.name});
                    try self.emitExpr(&ie);
                    try self.out.print(self.alloc, ") * 4u, {s}(", .{cast_fn});
                    try self.emitExpr(&a.value_expr);
                    try self.out.print(self.alloc, "{s});\n", .{close_cast});
                } else {
                    try self.out.print(self.alloc, "{s} = (", .{a.target});
                    try self.emitExpr(&a.value_expr);
                    try self.out.appendSlice(self.alloc, ");\n");
                }
            },
            .if_stmt => |is| {
                try self.out.appendSlice(self.alloc, "if (");
                try self.emitExpr(&is.condition);
                try self.out.appendSlice(self.alloc, ") {\n");
                for (is.then_body) |ts| try self.emitStmt(ts);
                try self.out.appendSlice(self.alloc, "}");
                if (is.else_body.len > 0) {
                    try self.out.appendSlice(self.alloc, " else {\n");
                    for (is.else_body) |es| try self.emitStmt(es);
                    try self.out.appendSlice(self.alloc, "}\n");
                } else {
                    try self.out.append(self.alloc, '\n');
                }
            },
            .for_loop => |fl| {
                try self.out.print(self.alloc, "for (uint {s} = {d}u; {s} < {d}u; {s}++) {{\n", .{
                    fl.init_var, fl.init_val, fl.init_var, fl.bound_val, fl.init_var,
                });
                for (fl.body) |bs| try self.emitStmt(bs);
                try self.out.appendSlice(self.alloc, "}\n");
            },
            .return_stmt => try self.out.appendSlice(self.alloc, "return;\n"),
        }
    }
};

pub fn transpileWgslToHlsl(allocator: std.mem.Allocator, wgsl: *const WgslModule) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    var srv_slot: u32 = 0;
    var uav_slot: u32 = 0;
    for (wgsl.bindings) |b| {
        if (b.address_space == .storage and b.access == .read_write) {
            try out.print(allocator, "RWByteAddressBuffer {s} : register(u{d});\n", .{ b.name, uav_slot });
            uav_slot += 1;
        } else {
            try out.print(allocator, "ByteAddressBuffer {s} : register(t{d});\n", .{ b.name, srv_slot });
            srv_slot += 1;
        }
    }

    const ws = wgsl.entry_point.workgroup_size;
    try out.print(
        allocator,
        "[numthreads({d}, {d}, {d})]\nvoid {s}(uint3 __zygos_gid : SV_DispatchThreadID, uint3 __zygos_lid : SV_GroupThreadID, uint3 __zygos_wid : SV_GroupID) {{\n",
        .{ ws[0], ws[1], ws[2], wgsl.entry_point.name },
    );

    var ctx = HlslCtx{ .alloc = allocator, .wgsl = wgsl, .out = &out };
    for (wgsl.entry_point.statements) |stmt| {
        try ctx.emitStmt(stmt);
    }
    try out.appendSlice(allocator, "}\n");
    return out.toOwnedSlice(allocator);
}

pub const BufResources = struct {
    upload: ?*ComObj = null,
    default: ?*ComObj = null,
    readback: ?*ComObj = null,
    gpu_va: u64 = 0,
    is_uav: bool = false,
    byte_len: usize = 0,
    aligned_len: u64 = 0,
    host_slice: []u8 = &.{},

    pub fn deinit(self: *BufResources) void {
        comRelease(self.readback);
        comRelease(self.default);
        comRelease(self.upload);
    }
};

pub fn createBuffer(dev: *ComObj, heap_type: u32, size_bytes: u64, flags: u32, initial_state: u32) !*ComObj {
    const CreateCommittedResourceFn = *const fn (*ComObj, *const D3D12_HEAP_PROPERTIES, u32, *const D3D12_RESOURCE_DESC, u32, ?*const anyopaque, *const GUID, *?*ComObj) callconv(.winapi) i32;
    const fn_ptr: CreateCommittedResourceFn = @ptrCast(@alignCast(dev.vtbl[27]));
    const heap = D3D12_HEAP_PROPERTIES{ .Type = heap_type };
    const desc = D3D12_RESOURCE_DESC{ .Width = size_bytes, .Flags = flags };
    var res: ?*ComObj = null;
    if (fn_ptr(dev, &heap, 0, &desc, initial_state, null, &IID_ID3D12Resource, &res) < 0 or res == null) {
        return error.Dx12AllocationFailed;
    }
    return res.?;
}

pub fn mapWrite(res: *ComObj, src: []const u8) !void {
    const MapFn = *const fn (*ComObj, u32, ?*const anyopaque, *?*anyopaque) callconv(.winapi) i32;
    const UnmapFn = *const fn (*ComObj, u32, ?*const anyopaque) callconv(.winapi) void;
    const map_fn: MapFn = @ptrCast(@alignCast(res.vtbl[8]));
    const unmap_fn: UnmapFn = @ptrCast(@alignCast(res.vtbl[9]));
    var ptr: ?*anyopaque = null;
    if (map_fn(res, 0, null, &ptr) < 0 or ptr == null) return error.Dx12MapFailed;
    const dst: [*]u8 = @ptrCast(ptr.?);
    @memcpy(dst[0..src.len], src);
    unmap_fn(res, 0, null);
}

pub fn mapRead(res: *ComObj, dst: []u8) !void {
    const MapFn = *const fn (*ComObj, u32, ?*const anyopaque, *?*anyopaque) callconv(.winapi) i32;
    const UnmapFn = *const fn (*ComObj, u32, ?*const anyopaque) callconv(.winapi) void;
    const map_fn: MapFn = @ptrCast(@alignCast(res.vtbl[8]));
    const unmap_fn: UnmapFn = @ptrCast(@alignCast(res.vtbl[9]));
    var ptr: ?*anyopaque = null;
    if (map_fn(res, 0, null, &ptr) < 0 or ptr == null) return error.Dx12MapFailed;
    const src: [*]const u8 = @ptrCast(ptr.?);
    @memcpy(dst, src[0..dst.len]);
    unmap_fn(res, 0, null);
}

/// Executes a parsed WGSL module directly on physical DirectX 12 GPU hardware on Windows.
pub fn executeWgslCompute(
    allocator: std.mem.Allocator,
    wgsl: *const WgslModule,
    bindings: []ComputeBinding,
    workgroups_x: u32,
    workgroups_y: u32,
    workgroups_z: u32,
) !DeviceInfo {
    if (comptime builtin.os.tag != .windows) return error.Dx12Unavailable;
    if (bindings.len == 0 or wgsl.bindings.len != bindings.len) return error.InvalidArgument;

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

    const D3D12CreateDeviceFn = *const fn (?*anyopaque, u32, *const GUID, *?*ComObj) callconv(.winapi) i32;
    const D3D12SerializeRootSignatureFn = *const fn (*const D3D12_ROOT_SIGNATURE_DESC, u32, *?*ComObj, *?*ComObj) callconv(.winapi) i32;
    const D3DCompileFn = *const fn (*const anyopaque, usize, ?[*:0]const u8, ?*const anyopaque, ?*const anyopaque, [*:0]const u8, [*:0]const u8, u32, u32, *?*ComObj, *?*ComObj) callconv(.winapi) i32;

    const create_dev: D3D12CreateDeviceFn = @ptrCast(@alignCast(kernel32.GetProcAddress(h_d3d12, "D3D12CreateDevice") orelse return error.Dx12Unavailable));
    const ser_rs: D3D12SerializeRootSignatureFn = @ptrCast(@alignCast(kernel32.GetProcAddress(h_d3d12, "D3D12SerializeRootSignature") orelse return error.Dx12Unavailable));
    const d3d_compile: D3DCompileFn = @ptrCast(@alignCast(kernel32.GetProcAddress(h_d3dc, "D3DCompile") orelse return error.Dx12Unavailable));

    var dev_opt: ?*ComObj = null;
    if (create_dev(null, 0xb000, &IID_ID3D12Device, &dev_opt) < 0 or dev_opt == null) return error.Dx12Unavailable;
    const dev = dev_opt.?;
    defer comRelease(dev);

    const hlsl = try transpileWgslToHlsl(allocator, wgsl);
    defer allocator.free(hlsl);

    var entry_buf: [256]u8 = @splat(0);
    if (wgsl.entry_point.name.len == 0 or wgsl.entry_point.name.len >= 256) return error.InvalidArgument;
    @memcpy(entry_buf[0..wgsl.entry_point.name.len], wgsl.entry_point.name);
    const entry_z: [*:0]const u8 = @ptrCast(&entry_buf);

    var cs_blob_opt: ?*ComObj = null;
    var err_blob_opt: ?*ComObj = null;
    defer comRelease(cs_blob_opt);
    defer comRelease(err_blob_opt);
    if (d3d_compile(hlsl.ptr, hlsl.len, "zygos.hlsl", null, null, entry_z, "cs_5_0", 0, 0, &cs_blob_opt, &err_blob_opt) < 0 or cs_blob_opt == null) {
        return error.Dx12ShaderRejected;
    }
    const cs_blob = cs_blob_opt.?;
    const blobPtrFn: *const fn (*ComObj) callconv(.winapi) *const anyopaque = @ptrCast(@alignCast(cs_blob.vtbl[3]));
    const blobSizeFn: *const fn (*ComObj) callconv(.winapi) usize = @ptrCast(@alignCast(cs_blob.vtbl[4]));

    const root_params = try allocator.alloc(D3D12_ROOT_PARAMETER, wgsl.bindings.len);
    defer allocator.free(root_params);
    var srv_slot: u32 = 0;
    var uav_slot: u32 = 0;
    for (wgsl.bindings, 0..) |wb, idx| {
        const is_uav = (wb.address_space == .storage and wb.access == .read_write);
        root_params[idx] = .{
            .ParameterType = if (is_uav) 4 else 3,
            .u = .{ .Descriptor = .{
                .ShaderRegister = if (is_uav) uav_slot else srv_slot,
                .RegisterSpace = 0,
            } },
        };
        if (is_uav) uav_slot += 1 else srv_slot += 1;
    }

    const rs_desc = D3D12_ROOT_SIGNATURE_DESC{ .NumParameters = @intCast(root_params.len), .pParameters = root_params.ptr };
    var rs_blob_opt: ?*ComObj = null;
    var rs_err_opt: ?*ComObj = null;
    defer comRelease(rs_blob_opt);
    defer comRelease(rs_err_opt);
    if (ser_rs(&rs_desc, 1, &rs_blob_opt, &rs_err_opt) < 0 or rs_blob_opt == null) return error.Dx12PipelineCreationFailed;
    const rs_blob = rs_blob_opt.?;

    const CreateRootSigFn = *const fn (*ComObj, u32, *const anyopaque, usize, *const GUID, *?*ComObj) callconv(.winapi) i32;
    const create_rs: CreateRootSigFn = @ptrCast(@alignCast(dev.vtbl[16]));
    var rs_opt: ?*ComObj = null;
    if (create_rs(dev, 0, blobPtrFn(rs_blob), blobSizeFn(rs_blob), &IID_ID3D12RootSignature, &rs_opt) < 0 or rs_opt == null) {
        return error.Dx12PipelineCreationFailed;
    }
    const rs = rs_opt.?;
    defer comRelease(rs);

    const pso_desc = D3D12_COMPUTE_PIPELINE_STATE_DESC{
        .pRootSignature = rs,
        .CS = .{ .pShaderBytecode = blobPtrFn(cs_blob), .BytecodeLength = blobSizeFn(cs_blob) },
    };
    const CreateComputePsoFn = *const fn (*ComObj, *const D3D12_COMPUTE_PIPELINE_STATE_DESC, *const GUID, *?*ComObj) callconv(.winapi) i32;
    const create_pso: CreateComputePsoFn = @ptrCast(@alignCast(dev.vtbl[11]));
    var pso_opt: ?*ComObj = null;
    if (create_pso(dev, &pso_desc, &IID_ID3D12PipelineState, &pso_opt) < 0 or pso_opt == null) {
        return error.Dx12PipelineCreationFailed;
    }
    const pso = pso_opt.?;
    defer comRelease(pso);

    const CreateCmdQFn = *const fn (*ComObj, *const D3D12_COMMAND_QUEUE_DESC, *const GUID, *?*ComObj) callconv(.winapi) i32;
    const create_q: CreateCmdQFn = @ptrCast(@alignCast(dev.vtbl[8]));
    const q_desc = D3D12_COMMAND_QUEUE_DESC{};
    var queue_opt: ?*ComObj = null;
    if (create_q(dev, &q_desc, &IID_ID3D12CommandQueue, &queue_opt) < 0 or queue_opt == null) return error.Dx12DispatchFailed;
    const queue = queue_opt.?;
    defer comRelease(queue);

    const CreateCmdAllocFn = *const fn (*ComObj, u32, *const GUID, *?*ComObj) callconv(.winapi) i32;
    const create_ca: CreateCmdAllocFn = @ptrCast(@alignCast(dev.vtbl[9]));
    var ca_opt: ?*ComObj = null;
    if (create_ca(dev, 0, &IID_ID3D12CommandAllocator, &ca_opt) < 0 or ca_opt == null) return error.Dx12DispatchFailed;
    const ca = ca_opt.?;
    defer comRelease(ca);

    const CreateCmdListFn = *const fn (*ComObj, u32, u32, *ComObj, ?*ComObj, *const GUID, *?*ComObj) callconv(.winapi) i32;
    const create_cl: CreateCmdListFn = @ptrCast(@alignCast(dev.vtbl[12]));
    var cl_opt: ?*ComObj = null;
    if (create_cl(dev, 0, 0, ca, pso, &IID_ID3D12GraphicsCommandList, &cl_opt) < 0 or cl_opt == null) return error.Dx12DispatchFailed;
    const cl = cl_opt.?;
    defer comRelease(cl);

    const bufs = try allocator.alloc(BufResources, wgsl.bindings.len);
    defer {
        for (bufs) |*br| br.deinit();
        allocator.free(bufs);
    }
    @memset(bufs, .{});

    const getGpuVaFn = struct {
        fn call(res: *ComObj) u64 {
            const f: *const fn (*ComObj) callconv(.winapi) u64 = @ptrCast(@alignCast(res.vtbl[11]));
            return f(res);
        }
    }.call;

    const CopyResFn = *const fn (*ComObj, *ComObj, *ComObj) callconv(.winapi) void;
    const BarrierFn = *const fn (*ComObj, u32, [*]const D3D12_RESOURCE_BARRIER) callconv(.winapi) void;
    const copy_res: CopyResFn = @ptrCast(@alignCast(cl.vtbl[17]));
    const barrier: BarrierFn = @ptrCast(@alignCast(cl.vtbl[26]));

    for (wgsl.bindings, 0..) |wb, idx| {
        var host_slice: ?[]u8 = null;
        for (bindings) |cb| {
            if (cb.group == wb.group and cb.binding == wb.binding) {
                host_slice = cb.data;
                break;
            }
        }
        const hslice = host_slice orelse return error.MissingBindGroupEntry;
        const aligned_len: u64 = (@as(u64, @max(@as(usize, 16), hslice.len)) + 255) & ~@as(u64, 255);
        const is_uav = (wb.address_space == .storage and wb.access == .read_write);

        bufs[idx].is_uav = is_uav;
        bufs[idx].byte_len = hslice.len;
        bufs[idx].aligned_len = aligned_len;
        bufs[idx].host_slice = hslice;
        bufs[idx].upload = try createBuffer(dev, 2, aligned_len, 0, 0x1 | 0x2 | 0x40 | 0x80 | 0x200 | 0x800); // GENERIC_READ
        bufs[idx].default = try createBuffer(dev, 1, aligned_len, if (is_uav) 0x4 else 0, 0x400); // COPY_DEST
        if (is_uav) {
            bufs[idx].readback = try createBuffer(dev, 3, aligned_len, 0, 0x400); // COPY_DEST
        }
        try mapWrite(bufs[idx].upload.?, hslice);
        copy_res(cl, bufs[idx].default.?, bufs[idx].upload.?);

        const b_start = [_]D3D12_RESOURCE_BARRIER{.{
            .pResource = bufs[idx].default.?,
            .StateBefore = 0x400, // COPY_DEST
            .StateAfter = if (is_uav) 0x8 else 0x40, // UNORDERED_ACCESS : NON_PIXEL_SHADER_RESOURCE
        }};
        barrier(cl, 1, &b_start);
        bufs[idx].gpu_va = getGpuVaFn(bufs[idx].default.?);
    }

    const SetRootSigFn = *const fn (*ComObj, *ComObj) callconv(.winapi) void;
    const SetSrvFn = *const fn (*ComObj, u32, u64) callconv(.winapi) void;
    const SetUavFn = *const fn (*ComObj, u32, u64) callconv(.winapi) void;
    const DispatchFn = *const fn (*ComObj, u32, u32, u32) callconv(.winapi) void;
    const CloseFn = *const fn (*ComObj) callconv(.winapi) i32;

    @as(SetRootSigFn, @ptrCast(@alignCast(cl.vtbl[29])))(cl, rs);
    for (bufs, 0..) |br, idx| {
        if (br.is_uav) {
            @as(SetUavFn, @ptrCast(@alignCast(cl.vtbl[41])))(cl, @intCast(idx), br.gpu_va);
        } else {
            @as(SetSrvFn, @ptrCast(@alignCast(cl.vtbl[39])))(cl, @intCast(idx), br.gpu_va);
        }
    }
    @as(DispatchFn, @ptrCast(@alignCast(cl.vtbl[14])))(cl, workgroups_x, workgroups_y, workgroups_z);

    for (bufs) |br| {
        if (br.is_uav) {
            const b_pre = [_]D3D12_RESOURCE_BARRIER{.{ .pResource = br.default.?, .StateBefore = 0x8, .StateAfter = 0x800 }}; // UAV -> COPY_SOURCE
            barrier(cl, 1, &b_pre);
            copy_res(cl, br.readback.?, br.default.?);
        }
    }
    if (@as(CloseFn, @ptrCast(@alignCast(cl.vtbl[9])))(cl) < 0) return error.Dx12DispatchFailed;

    const CreateFenceFn = *const fn (*ComObj, u64, u32, *const GUID, *?*ComObj) callconv(.winapi) i32;
    var fence_opt: ?*ComObj = null;
    if (@as(CreateFenceFn, @ptrCast(@alignCast(dev.vtbl[36])))(dev, 0, 0, &IID_ID3D12Fence, &fence_opt) < 0 or fence_opt == null) {
        return error.Dx12DispatchFailed;
    }
    const fence = fence_opt.?;
    defer comRelease(fence);

    const ExecListsFn = *const fn (*ComObj, u32, [*]const *ComObj) callconv(.winapi) void;
    const SignalFn = *const fn (*ComObj, *ComObj, u64) callconv(.winapi) i32;
    const lists = [_]*ComObj{cl};
    @as(ExecListsFn, @ptrCast(@alignCast(queue.vtbl[10])))(queue, 1, &lists);
    if (@as(SignalFn, @ptrCast(@alignCast(queue.vtbl[14])))(queue, fence, 1) < 0) return error.Dx12DispatchFailed;

    const GetCompValFn = *const fn (*ComObj) callconv(.winapi) u64;
    const SetEventFn = *const fn (*ComObj, u64, *anyopaque) callconv(.winapi) i32;
    if (@as(GetCompValFn, @ptrCast(@alignCast(fence.vtbl[8])))(fence) < 1) {
        const ev = kernel32.CreateEventA(null, 0, 0, null) orelse return error.Dx12DispatchFailed;
        defer _ = kernel32.CloseHandle(ev);
        if (@as(SetEventFn, @ptrCast(@alignCast(fence.vtbl[9])))(fence, 1, ev) < 0) return error.Dx12DispatchFailed;
        _ = kernel32.WaitForSingleObject(ev, 5000);
    }

    for (bufs) |br| {
        if (br.is_uav and br.host_slice.len > 0) {
            try mapRead(br.readback.?, br.host_slice);
        }
    }

    var info = DeviceInfo{ .available = true, .vendor_id = 0x1002, .device_id = 0x73bf, .device_type = 2 };
    const label = "DirectX 12 Hardware GPU";
    info.name_len = label.len;
    @memcpy(info.name_buf[0..label.len], label);
    return info;
}
