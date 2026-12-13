//! gc_fase3_regression_test.zig — Regression tests for the GC Phase 3.0
//! foundation: mailbox hygiene (consume-and-clear) and the JitContext
//! frame publication stack, plus the executed resolution of the lazy
//! registration offset question (study item 5.5).
//!
//! Test 1 drives the real allocation helper (jit_gc_struct_new) with a
//! hand-built JitContext, exactly as generated code does: a first
//! function that has heap locals writes the statepoint mailbox pair
//! before each allocation; a second function with no heap locals then
//! allocates without ever writing the mailbox. On the Phase 2 base the
//! first function's pair survived its helper calls and the second
//! function's allocations republished it against the dead frame (the
//! keeper below stayed alive through a frame that no longer exists).
//! With consume-and-clear the pair is published exactly once, the
//! mailbox reads (0, 0) after every helper call, and the keeper is
//! swept once nothing live reaches it.
//!
//! Test 3 compiles the Phase 2 probe module through the lazy path and
//! checks the registration offsets end to end: a lazily compiled
//! function's dispatcher entry keeps code_offset 0 (its code lives in
//! the lazy compiler's own memory, not in the dispatcher buffer), so
//! the raw site offset registered by the lazy path equals the eager
//! formula's func.code_offset + site.code_offset, and the run returns
//! 42 with the keeper resolved by statepoint id.

const std = @import("std");
const zygos = @import("zygos");

// The Phase 2 discriminant probe (keeper struct with field 42 in a
// structref local, 150 garbage allocations, read-back check). Bytes
// generated and verified by decode-back against the spec; generator
// and corpus preserved in the builder workspace (correcao-gc-fase2/).
const PROBE_JIT_LOCAL = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x09, 0x02, 0x5f, 0x01, 0x7f, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x01, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, 0x0a, 0x38, 0x01, 0x36, 0x02, 0x01, 0x6b, 0x01, 0x7f, 0x41, 0x2a, 0xfb, 0x00, 0x00, 0x21, 0x00, 0x03, 0x40, 0x41, 0x07, 0xfb, 0x00, 0x00, 0x1a, 0x20, 0x01, 0x41, 0x01, 0x6a, 0x22, 0x01, 0x41, 0x96, 0x01, 0x48, 0x0d, 0x00, 0x0b, 0x20, 0x00, 0xfb, 0x02, 0x00, 0x00, 0x41, 0x2a, 0x47, 0x04, 0x40, 0x00, 0x0b, 0x20, 0x00, 0xfb, 0x02, 0x00, 0x00, 0x0b };

const ProbeCtx = struct {
    store: *zygos.vm.Store,
    interp: *zygos.vm.Interpreter,
    jit_ctx: *zygos.jit.JitContext,
    collections_with_frame: usize = 0,
    collections_without_frame: usize = 0,
    max_depth_seen: u32 = 0,
    last_frame_id: u64 = 0,

    fn hook(ctx: ?*anyopaque) zygos.WasmError!void {
        const self: *ProbeCtx = @ptrCast(@alignCast(ctx orelse return));
        if (self.store.gc_heap.jit_active_frame) |frame| {
            self.collections_with_frame += 1;
            self.last_frame_id = frame.statepoint_id orelse 0;
        } else {
            self.collections_without_frame += 1;
        }
        if (self.jit_ctx.gc_frame_depth > self.max_depth_seen) {
            self.max_depth_seen = self.jit_ctx.gc_frame_depth;
        }
        try self.interp.collectGarbage();
    }
};

test "GC Phase 3.0 - a consumed mailbox pair is never republished by a later allocation" {
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    // Hand-built module with a single struct type (one i32 field), the
    // same shape tests/gc_test.zig builds for the runtime helpers.
    var mod = zygos.module.Module{
        .allocator = allocator,
        .types = try allocator.alloc(zygos.types.CompositeType, 1),
    };
    const s0_fields = try allocator.alloc(zygos.types.FieldType, 1);
    s0_fields[0] = .{ .storage = .{ .val = .i32 }, .mutable = true };
    mod.types[0] = .{
        .def = .{ .struct_type = .{ .fields = s0_fields } },
        .super_types = &.{},
        .is_final = true,
        .rec_group_id = 0,
    };
    defer mod.deinit();

    const inst = try allocator.create(zygos.vm.Instance);
    inst.* = .{
        .store = &store,
        .module = &mod,
        .allocator = allocator,
        .types = try zygos.vm.cloneCompositeTypes(allocator, mod.types),
    };
    defer inst.deinit();
    store.active_instance = inst;

    var interp = zygos.vm.Interpreter.init(allocator, &store, 0);
    defer interp.deinit();

    var jit_ctx = zygos.jit.JitContext{ .store = &store };

    var probe = ProbeCtx{ .store = &store, .interp = &interp, .jit_ctx = &jit_ctx };
    store.gc_heap.collect_garbage_fn = ProbeCtx.hook;
    store.gc_heap.collect_garbage_ctx = &probe;

    store.safepoint_mgr.registerThread();
    defer store.safepoint_mgr.unregisterThread();

    const heap = &store.gc_heap;
    const keeper_id = try heap.allocStruct(0, &.{.{ .i32 = 42 }});

    // A statepoint whose only root is frame slot offset 8, and a fake
    // frame whose [rbp - 8] slot holds the keeper's id: the frame of
    // the first function, dead by the time the second one allocates.
    const sp_id = zygos.jit.gc_statepoints.nextStatepointId();
    try heap.registerJitStatepoint(sp_id, 0, &.{.{ .kind = .stack_slot, .index = 8 }});
    var frame_slots: [8]u64 = @splat(0);
    frame_slots[1] = @intCast(keeper_id);
    const fake_rbp: u64 = @intCast(@intFromPtr(&frame_slots) + 16);

    // Cycle 1: a function with heap locals. Generated code writes the
    // mailbox pair right before every allocation helper call; each
    // call must consume it (mailbox back to (0, 0), stack depth back
    // to 0), and the collections fired inside keep the keeper alive
    // through the published frame.
    for (0..150) |_| {
        jit_ctx.gc_statepoint_id = sp_id;
        jit_ctx.gc_frame_ptr = fake_rbp;
        _ = zygos.jit.impl.jit_gc_struct_new(&jit_ctx, 0, 7, 0);
        try std.testing.expectEqual(@as(u64, 0), jit_ctx.gc_statepoint_id);
        try std.testing.expectEqual(@as(u64, 0), jit_ctx.gc_frame_ptr);
        try std.testing.expectEqual(@as(u32, 0), jit_ctx.gc_frame_depth);
    }
    try std.testing.expect(probe.collections_with_frame >= 1);
    try std.testing.expectEqual(sp_id, probe.last_frame_id);
    try std.testing.expectEqual(@as(u32, 1), probe.max_depth_seen);
    const kept = try heap.getStruct(keeper_id);
    try std.testing.expectEqual(@as(i32, 42), kept.fields[0].i32);

    // Cycle 2: a function with no heap locals allocates 150 more
    // structs and never writes the mailbox. No collection may see a
    // published frame now, and the keeper, reachable only from the
    // dead frame, is swept.
    probe.collections_with_frame = 0;
    probe.collections_without_frame = 0;
    for (0..150) |_| {
        _ = zygos.jit.impl.jit_gc_struct_new(&jit_ctx, 0, 9, 0);
    }
    try std.testing.expectEqual(@as(usize, 0), probe.collections_with_frame);
    try std.testing.expect(probe.collections_without_frame >= 1);
    if (heap.getStruct(keeper_id)) |_| {
        return error.TestExpectedSweep;
    } else |_| {}
}

test "GC Phase 3.0 - publication stack pushes and pops symmetrically" {
    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var ctx = zygos.jit.JitContext{ .store = &store };
    try std.testing.expectEqual(@as(u32, 0), ctx.gc_frame_depth);
    try std.testing.expect(ctx.popGcFrame() == null);

    for (0..32) |i| {
        try std.testing.expect(ctx.pushGcFrame(@intCast(i + 1), @intCast(0x1000 + i)));
    }
    try std.testing.expectEqual(@as(u32, 32), ctx.gc_frame_depth);
    try std.testing.expect(!ctx.pushGcFrame(99, 99));
    try std.testing.expectEqual(@as(u32, 32), ctx.gc_frame_depth);

    var i: u32 = 32;
    while (i > 0) {
        i -= 1;
        const slot = ctx.popGcFrame() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u64, i + 1), slot.statepoint_id);
        try std.testing.expectEqual(@as(u64, 0x1000 + i), slot.frame_ptr);
    }
    try std.testing.expectEqual(@as(u32, 0), ctx.gc_frame_depth);
    try std.testing.expect(ctx.popGcFrame() == null);
}

const LazyHarness = struct {
    mod: zygos.Module,
    store: zygos.vm.Store,
    linker: zygos.Linker,
    inst: *zygos.vm.Instance,
    interp: zygos.vm.Interpreter,

    fn initInto(self: *LazyHarness, allocator: std.mem.Allocator) !void {
        self.mod = try zygos.parse(allocator, &PROBE_JIT_LOCAL);
        errdefer self.mod.deinit();
        self.store = zygos.vm.Store.init(allocator);
        errdefer self.store.deinit();
        self.linker = zygos.Linker.init(allocator);
        errdefer self.linker.deinit();
        self.inst = try zygos.instantiate(allocator, &self.store, &self.mod, &self.linker);
        errdefer self.inst.deinit();
        self.store.active_instance = self.inst;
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

    fn deinit(self: *LazyHarness) void {
        self.interp.deinit();
        self.inst.deinit();
        self.linker.deinit();
        self.store.deinit();
        self.mod.deinit();
    }
};

test "GC Phase 3.0 - lazy registration offsets match the eager formula (study 5.5)" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var h: LazyHarness = undefined;
    try h.initInto(allocator);
    defer h.deinit();

    const disp = try zygos.jit.impl.call_bridge.compileModuleJitLazy(allocator, &h.mod, false);
    defer {
        disp.detachFromStore(&h.store);
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    disp.attachToStore(&h.store);

    h.store.safepoint_mgr.registerThread();
    defer h.store.safepoint_mgr.unregisterThread();

    // First invoke compiles the function on demand through the lazy
    // path; the keeper survives the collection fired inside it, which
    // proves the lazy registration serves the live by-id walk.
    const result = try disp.invoke(&h.store, 0, &.{});
    try std.testing.expectEqual(@as(i64, 42), result);

    const func = disp.compiled_funcs.items[0];
    try std.testing.expect(!func.is_lazy);
    // The lazy path never assigns a dispatcher-buffer offset: the code
    // lives in the lazy compiler's own memory, and the entry keeps the
    // code_offset 0 it was created with. The raw site offset the lazy
    // registration used is therefore exactly the eager formula's
    // func.code_offset + site.code_offset.
    try std.testing.expectEqual(@as(usize, 0), func.code_offset);
    try std.testing.expectEqual(@as(usize, 2), func.gc_statepoints.len);

    const table = h.store.gc_heap.jit_statepoints orelse return error.TestUnexpectedResult;
    const rle = h.store.gc_heap.jit_rle_table orelse return error.TestUnexpectedResult;
    for (func.gc_statepoints) |site| {
        const sp = table.findStatepointById(site.id) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(func.code_offset + @as(usize, site.code_offset), sp.code_offset);
        try std.testing.expectEqual(@as(usize, 1), sp.countRoots());
        try std.testing.expect(rle.findById(site.id) != null);
    }
}
