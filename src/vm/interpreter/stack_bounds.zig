//! Real bounds of the current OS thread's stack on POSIX, for the
//! interpreter's native stack headroom check.
//!
//! The Windows branch of the headroom check has always measured recursion
//! against the real limits of the current thread (GetCurrentThreadStackLimits).
//! The POSIX branch used a fixed 2 MiB budget instead, which cut legitimate
//! deep recursion far below the real limit on threads with larger stacks:
//! the W3C call.wast even/odd assertions at depths 77..200 trapped with
//! CallStackOverflow on Linux while passing on Windows. This module gives
//! POSIX the same measurement: the real bounds of the current thread's
//! stack, with a named reserve kept free above the low bound.
//!
//! Fallback contract: when the platform cannot report the thread bounds,
//! the verdict is not_applicable and the caller keeps its previous
//! fixed-budget behavior. That fallback only covers frames running on the
//! OS thread stack. A frame inside a continuation runs on the
//! continuation's own fiber stack, which lives on the heap, and the caller
//! passes that allocation in: the verdict then measures against the
//! fiber's real bounds and fails closed, because the fixed budget (2 MiB)
//! is larger than the fiber stack itself (1 MiB) and cannot protect it.
//! The ceiling never disappears; it only gets measured instead of guessed
//! where possible.

const std = @import("std");
const builtin = @import("builtin");

/// Native stack bytes that must still be free below the current frame
/// before execution may recurse further. Same value the Windows branch
/// has always enforced against the real thread stack limit.
pub const native_stack_reserve_bytes: usize = 64 * 1024;

pub const HeadroomVerdict = enum {
    /// The frame is on the measured thread stack and at least the reserve
    /// is still free below it.
    ok,
    /// The frame is on the measured thread stack and the reserve is gone:
    /// recursion must stop with a trap before the physical limit.
    overflow,
    /// No measurement applies to this frame; the caller must fall back to
    /// its fixed budget.
    not_applicable,
};

const ThreadStackBounds = struct { low: usize, high: usize };

threadlocal var bounds_cache: ?ThreadStackBounds = null;
threadlocal var bounds_queried: bool = false;

/// Headroom verdict for a frame at `current_sp` on the current thread.
///
/// When `continuation_stack` is the fiber stack allocation of the
/// continuation the frame is executing in, the verdict is measured
/// against that allocation's bounds instead of the thread's. The frame
/// does not run on the OS thread stack at all in that state, so the
/// thread measurement cannot cover it; and a frame outside the fiber's
/// own bounds means that stack is already blown, which fails closed as
/// overflow rather than exempting the frame from measurement. Outside a
/// continuation, a frame outside the reported thread bounds stays
/// not_applicable: the measurement does not cover the frame (a
/// host-provided stack, for example), and the caller's fixed budget
/// remains the guard there.
pub fn posixHeadroomVerdict(current_sp: usize, continuation_stack: ?[]const u8) HeadroomVerdict {
    if (continuation_stack) |stack| {
        if (stack.len > 0) {
            const low = @intFromPtr(stack.ptr);
            return measuredHeadroomVerdict(current_sp, low, low + stack.len);
        }
    }
    const bounds = currentThreadStackBounds() orelse return .not_applicable;
    if (current_sp < bounds.low or current_sp >= bounds.high) return .not_applicable;
    return measuredHeadroomVerdict(current_sp, bounds.low, bounds.high);
}

/// Headroom verdict for a frame at `current_sp` against the known bounds
/// [low, high) of the stack it is executing on. The bounds are not in
/// doubt here: they are the real extent of the executing stack. A frame
/// outside them is not "no measurement applies"; the stack is already
/// blown or the pointer is corrupt, and the verdict fails closed as
/// overflow.
pub fn measuredHeadroomVerdict(current_sp: usize, low: usize, high: usize) HeadroomVerdict {
    if (current_sp < low or current_sp >= high) return .overflow;
    if (current_sp - low < native_stack_reserve_bytes) return .overflow;
    return .ok;
}

/// Real bounds of the current OS thread's stack, or null when the
/// platform cannot report them. The query is cached per thread: on
/// Linux it walks /proc/self/maps, which is far too expensive to run
/// per instruction. A spawned thread's bounds never change; the main
/// thread's stack can only grow downwards, which moves the true low
/// bound below the cached one, so the cache always cuts recursion
/// earlier than the physical limit, never later.
fn currentThreadStackBounds() ?ThreadStackBounds {
    if (bounds_queried) return bounds_cache;
    bounds_queried = true;
    bounds_cache = queryThreadStackBounds();
    return bounds_cache;
}

fn queryThreadStackBounds() ?ThreadStackBounds {
    if (comptime builtin.os.tag == .linux) {
        const LinuxStack = struct {
            extern "c" fn pthread_getattr_np(thread: std.c.pthread_t, attr: *std.c.pthread_attr_t) c_int;
            extern "c" fn pthread_attr_getstack(attr: *const std.c.pthread_attr_t, stackaddr: *?*anyopaque, stacksize: *usize) c_int;
            extern "c" fn getpid() std.c.pid_t;

            fn mainThreadStackLimit() ?usize {
                var rlim: std.os.linux.rlimit = undefined;
                if (std.os.linux.errno(std.os.linux.prlimit(0, .STACK, null, &rlim)) != .SUCCESS) return null;
                if (rlim.cur == std.os.linux.RLIM.INFINITY) return null;
                return std.math.cast(usize, rlim.cur);
            }
        };
        var attr: std.c.pthread_attr_t = undefined;
        if (LinuxStack.pthread_getattr_np(std.c.pthread_self(), &attr) != 0) return null;
        defer _ = std.c.pthread_attr_destroy(&attr);
        var stack_addr: ?*anyopaque = null;
        var stack_size: usize = 0;
        if (LinuxStack.pthread_attr_getstack(&attr, &stack_addr, &stack_size) != 0) return null;
        const addr = stack_addr orelse return null;
        if (stack_size == 0) return null;
        var low = @intFromPtr(addr);
        const high = low + stack_size;
        // The main thread's stack grows on demand up to RLIMIT_STACK.
        // glibc reports that full extent, but musl reports only the
        // pages mapped at startup (128 KiB in the probe), which would
        // cut recursion almost immediately. On the main thread, extend
        // the low bound down to the rlimit: the same extent glibc
        // reports and the kernel enforces (via prlimit64 on 32- and 64-bit).
        if (@as(u64, std.Thread.getCurrentId()) == @as(u64, @intCast(LinuxStack.getpid()))) {
            if (LinuxStack.mainThreadStackLimit()) |limit| {
                if (limit > stack_size and limit <= high) low = high - limit;
            }
        }
        return .{ .low = low, .high = high };
    }
    if (comptime builtin.os.tag == .macos) {
        const DarwinStack = struct {
            extern "c" fn pthread_get_stackaddr_np(thread: std.c.pthread_t) ?*anyopaque;
            extern "c" fn pthread_get_stacksize_np(thread: std.c.pthread_t) usize;
        };
        // pthread_get_stackaddr_np returns the high end of the stack
        // (the end it grows away from); the stack occupies the
        // stacksize bytes below it.
        const addr = DarwinStack.pthread_get_stackaddr_np(std.c.pthread_self()) orelse return null;
        const stack_size = DarwinStack.pthread_get_stacksize_np(std.c.pthread_self());
        if (stack_size == 0) return null;
        const high = @intFromPtr(addr);
        if (high <= stack_size) return null;
        return .{ .low = high - stack_size, .high = high };
    }
    return null;
}

test "measured headroom verdict: frame deep inside the bounds is ok" {
    const low: usize = 0x1000_0000;
    const high: usize = low + 1024 * 1024;
    try std.testing.expectEqual(HeadroomVerdict.ok, measuredHeadroomVerdict(high - 4096, low, high));
    try std.testing.expectEqual(HeadroomVerdict.ok, measuredHeadroomVerdict(low + native_stack_reserve_bytes, low, high));
}

test "measured headroom verdict: frame inside the reserve is overflow" {
    const low: usize = 0x1000_0000;
    const high: usize = low + 1024 * 1024;
    try std.testing.expectEqual(HeadroomVerdict.overflow, measuredHeadroomVerdict(low + native_stack_reserve_bytes - 1, low, high));
    try std.testing.expectEqual(HeadroomVerdict.overflow, measuredHeadroomVerdict(low, low, high));
}

test "measured headroom verdict: frame outside the bounds fails closed" {
    const low: usize = 0x1000_0000;
    const high: usize = low + 1024 * 1024;
    // Below the low bound and at or above the high bound: against the
    // bounds of the stack the frame claims to run on, both are overflow,
    // never not_applicable.
    try std.testing.expectEqual(HeadroomVerdict.overflow, measuredHeadroomVerdict(low - 1, low, high));
    try std.testing.expectEqual(HeadroomVerdict.overflow, measuredHeadroomVerdict(0, low, high));
    try std.testing.expectEqual(HeadroomVerdict.overflow, measuredHeadroomVerdict(high, low, high));
    try std.testing.expectEqual(HeadroomVerdict.overflow, measuredHeadroomVerdict(high + 4096, low, high));
}

test "headroom verdict: a continuation stack is measured against its own bounds" {
    // A fake fiber allocation on the heap: a frame in its middle is not
    // on the OS thread stack, yet the verdict measures it against the
    // allocation and finds real headroom; a frame below the allocation,
    // or inside its reserve, fails closed.
    const stack = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(stack);
    const low = @intFromPtr(stack.ptr);
    const mid = low + stack.len / 2;
    try std.testing.expectEqual(HeadroomVerdict.ok, posixHeadroomVerdict(mid, stack));
    try std.testing.expectEqual(HeadroomVerdict.overflow, posixHeadroomVerdict(low - 1, stack));
    try std.testing.expectEqual(HeadroomVerdict.overflow, posixHeadroomVerdict(low + 1024, stack));
}
