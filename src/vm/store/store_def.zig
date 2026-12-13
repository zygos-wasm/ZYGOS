//! store_def.zig — Core Store, Metrics, SafepointManager, and WASI context definitions

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const memory_store = @import("memory_store.zig");
const hardware_sandbox = @import("../hardware_sandbox.zig");
const table_store = @import("table_store.zig");
const instance_store = @import("instance_store.zig");
const continuation_mod = @import("../continuation.zig");
const interpreter_mod = @import("../interpreter.zig");

const MemoryInstance = memory_store.MemoryInstance;
const QuotaAllocator = memory_store.QuotaAllocator;
const TableInstance = table_store.TableInstance;
const Instance = instance_store.Instance;
const FunctionInstance = instance_store.FunctionInstance;
const GlobalInstance = instance_store.GlobalInstance;
const TagInstance = instance_store.TagInstance;
const Continuation = continuation_mod.Continuation;
const BlockingMutex = @import("../../module.zig").BlockingMutex;
const WaitForGraph = @import("../deadlock.zig").WaitForGraph;
const ExceptionInstance = @import("../types.zig").ExceptionInstance;
const Interpreter = interpreter_mod.Interpreter;
const WasmError = errors.WasmError;

pub const WasiHostContext = union(enum) {
    none: void,
    preview1: *anyopaque,
    preview2: *anyopaque,

    pub fn deinit(self: WasiHostContext, allocator: std.mem.Allocator) void {
        switch (self) {
            .none => {},
            .preview1 => |ctx_ptr| {
                const wasi_mod = @import("../../wasi.zig");
                const ctx = @as(*wasi_mod.WasiContext, @ptrCast(@alignCast(ctx_ptr)));
                ctx.deinit();
                allocator.destroy(ctx);
            },
            .preview2 => |ctx_ptr| {
                const preview2_mod = @import("../../wasi/preview2.zig");
                const ctx = @as(*preview2_mod.Preview2Context, @ptrCast(@alignCast(ctx_ptr)));
                ctx.deinit();
                allocator.destroy(ctx);
            },
        }
    }
};

pub const Metrics = struct {
    instr_count: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    call_count: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    memory_growth_count: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    trap_count: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    jit_ic_hits: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    jit_ic_misses: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    jit_devirt_hits: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    jit_trampoline_hits: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    /// Concurrent Background JIT Compilation
    bg_jit_jobs_enqueued: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    bg_jit_jobs_completed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    bg_jit_jobs_dropped: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    bg_jit_jobs_failed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    bg_jit_total_compile_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn incInstr(self: *Metrics) void {
        _ = self.instr_count.fetchAdd(1, .monotonic);
    }
    pub fn incCall(self: *Metrics) void {
        _ = self.call_count.fetchAdd(1, .monotonic);
    }
    pub fn incJitIcHit(self: *Metrics) void {
        _ = self.jit_ic_hits.fetchAdd(1, .monotonic);
    }
    pub fn incJitIcMiss(self: *Metrics) void {
        _ = self.jit_ic_misses.fetchAdd(1, .monotonic);
    }
    pub fn incJitDevirtHit(self: *Metrics) void {
        _ = self.jit_devirt_hits.fetchAdd(1, .monotonic);
    }
    pub fn incJitTrampolineHit(self: *Metrics) void {
        _ = self.jit_trampoline_hits.fetchAdd(1, .monotonic);
    }
    pub fn incBgJitEnqueued(self: *Metrics) void {
        _ = self.bg_jit_jobs_enqueued.fetchAdd(1, .monotonic);
    }
    pub fn incBgJitCompleted(self: *Metrics, compile_ns: u64) void {
        _ = self.bg_jit_jobs_completed.fetchAdd(1, .monotonic);
        _ = self.bg_jit_total_compile_ns.fetchAdd(compile_ns, .monotonic);
    }
    pub fn incBgJitDropped(self: *Metrics) void {
        _ = self.bg_jit_jobs_dropped.fetchAdd(1, .monotonic);
    }
    pub fn incBgJitFailed(self: *Metrics) void {
        _ = self.bg_jit_jobs_failed.fetchAdd(1, .monotonic);
    }
};

pub const SafepointManager = struct {
    active_threads: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    reached_safepoint: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    safepoint_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    // Registration bookkeeping: `active_threads` counts DISTINCT OS threads,
    // not registerThread() calls. A thread that re-enters (a nested
    // Interpreter.run on the same thread, e.g. a wasm `call`) only raises its
    // own depth. Counting executions instead made beginSafepoint wait for a
    // poll() that the parent execute -- blocked inside the `call` on the very
    // same thread -- could never perform: a guaranteed deadlock on the first
    // collection under a nested call.
    reg_lock: BlockingMutex = .{},
    reg_slots: [max_tracked_threads]?RegSlot = @splat(null),
    reg_overflow: u32 = 0,

    const max_tracked_threads: usize = 64;

    const RegSlot = struct {
        tid: std.Thread.Id,
        depth: u32,
    };

    pub fn registerThread(self: *SafepointManager) void {
        const tid = std.Thread.getCurrentId();
        self.reg_lock.lock();
        defer self.reg_lock.unlock();
        var empty_slot: ?usize = null;
        for (self.reg_slots, 0..) |slot, i| {
            if (slot) |entry| {
                if (entry.tid == tid) {
                    self.reg_slots[i].?.depth += 1;
                    return;
                }
            } else if (empty_slot == null) {
                empty_slot = i;
            }
        }
        if (empty_slot) |i| {
            self.reg_slots[i] = .{ .tid = tid, .depth = 1 };
            _ = self.active_threads.fetchAdd(1, .seq_cst);
        } else {
            // Slot table full (more than max_tracked_threads distinct threads
            // registered at once): count this thread directly so that
            // beginSafepoint still waits for it; unregisterThread balances
            // through reg_overflow.
            self.reg_overflow += 1;
            _ = self.active_threads.fetchAdd(1, .seq_cst);
        }
    }

    pub fn unregisterThread(self: *SafepointManager) void {
        const tid = std.Thread.getCurrentId();
        self.reg_lock.lock();
        defer self.reg_lock.unlock();
        for (self.reg_slots, 0..) |slot, i| {
            if (slot) |entry| {
                if (entry.tid == tid) {
                    if (entry.depth > 1) {
                        self.reg_slots[i].?.depth -= 1;
                    } else {
                        self.reg_slots[i] = null;
                        _ = self.active_threads.fetchSub(1, .seq_cst);
                    }
                    return;
                }
            }
        }
        if (self.reg_overflow > 0) {
            self.reg_overflow -= 1;
            _ = self.active_threads.fetchSub(1, .seq_cst);
        }
        // No matching registration on this thread: ignore. The count must
        // never underflow.
    }

    pub fn poll(self: *SafepointManager) void {
        if (self.safepoint_requested.load(.acquire)) {
            self.enterSafepoint();
        }
    }

    fn enterSafepoint(self: *SafepointManager) void {
        _ = self.reached_safepoint.fetchAdd(1, .seq_cst);
        while (self.safepoint_requested.load(.acquire)) {
            std.Thread.yield() catch {};
        }
        _ = self.reached_safepoint.fetchSub(1, .seq_cst);
    }

    pub fn beginSafepoint(self: *SafepointManager, is_active_thread: bool) void {
        self.safepoint_requested.store(true, .release);
        // Force all JIT threads to interrupt via Epoch Deadline
        const store: *Store = @alignCast(@fieldParentPtr("safepoint_mgr", self));
        const old_deadline = store.epoch_deadline;
        store.epoch_deadline = 0;
        defer store.epoch_deadline = old_deadline;

        while (true) {
            const active = self.active_threads.load(.acquire);
            const reached = self.reached_safepoint.load(.acquire);
            const target = active - @intFromBool(is_active_thread);
            if (reached >= target) break;
            std.Thread.yield() catch {};
        }
    }

    pub fn endSafepoint(self: *SafepointManager) void {
        self.safepoint_requested.store(false, .release);
    }
};

pub threadlocal var ffi_exception_msg: ?[]const u8 = null;
pub threadlocal var threadlocal_active_store: ?*Store = null;

pub const Store = struct {
    pub const NO_ACTIVE_THREAD: usize = std.math.maxInt(usize);

    allocator: std.mem.Allocator,
    parent: ?*Store = null,
    funcs: std.ArrayList(FunctionInstance) = .empty,
    tables: std.ArrayList(TableInstance) = .empty,
    mems: std.ArrayList(MemoryInstance) = .empty,
    globals: std.ArrayList(GlobalInstance) = .empty,
    tags: std.ArrayList(TagInstance) = .empty,
    gc_heap: @import("../../gc.zig").GcHeap,
    jit_pinned_refs: std.AutoHashMap(usize, void),
    fuel: ?usize = null,
    call_stack_depth: usize = 0,
    active_instance: ?*Instance = null,
    wasi_ctx: ?*anyopaque = null,
    wasi_ctx_owned: bool = false,
    wasi_version: u32 = 1,
    wasi_ctx_deinit_fn: ?*const fn (ctx_ptr: *anyopaque, allocator: std.mem.Allocator) void = null,
    gdb_state: ?*anyopaque = null,
    suspended_interpreter: ?*Interpreter = null,
    quota_allocator: ?*QuotaAllocator = null,
    tenant_quota: ?*@import("../tenant_quota.zig").TenantQuota = null,
    record_replay: ?*@import("../record_replay.zig").RecordReplayManager = null,
    metrics: Metrics = .{},
    epoch: u64 = 0,
    epoch_ptr: ?*align(8) const volatile u64 = null,
    epoch_deadline: u64 = std.math.maxInt(u64),
    next_epoch_store: ?*Store = null,
    prev_epoch_store: ?*Store = null,
    active_thread_tid: std.atomic.Value(usize) = std.atomic.Value(usize).init(NO_ACTIVE_THREAD),
    epoch_manager: ?*anyopaque = null,
    osr_callback: ?*const fn (*Store, *Interpreter, usize) bool = null,
    pgo_branch_callback: ?*const fn (*Store, u32, u32, bool) void = null,
    /// Opaque pointer to the active JitDispatcher (set via JitDispatcher.attachToStore)
    jit_dispatcher: ?*anyopaque = null,
    jit_dispatcher_backref: ?*anyopaque = null,
    jit_inline_caches: ?*anyopaque = null,
    jit_inline_caches_len: usize = 0,
    constant_time: bool = true,
    deterministic_relaxed_simd: bool = false,
    enforce_security_audit: bool = false,
    jit_host_stubs: ?*anyopaque = null,
    jit_host_stubs_mem: ?@import("../../jit.zig").JitMemory = null,
    jit_abi_trampolines: ?*anyopaque = null,
    jit_abi_trampolines_mem: ?@import("../../jit.zig").JitMemory = null,
    tsan_enabled: bool = false,
    active_exception: ?ExceptionInstance = null,
    preallocated_oom_exception: ?ExceptionInstance = null,
    telemetry: ?*@import("../../debug/telemetry.zig").TelemetryManager = null,
    scheduler: ?*anyopaque = null,
    deadlock_detector: ?*@import("../deadlock.zig").WaitForGraph = null,
    safepoint_mgr: SafepointManager = .{},
    thread_manager: @import("../threads.zig").ThreadManager = .{},
    active_continuation: ?*Continuation = null,
    continuations: std.ArrayList(*Continuation) = .empty,
    dirty_bitset: @import("../dirty_pages.zig").DirtyPageBitset = .{},
    retired_instances: std.ArrayList(*Instance) = .empty,

    /// Grants the current thread access to the protection key of every
    /// memory in the store (no-op for keyless memories and on platforms
    /// without protection keys). A thread that registers to run guest
    /// code works with those memories — host touches included — so the
    /// grant is an explicit act at registration, not a side effect of
    /// whichever thread happened to allocate the key.
    pub fn grantMemoryKeyAccess(self: *Store) void {
        for (self.mems.items) |*mem| {
            if (mem.virtual_mem) |*vmem| {
                if (vmem.sandbox) |*sb| sb.setAccess(true);
            }
        }
    }

    /// Opens a save/restore access window over the protection keys of all
    /// store memories: access is granted now, and AccessWindow.close()
    /// restores each key's previous access field exactly — the thread is
    /// never left sealed by an execution window.
    pub fn openMemoryKeyWindow(self: *Store) hardware_sandbox.AccessWindow {
        var window = hardware_sandbox.AccessWindow{};
        for (self.mems.items) |*mem| {
            if (mem.virtual_mem) |*vmem| {
                if (vmem.sandbox) |*sb| window.grant(sb);
            }
        }
        return window;
    }

    pub fn init(allocator: std.mem.Allocator) Store {
        const oom = ExceptionInstance{
            .tag_addr = 0,
            .values = &.{},
            .stack_trace = &.{},
        };
        var s: Store = .{
            .allocator = allocator,
            .gc_heap = @import("../../gc.zig").GcHeap.init(allocator),
            .jit_pinned_refs = std.AutoHashMap(usize, void).init(allocator),
            .parent = threadlocal_active_store,
            .preallocated_oom_exception = oom,
            .epoch_ptr = null,
            .epoch_deadline = std.math.maxInt(u64),
            .jit_dispatcher = null,
            .jit_inline_caches = null,
            .jit_inline_caches_len = 0,
        };
        s.metrics = .{};
        // The guest deadlock detector starts with the Store: without it, the
        // interpreter consulted an always-null field in the wait ops.
        if (allocator.create(WaitForGraph)) |graph| {
            graph.* = WaitForGraph.init(allocator);
            s.deadlock_detector = graph;
        } else |_| {}
        return s;
    }

    pub fn initTenant(allocator: std.mem.Allocator, tq: *@import("../tenant_quota.zig").TenantQuota) Store {
        var s = init(allocator);
        s.tenant_quota = tq.ref();
        return s;
    }

    pub fn initLimited(allocator: std.mem.Allocator, max_mem: usize) !Store {
        const qa = try allocator.create(QuotaAllocator);
        qa.* = QuotaAllocator.init(allocator, max_mem);
        const tracking_alloc = qa.allocator();
        const oom = ExceptionInstance{
            .tag_addr = 0,
            .values = &.{},
            .stack_trace = &.{},
        };
        var s: Store = .{
            .allocator = tracking_alloc,
            .gc_heap = @import("../../gc.zig").GcHeap.init(tracking_alloc),
            .jit_pinned_refs = std.AutoHashMap(usize, void).init(tracking_alloc),
            .quota_allocator = qa,
            .parent = threadlocal_active_store,
            .preallocated_oom_exception = oom,
        };
        // Same detector as the common Store, allocated by the tracked allocator.
        if (tracking_alloc.create(WaitForGraph)) |graph| {
            graph.* = WaitForGraph.init(tracking_alloc);
            s.deadlock_detector = graph;
        } else |_| {}
        return s;
    }

    /// Raises the preallocated out-of-memory exception as the active exception.
    /// Allocates nothing on this path: in a real OOM, allocating to build the
    /// exception would fail too — that is why the exception is born ready.
    pub fn raisePreallocatedOom(self: *Store) void {
        const oom = self.preallocated_oom_exception orelse return;
        if (self.active_exception) |*antiga| antiga.deinit(self.allocator);
        self.active_exception = oom;
    }

    pub fn updateTelemetryHeap(self: *Store) void {
        if (self.telemetry) |tel| {
            if (self.quota_allocator) |qa| {
                tel.recordHeapAlloc(qa.allocated_memory.load(.acquire));
            }
        }
    }

    pub fn updateTelemetryLinearMem(self: *Store) void {
        if (self.telemetry) |tel| {
            var total: usize = 0;
            for (self.mems.items) |m| {
                total += m.data.len;
            }
            tel.recordLinearMem(total);
        }
    }

    pub fn invalidateInlineCaches(self: *Store) void {
        if (comptime build_options.pure_interpreter or build_options.wasm_freestanding_minimal or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) return;
        if (self.jit_inline_caches) |caches_ptr| {
            const jit = @import("../../jit/dispatcher.zig");
            const slice = @as([*]jit.InlineCacheEntry, @ptrCast(@alignCast(caches_ptr)))[0..self.jit_inline_caches_len];
            for (slice) |*entry| {
                for (&entry.targets) |*t| {
                    @atomicStore(u32, &t.callee_idx, std.math.maxInt(u32), .release);
                    t.callee_ptr = null;
                    t.type_idx = std.math.maxInt(u32);
                }
            }
        } else if (self.jit_dispatcher) |disp_ptr| {
            const dispatcher = @import("../../jit/dispatcher.zig");
            const disp = @as(*dispatcher.JitDispatcher, @ptrCast(@alignCast(disp_ptr)));
            disp.invalidateInlineCaches();
        }
    }

    pub fn snapshot(self: *Store, allocator: std.mem.Allocator, instance: *Instance) !*@import("../snapshot.zig").Snapshot {
        return try @import("../snapshot.zig").Snapshot.create(allocator, self, instance);
    }

    pub fn restore(self: *Store, snap: *const @import("../snapshot.zig").Snapshot, instance: *Instance) !void {
        if (snap.memory_backing) |backing| {
            if (instance.mem_addrs.len > 0) {
                const mem = &self.mems.items[instance.mem_addrs[0]];
                if (mem.virtual_mem) |*vmem| {
                    try vmem.reset_pages();
                    try vmem.map_from_handle(backing);
                }
            }
        }
        for (instance.global_addrs, 0..) |addr, i| {
            self.globals.items[addr].value = snap.globals[i];
        }
    }

    /// Instant state restoration resetting exclusively dirty WASM pages
    pub fn restoreInstantSnapshot(self: *Store, instance: *Instance, clean_mem_bytes: []const u8) void {
        if (instance.mem_addrs.len > 0) {
            const mem = &self.mems.items[instance.mem_addrs[0]];
            const total_pages = mem.data.len / 65536;

            var page_idx: usize = 0;
            while (page_idx < total_pages) : (page_idx += 1) {
                if (mem.dirty_bitset.isDirty(page_idx) or self.dirty_bitset.isDirty(page_idx)) {
                    const offset = page_idx * 65536;
                    const len = @min(65536, mem.data.len - offset);
                    if (offset + len <= clean_mem_bytes.len) {
                        @memcpy(mem.data[offset .. offset + len], clean_mem_bytes[offset .. offset + len]);
                    } else {
                        @memset(mem.data[offset .. offset + len], 0);
                    }
                }
            }
            mem.dirty_bitset.clear();
        }
        self.dirty_bitset.clear();
    }

    /// Native OS Virtual Memory Decommit (OfferVirtualMemory / MADV_DONTNEED)
    pub fn decommitDirtyPagesOs(self: *Store, instance: *Instance) void {
        if (instance.mem_addrs.len > 0) {
            const mem = &self.mems.items[instance.mem_addrs[0]];
            const total_pages = mem.data.len / 65536;
            mem.dirty_bitset.decommitDirtyPagesOs(mem.data.ptr, total_pages);
        }
        self.dirty_bitset.clear();
    }

    pub fn attachEpochManager(self: *Store, epoch_mgr: anytype) void {
        const epoch_pkg = @import("../epoch.zig");
        const mgr = @as(*epoch_pkg.EpochManager, @ptrCast(@alignCast(epoch_mgr)));
        self.detachEpochManager();
        self.epoch_manager = mgr;
        self.epoch_ptr = mgr.getEpochPtr();
        mgr.registerStore(self);
    }

    pub fn detachEpochManager(self: *Store) void {
        if (self.epoch_manager) |mgr_ptr| {
            const epoch_pkg = @import("../epoch.zig");
            const mgr = @as(*epoch_pkg.EpochManager, @ptrCast(@alignCast(mgr_ptr)));
            mgr.unregisterStore(self);
            self.epoch_manager = null;
        }
    }

    pub fn setActiveThreadId(self: *Store, tid: ?std.Thread.Id) ?std.Thread.Id {
        const prev_raw = self.active_thread_tid.load(.acquire);
        const new_raw: usize = if (tid) |t|
            (if (comptime @typeInfo(std.Thread.Id) == .int) @intCast(t) else 1)
        else
            NO_ACTIVE_THREAD;
        self.active_thread_tid.store(new_raw, .release);
        return if (prev_raw == NO_ACTIVE_THREAD) null else (if (comptime @typeInfo(std.Thread.Id) == .int) @as(std.Thread.Id, @intCast(prev_raw)) else {});
    }

    pub fn getActiveThreadId(self: *const Store) ?std.Thread.Id {
        const raw = self.active_thread_tid.load(.acquire);
        return if (raw == NO_ACTIVE_THREAD) null else (if (comptime @typeInfo(std.Thread.Id) == .int) @as(std.Thread.Id, @intCast(raw)) else {});
    }

    pub fn deinit(self: *Store) void {
        if (threadlocal_active_store == self) threadlocal_active_store = null;
        self.detachEpochManager();

        if (self.jit_dispatcher_backref) |disp_ptr| {
            if (comptime !(build_options.pure_interpreter or build_options.wasm_freestanding_minimal or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding)) {
                const dispatcher = @import("../../jit/dispatcher.zig");
                const disp = @as(*dispatcher.JitDispatcher, @ptrCast(@alignCast(disp_ptr)));
                disp.detachFromStore(self);
            }
        }

        if (self.jit_host_stubs) |stubs_ptr| {
            const StubsMap = std.AutoHashMap(u32, ?*const anyopaque);
            var stubs = @as(*StubsMap, @ptrCast(@alignCast(stubs_ptr)));
            stubs.deinit();
            self.allocator.destroy(stubs);
            self.jit_host_stubs = null;
        }

        if (self.jit_host_stubs_mem) |*mem| {
            mem.deinit();
            self.jit_host_stubs_mem = null;
        }

        // 346d trampoline cache teardown (the fields are never set
        // in interpreter-only builds).
        if (comptime !(build_options.pure_interpreter or build_options.wasm_freestanding_minimal or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding)) {
            @import("../../jit/dispatcher/abi_trampolines.zig").destroyStoreCache(self);
        }

        if (self.jit_inline_caches) |caches_ptr| {
            if (comptime !(build_options.pure_interpreter or build_options.wasm_freestanding_minimal or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding)) {
                const jit = @import("../../jit_impl.zig");
                const slice = @as([*]jit.InlineCacheEntry, @ptrCast(@alignCast(caches_ptr)))[0..self.jit_inline_caches_len];
                self.allocator.free(slice);
            }
            self.jit_inline_caches = null;
        }

        self.thread_manager.deinit(self.allocator);

        for (self.continuations.items) |c| {
            c.deinit();
            self.allocator.destroy(c);
        }
        self.continuations.deinit(self.allocator);

        if (self.gdb_state) |opaque_gdb| {
            if (comptime !build_options.wasm_freestanding_minimal) {
                const GdbState = @import("../../gdb.zig").GdbState;
                const gdb = @as(*GdbState, @ptrCast(@alignCast(opaque_gdb)));
                gdb.deinit();
            }
            self.gdb_state = null;
        }

        if (self.suspended_interpreter) |int| {
            int.deinit();
            self.allocator.destroy(int);
            self.suspended_interpreter = null;
        }

        if (self.active_exception) |*exc| {
            exc.deinit(self.allocator);
            self.active_exception = null;
        }

        if (ffi_exception_msg) |msg| {
            const fallback_msg = "OutOfMemory: Failed to allocate exception message on Host FFI boundary";
            if (msg.ptr != fallback_msg.ptr) {
                self.allocator.free(msg);
            }
            ffi_exception_msg = null;
        }

        self.gc_heap.deinit();

        for (self.funcs.items) |*f| {
            f.deinit(self.allocator);
        }
        self.funcs.deinit(self.allocator);

        for (self.tables.items) |*t| {
            t.deinit(self.allocator);
        }
        self.tables.deinit(self.allocator);

        for (self.mems.items) |*m| {
            m.deinit(self.allocator);
        }
        self.mems.deinit(self.allocator);

        for (self.globals.items) |*g| {
            g.deinit(self.allocator);
        }
        self.globals.deinit(self.allocator);

        for (self.tags.items) |*tag| {
            tag.deinit(self.allocator);
        }
        self.tags.deinit(self.allocator);

        for (self.retired_instances.items) |inst| {
            inst.deinit();
        }
        self.retired_instances.deinit(self.allocator);

        if (self.telemetry) |tel| {
            tel.deinit();
            self.telemetry = null;
        }

        if (self.deadlock_detector) |graph| {
            graph.deinit();
            self.allocator.destroy(graph);
            self.deadlock_detector = null;
        }

        if (self.wasi_ctx_owned) {
            if (self.wasi_ctx) |ctx_ptr| {
                if (self.wasi_ctx_deinit_fn) |deinit_fn| {
                    deinit_fn(ctx_ptr, self.allocator);
                } else if (self.wasi_version == 2) {
                    const preview2_mod = @import("../../wasi/preview2.zig");
                    const ctx = @as(*preview2_mod.Preview2Context, @ptrCast(@alignCast(ctx_ptr)));
                    ctx.deinit();
                    self.allocator.destroy(ctx);
                } else {
                    const wasi_mod = @import("../../wasi.zig");
                    const WasiContext = wasi_mod.WasiContext;
                    const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));
                    ctx.deinit();
                    self.allocator.destroy(ctx);
                }
                self.wasi_ctx = null;
            }
        }

        self.jit_pinned_refs.deinit();

        if (self.tenant_quota) |tq| {
            tq.unref();
            self.tenant_quota = null;
        }

        if (self.quota_allocator) |qa| {
            const parent = qa.parent_allocator;
            parent.destroy(qa);
            self.quota_allocator = null;
        }
    }

    pub fn reset(self: *Store) void {
        if (self.jit_host_stubs) |stubs_ptr| {
            const StubsMap = std.AutoHashMap(u32, ?*const anyopaque);
            var stubs = @as(*StubsMap, @ptrCast(@alignCast(stubs_ptr)));
            stubs.deinit();
            self.allocator.destroy(stubs);
            self.jit_host_stubs = null;
        }

        if (self.jit_host_stubs_mem) |*mem| {
            mem.deinit();
            self.jit_host_stubs_mem = null;
        }

        // 346d trampoline cache teardown (the fields are never set
        // in interpreter-only builds).
        if (comptime !(build_options.pure_interpreter or build_options.wasm_freestanding_minimal or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding)) {
            @import("../../jit/dispatcher/abi_trampolines.zig").destroyStoreCache(self);
        }

        if (self.jit_inline_caches) |caches_ptr| {
            if (comptime !(build_options.pure_interpreter or build_options.wasm_freestanding_minimal or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding)) {
                const jit = @import("../../jit_impl.zig");
                const slice = @as([*]jit.InlineCacheEntry, @ptrCast(@alignCast(caches_ptr)))[0..self.jit_inline_caches_len];
                @memset(slice, .{});
            }
        }

        self.thread_manager.deinit(self.allocator);
        self.thread_manager = .{};

        continuation_mod.abortAllActiveContinuations(self);

        if (self.gdb_state) |opaque_gdb| {
            if (comptime !build_options.wasm_freestanding_minimal) {
                const GdbState = @import("../../gdb.zig").GdbState;
                const gdb = @as(*GdbState, @ptrCast(@alignCast(opaque_gdb)));
                gdb.deinit();
            }
            self.gdb_state = null;
        }

        if (self.suspended_interpreter) |int| {
            int.deinit();
            self.allocator.destroy(int);
            self.suspended_interpreter = null;
        }

        if (self.active_exception) |*exc| {
            exc.deinit(self.allocator);
            self.active_exception = null;
        }

        if (ffi_exception_msg) |msg| {
            const fallback_msg = "OutOfMemory: Failed to allocate exception message on Host FFI boundary";
            if (msg.ptr != fallback_msg.ptr) {
                self.allocator.free(msg);
            }
            ffi_exception_msg = null;
        }

        for (self.funcs.items) |*f| {
            f.deinit(self.allocator);
        }
        self.funcs.clearRetainingCapacity();

        for (self.tables.items) |*t| {
            t.deinit(self.allocator);
        }
        self.tables.clearRetainingCapacity();

        for (self.mems.items) |*m| {
            m.deinit(self.allocator);
        }
        self.mems.clearRetainingCapacity();

        for (self.globals.items) |*g| {
            g.deinit(self.allocator);
        }
        self.globals.clearRetainingCapacity();

        for (self.tags.items) |*tag| {
            tag.deinit(self.allocator);
        }
        self.tags.clearRetainingCapacity();

        for (self.retired_instances.items) |inst| {
            inst.deinit();
        }
        self.retired_instances.clearRetainingCapacity();

        self.gc_heap.deinit();
        self.gc_heap = @import("../../gc.zig").GcHeap.init(self.allocator);
        self.jit_pinned_refs.clearRetainingCapacity();
        self.active_instance = null;

        if (self.tenant_quota) |tq| {
            tq.unref();
            self.tenant_quota = null;
        }
    }

    pub fn setDynamicMemoryLimit(self: *Store, limit_bytes: usize) void {
        if (self.quota_allocator) |qa| {
            qa.setMaxMemory(limit_bytes);
        }
    }

    pub fn setDynamicThreadLimit(self: *Store, limit_threads: i32) void {
        self.thread_manager.setMaxThreads(limit_threads);
    }

    pub fn pinJitReference(self: *Store, ref: usize) !void {
        try self.jit_pinned_refs.put(ref, {});
    }

    pub fn unpinJitReference(self: *Store, ref: usize) void {
        _ = self.jit_pinned_refs.remove(ref);
    }

    /// Appends the store-held GC roots to `roots`: every global value, every
    /// non-null table element, and every pinned JIT reference. A heap object
    /// reachable only from the store (e.g. held by a mutable global while no
    /// frame references it) is still live and must survive collection.
    /// Table elements are index-typed in this runtime (funcref/externref
    /// handles, which the heap does not trace); the scan is where heap-typed
    /// elements enter the root set if table storage ever holds them.
    pub fn appendStoreRoots(self: *Store, roots: *std.ArrayList(types.Value), allocator: std.mem.Allocator) std.mem.Allocator.Error!void {
        for (self.globals.items) |global| {
            try roots.append(allocator, global.value);
        }
        for (self.tables.items) |table| {
            for (table.elements) |elem| {
                const idx = elem orelse continue;
                switch (table.ref_type) {
                    .funcref => try roots.append(allocator, .{ .funcref = idx }),
                    .externref => try roots.append(allocator, .{ .externref = idx }),
                    else => {},
                }
            }
        }
        var jit_iter = self.jit_pinned_refs.keyIterator();
        while (jit_iter.next()) |ref_ptr| {
            try roots.append(allocator, .{ .anyref = @ptrFromInt(ref_ptr.*) });
        }
    }
};
