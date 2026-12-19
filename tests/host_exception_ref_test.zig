//! host_exception_ref_test.zig -- E2E for the consumption of the
//! store exception object by the ref catch clauses (item 337d,
//! residue 7.3(a) of unit U2).
//!
//! The by-value clauses (catch 0x00, catch_all 0x02) consume the
//! object: they copy the payload onto the operand stack and clear
//! store.active_exception. The ref clauses (catch_ref 0x01,
//! catch_all_ref 0x03) push the same payload plus the exception
//! marker -- in this engine a sentinel anyref, not a handle to the
//! object (see isExceptionValue in the GC instructions module) --
//! so nothing the guest receives aliases the object, and the
//! boundary logic of invoke.zig is written against the invariant
//! that a clause which took the exception consumed it. These tests
//! pin that invariant for the ref clauses:
//!   - a host exception caught by the inner guest through
//!     catch_all_ref must not raise a second time at the enclosing
//!     host boundary (the ghost the by-value clauses already
//!     exclude, arriving through the ref door);
//!   - a guest exception caught through catch_ref leaves the store
//!     slot empty, like any other catch;
//!   - the ref shapes fall through clean when nothing is raised.

const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const Value = types.Value;
const WasmError = zygos.errors.WasmError;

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

const NestedCtl = struct {
    inner_addr: u32 = 0,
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
        return err;
    };
    defer host_alloc.free(res);
    if (res.len == 1) ctl.last_result = res[0].i32;
}

// Guest A shape (from U2): try_table with a named catch for tag 0
// and a catch_all around a call to the imported function; the
// fallthrough marks 7, the named catch delivers its payload, the
// catch_all landing marks 222.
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

const code_bare_call = [_]u8{
    0x10, 0x00, // call 0 (imported host function)
    0x0B, // end func
};

// Guest B shape with catch_all_ref: the try_table carries a named
// catch for tag 0 (label 1, $landing) and a catch_all_ref to a
// block whose only result is the exception reference (label 0,
// $refblk). The landing discriminates on the reference itself: a
// null reference is the fallthrough filler (mark 7); the non-null
// sentinel is a caught exception (mark 0, which the shared tail
// turns into 222, exactly like the by-value catch_all shape).
const code_call_ref_all = [_]u8{
    0x02, 0x40, // block $outer (void)
    0x02, 0x7F, // block $landing (result i32)
    0x02, 0x69, // block $refblk (result exnref)
    0x1F, 0x40, // try_table (void)
    0x02, //   two catch clauses
    0x00, 0x00, 0x01, //   catch tag 0 -> label 1 ($landing)
    0x03, 0x00, //   catch_all_ref -> label 0 ($refblk)
    0x10, 0x00, //   call 0 (imported host function)
    0x0B, // end try_table
    0xD0, 0x69, // ref.null exn (fallthrough fills the $refblk result)
    0x0B, // end $refblk
    0xD1, // ref.is_null
    0x04, 0x7F, // if (result i32)
    0x41, 0x07, //   i32.const 7 (fallthrough: nothing was caught)
    0x05, // else
    0x41, 0x00, //   i32.const 0 (caught through catch_all_ref)
    0x0B, // end if
    0x0B, // end $landing
    0x21, 0x00, // local.set 0
    0x0C, 0x00, // br 0 (out of $outer)
    0x0B, // end $outer
    0x20, 0x00, // local.get 0
    0x45, // i32.eqz
    0x04, 0x40, // if (void)
    0x41, 0xDE, 0x01, // i32.const 222 (host exception caught)
    0x21, 0x00, // local.set 0
    0x0B, // end if
    0x20, 0x00, // local.get 0
    0x0B, // end func
};

// Guest shape with catch_ref on its own tag: the function throws
// tag 0 with payload 42 inside a try_table whose only clause is a
// catch_ref landing on a block typed (i32, exnref) -- the payload
// below the exception reference. The reference is dropped and the
// payload returned; the fallthrough (never taken here) would mark
// 7 with a null reference.
const code_throw_ref = [_]u8{
    0x02, 0x03, // block $pair (type 3: () -> (i32, exnref))
    0x1F, 0x40, // try_table (void)
    0x01, //   one catch clause
    0x01, 0x00, 0x00, //   catch_ref tag 0 -> label 0 ($pair)
    0x41, 0x2A, // i32.const 42
    0x08, 0x00, // throw tag 0
    0x0B, // end try_table
    0x41, 0x07, // i32.const 7 (fallthrough value)
    0xD0, 0x69, // ref.null exn (fallthrough reference)
    0x0B, // end $pair
    0x1A, // drop (the exception reference)
    0x0B, // end func
};

// One-import guest module. Type 0 is the tag type (i32) -> (),
// type 1 is () -> (), type 2 is () -> (i32), type 3 is
// () -> (i32, exnref) for the catch_ref landing block. Defined
// function 0 (module index 1) is the main shape with one i32
// local; the remaining defined functions take type 1.
const Guest = struct {
    tag_params: [1]types.ValType = .{.i32},
    i32_results: [1]types.ValType = .{.i32},
    pair_results: [2]types.ValType = .{ .i32, .anyref },
    pair_metas: [2]types.RefMeta = .{ .{}, .{ .nullable = true, .kind = .abs_exn } },
    types_list: [4]types.CompositeType = undefined,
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
            .{ .def = .{ .func = .{ .params = &.{}, .results = &g.pair_results, .result_metas = &g.pair_metas } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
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

test "EH-REF - a host exception caught through catch_all_ref does not raise again at the outer host" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();
    defer zygos.ffi.zygos_clear_host_exception(&store);

    const boom_addr = try vm.createHostFunction(allocator, &store, .{ .params = &.{}, .results = &.{} }, boomHostFn, null);
    var b: Guest = .{};
    try b.init(allocator, &store, "env2", "boom2", 1, boom_addr, &.{&code_call_ref_all});
    defer b.deinit();

    var ctl: NestedCtl = .{ .inner_addr = b.addr(1) };
    const h1 = try vm.createHostFunction(allocator, &store, .{ .params = &.{}, .results = &.{} }, nestedHostFn, @ptrCast(&ctl));
    var a: Guest = .{};
    try a.init(allocator, &store, "env", "boom", 1, h1, &.{ &code_call, &code_bare_call });
    defer a.deinit();

    host_raises = true;
    defer host_raises = false;
    // B catches the host exception itself through catch_all_ref
    // (its marker 222 reaches the outer host as a normal result);
    // guest A must see an uneventful host call -- the fallthrough
    // marker 7, not a second delivery of the same exception.
    try invokeExpectI32(allocator, &store, a.addr(1), 7);
    try std.testing.expectEqual(@as(?i32, 222), ctl.last_result);
    try std.testing.expectEqual(@as(?WasmError, null), ctl.last_error);
    try std.testing.expect(store.active_exception == null);
    try expectChannelMessage(&store, "host boom 42");
}

test "EH-REF - catch_ref of a guest exception consumes the store object" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();
    defer zygos.ffi.zygos_clear_host_exception(&store);

    const boom_addr = try vm.createHostFunction(allocator, &store, .{ .params = &.{}, .results = &.{} }, boomHostFn, null);
    var g: Guest = .{};
    try g.init(allocator, &store, "env2", "boom2", 1, boom_addr, &.{&code_throw_ref});
    defer g.deinit();

    // The payload comes back through the catch_ref landing (42),
    // and the caught object is consumed: the store slot is empty
    // afterwards, as with every by-value catch.
    try invokeExpectI32(allocator, &store, g.addr(1), 42);
    try std.testing.expect(store.active_exception == null);
}

test "EH-REF - the catch_all_ref shape falls through clean when nothing is raised" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();
    defer zygos.ffi.zygos_clear_host_exception(&store);

    const boom_addr = try vm.createHostFunction(allocator, &store, .{ .params = &.{}, .results = &.{} }, boomHostFn, null);
    var b: Guest = .{};
    try b.init(allocator, &store, "env2", "boom2", 1, boom_addr, &.{&code_call_ref_all});
    defer b.deinit();

    host_raises = false;
    try invokeExpectI32(allocator, &store, b.addr(1), 7);
    try std.testing.expect(store.active_exception == null);
}
