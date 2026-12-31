const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const parser_sandbox = zygos.parser_sandbox;

const FakeWaitState = struct {
    outcomes: []const parser_sandbox.PosixWaitOutcome,
    final_status: i32 = 0,
    calls: usize = 0,

    fn waitOnce(raw: ?*anyopaque, _: i32, out_status: *i32) parser_sandbox.PosixWaitOutcome {
        const self: *FakeWaitState = @ptrCast(@alignCast(raw.?));
        const idx = self.calls;
        self.calls += 1;
        const outcome = self.outcomes[idx];
        if (outcome == .reaped) {
            out_status.* = self.final_status;
        }
        return outcome;
    }

    fn ops(self: *FakeWaitState) parser_sandbox.PosixReapOps {
        return .{ .waitOnce = waitOnce, .ctx = self };
    }
};

test "parser sandbox reapPosixChildWithOps retries EINTR and rejects unconfirmed reaping" {
    var status: i32 = 0;

    var immediate = FakeWaitState{
        .outcomes = &.{.{ .reaped = 42 }},
        .final_status = 9,
    };
    try parser_sandbox.reapPosixChildWithOps(42, &status, immediate.ops());
    try std.testing.expectEqual(@as(usize, 1), immediate.calls);
    try std.testing.expectEqual(@as(i32, 9), status);

    status = 0;
    var retried = FakeWaitState{
        .outcomes = &.{ .interrupted, .interrupted, .interrupted, .{ .reaped = 77 } },
        .final_status = 137,
    };
    try parser_sandbox.reapPosixChildWithOps(77, &status, retried.ops());
    try std.testing.expectEqual(@as(usize, 4), retried.calls);
    try std.testing.expectEqual(@as(i32, 137), status);

    var failed = FakeWaitState{
        .outcomes = &.{.failed},
    };
    try std.testing.expectError(
        error.SandboxWaitFailed,
        parser_sandbox.reapPosixChildWithOps(77, &status, failed.ops()),
    );
    try std.testing.expectEqual(@as(usize, 1), failed.calls);

    var eintr_then_fail = FakeWaitState{
        .outcomes = &.{ .interrupted, .failed },
    };
    try std.testing.expectError(
        error.SandboxWaitFailed,
        parser_sandbox.reapPosixChildWithOps(77, &status, eintr_then_fail.ops()),
    );
    try std.testing.expectEqual(@as(usize, 2), eintr_then_fail.calls);

    var wrong_pid = FakeWaitState{
        .outcomes = &.{.{ .reaped = 99 }},
    };
    try std.testing.expectError(
        error.SandboxWaitFailed,
        parser_sandbox.reapPosixChildWithOps(77, &status, wrong_pid.ops()),
    );
    try std.testing.expectEqual(@as(usize, 1), wrong_pid.calls);
}

test "parser sandbox reapPosixChild reaps killed child and propagates ECHILD on POSIX" {
    var status: i32 = 0;
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) {
        try std.testing.expectError(
            error.SandboxWaitFailed,
            parser_sandbox.reapPosixChild(1, &status),
        );
        return;
    }

    const pid: std.posix.pid_t = if (comptime builtin.link_libc)
        std.c.fork()
    else
        @as(std.posix.pid_t, @bitCast(@as(u32, @truncate(std.os.linux.fork()))));
    try std.testing.expect(pid >= 0);

    if (pid == 0) {
        while (true) {
            std.atomic.spinLoopHint();
        }
    }

    try std.posix.kill(pid, std.posix.SIG.KILL);
    try parser_sandbox.reapPosixChild(pid, &status);

    const status_u32: u32 = @bitCast(status);
    try std.testing.expect(std.posix.W.IFSIGNALED(status_u32));
    try std.testing.expectEqual(std.posix.SIG.KILL, std.posix.W.TERMSIG(status_u32));

    // Reaping the same PID a second time yields ECHILD from the kernel.
    try std.testing.expectError(
        error.SandboxWaitFailed,
        parser_sandbox.reapPosixChild(pid, &status),
    );
}

test "parser sandbox OopSandboxManager timeout reaps child on POSIX" {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) {
        return;
    }

    const allocator = std.testing.allocator;
    var oop = try parser_sandbox.OopSandboxManager.init(allocator, 16 * 1024 * 1024, 150);
    defer oop.deinit();

    const infinite_worker = struct {
        fn run() !void {
            while (true) {
                std.atomic.spinLoopHint();
            }
        }
    }.run;

    try std.testing.expectError(error.SandboxTimeout, oop.executeWorker(infinite_worker, .{}));
}
