const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const dx12_cache = zygos.dx12_cache;
const sync_identity = dx12_cache.sync_identity;

const FakeFenceState = struct {
    completed_before: u64,
    completed_after: u64,
    set_event_ok: bool = true,
    wait_rc: u32 = sync_identity.WAIT_OBJECT_0,
    reads: usize = 0,
    set_event_calls: usize = 0,
    wait_calls: usize = 0,

    fn getCompleted(raw: ?*anyopaque) u64 {
        const self: *FakeFenceState = @ptrCast(@alignCast(raw.?));
        defer self.reads += 1;
        return if (self.reads == 0) self.completed_before else self.completed_after;
    }

    fn setEvent(raw: ?*anyopaque, _: u64) bool {
        const self: *FakeFenceState = @ptrCast(@alignCast(raw.?));
        self.set_event_calls += 1;
        return self.set_event_ok;
    }

    fn waitEvent(raw: ?*anyopaque, _: u32) u32 {
        const self: *FakeFenceState = @ptrCast(@alignCast(raw.?));
        self.wait_calls += 1;
        return self.wait_rc;
    }

    fn ops(self: *FakeFenceState) sync_identity.FenceWaitOps {
        return .{
            .getCompletedValue = getCompleted,
            .setEventOnCompletion = setEvent,
            .waitForEvent = waitEvent,
            .ctx = self,
        };
    }
};

fn encodeUtf16Z(dst: *[128]u16, text: []const u8) void {
    @memset(dst, 0);
    _ = std.unicode.utf8ToUtf16Le(dst[0 .. dst.len - 1], text) catch unreachable;
}

test "DX12 fence wait checkFenceWaitResult rejects timeout, failure, abandoned, and stale wakeups" {
    try sync_identity.checkFenceWaitResult(sync_identity.WAIT_OBJECT_0, 5, 5);
    try sync_identity.checkFenceWaitResult(sync_identity.WAIT_OBJECT_0, 7, 5);
    try std.testing.expectError(
        error.Dx12FenceWaitFailed,
        sync_identity.checkFenceWaitResult(sync_identity.WAIT_OBJECT_0, 4, 5),
    );
    try std.testing.expectError(
        error.Dx12FenceTimeout,
        sync_identity.checkFenceWaitResult(sync_identity.WAIT_TIMEOUT, 0, 1),
    );
    try std.testing.expectError(
        error.Dx12FenceWaitFailed,
        sync_identity.checkFenceWaitResult(sync_identity.WAIT_FAILED, 0, 1),
    );
    try std.testing.expectError(
        error.Dx12FenceWaitFailed,
        sync_identity.checkFenceWaitResult(sync_identity.WAIT_ABANDONED, 0, 1),
    );
    try std.testing.expectError(
        error.Dx12FenceWaitFailed,
        sync_identity.checkFenceWaitResult(0x1234, 10, 1),
    );
}

test "DX12 waitForFenceWithOps propagates every wait failure and skips wait when already complete" {
    var done = FakeFenceState{ .completed_before = 3, .completed_after = 3 };
    try sync_identity.waitForFenceWithOps(3, 100, done.ops());
    try std.testing.expectEqual(@as(usize, 0), done.set_event_calls);
    try std.testing.expectEqual(@as(usize, 0), done.wait_calls);

    var ok = FakeFenceState{ .completed_before = 0, .completed_after = 1, .wait_rc = sync_identity.WAIT_OBJECT_0 };
    try sync_identity.waitForFenceWithOps(1, 100, ok.ops());
    try std.testing.expectEqual(@as(usize, 1), ok.set_event_calls);
    try std.testing.expectEqual(@as(usize, 1), ok.wait_calls);

    var set_fail = FakeFenceState{ .completed_before = 0, .completed_after = 0, .set_event_ok = false };
    try std.testing.expectError(error.Dx12DispatchFailed, sync_identity.waitForFenceWithOps(1, 100, set_fail.ops()));
    try std.testing.expectEqual(@as(usize, 0), set_fail.wait_calls);

    var timed_out = FakeFenceState{ .completed_before = 0, .completed_after = 0, .wait_rc = sync_identity.WAIT_TIMEOUT };
    try std.testing.expectError(error.Dx12FenceTimeout, sync_identity.waitForFenceWithOps(1, 100, timed_out.ops()));

    var wait_failed = FakeFenceState{ .completed_before = 0, .completed_after = 0, .wait_rc = sync_identity.WAIT_FAILED };
    try std.testing.expectError(error.Dx12FenceWaitFailed, sync_identity.waitForFenceWithOps(1, 100, wait_failed.ops()));

    var abandoned = FakeFenceState{ .completed_before = 0, .completed_after = 0, .wait_rc = sync_identity.WAIT_ABANDONED };
    try std.testing.expectError(error.Dx12FenceWaitFailed, sync_identity.waitForFenceWithOps(1, 100, abandoned.ops()));

    var stale = FakeFenceState{ .completed_before = 0, .completed_after = 0, .wait_rc = sync_identity.WAIT_OBJECT_0 };
    try std.testing.expectError(error.Dx12FenceWaitFailed, sync_identity.waitForFenceWithOps(1, 100, stale.ops()));
}

test "DX12 waitForFence uses real Win32 event wait on Windows and rejects on non-Windows" {
    const ObjPtr = @typeInfo(@FieldType(sync_identity.SelectedAdapter, "adapter")).optional.child;
    const ComObj = std.meta.Child(ObjPtr);
    if (comptime builtin.os.tag != .windows) {
        var dummy_vtbl: [10]*const anyopaque = undefined;
        var fake_obj = ComObj{ .vtbl = &dummy_vtbl };
        try std.testing.expectError(
            error.Dx12FenceWaitFailed,
            sync_identity.waitForFence(&fake_obj, 1, null, 1),
        );
        return;
    }

    const kernel32 = struct {
        pub extern "kernel32" fn CreateEventA(lpEventAttributes: ?*anyopaque, bManualReset: i32, bInitialState: i32, lpName: ?[*:0]const u8) callconv(.winapi) ?*anyopaque;
        pub extern "kernel32" fn SetEvent(hEvent: *anyopaque) callconv(.winapi) i32;
        pub extern "kernel32" fn CloseHandle(hObject: *anyopaque) callconv(.winapi) i32;
    };

    const MockFence = struct {
        var value: u64 = 0;

        fn getCompleted(_: ObjPtr) callconv(.winapi) u64 {
            return value;
        }

        fn setEventOnCompletion(_: ObjPtr, _: u64, _: *anyopaque) callconv(.winapi) i32 {
            return 0;
        }

        fn noop(_: ObjPtr) callconv(.winapi) u32 {
            return 0;
        }
    };

    var vtbl = [_]*const anyopaque{
        @ptrCast(&MockFence.noop),
        @ptrCast(&MockFence.noop),
        @ptrCast(&MockFence.noop),
        @ptrCast(&MockFence.noop),
        @ptrCast(&MockFence.noop),
        @ptrCast(&MockFence.noop),
        @ptrCast(&MockFence.noop),
        @ptrCast(&MockFence.noop),
        @ptrCast(&MockFence.getCompleted),
        @ptrCast(&MockFence.setEventOnCompletion),
    };
    var fence_obj = ComObj{ .vtbl = &vtbl };

    const ev = kernel32.CreateEventA(null, 0, 0, null) orelse return error.OutOfMemory;
    defer _ = kernel32.CloseHandle(ev);

    MockFence.value = 0;
    try std.testing.expectError(error.Dx12FenceTimeout, sync_identity.waitForFence(&fence_obj, 1, ev, 1));

    try std.testing.expect(kernel32.SetEvent(ev) != 0);
    MockFence.value = 0;
    try std.testing.expectError(error.Dx12FenceWaitFailed, sync_identity.waitForFence(&fence_obj, 1, ev, 100));

    try std.testing.expect(kernel32.SetEvent(ev) != 0);
    MockFence.value = 1;
    try sync_identity.waitForFence(&fence_obj, 1, ev, 100);
}

test "DXGI identity fallback is honest and never fabricates vendor or device IDs" {
    const fb = sync_identity.fallbackDeviceInfo();
    try std.testing.expect(fb.available);
    try std.testing.expectEqual(@as(u32, 0), fb.vendor_id);
    try std.testing.expectEqual(@as(u32, 0), fb.device_id);
    try std.testing.expectEqual(@as(u32, 0), fb.device_type);
    try std.testing.expectEqualStrings(sync_identity.FALLBACK_ADAPTER_LABEL, fb.name());
    try std.testing.expect(fb.vendor_id != 0x1002);
    try std.testing.expect(fb.device_id != 0x73bf);
    try std.testing.expect(!std.mem.eql(u8, fb.name(), "DirectX 12 Hardware GPU"));
    try std.testing.expect(!std.mem.eql(u8, fb.name(), "DirectX 12 Persistent GPU"));

    const null_sel = sync_identity.selectDxgiAdapter(null);
    try std.testing.expect(null_sel.adapter == null);
    try std.testing.expectEqual(@as(u32, 0), null_sel.info.vendor_id);
    try std.testing.expectEqual(@as(u32, 0), null_sel.info.device_id);
    try std.testing.expectEqual(@as(u32, 0), null_sel.info.device_type);
    try std.testing.expectEqualStrings(sync_identity.FALLBACK_ADAPTER_LABEL, null_sel.info.name());
}

test "DXGI identity conversion and adapter preference preserve real metadata" {
    var hw_desc = sync_identity.DXGI_ADAPTER_DESC1{
        .VendorId = 0x10DE,
        .DeviceId = 0x2684,
        .DedicatedVideoMemory = 24 * 1024 * 1024 * 1024,
        .Flags = 0,
    };
    encodeUtf16Z(&hw_desc.Description, "NVIDIA GeForce RTX 4090");
    const hw_info = sync_identity.deviceInfoFromDxgiDesc(&hw_desc);
    try std.testing.expect(hw_info.available);
    try std.testing.expectEqual(@as(u32, 0x10DE), hw_info.vendor_id);
    try std.testing.expectEqual(@as(u32, 0x2684), hw_info.device_id);
    try std.testing.expectEqual(@as(u32, 2), hw_info.device_type);
    try std.testing.expectEqualStrings("NVIDIA GeForce RTX 4090", hw_info.name());

    var sw_desc = sync_identity.DXGI_ADAPTER_DESC1{
        .VendorId = 0x1414,
        .DeviceId = 0x008c,
        .DedicatedVideoMemory = 0,
        .Flags = sync_identity.DXGI_ADAPTER_FLAG_SOFTWARE,
    };
    encodeUtf16Z(&sw_desc.Description, "Microsoft Basic Render Driver");
    const sw_info = sync_identity.deviceInfoFromDxgiDesc(&sw_desc);
    try std.testing.expectEqual(@as(u32, 0x1414), sw_info.vendor_id);
    try std.testing.expectEqual(@as(u32, 0x008c), sw_info.device_id);
    try std.testing.expectEqual(@as(u32, 4), sw_info.device_type);
    try std.testing.expectEqualStrings("Microsoft Basic Render Driver", sw_info.name());

    var unnamed_desc = sync_identity.DXGI_ADAPTER_DESC1{
        .VendorId = 0x8086,
        .DeviceId = 0x56A0,
        .Flags = 0,
    };
    const unnamed_info = sync_identity.deviceInfoFromDxgiDesc(&unnamed_desc);
    try std.testing.expectEqual(@as(u32, 0x8086), unnamed_info.vendor_id);
    try std.testing.expectEqual(@as(u32, 0x56A0), unnamed_info.device_id);
    try std.testing.expectEqualStrings(sync_identity.FALLBACK_ADAPTER_LABEL, unnamed_info.name());

    try std.testing.expect(sync_identity.isBetterAdapter(false, false, 0, &sw_desc));
    try std.testing.expect(sync_identity.isBetterAdapter(true, false, 0, &hw_desc));
    try std.testing.expect(!sync_identity.isBetterAdapter(true, true, 16 * 1024 * 1024 * 1024, &sw_desc));
    var bigger_hw = hw_desc;
    bigger_hw.DedicatedVideoMemory = 48 * 1024 * 1024 * 1024;
    try std.testing.expect(sync_identity.isBetterAdapter(true, true, hw_desc.DedicatedVideoMemory, &bigger_hw));
    try std.testing.expect(!sync_identity.isBetterAdapter(true, true, bigger_hw.DedicatedVideoMemory, &hw_desc));
}

test "Live DXGI adapter identity matches PersistentDx12Runner on Windows" {
    const allocator = std.testing.allocator;
    if (comptime builtin.os.tag != .windows) {
        try std.testing.expectError(error.Dx12Unavailable, dx12_cache.PersistentDx12Runner.init(allocator));
        return;
    }

    const kernel32 = struct {
        pub extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
        pub extern "kernel32" fn FreeLibrary(hLibModule: *anyopaque) callconv(.winapi) i32;
    };

    const h_dxgi = kernel32.LoadLibraryA("dxgi.dll") orelse return error.SkipZigTest;
    defer _ = kernel32.FreeLibrary(h_dxgi);

    const selected = sync_identity.selectDxgiAdapter(h_dxgi);
    defer if (selected.adapter) |adp| {
        const ReleaseFn = *const fn (@TypeOf(adp)) callconv(.winapi) u32;
        _ = @as(ReleaseFn, @ptrCast(@alignCast(adp.vtbl[2])))(adp);
    };

    try std.testing.expect(selected.adapter != null);
    try std.testing.expect(selected.info.vendor_id != 0);
    try std.testing.expect(selected.info.name().len > 0);
    try std.testing.expect(!std.mem.eql(u8, selected.info.name(), "DirectX 12 Hardware GPU"));
    try std.testing.expect(!std.mem.eql(u8, selected.info.name(), "DirectX 12 Persistent GPU"));

    var runner = dx12_cache.PersistentDx12Runner.init(allocator) catch return error.SkipZigTest;
    defer runner.deinit();

    try std.testing.expectEqual(selected.info.vendor_id, runner.device_info.vendor_id);
    try std.testing.expectEqual(selected.info.device_id, runner.device_info.device_id);
    try std.testing.expectEqual(selected.info.device_type, runner.device_info.device_type);
    try std.testing.expectEqualStrings(selected.info.name(), runner.device_info.name());
}
