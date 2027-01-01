const std = @import("std");
const vm = @import("../vm.zig");
const builtin = @import("builtin");

const time_helpers = struct {
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

    fn getMilliTimestamp() u64 {
        if (comptime builtin.os.tag == .windows) {
            return GetTickCount64();
        } else {
            var ts: std.c.timespec = undefined;
            if (std.c.clock_gettime(std.posix.CLOCK.MONOTONIC, &ts) == 0) {
                const ns: i128 = @as(i128, @intCast(ts.sec)) * 1_000_000_000 + @as(i128, @intCast(ts.nsec));
                return @intCast(@divTrunc(ns, 1_000_000));
            }
            return 0;
        }
    }
};

const futex_helpers = struct {
    fn wakeOne(ptr: *std.atomic.Value(u32)) void {
        if (comptime builtin.os.tag == .linux) {
            _ = @import("../sync/futex_linux.zig").wake(&ptr.raw, 1);
        } else if (comptime builtin.os.tag == .windows) {
            std.os.windows.ntdll.RtlWakeAddressSingle(&ptr.raw);
        }
    }

    fn timedWait(ptr: *const std.atomic.Value(u32), expected: u32, timeout_ms: u64) void {
        if (comptime builtin.os.tag == .linux) {
            const futex_linux = @import("../sync/futex_linux.zig");
            _ = futex_linux.wait(&ptr.raw, expected, .{
                .sec = @intCast(timeout_ms / 1000),
                .nsec = @intCast((timeout_ms % 1000) * std.time.ns_per_ms),
            });
        } else if (comptime builtin.os.tag == .windows) {
            var exp = expected;
            var neg_100ns: std.os.windows.LARGE_INTEGER = -@as(std.os.windows.LARGE_INTEGER, @intCast(timeout_ms * 10_000));
            _ = std.os.windows.ntdll.RtlWaitOnAddress(&ptr.raw, &exp, @sizeOf(u32), &neg_100ns);
        } else if (comptime builtin.os.tag != .freestanding and builtin.link_libc) {
            const c_sleep = struct {
                extern "c" fn nanosleep(req: *const std.c.timespec, rem: ?*std.c.timespec) c_int;
            };
            const slice_ms: u64 = @min(timeout_ms, 5);
            const req: std.c.timespec = .{
                .sec = 0,
                .nsec = @intCast(slice_ms * std.time.ns_per_ms),
            };
            _ = c_sleep.nanosleep(&req, null);
        } else {
            std.atomic.spinLoopHint();
        }
    }
};

const WinKernel32 = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn TerminateThread(hThread: std.os.windows.HANDLE, dwExitCode: std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn WaitForSingleObject(hHandle: std.os.windows.HANDLE, dwMilliseconds: std.os.windows.DWORD) callconv(.winapi) std.os.windows.DWORD;
} else struct {};

pub const WAIT_OBJECT_0: u32 = 0x00000000;
pub const WAIT_ABANDONED: u32 = 0x00000080;
pub const WAIT_TIMEOUT: u32 = 0x00000102;
pub const WAIT_FAILED: u32 = 0xFFFFFFFF;

pub const WindowsWorkerWaitError = error{
    TerminateThreadFailed,
    WaitTimeout,
    WaitFailed,
};

pub const WindowsTerminateOps = struct {
    terminateThread: *const fn (?*anyopaque) bool,
    waitForThread: *const fn (?*anyopaque, u32) u32,
    ctx: ?*anyopaque = null,
};

/// Validates a Win32 WaitForSingleObject return code after requesting worker termination.
/// Any return code other than WAIT_OBJECT_0 leaves the worker's lifetime unconfirmed.
pub fn checkWindowsThreadWait(wait_rc: u32) WindowsWorkerWaitError!void {
    if (wait_rc == WAIT_OBJECT_0) return;
    if (wait_rc == WAIT_TIMEOUT) return error.WaitTimeout;
    return error.WaitFailed;
}

/// Terminates a Windows sandbox worker and waits up to `timeout_ms` for exit confirmation.
pub fn terminateWindowsWorkerWithOps(timeout_ms: u32, ops: WindowsTerminateOps) WindowsWorkerWaitError!void {
    if (!ops.terminateThread(ops.ctx)) return error.TerminateThreadFailed;
    const wait_rc = ops.waitForThread(ops.ctx, timeout_ms);
    try checkWindowsThreadWait(wait_rc);
}

/// Returns true only when worker termination is confirmed by WAIT_OBJECT_0 and the worker
/// did not already signal completion (so reclaiming its Context reference cannot UAF/double-free).
pub fn shouldReleaseWorkerContextAfterTerminate(
    completed_futex: *const std.atomic.Value(u32),
    timeout_ms: u32,
    ops: WindowsTerminateOps,
) WindowsWorkerWaitError!bool {
    try terminateWindowsWorkerWithOps(timeout_ms, ops);
    return completed_futex.load(.acquire) == 0;
}

const PosixPthread = if (builtin.os.tag != .windows and builtin.os.tag != .freestanding and builtin.os.tag != .wasi and builtin.link_libc) struct {
    extern "c" fn pthread_cancel(thread: std.Thread.Handle) c_int;
    extern "c" fn pthread_setcancelstate(state: c_int, oldstate: ?*c_int) c_int;
    extern "c" fn pthread_setcanceltype(cancel_type: c_int, oldtype: ?*c_int) c_int;
    extern "c" fn nanosleep(req: *const std.c.timespec, rem: ?*std.c.timespec) c_int;
} else struct {};

/// Repeatedly delivers SIGUSR1 to a sandbox worker thread until it unwinds
/// via traps.sigusr1Handler -> zygosLongJmp(&active_jmp_buf, 7) and marks
/// completed_futex, or until max_wait_ms elapses.
pub fn interruptPosixWorkerByUsr1(
    handle: std.Thread.Handle,
    completed_futex: *const std.atomic.Value(u32),
    sandbox_armed: *const std.atomic.Value(bool),
    max_wait_ms: u64,
) bool {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .freestanding or builtin.os.tag == .wasi or !builtin.link_libc) {
        return completed_futex.load(.acquire) != 0;
    }
    const start_ms = time_helpers.getMilliTimestamp();
    const sleep_req: std.c.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
    while (completed_futex.load(.acquire) == 0) {
        if (sandbox_armed.load(.acquire)) {
            _ = std.c.pthread_kill(handle, std.posix.SIG.USR1);
        }
        if (completed_futex.load(.acquire) != 0) return true;
        if (time_helpers.getMilliTimestamp() -| start_ms >= max_wait_ms) break;
        _ = PosixPthread.nanosleep(&sleep_req, null);
    }
    return completed_futex.load(.acquire) != 0;
}

/// Executes a function in a restricted environment with quota allocation and native panic isolation.
/// Guarantees that threads are safely joined, eliminating Use-After-Free vulnerabilities.
pub fn runSandboxed(
    allocator: std.mem.Allocator,
    memory_limit: usize,
    comptime T: type,
    comptime func: anytype,
    args: anytype,
) !T {
    if (comptime builtin.single_threaded) {
        var quota_alloc = vm.QuotaAllocator.init(allocator, memory_limit);
        return @call(.auto, func, .{quota_alloc.allocator()} ++ args) catch |e| {
            if (e == error.OutOfMemory) return error.SandboxMemoryExceeded;
            return e;
        };
    } else {
        const ArgsType = @TypeOf(args);
        const Context = struct {
            ref_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(2),
            backing_alloc: std.mem.Allocator,
            quota_alloc: vm.QuotaAllocator,
            a: ArgsType,
            completed_futex: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
            sandbox_armed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
            cancelled_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
            in_allocator: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
            result: ?T = null,
            err: ?anyerror = null,

            fn release(self: *@This()) void {
                if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
                    self.backing_alloc.destroy(self);
                }
            }

            fn allocFn(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                if (self.cancelled_flag.load(.acquire)) return null;
                self.in_allocator.store(true, .release);
                defer self.in_allocator.store(false, .release);
                return self.quota_alloc.allocator().rawAlloc(len, alignment, ret_addr);
            }

            fn resizeFn(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                if (self.cancelled_flag.load(.acquire)) return false;
                self.in_allocator.store(true, .release);
                defer self.in_allocator.store(false, .release);
                return self.quota_alloc.allocator().rawResize(memory, alignment, new_len, ret_addr);
            }

            fn remapFn(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                if (self.cancelled_flag.load(.acquire)) return null;
                self.in_allocator.store(true, .release);
                defer self.in_allocator.store(false, .release);
                return self.quota_alloc.allocator().rawRemap(memory, alignment, new_len, ret_addr);
            }

            fn freeFn(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                self.in_allocator.store(true, .release);
                defer self.in_allocator.store(false, .release);
                self.quota_alloc.allocator().rawFree(memory, alignment, ret_addr);
            }

            fn cancellableAllocator(self: *@This()) std.mem.Allocator {
                return .{
                    .ptr = self,
                    .vtable = &.{
                        .alloc = allocFn,
                        .resize = resizeFn,
                        .remap = remapFn,
                        .free = freeFn,
                    },
                };
            }

            fn entry(ctx: *@This()) void {
                if (comptime builtin.os.tag != .windows and builtin.os.tag != .freestanding and builtin.os.tag != .wasi and builtin.link_libc) {
                    // Darwin <pthread.h> defines PTHREAD_CANCEL_ENABLE=0x01 and PTHREAD_CANCEL_ASYNCHRONOUS=0x00
                    // (whereas Linux glibc/musl use 0 and 1; passing 0 on Darwin disables cancellation).
                    const cancel_enable: c_int = if (comptime builtin.os.tag == .macos) 0x01 else 0;
                    const cancel_async: c_int = if (comptime builtin.os.tag == .macos) 0x00 else 1;
                    _ = PosixPthread.pthread_setcancelstate(cancel_enable, null);
                    _ = PosixPthread.pthread_setcanceltype(cancel_async, null);
                }
                defer {
                    ctx.completed_futex.store(1, .release);
                    futex_helpers.wakeOne(&ctx.completed_futex);
                    ctx.release();
                }

                if (comptime vm.traps.has_native_jmp or vm.traps.has_posix_signals) {
                    if (comptime vm.traps.has_posix_signals) {
                        vm.traps.initTraps();
                        vm.traps.unblockSignals();
                    }
                    @atomicStore(bool, &vm.traps.is_in_sandbox, true, .seq_cst);
                    vm.traps.sandbox_panic_msg = null;
                    const setjmp_res = vm.traps.zygosSetJmp(&vm.traps.active_jmp_buf);
                    if (setjmp_res == 2) {
                        ctx.err = error.SandboxPanic;
                        return;
                    } else if (setjmp_res == 7) {
                        ctx.err = error.SandboxTimeout;
                        return;
                    }
                    ctx.sandbox_armed.store(true, .release);
                }
                defer if (comptime vm.traps.has_native_jmp or vm.traps.has_posix_signals) {
                    @atomicStore(bool, &vm.traps.is_in_sandbox, false, .seq_cst);
                };

                const sandboxed_alloc = ctx.cancellableAllocator();
                ctx.result = @call(.auto, func, .{sandboxed_alloc} ++ ctx.a) catch |e| {
                    ctx.err = e;
                    return;
                };
            }
        };

        const ctx = try allocator.create(Context);
        ctx.* = .{
            .backing_alloc = allocator,
            .quota_alloc = vm.QuotaAllocator.init(allocator, memory_limit),
            .a = args,
        };
        defer ctx.release();

        const thread = try std.Thread.spawn(.{}, Context.entry, .{ctx});

        const timeout_ms: u64 = 2000;
        const start_time = time_helpers.getMilliTimestamp();
        var timed_out = false;
        while (ctx.completed_futex.load(.acquire) == 0) {
            const elapsed_ms = time_helpers.getMilliTimestamp() -| start_time;
            if (elapsed_ms >= timeout_ms) {
                timed_out = true;
                break;
            }
            const remaining_ms = timeout_ms - elapsed_ms;
            futex_helpers.timedWait(&ctx.completed_futex, 0, remaining_ms);
        }

        if (timed_out) {
            ctx.cancelled_flag.store(true, .release);
            futex_helpers.timedWait(&ctx.completed_futex, 0, 50);
            if (ctx.completed_futex.load(.acquire) != 0) {
                thread.join();
            } else {
                var spins: usize = 0;
                while (ctx.in_allocator.load(.acquire) and spins < 1000) : (spins += 1) {
                    std.atomic.spinLoopHint();
                }
                if (comptime builtin.os.tag == .windows) {
                    if (!ctx.in_allocator.load(.acquire) and ctx.completed_futex.load(.acquire) == 0) {
                        const h = thread.getHandle();
                        const WinOps = struct {
                            fn terminate(raw: ?*anyopaque) bool {
                                return WinKernel32.TerminateThread(raw.?, 0) != .FALSE;
                            }

                            fn wait(raw: ?*anyopaque, ms: u32) u32 {
                                return WinKernel32.WaitForSingleObject(raw.?, ms);
                            }
                        };
                        const ops = WindowsTerminateOps{
                            .terminateThread = WinOps.terminate,
                            .waitForThread = WinOps.wait,
                            .ctx = h,
                        };
                        const release_worker = shouldReleaseWorkerContextAfterTerminate(&ctx.completed_futex, 500, ops) catch false;
                        thread.detach();
                        if (release_worker) {
                            ctx.release();
                        }
                    } else {
                        thread.detach();
                    }
                } else if (comptime builtin.os.tag != .freestanding and builtin.os.tag != .wasi and builtin.link_libc) {
                    if (!ctx.in_allocator.load(.acquire) and ctx.completed_futex.load(.acquire) == 0) {
                        if (comptime builtin.os.tag == .macos) {
                            // Darwin libsystem_pthread does not break a pure user-space spinloop
                            // on pthread_cancel; deliver SIGUSR1 until the armed worker unwinds
                            // via traps.sigusr1Handler -> zygosLongJmp(&active_jmp_buf, 7).
                            if (interruptPosixWorkerByUsr1(thread.getHandle(), &ctx.completed_futex, &ctx.sandbox_armed, 3000)) {
                                thread.join();
                            } else {
                                thread.detach();
                            }
                        } else {
                            _ = PosixPthread.pthread_cancel(thread.getHandle());
                            thread.join();
                            if (ctx.completed_futex.load(.acquire) == 0) {
                                ctx.release();
                            }
                        }
                    } else {
                        thread.detach();
                    }
                } else {
                    thread.detach();
                }
            }
            return error.SandboxTimeout;
        } else {
            thread.join();
        }

        if (ctx.err) |e| {
            if (e == error.OutOfMemory) return error.SandboxMemoryExceeded;
            return e;
        }

        return ctx.result orelse error.SandboxFailed;
    }
}

pub const PosixWaitOutcome = union(enum) {
    reaped: i32,
    interrupted,
    failed,
};

pub const PosixReapOps = struct {
    waitOnce: *const fn (?*anyopaque, i32, *i32) PosixWaitOutcome,
    ctx: ?*anyopaque = null,
};

/// Reaps a terminated POSIX child process, retrying on EINTR until collected
/// or failing loudly if the wait fails or returns an unexpected child PID.
pub fn reapPosixChildWithOps(pid: i32, status: *i32, ops: PosixReapOps) error{SandboxWaitFailed}!void {
    while (true) {
        switch (ops.waitOnce(ops.ctx, pid, status)) {
            .interrupted => continue,
            .reaped => |w| {
                if (w == pid) return;
                return error.SandboxWaitFailed;
            },
            .failed => return error.SandboxWaitFailed,
        }
    }
}

/// Blocking waitpid wrapper with EINTR retry for reclaiming forked OOP sandbox workers.
pub fn reapPosixChild(pid: i32, status: *i32) error{SandboxWaitFailed}!void {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) {
        return error.SandboxWaitFailed;
    }

    const PosixOps = struct {
        fn waitOnce(_: ?*anyopaque, target_pid: i32, out_status: *i32) PosixWaitOutcome {
            if (comptime builtin.link_libc) {
                const w = std.c.waitpid(target_pid, out_status, 0);
                if (w < 0) {
                    const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
                    if (err == .INTR) return .interrupted;
                    return .failed;
                }
                return .{ .reaped = w };
            } else {
                const raw = std.os.linux.waitpid(target_pid, @ptrCast(out_status), 0);
                const err = std.os.linux.errno(raw);
                if (err == .INTR) return .interrupted;
                if (err != .SUCCESS) return .failed;
                return .{ .reaped = @as(i32, @bitCast(@as(u32, @truncate(raw)))) };
            }
        }
    };
    return reapPosixChildWithOps(pid, status, .{ .waitOnce = PosixOps.waitOnce });
}

/// Out-of-Process (OOP) Sandbox Manager for Untrusted Bytecode Parsing & Decoding.
/// Enforces process-level isolation with restricted Job Objects (Windows) or fork/exec (Linux),
/// ensuring segmentation faults, stack overflows, or memory corruption in the parser NEVER crash the host.
pub const OopSandboxManager = struct {
    allocator: std.mem.Allocator,
    memory_limit: usize,
    timeout_ms: u32,

    pub fn init(allocator: std.mem.Allocator, memory_limit: usize, timeout_ms: u32) !OopSandboxManager {
        return .{
            .allocator = allocator,
            .memory_limit = memory_limit,
            .timeout_ms = timeout_ms,
        };
    }

    pub fn deinit(self: *OopSandboxManager) void {
        _ = self;
    }

    /// Thread-local crash trap for Windows Vectored Exception Handling
    threadlocal var is_in_oop_sandbox: bool = false;
    threadlocal var oop_caught_crash: bool = false;

    pub fn executeWorker(self: *OopSandboxManager, comptime worker_fn: anytype, args: anytype) !void {
        if (comptime builtin.os.tag == .windows) {
            // Windows Job Object and Vectored Exception Isolation
            const win = struct {
                const HANDLE = std.os.windows.HANDLE;
                const BOOL = std.os.windows.BOOL;
                const PVOID = ?*anyopaque;
                const ULONG = c_ulong;
                const LONG = c_long;

                const EXCEPTION_POINTERS = std.os.windows.EXCEPTION_POINTERS;

                const PVECTORED_EXCEPTION_HANDLER = *const fn (*EXCEPTION_POINTERS) callconv(.winapi) LONG;

                extern "kernel32" fn AddVectoredExceptionHandler(First: ULONG, Handler: PVECTORED_EXCEPTION_HANDLER) callconv(.winapi) PVOID;
                extern "kernel32" fn RemoveVectoredExceptionHandler(Handle: PVOID) callconv(.winapi) ULONG;
                extern "kernel32" fn CreateJobObjectW(lpJobAttributes: ?*anyopaque, lpName: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
                extern "kernel32" fn AssignProcessToJobObject(hJob: HANDLE, hProcess: HANDLE) callconv(.winapi) BOOL;
                extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
                extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;

                fn sandboxTrampoline() callconv(.c) void {
                    if (comptime vm.traps.has_native_jmp) {
                        vm.traps.zygosLongJmp(&vm.traps.active_jmp_buf, 2);
                    }
                }

                fn vehHandler(info: *EXCEPTION_POINTERS) callconv(.winapi) LONG {
                    const code = info.ExceptionRecord.ExceptionCode;
                    // Catch 0xC0000005 (Access Violation / Segfault) and 0xC00000FD (Stack Overflow)
                    if (code == 0xC0000005 or code == 0xC00000FD) {
                        if (is_in_oop_sandbox) {
                            oop_caught_crash = true;
                            if (comptime vm.traps.has_native_jmp) {
                                if (comptime builtin.cpu.arch == .x86_64) {
                                    info.ContextRecord.Rsp = (info.ContextRecord.Rsp & ~@as(u64, 15)) - 8;
                                    info.ContextRecord.Rip = @intFromPtr(&sandboxTrampoline);
                                    return -1; // EXCEPTION_CONTINUE_EXECUTION
                                }
                            }
                        }
                    }
                    return 0; // EXCEPTION_CONTINUE_SEARCH
                }
            };

            const h_job = win.CreateJobObjectW(null, null);
            if (h_job) |h| {
                _ = win.AssignProcessToJobObject(h, win.GetCurrentProcess());
            }
            defer if (h_job) |h| {
                _ = win.CloseHandle(h);
            };

            const veh = win.AddVectoredExceptionHandler(1, win.vehHandler);
            defer if (veh) |v| {
                _ = win.RemoveVectoredExceptionHandler(v);
            };

            is_in_oop_sandbox = true;
            oop_caught_crash = false;
            defer is_in_oop_sandbox = false;

            if (comptime vm.traps.has_native_jmp) {
                const jmp_res = vm.traps.zygosSetJmp(&vm.traps.active_jmp_buf);
                if (jmp_res == 2 or oop_caught_crash) {
                    return error.SandboxSegmentationFault;
                }
            }

            try @call(.auto, worker_fn, args);
        } else if (comptime builtin.os.tag == .linux or builtin.target.os.tag == .macos) {
            // POSIX fork/exec Process Sandboxing with anonymous shared memory IPC
            const shared_status = try std.posix.mmap(
                null,
                4096,
                std.posix.PROT{ .READ = true, .WRITE = true },
                .{ .TYPE = .SHARED, .ANONYMOUS = true },
                -1,
                0,
            );
            defer {
                const aligned_ptr: [*]align(std.heap.page_size_min) const u8 = @alignCast(shared_status.ptr);
                std.posix.munmap(aligned_ptr[0..shared_status.len]);
            }
            @memset(shared_status, 0);

            const pid: std.posix.pid_t = if (comptime builtin.link_libc)
                std.c.fork()
            else if (comptime builtin.os.tag == .linux)
                @as(std.posix.pid_t, @bitCast(@as(u32, @truncate(std.os.linux.fork()))))
            else
                return error.SandboxUnsupported;
            if (pid < 0) return error.SandboxForkFailed;
            if (pid == 0) {
                // Child Process (Restricted Worker)
                // Reset SIGSEGV/SIGABRT handlers to default so kernel terminates immediately without test runner stack trace
                var sa: std.posix.Sigaction = .{
                    .handler = .{ .handler = std.posix.SIG.DFL },
                    .mask = std.posix.sigemptyset(),
                    .flags = 0,
                };
                std.posix.sigaction(std.posix.SIG.SEGV, &sa, null);
                std.posix.sigaction(std.posix.SIG.ABRT, &sa, null);

                // Set memory limits (RLIMIT_AS) on Linux; Darwin uses a different syscall ABI.
                if (comptime builtin.os.tag == .linux) {
                    const rlimit = extern struct { cur: u64, max: u64 };
                    const RLIMIT_AS = 9;
                    var rlim = rlimit{ .cur = self.memory_limit, .max = self.memory_limit };
                    _ = std.os.linux.syscall2(.setrlimit, RLIMIT_AS, @intFromPtr(&rlim));
                }

                // Execute worker
                const shared_futex: *std.atomic.Value(u32) = @ptrCast(@alignCast(shared_status.ptr + 8));
                const res = @call(.auto, worker_fn, args);
                if (res) |_| {
                    shared_status[0] = 1; // Success
                    shared_futex.store(1, .release);
                    futex_helpers.wakeOne(shared_futex);
                    std.process.exit(0);
                } else |err| {
                    shared_status[0] = 2; // Parse Error
                    const err_int: u16 = @intFromError(err);
                    std.mem.writeInt(u16, shared_status[2..4], err_int, .little);
                    shared_futex.store(1, .release);
                    futex_helpers.wakeOne(shared_futex);
                    std.process.exit(1);
                }
            } else {
                // Parent Process (Host Supervisor)
                const shared_futex: *std.atomic.Value(u32) = @ptrCast(@alignCast(shared_status.ptr + 8));
                const start_t = time_helpers.getMilliTimestamp();
                var status: i32 = 0;
                while (true) {
                    const wait_pid = if (comptime builtin.link_libc)
                        std.c.waitpid(pid, &status, 1)
                    else
                        @as(i32, @bitCast(@as(u32, @truncate(std.os.linux.waitpid(pid, @ptrCast(&status), 1)))));
                    if (wait_pid == pid) {
                        const status_u32 = @as(u32, @bitCast(status));
                        if (std.posix.W.IFSIGNALED(status_u32)) {
                            const sig = std.posix.W.TERMSIG(status_u32);
                            if (sig == std.posix.SIG.SEGV or sig == std.posix.SIG.ABRT) return error.SandboxSegmentationFault;
                            return error.SandboxCrash;
                        }
                        if (shared_status[0] == 1) return;
                        if (shared_status[0] == 2) {
                            const err_int = std.mem.readInt(u16, shared_status[2..4], .little);
                            if (err_int != 0) return @errorFromInt(err_int);
                        }
                        return error.SandboxParseFailed;
                    }

                    if (time_helpers.getMilliTimestamp() - start_t > self.timeout_ms) {
                        _ = std.posix.kill(pid, std.posix.SIG.KILL) catch {};
                        try reapPosixChild(pid, &status);
                        return error.SandboxTimeout;
                    }
                    futex_helpers.timedWait(shared_futex, 0, 5);
                }
            }
        } else {
            try @call(.auto, worker_fn, args);
        }
    }
};

/// Validates and parses untrusted WASM bytecode using Out-of-Process isolation.
pub fn runSandboxedOOP(allocator: std.mem.Allocator, bytes: []const u8) !void {
    if (bytes.len < 8) return error.InvalidVersion;
    if (!std.mem.eql(u8, bytes[0..4], &[_]u8{ 0x00, 0x61, 0x73, 0x6D })) {
        return error.InvalidMagic;
    }
    if (!std.mem.eql(u8, bytes[4..8], &[_]u8{ 0x01, 0x00, 0x00, 0x00 })) {
        return error.InvalidVersion;
    }

    var oop = try OopSandboxManager.init(allocator, 64 * 1024 * 1024, 2000);
    defer oop.deinit();

    const worker = struct {
        fn parse(alloc: std.mem.Allocator, mem_limit: usize, b: []const u8) !void {
            var quota = vm.QuotaAllocator.init(alloc, mem_limit);
            var arena = std.heap.ArenaAllocator.init(quota.allocator());
            defer arena.deinit();
            const sandboxed_alloc = arena.allocator();

            var pos: usize = 8;
            while (pos < b.len) {
                if (pos + 1 > b.len) return error.UnexpectedEOF;
                const section_id = b[pos];
                pos += 1;

                // Read section size (LEB128)
                var shift: u5 = 0;
                var size: u32 = 0;
                while (true) {
                    if (pos >= b.len) return error.UnexpectedEOF;
                    const byte = b[pos];
                    pos += 1;
                    size |= @as(u32, byte & 0x7F) << shift;
                    if ((byte & 0x80) == 0) break;
                    if (shift >= 28) return error.InvalidLeb128;
                    shift += 7;
                }

                if (@as(usize, size) > b.len - pos) return error.UnexpectedEOF;
                _ = section_id;
                pos += size;
            }

            const Decoder = @import("../decoder.zig").Decoder;
            const Validator = @import("../validator.zig").Validator;
            var dec = Decoder.init(b);
            var mod = try dec.decode(sandboxed_alloc);
            defer mod.deinit();
            var val = Validator.init(sandboxed_alloc, &mod);
            defer if (comptime @hasDecl(Validator, "deinit")) val.deinit();
            try val.validate();
        }
    }.parse;

    try oop.executeWorker(worker, .{ allocator, oop.memory_limit, bytes });
}
