//! host_exception_e2e_test.zig -- E2E for the materialization of host
//! exceptions at the invokeInner boundary (item 337d, unit U1).
//!
//! The host channel (zygos_set_host_exception) used to carry only a
//! message string: invokeInner answered error.UncaughtException with
//! no exception object in the store, so the first guest call site
//! turned it into error.ValidationError (the propagation handler in
//! eh.zig requires store.active_exception) and no catch clause -- not
//! even catch_all -- ever saw a host exception. These tests drive a
//! guest whose try_table wraps a call to an imported host function
//! that raises through the real public channel, and pin:
//!   - the named catch for a guest tag does NOT fire for the host
//!     exception; catch_all does, and execution continues (222);
//!   - the same guest shape with a guest-born throw of tag 0 delivers
//!     the payload through the named catch (42): the calibration that
//!     the clause routing is the repo's own, independent of U1;
//!   - with no host exception pending, nothing is caught (7);
//!   - uncaught, the invoke surfaces error.UncaughtException and the
//!     store holds the materialized object: the reserved host tag
//!     (maxInt(u32), an address no module tag can own) and the empty
//!     payload the channel's message-only form derives;
//!   - the message stays readable through zygos_get_host_exception
//!     after the invoke -- the embedder contract tests/ffi_test.c
//!     already relies on -- and the delivery is exactly-once: a
//!     guest that caught the exception and calls a benign host
//!     function next does not raise it a second time.

const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const Value = types.Value;

// The reserved tag address of a materialized host exception, as
// defined next to ExceptionInstance in src/vm/types.zig: tag
// addresses are dense indices into Store.tags, so the largest u32
// can never name a module tag.
const HOST_TAG_ADDR: u32 = std.math.maxInt(u32);

var host_raises: bool = false;

fn boomHostFn(userdata: ?*anyopaque, host_alloc: std.mem.Allocator, store: *zygos.Store, args: []const Value, results: []Value) zygos.errors.WasmError!void {
    _ = userdata;
    _ = host_alloc;
    _ = args;
    _ = results;
    if (host_raises) {
        zygos.ffi.zygos_set_host_exception(store, "host boom 42");
    }
}

fn silentHostFn(userdata: ?*anyopaque, host_alloc: std.mem.Allocator, store: *zygos.Store, args: []const Value, results: []Value) zygos.errors.WasmError!void {
    _ = userdata;
    _ = host_alloc;
    _ = store;
    _ = args;
    _ = results;
}

fn w3cBoomFn(env: ?*anyopaque, args: ?*const zygos.wasm_c_api.wasm_val_vec_stub, results: ?*zygos.wasm_c_api.wasm_val_vec_stub) callconv(.c) ?*anyopaque {
    _ = args;
    _ = results;
    const store: *zygos.Store = @ptrCast(@alignCast(env.?));
    zygos.ffi.zygos_set_host_exception(store, "host boom w3c");
    return null;
}

// Guest shape shared by funcs 2 and 3 (see the per-test comments):
//   (block $outer (void)
//     (block $landing (result i32)
//       (try_table (catch 0 $landing) (catch_all $outer)
//         <inner>)
//       (i32.const 7))
//     (local.set 0)
//     (br $outer))
//   if local == 0: local = 222   (the catch_all landing)
//   local
// Catch-clause label indices follow the repo's own convention -- the
// validator (opcodes_core.zig) and the dispatcher (eh.zig) agree
// that clause label 0 names the block enclosing the try_table.
const code_call = [_]u8{
    0x02, 0x40, // block $outer (void)
    0x02, 0x7F, // block $landing (result i32)
    0x1F, 0x40, // try_table (void)
    0x02, //   two catch clauses
    0x00, 0x00, 0x00, //   catch tag 0 -> label 0 ($landing)
    0x02, 0x01, //   catch_all -> label 1 ($outer)
    0x10, 0x00, //   call 0 (imported host function)
    0x0B, // end try_table
    0x41, 0x07, // i32.const 7 (fallthrough: nothing was caught)
    0x0B, // end $landing
    0x21, 0x00, // local.set 0
    0x0C, 0x00, // br 0 (out of $outer)
    0x0B, // end $outer (catch_all lands here, local still 0)
    0x20, 0x00, // local.get 0
    0x45, // i32.eqz
    0x04, 0x40, // if (void)
    0x41, 0xDE, 0x01, // i32.const 222 (host exception caught)
    0x21, 0x00, // local.set 0
    0x0B, // end if
    0x20, 0x00, // local.get 0
    0x0B, // end func
};

const code_throw = [_]u8{
    0x02, 0x40, // block $outer (void)
    0x02, 0x7F, // block $landing (result i32)
    0x1F, 0x40, // try_table (void)
    0x02, //   two catch clauses
    0x00, 0x00, 0x00, //   catch tag 0 -> label 0 ($landing)
    0x02, 0x01, //   catch_all -> label 1 ($outer)
    0x41, 0x2A, //   i32.const 42
    0x08, 0x00, //   throw tag 0
    0x0B, // end try_table
    0x41, 0x07, // i32.const 7 (unreachable in this shape)
    0x0B, // end $landing
    0x21, 0x00, // local.set 0
    0x0C, 0x00, // br 0 (out of $outer)
    0x0B, // end $outer
    0x20, 0x00, // local.get 0
    0x45, // i32.eqz
    0x04, 0x40, // if (void)
    0x41, 0xDE, 0x01, // i32.const 222
    0x21, 0x00, // local.set 0
    0x0B, // end if
    0x20, 0x00, // local.get 0
    0x0B, // end func
};

const code_bare_call = [_]u8{
    0x10, 0x00, // call 0 (imported host function)
    0x0B, // end func
};

// Func 5: the code_call shape, plus a call to the benign imported
// function 1 AFTER the catch has been resolved. If the delivery were
// not exactly-once, that second call would raise the same host
// exception again, outside any try_table, and the invoke would fail.
const code_call_then_calm = [_]u8{
    0x02, 0x40, // block $outer (void)
    0x02, 0x7F, // block $landing (result i32)
    0x1F, 0x40, // try_table (void)
    0x02, //   two catch clauses
    0x00, 0x00, 0x00, //   catch tag 0 -> label 0 ($landing)
    0x02, 0x01, //   catch_all -> label 1 ($outer)
    0x10, 0x00, //   call 0 (imported host function)
    0x0B, // end try_table
    0x41, 0x07, // i32.const 7 (fallthrough: nothing was caught)
    0x0B, // end $landing
    0x21, 0x00, // local.set 0
    0x0C, 0x00, // br 0 (out of $outer)
    0x0B, // end $outer (catch_all lands here, local still 0)
    0x20, 0x00, // local.get 0
    0x45, // i32.eqz
    0x04, 0x40, // if (void)
    0x41, 0xDE, 0x01, // i32.const 222 (host exception caught)
    0x21, 0x00, // local.set 0
    0x0B, // end if
    0x10, 0x01, // call 1 (benign host function, no try_table around it)
    0x20, 0x00, // local.get 0
    0x0B, // end func
};

// Module fixture: func 0 is the imported raising host function and
// func 1 the imported benign one; func 2 is code_call, func 3 is
// code_throw, func 4 is code_bare_call, func 5 is
// code_call_then_calm. Tag 0 has one i32 parameter.
const Fixture = struct {
    tag_params: [1]types.ValType = .{.i32},
    i32_results: [1]types.ValType = .{.i32},
    types_list: [3]types.CompositeType = undefined,
    functions: [4]u32 = .{ 2, 2, 1, 2 },
    tags: [1]zygos.module.Tag = .{
        .{ .type = .{ .attribute = 0, .type_idx = 0 } },
    },
    imports: [2]zygos.module.Import = .{
        .{ .module = "env", .name = "boom", .desc = .{ .func = 1 } },
        .{ .module = "env", .name = "calm", .desc = .{ .func = 1 } },
    },
    locals_one_i32: [1]zygos.module.Locals = .{
        .{ .count = 1, .type = .i32 },
    },
    locals_none: [0]zygos.module.Locals = .{},
    codes: [4]zygos.module.FuncBody = undefined,
    mod: zygos.Module = undefined,
    linker: vm.Linker = undefined,
    instance: *vm.Instance = undefined,

    fn init(fx: *Fixture, allocator: std.mem.Allocator, store: *zygos.Store, boom_addr: u32, calm_addr: u32) !void {
        fx.types_list = .{
            .{ .def = .{ .func = .{ .params = &fx.tag_params, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 0: tag type (i32) -> ()
            .{ .def = .{ .func = .{ .params = &.{}, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 1: () -> ()
            .{ .def = .{ .func = .{ .params = &.{}, .results = &fx.i32_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 2: () -> (i32)
        };
        fx.codes = .{
            .{ .locals = &fx.locals_one_i32, .code = &code_call },
            .{ .locals = &fx.locals_one_i32, .code = &code_throw },
            .{ .locals = &fx.locals_none, .code = &code_bare_call },
            .{ .locals = &fx.locals_one_i32, .code = &code_call_then_calm },
        };
        fx.mod = .{
            .allocator = allocator,
            .types = &fx.types_list,
            .imports = &fx.imports,
            .functions = &fx.functions,
            .tables = &.{},
            .memories = &.{},
            .globals = &.{},
            .tags = &fx.tags,
            .exports = &.{},
            .start = null,
            .elements = &.{},
            .codes = &fx.codes,
            .datas = &.{},
        };
        var val = zygos.Validator.init(allocator, &fx.mod);
        try val.validate();
        fx.linker = vm.Linker.init(allocator);
        try fx.linker.define("env", "boom", .{ .func = boom_addr });
        try fx.linker.define("env", "calm", .{ .func = calm_addr });
        fx.instance = try vm.instantiate(allocator, store, &fx.mod, &fx.linker);
    }

    fn deinit(fx: *Fixture) void {
        fx.instance.deinit();
        fx.linker.deinit();
    }
};

fn expectChannelMessage(store: *zygos.Store, expected: []const u8) !void {
    var len: usize = 0;
    const ptr = zygos.ffi.zygos_get_host_exception(store, &len) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(expected, ptr[0..len]);
}

test "337d U1 - host exception is caught by guest catch_all, not by the named catch" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();
    // Runs before deinit: clears any channel message a failing leg
    // left pending, so teardown never frees it through the store.
    defer zygos.ffi.zygos_clear_host_exception(&store);

    const boom_addr = try vm.createHostFunction(allocator, &store, .{ .params = &.{}, .results = &.{} }, boomHostFn, null);
    const calm_addr = try vm.createHostFunction(allocator, &store, .{ .params = &.{}, .results = &.{} }, silentHostFn, null);

    var fx: Fixture = .{};
    try fx.init(allocator, &store, boom_addr, calm_addr);
    defer fx.deinit();

    // Control: no host exception pending -> nothing is caught.
    host_raises = false;
    {
        const results = try vm.invoke(allocator, &store, 2, &.{});
        defer allocator.free(results);
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expectEqual(@as(i32, 7), results[0].i32);
    }

    // Calibration: a guest-born throw of tag 0 delivers its payload
    // through the named catch of the same guest shape.
    {
        const results = try vm.invoke(allocator, &store, 3, &.{});
        defer allocator.free(results);
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expectEqual(@as(i32, 42), results[0].i32);
    }

    // The host exception: the named catch must not fire (the result
    // would be a payload value, not 222); catch_all fires instead
    // and execution continues after the try_table.
    host_raises = true;
    defer host_raises = false;
    {
        const results = try vm.invoke(allocator, &store, 2, &.{});
        defer allocator.free(results);
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expectEqual(@as(i32, 222), results[0].i32);
    }

    // The delivery left no active exception, and the message stays
    // readable for the embedder.
    try std.testing.expect(store.active_exception == null);
    try expectChannelMessage(&store, "host boom 42");
}

test "337d U1 - uncaught host exception surfaces with the materialized object in the store" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();
    // Runs before deinit: clears any channel message a failing leg
    // left pending, so teardown never frees it through the store.
    defer zygos.ffi.zygos_clear_host_exception(&store);

    const boom_addr = try vm.createHostFunction(allocator, &store, .{ .params = &.{}, .results = &.{} }, boomHostFn, null);
    const calm_addr = try vm.createHostFunction(allocator, &store, .{ .params = &.{}, .results = &.{} }, silentHostFn, null);

    var fx: Fixture = .{};
    try fx.init(allocator, &store, boom_addr, calm_addr);
    defer fx.deinit();

    host_raises = true;
    defer host_raises = false;
    if (vm.invoke(allocator, &store, 4, &.{})) |values| {
        allocator.free(values);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.UncaughtException, err);
    }

    const exc = store.active_exception orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(HOST_TAG_ADDR, exc.tag_addr);
    try std.testing.expectEqual(@as(usize, 0), exc.values.len);
    try expectChannelMessage(&store, "host boom 42");
}

test "337d U1 - host exception from a w3c C host function is caught by guest catch_all" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();
    // Runs before deinit: clears any channel message a failing leg
    // left pending, so teardown never frees it through the store.
    defer zygos.ffi.zygos_clear_host_exception(&store);

    const boom_addr = try vm.createHostFunction(allocator, &store, .{ .params = &.{}, .results = &.{} }, silentHostFn, null);
    store.funcs.items[boom_addr].host.c_func = @ptrCast(&w3cBoomFn);
    store.funcs.items[boom_addr].host.c_func_is_w3c = true;
    store.funcs.items[boom_addr].host.c_func_env = @ptrCast(&store);
    const calm_addr = try vm.createHostFunction(allocator, &store, .{ .params = &.{}, .results = &.{} }, silentHostFn, null);

    var fx: Fixture = .{};
    try fx.init(allocator, &store, boom_addr, calm_addr);
    defer fx.deinit();

    const results = try vm.invoke(allocator, &store, 2, &.{});
    defer allocator.free(results);
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(@as(i32, 222), results[0].i32);
    try std.testing.expect(store.active_exception == null);
    try expectChannelMessage(&store, "host boom w3c");
}

test "337d U1 - a caught host exception does not raise again at the next host call" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();
    // Runs before deinit: clears any channel message a failing leg
    // left pending, so teardown never frees it through the store.
    defer zygos.ffi.zygos_clear_host_exception(&store);

    const boom_addr = try vm.createHostFunction(allocator, &store, .{ .params = &.{}, .results = &.{} }, boomHostFn, null);
    const calm_addr = try vm.createHostFunction(allocator, &store, .{ .params = &.{}, .results = &.{} }, silentHostFn, null);

    var fx: Fixture = .{};
    try fx.init(allocator, &store, boom_addr, calm_addr);
    defer fx.deinit();

    // Control: nothing pending -> the benign call after the block
    // is uneventful and the fallthrough marker survives.
    host_raises = false;
    {
        const results = try vm.invoke(allocator, &store, 5, &.{});
        defer allocator.free(results);
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expectEqual(@as(i32, 7), results[0].i32);
    }

    // The host exception is caught (222); the benign host call that
    // follows, outside any try_table, must not raise it again.
    host_raises = true;
    defer host_raises = false;
    {
        const results = try vm.invoke(allocator, &store, 5, &.{});
        defer allocator.free(results);
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expectEqual(@as(i32, 222), results[0].i32);
    }
}
