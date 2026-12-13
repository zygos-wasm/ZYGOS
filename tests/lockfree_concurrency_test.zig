const std = @import("std");
const zygos = @import("zygos");
const lockfree = zygos.sync.lockfree;

// Extreme Lock-Free Concurrency & Futex Verification Test Suite

fn producerTask(q: *lockfree.MichaelScottQueue(u64), start_val: u64, count: u64) !void {
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        try q.enqueue(start_val + i);
    }
}

fn consumerTask(q: *lockfree.MichaelScottQueue(u64), total_dequeued: *std.atomic.Value(u64), count: u64) !void {
    var i: u64 = 0;
    while (i < count) {
        if (q.dequeue()) |_| {
            _ = total_dequeued.fetchAdd(1, .monotonic);
            i += 1;
        } else {
            std.Thread.yield() catch {};
        }
    }
}

test "Extreme Lock-Free Michael-Scott Queue 64-Thread Multi-Producer Multi-Consumer Test" {
    const allocator = std.testing.allocator;

    var q = try lockfree.MichaelScottQueue(u64).init(allocator);
    defer q.deinit();

    const NUM_PRODUCERS: usize = 32;
    const NUM_CONSUMERS: usize = 32;
    const ITEMS_PER_PRODUCER: usize = 2000;
    const TOTAL_ITEMS = NUM_PRODUCERS * ITEMS_PER_PRODUCER;

    var total_dequeued = std.atomic.Value(u64).init(0);

    var producer_threads: [NUM_PRODUCERS]std.Thread = undefined;
    var consumer_threads: [NUM_CONSUMERS]std.Thread = undefined;

    for (0..NUM_CONSUMERS) |i| {
        consumer_threads[i] = try std.Thread.spawn(.{}, consumerTask, .{
            &q,
            &total_dequeued,
            ITEMS_PER_PRODUCER,
        });
    }

    for (0..NUM_PRODUCERS) |i| {
        producer_threads[i] = try std.Thread.spawn(.{}, producerTask, .{
            &q,
            @as(u64, @intCast(i * ITEMS_PER_PRODUCER)),
            ITEMS_PER_PRODUCER,
        });
    }

    for (0..NUM_PRODUCERS) |i| {
        producer_threads[i].join();
    }

    for (0..NUM_CONSUMERS) |i| {
        consumer_threads[i].join();
    }

    try std.testing.expectEqual(@as(u64, TOTAL_ITEMS), total_dequeued.load(.acquire));
}

test "LockFreeHashTable 64-Thread Concurrent Insert and Lookup Stress Test" {
    const allocator = std.testing.allocator;
    const capacity: usize = 131_072;
    var ht = try lockfree.LockFreeHashTable(u64, u64).init(allocator, capacity);
    defer ht.deinit();

    const THREAD_COUNT: usize = 64;
    const ITEMS_PER_THREAD: usize = 1000;

    const HashContext = struct {
        table: *lockfree.LockFreeHashTable(u64, u64),
        thread_id: usize,

        fn run(ctx: *@This()) void {
            const base = ctx.thread_id * ITEMS_PER_THREAD;
            var i: usize = 0;
            while (i < ITEMS_PER_THREAD) : (i += 1) {
                const key = @as(u64, @intCast(base + i + 1));
                const val = key * 13;
                _ = ctx.table.put(key, val) catch unreachable;
            }
        }
    };

    var threads: [THREAD_COUNT]std.Thread = undefined;
    var contexts: [THREAD_COUNT]HashContext = undefined;

    for (0..THREAD_COUNT) |t| {
        contexts[t] = .{
            .table = &ht,
            .thread_id = t,
        };
        threads[t] = try std.Thread.spawn(.{}, HashContext.run, .{&contexts[t]});
    }

    for (0..THREAD_COUNT) |t| {
        threads[t].join();
    }

    // Verify all 64,000 inserted keys are intact and retrievable
    for (0..THREAD_COUNT) |t| {
        const base = t * ITEMS_PER_THREAD;
        for (0..ITEMS_PER_THREAD) |i| {
            const key = @as(u64, @intCast(base + i + 1));
            const expected_val = key * 13;
            const actual_val = ht.get(key);
            try std.testing.expectEqual(@as(?u64, expected_val), actual_val);
        }
    }

    // Verify non-existent keys return null
    try std.testing.expectEqual(@as(?u64, null), ht.get(0));
    try std.testing.expectEqual(@as(?u64, null), ht.get(999_999));
}

test "Futex User-Space Wait and Notify Test" {
    var futex = lockfree.WasiFutex{};
    var ready = std.atomic.Value(bool).init(false);

    const WaitCtx = struct {
        f: *lockfree.WasiFutex,
        r: *std.atomic.Value(bool),
    };
    const waiterThread = struct {
        fn run(ctx: *WaitCtx) !void {
            ctx.r.store(true, .release);
            const ok = try ctx.f.wait(0, 2_000_000_000);
            try std.testing.expect(ok);
        }
    }.run;

    var ctx = WaitCtx{ .f = &futex, .r = &ready };
    const t = try std.Thread.spawn(.{}, waiterThread, .{&ctx});
    while (!ready.load(.acquire)) {
        std.Thread.yield() catch {};
    }
    futex.value.store(1, .release);
    _ = futex.notify(1);
    try std.testing.expectEqual(@as(u32, 1), futex.value.load(.acquire));
    t.join();

    // Timeout returns false when expected word remains unchanged
    const timed_out = try futex.wait(1, 1_000_000);
    try std.testing.expect(!timed_out);
}

test "Fence Elision and Spectre v4 Serialization Test" {
    const elide_x86 = lockfree.FenceElisionOptimizer.canElideFence(.x86_64, .release, .acquire);
    try std.testing.expect(elide_x86);
    try std.testing.expect(!lockfree.FenceElisionOptimizer.canElideFence(.x86_64, .seq_cst, .seq_cst));
    try std.testing.expect(!lockfree.FenceElisionOptimizer.canElideFence(.x86_64, .monotonic, .seq_cst));
    try std.testing.expect(!lockfree.FenceElisionOptimizer.canElideFence(.aarch64, .release, .acquire));

    const fence_x86 = lockfree.SpectreV4Mitigation.getSpeculativeFenceBytes(.x86_64);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x0F, 0xAE, 0xE8 }, fence_x86);

    const fence_arm = lockfree.SpectreV4Mitigation.getSpeculativeFenceBytes(.aarch64);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xDF, 0x3F, 0x03, 0xD5 }, fence_arm);
}

test "MichaelScottQueue MPMC Exact-Once Item Accounting & Hazard Reclamation" {
    const allocator = std.testing.allocator;
    var q = try lockfree.MichaelScottQueue(usize).init(allocator);
    defer q.deinit();

    const PRODUCERS: usize = 8;
    const CONSUMERS: usize = 8;
    const PER_PRODUCER: usize = 500;
    const TOTAL: usize = PRODUCERS * PER_PRODUCER;

    const seen = try allocator.alloc(std.atomic.Value(u32), TOTAL);
    defer allocator.free(seen);
    for (seen) |*s| s.* = std.atomic.Value(u32).init(0);

    const Prod = struct {
        fn run(queue: *lockfree.MichaelScottQueue(usize), base: usize) void {
            for (0..PER_PRODUCER) |i| {
                queue.enqueue(base + i) catch unreachable;
            }
        }
    };
    const Cons = struct {
        fn run(queue: *lockfree.MichaelScottQueue(usize), counts: []std.atomic.Value(u32), consumed: *std.atomic.Value(usize)) void {
            while (consumed.load(.acquire) < TOTAL) {
                if (queue.dequeue()) |val| {
                    _ = counts[val].fetchAdd(1, .acq_rel);
                    _ = consumed.fetchAdd(1, .acq_rel);
                } else {
                    std.Thread.yield() catch {};
                }
            }
        }
    };

    var total_consumed = std.atomic.Value(usize).init(0);
    var prod_threads: [PRODUCERS]std.Thread = undefined;
    var cons_threads: [CONSUMERS]std.Thread = undefined;

    for (0..CONSUMERS) |i| {
        cons_threads[i] = try std.Thread.spawn(.{}, Cons.run, .{ &q, seen, &total_consumed });
    }
    for (0..PRODUCERS) |i| {
        prod_threads[i] = try std.Thread.spawn(.{}, Prod.run, .{ &q, i * PER_PRODUCER });
    }
    for (0..PRODUCERS) |i| prod_threads[i].join();
    for (0..CONSUMERS) |i| cons_threads[i].join();

    try std.testing.expectEqual(TOTAL, total_consumed.load(.acquire));
    for (seen) |*s| {
        try std.testing.expectEqual(@as(u32, 1), s.load(.acquire));
    }
}

test "LockFreeHashTable Concurrent Put/Remove/Reinsert Integrity" {
    const allocator = std.testing.allocator;
    var ht = try lockfree.LockFreeHashTable(u64, u64).init(allocator, 4096);
    defer ht.deinit();

    const THREADS: usize = 8;
    const KEYS_PER_THREAD: usize = 200;

    const Worker = struct {
        fn run(table: *lockfree.LockFreeHashTable(u64, u64), tid: usize) void {
            const base = tid * KEYS_PER_THREAD + 1;
            for (0..KEYS_PER_THREAD) |i| {
                const k: u64 = @intCast(base + i);
                _ = table.put(k, k * 10) catch unreachable;
                _ = table.remove(k);
                _ = table.put(k, k * 20) catch unreachable;
            }
        }
    };

    var threads: [THREADS]std.Thread = undefined;
    for (0..THREADS) |t| {
        threads[t] = try std.Thread.spawn(.{}, Worker.run, .{ &ht, t });
    }
    for (0..THREADS) |t| threads[t].join();

    for (0..THREADS) |t| {
        const base = t * KEYS_PER_THREAD + 1;
        for (0..KEYS_PER_THREAD) |i| {
            const k: u64 = @intCast(base + i);
            try std.testing.expectEqual(@as(?u64, k * 20), ht.get(k));
        }
    }
}

test "LockFreeRingBuffer Bounded MPMC Exact-Once Stress Test" {
    const allocator = std.testing.allocator;
    var rb = try lockfree.LockFreeRingBuffer(usize).init(allocator, 256);
    defer rb.deinit();

    const PRODUCERS: usize = 4;
    const CONSUMERS: usize = 4;
    const PER_PRODUCER: usize = 1000;
    const TOTAL: usize = PRODUCERS * PER_PRODUCER;

    const seen = try allocator.alloc(std.atomic.Value(u32), TOTAL);
    defer allocator.free(seen);
    for (seen) |*s| s.* = std.atomic.Value(u32).init(0);

    var consumed = std.atomic.Value(usize).init(0);

    const Prod = struct {
        fn run(ring: *lockfree.LockFreeRingBuffer(usize), base: usize) void {
            for (0..PER_PRODUCER) |i| {
                while (!ring.push(base + i)) {
                    std.Thread.yield() catch {};
                }
            }
        }
    };
    const Cons = struct {
        fn run(ring: *lockfree.LockFreeRingBuffer(usize), counts: []std.atomic.Value(u32), total_c: *std.atomic.Value(usize)) void {
            while (total_c.load(.acquire) < TOTAL) {
                if (ring.pop()) |val| {
                    _ = counts[val].fetchAdd(1, .acq_rel);
                    _ = total_c.fetchAdd(1, .acq_rel);
                } else {
                    std.Thread.yield() catch {};
                }
            }
        }
    };

    var p_threads: [PRODUCERS]std.Thread = undefined;
    var c_threads: [CONSUMERS]std.Thread = undefined;
    for (0..CONSUMERS) |i| c_threads[i] = try std.Thread.spawn(.{}, Cons.run, .{ &rb, seen, &consumed });
    for (0..PRODUCERS) |i| p_threads[i] = try std.Thread.spawn(.{}, Prod.run, .{ &rb, i * PER_PRODUCER });
    for (0..PRODUCERS) |i| p_threads[i].join();
    for (0..CONSUMERS) |i| c_threads[i].join();

    try std.testing.expectEqual(TOTAL, consumed.load(.acquire));
    for (seen) |*s| {
        try std.testing.expectEqual(@as(u32, 1), s.load(.acquire));
    }
}

test "WASI Preview2 AsyncChannel Lock-Free MichaelScottQueue MPMC Stress Test" {
    const allocator = std.testing.allocator;
    const AsyncChannel = zygos.wasi_preview2.AsyncChannel;

    var ch = try AsyncChannel.init(allocator);
    defer ch.deinit();

    const PRODUCERS: usize = 8;
    const CONSUMERS: usize = 8;
    const PER_PRODUCER: usize = 400;
    const TOTAL: usize = PRODUCERS * PER_PRODUCER;

    const seen = try allocator.alloc(std.atomic.Value(u32), TOTAL);
    defer allocator.free(seen);
    for (seen) |*s| s.* = std.atomic.Value(u32).init(0);

    var consumed = std.atomic.Value(usize).init(0);

    const Prod = struct {
        fn run(channel: *AsyncChannel, base: usize) void {
            var buf: [32]u8 = undefined;
            for (0..PER_PRODUCER) |i| {
                const msg = std.fmt.bufPrint(&buf, "{d}", .{base + i}) catch unreachable;
                channel.push(msg) catch unreachable;
            }
        }
    };
    const Cons = struct {
        fn run(alloc: std.mem.Allocator, channel: *AsyncChannel, counts: []std.atomic.Value(u32), total_c: *std.atomic.Value(usize)) void {
            while (total_c.load(.acquire) < TOTAL) {
                if (channel.tryPop()) |msg| {
                    defer alloc.free(msg);
                    const id = std.fmt.parseInt(usize, msg, 10) catch unreachable;
                    _ = counts[id].fetchAdd(1, .acq_rel);
                    _ = total_c.fetchAdd(1, .acq_rel);
                } else {
                    std.Thread.yield() catch {};
                }
            }
        }
    };

    var p_threads: [PRODUCERS]std.Thread = undefined;
    var c_threads: [CONSUMERS]std.Thread = undefined;
    for (0..CONSUMERS) |i| c_threads[i] = try std.Thread.spawn(.{}, Cons.run, .{ allocator, ch, seen, &consumed });
    for (0..PRODUCERS) |i| p_threads[i] = try std.Thread.spawn(.{}, Prod.run, .{ ch, i * PER_PRODUCER });
    for (0..PRODUCERS) |i| p_threads[i].join();
    for (0..CONSUMERS) |i| c_threads[i].join();

    try std.testing.expectEqual(TOTAL, consumed.load(.acquire));
    try std.testing.expectEqual(@as(?[]const u8, null), ch.tryPop());
    for (seen) |*s| {
        try std.testing.expectEqual(@as(u32, 1), s.load(.acquire));
    }

    // Also push leftover items without popping to ensure AsyncChannel.deinit drains with zero leaks
    try ch.push("leftover-1");
    try ch.push("leftover-2");
}
