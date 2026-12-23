const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;

// Guest TLS (item 331c, unit U1): a module declares its TLS image through
// the exported globals __tls_size / __tls_align / __tls_base. The main
// context reads the static area base; every spawned thread receives its
// own initialized block in memory 0 and reads its base back through the
// thread.tls_base operation (0xFE 0x51).

const results_base: usize = 2048; // [0]=worker0 base, [1]=worker1 base, [2]=main base
const done_base: usize = 2064; // [0]/[1] worker completion flags

fn readI32(data: []const u8, offset: usize) i32 {
    return std.mem.readInt(i32, data[offset..][0..4], .little);
}

fn writeI32(data: []u8, offset: usize, value: i32) void {
    std.mem.writeInt(i32, data[offset..][0..4], value, .little);
}

fn sleepMs(ms: u32) void {
    if (comptime @import("builtin").os.tag == .windows) {
        const kernel32 = struct {
            pub extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
        };
        kernel32.Sleep(ms);
    } else {
        const ts: std.c.timespec = if (comptime @hasField(std.c.timespec, "sec"))
            .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) }
        else
            .{ .tv_sec = @intCast(ms / 1000), .tv_nsec = @intCast((ms % 1000) * 1_000_000) };
        _ = std.c.nanosleep(&ts, null);
    }
}

// Waits until every spawned worker has finished its exit path (the
// thread manager's active count reaches zero), polling with a bound.
// A worker publishes its done flag before its host-side exit runs, and
// that exit still reads the instance, so the flags alone do not make
// teardown safe: nothing the exit path reads may be destroyed until
// the count reaches zero.
fn waitForWorkerExit(store: *vm.Store) void {
    var polls: usize = 0;
    while (polls < 10000) : (polls += 1) {
        if (store.thread_manager.active_count.load(.acquire) == 0) break;
        sleepMs(1);
    }
}

test "guest TLS: spawned threads get distinct initialized blocks" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var worker_params = [_]zygos.types.ValType{.i32};
    var worker_results = [_]zygos.types.ValType{};
    var main_params = [_]zygos.types.ValType{};
    var main_results = [_]zygos.types.ValType{.i32};
    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = &worker_params, .results = &worker_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &main_params, .results = &main_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };

    var memories = [_]zygos.module.MemoryType{.{ .limits = .{ .min = 1, .max = 4, .shared = true } }};

    var size_init = [_]u8{ 0x41, 0xC0, 0x00, 0x0B }; // i32.const 64 (signed LEB128)
    var align_init = [_]u8{ 0x41, 0x10, 0x0B }; // i32.const 16
    var base_init = [_]u8{ 0x41, 0x80, 0x08, 0x0B }; // i32.const 1024
    var globals = [_]zygos.module.Global{
        .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = &size_init },
        .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = &align_init },
        .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = &base_init },
    };
    var exports = [_]zygos.module.Export{
        .{ .name = "__tls_size", .desc = .{ .global = 0 } },
        .{ .name = "__tls_align", .desc = .{ .global = 1 } },
        .{ .name = "__tls_base", .desc = .{ .global = 2 } },
    };

    // worker(arg): base = thread.tls_base; results[arg] = base;
    // [base+16] = 4660; done[arg] = 1; then spin on the gate word at
    // 2080 until the host opens it, so neither block can be recycled
    // before both are carved.
    var worker_code = [_]u8{
        0xFE, 0x51, // thread.tls_base
        0x21, 0x01, // local.set 1
        0x41, 0x80, 0x10, // i32.const 2048
        0x20, 0x00, // local.get 0
        0x41, 0x04, // i32.const 4
        0x6C, // i32.mul
        0x6A, // i32.add
        0x20, 0x01, // local.get 1
        0xFE, 0x17, 0x02, 0x00, // i32.atomic.store
        0x20, 0x01, // local.get 1
        0x41, 0x10, // i32.const 16
        0x6A, // i32.add
        0x41, 0xB4, 0x24, // i32.const 4660
        0x36, 0x02, 0x00, // i32.store
        0x41, 0x90, 0x10, // i32.const 2064
        0x20, 0x00, // local.get 0
        0x41, 0x04, // i32.const 4
        0x6C, // i32.mul
        0x6A, // i32.add
        0x41, 0x01, // i32.const 1
        0xFE, 0x17, 0x02, 0x00, // i32.atomic.store
        0x03, 0x40, // loop
        0x41, 0xA0, 0x10, // i32.const 2080
        0xFE, 0x10, 0x02, 0x00, // i32.atomic.load
        0x45, // i32.eqz
        0x0D, 0x00, // br_if 0
        0x0B, // end loop
        0x0B, // end
    };
    var worker_locals = [_]zygos.module.Locals{.{ .count = 1, .type = .i32 }};

    // main(): writes the template bytes into the static area, records its
    // own tls_base, spawns worker(0) and worker(1), returns 0.
    var main_code = [_]u8{
        0x41, 0x80, 0x08, 0x41, 0xAA, 0x01, 0x3A, 0x00, 0x00, // [1024] = 0xAA
        0x41, 0x81, 0x08, 0x41, 0xBB, 0x01, 0x3A, 0x00, 0x00, // [1025] = 0xBB
        0x41, 0x82, 0x08, 0x41, 0xCC, 0x01, 0x3A, 0x00, 0x00, // [1026] = 0xCC
        0x41, 0x83, 0x08, 0x41, 0xDD, 0x01, 0x3A, 0x00, 0x00, // [1027] = 0xDD
        0xFE, 0x51, // thread.tls_base
        0x21, 0x00, // local.set 0
        0x41, 0x88, 0x10, // i32.const 2056
        0x20, 0x00, // local.get 0
        0xFE, 0x17, 0x02, 0x00, // i32.atomic.store -> results[2]
        0x41, 0x00, // i32.const 0
        0xFE, 0x50, 0x00, // thread.spawn func 0
        0x1A, // drop tid
        0x41, 0x01, // i32.const 1
        0xFE, 0x50, 0x00, // thread.spawn func 0
        0x1A, // drop tid
        0x41, 0x00, // i32.const 0
        0x0B, // end
    };
    var main_locals = [_]zygos.module.Locals{.{ .count = 1, .type = .i32 }};

    var codes = [_]zygos.module.FuncBody{
        .{ .locals = &worker_locals, .code = &worker_code },
        .{ .locals = &main_locals, .code = &main_code },
    };
    var functions = [_]u32{ 0, 1 };

    var mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions,
        .tables = &.{},
        .memories = &memories,
        .globals = &globals,
        .exports = &exports,
        .start = null,
        .elements = &.{},
        .codes = &codes,
        .datas = &.{},
    };

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const instance = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();
    // Registered after the instance's own defer, so it runs first:
    // open the workers' gate and wait for their exit paths to finish
    // before the instance is destroyed. A worker publishes its done
    // flag before its host-side exit runs, and that exit still reads
    // the instance.
    defer {
        writeI32(store.mems.items[instance.mem_addrs[0]].data, 2080, 1);
        waitForWorkerExit(&store);
    }

    const results = try zygos.invoke(allocator, &store, instance.func_addrs[1], &.{});
    defer allocator.free(results);
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32);

    // Wait for both workers to publish their completion flags.
    var polls: usize = 0;
    while (polls < 10000) : (polls += 1) {
        const data = store.mems.items[instance.mem_addrs[0]].data;
        if (readI32(data, done_base) == 1 and readI32(data, done_base + 4) == 1) break;
        sleepMs(1);
    }
    const data = store.mems.items[instance.mem_addrs[0]].data;
    try std.testing.expectEqual(@as(i32, 1), readI32(data, done_base));
    try std.testing.expectEqual(@as(i32, 1), readI32(data, done_base + 4));

    const base0: usize = @intCast(readI32(data, results_base));
    const base1: usize = @intCast(readI32(data, results_base + 4));
    const main_base = readI32(data, results_base + 8);

    // The main context uses the static area declared by __tls_base.
    try std.testing.expectEqual(@as(i32, 1024), main_base);
    // Spawned blocks are carved from the end of the initial memory, in
    // spawn order, aligned, and sized by __tls_size.
    try std.testing.expectEqual(@as(usize, 65536), base0);
    try std.testing.expectEqual(@as(usize, 65600), base1);
    try std.testing.expectEqual(@as(usize, 131072), data.len);
    // Each block starts as a copy of the static area's initial image.
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC, 0xDD }, data[base0..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC, 0xDD }, data[base1..][0..4]);
    try std.testing.expectEqual(@as(u8, 0), data[base0 + 8]);
    try std.testing.expectEqual(@as(u8, 0), data[base1 + 8]);
    // Each worker wrote its marker into its own block only.
    try std.testing.expectEqual(@as(i32, 4660), readI32(data, base0 + 16));
    try std.testing.expectEqual(@as(i32, 4660), readI32(data, base1 + 16));
    // The static area itself is untouched by the copies.
    try std.testing.expectEqual(@as(u8, 0xAA), data[1024]);
}

test "guest TLS: no declaration reads base 0" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var params = [_]zygos.types.ValType{};
    var results_type = [_]zygos.types.ValType{.i32};
    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = &params, .results = &results_type } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var memories = [_]zygos.module.MemoryType{.{ .limits = .{ .min = 1, .max = 2, .shared = true } }};
    var code = [_]u8{ 0xFE, 0x51, 0x0B };
    var codes = [_]zygos.module.FuncBody{.{ .locals = &.{}, .code = &code }};
    var functions = [_]u32{0};
    var mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions,
        .tables = &.{},
        .memories = &memories,
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .elements = &.{},
        .codes = &codes,
        .datas = &.{},
    };

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const instance = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    const results = try zygos.invoke(allocator, &store, instance.func_addrs[0], &.{});
    defer allocator.free(results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32);
}

test "guest TLS: zero __tls_size declares no image" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var params = [_]zygos.types.ValType{};
    var results_type = [_]zygos.types.ValType{.i32};
    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = &params, .results = &results_type } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var memories = [_]zygos.module.MemoryType{.{ .limits = .{ .min = 1, .max = 2, .shared = true } }};
    var size_init = [_]u8{ 0x41, 0x00, 0x0B }; // i32.const 0
    var base_init = [_]u8{ 0x41, 0x80, 0x08, 0x0B }; // i32.const 1024
    var globals = [_]zygos.module.Global{
        .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = &size_init },
        .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = &base_init },
    };
    var exports = [_]zygos.module.Export{
        .{ .name = "__tls_size", .desc = .{ .global = 0 } },
        .{ .name = "__tls_base", .desc = .{ .global = 1 } },
    };
    var code = [_]u8{ 0xFE, 0x51, 0x0B };
    var codes = [_]zygos.module.FuncBody{.{ .locals = &.{}, .code = &code }};
    var functions = [_]u32{0};
    var mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions,
        .tables = &.{},
        .memories = &memories,
        .globals = &globals,
        .exports = &exports,
        .start = null,
        .elements = &.{},
        .codes = &codes,
        .datas = &.{},
    };

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const instance = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    const results = try zygos.invoke(allocator, &store, instance.func_addrs[0], &.{});
    defer allocator.free(results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32);
}

test "guest TLS: binary module validates and runs thread.tls_base" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    const good = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // type: () -> i32
        0x03, 0x02, 0x01, 0x00, // function 0 : type 0
        0x05, 0x03, 0x01, 0x00, 0x01, // memory: min 1
        0x0A, 0x06, 0x01, 0x04, 0x00, 0xFE, 0x51, 0x0B, // code: thread.tls_base; end
    };
    var mod = try zygos.parseAndValidate(allocator, &good);
    defer mod.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const instance = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    const results = try zygos.invoke(allocator, &store, instance.func_addrs[0], &.{});
    defer allocator.free(results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32);

    const bad = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
        0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01,
        0x0A, 0x06, 0x01, 0x04, 0x00, 0xFE, 0x7F, 0x0B, // unknown 0xFE sub-op
    };
    // An unknown sub-op falls into the validator's generic memarg path;
    // in this three-byte body the fabricated memarg overruns the body,
    // so the measured rejection is UnexpectedEOF.
    try std.testing.expectError(error.UnexpectedEOF, zygos.parseAndValidate(allocator, &bad));
}
