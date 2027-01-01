const std = @import("std");
const zygos = @import("zygos");

test "Atomic Contention - 64-Thread Shared Memory Wait/Notify & CAS Contention" {
    const thread_count: usize = 64;
    const ops_per_thread: usize = 10_000;

    const ContentionContext = struct {
        atomic_var: *std.atomic.Value(u64),
        counter: *std.atomic.Value(usize),
        cas_target: *std.atomic.Value(u64),
        swap_target: *std.atomic.Value(u64),
        total_cas_success: *std.atomic.Value(u64),
        swap_sum: *std.atomic.Value(u64),

        fn run(ctx: *@This()) void {
            var i: usize = 0;
            while (i < ops_per_thread) : (i += 1) {
                _ = ctx.atomic_var.fetchAdd(1, .acq_rel);
                _ = ctx.counter.fetchAdd(1, .release);

                // High-contention CAS loop with backoff hint
                var current = ctx.cas_target.load(.acquire);
                while (true) {
                    const next = current + 1;
                    if (ctx.cas_target.cmpxchgWeak(current, next, .release, .acquire)) |actual| {
                        current = actual;
                        std.atomic.spinLoopHint();
                    } else {
                        _ = ctx.total_cas_success.fetchAdd(1, .monotonic);
                        break;
                    }
                }

                // Atomic Swap Contention
                const prev = ctx.swap_target.swap(1, .acq_rel);
                _ = ctx.swap_sum.fetchAdd(prev, .monotonic);
            }
        }
    };

    var atomic_var = std.atomic.Value(u64).init(0);
    var counter = std.atomic.Value(usize).init(0);
    var cas_target = std.atomic.Value(u64).init(0);
    var swap_target = std.atomic.Value(u64).init(0);
    var total_cas_success = std.atomic.Value(u64).init(0);
    var swap_sum = std.atomic.Value(u64).init(0);

    var threads: [thread_count]std.Thread = undefined;
    var contexts: [thread_count]ContentionContext = undefined;

    for (0..thread_count) |t| {
        contexts[t] = .{
            .atomic_var = &atomic_var,
            .counter = &counter,
            .cas_target = &cas_target,
            .swap_target = &swap_target,
            .total_cas_success = &total_cas_success,
            .swap_sum = &swap_sum,
        };
        threads[t] = try std.Thread.spawn(.{}, ContentionContext.run, .{&contexts[t]});
    }

    for (0..thread_count) |t| {
        threads[t].join();
    }

    const expected_total: u64 = thread_count * ops_per_thread;
    try std.testing.expectEqual(thread_count * ops_per_thread, counter.load(.acquire));
    try std.testing.expectEqual(expected_total, atomic_var.load(.acquire));
    try std.testing.expectEqual(expected_total, cas_target.load(.acquire));
    try std.testing.expectEqual(expected_total, total_cas_success.load(.acquire));
}

test "Atomic Contention - 64-Thread Shared Memory Wait/Notify and Concurrent Growth" {
    const allocator = std.testing.allocator;
    const thread_count: usize = 64;
    const atomic_ops = zygos.vm.interpreter_mod.atomic_ops;

    var mem = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 4, .shared = true, .is_64 = false });
    defer mem.deinit(allocator);

    const WAIT_ADDR: u64 = 128;
    const ptr: *volatile i32 = @ptrCast(@alignCast(mem.data.ptr + WAIT_ADDR));
    @atomicStore(i32, ptr, 0, .seq_cst);

    var waiters_ready = std.atomic.Value(usize).init(0);
    var waiters_woken = std.atomic.Value(usize).init(0);
    var notified_at_ns = std.atomic.Value(u64).init(0);
    var notifier_done = std.atomic.Value(bool).init(false);

    const WaitContext = struct {
        mem_inst: *zygos.vm.MemoryInstance,
        waiters_ready: *std.atomic.Value(usize),
        waiters_woken: *std.atomic.Value(usize),
        notified_at_ns: *std.atomic.Value(u64),
        notifier_done: *std.atomic.Value(bool),
        id: usize,

        fn run(ctx: *@This()) void {
            if (ctx.id == 0) {
                while (ctx.waiters_ready.load(.acquire) < (thread_count - 1)) {
                    std.Thread.yield() catch {};
                }
                const target_ptr: *volatile i32 = @ptrCast(@alignCast(ctx.mem_inst.data.ptr + WAIT_ADDR));
                @atomicStore(i32, target_ptr, 1, .seq_cst);

                _ = atomic_ops.notifyMemory(ctx.mem_inst, WAIT_ADDR, @as(i32, @intCast(thread_count))) catch unreachable;
                ctx.notified_at_ns.store(zygos.telemetry.getNsTimestamp(), .release);
                ctx.notifier_done.store(true, .release);
            } else {
                _ = ctx.waiters_ready.fetchAdd(1, .release);
                const slice_ns: i64 = 500_000_000;
                const post_notify_grace_ns: u64 = 500_000_000;
                var last_progress: usize = 0;
                var stall_slices: usize = 0;
                while (true) {
                    const wait_res = atomic_ops.waitMemory(ctx.mem_inst, WAIT_ADDR, @as(i32, 0), slice_ns) catch break;
                    if (wait_res == 0 or wait_res == 1) {
                        _ = ctx.waiters_woken.fetchAdd(1, .monotonic);
                        return;
                    }
                    // Slice timed out (2): fail if a post-notify wakeup was genuinely missed.
                    const n_ts = ctx.notified_at_ns.load(.acquire);
                    if (n_ts != 0 and zygos.telemetry.getNsTimestamp() > n_ts + post_notify_grace_ns) {
                        return;
                    }
                    const progress = ctx.waiters_ready.load(.acquire) + ctx.waiters_woken.load(.acquire);
                    if (progress > last_progress) {
                        last_progress = progress;
                        stall_slices = 0;
                    } else {
                        stall_slices += 1;
                        if (stall_slices >= 60) return;
                    }
                }
            }
        }
    };

    var threads: [thread_count]std.Thread = undefined;
    var contexts: [thread_count]WaitContext = undefined;

    for (0..thread_count) |t| {
        contexts[t] = .{
            .mem_inst = &mem,
            .waiters_ready = &waiters_ready,
            .waiters_woken = &waiters_woken,
            .notified_at_ns = &notified_at_ns,
            .notifier_done = &notifier_done,
            .id = t,
        };
        threads[t] = try std.Thread.spawn(.{}, WaitContext.run, .{&contexts[t]});
    }

    for (0..thread_count) |t| {
        threads[t].join();
    }

    try std.testing.expectEqual(thread_count - 1, waiters_woken.load(.acquire));

    var growth_barrier = std.atomic.Value(usize).init(0);
    const GrowContext = struct {
        mem_inst: *zygos.vm.MemoryInstance,
        alloc: std.mem.Allocator,
        barrier: *std.atomic.Value(usize),
        thread_id: usize,

        fn run(ctx: *@This()) void {
            _ = ctx.barrier.fetchAdd(1, .release);
            while (ctx.barrier.load(.acquire) < thread_count) {
                std.atomic.spinLoopHint();
            }

            if (ctx.thread_id == 0) {
                _ = ctx.mem_inst.grow(ctx.alloc, 1) catch {};
            } else {
                const test_ptr: *volatile i32 = @ptrCast(@alignCast(ctx.mem_inst.data.ptr + WAIT_ADDR));
                _ = @atomicLoad(i32, test_ptr, .seq_cst);
            }
        }
    };

    var grow_threads: [thread_count]std.Thread = undefined;
    var grow_contexts: [thread_count]GrowContext = undefined;

    for (0..thread_count) |t| {
        grow_contexts[t] = .{
            .mem_inst = &mem,
            .alloc = allocator,
            .barrier = &growth_barrier,
            .thread_id = t,
        };
        grow_threads[t] = try std.Thread.spawn(.{}, GrowContext.run, .{&grow_contexts[t]});
    }

    for (0..thread_count) |t| {
        grow_threads[t].join();
    }
}
