const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const vm = zygos.vm;
const jit = zygos.jit;
const types = zygos.types;

const inf_loop_wasm = &[_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
    0x01, 0x00, 0x07, 0x0C, 0x01, 0x08, 'i',  'n',
    'f',  '_',  'l',  'o',  'o',  'p',  0x00, 0x00,
    0x0A, 0x09, 0x01, 0x07, 0x00, 0x03, 0x40, 0x0C,
    0x00, 0x0B, 0x0B,
};

const cond_loop_wasm = &[_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
    0x01, 0x00, 0x07, 0x0D, 0x01, 0x09, 'c',  'o',
    'n',  'd',  '_',  'l',  'o',  'o',  'p',  0x00,
    0x00, 0x0A, 0x0B, 0x01, 0x09, 0x00, 0x03, 0x40,
    0x41, 0x01, 0x0D, 0x00, 0x0B, 0x0B,
};

const br_table_loop_wasm = &[_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
    0x01, 0x00, 0x07, 0x11, 0x01, 0x0D, 'b',  'r',
    '_',  't',  'a',  'b',  'l',  'e',  '_',  'l',
    'o',  'o',  'p',  0x00, 0x00, 0x0A, 0x0D, 0x01,
    0x0B, 0x00, 0x03, 0x40, 0x41, 0x00, 0x0E, 0x01,
    0x00, 0x00, 0x0B, 0x0B,
};

fn sleepMs(ms: u32) void {
    if (comptime builtin.os.tag == .windows) {
        const kernel32 = struct {
            pub extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
        };
        kernel32.Sleep(ms);
    } else {
        const c = struct {
            const Timespec = extern struct {
                sec: isize,
                nsec: isize,
            };
            pub extern "c" fn nanosleep(req: *const Timespec, rem: ?*Timespec) c_int;
        };
        const req = c.Timespec{
            .sec = @intCast(ms / 1000),
            .nsec = @intCast((ms % 1000) * 1000000),
        };
        _ = c.nanosleep(&req, null);
    }
}

test "Anti-DoS: JIT Tier 2 infinite loop 50x consecutive interruptions zero leaks" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var epoch_mgr = vm.epoch.EpochManager.init(2);
    try epoch_mgr.start();
    defer epoch_mgr.deinit();

    var iter: usize = 0;
    while (iter < 50) : (iter += 1) {
        var store = vm.Store.init(allocator);
        defer store.deinit();

        epoch_mgr.registerStore(&store);
        defer epoch_mgr.unregisterStore(&store);

        store.epoch_ptr = epoch_mgr.getEpochPtr();
        store.epoch_deadline = store.epoch_ptr.?.* + 1;

        var dec = zygos.Decoder.init(inf_loop_wasm);
        var mod = try dec.decode(allocator);
        defer mod.deinit();

        var linker = vm.Linker.init(allocator);
        defer linker.deinit();

        var instance = try vm.instantiate(allocator, &store, &mod, &linker);
        defer instance.deinit();

        store.active_instance = instance;

        var dispatcher = try zygos.jit.compileModuleJit(allocator, &mod, false);
        defer {
            store.jit_dispatcher = null;
            mod.jit_dispatcher = null;
            if (dispatcher.decRef()) {
                dispatcher.deinit();
                allocator.destroy(dispatcher);
            }
        }
        dispatcher.attachToStore(&store);

        try dispatcher.optimizeFunction(&store, 0);

        var args: [0]i64 = .{};
        const err = dispatcher.invoke(&store, 0, &args);
        try std.testing.expectError(error.EpochDeadlineExceeded, err);
    }
}

test "Anti-DoS: Preemption latency measurement under JIT Tier 2" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var epoch_mgr = vm.epoch.EpochManager.init(100);
    defer epoch_mgr.deinit();

    var store = vm.Store.init(allocator);
    defer store.deinit();

    epoch_mgr.registerStore(&store);
    defer epoch_mgr.unregisterStore(&store);

    store.epoch_ptr = epoch_mgr.getEpochPtr();
    store.epoch_deadline = std.math.maxInt(u64);

    var dec = zygos.Decoder.init(inf_loop_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    store.active_instance = instance;

    var dispatcher = try zygos.jit.compileModuleJit(allocator, &mod, false);
    defer {
        store.jit_dispatcher = null;
        mod.jit_dispatcher = null;
        if (dispatcher.decRef()) {
            dispatcher.deinit();
            allocator.destroy(dispatcher);
        }
    }
    dispatcher.attachToStore(&store);

    try dispatcher.optimizeFunction(&store, 0);

    const Runner = struct {
        store_ptr: *vm.Store,
        disp_ptr: *zygos.jit.impl.JitDispatcher,
        started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        t_preempt: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
        result_err: ?anyerror = null,

        fn run(self: *@This()) void {
            self.started.store(true, .release);
            var args: [0]i64 = .{};
            const res = self.disp_ptr.invoke(self.store_ptr, 0, &args);
            self.t_preempt.store(zygos.debug.telemetry.getNsTimestamp(), .release);
            if (res) |_| {
                self.result_err = null;
            } else |e| {
                self.result_err = e;
            }
        }
    };

    var runner = Runner{
        .store_ptr = &store,
        .disp_ptr = dispatcher,
    };

    const worker_thread = try std.Thread.spawn(.{}, Runner.run, .{&runner});

    while (!runner.started.load(.acquire)) {
        std.Thread.yield() catch {};
    }
    sleepMs(5);

    const t_trigger = zygos.debug.telemetry.getNsTimestamp();
    store.epoch_deadline = epoch_mgr.getEpochPtr().* + 1;
    epoch_mgr.stepEpoch();

    worker_thread.join();

    try std.testing.expectEqual(@as(?anyerror, error.EpochDeadlineExceeded), runner.result_err);
    const t_done = runner.t_preempt.load(.acquire);
    if (t_done > t_trigger) {
        const elapsed_ns = t_done - t_trigger;
        _ = elapsed_ns;
    }
}

test "Anti-DoS: 16 concurrent threads running JIT Tier 2 infinite loops preempted asynchronously" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    const NUM_THREADS = 16;
    var epoch_mgr = vm.epoch.EpochManager.init(5);
    try epoch_mgr.start();
    defer epoch_mgr.deinit();

    var dec = zygos.Decoder.init(inf_loop_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var dispatcher = try zygos.jit.compileModuleJit(allocator, &mod, false);
    defer {
        mod.jit_dispatcher = null;
        if (dispatcher.decRef()) {
            dispatcher.deinit();
            allocator.destroy(dispatcher);
        }
    }

    const ThreadWorker = struct {
        epoch_mgr: *vm.epoch.EpochManager,
        mod_ptr: *const zygos.Module,
        disp_ptr: *zygos.jit.impl.JitDispatcher,
        err_out: ?anyerror = null,

        fn run(self: *@This()) void {
            const thread_alloc = std.heap.c_allocator;
            var store = vm.Store.init(thread_alloc);
            defer store.deinit();

            self.epoch_mgr.registerStore(&store);
            defer self.epoch_mgr.unregisterStore(&store);

            store.epoch_ptr = self.epoch_mgr.getEpochPtr();
            store.epoch_deadline = store.epoch_ptr.?.* + 2;

            var linker = vm.Linker.init(thread_alloc);
            defer linker.deinit();

            var instance = vm.instantiate(thread_alloc, &store, self.mod_ptr, &linker) catch |err| {
                self.err_out = err;
                return;
            };
            defer instance.deinit();

            store.active_instance = instance;
            self.disp_ptr.attachToStore(&store);
            defer self.disp_ptr.detachFromStore(&store);

            var args: [0]i64 = .{};
            const err = self.disp_ptr.invoke(&store, 0, &args);
            if (err) |_| {
                self.err_out = null;
            } else |e| {
                self.err_out = e;
            }
        }
    };

    var workers: [NUM_THREADS]ThreadWorker = undefined;
    var threads: [NUM_THREADS]std.Thread = undefined;

    for (0..NUM_THREADS) |i| {
        workers[i] = .{
            .epoch_mgr = &epoch_mgr,
            .mod_ptr = &mod,
            .disp_ptr = dispatcher,
        };
        threads[i] = try std.Thread.spawn(.{}, ThreadWorker.run, .{&workers[i]});
    }

    for (0..NUM_THREADS) |i| {
        threads[i].join();
        try std.testing.expectEqual(@as(?anyerror, error.EpochDeadlineExceeded), workers[i].err_out);
    }
}

test "Anti-DoS: JIT Tier 2 conditional back-edge loop interrupted deterministically" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var epoch_mgr = vm.epoch.EpochManager.init(2);
    try epoch_mgr.start();
    defer epoch_mgr.deinit();

    var store = vm.Store.init(allocator);
    defer store.deinit();

    epoch_mgr.registerStore(&store);
    defer epoch_mgr.unregisterStore(&store);

    store.epoch_ptr = epoch_mgr.getEpochPtr();
    store.epoch_deadline = store.epoch_ptr.?.* + 1;

    var dec = zygos.Decoder.init(cond_loop_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    store.active_instance = instance;

    var dispatcher = try zygos.jit.compileModuleJit(allocator, &mod, false);
    defer {
        store.jit_dispatcher = null;
        mod.jit_dispatcher = null;
        if (dispatcher.decRef()) {
            dispatcher.deinit();
            allocator.destroy(dispatcher);
        }
    }
    dispatcher.attachToStore(&store);

    try dispatcher.optimizeFunction(&store, 0);

    var args: [0]i64 = .{};
    const err = dispatcher.invoke(&store, 0, &args);
    try std.testing.expectError(error.EpochDeadlineExceeded, err);
}

test "Anti-DoS: JIT Tier 2 br_table loop interrupted deterministically" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    // Drive epoch advancement deterministically once execution progress is observed
    // so load on the timer thread cannot let the Tier 2 br_table deopt->interp->OSR
    // path recurse until the default thread stack overflows.
    var epoch_mgr = vm.epoch.EpochManager.init(100);
    defer epoch_mgr.deinit();

    var store = vm.Store.init(allocator);
    defer store.deinit();

    epoch_mgr.registerStore(&store);
    defer epoch_mgr.unregisterStore(&store);

    store.epoch_ptr = epoch_mgr.getEpochPtr();
    store.epoch_deadline = store.epoch_ptr.?.* + 1;

    var dec = zygos.Decoder.init(br_table_loop_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    store.active_instance = instance;

    var dispatcher = try zygos.jit.compileModuleJit(allocator, &mod, false);
    defer {
        store.jit_dispatcher = null;
        mod.jit_dispatcher = null;
        if (dispatcher.decRef()) {
            dispatcher.deinit();
            allocator.destroy(dispatcher);
        }
    }
    dispatcher.attachToStore(&store);

    try dispatcher.optimizeFunction(&store, 0);

    const Worker = struct {
        store_ptr: *vm.Store,
        disp_ptr: *zygos.jit.impl.JitDispatcher,
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        err_out: ?anyerror = null,

        fn run(self: *@This()) void {
            var args: [0]i64 = .{};
            if (self.disp_ptr.invoke(self.store_ptr, 0, &args)) |_| {
                self.err_out = null;
            } else |e| {
                self.err_out = e;
            }
            self.done.store(true, .release);
        }
    };

    var worker = Worker{ .store_ptr = &store, .disp_ptr = dispatcher };
    const thread = try std.Thread.spawn(.{ .stack_size = 8 * 1024 * 1024 }, Worker.run, .{&worker});

    const wait_start_ns = zygos.telemetry.getNsTimestamp();
    const max_wait_ns: u64 = 30_000_000_000;
    while (!worker.done.load(.acquire) and store.metrics.instr_count.load(.acquire) < 1) {
        if (zygos.telemetry.getNsTimestamp() -| wait_start_ns >= max_wait_ns) break;
        std.Thread.yield() catch {};
    }
    epoch_mgr.stepEpoch();

    thread.join();
    try std.testing.expect(store.metrics.instr_count.load(.acquire) >= 1);
    try std.testing.expectEqual(@as(?anyerror, error.EpochDeadlineExceeded), worker.err_out);
}
