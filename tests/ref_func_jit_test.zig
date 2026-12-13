//! ref_func_jit_test.zig — Regression tests for the ref.func JIT gap
//! (call_ref_opt study, section 7.3.2).
//!
//! ref.func (0xD2) had no case in the JIT CFG builder, so any function
//! containing it failed CFG construction with UnsupportedOpcode and
//! compileModuleJit skipped it in silence: the module ran correctly,
//! but only ever through the interpreter. These tests therefore assert
//! on the PATH, not just on results: the dispatcher's code pointer for
//! the function must be non-zero (it compiled), and on x86_64 the
//! call_ref site inside must populate and hit its inline cache (the
//! interpreter never touches those counters). Results are cross-checked
//! against the interpreter and against wasmtime 46 (oracle runs recorded
//! in the wave corpus: correcao-reffunc-732; the probes are generated
//! and verified by independent decode-back against the spec).

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const JitWasmHarness = struct {
    mod: zygos.Module,
    store: zygos.Store,
    linker: zygos.Linker,
    inst: *zygos.Instance,
    disp: *zygos.jit.impl.JitDispatcher,

    fn initInPlace(self: *JitWasmHarness, allocator: std.mem.Allocator, wasm_bytes: []const u8) !void {
        self.mod = try zygos.parseAndValidate(allocator, wasm_bytes);
        errdefer self.mod.deinit();
        self.store = zygos.Store.init(allocator);
        errdefer self.store.deinit();
        self.linker = zygos.Linker.init(allocator);
        errdefer self.linker.deinit();
        self.inst = try zygos.instantiate(allocator, &self.store, &self.mod, &self.linker);
        errdefer self.inst.deinit();
        self.store.active_instance = self.inst;
        self.disp = try zygos.jit.compileModuleJit(allocator, &self.mod, false);
        self.disp.attachToStore(&self.store);
    }

    fn deinit(self: *JitWasmHarness) void {
        self.disp.detachFromStore(&self.store);
        self.inst.deinit();
        self.linker.deinit();
        self.store.deinit();
        self.mod.deinit();
    }
};

fn jitArchSupported() bool {
    if (!zygos.jit.has_native_jit) return false;
    return builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .riscv64;
}

// RF1: $inc (func 0) returns arg + 1; $run (func 1, exported) stores
// ref.func 0 in a (ref null $t0) local and loops
// acc += call_ref(ref, i) for i in 0..n, so run(n) = n(n+1)/2.
// Func 0 is declared by a declarative element segment.
const RF1_WASM = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60,
    0x01, 0x7F, 0x01, 0x7F, 0x03, 0x03, 0x02, 0x00, 0x00, 0x07, 0x07, 0x01,
    0x03, 0x72, 0x75, 0x6E, 0x00, 0x01, 0x09, 0x05, 0x01, 0x03, 0x00, 0x01,
    0x00, 0x0A, 0x38, 0x02, 0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B,
    0x2E, 0x02, 0x01, 0x64, 0x00, 0x02, 0x7F, 0xD2, 0x00, 0x21, 0x01, 0x02,
    0x40, 0x03, 0x40, 0x20, 0x03, 0x20, 0x00, 0x4E, 0x0D, 0x01, 0x20, 0x02,
    0x20, 0x03, 0x20, 0x01, 0x14, 0x00, 0x6A, 0x21, 0x02, 0x20, 0x03, 0x41,
    0x01, 0x6A, 0x21, 0x03, 0x0C, 0x00, 0x0B, 0x0B, 0x20, 0x02, 0x0B,
};

// RF2: $fact (func 0, exported) recurses through ref.func 0 + call_ref:
// fact(n) = 1 for n < 2, else n * fact(n - 1). fact(10) = 3628800.
// Func 0 is declared by a declarative element segment.
const RF2_WASM = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60,
    0x01, 0x7F, 0x01, 0x7F, 0x03, 0x02, 0x01, 0x00, 0x07, 0x08, 0x01, 0x04,
    0x66, 0x61, 0x63, 0x74, 0x00, 0x00, 0x09, 0x05, 0x01, 0x03, 0x00, 0x01,
    0x00, 0x0A, 0x1B, 0x01, 0x19, 0x00, 0x20, 0x00, 0x41, 0x02, 0x48, 0x04,
    0x7F, 0x41, 0x01, 0x05, 0x20, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6B, 0xD2,
    0x00, 0x14, 0x00, 0x6C, 0x0B, 0x0B,
};

// RF3: $inc (func 0) returns arg + 1. $run (func 1, exported) makes a
// single call_ref on ref.func 0; the twin $run2 (func 2, exported)
// makes the same call through a (ref null $t0) global whose initializer
// is ref.func 0. run(41) = run2(41) = 42. The global initializer is
// what declares func 0 here.
const RF3_WASM = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60,
    0x01, 0x7F, 0x01, 0x7F, 0x03, 0x04, 0x03, 0x00, 0x00, 0x00, 0x06, 0x07,
    0x01, 0x64, 0x00, 0x00, 0xD2, 0x00, 0x0B, 0x07, 0x0E, 0x02, 0x03, 0x72,
    0x75, 0x6E, 0x00, 0x01, 0x04, 0x72, 0x75, 0x6E, 0x32, 0x00, 0x02, 0x0A,
    0x1B, 0x03, 0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B, 0x08, 0x00,
    0x20, 0x00, 0xD2, 0x00, 0x14, 0x00, 0x0B, 0x08, 0x00, 0x20, 0x00, 0x23,
    0x00, 0x14, 0x00, 0x0B,
};

test "JIT ref.func: loop call_ref through a ref.func local compiles and runs" {
    if (!jitArchSupported()) return;
    const allocator = std.testing.allocator;

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &RF1_WASM);
    defer h.deinit();

    // Path evidence: $run (func 1) contains ref.func, so on the base it
    // never compiled and this code pointer stayed 0 while the module
    // still produced correct results through the interpreter.
    try std.testing.expect(h.disp.jit_code_ptrs[1].load(.acquire) != 0);

    // IC counters are snapshotted before the first dispatch so the
    // deltas below cover the cold miss as well as the hot hits.
    const hits_before = h.store.metrics.jit_ic_hits.load(.monotonic);
    const misses_before = h.store.metrics.jit_ic_misses.load(.monotonic);

    try std.testing.expectEqual(@as(i64, 6), try h.disp.invoke(&h.store, 1, &.{3}));
    try std.testing.expectEqual(@as(i64, 500500), try h.disp.invoke(&h.store, 1, &.{1000}));

    if (builtin.cpu.arch == .x86_64) {
        // The calls must run through the compiled call_ref PIC: the
        // site misses once, populates its slot with the $inc target
        // (store address 0 in this fresh store, with a real code
        // pointer), and then hits. The interpreter touches none of
        // these counters, so this is path evidence, not result evidence.
        try std.testing.expectEqual(@as(i64, 1_250_025_000), try h.disp.invoke(&h.store, 1, &.{50_000}));
        const hits_delta = h.store.metrics.jit_ic_hits.load(.monotonic) - hits_before;
        const misses_delta = h.store.metrics.jit_ic_misses.load(.monotonic) - misses_before;
        try std.testing.expect(misses_delta >= 1);
        try std.testing.expect(hits_delta > 0);
        const caches_ptr = h.store.jit_inline_caches orelse return error.TestUnexpectedResult;
        const caches = @as([*]zygos.jit.impl.InlineCacheEntry, @ptrCast(@alignCast(caches_ptr)))[0..h.store.jit_inline_caches_len];
        try std.testing.expect(caches.len >= 1);
        try std.testing.expectEqual(@as(u32, 0), caches[0].targets[0].callee_idx);
        try std.testing.expect(caches[0].targets[0].callee_ptr != null);
    }

    // Interpreter reference on the same module and input.
    const args = [_]zygos.Value{.{ .i32 = 1000 }};
    const results = try zygos.vm.invoke(allocator, &h.store, h.inst.func_addrs[1], &args);
    defer allocator.free(results);
    try std.testing.expectEqual(@as(i32, 500500), results[0].i32);
}

test "JIT ref.func: self-recursion through ref.func compiles and runs" {
    if (!jitArchSupported()) return;
    const allocator = std.testing.allocator;

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &RF2_WASM);
    defer h.deinit();

    // $fact (func 0) names itself with ref.func; on the base it never
    // compiled (code pointer 0) and the recursion ran interpreted.
    try std.testing.expect(h.disp.jit_code_ptrs[0].load(.acquire) != 0);

    try std.testing.expectEqual(@as(i64, 1), try h.disp.invoke(&h.store, 0, &.{0}));
    try std.testing.expectEqual(@as(i64, 120), try h.disp.invoke(&h.store, 0, &.{5}));
    try std.testing.expectEqual(@as(i64, 3628800), try h.disp.invoke(&h.store, 0, &.{10}));

    // Interpreter reference on the same module and input.
    const args = [_]zygos.Value{.{ .i32 = 10 }};
    const results = try zygos.vm.invoke(allocator, &h.store, h.inst.func_addrs[0], &args);
    defer allocator.free(results);
    try std.testing.expectEqual(@as(i32, 3628800), results[0].i32);
}

test "JIT ref.func: body ref.func matches the global-initializer twin" {
    if (!jitArchSupported()) return;
    const allocator = std.testing.allocator;

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &RF3_WASM);
    defer h.deinit();

    // $run (func 1) materializes the ref with ref.func in its body:
    // the discriminating case, uncompiled on the base. $run2 (func 2)
    // reads the same ref from the global: the control, compiled on the
    // base already because global.get had a CFG case.
    try std.testing.expect(h.disp.jit_code_ptrs[1].load(.acquire) != 0);
    try std.testing.expect(h.disp.jit_code_ptrs[2].load(.acquire) != 0);

    // The funcref the JIT materializes for ref.func must be the same
    // value the constant-expression evaluator stored in the global:
    // both twins reach $inc and return 42.
    try std.testing.expectEqual(@as(i64, 42), try h.disp.invoke(&h.store, 1, &.{41}));
    try std.testing.expectEqual(@as(i64, 42), try h.disp.invoke(&h.store, 2, &.{41}));

    // Interpreter reference on the same module and input.
    const args = [_]zygos.Value{.{ .i32 = 41 }};
    const results = try zygos.vm.invoke(allocator, &h.store, h.inst.func_addrs[1], &args);
    defer allocator.free(results);
    try std.testing.expectEqual(@as(i32, 42), results[0].i32);
}
