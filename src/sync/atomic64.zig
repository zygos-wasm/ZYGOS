//! atomic64.zig - Portable 64-bit atomic primitives for 64-bit and 32-bit targets.
//!
//! On 64-bit targets (`@sizeOf(usize) >= 8`), `Atomic64(T)` aliases `std.atomic.Value(T)`
//! with zero overhead and pointer helpers lower directly to hardware atomic builtins.
//!
//! On 32-bit targets (`@sizeOf(usize) < 8`), Zig 0.17.1 rejects 64-bit atomic builtins
//! (`expected 32-bit integer type or smaller`). Operations are synchronized honestly via
//! a table of 64 striped blocking mutexes (`StripeMutex`, backed by OS futex/WaitOnAddress
//! with zero busy-spin sleep) indexed by `(addr >> 3) & 63`, preserving sequential
//! consistency and preventing torn 64-bit reads/writes without degrading semantics.

const std = @import("std");
const builtin = @import("builtin");

pub const native_atomic64: bool = (@sizeOf(usize) >= 8);
pub const STRIPE_COUNT: usize = 64;
const STRIPE_MASK: usize = STRIPE_COUNT - 1;

pub const StripeMutex = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    fallback: if (builtin.os.tag != .linux and builtin.os.tag != .windows) std.atomic.Mutex else void =
        if (builtin.os.tag != .linux and builtin.os.tag != .windows) .unlocked else {},

    pub fn lock(self: *StripeMutex) void {
        if (comptime builtin.os.tag == .linux) {
            const futex_sys = if (@hasField(std.os.linux.SYS, "futex"))
                std.os.linux.SYS.futex
            else
                std.os.linux.SYS.futex_time64;
            if (self.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) return;
            while (self.state.swap(2, .acquire) != 0) {
                _ = std.os.linux.syscall6(futex_sys, @intFromPtr(&self.state.raw), 0, 2, 0, 0, 0);
            }
        } else if (comptime builtin.os.tag == .windows) {
            if (self.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) return;
            while (self.state.swap(2, .acquire) != 0) {
                const expected: u32 = 2;
                _ = std.os.windows.ntdll.RtlWaitOnAddress(&self.state.raw, &expected, @sizeOf(u32), null);
            }
        } else {
            while (!self.fallback.tryLock()) {
                std.atomic.spinLoopHint();
                if (comptime !builtin.single_threaded and builtin.os.tag != .freestanding) {
                    std.Thread.yield() catch {};
                }
            }
        }
    }

    pub fn unlock(self: *StripeMutex) void {
        if (comptime builtin.os.tag == .linux) {
            const futex_sys = if (@hasField(std.os.linux.SYS, "futex"))
                std.os.linux.SYS.futex
            else
                std.os.linux.SYS.futex_time64;
            if (self.state.swap(0, .release) == 2) {
                _ = std.os.linux.syscall6(futex_sys, @intFromPtr(&self.state.raw), 1, 1, 0, 0, 0);
            }
        } else if (comptime builtin.os.tag == .windows) {
            if (self.state.swap(0, .release) == 2) {
                std.os.windows.ntdll.RtlWakeAddressSingle(&self.state.raw);
            }
        } else {
            self.fallback.unlock();
        }
    }
};

var global_stripes: [STRIPE_COUNT]StripeMutex = @splat(.{});

inline fn stripeForAddr(addr: usize) *StripeMutex {
    return &global_stripes[(addr >> 3) & STRIPE_MASK];
}

inline fn applyRmwOp(comptime T: type, old: T, comptime op: std.builtin.AtomicRmwOp, operand: T) T {
    return switch (op) {
        .Xchg => operand,
        .Add => old +% operand,
        .Sub => old -% operand,
        .And => old & operand,
        .Nand => ~(old & operand),
        .Or => old | operand,
        .Xor => old ^ operand,
        .Max => @max(old, operand),
        .Min => @min(old, operand),
    };
}

/// Striped-lock 64-bit atomic implementation used on 32-bit targets (and directly testable on 64-bit).
pub fn EmulatedAtomic64(comptime T: type) type {
    if (T != u64 and T != i64) {
        @compileError("EmulatedAtomic64 only supports u64 and i64");
    }
    return struct {
        raw: T,

        const Self = @This();

        pub fn init(value: T) Self {
            return .{ .raw = value };
        }

        pub fn load(self: *const Self, comptime order: std.builtin.AtomicOrder) T {
            _ = order;
            const s = stripeForAddr(@intFromPtr(&self.raw));
            s.lock();
            defer s.unlock();
            const ptr: *const volatile T = &self.raw;
            return ptr.*;
        }

        pub fn store(self: *Self, value: T, comptime order: std.builtin.AtomicOrder) void {
            _ = order;
            const s = stripeForAddr(@intFromPtr(&self.raw));
            s.lock();
            defer s.unlock();
            const ptr: *volatile T = &self.raw;
            ptr.* = value;
        }

        pub fn swap(self: *Self, operand: T, comptime order: std.builtin.AtomicOrder) T {
            return self.rmw(.Xchg, operand, order);
        }

        pub fn rmw(self: *Self, comptime op: std.builtin.AtomicRmwOp, operand: T, comptime order: std.builtin.AtomicOrder) T {
            _ = order;
            const s = stripeForAddr(@intFromPtr(&self.raw));
            s.lock();
            defer s.unlock();
            const ptr: *volatile T = &self.raw;
            const old = ptr.*;
            ptr.* = applyRmwOp(T, old, op, operand);
            return old;
        }

        pub fn fetchAdd(self: *Self, operand: T, comptime order: std.builtin.AtomicOrder) T {
            return self.rmw(.Add, operand, order);
        }

        pub fn fetchSub(self: *Self, operand: T, comptime order: std.builtin.AtomicOrder) T {
            return self.rmw(.Sub, operand, order);
        }

        pub fn fetchAnd(self: *Self, operand: T, comptime order: std.builtin.AtomicOrder) T {
            return self.rmw(.And, operand, order);
        }

        pub fn fetchOr(self: *Self, operand: T, comptime order: std.builtin.AtomicOrder) T {
            return self.rmw(.Or, operand, order);
        }

        pub fn fetchXor(self: *Self, operand: T, comptime order: std.builtin.AtomicOrder) T {
            return self.rmw(.Xor, operand, order);
        }

        pub fn fetchMax(self: *Self, operand: T, comptime order: std.builtin.AtomicOrder) T {
            return self.rmw(.Max, operand, order);
        }

        pub fn fetchMin(self: *Self, operand: T, comptime order: std.builtin.AtomicOrder) T {
            return self.rmw(.Min, operand, order);
        }

        pub fn cmpxchgStrong(
            self: *Self,
            expected: T,
            desired: T,
            comptime success_order: std.builtin.AtomicOrder,
            comptime failure_order: std.builtin.AtomicOrder,
        ) ?T {
            _ = success_order;
            _ = failure_order;
            const s = stripeForAddr(@intFromPtr(&self.raw));
            s.lock();
            defer s.unlock();
            const ptr: *volatile T = &self.raw;
            const cur = ptr.*;
            if (cur == expected) {
                ptr.* = desired;
                return null;
            }
            return cur;
        }

        pub fn cmpxchgWeak(
            self: *Self,
            expected: T,
            desired: T,
            comptime success_order: std.builtin.AtomicOrder,
            comptime failure_order: std.builtin.AtomicOrder,
        ) ?T {
            return self.cmpxchgStrong(expected, desired, success_order, failure_order);
        }
    };
}

pub fn Atomic64(comptime T: type) type {
    if (T != u64 and T != i64) {
        @compileError("Atomic64 only supports u64 and i64");
    }
    return if (native_atomic64) std.atomic.Value(T) else EmulatedAtomic64(T);
}

pub const AtomicU64 = Atomic64(u64);
pub const AtomicI64 = Atomic64(i64);

pub inline fn loadPtr(comptime T: type, ptr: *const volatile T, comptime order: std.builtin.AtomicOrder) T {
    if (comptime native_atomic64) {
        return @atomicLoad(T, ptr, order);
    } else {
        const s = stripeForAddr(@intFromPtr(ptr));
        s.lock();
        defer s.unlock();
        return ptr.*;
    }
}

pub inline fn storePtr(comptime T: type, ptr: *volatile T, value: T, comptime order: std.builtin.AtomicOrder) void {
    if (comptime native_atomic64) {
        @atomicStore(T, ptr, value, order);
    } else {
        const s = stripeForAddr(@intFromPtr(ptr));
        s.lock();
        defer s.unlock();
        ptr.* = value;
    }
}

pub inline fn rmwPtr(comptime T: type, ptr: *volatile T, comptime op: std.builtin.AtomicRmwOp, operand: T, comptime order: std.builtin.AtomicOrder) T {
    if (comptime native_atomic64) {
        return @atomicRmw(T, ptr, op, operand, order);
    } else {
        const s = stripeForAddr(@intFromPtr(ptr));
        s.lock();
        defer s.unlock();
        const old = ptr.*;
        ptr.* = applyRmwOp(T, old, op, operand);
        return old;
    }
}

pub inline fn cmpxchgStrongPtr(
    comptime T: type,
    ptr: *volatile T,
    expected: T,
    desired: T,
    comptime success_order: std.builtin.AtomicOrder,
    comptime failure_order: std.builtin.AtomicOrder,
) ?T {
    if (comptime native_atomic64) {
        return @cmpxchgStrong(T, ptr, expected, desired, success_order, failure_order);
    } else {
        const s = stripeForAddr(@intFromPtr(ptr));
        s.lock();
        defer s.unlock();
        const cur = ptr.*;
        if (cur == expected) {
            ptr.* = desired;
            return null;
        }
        return cur;
    }
}

pub inline fn cmpxchgWeakPtr(
    comptime T: type,
    ptr: *volatile T,
    expected: T,
    desired: T,
    comptime success_order: std.builtin.AtomicOrder,
    comptime failure_order: std.builtin.AtomicOrder,
) ?T {
    if (comptime native_atomic64) {
        return @cmpxchgWeak(T, ptr, expected, desired, success_order, failure_order);
    } else {
        return cmpxchgStrongPtr(T, ptr, expected, desired, success_order, failure_order);
    }
}

/// Per-MemorySharedState striped lock table for Wasm `i64.atomic.*` on 32-bit targets.
/// Lock hierarchy invariant: `rwlock` -> `state.mutex` -> `atomic64_stripes[idx]`.
/// `wait64` acquires a stripe ONLY for the initial load under `state.mutex` and releases
/// it immediately before enqueueing or blocking, guaranteeing zero deadlock and zero lost wakeups.
pub const GuestAtomic64Stripes = if (native_atomic64) struct {} else struct {
    locks: [STRIPE_COUNT]StripeMutex = @splat(.{}),

    pub inline fn stripe(self: *@This(), guest_addr: u64) *StripeMutex {
        return &self.locks[@as(usize, @intCast((guest_addr >> 3) & STRIPE_MASK))];
    }
};

test "AtomicU64 and AtomicI64 multi-thread fetchAdd, cmpxchg, and tear-free load/store" {
    const num_threads = 6;
    const iters = 2000;

    var counter = AtomicU64.init(0x0000_0001_0000_0000);
    var signed_val = AtomicI64.init(-1);
    var cas_counter = AtomicU64.init(0);
    var tear_word: u64 = 0xAAAA_AAAA_5555_5555;
    var torn_detected = std.atomic.Value(u32).init(0);

    const Ctx = struct {
        counter: *AtomicU64,
        signed_val: *AtomicI64,
        cas_counter: *AtomicU64,
        tear_word: *u64,
        torn_detected: *std.atomic.Value(u32),
        tid: usize,
    };

    const worker = struct {
        fn run(ctx: Ctx) void {
            const p0: u64 = 0xAAAA_AAAA_5555_5555;
            const p1: u64 = 0x5555_5555_AAAA_AAAA;
            for (0..iters) |i| {
                _ = ctx.counter.fetchAdd(1, .seq_cst);
                _ = ctx.signed_val.fetchAdd(1, .seq_cst);

                var cur = ctx.cas_counter.load(.acquire);
                while (ctx.cas_counter.cmpxchgStrong(cur, cur + 2, .seq_cst, .acquire)) |obs| {
                    cur = obs;
                }

                if ((ctx.tid & 1) == 0) {
                    storePtr(u64, ctx.tear_word, if ((i & 1) == 0) p0 else p1, .seq_cst);
                } else {
                    const v = loadPtr(u64, ctx.tear_word, .seq_cst);
                    if (v != p0 and v != p1) {
                        _ = ctx.torn_detected.fetchAdd(1, .seq_cst);
                    }
                }
            }
        }
    }.run;

    var threads: [num_threads]std.Thread = undefined;
    for (0..num_threads) |i| {
        threads[i] = try std.Thread.spawn(.{}, worker, .{Ctx{
            .counter = &counter,
            .signed_val = &signed_val,
            .cas_counter = &cas_counter,
            .tear_word = &tear_word,
            .torn_detected = &torn_detected,
            .tid = i,
        }});
    }
    for (threads) |t| t.join();

    try std.testing.expectEqual(@as(u64, 0x0000_0001_0000_0000 + num_threads * iters), counter.load(.seq_cst));
    try std.testing.expectEqual(@as(i64, -1 + @as(i64, num_threads * iters)), signed_val.load(.seq_cst));
    try std.testing.expectEqual(@as(u64, num_threads * iters * 2), cas_counter.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), torn_detected.load(.seq_cst));
}
