const std = @import("std");
const module = @import("../module.zig");
const vm = @import("../vm.zig");
const types = @import("../types.zig");
const Value = types.Value;
const WasmError = @import("../errors.zig").WasmError;
const builtin = @import("builtin");
const guest_tls = @import("guest_tls.zig");

const CONTEXT = extern struct {
    P1Home: u64 = 0,
    P2Home: u64 = 0,
    P3Home: u64 = 0,
    P4Home: u64 = 0,
    P5Home: u64 = 0,
    P6Home: u64 = 0,
    ContextFlags: u32,
    MxCsr: u32 = 0,
    SegCs: u16 = 0,
    SegDs: u16 = 0,
    SegEs: u16 = 0,
    SegFs: u16 = 0,
    SegGs: u16 = 0,
    SegSs: u16 = 0,
    EFlags: u32 = 0,
    Dr0: u64 = 0,
    Dr1: u64 = 0,
    Dr2: u64 = 0,
    Dr3: u64 = 0,
    Dr6: u64 = 0,
    Dr7: u64 = 0,
    Rax: u64 = 0,
    Rcx: u64 = 0,
    Rdx: u64 = 0,
    Rbx: u64 = 0,
    Rsp: u64 = 0,
    Rbp: u64 = 0,
    Rsi: u64 = 0,
    Rdi: u64 = 0,
    R8: u64 = 0,
    R9: u64 = 0,
    R10: u64 = 0,
    R11: u64 = 0,
    R12: u64 = 0,
    R13: u64 = 0,
    R14: u64 = 0,
    R15: u64 = 0,
    Rip: u64,
};
const CONTEXT_CONTROL = 0x100000 | 0x00000001;

extern "kernel32" fn OpenThread(dwDesiredAccess: u32, bInheritHandle: i32, dwThreadId: u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn SuspendThread(hThread: *anyopaque) callconv(.winapi) u32;
extern "kernel32" fn ResumeThread(hThread: *anyopaque) callconv(.winapi) u32;
extern "kernel32" fn GetThreadContext(hThread: *anyopaque, lpContext: *CONTEXT) callconv(.winapi) i32;
extern "kernel32" fn SetThreadContext(hThread: *anyopaque, lpContext: *const CONTEXT) callconv(.winapi) i32;
extern "kernel32" fn GetThreadId(hThread: ?*anyopaque) callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(hObject: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

pub const ThreadState = struct {
    os_id: u32,
    posix_handle: if (builtin.os.tag != .windows) ?std.Thread.Handle else void = if (builtin.os.tag != .windows) null else {},
    is_ready: bool = false,
    interp_ptr: ?*anyopaque = null,
    store_ptr: ?*vm.Store = null,
    tls_base: u64 = 0,
    tls_size: u64 = 0,
    tls_alignment: u64 = 0,
    tls_mem_idx: usize = 0,
    tls_instance: ?*vm.Instance = null,
    in_host_call: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

pub const ThreadManager = struct {
    mutex: module.BlockingMutex = .{},
    active_count: std.atomic.Value(i32) = std.atomic.Value(i32).init(0),
    next_id: std.atomic.Value(i32) = std.atomic.Value(i32).init(1),
    max_threads: std.atomic.Value(i32) = std.atomic.Value(i32).init(100), // Safe default limit to prevent Denial of Service
    active_threads: ?std.AutoHashMap(i32, ThreadState) = null,

    pub fn setMaxThreads(self: *ThreadManager, limit: i32) void {
        self.max_threads.store(limit, .release);
    }

    pub fn lock(self: *ThreadManager) void {
        self.mutex.lock();
    }

    pub fn unlock(self: *ThreadManager) void {
        self.mutex.unlock();
    }

    pub fn deinit(self: *ThreadManager, allocator: std.mem.Allocator) void {
        _ = allocator;
        // Wait until all active threads exit safely, avoiding memory access violations
        while (self.active_count.load(.acquire) > 0) {
            std.Thread.yield() catch {};
        }
        self.lock();
        if (self.active_threads) |*map| {
            map.deinit();
            self.active_threads = null;
        }
        self.unlock();
    }

    pub fn spawn(self: *ThreadManager, allocator: std.mem.Allocator, store: *vm.Store, instance: *vm.Instance, func_idx: u32, arg: ?i32) WasmError!i32 {
        if (comptime builtin.single_threaded) {
            return error.InstantiationError;
        } else {
            if (func_idx >= instance.func_addrs.len) return error.ValidationError;
            const func_addr = instance.func_addrs[func_idx];
            if (func_addr >= store.funcs.items.len) return error.ValidationError;
            switch (store.funcs.items[func_addr]) {
                .wasm => {},
                .host => return error.ValidationError,
            }

            self.lock();
            defer self.unlock();

            if (self.active_threads == null) {
                self.active_threads = std.AutoHashMap(i32, ThreadState).init(allocator);
            }

            const current_active = self.active_count.load(.acquire);
            const max_thr = self.max_threads.load(.acquire);
            if (current_active >= max_thr) {
                return error.ThreadQuotaExceeded;
            }

            _ = self.active_count.fetchAdd(1, .release);
            errdefer _ = self.active_count.fetchSub(1, .release);

            const tid = self.next_id.fetchAdd(1, .monotonic);

            // Guest TLS (item 331c): allocate the new thread's block before
            // the thread starts and register the state up front, so the
            // thread can read its base from its first instruction. The
            // block's layout is recorded in the state with it, so the exit
            // path can release the block from the record alone.
            const tls_alloc = try guest_tls.allocateBlock(allocator, store, instance);
            errdefer if (self.active_threads) |*map| {
                _ = map.remove(tid);
            };
            errdefer guest_tls.releaseBlock(store, tls_alloc.mem_idx, tls_alloc.base, tls_alloc.size, tls_alloc.alignment);
            if (self.active_threads) |*map| {
                map.put(tid, .{ .os_id = 0, .is_ready = false, .store_ptr = store, .tls_base = tls_alloc.base, .tls_size = tls_alloc.size, .tls_alignment = tls_alloc.alignment, .tls_mem_idx = tls_alloc.mem_idx, .tls_instance = instance }) catch return error.OutOfMemory;
            }

            const Args = struct {
                store: *vm.Store,
                instance: *vm.Instance,
                func_idx: u32,
                arg: ?i32,
                allocator: std.mem.Allocator,
                tid: i32,
            };

            const runner = struct {
                fn run(ctx: Args) void {
                    const traps = @import("traps.zig");

                    // The exit cleanup is armed before anything that can
                    // return early. Spawn has already counted this thread,
                    // registered its state and allocated its guest TLS
                    // block, and this defer is the only path that undoes
                    // all three; the alternate-stack allocation below is
                    // one early return that must not skip it.
                    defer {
                        var exit_tls_base: u64 = 0;
                        var exit_tls_size: u64 = 0;
                        var exit_tls_alignment: u64 = 0;
                        var exit_tls_mem_idx: usize = 0;
                        var exit_tls_recorded = false;
                        ctx.store.thread_manager.lock();
                        if (ctx.store.thread_manager.active_threads) |*map| {
                            if (map.get(ctx.tid)) |state| {
                                exit_tls_base = state.tls_base;
                                exit_tls_size = state.tls_size;
                                exit_tls_alignment = state.tls_alignment;
                                exit_tls_mem_idx = state.tls_mem_idx;
                                exit_tls_recorded = true;
                            }
                            _ = map.remove(ctx.tid);
                        }
                        ctx.store.thread_manager.unlock();
                        // Guest TLS (item 331c, unit U3): the exited thread's
                        // block returns to the memory's recycled-block list.
                        // The release works from the layout recorded in the
                        // thread state at spawn, so it does not read the
                        // instance on the way out.
                        if (exit_tls_recorded) {
                            guest_tls.releaseBlock(ctx.store, exit_tls_mem_idx, exit_tls_base, exit_tls_size, exit_tls_alignment);
                        }
                        _ = ctx.store.thread_manager.active_count.fetchSub(1, .release);
                    }

                    // The alternate signal stack stays installed for the
                    // whole run of the guest: the block is held in a
                    // function-scope variable and the uninstall defer is
                    // armed on the function, so it executes when runner.run
                    // returns, after interp.run has finished. Armed after
                    // the exit cleanup above, LIFO order runs it first:
                    // the stack is disabled and the block freed before the
                    // exit cleanup releases the thread state.
                    var alt_stack_mem: []u8 = &.{};
                    if (comptime traps.has_posix_signals) {
                        const posix = std.posix;
                        var alt_stack: posix.stack_t = undefined;
                        alt_stack_mem = ctx.allocator.alloc(u8, 32 * 1024) catch return;
                        if (comptime @hasField(posix.stack_t, "ss_sp")) {
                            alt_stack.ss_sp = alt_stack_mem.ptr;
                            alt_stack.ss_size = alt_stack_mem.len;
                            alt_stack.ss_flags = 0;
                        } else {
                            alt_stack.sp = alt_stack_mem.ptr;
                            alt_stack.size = @intCast(alt_stack_mem.len);
                            alt_stack.flags = 0;
                        }
                        _ = posix.sigaltstack(&alt_stack, null) catch {};
                    }
                    defer if (alt_stack_mem.len > 0) {
                        if (comptime traps.has_posix_signals) {
                            const posix = std.posix;
                            var disable_stack: posix.stack_t = undefined;
                            if (comptime @hasField(posix.stack_t, "ss_sp")) {
                                disable_stack.ss_sp = null;
                                disable_stack.ss_flags = 2; // SS_DISABLE
                                disable_stack.ss_size = 0;
                            } else {
                                disable_stack.sp = undefined;
                                disable_stack.flags = 2; // SS_DISABLE
                                disable_stack.size = 0;
                            }
                            _ = posix.sigaltstack(&disable_stack, null) catch {};
                        }
                        ctx.allocator.free(alt_stack_mem);
                    };

                    const inner_alloc = ctx.allocator;
                    const target_func_addr = ctx.instance.func_addrs[ctx.func_idx];
                    const wasm_func = switch (ctx.store.funcs.items[target_func_addr]) {
                        .wasm => |w| w,
                        .host => return,
                    };

                    var num_locals: usize = wasm_func.type.params.len;
                    for (wasm_func.code.locals) |loc| {
                        num_locals = std.math.add(usize, num_locals, loc.count) catch return;
                    }
                    const locals = inner_alloc.alloc(Value, num_locals) catch return;
                    @memset(locals, .{ .i32 = 0 });
                    var offset: usize = wasm_func.type.params.len;
                    for (wasm_func.code.locals) |loc| {
                        const def = vm.defaultValue(loc.type);
                        var k: usize = 0;
                        while (k < loc.count) : (k += 1) {
                            locals[offset] = def;
                            offset += 1;
                        }
                    }

                    if (wasm_func.type.params.len == 1 and ctx.arg != null) {
                        locals[0] = .{ .i32 = ctx.arg.? };
                    }

                    var interp = vm.Interpreter.init(inner_alloc, ctx.store, target_func_addr);
                    interp.thread_id = ctx.tid;
                    defer interp.deinit();

                    interp.frame_stack.frames.append(inner_alloc, .{
                        .module_instance = ctx.instance,
                        .locals = locals,
                    }) catch {
                        inner_alloc.free(locals);
                        return;
                    };

                    traps.initTraps();
                    @atomicStore(bool, &traps.is_in_interpreter, true, .seq_cst);
                    defer @atomicStore(bool, &traps.is_in_interpreter, false, .seq_cst);

                    const setjmp_res = traps.zygosSetJmp(&traps.active_jmp_buf);
                    if (setjmp_res == 0) {
                        ctx.store.thread_manager.lock();
                        if (ctx.store.thread_manager.active_threads) |*map| {
                            if (map.getPtr(ctx.tid)) |state| {
                                if (comptime builtin.os.tag == .linux) {
                                    state.os_id = @bitCast(std.os.linux.gettid());
                                }
                                state.is_ready = true;
                                state.interp_ptr = &interp;
                                state.store_ptr = ctx.store;
                            }
                        }
                        ctx.store.thread_manager.unlock();

                        _ = interp.run(wasm_func.code.code, wasm_func.jump_table, wasm_func.type.results.len) catch {};
                    }
                }
            };

            const thread = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, runner.run, .{Args{
                .store = store,
                .instance = instance,
                .func_idx = func_idx,
                .arg = arg,
                .allocator = allocator,
                .tid = tid,
            }}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ThreadQuotaExceeded => return error.ThreadQuotaExceeded,
                else => return error.InstantiationError,
            };

            if (comptime builtin.os.tag == .windows) {
                const thread_os_id = GetThreadId(thread.getHandle());
                if (self.active_threads) |*map| {
                    map.put(tid, .{ .os_id = thread_os_id, .is_ready = false, .store_ptr = store, .tls_base = tls_alloc.base, .tls_size = tls_alloc.size, .tls_alignment = tls_alloc.alignment, .tls_mem_idx = tls_alloc.mem_idx, .tls_instance = instance }) catch {};
                }
            } else {
                const raw_id: u32 = @truncate(switch (@typeInfo(std.Thread.Handle)) {
                    .pointer => @intFromPtr(thread.getHandle()),
                    .int => @as(usize, @intCast(thread.getHandle())),
                    else => @as(usize, @intCast(tid)),
                });
                if (self.active_threads) |*map| {
                    map.put(tid, .{
                        .os_id = raw_id,
                        .posix_handle = thread.getHandle(),
                        .is_ready = false,
                        .store_ptr = store,
                        .tls_base = tls_alloc.base,
                        .tls_size = tls_alloc.size,
                        .tls_alignment = tls_alloc.alignment,
                        .tls_mem_idx = tls_alloc.mem_idx,
                        .tls_instance = instance,
                    }) catch {};
                }
            }

            // Detaching allows system resources to be automatically reclaimed by the OS immediately when the thread exits
            thread.detach();
            return tid;
        }
    }

    /// The TLS block base registered for a live thread, when that thread
    /// was spawned for the given instance; null otherwise.
    pub fn tlsBaseFor(self: *ThreadManager, tid: i32, instance: *vm.Instance) ?u64 {
        self.lock();
        defer self.unlock();
        const map = self.active_threads orelse return null;
        const state = map.get(tid) orelse return null;
        if (state.tls_instance != instance) return null;
        return state.tls_base;
    }

    pub fn preemptivelyAbortThread(self: *ThreadManager, tid: i32) !void {
        self.lock();
        defer self.unlock();

        while (true) {
            const map = self.active_threads orelse return error.ThreadNotFound;
            const state = map.get(tid) orelse return error.ThreadNotFound;
            if (state.is_ready) break;
            self.unlock();
            std.Thread.yield() catch {};
            self.lock();
        }

        if (comptime builtin.os.tag == .windows) {
            const map = self.active_threads orelse return error.ThreadNotFound;
            const state = map.get(tid) orelse return error.ThreadNotFound;
            const thread_os_id = state.os_id;

            const h = OpenThread(0x0002 | 0x0008 | 0x0010 | 0x0040 | 0x000F0000 | 0x00100000 | 0xFFFF, 0, thread_os_id) orelse return error.SystemResources;
            defer _ = CloseHandle(h);

            _ = SuspendThread(h);
            var ctx: CONTEXT align(16) = undefined;
            ctx.ContextFlags = CONTEXT_CONTROL;
            if (GetThreadContext(h, &ctx) == 0) {
                _ = ResumeThread(h);
                return error.SystemResources;
            }

            const w_handler = @import("traps_windows.zig").WindowsTrapHandler;
            ctx.Rsp = (ctx.Rsp & ~@as(u64, 15)) - 8;
            ctx.Rip = @intFromPtr(&w_handler.zygosPreemptiveAbortWrapper);

            if (SetThreadContext(h, &ctx) == 0) {
                _ = ResumeThread(h);
                return error.SystemResources;
            }
            _ = ResumeThread(h);
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            const map = self.active_threads orelse return error.ThreadNotFound;
            const state = map.get(tid) orelse return error.ThreadNotFound;
            const sig_usr1: c_int = @intCast(@backingInt(std.posix.SIG.USR1));
            var signaled = false;

            if (comptime builtin.link_libc) {
                if (state.posix_handle) |h| {
                    const c = struct {
                        extern "c" fn pthread_kill(thread: std.Thread.Handle, sig: c_int) c_int;
                    };
                    if (c.pthread_kill(h, sig_usr1) == 0) {
                        signaled = true;
                    }
                }
            }
            if (!signaled and comptime builtin.os.tag == .linux) {
                const rc = std.os.linux.tgkill(std.os.linux.getpid(), @bitCast(state.os_id), sig_usr1);
                if (std.os.linux.errno(rc) == .SUCCESS) {
                    signaled = true;
                }
            }
            if (!signaled or state.in_host_call.load(.acquire)) {
                if (state.store_ptr) |st| {
                    st.interruption.requestAbort();
                }
            }
        }
    }
};
