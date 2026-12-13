const std = @import("std");
const zygos = @import("zygos");

test "GC Concurrent Stress Test - Multi-Thread TriColorCollector and GcHeap" {
    const allocator = std.testing.allocator;

    const thread_count: usize = 16;
    const allocs_per_thread: usize = 150;

    var collector = zygos.concurrent_gc.TriColorCollector.init(allocator);
    defer collector.deinit();

    var heap = zygos.gc.GcHeap.init(allocator);
    defer heap.deinit();

    var heap_mutex = zygos.module.BlockingMutex{};
    var counter = std.atomic.Value(usize).init(0);

    const ThreadContext = struct {
        collector: *zygos.concurrent_gc.TriColorCollector,
        heap: *zygos.gc.GcHeap,
        heap_mutex: *zygos.module.BlockingMutex,
        counter: *std.atomic.Value(usize),
        tid: u32,

        fn run(ctx: *@This()) void {
            var prev_node: ?*zygos.concurrent_gc.GcNode = null;
            var i: usize = 0;
            while (i < allocs_per_thread) : (i += 1) {
                const node = ctx.collector.allocNode(32) catch return;
                if (prev_node) |parent| {
                    ctx.collector.writeBarrier(parent, node) catch return;
                }
                prev_node = node;

                ctx.heap_mutex.lock();
                var fields = [_]zygos.Value{
                    .{ .i32 = @intCast(ctx.tid) },
                    .{ .i32 = @intCast(i) },
                };
                _ = ctx.heap.allocStruct(0, &fields) catch {
                    ctx.heap_mutex.unlock();
                    return;
                };
                ctx.heap_mutex.unlock();

                _ = ctx.counter.fetchAdd(1, .release);
            }
        }
    };

    var threads: [thread_count]std.Thread = undefined;
    var contexts: [thread_count]ThreadContext = undefined;

    for (0..thread_count) |t| {
        contexts[t] = .{
            .collector = &collector,
            .heap = &heap,
            .heap_mutex = &heap_mutex,
            .counter = &counter,
            .tid = @intCast(t),
        };
        threads[t] = try std.Thread.spawn(.{}, ThreadContext.run, .{&contexts[t]});
    }

    for (0..thread_count) |t| {
        threads[t].join();
    }

    try std.testing.expectEqual(thread_count * allocs_per_thread, counter.load(.acquire));

    // Verify full mark + remark + sweep reclaims unrooted TriColorCollector nodes cleanly
    try collector.markConcurrent(&.{});
    try collector.remark(&.{});
    const freed = collector.sweepConcurrent();
    try std.testing.expectEqual(thread_count * allocs_per_thread * 32, freed);
}

test "GC E2E - Incremental TriColorCollector, Steele-Dijkstra Barrier, and Multi-Thread STW Safepoints" {
    const allocator = std.testing.allocator;

    var heap = zygos.gc.GcHeap.init(allocator);
    defer heap.deinit();

    const hidden_white_id = try heap.allocArray(0, 4, .{ .i32 = 321 });
    const old_black_id = try heap.allocStruct(0, &.{.{ .arrayref = null }});
    const root_id = try heap.allocStruct(0, &.{.{ .structref = @ptrFromInt(old_black_id) }});
    const garbage_id = try heap.allocStruct(0, &.{.{ .i32 = 999 }});

    const mutator_count: usize = 4;
    var stop = std.atomic.Value(bool).init(false);
    var polls = std.atomic.Value(usize).init(0);

    const Mutator = struct {
        fn run(h: *zygos.gc.GcHeap, stop_flag: *std.atomic.Value(bool), poll_count: *std.atomic.Value(usize)) void {
            while (!stop_flag.load(.acquire)) {
                h.safepointPoll();
                _ = poll_count.fetchAdd(1, .monotonic);
                std.atomic.spinLoopHint();
            }
            h.unregisterMutatorThread();
        }
    };

    var threads: [mutator_count]std.Thread = undefined;
    for (0..mutator_count) |i| {
        heap.registerMutatorThread();
        threads[i] = try std.Thread.spawn(.{}, Mutator.run, .{ &heap, &stop, &polls });
    }

    const roots = [_]zygos.Value{.{ .structref = @ptrFromInt(root_id) }};
    try heap.beginIncrementalCollection(&roots, true);

    // Step until old_black_id transitions to black while hidden_white_id is still white
    while (!(try heap.stepIncrementalMark(1))) {}
    try std.testing.expectEqual(zygos.gc.concurrent_gc.Color.black, heap.segments[old_black_id / 65536].?[old_black_id % 65536].?.color);
    try std.testing.expectEqual(zygos.gc.concurrent_gc.Color.white, heap.segments[hidden_white_id / 65536].?[hidden_white_id % 65536].?.color);

    // Mutate black -> white reference and enforce Steele-Dijkstra barrier
    const old_s = try heap.getStruct(old_black_id);
    old_s.fields[0] = .{ .arrayref = @ptrFromInt(hidden_white_id) };
    heap.writeBarrierIncremental(old_black_id, hidden_white_id);
    try std.testing.expectEqual(zygos.gc.concurrent_gc.Color.grey, heap.segments[hidden_white_id / 65536].?[hidden_white_id % 65536].?.color);

    // Cooperative STW remark + major sweep pauses mutators, drains grey, and sweeps garbage_id
    try heap.finishIncrementalCollection(&roots);

    stop.store(true, .release);
    for (0..mutator_count) |i| {
        threads[i].join();
    }

    try std.testing.expect(polls.load(.acquire) > 0);
    try std.testing.expectEqual(@as(u32, 0), heap.stw_sync.threads_paused.load(.acquire));
    try std.testing.expectEqual(@as(i32, 321), (try heap.getArray(hidden_white_id))[0].i32);
    try std.testing.expectError(error.NullPointerDereference, heap.getStruct(garbage_id));
}

test "GcHeap lazily initializes CardTable on generational barrier without manual initCardTable" {
    const allocator = std.testing.allocator;
    var heap = zygos.gc.GcHeap.init(allocator);
    defer heap.deinit();

    const child_id = try heap.allocArray(1, 1, .{ .i32 = 7 });
    const parent_id = try heap.allocStruct(2, &[_]zygos.Value{.{ .arrayref = null }});
    const parent_item = heap.segments[parent_id / 65536].?[parent_id % 65536].?;
    parent_item.generation = 1;

    try std.testing.expect(heap.card_table == null);
    heap.writeBarrier(parent_id, child_id);
    try std.testing.expect(heap.card_table != null);
    try std.testing.expect(heap.card_table.?.isCardDirty(@intFromPtr(parent_item)));
}
