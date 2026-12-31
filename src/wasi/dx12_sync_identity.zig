const std = @import("std");
const builtin = @import("builtin");
const dx12 = @import("dx12_compute.zig");

const ComObj = dx12.ComObj;
const GUID = dx12.GUID;
const DeviceInfo = dx12.DeviceInfo;

pub const WAIT_OBJECT_0: u32 = 0x00000000;
pub const WAIT_ABANDONED: u32 = 0x00000080;
pub const WAIT_TIMEOUT: u32 = 0x00000102;
pub const WAIT_FAILED: u32 = 0xFFFFFFFF;

pub const FenceWaitError = error{
    Dx12DispatchFailed,
    Dx12FenceTimeout,
    Dx12FenceWaitFailed,
};

pub const FenceWaitOps = struct {
    getCompletedValue: *const fn (?*anyopaque) u64,
    setEventOnCompletion: *const fn (?*anyopaque, u64) bool,
    waitForEvent: *const fn (?*anyopaque, u32) u32,
    ctx: ?*anyopaque = null,
};

pub const IID_IDXGIFactory1 = GUID{
    .Data1 = 0x770aae78,
    .Data2 = 0xf26f,
    .Data3 = 0x4dba,
    .Data4 = .{ 0xa8, 0x29, 0x25, 0x3c, 0x83, 0xd1, 0xb3, 0x87 },
};

pub const DXGI_ADAPTER_FLAG_SOFTWARE: u32 = 2;

pub const DXGI_ADAPTER_DESC1 = extern struct {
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

pub const SelectedAdapter = struct {
    adapter: ?*ComObj = null,
    info: DeviceInfo = .{},
};

pub const FALLBACK_ADAPTER_LABEL = "DirectX 12 Adapter (DXGI identity unavailable)";

const kernel32 = if (builtin.os.tag == .windows) struct {
    pub extern "kernel32" fn GetProcAddress(hModule: *anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    pub extern "kernel32" fn CreateEventA(lpEventAttributes: ?*anyopaque, bManualReset: i32, bInitialState: i32, lpName: ?[*:0]const u8) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn WaitForSingleObject(hHandle: *anyopaque, dwMilliseconds: u32) callconv(.winapi) u32;
    pub extern "kernel32" fn CloseHandle(hObject: *anyopaque) callconv(.winapi) i32;
} else struct {};

/// Validates a Win32 fence event wait return code against the observed completed fence value.
/// Rejects timeouts, failed/abandoned waits, and spurious wakeups where completed < target.
pub fn checkFenceWaitResult(wait_rc: u32, completed_value: u64, target_value: u64) FenceWaitError!void {
    if (wait_rc == WAIT_OBJECT_0) {
        if (completed_value < target_value) return error.Dx12FenceWaitFailed;
        return;
    }
    if (wait_rc == WAIT_TIMEOUT) return error.Dx12FenceTimeout;
    return error.Dx12FenceWaitFailed;
}

/// Waits for a fence value using injectable operations so wait-failure paths are testable
/// independently of live GPU hangs.
pub fn waitForFenceWithOps(target_val: u64, timeout_ms: u32, ops: FenceWaitOps) FenceWaitError!void {
    if (ops.getCompletedValue(ops.ctx) >= target_val) return;
    if (!ops.setEventOnCompletion(ops.ctx, target_val)) return error.Dx12DispatchFailed;
    const wait_rc = ops.waitForEvent(ops.ctx, timeout_ms);
    try checkFenceWaitResult(wait_rc, ops.getCompletedValue(ops.ctx), target_val);
}

const Win32FenceCtx = struct {
    fence: *ComObj,
    event: *anyopaque,
};

fn win32GetCompletedValue(raw_ctx: ?*anyopaque) u64 {
    const ctx: *const Win32FenceCtx = @ptrCast(@alignCast(raw_ctx.?));
    const GetCompValFn = *const fn (*ComObj) callconv(.winapi) u64;
    return @as(GetCompValFn, @ptrCast(@alignCast(ctx.fence.vtbl[8])))(ctx.fence);
}

fn win32SetEventOnCompletion(raw_ctx: ?*anyopaque, target_val: u64) bool {
    const ctx: *const Win32FenceCtx = @ptrCast(@alignCast(raw_ctx.?));
    const SetEventFn = *const fn (*ComObj, u64, *anyopaque) callconv(.winapi) i32;
    return @as(SetEventFn, @ptrCast(@alignCast(ctx.fence.vtbl[9])))(ctx.fence, target_val, ctx.event) >= 0;
}

fn win32WaitForEvent(raw_ctx: ?*anyopaque, timeout_ms: u32) u32 {
    const ctx: *const Win32FenceCtx = @ptrCast(@alignCast(raw_ctx.?));
    return kernel32.WaitForSingleObject(ctx.event, timeout_ms);
}

/// Waits on an ID3D12Fence until it reaches `target_val`, propagating dispatch, timeout,
/// and wait-failure errors instead of discarding WaitForSingleObject's return code.
pub fn waitForFence(
    fence: *ComObj,
    target_val: u64,
    existing_event: ?*anyopaque,
    timeout_ms: u32,
) FenceWaitError!void {
    if (comptime builtin.os.tag != .windows) {
        return error.Dx12FenceWaitFailed;
    }

    const GetCompValFn = *const fn (*ComObj) callconv(.winapi) u64;
    if (@as(GetCompValFn, @ptrCast(@alignCast(fence.vtbl[8])))(fence) >= target_val) return;

    const ev = existing_event orelse (kernel32.CreateEventA(null, 0, 0, null) orelse return error.Dx12DispatchFailed);
    defer if (existing_event == null) {
        _ = kernel32.CloseHandle(ev);
    };

    var ctx = Win32FenceCtx{ .fence = fence, .event = ev };
    const ops = FenceWaitOps{
        .getCompletedValue = win32GetCompletedValue,
        .setEventOnCompletion = win32SetEventOnCompletion,
        .waitForEvent = win32WaitForEvent,
        .ctx = &ctx,
    };
    return waitForFenceWithOps(target_val, timeout_ms, ops);
}

fn copyAdapterLabel(info: *DeviceInfo, label: []const u8) void {
    const copy_len = @min(label.len, info.name_buf.len);
    info.name_len = copy_len;
    @memcpy(info.name_buf[0..copy_len], label[0..copy_len]);
}

/// Returns an explicit unknown-identity descriptor used when DXGI cannot report adapter details.
pub fn fallbackDeviceInfo() DeviceInfo {
    var info = DeviceInfo{
        .available = true,
        .vendor_id = 0,
        .device_id = 0,
        .device_type = 0,
    };
    copyAdapterLabel(&info, FALLBACK_ADAPTER_LABEL);
    return info;
}

/// Converts a DXGI_ADAPTER_DESC1 record into a DeviceInfo without fabricating vendor or model names.
pub fn deviceInfoFromDxgiDesc(desc: *const DXGI_ADAPTER_DESC1) DeviceInfo {
    const is_sw = (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) != 0;
    var info = DeviceInfo{
        .available = true,
        .vendor_id = desc.VendorId,
        .device_id = desc.DeviceId,
        .device_type = if (is_sw) 4 else 2,
    };

    var utf16_len: usize = 0;
    while (utf16_len < desc.Description.len and desc.Description[utf16_len] != 0) : (utf16_len += 1) {}
    if (utf16_len > 0) {
        var utf8_buf: [256]u8 = @splat(0);
        if (std.unicode.utf16LeToUtf8(&utf8_buf, desc.Description[0..utf16_len])) |n| {
            if (n > 0) {
                copyAdapterLabel(&info, utf8_buf[0..n]);
                return info;
            }
        } else |_| {}
    }

    copyAdapterLabel(&info, FALLBACK_ADAPTER_LABEL);
    return info;
}

/// Selects hardware adapters ahead of software adapters, breaking hardware ties by dedicated VRAM.
pub fn isBetterAdapter(
    has_current: bool,
    current_is_hw: bool,
    current_vram: usize,
    candidate: *const DXGI_ADAPTER_DESC1,
) bool {
    const candidate_is_sw = (candidate.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) != 0;
    if (!has_current) return true;
    if (!candidate_is_sw and !current_is_hw) return true;
    return !candidate_is_sw and current_is_hw and candidate.DedicatedVideoMemory > current_vram;
}

/// Enumerates DXGI adapters and returns the best adapter with its real DXGI identity,
/// falling back to `fallbackDeviceInfo()` when DXGI lookup is unavailable.
pub fn selectDxgiAdapter(h_dxgi: ?*anyopaque) SelectedAdapter {
    var out = SelectedAdapter{
        .adapter = null,
        .info = fallbackDeviceInfo(),
    };
    if (comptime builtin.os.tag != .windows) return out;

    const dxgi_mod = h_dxgi orelse return out;
    const CreateDXGIFactory1Fn = *const fn (*const GUID, *?*ComObj) callconv(.winapi) i32;
    const create_factory: CreateDXGIFactory1Fn = @ptrCast(@alignCast(kernel32.GetProcAddress(dxgi_mod, "CreateDXGIFactory1") orelse return out));

    var factory_opt: ?*ComObj = null;
    if (create_factory(&IID_IDXGIFactory1, &factory_opt) < 0 or factory_opt == null) return out;
    const factory = factory_opt.?;
    defer dx12.comRelease(factory);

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
            dx12.comRelease(adp);
            continue;
        }

        if (isBetterAdapter(out.adapter != null, best_is_hw, best_vram, &desc)) {
            dx12.comRelease(out.adapter);
            out.adapter = adp;
            best_vram = desc.DedicatedVideoMemory;
            best_is_hw = (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) == 0;
            out.info = deviceInfoFromDxgiDesc(&desc);
        } else {
            dx12.comRelease(adp);
        }
    }
    return out;
}
