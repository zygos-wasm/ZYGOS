//! instantiate_order_regression_test.zig — Regression tests for the
//! instantiation-order correction.
//!
//! The spec allocates the address of every defined function before any
//! initializer is evaluated, so a global initializer or a table
//! initializer may name a defined function with ref.func. The engine
//! created the defined functions only after the globals and tables had
//! been initialized, and the ref.func arm of the constant-expression
//! evaluator checked the index against the imported-only function
//! address list — so a valid module whose global or table initializer
//! referenced one of its own functions failed instantiation with
//! ValidationError. wasmtime 46 executes all of these modules (oracle
//! runs recorded in the wave corpus: correcao-instanciacao-733).
//!
//! The probes are hand-assembled in spec encoding, generated and
//! verified by independent decode-back against the spec (generator and
//! corpus preserved in the builder workspace:
//! correcao-instanciacao-733/gen_probes.py). Module C is byte-identical
//! to the discriminating probe of the call_ref study corpus.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

// Module A (provider for module B): exports "inc" = arg + 1.
const PROBE_A = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03, 0x69, 0x6e, 0x63, 0x00, 0x00, 0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6a, 0x0b };

// Module B: imports env.inc as func 0; $local (func 1) = arg + 10;
// $run (func 2). Two (ref null $t0) globals: g0 initialized with
// ref.func 0 (the IMPORTED function) and g1 with ref.func 1 (a DEFINED
// function). run(x) call_refs both globals: (x + 1) + (x + 10) = 2x + 11,
// so run(10) = 31. On the base, instantiation died evaluating g1.
const PROBE_B = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f, 0x02, 0x0b, 0x01, 0x03, 0x65, 0x6e, 0x76, 0x03, 0x69, 0x6e, 0x63, 0x00, 0x00, 0x03, 0x03, 0x02, 0x00, 0x00, 0x06, 0x0d, 0x02, 0x64, 0x00, 0x00, 0xd2, 0x00, 0x0b, 0x64, 0x00, 0x00, 0xd2, 0x01, 0x0b, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x02, 0x09, 0x06, 0x01, 0x03, 0x00, 0x02, 0x00, 0x01, 0x0a, 0x24, 0x02, 0x07, 0x00, 0x20, 0x00, 0x41, 0x0a, 0x6a, 0x0b, 0x1a, 0x01, 0x02, 0x64, 0x00, 0x23, 0x00, 0x21, 0x01, 0x23, 0x01, 0x21, 0x02, 0x20, 0x00, 0x20, 0x01, 0x14, 0x00, 0x20, 0x00, 0x20, 0x02, 0x14, 0x00, 0x6a, 0x0b };

// Module C: one (ref null $t0) global initialized with ref.func 1
// ($inc = arg + 1, declared in a declarative element segment); $run
// loops call_ref through the global n times, so run(n) = n. On the
// base, instantiation failed with ValidationError; wasmtime runs
// run(50000) = 50000.
const PROBE_C = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f, 0x03, 0x03, 0x02, 0x00, 0x00, 0x06, 0x07, 0x01, 0x64, 0x00, 0x00, 0xd2, 0x01, 0x0b, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x09, 0x05, 0x01, 0x03, 0x00, 0x01, 0x01, 0x0a, 0x38, 0x02, 0x2e, 0x02, 0x02, 0x7f, 0x01, 0x64, 0x00, 0x23, 0x00, 0x21, 0x03, 0x02, 0x40, 0x20, 0x00, 0x45, 0x0d, 0x00, 0x03, 0x40, 0x20, 0x01, 0x20, 0x03, 0x14, 0x00, 0x21, 0x01, 0x20, 0x02, 0x41, 0x01, 0x6a, 0x21, 0x02, 0x20, 0x02, 0x20, 0x00, 0x49, 0x0d, 0x00, 0x0b, 0x0b, 0x20, 0x01, 0x0b, 0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6a, 0x0b };

// Module T: the single funcref table carries an init expression
// (0x40 0x00 form) equal to ref.func 1 ($inc = arg + 1); $run
// call_indirects table[0], so run(41) = 42. On the base, instantiation
// failed evaluating the table initializer.
const PROBE_T = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f, 0x03, 0x03, 0x02, 0x00, 0x00, 0x04, 0x09, 0x01, 0x40, 0x00, 0x70, 0x00, 0x01, 0xd2, 0x01, 0x0b, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x09, 0x05, 0x01, 0x03, 0x00, 0x01, 0x01, 0x0a, 0x13, 0x02, 0x09, 0x00, 0x20, 0x00, 0x41, 0x00, 0x11, 0x00, 0x00, 0x0b, 0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6a, 0x0b };

// Control E1: an active element segment in function-index form puts
// $inc at table[0]; $run call_indirects it, run(41) = 42. Element
// segments initialize after the defined functions exist in both the
// old and the corrected order, so this passed before the fix as well.
const PROBE_E1 = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f, 0x03, 0x03, 0x02, 0x00, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x09, 0x07, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x01, 0x01, 0x0a, 0x13, 0x02, 0x09, 0x00, 0x20, 0x00, 0x41, 0x00, 0x11, 0x00, 0x00, 0x0b, 0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6a, 0x0b };

// Control E2: an active element segment in expression form with items
// [ref.func 1, ref.func 0]; $run call_indirects table[0] ($inc),
// run(41) = 42. Same classification as E1: passes on both sides.
const PROBE_E2 = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f, 0x03, 0x03, 0x02, 0x00, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x02, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x09, 0x0c, 0x01, 0x04, 0x41, 0x00, 0x0b, 0x02, 0xd2, 0x01, 0x0b, 0xd2, 0x00, 0x0b, 0x0a, 0x13, 0x02, 0x09, 0x00, 0x20, 0x00, 0x41, 0x00, 0x11, 0x00, 0x00, 0x0b, 0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6a, 0x0b };

/// Instantiates `bytes` in a fresh store and invokes function
/// `func_idx` with one i32 argument through the interpreter (no JIT
/// dispatcher attached), returning its i32 result.
fn runInterpreted(allocator: std.mem.Allocator, bytes: []const u8, func_idx: u32, arg: i32) !i32 {
    var mod = try zygos.parse(allocator, bytes);
    defer mod.deinit();
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;
    var out: [1]zygos.Value = undefined;
    try inst.invokeFunctionIdx(func_idx, &.{zygos.Value{ .i32 = arg }}, &out);
    return out[0].i32;
}

const JitHarness = struct {
    mod: zygos.Module,
    store: zygos.vm.Store,
    linker: zygos.Linker,
    inst: *zygos.vm.Instance,

    // Out-param initialization, mirroring the GC regression harnesses:
    // the instance keeps pointers to the store, so addresses must be
    // final from the start (no by-value return).
    fn initInto(self: *JitHarness, allocator: std.mem.Allocator, bytes: []const u8) !void {
        self.mod = try zygos.parse(allocator, bytes);
        errdefer self.mod.deinit();
        self.store = zygos.vm.Store.init(allocator);
        errdefer self.store.deinit();
        self.linker = zygos.Linker.init(allocator);
        errdefer self.linker.deinit();
        self.inst = try zygos.instantiate(allocator, &self.store, &self.mod, &self.linker);
        errdefer self.inst.deinit();
        self.store.active_instance = self.inst;
    }

    fn deinit(self: *JitHarness) void {
        self.inst.deinit();
        self.linker.deinit();
        self.store.deinit();
        self.mod.deinit();
    }
};

test "instantiation order - ref.func of a defined function in a global initializer (50000)" {
    const allocator = std.testing.allocator;
    // On the base, instantiate returned error.ValidationError: the
    // global initializer ran before the defined functions existed.
    try std.testing.expectEqual(@as(i32, 50000), try runInterpreted(allocator, &PROBE_C, 0, 50000));
}

test "instantiation order - module C also instantiates and runs under the JIT (50000)" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var h: JitHarness = undefined;
    try h.initInto(allocator, &PROBE_C);
    defer h.deinit();
    const disp = try zygos.jit.compileModuleJit(allocator, &h.mod, false);
    defer {
        disp.detachFromStore(&h.store);
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    disp.attachToStore(&h.store);
    // Mirror Interpreter.execute: the executing thread is registered
    // with the safepoint manager while it runs JIT-compiled code.
    h.store.safepoint_mgr.registerThread();
    defer h.store.safepoint_mgr.unregisterThread();
    try std.testing.expectEqual(@as(i64, 50000), try disp.invoke(&h.store, 0, &.{50000}));
}

test "instantiation order - ref.func of imported and defined functions in global initializers (31)" {
    const allocator = std.testing.allocator;
    var mod_a = try zygos.parse(allocator, &PROBE_A);
    defer mod_a.deinit();
    var mod_b = try zygos.parse(allocator, &PROBE_B);
    defer mod_b.deinit();
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var linker_a = zygos.Linker.init(allocator);
    defer linker_a.deinit();
    var inst_a = try zygos.instantiate(allocator, &store, &mod_a, &linker_a);
    defer inst_a.deinit();

    var inc_addr: ?u32 = null;
    for (inst_a.exports) |exp| {
        if (std.mem.eql(u8, exp.name, "inc")) {
            switch (exp.value) {
                .func => |addr| inc_addr = addr,
                else => {},
            }
        }
    }

    var linker_b = zygos.Linker.init(allocator);
    defer linker_b.deinit();
    try linker_b.define("env", "inc", .{ .func = inc_addr.? });
    // On the base this instantiation failed with ValidationError at
    // g1 (ref.func of the defined $local); g0 (ref.func of the
    // imported function) already resolved.
    var inst_b = try zygos.instantiate(allocator, &store, &mod_b, &linker_b);
    defer inst_b.deinit();
    store.active_instance = inst_b;
    var out: [1]zygos.Value = undefined;
    try inst_b.invokeFunctionIdx(2, &.{zygos.Value{ .i32 = 10 }}, &out);
    try std.testing.expectEqual(@as(i32, 31), out[0].i32);
}

test "instantiation order - ref.func of a defined function in a table initializer (42)" {
    const allocator = std.testing.allocator;
    // On the base, instantiate returned error.ValidationError while
    // evaluating the table init expression.
    try std.testing.expectEqual(@as(i32, 42), try runInterpreted(allocator, &PROBE_T, 0, 41));
}

test "instantiation order - active element segment with function indices (control, 42)" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(i32, 42), try runInterpreted(allocator, &PROBE_E1, 0, 41));
}

test "instantiation order - active element segment with ref.func expressions (control, 42)" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(i32, 42), try runInterpreted(allocator, &PROBE_E2, 0, 41));
}
