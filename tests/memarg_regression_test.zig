//! memarg_regression_test.zig — Regression tests for the memarg field
//! order correction.
//!
//! The spec (multi-memory) encodes a memarg as: align (with the 0x40
//! flag set when a memory index follows), then the memory index, then
//! the offset. Three readers decoded the fields in the wrong order —
//! offset before the memory index: the interpreter's getMemAccess, the
//! interpreter's atomic handler, and the CDP disassembler. A load or
//! store with an explicit memory index therefore read or wrote the
//! wrong memory at the wrong offset, silently: validation and the JIT
//! read the spec order, so the module looked fine everywhere except in
//! interpreted execution.
//!
//! The probes are hand-assembled multi-memory modules in spec encoding,
//! generated and verified by decode-back against the spec, and executed
//! on wasmtime 46 as an independent oracle (generator and corpus
//! preserved in the builder workspace: correcao-memarg/gen_probes.py).
//! Every probe uses memidx != 0 with offset != 0 and values chosen so
//! the swapped reading returns a DIFFERENT value, never a trap:
//!   load:   spec 55 (memory 2, offset 1) vs swapped 99 (memory 1, offset 2)
//!   store:  spec 7 lands in memory 2 vs swapped store lands in memory 1
//!           and the memory.copy readback returns 0
//!   atomic: spec 55 (memory 2, offset 1) vs swapped 99 (memory 1, offset 2)

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

// (memory 1) (memory 1) (memory 1)
// (data (memory 1) (i32.const 2) "99") (data (memory 2) (i32.const 1) "55")
// (export "get"): i32.const 0; i32.load align=2 memidx=2 offset=1; end
const PROBE_LOAD = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x05, 0x07, 0x03, 0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x07, 0x07, 0x01, 0x03, 0x67, 0x65, 0x74, 0x00, 0x00, 0x0a, 0x0a, 0x01, 0x08, 0x00, 0x41, 0x00, 0x28, 0x42, 0x02, 0x01, 0x0b, 0x0b, 0x15, 0x02, 0x02, 0x01, 0x41, 0x02, 0x0b, 0x04, 0x63, 0x00, 0x00, 0x00, 0x02, 0x02, 0x41, 0x01, 0x0b, 0x04, 0x37, 0x00, 0x00, 0x00 };

// (memory 1) (memory 1) (memory 1)
// (export "run"): store 7 at memory 2 offset 1 (flagged memarg), then
// memory.copy memory 2 -> memory 0 and a plain load at offset 1. The
// copy carries explicit memory indices, so the readback does not depend
// on the memarg reader under test: spec 7, swapped 0.
const PROBE_STORE = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x05, 0x07, 0x03, 0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x0a, 0x1b, 0x01, 0x19, 0x00, 0x41, 0x00, 0x41, 0x07, 0x36, 0x42, 0x02, 0x01, 0x41, 0x00, 0x41, 0x00, 0x41, 0x08, 0xfc, 0x0a, 0x00, 0x02, 0x41, 0x00, 0x28, 0x02, 0x01, 0x0b };

// (memory 1) (memory 1) (memory 1)
// (export "run"): store 7 at memory 2 offset 1 (flagged memarg), then a
// flagged load of the same memarg. JIT variant of the store probe (the
// copy-based readback stays with the interpreter test — see the JIT
// store test for why).
const PROBE_STORE_JIT = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x05, 0x07, 0x03, 0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x0a, 0x12, 0x01, 0x10, 0x00, 0x41, 0x00, 0x41, 0x07, 0x36, 0x42, 0x02, 0x01, 0x41, 0x00, 0x28, 0x42, 0x02, 0x01, 0x0b };

// (memory 1) (memory 1) (memory 1)
// (data (memory 1) (i32.const 2) "\63") (data (memory 2) (i32.const 1) "\37")
// (export "get"): i32.const 0; i32.atomic.load8_u align=0 memidx=2 offset=1
const PROBE_ATOMIC = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x05, 0x07, 0x03, 0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x07, 0x07, 0x01, 0x03, 0x67, 0x65, 0x74, 0x00, 0x00, 0x0a, 0x0b, 0x01, 0x09, 0x00, 0x41, 0x00, 0xfe, 0x12, 0x40, 0x02, 0x01, 0x0b, 0x0b, 0x0f, 0x02, 0x02, 0x01, 0x41, 0x02, 0x0b, 0x01, 0x63, 0x02, 0x02, 0x41, 0x01, 0x0b, 0x01, 0x37 };

// Leaf-prologue reserve probes (C4 triage item (a)): on SysV, a scalar
// store in a framed leaf emitted the mark_dirty_page helper, whose five
// pushes started at rsp == rbp and overwrote the context home at
// [rbp - 8] (and the local slots below it); the next load dereferenced
// the saved-register garbage and segfaulted at 0x517cc25f. The leaf
// prologue now reserves 48 bytes below the addressed slots. The probes
// below are hand-assembled, verified by decode-back against the spec
// (generator preserved in the builder workspace:
// correcao-memarg-push/probes/), and assert exact values.

// (memory 1) (memory 1) (memory 1)
// (export "run") (local i32): i32.const 0; i32.const 7;
// i32.store align=2 memidx=2 offset=1; i32.const 0;
// i32.load align=2 memidx=2 offset=1; end
// The one declared (unused) local puts the context home one slot
// lower; on the base the second push zeroed it and the load crashed
// at address 0xa8.
const PROBE_LEAF_LOC1 = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x05, 0x07, 0x03, 0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x0a, 0x14, 0x01, 0x12, 0x01, 0x01, 0x7f, 0x41, 0x00, 0x41, 0x07, 0x36, 0x42, 0x02, 0x01, 0x41, 0x00, 0x28, 0x42, 0x02, 0x01, 0x0b };

// Local-value probes: N locals set to distinct constants, a scalar
// store to memory 0, then the locals are reloaded and summed. The
// asserted sums pin the values the locals must keep across the store.
// W1: 1 local -> 1000. W2: 2 locals -> 3000. W3: 3 locals -> 7000.
// W4: 4 locals -> 15000.
const PROBE_W1_LOC1 = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x0a, 0x14, 0x01, 0x12, 0x01, 0x01, 0x7f, 0x41, 0xe8, 0x07, 0x21, 0x00, 0x41, 0x00, 0x41, 0x07, 0x36, 0x02, 0x00, 0x20, 0x00, 0x0b };
const PROBE_W2_LOC2 = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x0a, 0x1c, 0x01, 0x1a, 0x01, 0x02, 0x7f, 0x41, 0xe8, 0x07, 0x21, 0x00, 0x41, 0xd0, 0x0f, 0x21, 0x01, 0x41, 0x00, 0x41, 0x07, 0x36, 0x02, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b };
const PROBE_W3_LOC3 = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x0a, 0x24, 0x01, 0x22, 0x01, 0x03, 0x7f, 0x41, 0xe8, 0x07, 0x21, 0x00, 0x41, 0xd0, 0x0f, 0x21, 0x01, 0x41, 0xa0, 0x1f, 0x21, 0x02, 0x41, 0x00, 0x41, 0x07, 0x36, 0x02, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x20, 0x02, 0x6a, 0x0b };
const PROBE_W4_LOC4 = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x0a, 0x2c, 0x01, 0x2a, 0x01, 0x04, 0x7f, 0x41, 0xe8, 0x07, 0x21, 0x00, 0x41, 0xd0, 0x0f, 0x21, 0x01, 0x41, 0xa0, 0x1f, 0x21, 0x02, 0x41, 0xc0, 0x3e, 0x21, 0x03, 0x41, 0x00, 0x41, 0x07, 0x36, 0x02, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x20, 0x02, 0x6a, 0x20, 0x03, 0x6a, 0x0b };

/// Instantiates `bytes` in a fresh store and invokes function 0 through
/// the interpreter (no JIT dispatcher attached), returning its i32.
fn runInterpreted(allocator: std.mem.Allocator, bytes: []const u8) !i32 {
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
    try inst.invokeFunctionIdx(0, &.{}, &out);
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

/// Compiles the module with the JIT, attaches the dispatcher and
/// invokes function 0, returning its result as i64.
fn runJit(allocator: std.mem.Allocator, bytes: []const u8) !i64 {
    var h: JitHarness = undefined;
    try h.initInto(allocator, bytes);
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
    return disp.invoke(&h.store, 0, &.{});
}

test "memarg - spec-order load reads memory 2 in the interpreter (55)" {
    const allocator = std.testing.allocator;
    // On the base this returned 99: getMemAccess read the memidx byte
    // (2) as the offset and the offset byte (1) as the memory index.
    try std.testing.expectEqual(@as(i32, 55), try runInterpreted(allocator, &PROBE_LOAD));
}

test "memarg - spec-order load reads memory 2 in the JIT (55)" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(i64, 55), try runJit(allocator, &PROBE_LOAD));
}

test "memarg - spec-order store lands in memory 2 in the interpreter (7)" {
    const allocator = std.testing.allocator;
    // On the base this returned 0: the store went to memory 1 (the
    // offset byte read as the index), so the copy out of memory 2
    // brought back zeros.
    try std.testing.expectEqual(@as(i32, 7), try runInterpreted(allocator, &PROBE_STORE));
}

test "memarg - spec-order store lands in memory 2 in the JIT (7)" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    // The readback here is a flagged load, not memory.copy: the JIT's
    // memory.copy drops its two memory index bytes (cfg/loops.zig reads
    // and discards them), so a copy-based readback cannot see memory 2
    // in the JIT at all — a separate finding, registered in the wave
    // report. The JIT load is pinned independently by the load probe
    // above (data segment, no store), so a swapped JIT store cannot
    // cancel out: it would leave memory 2 at offset 1 zeroed and this
    // would return 0.
    try std.testing.expectEqual(@as(i64, 7), try runJit(allocator, &PROBE_STORE_JIT));
}

test "memarg - spec-order atomic load8_u reads memory 2 in the interpreter (55)" {
    const allocator = std.testing.allocator;
    // The atomic handler had its own copy of the swapped read; on the
    // base this returned 99 (memory 1, offset 2).
    try std.testing.expectEqual(@as(i32, 55), try runInterpreted(allocator, &PROBE_ATOMIC));
}

test "memarg - leaf store then load survives the dirty-page helper pushes (1 local)" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    // C4 triage item (a): on the base this segfaulted at 0xa8 — the
    // mark_dirty_page pushes zeroed the context home of the framed
    // leaf and the load dereferenced the zeroed field.
    try std.testing.expectEqual(@as(i64, 7), try runJit(allocator, &PROBE_LEAF_LOC1));
}

test "memarg - leaf locals keep their values across a scalar store (1 local)" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(i64, 1000), try runJit(allocator, &PROBE_W1_LOC1));
}

test "memarg - leaf locals keep their values across a scalar store (2 locals)" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(i64, 3000), try runJit(allocator, &PROBE_W2_LOC2));
}

test "memarg - leaf locals keep their values across a scalar store (3 locals)" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(i64, 7000), try runJit(allocator, &PROBE_W3_LOC3));
}

test "memarg - leaf locals keep their values across a scalar store (4 locals)" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(i64, 15000), try runJit(allocator, &PROBE_W4_LOC4));
}

test "memarg - CDP disassembler prints a flagged memarg in spec order" {
    const allocator = std.testing.allocator;
    const transport = zygos.cdp.transport;
    var list = std.ArrayListUnmanaged(u8).empty;
    defer list.deinit(allocator);
    const writer = transport.ArrayListWriter{ .list = &list, .allocator = allocator };

    // i32.load with align=2, memidx=2, offset=1 (0x40 flag set).
    const flagged = [_]u8{ 0x28, 0x42, 0x02, 0x01 };
    var pc: usize = 0;
    try transport.disassembleInstruction(&flagged, &pc, writer);
    try std.testing.expectEqual(@as(usize, 4), pc);
    // On the base the disassembler printed "mem=1 offset=2" here.
    try std.testing.expect(std.mem.indexOf(u8, list.items, "align=2 mem=2 offset=1") != null);

    // Unflagged control: align=2, offset=5, no memory index printed.
    list.clearRetainingCapacity();
    const plain = [_]u8{ 0x28, 0x02, 0x05 };
    pc = 0;
    try transport.disassembleInstruction(&plain, &pc, writer);
    try std.testing.expectEqual(@as(usize, 3), pc);
    try std.testing.expect(std.mem.indexOf(u8, list.items, "align=2 offset=5") != null);
}
