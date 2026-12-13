//! ref_null_family_jit_test.zig — Regression tests for the null
//! family in the JIT CFG builder (funcref-convention front, Unit 2).
//!
//! ref.null (0xD0), ref.is_null (0xD1), ref.as_non_null (0xD4),
//! br_on_null (0xD5) and br_on_non_null (0xD6) had no CFG case, so
//! any function containing one failed CFG construction with
//! UnsupportedOpcode and ran only in the interpreter. These tests
//! therefore assert on the PATH, not just on results: the
//! dispatcher's code pointer for each function must be non-zero
//! (it compiled). Results are cross-checked against the interpreter
//! on the same modules and against wasmtime 46 (oracle runs recorded
//! in the wave corpus: correcao-funcref-u2; the probes are generated
//! byte by byte and verified by independent decode-back).
//!
//! The convention the opcodes consume is the one Unit 1 fixed in
//! dispatcher/value_conv.zig: a funcref raw is the store address
//! with -1 for null (address 0 is a valid funcref); an externref raw
//! is the id with -1 for null (id 0 is valid); heap references use
//! the object pointer with 0 for null. The discriminating control
//! throughout is the valid 0: every opcode is exercised with a null
//! (-1, or the heap null) and with the value whose raw is 0, and the
//! two must behave oppositely.
//!
//! One divergence is pre-existing and recorded, not introduced here:
//! wasmtime treats ref.null i31 as a true null (ref.is_null = 1,
//! br_on_null branches), while the zygos Value model has no null
//! bit for i31ref, so the interpreter answers 0 / does not branch.
//! The JIT follows the interpreter, as on every other bridge; the
//! i31 assertions below pin the interpreter behavior.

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

    fn interp(self: *JitWasmHarness, allocator: std.mem.Allocator, func_idx: u32, args: []const zygos.Value) ![]zygos.Value {
        return zygos.vm.invoke(allocator, &self.store, self.inst.func_addrs[func_idx], args);
    }
};

fn jitArchSupported() bool {
    if (!zygos.jit.has_native_jit) return false;
    return builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .riscv64;
}

fn expectCompiled(h: *JitWasmHarness, func_idx: u32) !void {
    try std.testing.expect(h.disp.jit_code_ptrs[func_idx].load(.acquire) != 0);
}

// N1: t0 (i32)->i32, t1 (funcref)->i32, t2 (externref)->i32,
// t3 ()->i32. f0 $inc = arg+1 (declared). f1 isn_p: param funcref,
// ref.is_null. f2 isn_e: param externref, ref.is_null. f3 isn_nf:
// ref.null func, ref.is_null. f4 isn_ne: ref.null extern,
// ref.is_null. f5 isn_f0: ref.func 0, ref.is_null. f6 isn_ct:
// ref.null $t1 (concrete func type), ref.is_null. f7 isn_i31:
// ref.null i31, ref.is_null.
const N1_WASM = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x14, 0x04, 0x60,
    0x01, 0x7F, 0x01, 0x7F, 0x60, 0x01, 0x70, 0x01, 0x7F, 0x60, 0x01, 0x6F,
    0x01, 0x7F, 0x60, 0x00, 0x01, 0x7F, 0x03, 0x09, 0x08, 0x00, 0x01, 0x02,
    0x03, 0x03, 0x03, 0x03, 0x03, 0x07, 0x3F, 0x07, 0x05, 0x69, 0x73, 0x6E,
    0x5F, 0x70, 0x00, 0x01, 0x05, 0x69, 0x73, 0x6E, 0x5F, 0x65, 0x00, 0x02,
    0x06, 0x69, 0x73, 0x6E, 0x5F, 0x6E, 0x66, 0x00, 0x03, 0x06, 0x69, 0x73,
    0x6E, 0x5F, 0x6E, 0x65, 0x00, 0x04, 0x06, 0x69, 0x73, 0x6E, 0x5F, 0x66,
    0x30, 0x00, 0x05, 0x06, 0x69, 0x73, 0x6E, 0x5F, 0x63, 0x74, 0x00, 0x06,
    0x07, 0x69, 0x73, 0x6E, 0x5F, 0x69, 0x33, 0x31, 0x00, 0x07, 0x09, 0x05,
    0x01, 0x03, 0x00, 0x01, 0x00, 0x0A, 0x33, 0x08, 0x07, 0x00, 0x20, 0x00,
    0x41, 0x01, 0x6A, 0x0B, 0x05, 0x00, 0x20, 0x00, 0xD1, 0x0B, 0x05, 0x00,
    0x20, 0x00, 0xD1, 0x0B, 0x05, 0x00, 0xD0, 0x70, 0xD1, 0x0B, 0x05, 0x00,
    0xD0, 0x6F, 0xD1, 0x0B, 0x05, 0x00, 0xD2, 0x00, 0xD1, 0x0B, 0x05, 0x00,
    0xD0, 0x01, 0xD1, 0x0B, 0x05, 0x00, 0xD0, 0x6C, 0xD1, 0x0B,
};

test "JIT null family: ref.is_null discriminates null from the valid zero" {
    if (!jitArchSupported()) return;
    const allocator = std.testing.allocator;

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &N1_WASM);
    defer h.deinit();

    // Path evidence: on the base every function from f1 on stayed
    // uncompiled (ref.null / ref.is_null had no CFG case).
    for ([_]u32{ 1, 2, 3, 4, 5, 6, 7 }) |fi| try expectCompiled(&h, fi);

    // The funcref parameter: raw -1 is null, raw 0 is the valid
    // store address of $inc. A 0-sentinel implementation inverts
    // both answers.
    try std.testing.expectEqual(@as(i64, 1), try h.disp.invoke(&h.store, 1, &.{-1}));
    try std.testing.expectEqual(@as(i64, 0), try h.disp.invoke(&h.store, 1, &.{0}));

    // The externref parameter: raw -1 is null, raw 0 is the valid
    // id 0 (externref ids are pointer-derived or come from
    // extern.convert_any of an i31ref; no allocator reserves 0).
    try std.testing.expectEqual(@as(i64, 1), try h.disp.invoke(&h.store, 2, &.{-1}));
    try std.testing.expectEqual(@as(i64, 0), try h.disp.invoke(&h.store, 2, &.{0}));

    // Internal producers: abstract nulls are null, ref.func 0 is
    // not, a concrete func-type null is null, and ref.null i31 is
    // not null under the interpreter's i31 model.
    try std.testing.expectEqual(@as(i64, 1), try h.disp.invoke(&h.store, 3, &.{}));
    try std.testing.expectEqual(@as(i64, 1), try h.disp.invoke(&h.store, 4, &.{}));
    try std.testing.expectEqual(@as(i64, 0), try h.disp.invoke(&h.store, 5, &.{}));
    try std.testing.expectEqual(@as(i64, 1), try h.disp.invoke(&h.store, 6, &.{}));
    try std.testing.expectEqual(@as(i64, 0), try h.disp.invoke(&h.store, 7, &.{}));

    // Interpreter controls on the same module.
    {
        const res = try h.interp(allocator, 1, &.{.{ .funcref = null }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i32, 1), res[0].i32);
    }
    {
        const res = try h.interp(allocator, 1, &.{.{ .funcref = 0 }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i32, 0), res[0].i32);
    }
    {
        const res = try h.interp(allocator, 5, &.{});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i32, 0), res[0].i32);
    }
    {
        const res = try h.interp(allocator, 7, &.{});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i32, 0), res[0].i32);
    }
}

// N2: t0 (i32)->i32, t1 (funcref)->i32, t2 ()->i32. f0 $inc
// (declared). f1 asn_p: param, ref.as_non_null, drop, 5. f2
// asn_null: ref.null func, ref.as_non_null, drop, 7. f3 asn_call:
// 41, ref.func 0, ref.as_non_null, call_ref t0. f4 asn_isn:
// ref.func 0, ref.as_non_null, ref.is_null.
const N2_WASM = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x0F, 0x03, 0x60,
    0x01, 0x7F, 0x01, 0x7F, 0x60, 0x01, 0x70, 0x01, 0x7F, 0x60, 0x00, 0x01,
    0x7F, 0x03, 0x06, 0x05, 0x00, 0x01, 0x02, 0x02, 0x02, 0x07, 0x29, 0x04,
    0x05, 0x61, 0x73, 0x6E, 0x5F, 0x70, 0x00, 0x01, 0x08, 0x61, 0x73, 0x6E,
    0x5F, 0x6E, 0x75, 0x6C, 0x6C, 0x00, 0x02, 0x08, 0x61, 0x73, 0x6E, 0x5F,
    0x63, 0x61, 0x6C, 0x6C, 0x00, 0x03, 0x07, 0x61, 0x73, 0x6E, 0x5F, 0x69,
    0x73, 0x6E, 0x00, 0x04, 0x09, 0x05, 0x01, 0x03, 0x00, 0x01, 0x00, 0x0A,
    0x2C, 0x05, 0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B, 0x08, 0x00,
    0x20, 0x00, 0xD4, 0x1A, 0x41, 0x05, 0x0B, 0x08, 0x00, 0xD0, 0x70, 0xD4,
    0x1A, 0x41, 0x07, 0x0B, 0x09, 0x00, 0x41, 0x29, 0xD2, 0x00, 0xD4, 0x14,
    0x00, 0x0B, 0x06, 0x00, 0xD2, 0x00, 0xD4, 0xD1, 0x0B,
};

test "JIT null family: ref.as_non_null traps on null and passes the valid zero" {
    if (!jitArchSupported()) return;
    const allocator = std.testing.allocator;

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &N2_WASM);
    defer h.deinit();

    for ([_]u32{ 1, 2, 3, 4 }) |fi| try expectCompiled(&h, fi);

    // The trap kind is part of the contract: a null check that
    // surfaced as Unreachable (or as a call to address 0) would
    // fail these two lines.
    try std.testing.expectError(error.NullPointerDereference, h.disp.invoke(&h.store, 1, &.{-1}));
    try std.testing.expectEqual(@as(i64, 5), try h.disp.invoke(&h.store, 1, &.{0}));
    try std.testing.expectError(error.NullPointerDereference, h.disp.invoke(&h.store, 2, &.{}));

    // Address 0 flows through the check into call_ref: 41 + 1 = 42.
    try std.testing.expectEqual(@as(i64, 42), try h.disp.invoke(&h.store, 3, &.{}));
    // And the checked value is still classified correctly by the
    // next opcode in the chain.
    try std.testing.expectEqual(@as(i64, 0), try h.disp.invoke(&h.store, 4, &.{}));

    // Interpreter controls.
    try std.testing.expectError(error.NullPointerDereference, h.interp(allocator, 2, &.{}));
    {
        const res = try h.interp(allocator, 3, &.{});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i32, 42), res[0].i32);
    }
}

// N3: t0 (i32)->i32, t1 (funcref)->i32, t2 ()->i32,
// t3 ()->(ref null $t0), t4 ((ref null $t0))->i32. f0 $inc
// (declared). f1 bon_p: block(i32){ 111, param, br_on_null 0,
// drop, drop, 222 }. f2 bon_null: same with ref.null func. f3
// bon_f0: same with ref.func 0. f4 bonn_p: block(funcref){ param,
// br_on_non_null 0, ref.null func }, ref.is_null. f5 bonnc_p:
// 41, block(t3){ param, br_on_non_null 0, ref.null $t0 },
// call_ref t0. f6 bon_loop: counter loop exited by br_on_null to
// the outer block. f7 bon_i31: block(i32){ 33, ref.null i31,
// br_on_null 0, drop, drop, 44 }.
const N3_WASM = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x1A, 0x05, 0x60,
    0x01, 0x7F, 0x01, 0x7F, 0x60, 0x01, 0x70, 0x01, 0x7F, 0x60, 0x00, 0x01,
    0x7F, 0x60, 0x00, 0x01, 0x63, 0x00, 0x60, 0x01, 0x63, 0x00, 0x01, 0x7F,
    0x03, 0x09, 0x08, 0x00, 0x01, 0x02, 0x02, 0x01, 0x04, 0x01, 0x02, 0x07,
    0x45, 0x07, 0x05, 0x62, 0x6F, 0x6E, 0x5F, 0x70, 0x00, 0x01, 0x08, 0x62,
    0x6F, 0x6E, 0x5F, 0x6E, 0x75, 0x6C, 0x6C, 0x00, 0x02, 0x06, 0x62, 0x6F,
    0x6E, 0x5F, 0x66, 0x30, 0x00, 0x03, 0x06, 0x62, 0x6F, 0x6E, 0x6E, 0x5F,
    0x70, 0x00, 0x04, 0x07, 0x62, 0x6F, 0x6E, 0x6E, 0x63, 0x5F, 0x70, 0x00,
    0x05, 0x08, 0x62, 0x6F, 0x6E, 0x5F, 0x6C, 0x6F, 0x6F, 0x70, 0x00, 0x06,
    0x07, 0x62, 0x6F, 0x6E, 0x5F, 0x69, 0x33, 0x31, 0x00, 0x07, 0x09, 0x05,
    0x01, 0x03, 0x00, 0x01, 0x00, 0x0A, 0x8A, 0x01, 0x08, 0x07, 0x00, 0x20,
    0x00, 0x41, 0x01, 0x6A, 0x0B, 0x11, 0x00, 0x02, 0x7F, 0x41, 0xEF, 0x00,
    0x20, 0x00, 0xD5, 0x00, 0x1A, 0x1A, 0x41, 0xDE, 0x01, 0x0B, 0x0B, 0x11,
    0x00, 0x02, 0x7F, 0x41, 0xEF, 0x00, 0xD0, 0x70, 0xD5, 0x00, 0x1A, 0x1A,
    0x41, 0xDE, 0x01, 0x0B, 0x0B, 0x11, 0x00, 0x02, 0x7F, 0x41, 0xEF, 0x00,
    0xD2, 0x00, 0xD5, 0x00, 0x1A, 0x1A, 0x41, 0xDE, 0x01, 0x0B, 0x0B, 0x0C,
    0x00, 0x02, 0x70, 0x20, 0x00, 0xD6, 0x00, 0xD0, 0x70, 0x0B, 0xD1, 0x0B,
    0x0F, 0x00, 0x41, 0x29, 0x02, 0x03, 0x20, 0x00, 0xD6, 0x00, 0xD0, 0x00,
    0x0B, 0x14, 0x00, 0x0B, 0x1D, 0x01, 0x01, 0x7F, 0x02, 0x40, 0x03, 0x40,
    0x20, 0x00, 0xD5, 0x01, 0x20, 0x01, 0x41, 0x01, 0x6A, 0x21, 0x01, 0xD0,
    0x70, 0x21, 0x00, 0x0C, 0x00, 0x0B, 0x0B, 0x20, 0x01, 0x0B, 0x0F, 0x00,
    0x02, 0x7F, 0x41, 0x21, 0xD0, 0x6C, 0xD5, 0x00, 0x1A, 0x1A, 0x41, 0x2C,
    0x0B, 0x0B,
};

test "JIT null family: br_on_null and br_on_non_null in both directions" {
    if (!jitArchSupported()) return;
    const allocator = std.testing.allocator;

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &N3_WASM);
    defer h.deinit();

    for ([_]u32{ 1, 2, 3, 4, 5, 6, 7 }) |fi| try expectCompiled(&h, fi);

    // br_on_null: the branch carries the value below the reference
    // (111) and fires exactly on null; the valid address 0 falls
    // through, keeps the reference (dropped by hand), and yields
    // 222.
    try std.testing.expectEqual(@as(i64, 111), try h.disp.invoke(&h.store, 1, &.{-1}));
    try std.testing.expectEqual(@as(i64, 222), try h.disp.invoke(&h.store, 1, &.{0}));
    try std.testing.expectEqual(@as(i64, 111), try h.disp.invoke(&h.store, 2, &.{}));
    try std.testing.expectEqual(@as(i64, 222), try h.disp.invoke(&h.store, 3, &.{}));

    // br_on_non_null: the branch carries the reference itself out
    // of the block; the fallthrough consumes it and substitutes
    // the null. Read back through ref.is_null.
    try std.testing.expectEqual(@as(i64, 1), try h.disp.invoke(&h.store, 4, &.{-1}));
    try std.testing.expectEqual(@as(i64, 0), try h.disp.invoke(&h.store, 4, &.{0}));

    // The carried reference reaches call_ref: address 0 runs $inc
    // (42); null traps inside call_ref with NullPointerDereference.
    try std.testing.expectEqual(@as(i64, 42), try h.disp.invoke(&h.store, 5, &.{0}));
    try std.testing.expectError(error.NullPointerDereference, h.disp.invoke(&h.store, 5, &.{-1}));

    // br_on_null out of a loop to the enclosing block: null exits
    // before the first increment; address 0 runs one iteration,
    // which replaces the reference with null and exits.
    try std.testing.expectEqual(@as(i64, 0), try h.disp.invoke(&h.store, 6, &.{-1}));
    try std.testing.expectEqual(@as(i64, 1), try h.disp.invoke(&h.store, 6, &.{0}));

    // i31: never null under the interpreter's model, so the branch
    // never fires (the oracle divergence is recorded in the file
    // header).
    try std.testing.expectEqual(@as(i64, 44), try h.disp.invoke(&h.store, 7, &.{}));

    // Interpreter controls.
    {
        const res = try h.interp(allocator, 1, &.{.{ .funcref = null }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i32, 111), res[0].i32);
    }
    {
        const res = try h.interp(allocator, 1, &.{.{ .funcref = 0 }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i32, 222), res[0].i32);
    }
    {
        const res = try h.interp(allocator, 6, &.{.{ .funcref = 0 }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i32, 1), res[0].i32);
    }
}

// N4: t0 struct { mut i32 }, t1 ()->i32. f0 hsn_c: ref.null $t0,
// ref.is_null. f1 hsn_a: ref.null struct, ref.is_null. f2 hmake:
// struct.new, ref.is_null. f3 hann: struct.new, ref.as_non_null,
// struct.get. f4 hann_n: ref.null $t0, ref.as_non_null,
// struct.get. f5 hbon_n: block(i32){ 55, ref.null $t0,
// br_on_null 0, drop, drop, 66 }. f6 hbon_s: same with a fresh
// struct instead of the null.
const N4_WASM = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x09, 0x02, 0x5F,
    0x01, 0x7F, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03, 0x08, 0x07, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x07, 0x3B, 0x07, 0x05, 0x68, 0x73, 0x6E,
    0x5F, 0x63, 0x00, 0x00, 0x05, 0x68, 0x73, 0x6E, 0x5F, 0x61, 0x00, 0x01,
    0x05, 0x68, 0x6D, 0x61, 0x6B, 0x65, 0x00, 0x02, 0x04, 0x68, 0x61, 0x6E,
    0x6E, 0x00, 0x03, 0x06, 0x68, 0x61, 0x6E, 0x6E, 0x5F, 0x6E, 0x00, 0x04,
    0x06, 0x68, 0x62, 0x6F, 0x6E, 0x5F, 0x6E, 0x00, 0x05, 0x06, 0x68, 0x62,
    0x6F, 0x6E, 0x5F, 0x73, 0x00, 0x06, 0x0A, 0x52, 0x07, 0x05, 0x00, 0xD0,
    0x00, 0xD1, 0x0B, 0x05, 0x00, 0xD0, 0x6B, 0xD1, 0x0B, 0x08, 0x00, 0x41,
    0x09, 0xFB, 0x00, 0x00, 0xD1, 0x0B, 0x0C, 0x00, 0x41, 0x09, 0xFB, 0x00,
    0x00, 0xD4, 0xFB, 0x02, 0x00, 0x00, 0x0B, 0x09, 0x00, 0xD0, 0x00, 0xD4,
    0xFB, 0x02, 0x00, 0x00, 0x0B, 0x10, 0x00, 0x02, 0x7F, 0x41, 0x37, 0xD0,
    0x00, 0xD5, 0x00, 0x1A, 0x1A, 0x41, 0xC2, 0x00, 0x0B, 0x0B, 0x13, 0x00,
    0x02, 0x7F, 0x41, 0x37, 0x41, 0x09, 0xFB, 0x00, 0x00, 0xD5, 0x00, 0x1A,
    0x1A, 0x41, 0xC2, 0x00, 0x0B, 0x0B,
};

test "JIT null family: heap classes use the zero sentinel" {
    if (!jitArchSupported()) return;
    const allocator = std.testing.allocator;

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &N4_WASM);
    defer h.deinit();

    for ([_]u32{ 0, 1, 2, 3, 4, 5, 6 }) |fi| try expectCompiled(&h, fi);

    // Heap nulls are the pointer 0: ref.null of a concrete struct
    // type and of the abstract structref both read as null, and a
    // fresh struct object does not.
    try std.testing.expectEqual(@as(i64, 1), try h.disp.invoke(&h.store, 0, &.{}));
    try std.testing.expectEqual(@as(i64, 1), try h.disp.invoke(&h.store, 1, &.{}));
    try std.testing.expectEqual(@as(i64, 0), try h.disp.invoke(&h.store, 2, &.{}));

    // ref.as_non_null on a heap reference: the fresh struct passes
    // and reads back its field; the null traps with the same error
    // kind as the funcref side.
    try std.testing.expectEqual(@as(i64, 9), try h.disp.invoke(&h.store, 3, &.{}));
    try std.testing.expectError(error.NullPointerDereference, h.disp.invoke(&h.store, 4, &.{}));

    // br_on_null on heap references, both directions.
    try std.testing.expectEqual(@as(i64, 55), try h.disp.invoke(&h.store, 5, &.{}));
    try std.testing.expectEqual(@as(i64, 66), try h.disp.invoke(&h.store, 6, &.{}));

    // Interpreter controls.
    {
        const res = try h.interp(allocator, 3, &.{});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i32, 9), res[0].i32);
    }
    try std.testing.expectError(error.NullPointerDereference, h.interp(allocator, 4, &.{}));
    {
        const res = try h.interp(allocator, 6, &.{});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i32, 66), res[0].i32);
    }
}

// N5: the study's probe A module, remounted verbatim (bytes shared
// with the Unit 1 regression file, where the same module documents
// the collapse). t0 ()->i32, t1 ()->(ref null $t0). f0 $decoy = 7,
// f1 $target = 42, f2 $getref (ref.func 1; ref.is_null; drop;
// ref.func 1), f3 $getnull (ref.null $t0), f4 $run (call 2;
// call_ref t0), f5 $runnull (call 3; call_ref t0), f6 $pass
// (call 2), f7 $passnull (call 3). Funcs 0 and 1 are declared by a
// declarative element segment.
const N5_WASM = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x0A, 0x02, 0x60,
    0x00, 0x01, 0x7F, 0x60, 0x00, 0x01, 0x63, 0x00, 0x03, 0x09, 0x08, 0x00,
    0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x01, 0x07, 0x23, 0x04, 0x03, 0x72,
    0x75, 0x6E, 0x00, 0x04, 0x07, 0x72, 0x75, 0x6E, 0x6E, 0x75, 0x6C, 0x6C,
    0x00, 0x05, 0x04, 0x70, 0x61, 0x73, 0x73, 0x00, 0x06, 0x08, 0x70, 0x61,
    0x73, 0x73, 0x6E, 0x75, 0x6C, 0x6C, 0x00, 0x07, 0x09, 0x06, 0x01, 0x03,
    0x00, 0x02, 0x00, 0x01, 0x0A, 0x31, 0x08, 0x04, 0x00, 0x41, 0x07, 0x0B,
    0x04, 0x00, 0x41, 0x2A, 0x0B, 0x08, 0x00, 0xD2, 0x01, 0xD1, 0x1A, 0xD2,
    0x01, 0x0B, 0x04, 0x00, 0xD0, 0x00, 0x0B, 0x06, 0x00, 0x10, 0x02, 0x14,
    0x00, 0x0B, 0x06, 0x00, 0x10, 0x03, 0x14, 0x00, 0x0B, 0x04, 0x00, 0x10,
    0x02, 0x0B, 0x04, 0x00, 0x10, 0x03, 0x0B,
};

test "JIT null family: probe A remounted - the direct-call chain compiles" {
    if (!jitArchSupported()) return;
    const allocator = std.testing.allocator;

    var h: JitWasmHarness = undefined;
    try h.initInPlace(allocator, &N5_WASM);
    defer h.deinit();

    // The radius proof. In the study this module measured the
    // chain discard: f2 and f3 did not compile (ref.is_null and
    // ref.null had no CFG case) and module_compile dropped their
    // direct callers with them, so every code pointer below was 0
    // and the whole module ran through the dispatcher fallback.
    // With the family wired, the getters compile and the callers
    // compile with them.
    for ([_]u32{ 2, 3, 4, 5, 6, 7 }) |fi| try expectCompiled(&h, fi);

    // The compiled chain produces the canonical values: run = 42,
    // runnull traps, and the funcref results cross the dispatcher
    // as raw 1 (the $target address) and raw -1 (null).
    try std.testing.expectEqual(@as(i64, 42), try h.disp.invoke(&h.store, 4, &.{}));
    try std.testing.expectError(error.NullPointerDereference, h.disp.invoke(&h.store, 5, &.{}));
    try std.testing.expectEqual(@as(i64, 1), try h.disp.invoke(&h.store, 6, &.{}));
    try std.testing.expectEqual(@as(i64, -1), try h.disp.invoke(&h.store, 7, &.{}));

    // Interpreter controls on the same module.
    {
        const res = try h.interp(allocator, 4, &.{});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i32, 42), res[0].i32);
    }
    try std.testing.expectError(error.NullPointerDereference, h.interp(allocator, 5, &.{}));
    {
        const res = try h.interp(allocator, 6, &.{});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(?u32, 1), res[0].funcref);
    }
    {
        const res = try h.interp(allocator, 7, &.{});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(?u32, null), res[0].funcref);
    }
}
