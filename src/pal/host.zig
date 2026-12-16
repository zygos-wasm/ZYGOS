// Platform Abstraction Layer - Host OS Implementation
const std = @import("std");
const builtin = @import("builtin");

extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceFrequency(lpFrequency: *i64) callconv(.winapi) i32;

// Self-contained 64-bit atomic helper inside src/pal/ so freestanding targets
// rooted at src/pal/freestanding_entry.zig do not import outside their module path.
fn PalAtomic64(comptime T: type) type {
    if (@sizeOf(usize) >= 8) return std.atomic.Value(T);
    return struct {
        raw: T,
        lock: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

        pub fn init(v: T) @This() {
            return .{ .raw = v };
        }

        fn acquire(self: *@This()) void {
            if (comptime builtin.os.tag == .windows) {
                if (self.lock.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) return;
                while (self.lock.swap(2, .acquire) != 0) {
                    const expected: u32 = 2;
                    _ = std.os.windows.ntdll.RtlWaitOnAddress(&self.lock.raw, &expected, @sizeOf(u32), null);
                }
            } else {
                while (self.lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
                    std.atomic.spinLoopHint();
                    if (comptime !builtin.single_threaded and builtin.os.tag != .freestanding) {
                        std.Thread.yield() catch {};
                    }
                }
            }
        }

        fn release(self: *@This()) void {
            if (comptime builtin.os.tag == .windows) {
                if (self.lock.swap(0, .release) == 2) {
                    std.os.windows.ntdll.RtlWakeAddressSingle(&self.lock.raw);
                }
            } else {
                self.lock.store(0, .release);
            }
        }

        pub fn load(self: *@This(), comptime order: std.builtin.AtomicOrder) T {
            _ = order;
            self.acquire();
            defer self.release();
            const ptr: *const volatile T = &self.raw;
            return ptr.*;
        }

        pub fn store(self: *@This(), v: T, comptime order: std.builtin.AtomicOrder) void {
            _ = order;
            self.acquire();
            defer self.release();
            const ptr: *volatile T = &self.raw;
            ptr.* = v;
        }

        pub fn fetchAdd(self: *@This(), delta: T, comptime order: std.builtin.AtomicOrder) T {
            _ = order;
            self.acquire();
            defer self.release();
            const ptr: *volatile T = &self.raw;
            const old = ptr.*;
            ptr.* = old +% delta;
            return old;
        }
    };
}

pub const HostPAL = struct {
    var host_start_counter = PalAtomic64(u64).init(100);
    var cached_qpc_frequency = PalAtomic64(i64).init(0);

    pub fn getTimestampNs() i128 {
        if (builtin.os.tag == .windows) {
            var qpc_freq = cached_qpc_frequency.load(.acquire);
            if (qpc_freq == 0) {
                var freq: i64 = 0;
                _ = QueryPerformanceFrequency(&freq);
                qpc_freq = if (freq > 0) freq else 10_000_000;
                cached_qpc_frequency.store(qpc_freq, .release);
            }
            var count: i64 = 0;
            _ = QueryPerformanceCounter(&count);
            const c = @as(i128, count);
            const f = @as(i128, qpc_freq);
            return @divTrunc(c * 1_000_000_000, f);
        } else if (builtin.os.tag == .linux or builtin.os.tag == .macos) {
            const timespec = extern struct {
                tv_sec: isize,
                tv_nsec: isize,
            };
            var ts: timespec = undefined;
            if (std.c.clock_gettime(std.posix.CLOCK.MONOTONIC, @ptrCast(&ts)) == 0) {
                return @as(i128, ts.tv_sec) * 1_000_000_000 + ts.tv_nsec;
            }
            return 0;
        } else {
            return @as(i128, host_start_counter.fetchAdd(100, .acq_rel) + 100);
        }
    }

    pub fn writeConsole(bytes: []const u8) void {
        std.debug.print("{s}", .{bytes});
    }

    pub fn writeErr(bytes: []const u8) void {
        std.debug.print("{s}", .{bytes});
    }

    pub fn handleTrap(code: u32, address: usize) void {
        std.debug.print("[PAL Host Trap] Trap Code: 0x{X}, Fault Address: 0x{X}\n", .{ code, address });
    }
};
