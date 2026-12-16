const std = @import("std");
const builtin = @import("builtin");
const module = @import("../module.zig");
const continuation_mod = @import("../vm/continuation.zig");
const stack_fx = @import("../jit/stack_switching_fx.zig");

pub const FiberContext = continuation_mod.FiberContext;
pub const switchNativeContext = continuation_mod.switchNativeContext;
pub const Continuation = continuation_mod.Continuation;
pub const ContinuationState = continuation_mod.ContinuationState;

pub const CpuFiberRegisters = stack_fx.CpuFiberRegisters;
pub const ContinuationStack = stack_fx.ContinuationStack;
pub const WasmFxStackEngine = stack_fx.WasmFxStackEngine;
pub const switchFiberContext = stack_fx.switchFiberContext;

pub const FiberTaskState = enum(u8) {
    ready = 0,
    running = 1,
    suspended_on_io = 2,
    completed = 3,
    cancelled = 4,
};

pub const TaskCallback = *const fn (ctx: ?*anyopaque) anyerror!bool;
pub const NativeFiberEntryFn = *const fn (arg: u64) callconv(.c) u64;

threadlocal var tls_active_fiber_task: ?*WasmFxFiberTask = null;

pub const WasmFxFiberTask = struct {
    task_id: u32,
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(FiberTaskState.ready)),
    awaited_resource_id: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    executing_on_thread: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    quota_released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stack: ?*ContinuationStack = null,
    host_regs: CpuFiberRegisters = .{},
    callback: ?TaskCallback = null,
    user_ctx: ?*anyopaque = null,
    native_entry_fn: u64 = 0,
    native_arg: u64 = 0,
    result_value: u64 = 0,
    last_error: ?anyerror = null,
    resume_count: @import("../sync/atomic64.zig").AtomicU64 = @import("../sync/atomic64.zig").AtomicU64.init(0),

    pub fn getState(self: *const WasmFxFiberTask) FiberTaskState {
        return @fromBackingInt(@intCast(self.state.load(.acquire)));
    }

    pub fn setState(self: *WasmFxFiberTask, new_state: FiberTaskState) void {
        self.state.store(@backingInt(new_state), .release);
    }

    pub fn casState(self: *WasmFxFiberTask, expected: FiberTaskState, new_state: FiberTaskState) bool {
        return self.state.cmpxchgStrong(
            @backingInt(expected),
            @backingInt(new_state),
            .acq_rel,
            .acquire,
        ) == null;
    }
};

fn fiberTaskTrampoline() callconv(.c) void {
    while (true) {
        const task = tls_active_fiber_task orelse unreachable;
        const stk = task.stack orelse unreachable;

        if (task.callback) |cb| {
            if (cb(task.user_ctx)) |completed| {
                if (completed) {
                    task.setState(.completed);
                    WasmFxStackEngine.completeContinuation(stk, 1);
                } else {
                    if (task.getState() == .running) {
                        task.setState(.ready);
                    }
                    WasmFxStackEngine.suspendContinuation(stk, 0);
                }
            } else |err| {
                task.last_error = err;
                task.setState(.cancelled);
                WasmFxStackEngine.completeContinuation(stk, 0);
            }
        } else if (task.native_entry_fn != 0) {
            const fn_ptr: NativeFiberEntryFn = @ptrFromInt(task.native_entry_fn);
            const res = fn_ptr(task.native_arg);
            task.result_value = res;
            stk.payload_value = res;
            task.setState(.completed);
            WasmFxStackEngine.completeContinuation(stk, res);
        } else {
            task.setState(.completed);
            WasmFxStackEngine.completeContinuation(stk, 1);
        }
    }
}

/// WasmFX Cooperative Fiber Scheduler for WASI 0.3 Async Streams and Futures
pub const WasmFxFiberScheduler = struct {
    allocator: std.mem.Allocator,
    stack_engine: WasmFxStackEngine,
    tasks: std.AutoHashMapUnmanaged(u32, *WasmFxFiberTask) = .empty,
    next_task_id: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    active_task_id: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    total_context_switches: @import("../sync/atomic64.zig").AtomicU64 = @import("../sync/atomic64.zig").AtomicU64.init(0),
    ready_epoch: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    mutex: module.BlockingMutex = .{},
    tenant_quota: ?*@import("../vm/tenant_quota.zig").TenantQuota = null,

    fn lock(self: *WasmFxFiberScheduler) void {
        self.mutex.lock();
    }

    fn unlock(self: *WasmFxFiberScheduler) void {
        self.mutex.unlock();
    }

    fn releaseQuotaOnce(self: *WasmFxFiberScheduler, task: *WasmFxFiberTask) void {
        if (self.tenant_quota) |tq| {
            if (!task.quota_released.swap(true, .acq_rel)) {
                tq.releaseFiber();
            }
        }
    }

    fn signalReadyEpoch(self: *WasmFxFiberScheduler) void {
        _ = self.ready_epoch.fetchAdd(1, .acq_rel);
        module.futexWake(&self.ready_epoch, true);
    }

    pub fn init(allocator: std.mem.Allocator) !WasmFxFiberScheduler {
        return .{
            .allocator = allocator,
            .stack_engine = try WasmFxStackEngine.init(allocator),
        };
    }

    pub fn deinit(self: *WasmFxFiberScheduler) void {
        self.lock();
        defer self.unlock();

        var it = self.tasks.valueIterator();
        while (it.next()) |task_ptr| {
            const task = task_ptr.*;
            self.releaseQuotaOnce(task);
            if (task.stack) |stk| {
                self.stack_engine.arena.releaseStack(stk);
            }
            self.allocator.destroy(task);
        }
        self.tasks.deinit(self.allocator);
        self.stack_engine.deinit();
    }

    pub fn spawnCooperativeTask(
        self: *WasmFxFiberScheduler,
        callback: ?TaskCallback,
        user_ctx: ?*anyopaque,
    ) !u32 {
        self.lock();
        defer self.unlock();

        if (self.tenant_quota) |tq| {
            if (!tq.reserveFiber()) return error.TenantQuotaExceeded;
        }
        errdefer if (self.tenant_quota) |tq| tq.releaseFiber();

        const id = self.next_task_id.fetchAdd(1, .monotonic);
        const task = try self.allocator.create(WasmFxFiberTask);
        errdefer self.allocator.destroy(task);

        const stk = try self.stack_engine.createContinuation(@intFromPtr(&fiberTaskTrampoline), id);
        errdefer self.stack_engine.arena.releaseStack(stk);

        task.* = .{
            .task_id = id,
            .stack = stk,
            .callback = callback,
            .user_ctx = user_ctx,
        };
        try self.tasks.put(self.allocator, id, task);
        self.signalReadyEpoch();
        return id;
    }

    pub fn spawnNativeFiber(
        self: *WasmFxFiberScheduler,
        entry_fn: u64,
        arg_val: u64,
    ) !u32 {
        self.lock();
        defer self.unlock();

        if (self.tenant_quota) |tq| {
            if (!tq.reserveFiber()) return error.TenantQuotaExceeded;
        }
        errdefer if (self.tenant_quota) |tq| tq.releaseFiber();

        const id = self.next_task_id.fetchAdd(1, .monotonic);
        const task = try self.allocator.create(WasmFxFiberTask);
        errdefer self.allocator.destroy(task);

        const stk = try self.stack_engine.createContinuation(@intFromPtr(&fiberTaskTrampoline), arg_val);
        errdefer self.stack_engine.arena.releaseStack(stk);

        task.* = .{
            .task_id = id,
            .stack = stk,
            .native_entry_fn = entry_fn,
            .native_arg = arg_val,
        };
        try self.tasks.put(self.allocator, id, task);
        self.signalReadyEpoch();
        return id;
    }

    pub fn suspendOnResource(self: *WasmFxFiberScheduler, task_id: u32, resource_id: u32) !void {
        self.lock();
        const task = self.tasks.get(task_id) orelse {
            self.unlock();
            return error.InvalidFiberTask;
        };
        const st = task.getState();
        if (st == .completed or st == .cancelled) {
            self.unlock();
            return;
        }
        task.awaited_resource_id.store(resource_id, .release);
        task.setState(.suspended_on_io);
        _ = self.total_context_switches.fetchAdd(1, .monotonic);
        self.unlock();

        if (tls_active_fiber_task) |active| {
            if (active.task_id == task_id) {
                if (active.stack) |stk| {
                    WasmFxStackEngine.suspendContinuation(stk, resource_id);
                }
            }
        }
    }

    pub fn notifyResourceReady(self: *WasmFxFiberScheduler, resource_id: u32) usize {
        self.lock();
        var woken: usize = 0;
        var it = self.tasks.valueIterator();
        while (it.next()) |task_ptr| {
            const task = task_ptr.*;
            if (task.getState() == .suspended_on_io and task.awaited_resource_id.load(.acquire) == resource_id) {
                task.awaited_resource_id.store(0, .release);
                task.setState(.ready);
                woken += 1;
            }
        }
        self.unlock();
        if (woken > 0) {
            self.signalReadyEpoch();
        }
        return woken;
    }

    pub fn cancelTask(self: *WasmFxFiberScheduler, task_id: u32) void {
        self.lock();
        if (self.tasks.get(task_id)) |task| {
            const st = task.getState();
            if (st != .completed and st != .cancelled) {
                task.setState(.cancelled);
                self.releaseQuotaOnce(task);
            }
        }
        self.unlock();
    }

    pub fn waitForReadySignal(self: *WasmFxFiberScheduler) void {
        const epoch = self.ready_epoch.load(.acquire);
        self.lock();
        var has_ready = false;
        var it = self.tasks.valueIterator();
        while (it.next()) |task_ptr| {
            if (task_ptr.*.getState() == .ready) {
                has_ready = true;
                break;
            }
        }
        self.unlock();
        if (has_ready) return;
        module.futexWait(&self.ready_epoch, epoch);
    }

    pub fn pollReadyTasks(self: *WasmFxFiberScheduler) !usize {
        var ready_ids: std.ArrayList(u32) = .empty;
        defer ready_ids.deinit(self.allocator);

        self.lock();
        var it = self.tasks.valueIterator();
        while (it.next()) |task_ptr| {
            const task = task_ptr.*;
            if (task.getState() == .ready and !task.executing_on_thread.load(.acquire)) {
                try ready_ids.append(self.allocator, task.task_id);
            }
        }
        self.unlock();

        var executed: usize = 0;
        for (ready_ids.items) |tid| {
            self.lock();
            const maybe_task = self.tasks.get(tid);
            self.unlock();

            if (maybe_task) |task| {
                // Prevent concurrent resume while another thread's context switch is still unwinding
                if (task.executing_on_thread.swap(true, .acq_rel)) continue;
                defer task.executing_on_thread.store(false, .release);

                if (!task.casState(.ready, .running)) continue;

                self.active_task_id.store(tid, .release);
                _ = task.resume_count.fetchAdd(1, .monotonic);
                _ = self.total_context_switches.fetchAdd(1, .monotonic);

                if (task.stack) |stk| {
                    const prev_task = tls_active_fiber_task;
                    tls_active_fiber_task = task;
                    defer tls_active_fiber_task = prev_task;

                    _ = self.stack_engine.resumeContinuation(stk, &task.host_regs);
                    const final_state = task.getState();
                    if (final_state == .completed or final_state == .cancelled or stk.state == .completed) {
                        self.releaseQuotaOnce(task);
                    }
                    if (final_state == .ready) {
                        self.signalReadyEpoch();
                    }
                } else if (task.callback) |cb| {
                    const completed = cb(task.user_ctx) catch |err| {
                        task.last_error = err;
                        task.setState(.cancelled);
                        self.releaseQuotaOnce(task);
                        self.active_task_id.store(0, .release);
                        return err;
                    };
                    if (completed) {
                        task.setState(.completed);
                        self.releaseQuotaOnce(task);
                    } else if (task.getState() == .running) {
                        task.setState(.ready);
                        self.signalReadyEpoch();
                    }
                } else {
                    task.setState(.completed);
                    self.releaseQuotaOnce(task);
                }

                self.active_task_id.store(0, .release);
                if (task.last_error) |err| {
                    task.last_error = null;
                    return err;
                }
                executed += 1;
            }
        }
        return executed;
    }

    pub fn getTaskState(self: *WasmFxFiberScheduler, task_id: u32) ?FiberTaskState {
        self.lock();
        defer self.unlock();

        const task = self.tasks.get(task_id) orelse return null;
        return task.getState();
    }

    pub fn getTaskResult(self: *WasmFxFiberScheduler, task_id: u32) ?u64 {
        self.lock();
        defer self.unlock();

        const task = self.tasks.get(task_id) orelse return null;
        return task.result_value;
    }
};
