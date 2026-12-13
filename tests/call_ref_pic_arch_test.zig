//! call_ref_pic_arch_test.zig — Cross-architecture regression tests
//! for the call_ref inline PIC check and the devirtualized guard
//! (346a/346c).
//!
//! The PIC check was x86_64-only: on arm64 and riscv64 the
//! selector discarded the site's inline-cache index, the emitter
//! always took the slow-path helper, and the cache was never
//! consulted inline. These tests therefore assert on the PATH,
//! not just on results: the site's first call must miss and
//! populate the slot, the hot loop must hit the inline check,
//! and a monomorphic site must arm and later disarm the
//! devirtualized guard. On a pre-port base the numeric results
//! are all correct but every path assertion fails, because the
//! helper path alone never produces an inline hit. The probe
//! modules are the call_ref_opt wave's modules D, D2 and D3,
//! generated and verified by independent decode-back against the
//! spec (corpus in the call_ref_opt wave folder).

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

fn picArchSupported() bool {
    if (!zygos.jit.has_native_jit) return false;
    return builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .riscv64;
}

test "JIT PIC (arch port): call_ref site populates and hits the inline cache (346a)" {
    if (!picArchSupported()) return;
    const allocator = std.testing.allocator;

    // Module D (call_ref_opt study probe): $run (func 0, type
    // ((ref null $t0), i32) -> i32) loops acc = call_ref($t0, ref, acc)
    // and returns acc; $inc (func 1, (i32)->i32) returns arg + 1;
    // $other (func 2, (i64)->i64) is the type-mismatch control. The
    // typed ref arrives as a parameter of $run.
    const call_ref_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x12, 0x03, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x60, 0x02, 0x64, 0x00, 0x7F, 0x01, 0x7F, 0x60, 0x01, 0x7E, 0x01, 0x7E, 0x03, 0x04, 0x03, 0x01,
        0x00, 0x02, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6E, 0x00, 0x00, 0x0A, 0x36, 0x03, 0x27, 0x01,
        0x02, 0x7F, 0x02, 0x40, 0x20, 0x01, 0x45, 0x0D, 0x00, 0x03, 0x40, 0x20, 0x02, 0x20, 0x00, 0x14,
        0x00, 0x21, 0x02, 0x20, 0x03, 0x41, 0x01, 0x6A, 0x21, 0x03, 0x20, 0x03, 0x20, 0x01, 0x49, 0x0D,
        0x00, 0x0B, 0x0B, 0x20, 0x02, 0x0B, 0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B, 0x04, 0x00,
        0x20, 0x00, 0x0B,
    };

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &call_ref_wasm);
    defer h.deinit();

    const hits_before = h.store.metrics.jit_ic_hits.load(.monotonic);
    const misses_before = h.store.metrics.jit_ic_misses.load(.monotonic);
    const warm = try h.disp.invoke(&h.store, 0, &.{ 1, 100 });
    try std.testing.expectEqual(@as(i64, 100), warm);

    const n: i64 = 50_000;
    const res = try h.disp.invoke(&h.store, 0, &.{ 1, n });
    try std.testing.expectEqual(n, res);
    const hits_delta = h.store.metrics.jit_ic_hits.load(.monotonic) - hits_before;
    const misses_delta = h.store.metrics.jit_ic_misses.load(.monotonic) - misses_before;
    // The site's first call misses and populates the slot; the hot
    // loop then hits the inline check. On a pre-port base both
    // deltas are 0 and the slot stays at the empty sentinel.
    try std.testing.expect(misses_delta >= 1);
    try std.testing.expect(hits_delta > 0);
    // The module has exactly one IC site (index 0); it must now be
    // populated with the $inc target (store address 1) and a real
    // native code pointer.
    const caches_ptr = h.store.jit_inline_caches orelse return error.TestUnexpectedResult;
    const caches = @as([*]zygos.jit.impl.InlineCacheEntry, @ptrCast(@alignCast(caches_ptr)))[0..h.store.jit_inline_caches_len];
    try std.testing.expect(caches.len >= 1);
    try std.testing.expectEqual(@as(u32, 1), caches[0].targets[0].callee_idx);
    try std.testing.expect(caches[0].targets[0].callee_ptr != null);

    // Controls: a null ref traps NullPointerDereference by name; a
    // wrong-type ref traps IndirectCallTypeMismatch.
    try std.testing.expectError(error.NullPointerDereference, h.disp.invoke(&h.store, 0, &.{ -1, 10 }));
    try std.testing.expectError(error.IndirectCallTypeMismatch, h.disp.invoke(&h.store, 0, &.{ 2, 10 }));
}

test "JIT call_ref (arch port): target at store address 0 is a valid funcref (346a)" {
    if (!picArchSupported()) return;
    const allocator = std.testing.allocator;

    // Module D2: func 0 = $inc ((i32)->i32), func 1 = $run (exported).
    // In a fresh store $inc takes store address 0, so the ref argument
    // 0 is a VALID funcref to $inc -- the interpreter returns n for it.
    // The JIT raw funcref representation must not collide address 0
    // with null (call_ref_opt study, section 7.3.5).
    const call_ref_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x12, 0x03, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x60, 0x02, 0x64, 0x00, 0x7F, 0x01, 0x7F, 0x60, 0x01, 0x7E, 0x01, 0x7E, 0x03, 0x04, 0x03, 0x00,
        0x01, 0x02, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6E, 0x00, 0x01, 0x0A, 0x36, 0x03, 0x07, 0x00,
        0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B, 0x27, 0x01, 0x02, 0x7F, 0x02, 0x40, 0x20, 0x01, 0x45, 0x0D,
        0x00, 0x03, 0x40, 0x20, 0x02, 0x20, 0x00, 0x14, 0x00, 0x21, 0x02, 0x20, 0x03, 0x41, 0x01, 0x6A,
        0x21, 0x03, 0x20, 0x03, 0x20, 0x01, 0x49, 0x0D, 0x00, 0x0B, 0x0B, 0x20, 0x02, 0x0B, 0x04, 0x00,
        0x20, 0x00, 0x0B,
    };

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &call_ref_wasm);
    defer h.deinit();

    const res = try h.disp.invoke(&h.store, 1, &.{ 0, 1000 });
    try std.testing.expectEqual(@as(i64, 1000), res);

    // The PIC slot is keyed by the target's code pointer (null =
    // empty), so address 0 populates like any other target: the
    // entry's key is 0 AND its pointer is non-null.
    const caches_ptr = h.store.jit_inline_caches orelse return error.TestUnexpectedResult;
    const caches = @as([*]zygos.jit.impl.InlineCacheEntry, @ptrCast(@alignCast(caches_ptr)))[0..h.store.jit_inline_caches_len];
    try std.testing.expect(caches.len >= 1);
    try std.testing.expectEqual(@as(u32, 0), caches[0].targets[0].callee_idx);
    try std.testing.expect(caches[0].targets[0].callee_ptr != null);

    // Interpreter reference: same module, same arguments.
    const args = [_]zygos.Value{ .{ .funcref = 0 }, .{ .i32 = 1000 } };
    const results = try zygos.vm.invoke(allocator, &h.store, h.inst.func_addrs[1], &args);
    defer allocator.free(results);
    try std.testing.expectEqual(@as(i32, 1000), results[0].i32);
}

test "JIT PIC (arch port): call_ref monomorphic site devirtualizes (346c)" {
    if (!picArchSupported()) return;
    const allocator = std.testing.allocator;

    // Module D3: module D plus $inc1000 (func 3, same type as $inc,
    // returns arg + 1000). $run (func 0) loops acc = call_ref(ref, acc).
    // Decode-back of these bytes is recorded in the call_ref_opt wave
    // corpus (gen_probe_d3.py / decode-back-d3.txt).
    const call_ref_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x12, 0x03, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x60, 0x02, 0x64, 0x00, 0x7F, 0x01, 0x7F, 0x60, 0x01, 0x7E, 0x01, 0x7E, 0x03, 0x05, 0x04, 0x01,
        0x00, 0x02, 0x00, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6E, 0x00, 0x00, 0x0A, 0x3F, 0x04, 0x27,
        0x01, 0x02, 0x7F, 0x02, 0x40, 0x20, 0x01, 0x45, 0x0D, 0x00, 0x03, 0x40, 0x20, 0x02, 0x20, 0x00,
        0x14, 0x00, 0x21, 0x02, 0x20, 0x03, 0x41, 0x01, 0x6A, 0x21, 0x03, 0x20, 0x03, 0x20, 0x01, 0x49,
        0x0D, 0x00, 0x0B, 0x0B, 0x20, 0x02, 0x0B, 0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B, 0x04,
        0x00, 0x20, 0x00, 0x0B, 0x08, 0x00, 0x20, 0x00, 0x41, 0xE8, 0x07, 0x6A, 0x0B,
    };

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &call_ref_wasm);
    defer h.deinit();

    const caches_ptr = h.store.jit_inline_caches orelse return error.TestUnexpectedResult;
    const caches = @as([*]zygos.jit.impl.InlineCacheEntry, @ptrCast(@alignCast(caches_ptr)))[0..h.store.jit_inline_caches_len];
    try std.testing.expect(caches.len >= 1);

    // Monomorphic phase: only $inc (ref 1) ever flows through the
    // site. The first call populates slot 0 and arms the devirtualized
    // guard; the hot loop then takes the guard and counts devirt hits.
    const devirt_before = h.store.metrics.jit_devirt_hits.load(.monotonic);
    const r1 = try h.disp.invoke(&h.store, 0, &.{ 1, 2000 });
    try std.testing.expectEqual(@as(i64, 2000), r1);
    try std.testing.expect(h.store.metrics.jit_devirt_hits.load(.monotonic) > devirt_before);
    try std.testing.expectEqual(@as(u32, 0), caches[0].devirt_slot);

    // Polymorphic phase: a second target of the same type appears.
    // Its first call misses, populates slot 1 and disarms the guard;
    // results stay correct through the polymorphic PIC loop.
    const r2 = try h.disp.invoke(&h.store, 0, &.{ 3, 100 });
    try std.testing.expectEqual(@as(i64, 100_000), r2);
    try std.testing.expectEqual(std.math.maxInt(u32), caches[0].devirt_slot);
    const devirt_after_switch = h.store.metrics.jit_devirt_hits.load(.monotonic);
    const r3 = try h.disp.invoke(&h.store, 0, &.{ 3, 2000 });
    try std.testing.expectEqual(@as(i64, 2_000_000), r3);
    try std.testing.expectEqual(devirt_after_switch, h.store.metrics.jit_devirt_hits.load(.monotonic));

    // The first target still computes correctly through the PIC loop.
    const r4 = try h.disp.invoke(&h.store, 0, &.{ 1, 500 });
    try std.testing.expectEqual(@as(i64, 500), r4);
}
