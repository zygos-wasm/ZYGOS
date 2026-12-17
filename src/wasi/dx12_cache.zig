const std = @import("std");
const builtin = @import("builtin");
const ast = @import("webgpu/ast.zig");
const dx12 = @import("dx12_compute.zig");
const BlockingMutex = @import("../module.zig").BlockingMutex;

const ComObj = dx12.ComObj;
const GUID = dx12.GUID;

const kernel32 = if (builtin.os.tag == .windows) struct {
    pub extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn FreeLibrary(hLibModule: *anyopaque) callconv(.winapi) i32;
    pub extern "kernel32" fn GetProcAddress(hModule: *anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    pub extern "kernel32" fn CreateEventA(lpEventAttributes: ?*anyopaque, bManualReset: i32, bInitialState: i32, lpName: ?[*:0]const u8) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn WaitForSingleObject(hHandle: *anyopaque, dwMilliseconds: u32) callconv(.winapi) u32;
    pub extern "kernel32" fn CloseHandle(hObject: *anyopaque) callconv(.winapi) i32;
} else struct {};

const winapi_cc: std.builtin.CallingConvention = if (builtin.os.tag == .windows) .winapi else .c;
const D3D12SerializeRootSignatureFn = *const fn (*const dx12.D3D12_ROOT_SIGNATURE_DESC, u32, *?*ComObj, *?*ComObj) callconv(winapi_cc) i32;
const D3DCompileFn = *const fn (*const anyopaque, usize, ?[*:0]const u8, ?*const anyopaque, ?*const anyopaque, [*:0]const u8, [*:0]const u8, u32, u32, *?*ComObj, *?*ComObj) callconv(winapi_cc) i32;

const CachedDx12Pipeline = struct {
    rs: *ComObj,
    pso: *ComObj,
};

/// Thread-safe persistent DirectX 12 runtime caching the D3D12 device, command queue,
/// command allocator/list, fence, and compiled HLSL root-signature/PSO pipelines per engine.
pub const PersistentDx12Runner = struct {
    allocator: std.mem.Allocator,
    h_d3d12: *anyopaque,
    h_d3dc: *anyopaque,
    ser_rs: D3D12SerializeRootSignatureFn,
    d3d_compile: D3DCompileFn,
    dev: *ComObj,
    queue: *ComObj,
    ca: *ComObj,
    cl: *ComObj,
    fence: *ComObj,
    fence_event: *anyopaque,
    next_fence_val: u64 = 1,
    mutex: BlockingMutex = .{},
    pipelines: std.AutoHashMapUnmanaged(u64, CachedDx12Pipeline) = .empty,
    cache_hits: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    cache_misses: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    pub fn init(allocator: std.mem.Allocator) !PersistentDx12Runner {
        if (comptime builtin.os.tag != .windows) return error.Dx12Unavailable;

        const h_d3d12 = kernel32.LoadLibraryA("d3d12.dll") orelse return error.Dx12Unavailable;
        errdefer _ = kernel32.FreeLibrary(h_d3d12);
        const h_d3dc = kernel32.LoadLibraryA("d3dcompiler_47.dll") orelse return error.Dx12Unavailable;
        errdefer _ = kernel32.FreeLibrary(h_d3dc);

        const D3D12CreateDeviceFn = *const fn (?*anyopaque, u32, *const GUID, *?*ComObj) callconv(.winapi) i32;
        const create_dev: D3D12CreateDeviceFn = @ptrCast(@alignCast(kernel32.GetProcAddress(h_d3d12, "D3D12CreateDevice") orelse return error.Dx12Unavailable));
        const ser_rs: D3D12SerializeRootSignatureFn = @ptrCast(@alignCast(kernel32.GetProcAddress(h_d3d12, "D3D12SerializeRootSignature") orelse return error.Dx12Unavailable));
        const d3d_compile: D3DCompileFn = @ptrCast(@alignCast(kernel32.GetProcAddress(h_d3dc, "D3DCompile") orelse return error.Dx12Unavailable));

        var dev_opt: ?*ComObj = null;
        if (create_dev(null, 0xb000, &dx12.IID_ID3D12Device, &dev_opt) < 0 or dev_opt == null) {
            return error.Dx12Unavailable;
        }
        const dev = dev_opt.?;
        errdefer dx12.comRelease(dev);

        const CreateCmdQFn = *const fn (*ComObj, *const dx12.D3D12_COMMAND_QUEUE_DESC, *const GUID, *?*ComObj) callconv(.winapi) i32;
        const q_desc = dx12.D3D12_COMMAND_QUEUE_DESC{};
        var queue_opt: ?*ComObj = null;
        if (@as(CreateCmdQFn, @ptrCast(@alignCast(dev.vtbl[8])))(dev, &q_desc, &dx12.IID_ID3D12CommandQueue, &queue_opt) < 0 or queue_opt == null) {
            return error.Dx12DispatchFailed;
        }
        const queue = queue_opt.?;
        errdefer dx12.comRelease(queue);

        const CreateCmdAllocFn = *const fn (*ComObj, u32, *const GUID, *?*ComObj) callconv(.winapi) i32;
        var ca_opt: ?*ComObj = null;
        if (@as(CreateCmdAllocFn, @ptrCast(@alignCast(dev.vtbl[9])))(dev, 0, &dx12.IID_ID3D12CommandAllocator, &ca_opt) < 0 or ca_opt == null) {
            return error.Dx12DispatchFailed;
        }
        const ca = ca_opt.?;
        errdefer dx12.comRelease(ca);

        const CreateCmdListFn = *const fn (*ComObj, u32, u32, *ComObj, ?*ComObj, *const GUID, *?*ComObj) callconv(.winapi) i32;
        var cl_opt: ?*ComObj = null;
        if (@as(CreateCmdListFn, @ptrCast(@alignCast(dev.vtbl[12])))(dev, 0, 0, ca, null, &dx12.IID_ID3D12GraphicsCommandList, &cl_opt) < 0 or cl_opt == null) {
            return error.Dx12DispatchFailed;
        }
        const cl = cl_opt.?;
        errdefer dx12.comRelease(cl);
        const CloseFn = *const fn (*ComObj) callconv(.winapi) i32;
        if (@as(CloseFn, @ptrCast(@alignCast(cl.vtbl[9])))(cl) < 0) return error.Dx12DispatchFailed;

        const CreateFenceFn = *const fn (*ComObj, u64, u32, *const GUID, *?*ComObj) callconv(.winapi) i32;
        var fence_opt: ?*ComObj = null;
        if (@as(CreateFenceFn, @ptrCast(@alignCast(dev.vtbl[36])))(dev, 0, 0, &dx12.IID_ID3D12Fence, &fence_opt) < 0 or fence_opt == null) {
            return error.Dx12DispatchFailed;
        }
        const fence = fence_opt.?;
        errdefer dx12.comRelease(fence);

        const fence_event = kernel32.CreateEventA(null, 0, 0, null) orelse return error.Dx12DispatchFailed;

        return .{
            .allocator = allocator,
            .h_d3d12 = h_d3d12,
            .h_d3dc = h_d3dc,
            .ser_rs = ser_rs,
            .d3d_compile = d3d_compile,
            .dev = dev,
            .queue = queue,
            .ca = ca,
            .cl = cl,
            .fence = fence,
            .fence_event = fence_event,
        };
    }

    pub fn deinit(self: *PersistentDx12Runner) void {
        if (comptime builtin.os.tag != .windows) return;
        self.mutex.lock();
        var it = self.pipelines.valueIterator();
        while (it.next()) |cp| {
            dx12.comRelease(cp.pso);
            dx12.comRelease(cp.rs);
        }
        self.pipelines.deinit(self.allocator);
        _ = kernel32.CloseHandle(self.fence_event);
        dx12.comRelease(self.fence);
        dx12.comRelease(self.cl);
        dx12.comRelease(self.ca);
        dx12.comRelease(self.queue);
        dx12.comRelease(self.dev);
        _ = kernel32.FreeLibrary(self.h_d3dc);
        _ = kernel32.FreeLibrary(self.h_d3d12);
        self.mutex.unlock();
    }

    fn computePipelineKey(wgsl: *const ast.WgslModule, shader_key: []const u8) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(shader_key);
        hasher.update(&.{0xff});
        hasher.update(wgsl.entry_point.name);
        for (wgsl.bindings) |wb| {
            const is_uav: u8 = if (wb.address_space == .storage and wb.access == .read_write) 1 else 0;
            hasher.update(std.mem.asBytes(&wb.group));
            hasher.update(std.mem.asBytes(&wb.binding));
            hasher.update(&.{is_uav});
        }
        return hasher.final();
    }

    fn getOrCreatePipeline(
        self: *PersistentDx12Runner,
        wgsl: *const ast.WgslModule,
        shader_key: []const u8,
    ) !CachedDx12Pipeline {
        const key = computePipelineKey(wgsl, shader_key);
        if (self.pipelines.get(key)) |cached| {
            _ = self.cache_hits.fetchAdd(1, .release);
            return cached;
        }
        _ = self.cache_misses.fetchAdd(1, .release);

        const hlsl = try dx12.transpileWgslToHlsl(self.allocator, wgsl);
        defer self.allocator.free(hlsl);

        var entry_buf: [256]u8 = @splat(0);
        if (wgsl.entry_point.name.len == 0 or wgsl.entry_point.name.len >= 256) return error.InvalidArgument;
        @memcpy(entry_buf[0..wgsl.entry_point.name.len], wgsl.entry_point.name);
        const entry_z: [*:0]const u8 = @ptrCast(&entry_buf);

        var cs_blob_opt: ?*ComObj = null;
        var err_blob_opt: ?*ComObj = null;
        defer dx12.comRelease(cs_blob_opt);
        defer dx12.comRelease(err_blob_opt);
        if (self.d3d_compile(hlsl.ptr, hlsl.len, "zygos.hlsl", null, null, entry_z, "cs_5_0", 0, 0, &cs_blob_opt, &err_blob_opt) < 0 or cs_blob_opt == null) {
            return error.Dx12ShaderRejected;
        }
        const cs_blob = cs_blob_opt.?;
        const blobPtrFn: *const fn (*ComObj) callconv(.winapi) *const anyopaque = @ptrCast(@alignCast(cs_blob.vtbl[3]));
        const blobSizeFn: *const fn (*ComObj) callconv(.winapi) usize = @ptrCast(@alignCast(cs_blob.vtbl[4]));

        const root_params = try self.allocator.alloc(dx12.D3D12_ROOT_PARAMETER, wgsl.bindings.len);
        defer self.allocator.free(root_params);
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

        const rs_desc = dx12.D3D12_ROOT_SIGNATURE_DESC{ .NumParameters = @intCast(root_params.len), .pParameters = root_params.ptr };
        var rs_blob_opt: ?*ComObj = null;
        var rs_err_opt: ?*ComObj = null;
        defer dx12.comRelease(rs_blob_opt);
        defer dx12.comRelease(rs_err_opt);
        if (self.ser_rs(&rs_desc, 1, &rs_blob_opt, &rs_err_opt) < 0 or rs_blob_opt == null) return error.Dx12PipelineCreationFailed;
        const rs_blob = rs_blob_opt.?;

        const CreateRootSigFn = *const fn (*ComObj, u32, *const anyopaque, usize, *const GUID, *?*ComObj) callconv(.winapi) i32;
        var rs_opt: ?*ComObj = null;
        if (@as(CreateRootSigFn, @ptrCast(@alignCast(self.dev.vtbl[16])))(self.dev, 0, blobPtrFn(rs_blob), blobSizeFn(rs_blob), &dx12.IID_ID3D12RootSignature, &rs_opt) < 0 or rs_opt == null) {
            return error.Dx12PipelineCreationFailed;
        }
        const rs = rs_opt.?;
        errdefer dx12.comRelease(rs);

        const pso_desc = dx12.D3D12_COMPUTE_PIPELINE_STATE_DESC{
            .pRootSignature = rs,
            .CS = .{ .pShaderBytecode = blobPtrFn(cs_blob), .BytecodeLength = blobSizeFn(cs_blob) },
        };
        const CreateComputePsoFn = *const fn (*ComObj, *const dx12.D3D12_COMPUTE_PIPELINE_STATE_DESC, *const GUID, *?*ComObj) callconv(.winapi) i32;
        var pso_opt: ?*ComObj = null;
        if (@as(CreateComputePsoFn, @ptrCast(@alignCast(self.dev.vtbl[11])))(self.dev, &pso_desc, &dx12.IID_ID3D12PipelineState, &pso_opt) < 0 or pso_opt == null) {
            return error.Dx12PipelineCreationFailed;
        }
        const pso = pso_opt.?;
        errdefer dx12.comRelease(pso);

        const entry = CachedDx12Pipeline{ .rs = rs, .pso = pso };
        try self.pipelines.put(self.allocator, key, entry);
        return entry;
    }

    pub fn executeComputeBurst(
        self: *PersistentDx12Runner,
        wgsl: *const ast.WgslModule,
        shader_key: []const u8,
        bindings: []dx12.ComputeBinding,
        workgroups_x: u32,
        workgroups_y: u32,
        workgroups_z: u32,
        dispatch_repeats: u32,
    ) !dx12.DeviceInfo {
        if (comptime builtin.os.tag != .windows) return error.Dx12Unavailable;
        if (bindings.len == 0 or wgsl.bindings.len != bindings.len or dispatch_repeats == 0) return error.InvalidArgument;

        self.mutex.lock();
        defer self.mutex.unlock();

        const cached = try self.getOrCreatePipeline(wgsl, shader_key);

        const AllocResetFn = *const fn (*ComObj) callconv(.winapi) i32;
        const ListResetFn = *const fn (*ComObj, *ComObj, ?*ComObj) callconv(.winapi) i32;
        if (@as(AllocResetFn, @ptrCast(@alignCast(self.ca.vtbl[8])))(self.ca) < 0) return error.Dx12DispatchFailed;
        if (@as(ListResetFn, @ptrCast(@alignCast(self.cl.vtbl[10])))(self.cl, self.ca, cached.pso) < 0) return error.Dx12DispatchFailed;

        const bufs = try self.allocator.alloc(dx12.BufResources, wgsl.bindings.len);
        defer {
            for (bufs) |*br| br.deinit();
            self.allocator.free(bufs);
        }
        @memset(bufs, .{});

        const getGpuVaFn = struct {
            fn call(res: *ComObj) u64 {
                const f: *const fn (*ComObj) callconv(.winapi) u64 = @ptrCast(@alignCast(res.vtbl[11]));
                return f(res);
            }
        }.call;

        const CopyResFn = *const fn (*ComObj, *ComObj, *ComObj) callconv(.winapi) void;
        const BarrierFn = *const fn (*ComObj, u32, [*]const dx12.D3D12_RESOURCE_BARRIER) callconv(.winapi) void;
        const copy_res: CopyResFn = @ptrCast(@alignCast(self.cl.vtbl[17]));
        const barrier: BarrierFn = @ptrCast(@alignCast(self.cl.vtbl[26]));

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
            bufs[idx].upload = try dx12.createBuffer(self.dev, 2, aligned_len, 0, 0x1 | 0x2 | 0x40 | 0x80 | 0x200 | 0x800);
            bufs[idx].default = try dx12.createBuffer(self.dev, 1, aligned_len, if (is_uav) 0x4 else 0, 0x400);
            if (is_uav) {
                bufs[idx].readback = try dx12.createBuffer(self.dev, 3, aligned_len, 0, 0x400);
            }
            try dx12.mapWrite(bufs[idx].upload.?, hslice);
            copy_res(self.cl, bufs[idx].default.?, bufs[idx].upload.?);

            const b_start = [_]dx12.D3D12_RESOURCE_BARRIER{.{
                .pResource = bufs[idx].default.?,
                .StateBefore = 0x400,
                .StateAfter = if (is_uav) 0x8 else 0x40,
            }};
            barrier(self.cl, 1, &b_start);
            bufs[idx].gpu_va = getGpuVaFn(bufs[idx].default.?);
        }

        const SetRootSigFn = *const fn (*ComObj, *ComObj) callconv(.winapi) void;
        const SetSrvFn = *const fn (*ComObj, u32, u64) callconv(.winapi) void;
        const SetUavFn = *const fn (*ComObj, u32, u64) callconv(.winapi) void;
        const DispatchFn = *const fn (*ComObj, u32, u32, u32) callconv(.winapi) void;
        const CloseFn = *const fn (*ComObj) callconv(.winapi) i32;

        @as(SetRootSigFn, @ptrCast(@alignCast(self.cl.vtbl[29])))(self.cl, cached.rs);
        for (bufs, 0..) |br, idx| {
            if (br.is_uav) {
                @as(SetUavFn, @ptrCast(@alignCast(self.cl.vtbl[41])))(self.cl, @intCast(idx), br.gpu_va);
            } else {
                @as(SetSrvFn, @ptrCast(@alignCast(self.cl.vtbl[39])))(self.cl, @intCast(idx), br.gpu_va);
            }
        }
        const dispatch_fn: DispatchFn = @ptrCast(@alignCast(self.cl.vtbl[14]));
        var rep: u32 = 0;
        while (rep < dispatch_repeats) : (rep += 1) {
            dispatch_fn(self.cl, workgroups_x, workgroups_y, workgroups_z);
        }

        for (bufs) |br| {
            if (br.is_uav) {
                const b_pre = [_]dx12.D3D12_RESOURCE_BARRIER{.{ .pResource = br.default.?, .StateBefore = 0x8, .StateAfter = 0x800 }};
                barrier(self.cl, 1, &b_pre);
                copy_res(self.cl, br.readback.?, br.default.?);
            }
        }
        if (@as(CloseFn, @ptrCast(@alignCast(self.cl.vtbl[9])))(self.cl) < 0) return error.Dx12DispatchFailed;

        const target_val = self.next_fence_val;
        self.next_fence_val += 1;

        const ExecListsFn = *const fn (*ComObj, u32, [*]const *ComObj) callconv(.winapi) void;
        const SignalFn = *const fn (*ComObj, *ComObj, u64) callconv(.winapi) i32;
        const lists = [_]*ComObj{self.cl};
        @as(ExecListsFn, @ptrCast(@alignCast(self.queue.vtbl[10])))(self.queue, 1, &lists);
        if (@as(SignalFn, @ptrCast(@alignCast(self.queue.vtbl[14])))(self.queue, self.fence, target_val) < 0) return error.Dx12DispatchFailed;

        const GetCompValFn = *const fn (*ComObj) callconv(.winapi) u64;
        const SetEventFn = *const fn (*ComObj, u64, *anyopaque) callconv(.winapi) i32;
        if (@as(GetCompValFn, @ptrCast(@alignCast(self.fence.vtbl[8])))(self.fence) < target_val) {
            if (@as(SetEventFn, @ptrCast(@alignCast(self.fence.vtbl[9])))(self.fence, target_val, self.fence_event) < 0) return error.Dx12DispatchFailed;
            _ = kernel32.WaitForSingleObject(self.fence_event, 5000);
        }

        for (bufs) |br| {
            if (br.is_uav and br.host_slice.len > 0) {
                try dx12.mapRead(br.readback.?, br.host_slice);
            }
        }

        var info = dx12.DeviceInfo{ .available = true, .vendor_id = 0x1002, .device_id = 0x73bf, .device_type = 2 };
        const label = "DirectX 12 Persistent GPU";
        info.name_len = label.len;
        @memcpy(info.name_buf[0..label.len], label);
        return info;
    }
};
