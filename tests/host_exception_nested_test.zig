//! host_exception_nested_test.zig -- E2E for the identity of host
//! exceptions across nested invokes and the C flavors (item 337d,
//! unit U2).
//!
//! U1 materialized the host exception at the boundary of the invoke
//! whose host call set the message. Nesting breaks the naive form
//! of that delivery in both directions, and these tests pin the
//! corrected semantics end to end (guest A -> host -> guest B ->
//! host):
//!   - an exception set by the inner host and caught by the inner
//!     guest was delivered already: it must not raise a second time
//!     at the enclosing host boundary (the generation watermark in
//!     invoke.zig), for the Zig, w3c, FFI and plain C flavors of
//!     the enclosing host alike;
//!   - an exception nobody caught inside is still in flight at the
//!     enclosing boundary and crosses it with its identity -- the
//!     materialized object, untouched -- including across flavors
//!     whose call channel cannot carry an error (FFI, plain C) and
//!     across a host that swallowed the inner error return;
//!   - a guest-born exception crossing a w3c host comes back as
//!     error.UncaughtException with its object, not rebaptized as
//!     error.UnreachableInstruction by the trap pointer;
//!   - a host function that returns an error while its own host
//!     message is pending keeps the error (U1 section 7.3(b)): the
//!     message stays readable and never raises afterwards.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const Value = types.Value;
const WasmError = zygos.errors.WasmError;

const HOST_TAG_ADDR: u32 = std.math.maxInt(u32);
const one_i32: [1]types.ValType = .{.i32};

var host_raises: bool = false;

fn boomHostFn(userdata: ?*anyopaque, host_alloc: std.mem.Allocator, store: *zygos.Store, args: []const Value, results: []Value) WasmError!void {
    _ = userdata;
    _ = host_alloc;
    _ = args;
    _ = results;
    if (host_raises) {
        zygos.ffi.zygos_set_host_exception(store, "host boom 42");
    }
}

fn silentHostFn(userdata: ?*anyopaque, host_alloc: std.mem.Allocator, store: *zygos.Store, args: []const Value, results: []Value) WasmError!void {
    _ = userdata;
    _ = host_alloc;
    _ = store;
    _ = args;
    _ = results;
}

var err_raises: bool = false;

fn errHostFn(userdata: ?*anyopaque, host_alloc: std.mem.Allocator, store: *zygos.Store, args: []const Value, results: []Value) WasmError!void {
    _ = userdata;
    _ = host_alloc;
    _ = args;
    _ = results;
    if (err_raises) {
        zygos.ffi.zygos_set_host_exception(store, "host boom err");
        return error.DivisionByZero;
    }
}

// Control block shared by the nested host functions: which inner
// guest function to invoke, whether a Zig host swallows the inner
// error return, and what the inner invoke produced.
const NestedCtl = struct {
    inner_addr: u32 = 0,
    swallow: bool = false,
    last_error: ?WasmError = null,
    last_result: ?i32 = null,
};

fn nestedHostFn(userdata: ?*anyopaque, host_alloc: std.mem.Allocator, store: *zygos.Store, args: []const Value, results: []Value) WasmError!void {
    _ = args;
    _ = results;
    const ctl: *NestedCtl = @ptrCast(@alignCast(userdata.?));
    ctl.last_error = null;
    ctl.last_result = null;
    const res = vm.invoke(host_alloc, store, ctl.inner_addr, &.{}) catch |err| {
        ctl.last_error = err;
        if (ctl.swallow) return;
        return err;
    };
    defer host_alloc.free(res);
    if (res.len == 1) ctl.last_result = res[0].i32;
}

const W3cCtl = struct {
    store: *zygos.Store,
    nested: NestedCtl,
};

var dummy_trap: u8 = 0;

// A w3c callback that calls back into the inner guest the way a C
// embedder would: the nested call's failure comes back as a trap
// pointer, success as null.
fn w3cNestedFn(env: ?*anyopaque, args: ?*const zygos.wasm_c_api.wasm_val_vec_stub, results: ?*zygos.wasm_c_api.wasm_val_vec_stub) callconv(.c) ?*anyopaque {
    _ = args;
    _ = results;
    const w: *W3cCtl = @ptrCast(@alignCast(env.?));
    w.nested.last_error = null;
    w.nested.last_result = null;
    const res = vm.invoke(std.testing.allocator, w.store, w.nested.inner_addr, &.{}) catch |err| {
        w.nested.last_error = err;
        return @ptrCast(&dummy_trap);
    };
    defer std.testing.allocator.free(res);
    if (res.len == 1) w.nested.last_result = res[0].i32;
    return null;
}

// State for the two C flavors that take no userdata: the FFI
// callback receives the store but the plain C callback receives
// nothing at all, so both reach the inner guest through these.
var c_store: ?*zygos.Store = null;
var c_instance: ?*vm.Instance = null;
var c_func_idx: u32 = 0;
var c_last_rc: i32 = -99;
var c_last_result: ?i32 = null;

fn callInnerFromC() i32 {
    var resbuf: [1]zygos.ffi.zygos_value_ffi = undefined;
    var out_len: usize = 0;
    const rc = zygos.ffi.zygos_invoke(c_store, c_instance, c_func_idx, null, 0, &resbuf, 1, &out_len);
    c_last_rc = rc;
    c_last_result = if (rc == 0 and out_len == 1 and resbuf[0].kind == 0) resbuf[0].val.i32 else null;
    return rc;
}

fn ffiNestedFn(store: *vm.Store, args: [*]const zygos.ffi.zygos_value_ffi, results: [*]zygos.ffi.zygos_value_ffi) callconv(.c) void {
    _ = store;
    _ = args;
    _ = results;
    _ = callInnerFromC();
}

fn plainNestedFn() callconv(.c) i32 {
    if (callInnerFromC() != 0) return -1;
    return c_last_result orelse 0;
}

// Guest shapes. code_call is the U1 shape: try_table with a named
// catch for tag 0 and a catch_all around a call to the imported
// function; the fallthrough marks 7, the named catch delivers its
// payload, the catch_all landing marks 222.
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

// The plain C flavor's signature is () -> i32, so guest A reaches
// it through a wrapper function that drops the result; the
// try_table then calls the wrapper, keeping the U1 shape.
const code_call_wrap = [_]u8{
    0x02, 0x40, // block $outer (void)
    0x02, 0x7F, // block $landing (result i32)
    0x1F, 0x40, // try_table (void)
    0x02, //   two catch clauses
    0x00, 0x00, 0x00, //   catch tag 0 -> label 0 ($landing)
    0x02, 0x01, //   catch_all -> label 1 ($outer)
    0x10, 0x03, //   call 3 (the drop wrapper)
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

const code_wrap = [_]u8{
    0x10, 0x00, // call 0 (imported host function, () -> i32)
    0x1A, // drop (its result)
    0x0B, // end func
};

const code_bare_wrap = [_]u8{
    0x10, 0x03, // call 3 (the drop wrapper)
    0x0B, // end func
};

const code_bare_call = [_]u8{
    0x10, 0x00, // call 0 (imported host function)
    0x0B, // end func
};

const code_throw_bare = [_]u8{
    0x41, 0x2A, // i32.const 42
    0x08, 0x00, // throw tag 0
    0x0B, // end func
};

// One-import guest module. Type 0 is the tag type (i32) -> (),
// type 1 is () -> (), type 2 is () -> (i32). Defined function 0
// (module index 1) is the try_table shape with one i32 local; the
// remaining defined functions take type 1 and no locals.
const Guest = struct {
    tag_params: [1]types.ValType = .{.i32},
    i32_results: [1]types.ValType = .{.i32},
    types_list: [3]types.CompositeType = undefined,
    tags: [1]zygos.module.Tag = .{
        .{ .type = .{ .attribute = 0, .type_idx = 0 } },
    },
    imports_buf: [1]zygos.module.Import = undefined,
    locals_one: [1]zygos.module.Locals = .{
        .{ .count = 1, .type = .i32 },
    },
    locals_none: [0]zygos.module.Locals = .{},
    funcs_buf: [3]u32 = undefined,
    codes_buf: [3]zygos.module.FuncBody = undefined,
    mod: zygos.Module = undefined,
    linker: vm.Linker = undefined,
    instance: *vm.Instance = undefined,

    fn init(
        g: *Guest,
        allocator: std.mem.Allocator,
        store: *zygos.Store,
        imp_module: []const u8,
        imp_name: []const u8,
        imp_type: u32,
        imp_addr: u32,
        bodies: []const []const u8,
    ) !void {
        g.types_list = .{
            .{ .def = .{ .func = .{ .params = &g.tag_params, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
            .{ .def = .{ .func = .{ .params = &.{}, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
            .{ .def = .{ .func = .{ .params = &.{}, .results = &g.i32_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        };
        g.imports_buf = .{
            .{ .module = imp_module, .name = imp_name, .desc = .{ .func = imp_type } },
        };
        for (bodies, 0..) |code, i| {
            const is_main = i == 0;
            g.funcs_buf[i] = if (is_main) 2 else 1;
            g.codes_buf[i] = .{
                .locals = if (is_main) &g.locals_one else &g.locals_none,
                .code = code,
            };
        }
        g.mod = .{
            .allocator = allocator,
            .types = &g.types_list,
            .imports = &g.imports_buf,
            .functions = g.funcs_buf[0..bodies.len],
            .tables = &.{},
            .memories = &.{},
            .globals = &.{},
            .tags = &g.tags,
            .exports = &.{},
            .start = null,
            .elements = &.{},
            .codes = g.codes_buf[0..bodies.len],
            .datas = &.{},
        };
        var val = zygos.Validator.init(allocator, &g.mod);
        try val.validate();
        g.linker = vm.Linker.init(allocator);
        try g.linker.define(imp_module, imp_name, .{ .func = imp_addr });
        g.instance = try vm.instantiate(allocator, store, &g.mod, &g.linker);
    }

    fn deinit(g: *Guest) void {
        g.instance.deinit();
        g.linker.deinit();
    }

    fn addr(g: *const Guest, module_idx: u32) u32 {
        return g.instance.func_addrs[module_idx];
    }
};

// Inner guest B: index 1 wraps the inner host call in a try_table,
// index 2 calls it bare, index 3 throws B's own tag 0 bare.
fn initGuestB(g: *Guest, allocator: std.mem.Allocator, store: *zygos.Store, boom_addr: u32) !void {
    try g.init(allocator, store, "env2", "boom2", 1, boom_addr, &.{ &code_call, &code_bare_call, &code_throw_bare });
}

// Outer guest A: index 1 wraps the outer host call in a try_table,
// index 2 calls it bare. drop selects the shape for an imported
// () -> i32 host function.
fn initGuestA(g: *Guest, allocator: std.mem.Allocator, store: *zygos.Store, h1_addr: u32, drop: bool) !void {
    if (drop) {
        try g.init(allocator, store, "env", "boom", 2, h1_addr, &.{ &code_call_wrap, &code_bare_wrap, &code_wrap });
    } else {
        try g.init(allocator, store, "env", "boom", 1, h1_addr, &.{ &code_call, &code_bare_call });
    }
}

fn expectChannelMessage(store: *zygos.Store, expected: []const u8) !void {
    var len: usize = 0;
    const ptr = zygos.ffi.zygos_get_host_exception(store, &len) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(expected, ptr[0..len]);
}

fn invokeExpectI32(allocator: std.mem.Allocator, store: *zygos.Store, func_addr: u32, expected: i32) !void {
    const results = try vm.invoke(allocator, store, func_addr, &.{});
    defer allocator.free(results);
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(expected, results[0].i32);
}

// Per-test scaffold: a fresh store with the raising inner host
// function registered and guest B instantiated on it.
const Scaffold = struct {
    store: zygos.Store,
    b: Guest = .{},
    boom_addr: u32 = 0,

    fn init(s: *Scaffold, allocator: std.mem.Allocator) !void {
        s.store = vm.Store.init(allocator);
        s.boom_addr = try vm.createHostFunction(allocator, &s.store, .{ .params = &.{}, .results = &.{} }, boomHostFn, null);
        try initGuestB(&s.b, allocator, &s.store, s.boom_addr);
    }

    fn deinit(s: *Scaffold) void {
        s.b.deinit();
        s.store.deinit();
    }
};

test "337d U2 - Zig host: an exception caught by the inner guest does not raise again at the outer host" {
    const allocator = std.testing.allocator;
    var sc: Scaffold = .{ .store = undefined };
    try sc.init(allocator);
    defer sc.deinit();
    defer zygos.ffi.zygos_clear_host_exception(&sc.store);

    var ctl: NestedCtl = .{ .inner_addr = sc.b.addr(1) };
    const h1 = try vm.createHostFunction(allocator, &sc.store, .{ .params = &.{}, .results = &.{} }, nestedHostFn, @ptrCast(&ctl));
    var a: Guest = .{};
    try initGuestA(&a, allocator, &sc.store, h1, false);
    defer a.deinit();

    host_raises = true;
    defer host_raises = false;
    // B catches the host exception itself (its marker 222 reaches
    // the outer host as a normal result); guest A must see an
    // uneventful host call -- the fallthrough marker 7, not a
    // second delivery of the same exception.
    try invokeExpectI32(allocator, &sc.store, a.addr(1), 7);
    try std.testing.expectEqual(@as(?i32, 222), ctl.last_result);
    try std.testing.expectEqual(@as(?WasmError, null), ctl.last_error);
    try std.testing.expect(sc.store.active_exception == null);
    try expectChannelMessage(&sc.store, "host boom 42");
}

test "337d U2 - Zig host: an uncaught inner exception crosses a propagating host and is caught by the outer guest" {
    const allocator = std.testing.allocator;
    var sc: Scaffold = .{ .store = undefined };
    try sc.init(allocator);
    defer sc.deinit();
    defer zygos.ffi.zygos_clear_host_exception(&sc.store);

    var ctl: NestedCtl = .{ .inner_addr = sc.b.addr(2) };
    const h1 = try vm.createHostFunction(allocator, &sc.store, .{ .params = &.{}, .results = &.{} }, nestedHostFn, @ptrCast(&ctl));
    var a: Guest = .{};
    try initGuestA(&a, allocator, &sc.store, h1, false);
    defer a.deinit();

    host_raises = true;
    defer host_raises = false;
    try invokeExpectI32(allocator, &sc.store, a.addr(1), 222);
    try std.testing.expectEqual(@as(?WasmError, error.UncaughtException), ctl.last_error);
    try std.testing.expect(sc.store.active_exception == null);
    try expectChannelMessage(&sc.store, "host boom 42");
}

test "337d U2 - Zig host: an uncaught inner exception reaches the top with the materialized object" {
    const allocator = std.testing.allocator;
    var sc: Scaffold = .{ .store = undefined };
    try sc.init(allocator);
    defer sc.deinit();
    defer zygos.ffi.zygos_clear_host_exception(&sc.store);

    var ctl: NestedCtl = .{ .inner_addr = sc.b.addr(2) };
    const h1 = try vm.createHostFunction(allocator, &sc.store, .{ .params = &.{}, .results = &.{} }, nestedHostFn, @ptrCast(&ctl));
    var a: Guest = .{};
    try initGuestA(&a, allocator, &sc.store, h1, false);
    defer a.deinit();

    host_raises = true;
    defer host_raises = false;
    if (vm.invoke(allocator, &sc.store, a.addr(2), &.{})) |values| {
        allocator.free(values);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.UncaughtException, err);
    }
    const exc = sc.store.active_exception orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(HOST_TAG_ADDR, exc.tag_addr);
    try std.testing.expectEqual(@as(usize, 0), exc.values.len);
}

test "337d U2 - Zig host: an exception still in flight crosses a host that swallowed the inner error" {
    const allocator = std.testing.allocator;
    var sc: Scaffold = .{ .store = undefined };
    try sc.init(allocator);
    defer sc.deinit();
    defer zygos.ffi.zygos_clear_host_exception(&sc.store);

    var ctl: NestedCtl = .{ .inner_addr = sc.b.addr(2), .swallow = true };
    const h1 = try vm.createHostFunction(allocator, &sc.store, .{ .params = &.{}, .results = &.{} }, nestedHostFn, @ptrCast(&ctl));
    var a: Guest = .{};
    try initGuestA(&a, allocator, &sc.store, h1, false);
    defer a.deinit();

    host_raises = true;
    defer host_raises = false;
    // The outer host saw the inner error and chose to return
    // normally, but no clause anywhere took the exception: it is
    // still the store's active object, so the outer guest's
    // catch_all still gets it.
    try invokeExpectI32(allocator, &sc.store, a.addr(1), 222);
    try std.testing.expectEqual(@as(?WasmError, error.UncaughtException), ctl.last_error);
    try std.testing.expect(sc.store.active_exception == null);
}

test "337d U2 - w3c host: an exception caught by the inner guest does not raise again at the w3c boundary" {
    const allocator = std.testing.allocator;
    var sc: Scaffold = .{ .store = undefined };
    try sc.init(allocator);
    defer sc.deinit();
    defer zygos.ffi.zygos_clear_host_exception(&sc.store);

    var w3c: W3cCtl = .{ .store = &sc.store, .nested = .{ .inner_addr = sc.b.addr(1) } };
    const h1 = try vm.createHostFunction(allocator, &sc.store, .{ .params = &.{}, .results = &.{} }, silentHostFn, null);
    sc.store.funcs.items[h1].host.c_func = @ptrCast(&w3cNestedFn);
    sc.store.funcs.items[h1].host.c_func_is_w3c = true;
    sc.store.funcs.items[h1].host.c_func_env = @ptrCast(&w3c);
    var a: Guest = .{};
    try initGuestA(&a, allocator, &sc.store, h1, false);
    defer a.deinit();

    host_raises = true;
    defer host_raises = false;
    try invokeExpectI32(allocator, &sc.store, a.addr(1), 7);
    try std.testing.expectEqual(@as(?i32, 222), w3c.nested.last_result);
    try std.testing.expect(sc.store.active_exception == null);
    try expectChannelMessage(&sc.store, "host boom 42");
}

test "337d U2 - w3c host: a guest exception crossing keeps its identity instead of becoming a trap" {
    const allocator = std.testing.allocator;
    var sc: Scaffold = .{ .store = undefined };
    try sc.init(allocator);
    defer sc.deinit();
    defer zygos.ffi.zygos_clear_host_exception(&sc.store);

    var w3c: W3cCtl = .{ .store = &sc.store, .nested = .{ .inner_addr = sc.b.addr(3) } };
    const h1 = try vm.createHostFunction(allocator, &sc.store, .{ .params = &.{}, .results = &.{} }, silentHostFn, null);
    sc.store.funcs.items[h1].host.c_func = @ptrCast(&w3cNestedFn);
    sc.store.funcs.items[h1].host.c_func_is_w3c = true;
    sc.store.funcs.items[h1].host.c_func_env = @ptrCast(&w3c);
    var a: Guest = .{};
    try initGuestA(&a, allocator, &sc.store, h1, false);
    defer a.deinit();

    // B throws its own tag 0 with payload 42 and nobody in B catches
    // it. The callback receives a trap; the boundary must hand the
    // outer guest the exception itself. A's named catch cannot take
    // it (tags are per-instance), so A's catch_all lands: 222.
    try invokeExpectI32(allocator, &sc.store, a.addr(1), 222);
    try std.testing.expectEqual(@as(?WasmError, error.UncaughtException), w3c.nested.last_error);

    // Uncaught at the top, the invoke surfaces the exception error
    // and the store holds B's object: B's tag address, payload 42.
    if (vm.invoke(allocator, &sc.store, a.addr(2), &.{})) |values| {
        allocator.free(values);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.UncaughtException, err);
    }
    const exc = sc.store.active_exception orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(sc.b.instance.tag_addrs[0], exc.tag_addr);
    try std.testing.expectEqual(@as(usize, 1), exc.values.len);
    try std.testing.expectEqual(@as(i32, 42), exc.values[0].i32);
}

test "337d U2 - w3c host: an uncaught inner host exception crosses the w3c boundary as an exception" {
    const allocator = std.testing.allocator;
    var sc: Scaffold = .{ .store = undefined };
    try sc.init(allocator);
    defer sc.deinit();
    defer zygos.ffi.zygos_clear_host_exception(&sc.store);

    var w3c: W3cCtl = .{ .store = &sc.store, .nested = .{ .inner_addr = sc.b.addr(2) } };
    const h1 = try vm.createHostFunction(allocator, &sc.store, .{ .params = &.{}, .results = &.{} }, silentHostFn, null);
    sc.store.funcs.items[h1].host.c_func = @ptrCast(&w3cNestedFn);
    sc.store.funcs.items[h1].host.c_func_is_w3c = true;
    sc.store.funcs.items[h1].host.c_func_env = @ptrCast(&w3c);
    var a: Guest = .{};
    try initGuestA(&a, allocator, &sc.store, h1, false);
    defer a.deinit();

    host_raises = true;
    defer host_raises = false;
    try invokeExpectI32(allocator, &sc.store, a.addr(1), 222);
    try std.testing.expectEqual(@as(?WasmError, error.UncaughtException), w3c.nested.last_error);
    try std.testing.expect(sc.store.active_exception == null);
}

test "337d U2 - FFI host: an exception caught by the inner guest does not raise again at the FFI boundary" {
    const allocator = std.testing.allocator;
    var sc: Scaffold = .{ .store = undefined };
    try sc.init(allocator);
    defer sc.deinit();
    defer zygos.ffi.zygos_clear_host_exception(&sc.store);

    c_store = &sc.store;
    c_instance = sc.b.instance;
    c_func_idx = 1;
    c_last_rc = -99;
    c_last_result = null;
    const h1 = try vm.createHostFunction(allocator, &sc.store, .{ .params = &.{}, .results = &.{} }, silentHostFn, null);
    sc.store.funcs.items[h1].host.c_func = @ptrCast(&ffiNestedFn);
    sc.store.funcs.items[h1].host.c_func_is_ffi = true;
    var a: Guest = .{};
    try initGuestA(&a, allocator, &sc.store, h1, false);
    defer a.deinit();

    host_raises = true;
    defer host_raises = false;
    try invokeExpectI32(allocator, &sc.store, a.addr(1), 7);
    try std.testing.expectEqual(@as(i32, 0), c_last_rc);
    try std.testing.expectEqual(@as(?i32, 222), c_last_result);
    try std.testing.expect(sc.store.active_exception == null);
}

test "337d U2 - FFI host: an uncaught inner host exception crosses the FFI boundary" {
    const allocator = std.testing.allocator;
    var sc: Scaffold = .{ .store = undefined };
    try sc.init(allocator);
    defer sc.deinit();
    defer zygos.ffi.zygos_clear_host_exception(&sc.store);

    c_store = &sc.store;
    c_instance = sc.b.instance;
    c_func_idx = 2;
    c_last_rc = -99;
    c_last_result = null;
    const h1 = try vm.createHostFunction(allocator, &sc.store, .{ .params = &.{}, .results = &.{} }, silentHostFn, null);
    sc.store.funcs.items[h1].host.c_func = @ptrCast(&ffiNestedFn);
    sc.store.funcs.items[h1].host.c_func_is_ffi = true;
    var a: Guest = .{};
    try initGuestA(&a, allocator, &sc.store, h1, false);
    defer a.deinit();

    host_raises = true;
    defer host_raises = false;
    // The FFI callback can only learn the inner invoke failed (rc
    // 1) and returns void; the exception crosses its boundary
    // through the post-call path and A's catch_all takes it.
    try invokeExpectI32(allocator, &sc.store, a.addr(1), 222);
    try std.testing.expectEqual(@as(i32, 1), c_last_rc);
    try std.testing.expect(sc.store.active_exception == null);
}

test "337d U2 - plain C host: an exception caught by the inner guest does not raise again at the plain C boundary" {
    // The plain C flavor runs where the route has a trampoline
    // (x86_64, and aarch64 outside Windows): callPlainCFunc
    // (host_c_call.zig) returns error.UnsupportedHostSignature on
    // any other target, so there is no plain C boundary to cross.
    if (builtin.cpu.arch != .x86_64 and !(builtin.cpu.arch == .aarch64 and builtin.os.tag != .windows)) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var sc: Scaffold = .{ .store = undefined };
    try sc.init(allocator);
    defer sc.deinit();
    defer zygos.ffi.zygos_clear_host_exception(&sc.store);

    c_store = &sc.store;
    c_instance = sc.b.instance;
    c_func_idx = 1;
    c_last_rc = -99;
    c_last_result = null;
    const h1 = try vm.createHostFunction(allocator, &sc.store, .{ .params = &.{}, .results = &one_i32 }, silentHostFn, null);
    sc.store.funcs.items[h1].host.c_func = @ptrCast(&plainNestedFn);
    var a: Guest = .{};
    try initGuestA(&a, allocator, &sc.store, h1, true);
    defer a.deinit();

    host_raises = true;
    defer host_raises = false;
    try invokeExpectI32(allocator, &sc.store, a.addr(1), 7);
    try std.testing.expectEqual(@as(i32, 0), c_last_rc);
    try std.testing.expectEqual(@as(?i32, 222), c_last_result);
    try std.testing.expect(sc.store.active_exception == null);
}

test "337d U2 - plain C host: an uncaught inner host exception crosses the plain C boundary" {
    // The plain C flavor runs where the route has a trampoline
    // (x86_64, and aarch64 outside Windows): callPlainCFunc
    // (host_c_call.zig) returns error.UnsupportedHostSignature on
    // any other target, so there is no plain C boundary to cross.
    if (builtin.cpu.arch != .x86_64 and !(builtin.cpu.arch == .aarch64 and builtin.os.tag != .windows)) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var sc: Scaffold = .{ .store = undefined };
    try sc.init(allocator);
    defer sc.deinit();
    defer zygos.ffi.zygos_clear_host_exception(&sc.store);

    c_store = &sc.store;
    c_instance = sc.b.instance;
    c_func_idx = 2;
    c_last_rc = -99;
    c_last_result = null;
    const h1 = try vm.createHostFunction(allocator, &sc.store, .{ .params = &.{}, .results = &one_i32 }, silentHostFn, null);
    sc.store.funcs.items[h1].host.c_func = @ptrCast(&plainNestedFn);
    var a: Guest = .{};
    try initGuestA(&a, allocator, &sc.store, h1, true);
    defer a.deinit();

    host_raises = true;
    defer host_raises = false;
    try invokeExpectI32(allocator, &sc.store, a.addr(1), 222);
    try std.testing.expectEqual(@as(i32, 1), c_last_rc);
    try std.testing.expect(sc.store.active_exception == null);
}

test "337d U2 - a host function error wins over its own pending host message" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();
    defer zygos.ffi.zygos_clear_host_exception(&store);

    const h1 = try vm.createHostFunction(allocator, &store, .{ .params = &.{}, .results = &.{} }, errHostFn, null);
    var a: Guest = .{};
    try initGuestA(&a, allocator, &store, h1, false);
    defer a.deinit();

    // The host function sets a host message and returns an error in
    // the same call: the error is the outcome, no exception object
    // is materialized, and the message stays readable.
    err_raises = true;
    if (vm.invoke(allocator, &store, a.addr(2), &.{})) |values| {
        allocator.free(values);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.DivisionByZero, err);
    }
    try std.testing.expect(store.active_exception == null);
    try expectChannelMessage(&store, "host boom err");

    // The pending message is anchored to the call that set it: a
    // later, uneventful host call does not raise it.
    err_raises = false;
    try invokeExpectI32(allocator, &store, a.addr(1), 7);
    try std.testing.expect(store.active_exception == null);
}
