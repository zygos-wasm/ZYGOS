//! host_exception_jit_test.zig -- E2E for the crossing of a JIT
//! frame by an exception that carries a store object (item 337d,
//! unit U3).
//!
//! U1 materialized host exceptions into exception objects at the
//! invoke boundary and U2 kept their identity through nested
//! interpreter invokes, but a compiled caller flattened every error
//! coming back from a call into a trap: the dispatcher bridge
//! (invokeStoreFuncFromJit) turned error.UncaughtException into a
//! longjmp whose landing renamed it error.MemoryOutOfBounds, so no
//! catch clause of a compiled function ever ran for an exception
//! born outside the JIT, and an uncaught one lost its name and its
//! object. These tests drive compiled callers (dispatcher invoke,
//! optimizing tier, code pointer swap asserted) whose try wraps a
//! call to an imported function that raises, and pin:
//!   - a host exception (U1 channel) lands in the compiled frame:
//!     the named catch for a guest tag does NOT fire (the host tag
//!     address names no module tag), catch_all does, execution
//!     continues (222), and the store holds no active exception
//!     afterwards -- the catch consumed the object;
//!   - a guest exception thrown by an interpreted callee crosses
//!     the compiled frame into the NAMED catch with its payload
//!     intact (42 delivered, 1042 with the handler's marker);
//!   - with a named catch for a different tag and no catch_all,
//!     the exception escapes the compiled frame still named
//!     error.UncaughtException, with its object live in the store
//!     (tag address and payload readable);
//!   - uncaught out of a compiled frame with no try at all, a host
//!     exception surfaces as error.UncaughtException with the
//!     materialized object in the store, never renamed to a trap;
//!   - a real trap (integer division by zero) inside the same
//!     compiled try shape is NOT caught as an exception: the trap
//!     error itself surfaces. With no exception pending, the trap
//!     path is the one the engine always had.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const Value = types.Value;

const disp_jit = zygos.jit.impl;

// The reserved tag address of a materialized host exception, as
// defined next to ExceptionInstance in src/vm/types.zig.
const HOST_TAG_ADDR: u32 = std.math.maxInt(u32);

var host_raises: bool = false;

fn boomHostFn(userdata: ?*anyopaque, host_alloc: std.mem.Allocator, store: *zygos.Store, args: []const Value, results: []Value) zygos.errors.WasmError!void {
    _ = userdata;
    _ = host_alloc;
    _ = args;
    _ = results;
    if (host_raises) {
        zygos.ffi.zygos_set_host_exception(store, "host boom jit");
    }
}

fn silentHostFn(userdata: ?*anyopaque, host_alloc: std.mem.Allocator, store: *zygos.Store, args: []const Value, results: []Value) zygos.errors.WasmError!void {
    _ = userdata;
    _ = host_alloc;
    _ = store;
    _ = args;
    _ = results;
}

// ---------------------------------------------------------------------------
// Thrower module T: defines tag 0 ((i32) -> ()) and exports it as
// "e"; func 0 "thrower" throws tag 0 with payload 42, func 1
// "calm" returns normally. T is never compiled: its functions run
// on the interpreter, so the exception is born in an interpreted
// callee, as the study's scenario names.
// ---------------------------------------------------------------------------

const code_thrower = [_]u8{
    0x41, 0x2A, // i32.const 42
    0x08, 0x00, // throw tag 0
    0x0B, // end func
};

const code_calm = [_]u8{
    0x0B, // end func (returns normally)
};

const ThrowerFx = struct {
    tag_params: [1]types.ValType = .{.i32},
    types_list: [2]types.CompositeType = undefined,
    functions: [2]u32 = .{ 1, 1 },
    tags: [1]zygos.module.Tag = .{
        .{ .type = .{ .attribute = 0, .type_idx = 0 } },
    },
    exports: [3]zygos.module.Export = .{
        .{ .name = "e", .desc = .{ .tag = 0 } },
        .{ .name = "thrower", .desc = .{ .func = 0 } },
        .{ .name = "calm", .desc = .{ .func = 1 } },
    },
    codes: [2]zygos.module.FuncBody = undefined,
    mod: zygos.Module = undefined,
    instance: *vm.Instance = undefined,

    fn init(fx: *ThrowerFx, allocator: std.mem.Allocator, store: *zygos.Store) !void {
        fx.types_list = .{
            .{ .def = .{ .func = .{ .params = &fx.tag_params, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 0: tag type (i32) -> ()
            .{ .def = .{ .func = .{ .params = &.{}, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 1 }, // 1: () -> ()
        };
        fx.codes = .{
            .{ .locals = &.{}, .code = &code_thrower },
            .{ .locals = &.{}, .code = &code_calm },
        };
        fx.mod = .{
            .allocator = allocator,
            .types = &fx.types_list,
            .imports = &.{},
            .functions = &fx.functions,
            .tables = &.{},
            .memories = &.{},
            .globals = &.{},
            .tags = &fx.tags,
            .exports = &fx.exports,
            .start = null,
            .elements = &.{},
            .codes = &fx.codes,
            .datas = &.{},
        };
        var val = zygos.Validator.init(allocator, &fx.mod);
        try val.validate();
        var linker = vm.Linker.init(allocator);
        defer linker.deinit();
        fx.instance = try vm.instantiate(allocator, store, &fx.mod, &linker);
    }

    fn deinit(fx: *ThrowerFx) void {
        fx.instance.deinit();
    }
};

// ---------------------------------------------------------------------------
// Caller module C: imports func 0 "t.thrower", func 1 "env.boom",
// func 2 "t.calm" and tag 0 "t.e"; defines a local tag (tag index
// 1, same type) that nobody throws, and six defined functions,
// all () -> i32:
//   func 3 caller_guest:  try { call 0; 7 } catch 0 { +1000 }
//                         catch_all { 222 }
//   func 4 caller_host:   try { call 1; 7 } catch 0 { +1000 }
//                         catch_all { 222 }
//   func 5 caller_bare:   call 1; 7            (no try at all)
//   func 6 caller_escape: try { call 0; 7 } catch 1 { 555 }
//                         (no catch_all: the guest tag escapes)
//   func 7 caller_trap:   try { 7 / 0 } catch_all { 222 }
//   func 8 caller_calm:   try { call 2; 7 } catch_all { 222 }
//                         (the callee returns normally)
// The legacy try is the exception form the JIT compiles; the
// try_table form belongs to the interpreter (U1/U2 fixtures).
// ---------------------------------------------------------------------------

const code_caller_guest = [_]u8{
    0x06, 0x7F, // try (result i32)
    0x10, 0x00, // call 0 (t.thrower)
    0x41, 0x07, // i32.const 7 (fallthrough: nothing was caught)
    0x07, 0x00, // catch tag 0
    0x41, 0xE8, 0x07, // i32.const 1000
    0x6A, // i32.add (payload + 1000)
    0x19, // catch_all
    0x41, 0xDE, 0x01, // i32.const 222
    0x0B, // end try
    0x0B, // end func
};

const code_caller_host = [_]u8{
    0x06, 0x7F, // try (result i32)
    0x10, 0x01, // call 1 (env.boom)
    0x41, 0x07, // i32.const 7
    0x07, 0x00, // catch tag 0
    0x41, 0xE8, 0x07, // i32.const 1000
    0x6A, // i32.add
    0x19, // catch_all
    0x41, 0xDE, 0x01, // i32.const 222
    0x0B, // end try
    0x0B, // end func
};

const code_caller_bare = [_]u8{
    0x10, 0x01, // call 1 (env.boom)
    0x41, 0x07, // i32.const 7
    0x0B, // end func
};

const code_caller_escape = [_]u8{
    0x06, 0x7F, // try (result i32)
    0x10, 0x00, // call 0 (t.thrower)
    0x41, 0x07, // i32.const 7
    0x07, 0x01, // catch tag 1 (the local tag: never thrown)
    0x1A, // drop (the caught payload)
    0x41, 0xAB, 0x04, // i32.const 555
    0x0B, // end try
    0x0B, // end func
};

const code_caller_trap = [_]u8{
    0x06, 0x7F, // try (result i32)
    0x41, 0x07, // i32.const 7
    0x41, 0x00, // i32.const 0
    0x6D, // i32.div_s (traps: division by zero)
    0x19, // catch_all
    0x41, 0xDE, 0x01, // i32.const 222
    0x0B, // end try
    0x0B, // end func
};

const code_caller_calm = [_]u8{
    0x06, 0x7F, // try (result i32)
    0x10, 0x02, // call 2 (t.calm)
    0x41, 0x07, // i32.const 7 (fallthrough)
    0x19, // catch_all
    0x41, 0xDE, 0x01, // i32.const 222
    0x0B, // end try
    0x0B, // end func
};

const CallerFx = struct {
    tag_params: [1]types.ValType = .{.i32},
    i32_results: [1]types.ValType = .{.i32},
    types_list: [3]types.CompositeType = undefined,
    functions: [6]u32 = .{ 2, 2, 2, 2, 2, 2 },
    tags: [1]zygos.module.Tag = .{
        .{ .type = .{ .attribute = 0, .type_idx = 0 } },
    },
    imports: [4]zygos.module.Import = .{
        .{ .module = "t", .name = "thrower", .desc = .{ .func = 1 } },
        .{ .module = "env", .name = "boom", .desc = .{ .func = 1 } },
        .{ .module = "t", .name = "e", .desc = .{ .tag = .{ .attribute = 0, .type_idx = 0 } } },
        .{ .module = "t", .name = "calm", .desc = .{ .func = 1 } },
    },
    codes: [6]zygos.module.FuncBody = undefined,
    mod: zygos.Module = undefined,
    linker: vm.Linker = undefined,
    instance: *vm.Instance = undefined,

    fn init(fx: *CallerFx, allocator: std.mem.Allocator, store: *zygos.Store, thrower_addr: u32, boom_addr: u32, tag_addr: u32, calm_addr: u32) !void {
        fx.types_list = .{
            .{ .def = .{ .func = .{ .params = &fx.tag_params, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 }, // 0: tag type (i32) -> ()
            .{ .def = .{ .func = .{ .params = &.{}, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 1 }, // 1: () -> ()
            .{ .def = .{ .func = .{ .params = &.{}, .results = &fx.i32_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 2 }, // 2: () -> (i32)
        };
        fx.codes = .{
            .{ .locals = &.{}, .code = &code_caller_guest },
            .{ .locals = &.{}, .code = &code_caller_host },
            .{ .locals = &.{}, .code = &code_caller_bare },
            .{ .locals = &.{}, .code = &code_caller_escape },
            .{ .locals = &.{}, .code = &code_caller_trap },
            .{ .locals = &.{}, .code = &code_caller_calm },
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
        try fx.linker.define("t", "thrower", .{ .func = thrower_addr });
        try fx.linker.define("env", "boom", .{ .func = boom_addr });
        try fx.linker.define("t", "e", .{ .tag = tag_addr });
        try fx.linker.define("t", "calm", .{ .func = calm_addr });
        fx.instance = try vm.instantiate(allocator, store, &fx.mod, &fx.linker);
    }

    fn deinit(fx: *CallerFx) void {
        fx.instance.deinit();
        fx.linker.deinit();
    }
};

// ---------------------------------------------------------------------------
// Run: one store, the host functions, both instances, and the
// dispatcher compiled over the caller module only.
// ---------------------------------------------------------------------------

const Run = struct {
    store: zygos.Store,
    t_fx: ThrowerFx,
    c_fx: CallerFx,
    disp: *disp_jit.JitDispatcher,

    fn init(run: *Run, allocator: std.mem.Allocator) !void {
        run.store = zygos.Store.init(allocator);
        errdefer run.store.deinit();

        const boom_addr = try vm.createHostFunction(allocator, &run.store, .{ .params = &.{}, .results = &.{} }, boomHostFn, null);
        _ = try vm.createHostFunction(allocator, &run.store, .{ .params = &.{}, .results = &.{} }, silentHostFn, null);

        run.t_fx = .{};
        try run.t_fx.init(allocator, &run.store);
        errdefer run.t_fx.deinit();

        run.c_fx = .{};
        try run.c_fx.init(
            allocator,
            &run.store,
            run.t_fx.instance.func_addrs[0],
            boom_addr,
            run.t_fx.instance.tag_addrs[0],
            run.t_fx.instance.func_addrs[1],
        );
        errdefer run.c_fx.deinit();

        run.store.active_instance = run.c_fx.instance;
        run.disp = try disp_jit.compileModuleJit(allocator, &run.c_fx.mod, false);
        run.disp.attachToStore(&run.store);
    }

    fn deinit(run: *Run, allocator: std.mem.Allocator) void {
        run.disp.detachFromStore(&run.store);
        if (run.disp.decRef()) {
            run.disp.deinit();
            allocator.destroy(run.disp);
        }
        run.c_fx.deinit();
        run.t_fx.deinit();
        run.store.deinit();
    }
};

fn codePtrOf(disp: *disp_jit.JitDispatcher, func_idx: u32) usize {
    if (func_idx < disp.jit_code_ptrs.len) {
        const p = disp.jit_code_ptrs[func_idx].load(.acquire);
        if (p != 0) return p;
    }
    for (disp.compiled_funcs.items) |f| {
        if (f.func_idx == func_idx) {
            if (f.opt_ptr) |p| return @intFromPtr(p);
            return @intFromPtr(disp.jit_mem.ptr + f.code_offset);
        }
    }
    return 0;
}

/// Force the optimizing tier for one caller function and pin that
/// the tier really is optimizing and the code pointer really moved
/// (the house rule for JIT proofs: dispatcher invoke, optimizing
/// tier, pointer swap asserted).
fn expectOptimizing(run: *Run, func_idx: u32) !void {
    const before = codePtrOf(run.disp, func_idx);
    try std.testing.expect(before != 0);
    try run.disp.optimizeFunction(&run.store, func_idx);
    var seen = false;
    for (run.disp.compiled_funcs.items) |f| {
        if (f.func_idx == func_idx) {
            seen = true;
            try std.testing.expectEqual(disp_jit.JitTier.optimizing, f.tier);
        }
    }
    try std.testing.expect(seen);
    try std.testing.expect(codePtrOf(run.disp, func_idx) != before);
}

fn archSupported() bool {
    return switch (builtin.cpu.arch) {
        .x86_64, .aarch64 => true,
        else => false,
    };
}

test "337d U3 - host exception crosses a compiled frame into catch_all" {
    if (!archSupported()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var run: Run = undefined;
    try run.init(allocator);
    defer run.deinit(allocator);
    defer zygos.ffi.zygos_clear_host_exception(&run.store);

    try expectOptimizing(&run, 4);

    // Control: no host exception pending -> nothing is caught.
    host_raises = false;
    try std.testing.expectEqual(@as(i64, 7), try run.disp.invoke(&run.store, 4, &.{}));

    // The host exception: the named catch for the guest tag must
    // not fire (its handler would answer 1000 + payload); catch_all
    // fires instead and execution continues.
    host_raises = true;
    defer host_raises = false;
    try std.testing.expectEqual(@as(i64, 222), try run.disp.invoke(&run.store, 4, &.{}));

    // The catch consumed the object: nothing is left in flight, and
    // the embedder message stays readable.
    try std.testing.expect(run.store.active_exception == null);
    var len: usize = 0;
    const ptr = zygos.ffi.zygos_get_host_exception(&run.store, &len) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("host boom jit", ptr[0..len]);
}

test "337d U3 - guest exception crosses a compiled frame into the named catch with payload" {
    if (!archSupported()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var run: Run = undefined;
    try run.init(allocator);
    defer run.deinit(allocator);
    defer zygos.ffi.zygos_clear_host_exception(&run.store);

    try expectOptimizing(&run, 3);

    // Control: an interpreted callee that returns normally crosses
    // the same compiled frame shape untouched (fallthrough 7).
    try std.testing.expectEqual(@as(i64, 7), try run.disp.invoke(&run.store, 8, &.{}));

    // The interpreted thrower raises tag 0 with payload 42; the
    // compiled caller's named catch receives the payload (42 + the
    // handler's 1000 marker). catch_all would answer 222 and the
    // fallthrough 7.
    try std.testing.expectEqual(@as(i64, 1042), try run.disp.invoke(&run.store, 3, &.{}));

    // Consumed by the catch: no object is left in flight.
    try std.testing.expect(run.store.active_exception == null);
}

test "337d U3 - non-matching named catch lets the exception escape the compiled frame with identity" {
    if (!archSupported()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var run: Run = undefined;
    try run.init(allocator);
    defer run.deinit(allocator);
    defer zygos.ffi.zygos_clear_host_exception(&run.store);

    try expectOptimizing(&run, 6);

    // The caller catches only its local tag (index 1), which nobody
    // throws, and has no catch_all: the guest exception escapes.
    // It must keep its name and its object -- not be renamed into
    // a trap on the way out of the compiled frame.
    if (run.disp.invoke(&run.store, 6, &.{})) |_| {
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.UncaughtException, err);
    }

    const exc = run.store.active_exception orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(run.t_fx.instance.tag_addrs[0], exc.tag_addr);
    try std.testing.expectEqual(@as(usize, 1), exc.values.len);
    try std.testing.expectEqual(@as(i32, 42), exc.values[0].i32);
}

test "337d U3 - uncaught host exception out of a compiled frame keeps its name and object" {
    if (!archSupported()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var run: Run = undefined;
    try run.init(allocator);
    defer run.deinit(allocator);
    defer zygos.ffi.zygos_clear_host_exception(&run.store);

    try expectOptimizing(&run, 5);

    host_raises = true;
    defer host_raises = false;
    if (run.disp.invoke(&run.store, 5, &.{})) |_| {
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.UncaughtException, err);
    }

    const exc = run.store.active_exception orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(HOST_TAG_ADDR, exc.tag_addr);
    try std.testing.expectEqual(@as(usize, 0), exc.values.len);
}

test "337d U3 - a trap inside a compiled try is not caught as an exception" {
    if (!archSupported()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var run: Run = undefined;
    try run.init(allocator);
    defer run.deinit(allocator);
    defer zygos.ffi.zygos_clear_host_exception(&run.store);

    try expectOptimizing(&run, 7);

    // Division by zero inside the try body: catch_all must not
    // receive it (that would answer 222); the trap error itself
    // surfaces, as it always has with no exception pending.
    if (run.disp.invoke(&run.store, 7, &.{})) |_| {
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.DivisionByZero, err);
    }
    try std.testing.expect(run.store.active_exception == null);
}
