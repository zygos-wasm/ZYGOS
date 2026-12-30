const std = @import("std");
const builtin = @import("builtin");

extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;

const windows = if (@import("builtin").os.tag == .windows) struct {
    extern "kernel32" fn OpenThread(dwDesiredAccess: u32, bInheritHandle: i32, dwThreadId: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn QueueUserAPC(pfnAPC: *const fn (usize) callconv(.winapi) void, hThread: ?*anyopaque, dwData: usize) callconv(.winapi) u32;
    extern "kernel32" fn CloseHandle(hObject: ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn CancelIoEx(hFile: ?*anyopaque, lpOverlapped: ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn PostQueuedCompletionStatus(
        CompletionPort: ?*anyopaque,
        dwNumberOfBytesTransferred: u32,
        dwCompletionKey: usize,
        lpOverlapped: ?*anyopaque,
    ) callconv(.winapi) i32;
} else struct {};

fn apcStub(dwParam: usize) callconv(.winapi) void {
    _ = dwParam;
}

pub const OobSignalMechanism = enum {
    windows_apc_iocp,
    linux_tgkill,
    darwin_pthread_kill,
    posix_pthread_kill,
};

pub fn oobSignalMechanism(os_tag: std.Target.Os.Tag) OobSignalMechanism {
    return switch (os_tag) {
        .windows => .windows_apc_iocp,
        .linux => .linux_tgkill,
        .macos => .darwin_pthread_kill,
        else => .posix_pthread_kill,
    };
}

/// Returns the calling thread's opaque pthread_t as a raw usize on POSIX+libc targets.
pub fn currentPthreadHandleRaw() usize {
    if (comptime builtin.os.tag != .windows and !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding and builtin.link_libc) {
        return @intFromPtr(std.c.pthread_self());
    }
    return 0;
}

/// Delivers SIGUSR1 to a thread identified by its raw pthread_t handle.
/// Returns 0 on success, -1 if unavailable on this target or handle is null.
pub fn signalPthreadUsr1(raw_handle: usize) c_int {
    if (raw_handle == 0) return -1;
    if (comptime builtin.os.tag != .windows and !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding and builtin.link_libc) {
        const target: std.c.pthread_t = @ptrFromInt(raw_handle);
        return std.c.pthread_kill(target, std.posix.SIG.USR1);
    }
    return -1;
}

/// Global Epoch Manager.
/// Maintains a background thread that periodically increments an atomic counter.
/// Supports out-of-band interruption for threads blocked in WASI calls.
pub const EpochManager = struct {
    // Global counter on its own 64-byte cache line to avoid false sharing on VM hot reads.
    epoch: u64 align(64) = 0,
    thread: ?std.Thread align(64) = null,
    quit: bool = false,
    interval_ms: u64,

    // Intrusive linked list of active Stores and lock on a separate cache line.
    first_store: ?*@import("store.zig").Store align(64) = null,
    mutex: std.atomic.Mutex = .unlocked,

    fn lock(self: *const EpochManager) void {
        const mutable_self = @constCast(self);
        while (mutable_self.mutex.tryLock() == false) {
            std.Thread.yield() catch {};
        }
    }

    fn unlock(self: *const EpochManager) void {
        const mutable_self = @constCast(self);
        mutable_self.mutex.unlock();
    }

    pub fn init(interval_ms: u64) EpochManager {
        return .{
            .interval_ms = interval_ms,
        };
    }

    pub fn deinit(self: *EpochManager) void {
        self.stop();
        self.lock();
        // Safely clears remaining references
        var curr = self.first_store;
        while (curr) |c| {
            const next = c.next_epoch_store;
            c.next_epoch_store = null;
            c.prev_epoch_store = null;
            c.epoch_manager = null;
            curr = next;
        }
        self.first_store = null;
        self.unlock();
    }

    pub fn start(self: *EpochManager) !void {
        if (comptime builtin.single_threaded) return error.Unsupported;
        if (self.thread != null) return;
        if (comptime builtin.os.tag != .windows) {
            @import("traps.zig").initTraps();
        }
        @atomicStore(bool, &self.quit, false, .release);
        self.thread = try std.Thread.spawn(.{}, epochLoop, .{self});
    }

    pub fn stop(self: *EpochManager) void {
        if (comptime !builtin.single_threaded) {
            if (self.thread) |t| {
                @atomicStore(bool, &self.quit, true, .release);
                t.join();
                self.thread = null;
            }
        }
        @import("traps.zig").triggerHardwareSafepointPageFault(false);
    }

    pub fn registerStore(self: *EpochManager, store: *anyopaque) void {
        const Store = @import("store.zig").Store;
        const s = @as(*Store, @ptrCast(@alignCast(store)));

        self.lock();
        defer self.unlock();

        // Prevents duplicates in intrusive list
        var curr = self.first_store;
        while (curr) |c| : (curr = c.next_epoch_store) {
            if (c == s) return;
        }

        s.next_epoch_store = self.first_store;
        if (self.first_store) |first| {
            first.prev_epoch_store = s;
        }
        self.first_store = s;
        s.prev_epoch_store = null;
    }

    pub fn unregisterStore(self: *EpochManager, store: *anyopaque) void {
        const Store = @import("store.zig").Store;
        const s = @as(*Store, @ptrCast(@alignCast(store)));

        self.lock();
        defer self.unlock();

        if (s.prev_epoch_store) |prev| {
            prev.next_epoch_store = s.next_epoch_store;
        } else if (self.first_store == s) {
            self.first_store = s.next_epoch_store;
        }

        if (s.next_epoch_store) |next| {
            next.prev_epoch_store = s.prev_epoch_store;
        }

        s.next_epoch_store = null;
        s.prev_epoch_store = null;
    }

    fn signalThreadOob(self: *EpochManager, store_opaque: *anyopaque, tid: std.Thread.Id) void {
        _ = self;
        const Store = @import("store.zig").Store;
        const s = @as(*Store, @ptrCast(@alignCast(store_opaque)));

        if (comptime @import("builtin").os.tag == .windows) {
            // Windows Cancellation (IOCP completions and CancelIoEx for sockets)
            if (s.wasi_ctx) |ctx_ptr| {
                if (s.wasi_version == 2) {
                    const Preview2Context = @import("../wasi/preview2.zig").Preview2Context;
                    const p2_ctx = @as(*Preview2Context, @ptrCast(@alignCast(ctx_ptr)));
                    const el = p2_ctx.event_loop;
                    if (el.iocp_port) |port| {
                        _ = windows.PostQueuedCompletionStatus(port, 0, 0, null);
                    }
                    for (el.sockets.items) |sock| {
                        _ = windows.CancelIoEx(sock.fd, null);
                    }
                } else {
                    const WasiContext = @import("../wasi.zig").WasiContext;
                    const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));

                    ctx.lockFds();
                    defer ctx.fd_mutex.unlock();

                    // 1. Wakes up thread blocked in EventLoop (IOCP)
                    if (ctx.event_loop) |el_opaque| {
                        const EventLoop = @import("../wasi/async.zig").EventLoop;
                        const el = @as(*EventLoop, @ptrCast(@alignCast(el_opaque)));
                        if (el.iocp_port) |port| {
                            _ = windows.PostQueuedCompletionStatus(port, 0, 0, null);
                        }
                        for (el.sockets.items) |sock| {
                            _ = windows.CancelIoEx(sock.fd, null);
                        }
                    }

                    // 2. Cancels pending I/O on active files/sockets in fds list (Preview 1)
                    for (ctx.fds.items) |maybe_fd| {
                        if (maybe_fd) |fd_val| {
                            if (fd_val.host_file) |file| {
                                _ = windows.CancelIoEx(file.handle, null);
                            }
                        }
                    }
                }
            }

            // 4. Sends APC to wake alertable waits (such as SleepEx)
            const THREAD_SET_CONTEXT = 0x0010;
            const THREAD_SUSPEND_RESUME = 0x0002;
            const THREAD_GET_CONTEXT = 0x0008;
            const THREAD_QUERY_INFORMATION = 0x0040;
            const access = THREAD_SET_CONTEXT | THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT | THREAD_QUERY_INFORMATION;

            if (windows.OpenThread(access, 0, @as(u32, @intCast(tid)))) |h_thread| {
                defer _ = windows.CloseHandle(h_thread);
                _ = windows.QueueUserAPC(apcStub, h_thread, 0);
            }
        } else if (comptime builtin.os.tag == .linux) {
            // Linux kernel thread interruption: send SIGUSR1 via tgkill directly to kernel TID
            const pid: usize = @intCast(std.os.linux.getpid());
            const sig: usize = @intCast(@backingInt(std.posix.SIG.USR1));
            _ = std.os.linux.syscall3(.tgkill, pid, @as(usize, @intCast(tid)), sig);
        } else {
            // Darwin and other POSIX targets: deliver SIGUSR1 to the active thread via pthread_kill.
            // Passing a thread ID to kill(2) targets a process PID, not a thread.
            _ = signalPthreadUsr1(s.active_pthread_handle.load(.acquire));
        }
    }

    pub fn stepEpoch(self: *EpochManager) void {
        const atomic64 = @import("../sync/atomic64.zig");
        _ = atomic64.rmwPtr(u64, &self.epoch, .Add, 1, .release);

        self.lock();
        var current = self.first_store;
        var any_expired = false;
        while (current) |store| : (current = store.next_epoch_store) {
            if (store.epoch_ptr) |ptr| {
                if (atomic64.loadPtr(u64, ptr, .acquire) >= atomic64.loadPtr(u64, &store.epoch_deadline, .acquire)) {
                    any_expired = true;
                    if (store.getActiveThreadId()) |tid| {
                        self.signalThreadOob(store, tid);
                    }
                }
            }
        }
        if (any_expired) {
            @import("traps.zig").triggerHardwareSafepointPageFault(true);
        }
        self.unlock();
    }

    fn epochLoop(self: *EpochManager) void {
        while (!@atomicLoad(bool, &self.quit, .acquire)) {
            self.stepEpoch();

            if (@import("builtin").os.tag == .windows) {
                Sleep(@as(u32, @intCast(self.interval_ms)));
            } else {
                const c = struct {
                    const Timespec = extern struct {
                        sec: isize,
                        nsec: isize,
                    };
                    pub extern "c" fn nanosleep(req: *const Timespec, rem: ?*Timespec) c_int;
                };
                const req = c.Timespec{
                    .sec = @as(isize, @intCast(self.interval_ms / 1000)),
                    .nsec = @as(isize, @intCast((self.interval_ms % 1000) * 1000000)),
                };
                _ = c.nanosleep(&req, null);
            }
        }
    }

    /// Returns a volatile pointer for fast reading on the VM hot path (JIT/Interpreter).
    pub fn getEpochPtr(self: *const EpochManager) *align(8) const volatile u64 {
        return @as(*align(8) const volatile u64, @ptrCast(&self.epoch));
    }
};

test "EpochManager cache-line padding 64B alignment and hot-field separation" {
    try std.testing.expect(@alignOf(EpochManager) >= 64);
    try std.testing.expect(@offsetOf(EpochManager, "thread") - @offsetOf(EpochManager, "epoch") >= 64);
    try std.testing.expect(@offsetOf(EpochManager, "first_store") - @offsetOf(EpochManager, "thread") >= 64);
}
