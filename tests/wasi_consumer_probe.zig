const std = @import("std");
const zygos = @import("zygos");

const add_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01,
    0x7f, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
    0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x0a, 0x09,
    0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a,
    0x0b,
};

fn validatorNoop(_: *anyopaque, _: usize) zygos.WasmError!void {}

pub fn main() !void {
    const allocator = std.heap.page_allocator;

    _ = zygos.version();
    _ = zygos.Decoder;
    _ = zygos.Validator;
    _ = zygos.Interpreter;
    _ = zygos.invoke;
    _ = zygos.PAL;
    _ = zygos.pal.nanoTimestamp();
    _ = zygos.pit.calibrateTsc();
    _ = zygos.pit.getTimestampNs();

    var mod = try zygos.parse(allocator, &add_wasm);
    defer mod.deinit();

    var val_mod = try zygos.parseAndValidate(allocator, &add_wasm);
    defer val_mod.deinit();

    var sb_mod = try zygos.parseAndValidateSandboxed(allocator, &add_wasm);
    defer sb_mod.deinit();

    var sig_cache = try zygos.validator.concurrent.LockFreeSigCache.init(allocator, &val_mod);
    defer sig_cache.deinit();
    var dummy_ctx: u8 = 0;
    try zygos.validator.concurrent.ValidatorThreadPool.runParallel(allocator, 2, 1, &dummy_ctx, validatorNoop);

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    var wasi_ctx = try zygos.wasi.WasiContext.init(allocator);
    defer wasi_ctx.deinit();
    store.wasi_ctx = &wasi_ctx;
    try zygos.wasi.linkWasi(allocator, &store, &linker);

    var inst = try zygos.instantiate(allocator, &store, &val_mod, &linker);
    defer inst.deinit();

    const args = [_]zygos.Value{ .{ .i32 = 2 }, .{ .i32 = 3 } };
    const results = try inst.invokeFunctionName(allocator, &store, "add", &args);
    defer allocator.free(results);

    var sec = zygos.SecurityManager.init(allocator);
    defer sec.deinit();

    var epoch_mgr = zygos.vm.epoch.EpochManager.init(10);
    epoch_mgr.start() catch {};
    epoch_mgr.stop();
    epoch_mgr.deinit();

    _ = zygos.Snapshot;
    _ = zygos.InstancePool;
    _ = zygos.wit_parser;
    _ = zygos.component;
    _ = zygos.gc;
    _ = zygos.telemetry;
    _ = zygos.bounds_check;
    _ = zygos.compactor;
    _ = zygos.canonical_abi;
}
