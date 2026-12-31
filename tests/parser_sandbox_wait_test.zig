const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const parser_sandbox = zygos.parser_sandbox;

const FakeTerminateState = struct {
    terminate_ok: bool = true,
    wait_rc: u32 = parser_sandbox.WAIT_OBJECT_0,
    terminate_calls: usize = 0,
    wait_calls: usize = 0,

    fn terminate(raw: ?*anyopaque) bool {
        const self: *FakeTerminateState = @ptrCast(@alignCast(raw.?));
        self.terminate_calls += 1;
        return self.terminate_ok;
    }

    fn wait(raw: ?*anyopaque, _: u32) u32 {
        const self: *FakeTerminateState = @ptrCast(@alignCast(raw.?));
        self.wait_calls += 1;
        return self.wait_rc;
    }

    fn ops(self: *FakeTerminateState) parser_sandbox.WindowsTerminateOps {
        return .{
            .terminateThread = terminate,
            .waitForThread = wait,
            .ctx = self,
        };
    }
};

test "parser sandbox checkWindowsThreadWait accepts only WAIT_OBJECT_0" {
    try parser_sandbox.checkWindowsThreadWait(parser_sandbox.WAIT_OBJECT_0);
    try std.testing.expectError(
        error.WaitTimeout,
        parser_sandbox.checkWindowsThreadWait(parser_sandbox.WAIT_TIMEOUT),
    );
    try std.testing.expectError(
        error.WaitFailed,
        parser_sandbox.checkWindowsThreadWait(parser_sandbox.WAIT_FAILED),
    );
    try std.testing.expectError(
        error.WaitFailed,
        parser_sandbox.checkWindowsThreadWait(parser_sandbox.WAIT_ABANDONED),
    );
    try std.testing.expectError(
        error.WaitFailed,
        parser_sandbox.checkWindowsThreadWait(0x1234),
    );
}

test "parser sandbox terminateWindowsWorkerWithOps and context release guard reject unconfirmed exits" {
    var term_fail = FakeTerminateState{ .terminate_ok = false, .wait_rc = parser_sandbox.WAIT_OBJECT_0 };
    var completed = std.atomic.Value(u32).init(0);
    try std.testing.expectError(
        error.TerminateThreadFailed,
        parser_sandbox.shouldReleaseWorkerContextAfterTerminate(&completed, 500, term_fail.ops()),
    );
    try std.testing.expectEqual(@as(usize, 1), term_fail.terminate_calls);
    try std.testing.expectEqual(@as(usize, 0), term_fail.wait_calls);

    var timed_out = FakeTerminateState{ .terminate_ok = true, .wait_rc = parser_sandbox.WAIT_TIMEOUT };
    try std.testing.expectError(
        error.WaitTimeout,
        parser_sandbox.shouldReleaseWorkerContextAfterTerminate(&completed, 500, timed_out.ops()),
    );
    try std.testing.expectEqual(@as(usize, 1), timed_out.wait_calls);

    var wait_failed = FakeTerminateState{ .terminate_ok = true, .wait_rc = parser_sandbox.WAIT_FAILED };
    try std.testing.expectError(
        error.WaitFailed,
        parser_sandbox.shouldReleaseWorkerContextAfterTerminate(&completed, 500, wait_failed.ops()),
    );

    var abandoned = FakeTerminateState{ .terminate_ok = true, .wait_rc = parser_sandbox.WAIT_ABANDONED };
    try std.testing.expectError(
        error.WaitFailed,
        parser_sandbox.shouldReleaseWorkerContextAfterTerminate(&completed, 500, abandoned.ops()),
    );

    var ok_uncompleted = FakeTerminateState{ .terminate_ok = true, .wait_rc = parser_sandbox.WAIT_OBJECT_0 };
    completed.store(0, .release);
    try std.testing.expect(try parser_sandbox.shouldReleaseWorkerContextAfterTerminate(&completed, 500, ok_uncompleted.ops()));

    var ok_already_completed = FakeTerminateState{ .terminate_ok = true, .wait_rc = parser_sandbox.WAIT_OBJECT_0 };
    completed.store(1, .release);
    try std.testing.expect(!try parser_sandbox.shouldReleaseWorkerContextAfterTerminate(&completed, 500, ok_already_completed.ops()));
}

test "parser sandbox Windows WaitForSingleObject integration confirms real timeout and completion" {
    if (comptime builtin.os.tag != .windows) {
        var non_win_timeout = FakeTerminateState{ .terminate_ok = true, .wait_rc = parser_sandbox.WAIT_TIMEOUT };
        var completed = std.atomic.Value(u32).init(0);
        try std.testing.expectError(
            error.WaitTimeout,
            parser_sandbox.shouldReleaseWorkerContextAfterTerminate(&completed, 1, non_win_timeout.ops()),
        );
        return;
    }

    const kernel32 = struct {
        extern "kernel32" fn CreateEventA(lpEventAttributes: ?*anyopaque, bManualReset: i32, bInitialState: i32, lpName: ?[*:0]const u8) callconv(.winapi) ?std.os.windows.HANDLE;
        extern "kernel32" fn SetEvent(hEvent: std.os.windows.HANDLE) callconv(.winapi) i32;
        extern "kernel32" fn WaitForSingleObject(hHandle: std.os.windows.HANDLE, dwMilliseconds: std.os.windows.DWORD) callconv(.winapi) std.os.windows.DWORD;
        extern "kernel32" fn CloseHandle(hObject: std.os.windows.HANDLE) callconv(.winapi) i32;
    };

    const WinEventCtx = struct {
        event: std.os.windows.HANDLE,

        fn terminate(_: ?*anyopaque) bool {
            return true;
        }

        fn wait(raw: ?*anyopaque, ms: u32) u32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return kernel32.WaitForSingleObject(self.event, ms);
        }
    };

    const ev = kernel32.CreateEventA(null, 0, 0, null) orelse return error.OutOfMemory;
    defer _ = kernel32.CloseHandle(ev);

    var ctx = WinEventCtx{ .event = ev };
    const ops = parser_sandbox.WindowsTerminateOps{
        .terminateThread = WinEventCtx.terminate,
        .waitForThread = WinEventCtx.wait,
        .ctx = &ctx,
    };

    var completed = std.atomic.Value(u32).init(0);
    try std.testing.expectError(
        error.WaitTimeout,
        parser_sandbox.shouldReleaseWorkerContextAfterTerminate(&completed, 1, ops),
    );

    try std.testing.expect(kernel32.SetEvent(ev) != 0);
    completed.store(0, .release);
    try std.testing.expect(try parser_sandbox.shouldReleaseWorkerContextAfterTerminate(&completed, 100, ops));

    try std.testing.expect(kernel32.SetEvent(ev) != 0);
    completed.store(1, .release);
    try std.testing.expect(!try parser_sandbox.shouldReleaseWorkerContextAfterTerminate(&completed, 100, ops));
}
