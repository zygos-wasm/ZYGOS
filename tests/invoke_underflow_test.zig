// Regression test for the call_stack_depth underflow: the counter is a
// plain field on the Store, and every OS thread a guest spawns shares
// that Store (src/vm/threads.zig passes the same *Store to each worker).
// Before the fix, the increment/decrement pair in invokeInner
// (src/vm/store/invoke.zig) was a non-atomic read-modify-write, so two
// workers invoking at the same time could lose an update and the last
// deferred decrement ran on a counter already at zero, panicking with
// integer overflow at the defer. The pair is atomic now; this battery
// hammers invokeFunction from many threads on one shared Store and
// asserts the accounting still balances.
//
// The module has two exports:
//   f: () -> i32 = i32.const 7
//   g: () -> i32 = call f        (nested invokeInner via the interpreter)
const std = @import("std");
const zygos = @import("zygos");

const wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    // type section: one type () -> i32
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f,
    // function section: two funcs of type 0
    0x03,
    0x03, 0x02, 0x00, 0x00,
    // export section: "f" -> 0, "g" -> 1
    0x07, 0x09, 0x02, 0x01,
    0x66, 0x00, 0x00, 0x01, 0x67, 0x00, 0x01,
    // code section
    0x0a,
    0x0b, 0x02,
    0x04, 0x00, 0x41, 0x07, 0x0b, // f: i32.const 7
    0x04, 0x00, 0x10, 0x00, 0x0b, // g: call 0
};

// Load shapes: the single-thread control isolates the concurrency
// factor; the 16-thread load is the one that reproduced the field
// panic on the unfixed base.
const control_threads = 1;
const load_threads = 16;
const load_iters = 200_000;

const Ctx = struct {
    inst: *zygos.Instance,
    store: *zygos.Store,
    iters: usize,
    start: *std.atomic.Value(u32),
    failed: *std.atomic.Value(u32),
};

fn worker(ctx: *Ctx) void {
    const alloc = std.heap.smp_allocator;
    _ = ctx.start.fetchAdd(1, .seq_cst);
    while (ctx.start.load(.seq_cst) < 1_000_000) {
        // Released by the main thread storing a huge value once every
        // worker has arrived, so all workers start invoking together.
        if (ctx.start.load(.seq_cst) >= 1_000_000) break;
        std.atomic.spinLoopHint();
    }
    var i: usize = 0;
    while (i < ctx.iters) : (i += 1) {
        const res = ctx.inst.invokeFunctionName(alloc, ctx.store, "g", &.{}) catch {
            _ = ctx.failed.fetchAdd(1, .seq_cst);
            return;
        };
        if (res.len != 1 or res[0].i32 != 7) {
            _ = ctx.failed.fetchAdd(1, .seq_cst);
            alloc.free(res);
            return;
        }
        alloc.free(res);
    }
}

fn runConcurrentInvoke(nthreads: usize, iters: usize) !void {
    const allocator = std.testing.allocator;
    var mod = try zygos.parseAndValidate(allocator, &wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    var start = std.atomic.Value(u32).init(0);
    var failed = std.atomic.Value(u32).init(0);
    var ctx = Ctx{ .inst = inst, .store = &store, .iters = iters, .start = &start, .failed = &failed };

    const threads = try allocator.alloc(std.Thread, nthreads);
    defer allocator.free(threads);
    for (threads) |*t| {
        t.* = try std.Thread.spawn(.{}, worker, .{&ctx});
    }
    // Wait until every worker arrived, then release them together.
    while (start.load(.seq_cst) < @as(u32, @intCast(nthreads))) std.atomic.spinLoopHint();
    start.store(1_000_000, .seq_cst);
    for (threads) |t| t.join();

    try std.testing.expectEqual(@as(u32, 0), failed.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), @atomicLoad(usize, &store.call_stack_depth, .seq_cst));
}

test "call stack depth stays balanced under concurrent invoke (control)" {
    try runConcurrentInvoke(control_threads, load_iters);
}

test "call stack depth stays balanced under concurrent invoke (16 threads)" {
    try runConcurrentInvoke(load_threads, load_iters);
}
