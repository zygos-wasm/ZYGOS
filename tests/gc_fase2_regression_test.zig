//! gc_fase2_regression_test.zig — Regression tests for the GC Phase 2
//! correction: minimal GC statepoints in the x86_64 baseline JIT.
//!
//! The embedded module is a hand-assembled probe, generated and verified by
//! decode-back against the spec (generator and corpus preserved in the
//! builder workspace: correcao-gc-fase2/gen_probes.py). $run keeps one
//! struct (field 42) in a structref local, then allocates 150 garbage
//! structs in a loop (nursery capacity is 100), so a collection fires from
//! inside the function while the keeper is reachable ONLY from the JIT
//! frame's local slot. After the loop the keeper's field is read back; the
//! function returns it, and traps if it is not 42.
//!
//! Run under the interpreter, the module returns 42 with or without the
//! phase (interpreter locals are collection roots). Run under the JIT on
//! the Phase 1 base, the keeper was swept and the read-back trapped. With
//! Phase 2 the JIT run returns 42: the allocation helpers publish the live
//! frame captured from the statepoint mailbox, and the collector walks it.

const std = @import("std");
const zygos = @import("zygos");

// $run: keeper struct (field 42) in local 0 (structref), 150 garbage
// allocations in a loop, then the keeper's field is checked and returned.
const PROBE_JIT_LOCAL = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x09, 0x02, 0x5f, 0x01, 0x7f, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x01, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x0a, 0x38, 0x01, 0x36, 0x02, 0x01, 0x6b, 0x01, 0x7f, 0x41, 0x2a, 0xfb, 0x00, 0x00, 0x21, 0x00, 0x03, 0x40, 0x41, 0x07, 0xfb, 0x00, 0x00, 0x1a, 0x20, 0x01, 0x41, 0x01, 0x6a, 0x22, 0x01, 0x41, 0x96, 0x01, 0x48, 0x0d, 0x00, 0x0b, 0x20, 0x00, 0xfb, 0x02, 0x00, 0x00, 0x41, 0x2a, 0x47, 0x04, 0x40, 0x00, 0x0b, 0x20, 0x00, 0xfb, 0x02, 0x00, 0x00, 0x0b };

const Harness = struct {
    mod: zygos.Module,
    store: zygos.vm.Store,
    linker: zygos.Linker,
    inst: *zygos.vm.Instance,
    interp: zygos.vm.Interpreter,

    // Out-param initialization: the instance and the hook context keep
    // pointers to the store and the interpreter, so their addresses must
    // be the final ones from the start (no by-value return).
    fn initInto(self: *Harness, allocator: std.mem.Allocator) !void {
        self.mod = try zygos.parse(allocator, &PROBE_JIT_LOCAL);
        errdefer self.mod.deinit();
        self.store = zygos.vm.Store.init(allocator);
        errdefer self.store.deinit();
        self.linker = zygos.Linker.init(allocator);
        errdefer self.linker.deinit();
        self.inst = try zygos.instantiate(allocator, &self.store, &self.mod, &self.linker);
        errdefer self.inst.deinit();
        self.store.active_instance = self.inst;
        // Bind the collection hook exactly as Interpreter.execute does,
        // with a real Interpreter as the collection context. This
        // interpreter has no frames of its own: the only roots it can add
        // beyond the store roots are the JIT frame's, which is the point.
        self.interp = zygos.vm.Interpreter.init(allocator, &self.store, 0);
        errdefer self.interp.deinit();
        self.store.gc_heap.collect_garbage_fn = struct {
            fn gc(ctx: ?*anyopaque) zygos.WasmError!void {
                const it: *zygos.vm.Interpreter = @ptrCast(@alignCast(ctx orelse return));
                try it.collectGarbage();
            }
        }.gc;
        self.store.gc_heap.collect_garbage_ctx = &self.interp;
    }

    fn deinit(self: *Harness) void {
        self.interp.deinit();
        self.inst.deinit();
        self.linker.deinit();
        self.store.deinit();
        self.mod.deinit();
    }
};

test "GC Phase 2 - object held only by a JIT local survives a collection fired inside the JIT" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var h: Harness = undefined;
    try h.initInto(allocator);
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

    // The function must really be JIT-compiled; otherwise the invoke would
    // fall back to the interpreter and the test would prove nothing.
    try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);
    try std.testing.expectEqual(.baseline, disp.compiled_funcs.items[0].tier);

    // Mirror Interpreter.execute: the executing thread is registered with
    // the safepoint manager while it runs (possibly JIT-compiled) code.
    h.store.safepoint_mgr.registerThread();
    defer h.store.safepoint_mgr.unregisterThread();

    // Before the fix the keeper was swept by the collection fired at the
    // nursery's 100-allocation threshold and this invoke trapped.
    const result = try disp.invoke(&h.store, 0, &.{});
    try std.testing.expectEqual(@as(i64, 42), result);
}

test "GC Phase 2 - attach registers the function statepoints in the store heap" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var h: Harness = undefined;
    try h.initInto(allocator);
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

    // The module has two struct.new sites (the keeper and the loop
    // garbage) and one heap-typed local, at frame slot offset 8.
    const func = disp.compiled_funcs.items[0];
    try std.testing.expectEqual(@as(usize, 2), func.gc_statepoints.len);
    try std.testing.expect(func.gc_statepoints[0].id != func.gc_statepoints[1].id);
    try std.testing.expectEqual(@as(usize, 1), func.gc_root_locations.len);
    try std.testing.expect(func.gc_root_locations[0].kind == .stack_slot);
    try std.testing.expectEqual(@as(u32, 8), func.gc_root_locations[0].index);

    // Both sites landed in the heap's table and in its RLE index.
    const table = h.store.gc_heap.jit_statepoints orelse return error.TestUnexpectedResult;
    const rle = h.store.gc_heap.jit_rle_table orelse return error.TestUnexpectedResult;
    for (func.gc_statepoints) |site| {
        const sp = table.findStatepointById(site.id) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 1), sp.countRoots());
        try std.testing.expect(rle.findById(site.id) != null);
    }
}

test "GC Phase 2 - a published JIT frame keeps its keeper alive, an unpublished one does not" {
    const allocator = std.testing.allocator;
    var h: Harness = undefined;
    try h.initInto(allocator);
    defer h.deinit();

    // Mirror Interpreter.execute: the collecting thread is registered.
    h.store.safepoint_mgr.registerThread();
    defer h.store.safepoint_mgr.unregisterThread();

    const heap = &h.store.gc_heap;
    const keeper_id = try heap.allocStruct(0, &.{.{ .i32 = 42 }});

    // A statepoint whose only root is frame slot offset 8, and a fake
    // frame whose [rbp - 8] slot holds the keeper's id.
    const sp_id = zygos.jit.gc_statepoints.nextStatepointId();
    try heap.registerJitStatepoint(sp_id, 0, &.{.{ .kind = .stack_slot, .index = 8 }});
    var frame_slots: [8]u64 = @splat(0);
    frame_slots[1] = @intCast(keeper_id);
    const fake_rbp: u64 = @intCast(@intFromPtr(&frame_slots) + 16);

    // Publish the frame exactly as the allocation helpers do.
    const FrameState = @typeInfo(@TypeOf(heap.jit_active_frame)).optional.child;
    var cpu = zygos.jit.CpuContext{};
    cpu.rbp = fake_rbp;
    var frame = FrameState.fromCpuContext(0, &cpu, 0, 0);
    frame.statepoint_id = sp_id;
    heap.jit_active_frame = frame;

    // 150 garbage allocations fire collections through the real hook;
    // the keeper is reachable only from the published frame.
    for (0..150) |_| {
        _ = try heap.allocStruct(0, &.{.{ .i32 = 7 }});
    }
    const kept = try heap.getStruct(keeper_id);
    try std.testing.expectEqual(@as(i32, 42), kept.fields[0].i32);

    // Without the published frame, the same pressure sweeps it.
    heap.jit_active_frame = null;
    for (0..150) |_| {
        _ = try heap.allocStruct(0, &.{.{ .i32 = 7 }});
    }
    if (heap.getStruct(keeper_id)) |_| {
        return error.TestExpectedSweep;
    } else |_| {}
}

test "GC Phase 2 - the same module under the interpreter is the control side" {
    const allocator = std.testing.allocator;
    var h: Harness = undefined;
    try h.initInto(allocator);
    defer h.deinit();

    var out: [1]zygos.Value = undefined;
    try h.inst.invokeFunctionIdx(0, &.{}, &out);
    try std.testing.expectEqual(@as(i32, 42), out[0].i32);
}
