const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../vm.zig");

const MemoryInstance = vm.MemoryInstance;
const Waiter = vm.Waiter;
const threadYield = vm.threadYield;

const win32 = struct {
    extern "kernel32" fn GetModuleHandleA(lpModuleName: ?[*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(hModule: *anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;

    const WaitOnAddressFn = *const fn (
        Address: *const anyopaque,
        CompareAddress: *const anyopaque,
        AddressSize: usize,
        dwMilliseconds: u32,
    ) callconv(.winapi) i32;

    const WakeByAddressSingleFn = *const fn (
        Address: *const anyopaque,
    ) callconv(.winapi) void;

    var wait_on_address: ?WaitOnAddressFn = null;
    var wake_by_address: ?WakeByAddressSingleFn = null;
    var init_state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0);

    fn init() void {
        if (init_state.load(.acquire) == 2) return;
        if (init_state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            var h = GetModuleHandleA("api-ms-win-core-synch-l1-2-0.dll");
            if (h == null) h = GetModuleHandleA("kernelbase.dll");
            if (h == null) h = GetModuleHandleA("kernel32.dll");
            if (h == null) h = LoadLibraryA("synchronization.dll");
            if (h) |mod| {
                if (GetProcAddress(mod, "WaitOnAddress")) |proc| {
                    wait_on_address = @ptrCast(proc);
                }
                if (GetProcAddress(mod, "WakeByAddressSingle")) |proc| {
                    wake_by_address = @ptrCast(proc);
                }
            }
            init_state.store(2, .release);
        } else {
            while (init_state.load(.acquire) != 2) {
                std.atomic.spinLoopHint();
            }
        }
    }
};

fn removeWaiter(state: anytype, waiter: *Waiter) bool {
    state.mutex.lock();
    if (waiter.notified.load(.acquire) != 0) {
        state.mutex.unlock();
        return false;
    }
    var prev: ?*Waiter = null;
    var curr = state.waiters;
    while (curr) |c| {
        if (c == waiter) {
            if (prev) |p| {
                p.next = c.next;
            } else {
                state.waiters = c.next;
            }
            break;
        }
        prev = curr;
        curr = c.next;
    }
    state.mutex.unlock();
    return true;
}

pub fn waitMemory(comptime T: type, mem: *MemoryInstance, address: u64, expected: T, timeout_ns: i64) !i32 {
    const size = @sizeOf(T);
    const actual_timeout = timeout_ns;

    const state = mem.shared_state;
    state.rwlock.lockShared();
    mem.bounds_checker.checkAccess(address, size) catch |err| {
        state.rwlock.unlockShared();
        return err;
    };
    if (address > mem.data.len or size > mem.data.len - address) {
        state.rwlock.unlockShared();
        return error.MemoryOutOfBounds;
    }
    if (address % size != 0) {
        state.rwlock.unlockShared();
        return error.MemoryAddressNotAligned;
    }

    state.mutex.lock();

    const mask = mem.bounds_checker.getSpectreMask(address, size);
    const safe_address = address & mask;
    const safe_offset: usize = @intCast(safe_address);
    if (@intFromPtr(mem.data.ptr + safe_offset) % @alignOf(T) != 0) {
        state.mutex.unlock();
        state.rwlock.unlockShared();
        return error.MemoryAddressNotAligned;
    }
    const ptr: *volatile T = @ptrCast(@alignCast(mem.data.ptr + safe_offset));
    const raw = if (comptime @sizeOf(T) <= @sizeOf(usize) and @sizeOf(T) <= 8)
        @atomicLoad(T, ptr, .seq_cst)
    else if (comptime @sizeOf(T) == 8 and @sizeOf(usize) < 8) blk: {
        // Lock hierarchy: rwlock -> state.mutex -> atomic64_stripes[idx].
        // Released immediately after the load, before enqueuing or blocking.
        const stripe = state.atomic64_stripes.stripe(safe_address);
        stripe.lock();
        defer stripe.unlock();
        break :blk ptr.*;
    } else ptr.*;
    const val = @import("bounds_check.zig").BoundsChecker.fromLittleEndianFor(builtin.cpu.arch.endian(), T, raw);
    if (val != expected) {
        state.mutex.unlock();
        state.rwlock.unlockShared();
        return 1;
    }

    var waiter = Waiter{
        .address = address,
        .notified = std.atomic.Value(u32).init(0),
        .next = state.waiters,
    };
    state.waiters = &waiter;

    state.mutex.unlock();
    state.rwlock.unlockShared();

    const getTimestampNs = struct {
        fn get() i64 {
            if (builtin.os.tag == .freestanding) {
                return 0;
            }
            if (builtin.os.tag == .windows) {
                var counter: std.os.windows.LARGE_INTEGER = undefined;
                var freq: std.os.windows.LARGE_INTEGER = undefined;
                _ = std.os.windows.ntdll.RtlQueryPerformanceCounter(&counter);
                _ = std.os.windows.ntdll.RtlQueryPerformanceFrequency(&freq);
                const c = @as(u128, @intCast(counter));
                const f = @as(u128, @intCast(freq));
                return @intCast(c * 1_000_000_000 / f);
            } else if (builtin.os.tag == .wasi) {
                var ns: std.os.wasi.timestamp_t = undefined;
                _ = std.os.wasi.clock_time_get(.MONOTONIC, 1_000_000, &ns);
                return @intCast(ns);
            } else {
                const timespec = extern struct {
                    tv_sec: isize,
                    tv_nsec: isize,
                };
                var ts: timespec = undefined;
                if (std.c.clock_gettime(std.posix.CLOCK.MONOTONIC, @ptrCast(&ts)) == 0) {
                    return @as(i64, @intCast(ts.tv_sec)) * 1_000_000_000 + @as(i64, @intCast(ts.tv_nsec));
                }
                return 0;
            }
        }
    }.get;

    const start_time = getTimestampNs();
    while (waiter.notified.load(.acquire) == 0) {
        if (actual_timeout >= 0) {
            const now = getTimestampNs();
            if (now - start_time >= actual_timeout) {
                if (!removeWaiter(state, &waiter)) return 0;
                return 2;
            }
        }

        if (comptime builtin.os.tag == .windows) {
            win32.init();
            if (win32.wait_on_address) |wait_fn| {
                const expected_val: u32 = 0;
                const ms: u32 = if (actual_timeout < 0)
                    0xFFFFFFFF
                else blk: {
                    const now = getTimestampNs();
                    const elapsed = now - start_time;
                    if (elapsed >= actual_timeout) break :blk 0;
                    const remaining = actual_timeout - elapsed;
                    const remaining_ms = @as(u64, @intCast(remaining)) / 1_000_000;
                    break :blk @intCast(@min(std.math.maxInt(u32), @max(1, remaining_ms)));
                };
                if (ms == 0) {
                    if (!removeWaiter(state, &waiter)) return 0;
                    return 2;
                }
                _ = wait_fn(&waiter.notified.raw, &expected_val, @sizeOf(u32), ms);
            } else {
                std.Thread.yield() catch {};
            }
        } else if (comptime builtin.os.tag == .linux) {
            const timespec = extern struct {
                sec: isize,
                nsec: isize,
            };
            var ts: timespec = undefined;
            var timed_out_early = false;
            const ts_ptr: ?*const timespec = if (actual_timeout >= 0) blk: {
                const now = getTimestampNs();
                const elapsed = now - start_time;
                if (elapsed >= actual_timeout) {
                    timed_out_early = true;
                    break :blk null;
                }
                const remaining = actual_timeout - elapsed;
                const rem_u: u64 = @intCast(remaining);
                ts.sec = @intCast(rem_u / 1_000_000_000);
                ts.nsec = @intCast(rem_u % 1_000_000_000);
                break :blk &ts;
            } else null;

            if (timed_out_early) {
                if (!removeWaiter(state, &waiter)) return 0;
                return 2;
            }

            _ = std.os.linux.syscall6(
                .futex,
                @intFromPtr(&waiter.notified.raw),
                0, // FUTEX_WAIT
                0, // expected
                if (ts_ptr) |p| @intFromPtr(p) else 0,
                0,
                0,
            );
        } else {
            if (comptime builtin.os.tag != .freestanding and builtin.os.tag != .wasi) {
                const req: std.c.timespec = .{ .sec = 0, .nsec = 50_000 };
                _ = std.c.nanosleep(&req, null);
            } else {
                threadYield();
            }
        }
    }

    return 0;
}

pub fn notifyMemory(mem: *MemoryInstance, address: u64, count: i32) !i32 {
    const state = mem.shared_state;
    state.rwlock.lockShared();
    defer state.rwlock.unlockShared();

    try mem.bounds_checker.checkAccess(address, 4);
    if (address % 4 != 0) return error.MemoryAddressNotAligned;

    state.mutex.lock();
    defer state.mutex.unlock();

    var woken_count: i32 = 0;
    const max_wake = if (count < 0) std.math.maxInt(i32) else count;
    if (max_wake == 0) return 0;

    var prev: ?*Waiter = null;
    var curr = state.waiters;
    while (curr) |c| {
        if (c.address == address and woken_count < max_wake) {
            const next_waiter = c.next;
            if (prev) |p| {
                p.next = next_waiter;
            } else {
                state.waiters = next_waiter;
            }
            curr = next_waiter;
            c.notified.store(1, .release);
            if (comptime builtin.os.tag == .windows) {
                win32.init();
                if (win32.wake_by_address) |wake_fn| {
                    wake_fn(&c.notified.raw);
                }
            } else if (comptime builtin.os.tag == .linux) {
                _ = std.os.linux.syscall6(
                    .futex,
                    @intFromPtr(&c.notified.raw),
                    1, // FUTEX_WAKE
                    1,
                    0,
                    0,
                    0,
                );
            }
            woken_count += 1;
        } else {
            prev = curr;
            curr = c.next;
        }
    }

    return woken_count;
}
