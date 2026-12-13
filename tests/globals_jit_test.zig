// Globals in the native JIT tiers: global.get / global.set are selected
// to runtime helpers (jit_global_get / jit_global_set) instead of falling
// into the default deopt_trap. These tests prove the wiring end to end:
// correct values through the dispatcher, zero deopt sites for a function
// that only touches globals, the study modules' behavior preserved, the
// v128 exclusion, and helper selection on arm64 / riscv64.
const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const module = zygos.module;
const types = zygos.types;

const jit = zygos.jit;
const jit_impl = zygos.jit_impl;
const disp_jit = zygos.jit.impl;

// ---------------------------------------------------------------------------
// Dispatcher harness: parse a real wasm binary, instantiate it, compile the
// whole module with compileModuleJit and invoke through the dispatcher.
// ---------------------------------------------------------------------------

const DispRun = struct {
    store: zygos.Store,
    inst: *zygos.Instance,
    disp: *disp_jit.JitDispatcher,

    fn deinit(self: *DispRun, allocator: std.mem.Allocator) void {
        self.disp.detachFromStore(&self.store);
        if (self.disp.decRef()) {
            self.disp.deinit();
            allocator.destroy(self.disp);
        }
        self.inst.deinit();
        self.store.deinit();
    }
};

fn dispatcherSetup(allocator: std.mem.Allocator, wasm: []const u8, mod_out: *module.Module) !DispRun {
    mod_out.* = try zygos.parseAndValidate(allocator, wasm);
    var store = zygos.Store.init(allocator);
    errdefer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, mod_out, &linker);
    errdefer inst.deinit();
    store.active_instance = inst;
    const disp = try disp_jit.compileModuleJit(allocator, mod_out, false);
    errdefer {
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    disp.attachToStore(&store);
    return .{ .store = store, .inst = inst, .disp = disp };
}

/// Number of deopt sites the dispatcher recorded for one function. The
/// runtime exposes no deopt counter; deopt_metadata is the introspection
/// available, and it is keyed by (func_idx, pc).
fn deoptSitesForFunc(disp: *disp_jit.JitDispatcher, func_idx: u32) usize {
    var count: usize = 0;
    var it = disp.deopt_metadata.keyIterator();
    while (it.next()) |key| {
        if (key.func_idx == func_idx) count += 1;
    }
    return count;
}

fn globalValue(run: *DispRun, global_idx: u32) types.Value {
    const addr = run.inst.global_addrs[global_idx];
    return run.store.globals.items[addr].value;
}

// (global i32 mut 0) with an exported "run" that increments it and
// returns the new value: global.get 0; i32.const 1; i32.add;
// global.set 0; global.get 0.
const counter_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // type () -> i32
    0x03, 0x02, 0x01, 0x00, // function 0 : type 0
    0x06, 0x06, 0x01, 0x7F, 0x01, 0x41, 0x00, 0x0B, // global i32 mut, init 0
    0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6E, 0x00, 0x00, // export "run"
    0x0A, 0x0D, 0x01, 0x0B, 0x00, 0x23, 0x00, 0x41, 0x01,
    0x6A, 0x24, 0x00, 0x23, 0x00, 0x0B,
};

// Same global; "run" stores 40 + 2 and reads it back: 42.
const set_get_42_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
    0x02, 0x01, 0x00, 0x06, 0x06, 0x01, 0x7F, 0x01,
    0x41, 0x00, 0x0B, 0x07, 0x07, 0x01, 0x03, 0x72,
    0x75, 0x6E, 0x00, 0x00, 0x0A, 0x0D, 0x01, 0x0B,
    0x00, 0x41, 0x28, 0x41, 0x02, 0x6A, 0x24, 0x00,
    0x23, 0x00, 0x0B,
};

// Immutable i32 global initialized to 7; "run" just reads it.
const immutable_get_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
    0x02, 0x01, 0x00, 0x06, 0x06, 0x01, 0x7F, 0x00,
    0x41, 0x07, 0x0B, 0x07, 0x07, 0x01, 0x03, 0x72,
    0x75, 0x6E, 0x00, 0x00, 0x0A, 0x06, 0x01, 0x04,
    0x00, 0x23, 0x00, 0x0B,
};

// i64 global; "run" stores 3 and reads it back.
const i64_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7E, // type () -> i64
    0x03, 0x02, 0x01, 0x00,
    0x06, 0x06, 0x01, 0x7E, 0x01, 0x42, 0x00, 0x0B, // global i64 mut, init 0
    0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6E, 0x00,
    0x00, 0x0A, 0x0A, 0x01, 0x08, 0x00, 0x42, 0x03,
    0x24, 0x00, 0x23, 0x00, 0x0B,
};

// f64 global; "run" stores 2.0, reads it back and reinterprets the bits.
const f64_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7E, // type () -> i64
    0x03, 0x02, 0x01, 0x00, 0x06, 0x0D, 0x01,
    0x7C, 0x01, 0x44, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x0B, 0x07, 0x07,
    0x01, 0x03, 0x72, 0x75, 0x6E, 0x00, 0x00,
    0x0A, 0x12, 0x01, 0x10, 0x00, 0x44, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40,
    0x24, 0x00, 0x23, 0x00, 0xBD, 0x0B,
};

// f32 global; "run" stores 1.5, reads it back and reinterprets the bits.
const f32_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // type () -> i32
    0x03, 0x02, 0x01, 0x00, 0x06, 0x09, 0x01,
    0x7D, 0x01, 0x43, 0x00, 0x00, 0x00, 0x00,
    0x0B, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75,
    0x6E, 0x00, 0x00, 0x0A, 0x0E, 0x01, 0x0C,
    0x00, 0x43, 0x00, 0x00, 0xC0, 0x3F, 0x24,
    0x00, 0x23, 0x00, 0xBC, 0x0B,
};

// Hot loop in the scope study's mod_g form: block + loop with the exit
// test at the top (br_if out of the block). Increments the global inside
// the loop body, 20_000 times.
const loop_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // type () -> i32
    0x03, 0x02, 0x01, 0x00, // function 0 : type 0
    0x06, 0x06, 0x01, 0x7F, 0x01, 0x41, 0x00, 0x0B, // global i32 mut, init 0
    0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6E, 0x00, 0x00, // export "run"
    0x0A, 0x27, 0x01, 0x25, 0x01, 0x01, 0x7F, // 1 local i32
    0x02, 0x40, // block
    0x03, 0x40, // loop
    0x20, 0x00, 0x41, 0xA0, 0x9C, 0x01, 0x4E, // n >= 20000
    0x0D, 0x01, // br_if 1 (exit block)
    0x23, 0x00, 0x41, 0x01, 0x6A, 0x24, 0x00, // global += 1
    0x20, 0x00, 0x41, 0x01, 0x6A, 0x21, 0x00, // n += 1
    0x0C, 0x00, // br 0 (loop)
    0x0B, // end loop
    0x0B, // end block
    0x23, 0x00, // global.get 0
    0x0B, // end
};

// ---------------------------------------------------------------------------
// Discriminating test: the counter runs through the dispatcher with zero
// deopt sites recorded for the function and the exact value in the store.
// Without the helper selection, global_get/global_set fall into the
// default deopt_trap and the deopt_metadata assertion fails.
// ---------------------------------------------------------------------------

test "globals JIT - discriminating: counter via dispatcher, zero deopt sites, exact value" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var mod: module.Module = undefined;
    var run = try dispatcherSetup(allocator, &counter_wasm, &mod);
    defer mod.deinit();
    defer run.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 0), deoptSitesForFunc(run.disp, 0));

    try std.testing.expectEqual(@as(i64, 1), try run.disp.invoke(&run.store, 0, &.{}));
    try std.testing.expectEqual(@as(i64, 2), try run.disp.invoke(&run.store, 0, &.{}));
    try std.testing.expectEqual(@as(i64, 3), try run.disp.invoke(&run.store, 0, &.{}));
    try std.testing.expectEqual(@as(i32, 3), globalValue(&run, 0).i32);
}

// ---------------------------------------------------------------------------
// Differential: the scope study's proof modules keep producing the exact
// same results they produced through the deopt path -- now natively.
// ---------------------------------------------------------------------------

test "globals JIT - differential: study modules keep their exact results" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    {
        var mod: module.Module = undefined;
        var run = try dispatcherSetup(allocator, &set_get_42_wasm, &mod);
        defer mod.deinit();
        defer run.deinit(allocator);
        try std.testing.expectEqual(@as(i64, 42), try run.disp.invoke(&run.store, 0, &.{}));
        try std.testing.expectEqual(@as(i32, 42), globalValue(&run, 0).i32);
    }
    {
        var mod: module.Module = undefined;
        var run = try dispatcherSetup(allocator, &immutable_get_wasm, &mod);
        defer mod.deinit();
        defer run.deinit(allocator);
        try std.testing.expectEqual(@as(i64, 7), try run.disp.invoke(&run.store, 0, &.{}));
    }
    {
        var mod: module.Module = undefined;
        var run = try dispatcherSetup(allocator, &i64_wasm, &mod);
        defer mod.deinit();
        defer run.deinit(allocator);
        try std.testing.expectEqual(@as(i64, 3), try run.disp.invoke(&run.store, 0, &.{}));
        try std.testing.expectEqual(@as(i64, 3), globalValue(&run, 0).i64);
    }
    {
        var mod: module.Module = undefined;
        var run = try dispatcherSetup(allocator, &f64_wasm, &mod);
        defer mod.deinit();
        defer run.deinit(allocator);
        try std.testing.expectEqual(@as(i64, 0x4000000000000000), try run.disp.invoke(&run.store, 0, &.{}));
        try std.testing.expectEqual(@as(f64, 2.0), globalValue(&run, 0).f64);
    }
    {
        var mod: module.Module = undefined;
        var run = try dispatcherSetup(allocator, &f32_wasm, &mod);
        defer mod.deinit();
        defer run.deinit(allocator);
        try std.testing.expectEqual(@as(i64, 0x3FC00000), try run.disp.invoke(&run.store, 0, &.{}));
        try std.testing.expectEqual(@as(f32, 1.5), globalValue(&run, 0).f32);
    }
    {
        var mod: module.Module = undefined;
        var run = try dispatcherSetup(allocator, &loop_wasm, &mod);
        defer mod.deinit();
        defer run.deinit(allocator);
        try std.testing.expectEqual(@as(i64, 20000), try run.disp.invoke(&run.store, 0, &.{}));
        try std.testing.expectEqual(@as(i32, 20000), globalValue(&run, 0).i32);
    }
}

// ---------------------------------------------------------------------------
// The same counter through compileFunctionJit directly, on both the
// baseline and the optimizing tier: no deopt metadata at all, and the
// generated code runs the counter natively.
// ---------------------------------------------------------------------------

fn freeCompilation(allocator: std.mem.Allocator, res: anytype) void {
    allocator.free(res.code);
    jit_impl.freeDeoptMetadata(&res.deopt_metadata);
    res.call_patches.deinit();
    allocator.free(res.exception_table);
}

test "globals JIT - compileFunctionJit tiers carry no deopt metadata for the counter" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var mod_types = [_]types.CompositeType{
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{.i32} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var globals = [_]module.Global{
        .{ .type = .{ .val_type = .i32, .mutable = true }, .init_expr = &.{ 0x41, 0x00, 0x0B } },
    };
    const counter_code = [_]u8{ 0x23, 0x00, 0x41, 0x01, 0x6A, 0x24, 0x00, 0x23, 0x00, 0x0B };
    var functions = [_]u32{0};
    var codes = [_]module.FuncBody{
        .{ .locals = &.{}, .code = &counter_code },
    };
    var mod = module.Module{
        .allocator = allocator,
        .types = &mod_types,
        .functions = &functions,
        .globals = &globals,
        .codes = &codes,
    };

    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const ft = mod.types[0].def.func;
    inline for (.{ .baseline, .optimizing }) |tier| {
        var res = try jit.compileFunctionJit(allocator, ft, mod.codes[0], 0, tier, false, &mod, false);
        defer freeCompilation(allocator, &res);
        try std.testing.expectEqual(@as(usize, 0), res.deopt_metadata.items.len);

        var mem = try jit_impl.JitMemory.alloc(allocator, res.code.len);
        defer mem.deinit();
        _ = try mem.writeCode(res.code);
        try mem.protectAndFlush();
        if (mem.interpreter_fallback) return error.JitInterpreterFallback;

        var ctx = std.mem.zeroes(jit_impl.JitContext);
        ctx.store = &store;
        const fn_ptr: *const fn (*jit_impl.JitContext) callconv(.c) i64 = @ptrCast(@alignCast(mem.ptr));
        // The global is shared across tiers: reset it before each tier.
        store.globals.items[inst.global_addrs[0]].value = .{ .i32 = 0 };
        try std.testing.expectEqual(@as(i64, 1), fn_ptr(&ctx));
        try std.testing.expectEqual(@as(i64, 2), fn_ptr(&ctx));
        try std.testing.expectEqual(@as(i64, 3), fn_ptr(&ctx));
    }
}

// ---------------------------------------------------------------------------
// v128 globals stay on the deopt path by construction: the helper only
// exchanges one raw 64-bit word, so selection refuses v128 and the
// compiled function keeps a deopt site.
// ---------------------------------------------------------------------------

test "globals JIT - v128 global keeps a deopt site (excluded by construction)" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var mod_types = [_]types.CompositeType{
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{.i32} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var globals = [_]module.Global{
        .{ .type = .{ .val_type = .v128, .mutable = true }, .init_expr = &.{ 0xFD, 0x0C, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x0B } },
    };
    // global.get 0; drop; i32.const 7; end
    const code = [_]u8{ 0x23, 0x00, 0x1A, 0x41, 0x07, 0x0B };
    var functions = [_]u32{0};
    var codes = [_]module.FuncBody{
        .{ .locals = &.{}, .code = &code },
    };
    var mod = module.Module{
        .allocator = allocator,
        .types = &mod_types,
        .functions = &functions,
        .globals = &globals,
        .codes = &codes,
    };

    const ft = mod.types[0].def.func;
    var res = try jit.compileFunctionJit(allocator, ft, mod.codes[0], 0, .optimizing, false, &mod, false);
    defer freeCompilation(allocator, &res);
    try std.testing.expect(res.deopt_metadata.items.len > 0);
}

// ---------------------------------------------------------------------------
// arm64 / riscv64: selection runs on this host (the encoders and selectors
// are host-side byte machinery). The counter CFG must select the global
// helpers and produce no deopt_trap on either architecture. Execution on
// those architectures is not available on this machine.
// ---------------------------------------------------------------------------

test "globals JIT - arm64 and riscv64 selection emits the global helpers" {
    const allocator = std.testing.allocator;

    var mod_types = [_]types.CompositeType{
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{.i32} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var globals = [_]module.Global{
        .{ .type = .{ .val_type = .i32, .mutable = true }, .init_expr = &.{ 0x41, 0x00, 0x0B } },
    };
    const counter_code = [_]u8{ 0x23, 0x00, 0x41, 0x01, 0x6A, 0x24, 0x00, 0x23, 0x00, 0x0B };
    var functions = [_]u32{0};
    var codes = [_]module.FuncBody{
        .{ .locals = &.{}, .code = &counter_code },
    };
    var mod = module.Module{
        .allocator = allocator,
        .types = &mod_types,
        .functions = &functions,
        .globals = &globals,
        .codes = &codes,
    };

    const ft = mod.types[0].def.func;
    var cfg = try jit.buildCfg(allocator, ft, mod.codes[0], false, &mod, false);
    defer cfg.deinit();

    const reg_map = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };

    var arm_mach = try jit_impl.selectInstructionsArm64(allocator, &cfg, &reg_map, 0, 0, 0);
    defer arm_mach.deinit();
    var arm_get: usize = 0;
    var arm_set: usize = 0;
    var arm_deopt: usize = 0;
    for (arm_mach.items) |mi| {
        switch (mi.kind) {
            .global_get_helper => arm_get += 1,
            .global_set_helper => arm_set += 1,
            .deopt_trap => arm_deopt += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 2), arm_get);
    try std.testing.expectEqual(@as(usize, 1), arm_set);
    try std.testing.expectEqual(@as(usize, 0), arm_deopt);

    var rv_mach = try jit_impl.selectInstructionsRiscV64(allocator, &cfg, &reg_map, 0, 0, 0);
    defer rv_mach.deinit();
    var rv_get: usize = 0;
    var rv_set: usize = 0;
    var rv_deopt: usize = 0;
    for (rv_mach.items) |mi| {
        switch (mi.kind) {
            .global_get_helper => rv_get += 1,
            .global_set_helper => rv_set += 1,
            .deopt_trap => rv_deopt += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 2), rv_get);
    try std.testing.expectEqual(@as(usize, 1), rv_set);
    try std.testing.expectEqual(@as(usize, 0), rv_deopt);
}
