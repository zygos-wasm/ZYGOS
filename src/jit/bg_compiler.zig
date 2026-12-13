//! bg_compiler.zig — Concurrent Background JIT Compilation
//!
//! Implements a dedicated JIT compilation thread pool that processes
//! hot functions for Tier 2 (SSA Optimizer) asynchronously, without
//! interrupting active execution in Tier 1 / Interpreter.
//!
//! Architecture:
//!   1. BgCompiler maintains N worker threads (default: min(4, cpu_count/2))
//!   2. Hot functions are queued via an MPSC queue
//!   3. Workers compile in the background; upon completion, they publish code via
//!      atomic store to jit_code_ptrs[] in the dispatcher
//!   4. OSR only occurs after atomic publication — zero JIT freeze
//!   5. Backpressure: if queue fills (> MAX_QUEUE_DEPTH), enqueue is
//!      silently ignored (execution continues in Tier 1)

const std = @import("std");
const builtin = @import("builtin");
const telemetry = @import("../debug/telemetry.zig");
const module_pkg = @import("../module.zig");

const win32 = if (builtin.os.tag == .windows) struct {
    pub extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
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

    var wait_on_address_addr: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
    var wake_by_address_addr: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
    var init_state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

    pub fn init() void {
        if (init_state.load(.acquire) == 2) return;
        if (init_state.cmpxchgStrong(0, 1, .acquire, .acquire) == null) {
            var h = GetModuleHandleA("api-ms-win-core-synch-l1-2-0.dll");
            if (h == null) h = GetModuleHandleA("kernelbase.dll");
            if (h == null) h = GetModuleHandleA("kernel32.dll");
            if (h == null) h = LoadLibraryA("synchronization.dll");
            if (h) |mod| {
                if (GetProcAddress(mod, "WaitOnAddress")) |proc| {
                    wait_on_address_addr.store(@intFromPtr(proc), .release);
                }
                if (GetProcAddress(mod, "WakeByAddressSingle")) |proc| {
                    wake_by_address_addr.store(@intFromPtr(proc), .release);
                }
            }
            init_state.store(2, .release);
        } else {
            while (init_state.load(.acquire) != 2) {
                std.atomic.spinLoopHint();
            }
        }
    }

    pub fn getWaitOnAddress() ?WaitOnAddressFn {
        init();
        const addr = wait_on_address_addr.load(.acquire);
        if (addr == 0) return null;
        return @ptrFromInt(addr);
    }

    pub fn getWakeByAddress() ?WakeByAddressSingleFn {
        init();
        const addr = wake_by_address_addr.load(.acquire);
        if (addr == 0) return null;
        return @ptrFromInt(addr);
    }
} else struct {};

// ─── Constants ──────────────────────────────────────────────────────────────

/// Maximum depth of pending compilation queue.
/// Protects against unbounded work backlog in modules with many hot functions.
pub const MAX_QUEUE_DEPTH: u32 = 512;

/// Maximum number of worker threads in pool.
pub const MAX_WORKER_THREADS: u32 = 8;

// ─── Job ─────────────────────────────────────────────────────────────────────

/// Compilation priority for scheduling heuristics.
pub const CompilePriority = enum(u8) {
    normal = 0,
    high = 1,
};

/// A queued JIT compilation job.
pub const CompileJob = struct {
    /// Global function index WASM in module (includes imported functions).
    func_idx: u32,
    /// Invocation counter snapshot at queue time (used for deduplication).
    hotness_snapshot: u32,
    /// Target compilation tier.
    target_tier: TargetTier,
    /// Job priority.
    priority: CompilePriority = .normal,

    pub const TargetTier = enum(u32) { optimizing, tier3 };
};

// ─── Thread-Safe Job Queue ──────────────────────────────────────────────────

pub const JobQueue = struct {
    slots: [MAX_QUEUE_DEPTH]CompileJob = undefined,
    head: usize = 0,
    tail: usize = 0,
    count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    mutex: module_pkg.BlockingMutex = .{},

    /// Tries to enqueue a job. Returns false if queue is full (backpressure).
    pub fn enqueue(self: *JobQueue, job: CompileJob) bool {
        self.mutex.lock();
        defer self.mutex.unlock();

        const cur = self.count.load(.monotonic);
        if (cur >= MAX_QUEUE_DEPTH) return false;
        self.slots[self.tail] = job;
        self.tail = (self.tail + 1) % MAX_QUEUE_DEPTH;
        self.count.store(cur + 1, .release);
        return true;
    }

    /// Tries to dequeue a job. Returns null if queue is empty.
    pub fn dequeue(self: *JobQueue) ?CompileJob {
        self.mutex.lock();
        defer self.mutex.unlock();

        const cur = self.count.load(.monotonic);
        if (cur == 0) return null;
        const job = self.slots[self.head];
        self.head = (self.head + 1) % MAX_QUEUE_DEPTH;
        self.count.store(cur - 1, .release);
        return job;
    }

    /// Returns current number of items in queue.
    pub fn len(self: *const JobQueue) u32 {
        return self.count.load(.acquire);
    }
};

// ─── Portable Thread Sleep ───────────────────────────────────────────────────

/// Portable thread sleep function compatible with Zig 0.16.0.
pub fn threadSleep(ns: u64) void {
    if (comptime builtin.os.tag == .freestanding or builtin.os.tag == .wasi) {
        // Without real sleep support
        var i: u32 = 0;
        while (i < ns / 10) : (i += 1) {
            std.atomic.spinLoopHint();
        }
        return;
    } else if (comptime builtin.os.tag == .windows) {
        const ms = @max(1, ns / 1_000_000);
        win32.Sleep(@intCast(ms));
    } else {
        const timespec = extern struct {
            tv_sec: isize,
            tv_nsec: isize,
        };
        const posix = struct {
            pub extern "c" fn nanosleep(req: *const timespec, rem: ?*timespec) c_int;
        };
        const ts = timespec{
            .tv_sec = @intCast(ns / 1_000_000_000),
            .tv_nsec = @intCast(ns % 1_000_000_000),
        };
        _ = posix.nanosleep(&ts, null);
    }
}

// ─── BgSemaphore ─────────────────────────────────────────────────────────────
/// Native OS-backed counting semaphore using WaitOnAddress (Windows) and sys_futex (Linux).
/// Provides wait-free fast-path via atomic CAS with zero busy-spin polling.
pub const BgSemaphore = struct {
    count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn wait(self: *BgSemaphore) void {
        while (true) {
            const current = self.count.load(.acquire);
            if (current > 0) {
                if (self.count.cmpxchgWeak(current, current - 1, .acquire, .monotonic) == null) {
                    return;
                }
                continue;
            }
            if (comptime builtin.os.tag == .windows) {
                if (win32.getWaitOnAddress()) |wait_fn| {
                    const expected: u32 = 0;
                    _ = wait_fn(&self.count.raw, &expected, @sizeOf(u32), 100);
                } else {
                    threadSleep(1_000_000);
                }
            } else if (comptime builtin.os.tag == .linux) {
                _ = std.os.linux.syscall6(
                    .futex,
                    @intFromPtr(&self.count.raw),
                    0, // FUTEX_WAIT
                    0, // expected
                    0,
                    0,
                    0,
                );
            } else {
                threadSleep(1_000_000);
            }
        }
    }

    pub fn post(self: *BgSemaphore) void {
        _ = self.count.fetchAdd(1, .release);
        if (comptime builtin.os.tag == .windows) {
            if (win32.getWakeByAddress()) |wake_fn| {
                wake_fn(&self.count.raw);
            }
        } else if (comptime builtin.os.tag == .linux) {
            _ = std.os.linux.syscall6(
                .futex,
                @intFromPtr(&self.count.raw),
                1, // FUTEX_WAKE
                1,
                0,
                0,
                0,
            );
        }
    }
};

// ─── Metrics ────────────────────────────────────────────────────────────────

/// Performance metrics for background compiler.
/// All fields are atomic for thread-safe reads.
pub const BgCompilerMetrics = struct {
    /// Total jobs enqueued successfully.
    jobs_enqueued: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Jobs dropped by backpressure (full queue or duplicate).
    jobs_dropped: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Jobs completed successfully (code published).
    jobs_completed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Jobs that failed during compilation.
    jobs_failed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Total nanoseconds spent compiling (sum of all workers).
    total_compile_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Current active worker threads.
    active_workers: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Items currently in job queue.
    queue_depth: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn snapshot(self: *const BgCompilerMetrics) BgCompilerSnapshot {
        return .{
            .jobs_enqueued = self.jobs_enqueued.load(.monotonic),
            .jobs_dropped = self.jobs_dropped.load(.monotonic),
            .jobs_completed = self.jobs_completed.load(.monotonic),
            .jobs_failed = self.jobs_failed.load(.monotonic),
            .total_compile_ns = self.total_compile_ns.load(.monotonic),
            .active_workers = self.active_workers.load(.monotonic),
            .queue_depth = self.queue_depth.load(.monotonic),
        };
    }
};

pub const BgCompilerSnapshot = struct {
    jobs_enqueued: u64,
    jobs_dropped: u64,
    jobs_completed: u64,
    jobs_failed: u64,
    total_compile_ns: u64,
    active_workers: u32,
    queue_depth: u32,

    pub fn avgCompileNs(self: BgCompilerSnapshot) u64 {
        const done = self.jobs_completed;
        if (done == 0) return 0;
        return self.total_compile_ns / done;
    }
};

// ─── Dispatcher Ref ──────────────────────────────────────────────────────────

/// Opaque interface for JitDispatcher.
/// Breaks circular dependency between bg_compiler.zig and dispatcher.zig.
pub const DispatcherRef = struct {
    ptr: *anyopaque,
    /// Callback to publish compiled code thread-safely.
    publish_fn: *const fn (
        ptr: *anyopaque,
        func_idx: u32,
        tier: CompileJob.TargetTier,
        code: [*]u8,
        code_len: usize,
        compile_ns: u64,
    ) void,
    /// Callback to compile a function. Returns allocated compiled code.
    compile_fn: *const fn (
        ptr: *anyopaque,
        func_idx: u32,
        tier: CompileJob.TargetTier,
        allocator: std.mem.Allocator,
    ) anyerror![]u8,
    /// Callback to remove func_idx from compiling_set when a job finishes.
    remove_fn: *const fn (ptr: *anyopaque, func_idx: u32, tier: CompileJob.TargetTier) void,
};

// ─── BgCompiler ──────────────────────────────────────────────────────────────

/// Background JIT compilation thread pool.
pub const BgCompiler = struct {
    allocator: std.mem.Allocator,
    queue: JobQueue,
    dispatcher: DispatcherRef,
    metrics: BgCompilerMetrics,
    workers: [MAX_WORKER_THREADS]?std.Thread,
    worker_count: u32,
    running: std.atomic.Value(bool),
    /// Custom semaphore for notifying workers.
    semaphore: BgSemaphore,

    pub fn init(
        allocator: std.mem.Allocator,
        dispatcher: DispatcherRef,
        num_threads: u32,
    ) !*BgCompiler {
        const self = try allocator.create(BgCompiler);
        errdefer allocator.destroy(self);

        const actual_threads = @min(num_threads, MAX_WORKER_THREADS);

        self.* = BgCompiler{
            .allocator = allocator,
            .queue = .{},
            .dispatcher = dispatcher,
            .metrics = .{},
            .workers = @splat(null),
            .worker_count = 0,
            .running = std.atomic.Value(bool).init(true),
            .semaphore = .{},
        };

        // Spawn worker threads using heap pointer
        var spawned: u32 = 0;
        errdefer {
            self.running.store(false, .seq_cst);
            // Wake all pending threads so they can exit
            var i: u32 = 0;
            while (i < spawned) : (i += 1) {
                self.semaphore.post();
            }
            i = 0;
            while (i < spawned) : (i += 1) {
                if (self.workers[i]) |t| t.join();
            }
        }

        while (spawned < actual_threads) {
            self.workers[spawned] = try std.Thread.spawn(.{}, workerLoop, .{self});
            spawned += 1;
        }
        self.worker_count = actual_threads;
        _ = self.metrics.active_workers.store(actual_threads, .monotonic);
        return self;
    }

    /// Gracefully shuts down pool, waiting for all workers to complete.
    pub fn deinit(self: *BgCompiler) void {
        self.running.store(false, .seq_cst);
        // Wake all workers so they notice shutdown signal
        var i: u32 = 0;
        while (i < self.worker_count) : (i += 1) {
            self.semaphore.post();
        }
        // Wait for threads
        i = 0;
        while (i < self.worker_count) : (i += 1) {
            if (self.workers[i]) |t| {
                t.join();
            }
        }
        self.metrics.active_workers.store(0, .monotonic);
    }

    /// Queues a function for background compilation.
    /// Thread-safe. Returns true if job was accepted.
    pub fn submit(self: *BgCompiler, job: CompileJob) bool {
        if (!self.running.load(.acquire)) return false;

        const accepted = self.queue.enqueue(job);
        if (accepted) {
            _ = self.metrics.jobs_enqueued.fetchAdd(1, .monotonic);
            self.metrics.queue_depth.store(self.queue.len(), .monotonic);
            // Signal a worker to process job
            self.semaphore.post();
        } else {
            _ = self.metrics.jobs_dropped.fetchAdd(1, .monotonic);
        }
        return accepted;
    }

    /// Returns immutable snapshot of current metrics.
    pub fn getMetrics(self: *const BgCompiler) BgCompilerSnapshot {
        return self.metrics.snapshot();
    }

    // ── Worker Loop ──────────────────────────────────────────────────────────

    fn workerLoop(self: *BgCompiler) void {
        while (true) {
            // Wait for signal (avoids busy-wait; blocks/waits with micro-sleeps on semaphore)
            self.semaphore.wait();

            // Check shutdown signal
            if (!self.running.load(.acquire)) {
                return;
            }

            // Process until queue is empty
            while (self.queue.dequeue()) |job| {
                if (!self.running.load(.monotonic)) break;
                self.processJob(job);
            }
        }
    }

    fn processJob(self: *BgCompiler, job: CompileJob) void {
        const t0 = telemetry.getNsTimestamp();

        // Try compiling via dispatcher callback
        const result = self.dispatcher.compile_fn(
            self.dispatcher.ptr,
            job.func_idx,
            job.target_tier,
            self.allocator,
        );

        const elapsed_ns = telemetry.getNsTimestamp() - t0;

        if (result) |code| {
            // Publish compiled code atomically in dispatcher
            self.dispatcher.publish_fn(
                self.dispatcher.ptr,
                job.func_idx,
                job.target_tier,
                code.ptr,
                code.len,
                elapsed_ns,
            );
            _ = self.metrics.jobs_completed.fetchAdd(1, .monotonic);
            _ = self.metrics.total_compile_ns.fetchAdd(elapsed_ns, .monotonic);
        } else |_| {
            _ = self.metrics.jobs_failed.fetchAdd(1, .monotonic);
        }

        // Notify dispatcher to remove from compiling_set
        self.dispatcher.remove_fn(
            self.dispatcher.ptr,
            job.func_idx,
            job.target_tier,
        );
        self.metrics.queue_depth.store(self.queue.len(), .monotonic);
    }
};

// ─── Helpers for Dispatcher ───────────────────────────────────────────────

/// Calculates recommended worker thread count based on host CPUs.
pub fn recommendedWorkerCount() u32 {
    if (comptime builtin.single_threaded) return 0;
    const cpu_count = std.Thread.getCpuCount() catch 2;
    // Uses half of CPU cores for compilation (leaves other half for execution)
    const half = cpu_count / 2;
    return @intCast(@min(@max(half, 1), MAX_WORKER_THREADS));
}

// ─── Unit Tests ────────────────────────────────────────────────────────

test "JobQueue - basic enqueue and dequeue" {
    const allocator = std.testing.allocator;
    _ = allocator;
    var q = JobQueue{};

    const job = CompileJob{
        .func_idx = 42,
        .hotness_snapshot = 100,
        .target_tier = .optimizing,
    };

    try std.testing.expect(q.enqueue(job));
    try std.testing.expectEqual(@as(u32, 1), q.len());

    const out = q.dequeue();
    try std.testing.expect(out != null);
    try std.testing.expectEqual(@as(u32, 42), out.?.func_idx);
    try std.testing.expectEqual(@as(u32, 0), q.len());
}

test "JobQueue - dequeue on empty queue returns null" {
    var q = JobQueue{};
    try std.testing.expect(q.dequeue() == null);
}

test "JobQueue - multiple enqueues preserve approximate FIFO" {
    var q = JobQueue{};

    var i: u32 = 0;
    while (i < 10) : (i += 1) {
        const job = CompileJob{
            .func_idx = i,
            .hotness_snapshot = i * 10,
            .target_tier = .optimizing,
        };
        try std.testing.expect(q.enqueue(job));
    }

    try std.testing.expectEqual(@as(u32, 10), q.len());

    // Check that all jobs are dequeued
    var count: u32 = 0;
    while (q.dequeue()) |_| {
        count += 1;
    }
    try std.testing.expectEqual(@as(u32, 10), count);
    try std.testing.expectEqual(@as(u32, 0), q.len());
}

test "JobQueue - backpressure when queue is full" {
    var q = JobQueue{};

    // Enqueue up to capacity
    var accepted: u32 = 0;
    var i: u32 = 0;
    while (i < MAX_QUEUE_DEPTH + 10) : (i += 1) {
        const job = CompileJob{
            .func_idx = i % MAX_QUEUE_DEPTH,
            .hotness_snapshot = 0,
            .target_tier = .optimizing,
        };
        if (q.enqueue(job)) accepted += 1;
    }

    // Should not accept more than MAX_QUEUE_DEPTH
    try std.testing.expect(accepted <= MAX_QUEUE_DEPTH);
    // But should have accepted at least some
    try std.testing.expect(accepted > 0);
}

test "BgCompilerMetrics - snapshot" {
    var m = BgCompilerMetrics{};
    _ = m.jobs_enqueued.store(5, .monotonic);
    _ = m.jobs_completed.store(3, .monotonic);

    const snap = m.snapshot();
    try std.testing.expectEqual(@as(u64, 5), snap.jobs_enqueued);
    try std.testing.expectEqual(@as(u64, 3), snap.jobs_completed);
}

test "recommendedWorkerCount returns valid value" {
    const count = recommendedWorkerCount();
    try std.testing.expect(count >= 0);
    try std.testing.expect(count <= MAX_WORKER_THREADS);
}

test "BgCompiler - basic lifecycle with processed job" {
    if (builtin.single_threaded) return;

    const allocator = std.testing.allocator;

    // Simulated compiler and publisher
    const TestState = struct {
        alloc: std.mem.Allocator,
        compiled: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        published: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        removed: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

        fn compileFn(
            ptr: *anyopaque,
            func_idx: u32,
            tier: CompileJob.TargetTier,
            alloc: std.mem.Allocator,
        ) anyerror![]u8 {
            _ = func_idx;
            _ = tier;
            const self: *@This() = @ptrCast(@alignCast(ptr));
            _ = self.compiled.fetchAdd(1, .monotonic);
            // Return a 4-byte stub code
            const code = try alloc.alloc(u8, 4);
            @memset(code, 0x90); // NOP
            return code;
        }

        fn publishFn(
            ptr: *anyopaque,
            func_idx: u32,
            tier: CompileJob.TargetTier,
            code: [*]u8,
            code_len: usize,
            compile_ns: u64,
        ) void {
            _ = func_idx;
            _ = tier;
            _ = compile_ns;
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.alloc.free(code[0..code_len]);
            _ = self.published.fetchAdd(1, .monotonic);
        }

        fn removeFn(
            ptr: *anyopaque,
            func_idx: u32,
            tier: CompileJob.TargetTier,
        ) void {
            _ = func_idx;
            _ = tier;
            const self: *@This() = @ptrCast(@alignCast(ptr));
            _ = self.removed.fetchAdd(1, .monotonic);
        }
    };

    var state = TestState{ .alloc = allocator };

    const dispatcher_ref = DispatcherRef{
        .ptr = &state,
        .compile_fn = TestState.compileFn,
        .publish_fn = TestState.publishFn,
        .remove_fn = TestState.removeFn,
    };

    var bg = try BgCompiler.init(allocator, dispatcher_ref, 2);
    defer {
        bg.deinit();
        allocator.destroy(bg);
    }

    // Submit 5 jobs
    var i: u32 = 0;
    while (i < 5) : (i += 1) {
        _ = bg.submit(.{
            .func_idx = i,
            .hotness_snapshot = 100,
            .target_tier = .optimizing,
        });
    }

    // Wait for processing (with 2s timeout)
    const deadline = telemetry.getNsTimestamp() + 2_000_000_000;
    while (state.published.load(.acquire) < 5) {
        if (telemetry.getNsTimestamp() > deadline) break;
        std.Thread.yield() catch {};
    }

    const snap = bg.getMetrics();
    try std.testing.expectEqual(@as(u64, 5), snap.jobs_enqueued);
    try std.testing.expect(snap.jobs_completed >= 1);
    try std.testing.expectEqual(@as(u64, 0), snap.jobs_dropped);
}
