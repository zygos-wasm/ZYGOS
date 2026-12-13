// Platform Abstraction Layer - Host OS Implementation
const std = @import("std");
const builtin = @import("builtin");

extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceFrequency(lpFrequency: *i64) callconv(.winapi) i32;

pub const HostPAL = struct {
    var host_start_counter = std.atomic.Value(u64).init(100);
    var cached_qpc_frequency = std.atomic.Value(i64).init(0);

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
