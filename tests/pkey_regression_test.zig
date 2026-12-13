//! pkey_regression_test.zig — Regression tests for the Linux protection-key
//! (pkey / PKRU) management correction.
//!
//! The defect (proved by the study's native probe, scenarios A–E): access
//! to a protection key was never an explicit act of the runtime. The only
//! grant was the implicit side effect of pkey_alloc on the allocating
//! thread; the key pool reuses retained keys without re-allocating, and
//! the execution windows sealed the thread on exit — so the first host
//! write after the first execute (the @memset of a second instantiation
//! in MemoryInstance.init) faulted with SEGV_PKUERR on Linux.
//!
//! These tests are significant on Linux with PKU hardware and inert on
//! Windows (protection keys are never allocated there: pkey stays -1 and
//! every access operation is a no-op). The embedded modules are
//! hand-assembled probes, generated and verified by decode-back against
//! the spec (generator and corpus preserved in the builder workspace:
//! correcao-pkey/gen_probes.py).

const std = @import("std");
const zygos = @import("zygos");

// (memory 1) (export "poke"): stores 7 at address 0 and returns the load.
const PROBE_FIRST = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x07, 0x08, 0x01, 0x04, 0x70, 0x6f, 0x6b, 0x65, 0x00, 0x00, 0x0a, 0x10, 0x01, 0x0e, 0x00, 0x41, 0x00, 0x41, 0x07, 0x36, 0x02, 0x00, 0x41, 0x00, 0x28, 0x02, 0x00, 0x0b };

// (memory 1) (export "poke"): stores 9 at address 0 and returns the load.
const PROBE_SECOND = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x07, 0x08, 0x01, 0x04, 0x70, 0x6f, 0x6b, 0x65, 0x00, 0x00, 0x0a, 0x10, 0x01, 0x0e, 0x00, 0x41, 0x00, 0x41, 0x09, 0x36, 0x02, 0x00, 0x41, 0x00, 0x28, 0x02, 0x00, 0x0b };

// (memory 1) (data (i32.const 0) "42") (export "get"): returns the load.
const PROBE_DATA = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x07, 0x07, 0x01, 0x03, 0x67, 0x65, 0x74, 0x00, 0x00, 0x0a, 0x09, 0x01, 0x07, 0x00, 0x41, 0x00, 0x28, 0x02, 0x00, 0x0b, 0x0b, 0x0a, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x04, 0x2a, 0x00, 0x00, 0x00 };

// (memory 1) (memory 1) (data (memory 1) (i32.const 0) "55")
// (export "get"): memory.copy moves the segment bytes from memory 1 to
// memory 0, then a plain load from memory 0 returns them. (memory.copy
// carries explicit dst/src memory indices; a memidx load is avoided on
// purpose — the interpreter's memarg field order differs from the spec,
// a pre-existing finding registered in the wave report, so this probe
// stays in spec encoding that wasmtime also validates: get -> 55.)
const PROBE_MULTI = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x05, 0x05, 0x02, 0x00, 0x01, 0x00, 0x01, 0x07, 0x07, 0x01, 0x03, 0x67, 0x65, 0x74, 0x00, 0x00, 0x0a, 0x13, 0x01, 0x11, 0x00, 0x41, 0x00, 0x41, 0x00, 0x41, 0x04, 0xfc, 0x0a, 0x00, 0x01, 0x41, 0x00, 0x28, 0x02, 0x00, 0x0b, 0x0b, 0x0b, 0x01, 0x02, 0x01, 0x41, 0x00, 0x0b, 0x04, 0x37, 0x00, 0x00, 0x00 };

/// Instantiates `bytes` in a fresh store, invokes function 0, and returns
/// its i32 result. The store is fully deinited before returning, so the
/// memory's physical protection key goes back to the pool with refcount 0
/// — the exact precondition of the reused-key scenario.
fn runOnce(allocator: std.mem.Allocator, bytes: []const u8) !i32 {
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

test "pkey - second instantiation in the same thread completes its zeroing" {
    const allocator = std.testing.allocator;
    // First instantiation + invoke. The invoke's execution window is what
    // used to seal this thread against the key.
    try std.testing.expectEqual(@as(i32, 7), try runOnce(allocator, &PROBE_FIRST));
    // The first memory was freed with runOnce's store, so its physical key
    // sits in the pool with refcount 0 and the second memory REUSES it
    // without a new pkey_alloc. On the base (Linux) this instantiation
    // faulted in MemoryInstance.init's @memset with SEGV_PKUERR: the
    // thread was still sealed from the first invoke and the reused key
    // carried no implicit grant. With the correction, acquisition grants
    // explicitly and windows save/restore, so the zeroing completes.
    try std.testing.expectEqual(@as(i32, 9), try runOnce(allocator, &PROBE_SECOND));
}

test "pkey - data segment applied on a second instantiation" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(i32, 7), try runOnce(allocator, &PROBE_FIRST));
    // Same reused-key precondition as above, but the second module also
    // carries an active data segment: instantiation must zero the memory
    // AND copy the segment (both are host writes to guest memory), and
    // the exported getter must read the segment value back.
    try std.testing.expectEqual(@as(i32, 42), try runOnce(allocator, &PROBE_DATA));
}

test "pkey - multi-memory module executes after a first invoke" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(i32, 7), try runOnce(allocator, &PROBE_FIRST));
    // The multi-memory module's two memories hold DISTINCT physical keys
    // while both are live. Its getter copies the segment bytes out of
    // memory 1 during the execution: the execution window must cover
    // every memory of the store, not only index 0 (the old window
    // granted and sealed only the first memory's key).
    try std.testing.expectEqual(@as(i32, 55), try runOnce(allocator, &PROBE_MULTI));
}
