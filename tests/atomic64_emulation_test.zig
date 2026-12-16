const std = @import("std");
const zygos = @import("zygos");

const atomic64 = zygos.sync.atomic64;
const EmulatedAtomic64 = atomic64.EmulatedAtomic64;

// Wasm module with 1 page of shared memory exercising full 64-bit i64.atomic.* ops
// and memory.atomic.wait64 / memory.atomic.notify:
// - f0 "store64"(addr: i32, val: i64) -> ()
// - f1 "load64"(addr: i32) -> i64
// - f2 "rmw_add64"(addr: i32, delta: i64) -> i64
// - f3 "cmpxchg64"(addr: i32, exp: i64, rep: i64) -> i64
// - f4 "wait64"(addr: i32, exp: i64, timeout: i64) -> i32
// - f5 "notify"(addr: i32, count: i32) -> i32
const ATOMIC64_WASM = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    // Type section (6 types):
    // t0: (i32, i64) -> ()          [5 bytes]
    // t1: (i32) -> i64              [5 bytes]
    // t2: (i32, i64) -> i64         [6 bytes]
    // t3: (i32, i64, i64) -> i64    [7 bytes]
    // t4: (i32, i64, i64) -> i32    [7 bytes]
    // t5: (i32, i32) -> i32         [6 bytes]
    // payload = 1 + 5 + 5 + 6 + 7 + 7 + 6 = 37 = 0x25
    0x01, 0x25, 0x06, 0x60, 0x02, 0x7f, 0x7e, 0x00,
    0x60, 0x01, 0x7f, 0x01, 0x7e, 0x60, 0x02, 0x7f,
    0x7e, 0x01, 0x7e, 0x60, 0x03, 0x7f, 0x7e, 0x7e,
    0x01, 0x7e, 0x60, 0x03, 0x7f, 0x7e, 0x7e, 0x01,
    0x7f, 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f,
    // Function section: f0=0, f1=1, f2=2, f3=3, f4=4, f5=5
    0x03,
    0x07, 0x06, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05,
    // Memory section: 1 shared memory (flags=0x03), min=1, max=2
    0x05, 0x04, 0x01, 0x03, 0x01, 0x02,
    // Export section:
    // "store64"(7)+3=10, "load64"(6)+3=9, "rmw_add64"(9)+3=12,
    // "cmpxchg64"(9)+3=12, "wait64"(6)+3=9, "notify"(6)+3=9
    // payload = 1 + 10 + 9 + 12 + 12 + 9 + 9 = 62 = 0x3e
    0x07, 0x3e,
    0x06, 0x07, 's',  't',  'o',  'r',  'e',  '6',
    '4',  0x00, 0x00, 0x06, 'l',  'o',  'a',  'd',
    '6',  '4',  0x00, 0x01, 0x09, 'r',  'm',  'w',
    '_',  'a',  'd',  'd',  '6',  '4',  0x00, 0x02,
    0x09, 'c',  'm',  'p',  'x',  'c',  'h',  'g',
    '6',  '4',  0x00, 0x03, 0x06, 'w',  'a',  'i',
    't',  '6',  '4',  0x00, 0x04, 0x06, 'n',  'o',
    't',  'i',  'f',  'y',  0x00, 0x05,
    // Code section:
    // b0 store64:   00 20 00 20 01 fe 18 03 00 0b             (10 = 0x0a)
    // b1 load64:    00 20 00 fe 11 03 00 0b                   (8  = 0x08)
    // b2 rmw_add64: 00 20 00 20 01 fe 1f 03 00 0b             (10 = 0x0a)
    // b3 cmpxchg64: 00 20 00 20 01 20 02 fe 49 03 00 0b       (12 = 0x0c)
    // b4 wait64:    00 20 00 20 01 20 02 fe 02 03 00 0b       (12 = 0x0c)
    // b5 notify:    00 20 00 20 01 fe 00 02 00 0b             (10 = 0x0a)
    // payload = 1 + (1+10) + (1+8) + (1+10) + (1+12) + (1+12) + (1+10) = 69 = 0x45
    0x0a, 0x45,
    0x06, 0x0a, 0x00, 0x20, 0x00, 0x20, 0x01, 0xfe,
    0x18, 0x03, 0x00, 0x0b, 0x08, 0x00, 0x20, 0x00,
    0xfe, 0x11, 0x03, 0x00, 0x0b, 0x0a, 0x00, 0x20,
    0x00, 0x20, 0x01, 0xfe, 0x1f, 0x03, 0x00, 0x0b,
    0x0c, 0x00, 0x20, 0x00, 0x20, 0x01, 0x20, 0x02,
    0xfe, 0x49, 0x03, 0x00, 0x0b, 0x0c, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x20, 0x02, 0xfe, 0x02, 0x03,
    0x00, 0x0b, 0x0a, 0x00, 0x20, 0x00, 0x20, 0x01,
    0xfe, 0x00, 0x02, 0x00, 0x0b,
};

test "EmulatedAtomic64 striped-lock path is tear-free and linearizable under contention" {
    const num_threads = 8;
    const iters = 3000;

    var u_val = EmulatedAtomic64(u64).init(0x0000_0010_0000_0000);
    var i_val = EmulatedAtomic64(i64).init(-1);
    var mask_val = EmulatedAtomic64(u64).init(0);
    var tear_val = EmulatedAtomic64(u64).init(0xAAAA_AAAA_5555_5555);
    var torn = std.atomic.Value(u32).init(0);

    const Ctx = struct {
        u_val: *EmulatedAtomic64(u64),
        i_val: *EmulatedAtomic64(i64),
        mask_val: *EmulatedAtomic64(u64),
        tear_val: *EmulatedAtomic64(u64),
        torn: *std.atomic.Value(u32),
        tid: usize,
    };

    const runWorker = struct {
        fn run(ctx: Ctx) void {
            const p0: u64 = 0xAAAA_AAAA_5555_5555;
            const p1: u64 = 0x5555_5555_AAAA_AAAA;
            _ = ctx.mask_val.fetchOr(@as(u64, 1) << @as(u6, @intCast(ctx.tid)), .seq_cst);
            for (0..iters) |k| {
                _ = ctx.u_val.fetchAdd(1, .seq_cst);
                _ = ctx.i_val.fetchAdd(2, .seq_cst);
                _ = ctx.i_val.fetchSub(1, .seq_cst);
                if ((ctx.tid & 1) == 0) {
                    ctx.tear_val.store(if ((k & 1) == 0) p0 else p1, .seq_cst);
                } else {
                    const obs = ctx.tear_val.load(.seq_cst);
                    if (obs != p0 and obs != p1) {
                        _ = ctx.torn.fetchAdd(1, .seq_cst);
                    }
                }
            }
        }
    }.run;

    var threads: [num_threads]std.Thread = undefined;
    for (0..num_threads) |t| {
        threads[t] = try std.Thread.spawn(.{}, runWorker, .{Ctx{
            .u_val = &u_val,
            .i_val = &i_val,
            .mask_val = &mask_val,
            .tear_val = &tear_val,
            .torn = &torn,
            .tid = t,
        }});
    }
    for (threads) |t| t.join();

    try std.testing.expectEqual(@as(u64, 0x0000_0010_0000_0000 + num_threads * iters), u_val.load(.seq_cst));
    try std.testing.expectEqual(@as(i64, -1 + @as(i64, num_threads * iters)), i_val.load(.seq_cst));
    try std.testing.expectEqual(@as(u64, 0xFF), mask_val.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), torn.load(.seq_cst));
}

test "Wasm i64.atomic.* operations and multi-thread memory.atomic.wait64/notify" {
    const allocator = std.testing.allocator;
    var dec = zygos.decoder.Decoder.init(&ATOMIC64_WASM);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.vm.Linker.init(allocator);
    defer linker.deinit();

    const inst = try zygos.vm.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const init_val: i64 = 0x11223344_55667780;
    const r_store = try inst.invokeFunctionName(allocator, &store, "store64", &.{ .{ .i32 = 0 }, .{ .i64 = init_val } });
    defer allocator.free(r_store);

    const r_add = try inst.invokeFunctionName(allocator, &store, "rmw_add64", &.{ .{ .i32 = 0 }, .{ .i64 = 8 } });
    defer allocator.free(r_add);
    try std.testing.expectEqual(init_val, r_add[0].i64);

    const expected_val: i64 = 0x11223344_55667788;
    const r_load = try inst.invokeFunctionName(allocator, &store, "load64", &.{.{ .i32 = 0 }});
    defer allocator.free(r_load);
    try std.testing.expectEqual(expected_val, r_load[0].i64);

    // cmpxchg64 mismatch returns current value without modifying memory
    const r_cas_miss = try inst.invokeFunctionName(allocator, &store, "cmpxchg64", &.{ .{ .i32 = 0 }, .{ .i64 = 0 }, .{ .i64 = 1 } });
    defer allocator.free(r_cas_miss);
    try std.testing.expectEqual(expected_val, r_cas_miss[0].i64);

    // wait64 with mismatched expected returns 1 (not-equal) immediately
    const r_ne = try inst.invokeFunctionName(allocator, &store, "wait64", &.{ .{ .i32 = 0 }, .{ .i64 = 0 }, .{ .i64 = -1 } });
    defer allocator.free(r_ne);
    try std.testing.expectEqual(@as(i32, 1), r_ne[0].i32);

    // wait64 with short timeout returns 2 (timed-out)
    const r_to = try inst.invokeFunctionName(allocator, &store, "wait64", &.{ .{ .i32 = 0 }, .{ .i64 = expected_val }, .{ .i64 = 5_000_000 } });
    defer allocator.free(r_to);
    try std.testing.expectEqual(@as(i32, 2), r_to[0].i32);

    // Multi-thread wait64 + store64 + notify wakeup without deadlock or lost wakeup
    const mem = &store.mems.items[inst.mem_addrs[0]];
    var waiter_result = std.atomic.Value(i32).init(-1);
    const updated_val: i64 = 0x0F1E2D3C_4B5A6978;

    const WaitCtx = struct {
        mem: *zygos.vm.MemoryInstance,
        expected: i64,
        result: *std.atomic.Value(i32),
    };
    const waiter_thread = try std.Thread.spawn(.{}, struct {
        fn run(ctx: WaitCtx) void {
            const rc = zygos.vm.atomic_sync.waitMemory(i64, ctx.mem, 0, ctx.expected, -1) catch -99;
            ctx.result.store(rc, .release);
        }
    }.run, .{WaitCtx{ .mem = mem, .expected = expected_val, .result = &waiter_result }});

    // Update 64-bit word and notify until the waiter wakes up (handles either arrival order cleanly).
    const r_cas_ok = try inst.invokeFunctionName(allocator, &store, "cmpxchg64", &.{ .{ .i32 = 0 }, .{ .i64 = expected_val }, .{ .i64 = updated_val } });
    defer allocator.free(r_cas_ok);
    try std.testing.expectEqual(expected_val, r_cas_ok[0].i64);

    while (waiter_result.load(.acquire) == -1) {
        const woken = try zygos.vm.atomic_sync.notifyMemory(mem, 0, 1);
        if (woken > 0) break;
        std.Thread.yield() catch {};
    }
    waiter_thread.join();

    const rc = waiter_result.load(.acquire);
    // 0 = woken by notify; 1 = waiter saw updated_val already stored before blocking (both valid linearizations).
    try std.testing.expect(rc == 0 or rc == 1);

    const r_final = try inst.invokeFunctionName(allocator, &store, "load64", &.{.{ .i32 = 0 }});
    defer allocator.free(r_final);
    try std.testing.expectEqual(updated_val, r_final[0].i64);
}
