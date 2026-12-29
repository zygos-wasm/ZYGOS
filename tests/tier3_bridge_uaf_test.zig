const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const aot = zygos.aot;
const bg_artifacts = zygos.jit.impl.call_bridge.bg_artifacts;

fn appendUleb(buf: *std.ArrayList(u8), a: std.mem.Allocator, val: u64) !void {
    var v = val;
    while (true) {
        var byte: u8 = @intCast(v & 0x7F);
        v >>= 7;
        if (v != 0) byte |= 0x80;
        try buf.append(a, byte);
        if (v == 0) break;
    }
}

fn appendSection(wasm: *std.ArrayList(u8), a: std.mem.Allocator, id: u8, payload: []const u8) !void {
    try wasm.append(a, id);
    try appendUleb(wasm, a, payload.len);
    try wasm.appendSlice(a, payload);
}

fn appendFuncBody(code_sec: *std.ArrayList(u8), a: std.mem.Allocator, instrs: []const u8) !void {
    var body = std.ArrayList(u8).empty;
    defer body.deinit(a);
    try body.append(a, 0); // 0 local groups
    try body.appendSlice(a, instrs);
    try body.append(a, 0x0B); // end
    try appendUleb(code_sec, a, body.items.len);
    try code_sec.appendSlice(a, body.items);
}

/// Builds a single-memory module (min=1, max=4):
/// func 0: grow_and_write(delta: i32, offset: i32, val: i32) -> i32
///   prev = memory.grow(delta); i32.store(offset, val); return prev
/// func 1: read_word(offset: i32) -> i32
///   return i32.load(offset)
/// func 2: grow_twice_and_write(val_a: i32, val_b: i32) -> i32
///   _ = memory.grow(1); i32.store(65536, val_a);
///   prev2 = memory.grow(1); i32.store(131072, val_b); return prev2
fn buildGrowBridgeModule(a: std.mem.Allocator) ![]u8 {
    var wasm = std.ArrayList(u8).empty;
    errdefer wasm.deinit(a);
    try wasm.appendSlice(a, &[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });

    // Types: 0=(i32,i32,i32)->(i32), 1=(i32)->(i32), 2=(i32,i32)->(i32)
    try appendSection(&wasm, a, 1, &[_]u8{
        3,
        0x60,
        3,
        0x7F,
        0x7F,
        0x7F,
        1,
        0x7F,
        0x60,
        1,
        0x7F,
        1,
        0x7F,
        0x60,
        2,
        0x7F,
        0x7F,
        1,
        0x7F,
    });
    try appendSection(&wasm, a, 3, &[_]u8{ 3, 0, 1, 2 });
    // Memory 0: min=1, max=4
    try appendSection(&wasm, a, 5, &[_]u8{ 1, 0x01, 1, 4 });

    var code_sec = std.ArrayList(u8).empty;
    defer code_sec.deinit(a);
    try code_sec.append(a, 3);

    // func 0: grow_and_write(delta, offset, val) -> prev_pages
    try appendFuncBody(&code_sec, a, &[_]u8{
        0x20, 0, // local.get delta
        0x40, 0, // memory.grow 0
        0x20, 1, // local.get offset
        0x20, 2, // local.get val
        0x36, 2, 0, // i32.store align=2 offset=0
    });
    // func 1: read_word(offset) -> i32
    try appendFuncBody(&code_sec, a, &[_]u8{
        0x20, 0, // local.get offset
        0x28, 2, 0, // i32.load align=2 offset=0
    });
    // func 2: grow_twice_and_write(val_a, val_b) -> prev2
    {
        var b = std.ArrayList(u8).empty;
        defer b.deinit(a);
        try b.appendSlice(a, &[_]u8{
            0x41, 1, // i32.const 1
            0x40, 0, // memory.grow 0
            0x1A, // drop
            0x41, 0x80, 0x80, 0x04, // i32.const 65536
            0x20, 0, // local.get val_a
            0x36, 2, 0, // i32.store
            0x41, 1, // i32.const 1
            0x40, 0, // memory.grow 0 (leaves prev2 on stack)
            0x41, 0x80, 0x80, 0x08, // i32.const 131072
            0x20, 1, // local.get val_b
            0x36, 2, 0, // i32.store
        });
        try appendFuncBody(&code_sec, a, b.items);
    }

    try appendSection(&wasm, a, 10, code_sec.items);
    return wasm.toOwnedSlice(a);
}

test "Tier-3 bridge: memory.grow inside Tier-3 leaves JitContext and Store with valid single-owner base" {
    if (comptime builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const a = std.testing.allocator;

    const wasm = try buildGrowBridgeModule(a);
    defer a.free(wasm);

    var dec = zygos.Decoder.init(wasm);
    var mod = try dec.decode(a);
    defer mod.deinit();

    var store = zygos.Store.init(a);
    defer store.deinit();
    var linker = zygos.Linker.init(a);
    defer linker.deinit();
    const vm_inst = try zygos.instantiate(a, &store, &mod, &linker);
    defer vm_inst.deinit();
    store.active_instance = vm_inst;

    var comp = aot.AotCompiler.init(a);
    var aot_inst = try comp.compile(&mod);
    defer aot_inst.deinit();

    const mem0 = &store.mems.items[vm_inst.mem_addrs[0]];
    std.mem.writeInt(u32, mem0.data[0..4], 0x1122_3344, .little);

    var jit_ctx = zygos.jit.impl.JitContext{
        .store = &store,
        .memory_base = mem0.data.ptr,
        .memory_size = mem0.data.len,
        .num_memories = 1,
    };
    jit_ctx.memories_bases[0] = mem0.data.ptr;
    jit_ctx.memories_sizes[0] = mem0.data.len;

    const params_f0 = [_]zygos.types.ValType{ .i32, .i32, .i32 };
    const meta0 = bg_artifacts.Tier3BridgeMeta{
        .allocator = a,
        .tier3_fn_ptr = aot_inst.memory.ptr + aot_inst.function_offsets[0],
        .param_types = &params_f0,
        .result_type = .i32,
        .module = &mod,
        .globals_scratch = &.{},
    };
    const stub0 = try bg_artifacts.emitTier3AbiBridgeStub(a, null, &meta0);
    defer if (stub0.mem) |m| {
        var mut_m = m;
        mut_m.deinit();
    };

    const params_f1 = [_]zygos.types.ValType{.i32};
    const meta1 = bg_artifacts.Tier3BridgeMeta{
        .allocator = a,
        .tier3_fn_ptr = aot_inst.memory.ptr + aot_inst.function_offsets[1],
        .param_types = &params_f1,
        .result_type = .i32,
        .module = &mod,
        .globals_scratch = &.{},
    };
    const stub1 = try bg_artifacts.emitTier3AbiBridgeStub(a, null, &meta1);
    defer if (stub1.mem) |m| {
        var mut_m = m;
        mut_m.deinit();
    };

    const fn0 = @as(*const fn (*zygos.jit.impl.JitContext, i64, i64, i64) callconv(.c) i64, @ptrCast(@alignCast(stub0.ptr)));
    const fn1 = @as(*const fn (*zygos.jit.impl.JitContext, i64) callconv(.c) i64, @ptrCast(@alignCast(stub1.ptr)));

    // Grow by 1 page (1 -> 2 pages) and write 0xCAFE_BABE at offset 70000 inside Tier-3.
    const prev_pages = fn0(&jit_ctx, 1, 70000, @as(i64, @bitCast(@as(u64, 0x0000_0000_CAFE_BABE))));
    try std.testing.expectEqual(@as(i64, 1), prev_pages);

    // After syncVmContextToJitContext returns, JitContext.memory_base must be live and writable.
    try std.testing.expect(jit_ctx.memory_base != null);
    try std.testing.expectEqual(@as(usize, 131072), jit_ctx.memory_size);
    try std.testing.expectEqual(jit_ctx.memory_base, jit_ctx.memories_bases[0]);
    try std.testing.expectEqual(@as(usize, 131072), jit_ctx.memories_sizes[0]);

    const base = jit_ctx.memory_base.?;
    try std.testing.expectEqual(@as(u32, 0x1122_3344), std.mem.readInt(u32, base[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), std.mem.readInt(u32, base[70000..70004], .little));

    // Write through JitContext.memory_base and observe through both Store and subsequent Tier-3 call.
    std.mem.writeInt(u32, base[70004..70008], 0x5566_7788, .little);
    const updated_mem0 = &store.mems.items[vm_inst.mem_addrs[0]];
    try std.testing.expectEqual(@as(usize, 131072), updated_mem0.data.len);
    try std.testing.expectEqual(updated_mem0.data.ptr, base);
    try std.testing.expectEqual(@as(u32, 0x5566_7788), std.mem.readInt(u32, updated_mem0.data[70004..70008], .little));

    const read_back = fn1(&jit_ctx, 70004);
    try std.testing.expectEqual(@as(u32, 0x5566_7788), @as(u32, @truncate(@as(u64, @bitCast(read_back)))));
}

test "Tier-3 bridge: double memory.grow inside one invocation preserves data with zero leaks" {
    if (comptime builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const a = std.testing.allocator;

    const wasm = try buildGrowBridgeModule(a);
    defer a.free(wasm);

    var dec = zygos.Decoder.init(wasm);
    var mod = try dec.decode(a);
    defer mod.deinit();

    var store = zygos.Store.init(a);
    defer store.deinit();
    var linker = zygos.Linker.init(a);
    defer linker.deinit();
    const vm_inst = try zygos.instantiate(a, &store, &mod, &linker);
    defer vm_inst.deinit();
    store.active_instance = vm_inst;

    var comp = aot.AotCompiler.init(a);
    var aot_inst = try comp.compile(&mod);
    defer aot_inst.deinit();

    const mem0 = &store.mems.items[vm_inst.mem_addrs[0]];
    var jit_ctx = zygos.jit.impl.JitContext{
        .store = &store,
        .memory_base = mem0.data.ptr,
        .memory_size = mem0.data.len,
        .num_memories = 1,
    };
    jit_ctx.memories_bases[0] = mem0.data.ptr;
    jit_ctx.memories_sizes[0] = mem0.data.len;

    const params_f2 = [_]zygos.types.ValType{ .i32, .i32 };
    const meta2 = bg_artifacts.Tier3BridgeMeta{
        .allocator = a,
        .tier3_fn_ptr = aot_inst.memory.ptr + aot_inst.function_offsets[2],
        .param_types = &params_f2,
        .result_type = .i32,
        .module = &mod,
        .globals_scratch = &.{},
    };
    const stub2 = try bg_artifacts.emitTier3AbiBridgeStub(a, null, &meta2);
    defer if (stub2.mem) |m| {
        var mut_m = m;
        mut_m.deinit();
    };

    const fn2 = @as(*const fn (*zygos.jit.impl.JitContext, i64, i64) callconv(.c) i64, @ptrCast(@alignCast(stub2.ptr)));
    const prev2 = fn2(&jit_ctx, 0x1010_2020, 0x3030_4040);
    try std.testing.expectEqual(@as(i64, 2), prev2);
    try std.testing.expectEqual(@as(usize, 196608), jit_ctx.memory_size);

    const base = jit_ctx.memory_base.?;
    try std.testing.expectEqual(@as(u32, 0x1010_2020), std.mem.readInt(u32, base[65536..65540], .little));
    try std.testing.expectEqual(@as(u32, 0x3030_4040), std.mem.readInt(u32, base[131072..131076], .little));
    const updated_mem0 = &store.mems.items[vm_inst.mem_addrs[0]];
    try std.testing.expectEqual(@as(u32, 0x1010_2020), std.mem.readInt(u32, updated_mem0.data[65536..65540], .little));
    try std.testing.expectEqual(@as(u32, 0x3030_4040), std.mem.readInt(u32, updated_mem0.data[131072..131076], .little));
}

test "syncVmContextToJitContext: direct owned VmContext with retired_allocs transfers to Store without UAF or leak" {
    const a = std.testing.allocator;

    const wasm = try buildGrowBridgeModule(a);
    defer a.free(wasm);

    var dec = zygos.Decoder.init(wasm);
    var mod = try dec.decode(a);
    defer mod.deinit();

    var store = zygos.Store.init(a);
    defer store.deinit();
    var linker = zygos.Linker.init(a);
    defer linker.deinit();
    const vm_inst = try zygos.instantiate(a, &store, &mod, &linker);
    defer vm_inst.deinit();
    store.active_instance = vm_inst;

    const mem0 = &store.mems.items[vm_inst.mem_addrs[0]];
    std.mem.writeInt(u32, mem0.data[0..4], 0xAABB_CCDD, .little);

    var jit_ctx = zygos.jit.impl.JitContext{
        .store = &store,
        .memory_base = mem0.data.ptr,
        .memory_size = mem0.data.len,
        .num_memories = 1,
    };
    jit_ctx.memories_bases[0] = mem0.data.ptr;
    jit_ctx.memories_sizes[0] = mem0.data.len;

    var vmctx: aot.VmContext = undefined;
    bg_artifacts.jitContextToVmContext(&jit_ctx, &vmctx, &store, &mod, &.{});

    // Explicitly exercise the standalone aotMemoryGrowRuntimeHelper twice so
    // owns_current_memory == 1 and retired_allocs != null simultaneously.
    try std.testing.expectEqual(@as(i32, 1), aot.aotMemoryGrowRuntimeHelper(&vmctx, 1));
    std.mem.writeInt(u32, vmctx.memory_base.?[65536..65540], 0xDEAD_1111, .little);
    try std.testing.expectEqual(@as(i32, 2), aot.aotMemoryGrowRuntimeHelper(&vmctx, 1));
    std.mem.writeInt(u32, vmctx.memory_base.?[131072..131076], 0xBEEF_2222, .little);
    try std.testing.expectEqual(@as(u32, 1), vmctx.owns_current_memory);
    try std.testing.expect(vmctx.retired_allocs != null);

    bg_artifacts.syncVmContextToJitContext(&vmctx, &jit_ctx, &store, &.{});

    // vmctx temporary buffers and retired list are released; JitContext points to Store's MemoryInstance.
    try std.testing.expectEqual(@as(u32, 0), vmctx.owns_current_memory);
    try std.testing.expect(vmctx.memory_base == null);
    try std.testing.expect(vmctx.retired_allocs == null);

    try std.testing.expectEqual(@as(usize, 196608), jit_ctx.memory_size);
    const live_base = jit_ctx.memory_base.?;
    try std.testing.expectEqual(@as(u32, 0xAABB_CCDD), std.mem.readInt(u32, live_base[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xDEAD_1111), std.mem.readInt(u32, live_base[65536..65540], .little));
    try std.testing.expectEqual(@as(u32, 0xBEEF_2222), std.mem.readInt(u32, live_base[131072..131076], .little));
    std.mem.writeInt(u32, live_base[131076..131080], 0x7777_8888, .little);
    try std.testing.expectEqual(@as(u32, 0x7777_8888), std.mem.readInt(u32, store.mems.items[vm_inst.mem_addrs[0]].data[131076..131080], .little));

    // Idempotent second sync must not double-free or clear JitContext.memory_base.
    bg_artifacts.syncVmContextToJitContext(&vmctx, &jit_ctx, &store, &.{});
    try std.testing.expectEqual(@as(u32, 0x7777_8888), std.mem.readInt(u32, jit_ctx.memory_base.?[131076..131080], .little));
}

test "syncVmContextToJitContext: empty Store owned grow, non-owned pass-through, and null-base edge cases" {
    const a = std.testing.allocator;

    const wasm = try buildGrowBridgeModule(a);
    defer a.free(wasm);
    var dec = zygos.Decoder.init(wasm);
    var mod = try dec.decode(a);
    defer mod.deinit();

    // 1. Empty Store (no active_instance, no MemoryInstance yet) + owned grow via aotMemoryGrowRuntimeHelper.
    {
        var store = zygos.Store.init(a);
        defer store.deinit();
        var jit_ctx = zygos.jit.impl.JitContext{ .store = &store };
        var vmctx: aot.VmContext = undefined;
        bg_artifacts.jitContextToVmContext(&jit_ctx, &vmctx, &store, &mod, &.{});

        try std.testing.expectEqual(@as(i32, 0), aot.aotMemoryGrowRuntimeHelper(&vmctx, 1));
        std.mem.writeInt(u32, vmctx.memory_base.?[4096..4100], 0x4242_9999, .little);

        bg_artifacts.syncVmContextToJitContext(&vmctx, &jit_ctx, &store, &.{});

        try std.testing.expectEqual(@as(u32, 0), vmctx.owns_current_memory);
        try std.testing.expect(jit_ctx.memory_base != null);
        try std.testing.expectEqual(@as(usize, 65536), jit_ctx.memory_size);
        try std.testing.expectEqual(@as(u32, 0x4242_9999), std.mem.readInt(u32, jit_ctx.memory_base.?[4096..4100], .little));
        std.mem.writeInt(u32, jit_ctx.memory_base.?[4100..4104], 0x1357_2468, .little);
        try std.testing.expectEqual(@as(usize, 1), store.mems.items.len);
        try std.testing.expectEqual(@as(u32, 0x1357_2468), std.mem.readInt(u32, store.mems.items[0].data[4100..4104], .little));
    }

    // 2. Non-owned pass-through (no grow) keeps borrowed buffer intact without freeing it.
    {
        var store = zygos.Store.init(a);
        defer store.deinit();
        var borrowed: [64]u8 = @splat(0x5A);
        var jit_ctx = zygos.jit.impl.JitContext{
            .store = &store,
            .memory_base = &borrowed,
            .memory_size = borrowed.len,
        };
        var vmctx: aot.VmContext = undefined;
        bg_artifacts.jitContextToVmContext(&jit_ctx, &vmctx, &store, &mod, &.{});

        bg_artifacts.syncVmContextToJitContext(&vmctx, &jit_ctx, &store, &.{});
        try std.testing.expectEqual(@as(?[*]u8, &borrowed), jit_ctx.memory_base);
        try std.testing.expectEqual(@as(usize, 64), jit_ctx.memory_size);
        try std.testing.expectEqual(@as(u8, 0x5A), jit_ctx.memory_base.?[0]);
    }

    // 3. Owned flag with null base clears owns_current_memory cleanly without crashing.
    {
        var store = zygos.Store.init(a);
        defer store.deinit();
        var jit_ctx = zygos.jit.impl.JitContext{ .store = &store };
        var vmctx: aot.VmContext = undefined;
        bg_artifacts.jitContextToVmContext(&jit_ctx, &vmctx, &store, &mod, &.{});
        vmctx.owns_current_memory = 1;
        vmctx.memory_base = null;
        vmctx.memory_size = 0;

        bg_artifacts.syncVmContextToJitContext(&vmctx, &jit_ctx, &store, &.{});
        try std.testing.expectEqual(@as(u32, 0), vmctx.owns_current_memory);
        try std.testing.expect(jit_ctx.memory_base == null);
        try std.testing.expectEqual(@as(usize, 0), jit_ctx.memory_size);
    }
}

test "syncVmContextToJitContext: destination MemoryInstance grow failure publishes null instead of truncated size" {
    const a = std.testing.allocator;

    const wasm = try buildGrowBridgeModule(a);
    defer a.free(wasm);
    var dec = zygos.Decoder.init(wasm);
    var mod = try dec.decode(a);
    defer mod.deinit();

    // 1. Existing Store MemoryInstance capped at max=1 refuses grow from 1 to 2 pages (-1).
    {
        var store = zygos.Store.init(a);
        defer store.deinit();
        var linker = zygos.Linker.init(a);
        defer linker.deinit();
        const vm_inst = try zygos.instantiate(a, &store, &mod, &linker);
        defer vm_inst.deinit();
        store.active_instance = vm_inst;

        const mem0 = &store.mems.items[vm_inst.mem_addrs[0]];
        mem0.limits.max = 1;
        std.mem.writeInt(u32, mem0.data[0..4], 0x1122_3344, .little);

        var jit_ctx = zygos.jit.impl.JitContext{
            .store = &store,
            .memory_base = mem0.data.ptr,
            .memory_size = mem0.data.len,
            .num_memories = 1,
        };
        jit_ctx.memories_bases[0] = mem0.data.ptr;
        jit_ctx.memories_sizes[0] = mem0.data.len;

        var vmctx: aot.VmContext = undefined;
        bg_artifacts.jitContextToVmContext(&jit_ctx, &vmctx, &store, &mod, &.{});
        vmctx.memory_max_pages = 4;

        try std.testing.expectEqual(@as(i32, 1), aot.aotMemoryGrowRuntimeHelper(&vmctx, 1));
        try std.testing.expectEqual(@as(usize, 131072), vmctx.memory_size);
        std.mem.writeInt(u32, vmctx.memory_base.?[0..4], 0xDEAD_C0DE, .little);
        std.mem.writeInt(u32, vmctx.memory_base.?[65536..65540], 0xFACE_B00C, .little);

        bg_artifacts.syncVmContextToJitContext(&vmctx, &jit_ctx, &store, &.{});

        // Temporary owned buffer is freed cleanly.
        try std.testing.expectEqual(@as(u32, 0), vmctx.owns_current_memory);
        try std.testing.expect(vmctx.memory_base == null);
        try std.testing.expect(vmctx.retired_allocs == null);

        // Must publish (null, 0) rather than silently truncating to 65536 bytes.
        try std.testing.expect(jit_ctx.memory_base == null);
        try std.testing.expectEqual(@as(usize, 0), jit_ctx.memory_size);
        try std.testing.expect(jit_ctx.memories_bases[0] == null);
        try std.testing.expectEqual(@as(usize, 0), jit_ctx.memories_sizes[0]);

        // Existing Store memory was not partially overwritten by a truncated copy.
        try std.testing.expectEqual(@as(u32, 0x1122_3344), std.mem.readInt(u32, mem0.data[0..4], .little));
    }

    // 2. Empty Store materialization OOM must publish (null, 0) instead of keeping stale smaller buffer.
    {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        var store = zygos.Store.init(failing.allocator());
        defer store.deinit();

        var borrowed: [64]u8 = @splat(0x5A);
        var jit_ctx = zygos.jit.impl.JitContext{
            .store = &store,
            .memory_base = &borrowed,
            .memory_size = borrowed.len,
        };
        var vmctx: aot.VmContext = undefined;
        bg_artifacts.jitContextToVmContext(&jit_ctx, &vmctx, &store, &mod, &.{});

        try std.testing.expectEqual(@as(i32, 0), aot.aotMemoryGrowRuntimeHelper(&vmctx, 1));
        try std.testing.expectEqual(@as(usize, 65536), vmctx.memory_size);

        bg_artifacts.syncVmContextToJitContext(&vmctx, &jit_ctx, &store, &.{});

        try std.testing.expectEqual(@as(u32, 0), vmctx.owns_current_memory);
        try std.testing.expect(jit_ctx.memory_base == null);
        try std.testing.expectEqual(@as(usize, 0), jit_ctx.memory_size);
    }
}
