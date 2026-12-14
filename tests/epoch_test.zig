const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const jit = zygos.jit;
const types = zygos.types;

test "Two-Tier JIT: baseline and optimizing compilation" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    const code_bytes = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B };
    const params = [_]types.ValType{ .i32, .i32 };
    const results = [_]types.ValType{.i32};
    const ft = types.FuncType{ .params = &params, .results = &results };
    const body = zygos.module.FuncBody{ .locals = &.{}, .code = &code_bytes };

    var compiled_base = try jit.impl.compileFunctionJit(allocator, ft, body, 0, .baseline, false, null, false);
    defer {
        compiled_base.deopt_metadata.deinit();
        compiled_base.call_patches.deinit();
        allocator.free(compiled_base.code);
        allocator.free(compiled_base.exception_table);
    }
    try std.testing.expect(compiled_base.code.len > 0);

    var compiled_opt = try jit.impl.compileFunctionJit(allocator, ft, body, 0, .optimizing, false, null, false);
    defer {
        compiled_opt.deopt_metadata.deinit();
        compiled_opt.call_patches.deinit();
        allocator.free(compiled_opt.code);
        allocator.free(compiled_opt.exception_table);
    }
    try std.testing.expect(compiled_opt.code.len > 0);
}

fn sleepMs(ms: u32) void {
    if (comptime @import("builtin").os.tag == .windows) {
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

test "EpochManager: background thread increments epoch" {
    var manager = vm.epoch.EpochManager.init(2); // 2ms interval
    defer manager.deinit();

    try std.testing.expectEqual(@as(u64, 0), manager.getEpochPtr().*);

    try manager.start();
    // The background thread ticks on its own schedule: wait for the first
    // tick instead of assuming it lands inside a fixed sleep window, since
    // thread scheduling latency is not bounded on a loaded runner.
    var waited_ms: u32 = 0;
    while (manager.getEpochPtr().* == 0 and waited_ms < 5000) : (waited_ms += 1) {
        sleepMs(1);
    }
    manager.stop();

    try std.testing.expect(manager.getEpochPtr().* > 0);
}

test "Epoch interruption: Interpreter infinite loop" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var epoch_val: u64 align(8) = 5;
    const volatile_ptr: *align(8) const volatile u64 = &epoch_val;
    store.epoch_ptr = volatile_ptr;
    store.epoch_deadline = 4; // deadline already passed (5 >= 4)

    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x66, 0x00,
        0x00, 0x0A, 0x09, 0x01, 0x07, 0x00, 0x03, 0x40,
        0x0C, 0x00, 0x0B, 0x0B,
    };

    var dec = zygos.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    var results_buf: [0]types.Value = undefined;
    const err = instance.invokeFunctionIdx(0, &.{}, &results_buf);
    try std.testing.expectError(error.EpochDeadlineExceeded, err);
}

test "Epoch interruption: JIT infinite loop" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var epoch_mgr = vm.epoch.EpochManager.init(5);
    try epoch_mgr.start();
    defer epoch_mgr.deinit();

    var store = vm.Store.init(allocator);
    defer store.deinit();

    store.epoch_ptr = epoch_mgr.getEpochPtr();
    store.epoch_deadline = store.epoch_ptr.?.* + 1; // expire quickly

    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x66, 0x00,
        0x00, 0x0A, 0x09, 0x01, 0x07, 0x00, 0x03, 0x40,
        0x0C, 0x00, 0x0B, 0x0B,
    };

    var dec = zygos.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    var results_buf: [0]types.Value = undefined;
    const err = instance.invokeFunctionIdx(0, &.{}, &results_buf);
    try std.testing.expectError(error.EpochDeadlineExceeded, err);
}

test "Fuel vs Epoch Benchmark: overhead sanity check" {
    const allocator = std.testing.allocator;

    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x01, 0x7F, 0x00, 0x03,
        0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x66,
        0x00, 0x00, 0x0A, 0x10, 0x01, 0x0E, 0x00, 0x03,
        0x40, 0x20, 0x00, 0x41, 0x01, 0x6B, 0x22, 0x00,
        0x0D, 0x00, 0x0B, 0x0B,
    };
    const iters = types.Value{ .i32 = 1000 };

    // With fuel
    {
        var store = vm.Store.init(allocator);
        defer store.deinit();
        store.fuel = 100_000;
        var dec = zygos.Decoder.init(bytecode);
        var mod = try dec.decode(allocator);
        defer mod.deinit();
        var linker = vm.Linker.init(allocator);
        defer linker.deinit();
        var instance = try vm.instantiate(allocator, &store, &mod, &linker);
        defer instance.deinit();
        var results_buf: [0]types.Value = undefined;
        try instance.invokeFunctionIdx(0, &.{iters}, &results_buf);
    }

    // With epoch manager
    {
        var epoch_mgr = vm.epoch.EpochManager.init(100);
        try epoch_mgr.start();
        defer epoch_mgr.deinit();

        var store = vm.Store.init(allocator);
        defer store.deinit();
        store.epoch_ptr = epoch_mgr.getEpochPtr();
        store.epoch_deadline = store.epoch_ptr.?.* + 100;

        var dec = zygos.Decoder.init(bytecode);
        var mod = try dec.decode(allocator);
        defer mod.deinit();
        var linker = vm.Linker.init(allocator);
        defer linker.deinit();
        var instance = try vm.instantiate(allocator, &store, &mod, &linker);
        defer instance.deinit();
        var results_buf: [0]types.Value = undefined;
        try instance.invokeFunctionIdx(0, &.{iters}, &results_buf);
    }
}
