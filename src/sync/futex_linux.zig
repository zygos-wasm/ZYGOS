//! Linux futex syscall wrapper supporting both legacy `SYS.futex` and
//! Y2038-clean `SYS.futex_time64` (e.g. riscv32-linux-musl).
//!
//! On architectures without `SYS.futex`, the kernel exposes `SYS.futex_time64`,
//! which requires a 64-bit `Timespec64` (`__kernel_timespec`: two `i64` fields).
//! Null timeouts pass 0; non-null timeouts are always converted explicitly to the
//! syscall's expected timespec layout and never reinterpreted.

const std = @import("std");
const builtin = @import("builtin");

pub const FUTEX_WAIT: usize = 0;
pub const FUTEX_WAKE: usize = 1;
pub const FUTEX_WAIT_BITSET: usize = 9;
pub const FUTEX_BITSET_MATCH_ANY: usize = 0xffffffff;

/// Relative or absolute timeout in seconds and nanoseconds (always 64-bit).
pub const Timeout = struct {
    sec: i64,
    nsec: i64,
};

/// Linux `__kernel_timespec` for `SYS.futex_time64` (always 64-bit fields).
pub const Timespec64 = extern struct {
    sec: i64,
    nsec: i64,
};

/// Legacy `struct timespec` for `SYS.futex` (`isize` fields matching kernel `long`).
const LegacyTimespec = extern struct {
    sec: isize,
    nsec: isize,
};

pub const use_time64: bool = builtin.os.tag == .linux and !@hasField(std.os.linux.SYS, "futex");

const futex_sys = if (builtin.os.tag == .linux)
    (if (@hasField(std.os.linux.SYS, "futex")) std.os.linux.SYS.futex else std.os.linux.SYS.futex_time64)
else
    void;

/// Wait on a 32-bit futex word with optional relative timeout.
/// Returns the raw Linux syscall return value (check with `std.os.linux.errno(rc)`).
pub fn wait(addr: *const u32, expected: u32, timeout: ?Timeout) usize {
    return waitOp(addr, FUTEX_WAIT, expected, timeout, 0);
}

/// Wait on a 32-bit futex word with `FUTEX_WAIT_BITSET` and optional absolute timeout.
pub fn waitBitset(addr: *const u32, expected: u32, abs_timeout: ?Timeout, bitset: usize) usize {
    return waitOp(addr, FUTEX_WAIT_BITSET, expected, abs_timeout, bitset);
}

fn waitOp(addr: *const u32, op: usize, expected: u32, timeout: ?Timeout, val3: usize) usize {
    if (comptime builtin.os.tag != .linux) @compileError("futex_linux is Linux-only");
    if (comptime use_time64) {
        var ts64: Timespec64 = undefined;
        const ts_ptr: usize = if (timeout) |t| blk: {
            ts64 = .{ .sec = t.sec, .nsec = t.nsec };
            break :blk @intFromPtr(&ts64);
        } else 0;
        return std.os.linux.syscall6(futex_sys, @intFromPtr(addr), op, expected, ts_ptr, 0, val3);
    } else {
        var ts: LegacyTimespec = undefined;
        const ts_ptr: usize = if (timeout) |t| blk: {
            ts = .{
                .sec = std.math.lossyCast(isize, t.sec),
                .nsec = std.math.lossyCast(isize, t.nsec),
            };
            break :blk @intFromPtr(&ts);
        } else 0;
        return std.os.linux.syscall6(futex_sys, @intFromPtr(addr), op, expected, ts_ptr, 0, val3);
    }
}

/// Wake up to `count` waiters on a 32-bit futex word.
/// Returns the raw Linux syscall return value (number of woken waiters on success).
pub fn wake(addr: *const u32, count: usize) usize {
    if (comptime builtin.os.tag != .linux) @compileError("futex_linux is Linux-only");
    return std.os.linux.syscall6(futex_sys, @intFromPtr(addr), FUTEX_WAKE, count, 0, 0, 0);
}

test "futex_linux timespec64 layout, relative timeout ETIMEDOUT, and cross-thread wake" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;

    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Timespec64));
    if (comptime builtin.cpu.arch == .riscv32) {
        try std.testing.expect(use_time64);
    }

    // 1. Relative timeout must return ETIMEDOUT (not EINVAL, proving timespec64 ABI).
    var word = std.atomic.Value(u32).init(0);
    const rc = wait(&word.raw, 0, .{ .sec = 0, .nsec = 5_000_000 });
    const err = std.os.linux.errno(rc);
    try std.testing.expectEqual(std.os.linux.E.TIMEDOUT, err);

    // 2. Absolute timeout via FUTEX_WAIT_BITSET must return ETIMEDOUT (proving timespec64 ABI on bitset path).
    var now_ts: std.c.timespec = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.clock_gettime(std.posix.CLOCK.MONOTONIC, &now_ts));
    const deadline_ns: i128 = @as(i128, @intCast(now_ts.sec)) * 1_000_000_000 +
        @as(i128, @intCast(now_ts.nsec)) + 5_000_000;
    const rc_bitset = waitBitset(
        &word.raw,
        0,
        .{
            .sec = @intCast(@divTrunc(deadline_ns, 1_000_000_000)),
            .nsec = @intCast(@rem(deadline_ns, 1_000_000_000)),
        },
        FUTEX_BITSET_MATCH_ANY,
    );
    try std.testing.expectEqual(std.os.linux.E.TIMEDOUT, std.os.linux.errno(rc_bitset));

    // 3. Mismatched expected value must return EAGAIN immediately.
    const rc_again = wait(&word.raw, 99, null);
    try std.testing.expectEqual(std.os.linux.E.AGAIN, std.os.linux.errno(rc_again));

    // 4. Cross-thread wait + wake must unblock cleanly.
    const Ctx = struct {
        flag: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        woke: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

        fn run(self: *@This()) void {
            while (self.flag.load(.acquire) == 0) {
                _ = wait(&self.flag.raw, 0, .{ .sec = 2, .nsec = 0 });
            }
            self.woke.store(1, .release);
        }
    };
    var ctx = Ctx{};
    const t = try std.Thread.spawn(.{}, Ctx.run, .{&ctx});
    // Briefly wait for worker to enter futex wait, then wake it.
    var ts: std.c.timespec = .{ .sec = 0, .nsec = 5_000_000 };
    _ = std.c.nanosleep(&ts, null);
    ctx.flag.store(1, .release);
    _ = wake(&ctx.flag.raw, 1);
    t.join();
    try std.testing.expectEqual(@as(u32, 1), ctx.woke.load(.acquire));
}
