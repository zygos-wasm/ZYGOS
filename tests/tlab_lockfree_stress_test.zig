const std = @import("std");
const zygos = @import("zygos");
const tlab = zygos.gc.tlab_allocator;

const AllocationInterval = struct {
    start: usize,
    end: usize,

    fn lessThan(_: void, a: AllocationInterval, b: AllocationInterval) bool {
        return a.start < b.start;
    }
};

const WorkerContext = struct {
    tlab_mgr: *tlab.TlabAllocator,
    thread_id: u32,
    iterations: usize,
    allocated_ptrs: [][*]u8,

    fn run(ctx: *@This()) void {
        ctx.tlab_mgr.refillTlab(1024) catch unreachable;

        var i: usize = 0;
        while (i < ctx.iterations) : (i += 1) {
            const type_id = (ctx.thread_id + @as(u32, @intCast(i))) % 10 + 1;
            var ptr = tlab.TlabAllocator.allocateFast(32, type_id);

            if (ptr == null) {
                ctx.tlab_mgr.refillTlab(1024) catch unreachable;
                ptr = tlab.TlabAllocator.allocateFast(32, type_id);
            }

            const p = ptr orelse unreachable;
            p[0] = @as(u8, @intCast(ctx.thread_id & 0xFF));
            p[1] = @as(u8, @intCast(i & 0xFF));
            p[30] = @as(u8, @intCast((ctx.thread_id +% @as(u32, @intCast(i))) & 0xFF));
            p[31] = 0x5A;

            ctx.allocated_ptrs[i] = p;
        }
    }
};

test "TLAB Lock-Free 64-Thread High Concurrency Stress and Disjoint Allocation Test" {
    const allocator = std.testing.allocator;

    var tlab_mgr = tlab.TlabAllocator.init(allocator);
    defer tlab_mgr.deinit();

    const NUM_THREADS: usize = 64;
    const ITERATIONS_PER_THREAD: usize = 2000;
    const TOTAL_ALLOCS: usize = NUM_THREADS * ITERATIONS_PER_THREAD;

    const thread_ptr_buffers = try allocator.alloc([*]u8, TOTAL_ALLOCS);
    defer allocator.free(thread_ptr_buffers);

    var threads: [NUM_THREADS]std.Thread = undefined;
    var contexts: [NUM_THREADS]WorkerContext = undefined;

    for (0..NUM_THREADS) |t| {
        const start_idx = t * ITERATIONS_PER_THREAD;
        contexts[t] = .{
            .tlab_mgr = &tlab_mgr,
            .thread_id = @as(u32, @intCast(t)),
            .iterations = ITERATIONS_PER_THREAD,
            .allocated_ptrs = thread_ptr_buffers[start_idx .. start_idx + ITERATIONS_PER_THREAD],
        };
        threads[t] = try std.Thread.spawn(.{}, WorkerContext.run, .{&contexts[t]});
    }

    for (0..NUM_THREADS) |t| {
        threads[t].join();
    }

    // 1. Verify Payload Integrity (Zero Data Races / Zero Overwrite across all 64 threads)
    for (0..NUM_THREADS) |t| {
        const start_idx = t * ITERATIONS_PER_THREAD;
        const thread_ptrs = thread_ptr_buffers[start_idx .. start_idx + ITERATIONS_PER_THREAD];
        for (thread_ptrs, 0..) |ptr, i| {
            try std.testing.expectEqual(@as(u8, @intCast(t & 0xFF)), ptr[0]);
            try std.testing.expectEqual(@as(u8, @intCast(i & 0xFF)), ptr[1]);
            try std.testing.expectEqual(@as(u8, @intCast((t +% i) & 0xFF)), ptr[30]);
            try std.testing.expectEqual(@as(u8, 0x5A), ptr[31]);
        }
    }

    // 2. Mathematically Prove Strict Pointer Disjointness (Zero Collisions / Zero Overlaps)
    const all_intervals = try allocator.alloc(AllocationInterval, TOTAL_ALLOCS);
    defer allocator.free(all_intervals);

    for (thread_ptr_buffers, 0..) |ptr, idx| {
        const start_addr = @intFromPtr(ptr);
        all_intervals[idx] = .{
            .start = start_addr,
            .end = start_addr + 32,
        };
    }

    std.mem.sort(AllocationInterval, all_intervals, {}, AllocationInterval.lessThan);

    for (0..TOTAL_ALLOCS - 1) |idx| {
        const curr = all_intervals[idx];
        const next = all_intervals[idx + 1];
        try std.testing.expect(curr.end <= next.start);
    }

    // 3. Perform Scavenger Copying GC pass after concurrent 64-thread allocation
    const scavenge_res = try tlab_mgr.scavengeYoungGen(2);
    try std.testing.expect(scavenge_res.scavenged_bytes > 0);
}
