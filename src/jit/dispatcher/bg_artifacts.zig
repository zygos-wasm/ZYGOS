const std = @import("std");
const builtin = @import("builtin");
const types = @import("../../types.zig");
const module_pkg = @import("../../module.zig");
const disp = @import("../dispatcher.zig");
const tramp = @import("trampoline.zig");
const osr_mod = @import("../osr.zig");
const mem_manager = @import("../mem_manager.zig");
const aot = @import("../../aot.zig");
const aot_instance = @import("../../aot/instance.zig");
const safepoints = @import("safepoints.zig");
const llvm_relocs = @import("llvm_relocations.zig");
const pending_artifacts = @import("pending_artifacts.zig");

pub const LlvmImportFrame = llvm_relocs.LlvmImportFrame;
pub const LlvmImportBridgeCtx = llvm_relocs.LlvmImportBridgeCtx;
pub const LlvmImportRelocations = llvm_relocs.LlvmImportRelocations;
pub const buildLlvmImportRelocations = llvm_relocs.buildLlvmImportRelocations;
pub const PendingBgArtifact = pending_artifacts.PendingBgArtifact;
pub const PendingBgArtifactMap = pending_artifacts.PendingBgArtifactMap;

const ArrayList = disp.ArrayList;
const ControlFlowGraph = disp.ControlFlowGraph;
const DeoptKey = disp.DeoptKey;
const DeoptMetadata = disp.DeoptMetadata;
const freeDeoptMetadata = disp.freeDeoptMetadata;

pub fn buildExceptionTable(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    label_offsets: anytype,
) ![]const tramp.JitCompiledFunc.JitExceptionTableEntry {
    if (cfg.try_blocks.items.len == 0) return &.{};
    const list = try allocator.alloc(tramp.JitCompiledFunc.JitExceptionTableEntry, cfg.try_blocks.items.len);
    for (cfg.try_blocks.items, 0..) |tb, idx| {
        list[idx] = .{
            .start_offset = label_offsets.get(tb.try_start_block) orelse 0,
            .end_offset = label_offsets.get(tb.try_end_block) orelse 0,
            .landing_pad_offset = label_offsets.get(tb.catch_block_id) orelse 0,
            .tag_idx = tb.tag_idx,
        };
    }
    return list;
}

pub fn collectOsrLoopEntries(
    allocator: std.mem.Allocator,
    func_idx: u32,
    num_params: u32,
    num_locals: u32,
    func_type: types.FuncType,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    label_offsets: *const std.AutoHashMap(u32, usize),
    used_callee_saved: []const u8,
    ctx_stack_offset: i32,
    is_true_leaf: bool,
) ![]osr_mod.OsrEntry {
    var list = std.ArrayList(osr_mod.OsrEntry).empty;
    errdefer {
        for (list.items) |*e| e.deinit();
        list.deinit(allocator);
    }

    const n_saved = used_callee_saved.len;
    const is_leaf_no_frame = is_true_leaf and (n_saved % 2 == 0);
    const padding: u32 = if (n_saved % 2 != 0) 8 else 0;
    const frame_alloc_size: u32 = if (is_true_leaf)
        padding
    else blk: {
        const stack_slots = if (builtin.os.tag == .windows) num_locals else num_locals + 1;
        break :blk std.mem.alignForward(u32, stack_slots * 8, 16) + 32 + padding;
    };

    var saved_arr: [16]u8 = @splat(0);
    const saved_len: u8 = @intCast(@min(n_saved, saved_arr.len));
    for (0..saved_len) |i| {
        saved_arr[i] = used_callee_saved[i];
    }

    const ret_type: ?types.ValType = if (func_type.results.len > 0) func_type.results[0] else null;

    for (cfg.blocks.items) |bb| {
        if (!bb.is_loop_header or bb.wasm_pc == 0) continue;
        const native_off = label_offsets.get(bb.id) orelse continue;

        var smap = disp.StackMap.init(allocator);
        errdefer smap.deinit();

        if (cfg.findOsrSnapshot(bb.wasm_pc)) |snap| {
            for (snap.vstack) |slot| {
                if (slot.vreg < reg_map.len and reg_map[slot.vreg] < 16) {
                    const phys = reg_map[slot.vreg];
                    try smap.vreg_to_reg.put(slot.vreg, phys);
                    try smap.osr_stack.append(.{
                        .reg = phys,
                        .val_type = slot.val_type,
                    });
                }
            }
            for (snap.control_frames) |cf| {
                try smap.osr_control.append(cf);
            }
            smap.has_osr_frame = true;
        }

        try list.append(allocator, .{
            .func_idx = func_idx,
            .wasm_pc = bb.wasm_pc,
            .native_offset = native_off,
            .block_id = bb.id,
            .num_locals = num_locals,
            .num_params = num_params,
            .has_return = func_type.results.len > 0,
            .return_type = ret_type,
            .ctx_stack_offset = ctx_stack_offset,
            .frame_alloc_size = frame_alloc_size,
            .used_callee_saved = saved_arr,
            .used_callee_saved_len = saved_len,
            .is_leaf_no_frame = is_leaf_no_frame,
            .stack_map = smap,
        });
    }

    return try list.toOwnedSlice(allocator);
}

pub fn freeOsrEntriesSlice(allocator: std.mem.Allocator, entries: []osr_mod.OsrEntry) void {
    for (entries) |*e| e.deinit();
    if (entries.len > 0) allocator.free(entries);
}

pub fn installOsrEntries(
    dest: *std.AutoHashMap(osr_mod.OsrKey, osr_mod.OsrEntry),
    entries: []osr_mod.OsrEntry,
    code_base: [*]const u8,
) void {
    for (entries) |*entry| {
        entry.code_base = code_base;
        const key = osr_mod.OsrKey{ .func_idx = entry.func_idx, .wasm_pc = entry.wasm_pc };
        const gop = dest.getOrPut(key) catch {
            entry.deinit();
            continue;
        };
        if (gop.found_existing) {
            gop.value_ptr.deinit();
        }
        gop.value_ptr.* = entry.*;
        entry.stack_map = disp.StackMap.init(entry.stack_map.vreg_to_reg.allocator);
    }
}

/// Patches direct intra-module call offsets inside a flat module code buffer prior to RX publication.
pub fn patchModuleCallOffsets(
    total_code: []u8,
    funcs: []const tramp.JitCompiledFunc,
    patches: []const disp.CallPatch,
) !void {
    for (patches) |patch| {
        var found_target = false;
        var target_offset: usize = 0;
        for (funcs) |f| {
            if (f.func_idx == patch.target_func_idx) {
                target_offset = f.code_offset;
                found_target = true;
                break;
            }
        }
        if (!found_target) return error.UnresolvedCallTarget;
        if (comptime builtin.cpu.arch == .aarch64) {
            const diff = @as(i64, @intCast(target_offset)) - @as(i64, @intCast(patch.patch_pos));
            const word_off = diff >> 2;
            if (word_off < -(1 << 25) or word_off >= (1 << 25)) return error.CallTargetOutOfRange;
            const imm26: u32 = @bitCast(@as(i32, @intCast(word_off)));
            const orig_word = std.mem.readInt(u32, total_code[patch.patch_pos..][0..4], .little);
            const bl_word: u32 = (orig_word & 0xFC000000) | (imm26 & 0x03FFFFFF);
            std.mem.writeInt(u32, total_code[patch.patch_pos..][0..4], bl_word, .little);
        } else if (comptime builtin.cpu.arch == .loongarch64) {
            // The LoongArch bl offset field is split (imm26[15:0]
            // in bits [25:10], imm26[25:16] in bits [9:0]), unlike
            // the contiguous aarch64 field, so the patch is its
            // own form; the offset is word-scaled from the bl
            // instruction itself, as on aarch64.
            const diff = @as(i64, @intCast(target_offset)) - @as(i64, @intCast(patch.patch_pos));
            const word_off = diff >> 2;
            if (word_off < -(1 << 25) or word_off >= (1 << 25)) return error.CallTargetOutOfRange;
            const imm26: u32 = @bitCast(@as(i32, @intCast(word_off)));
            const orig_word = std.mem.readInt(u32, total_code[patch.patch_pos..][0..4], .little);
            const bl_word: u32 = (orig_word & 0xFC000000) | ((imm26 & 0xFFFF) << 10) | ((imm26 >> 16) & 0x3FF);
            std.mem.writeInt(u32, total_code[patch.patch_pos..][0..4], bl_word, .little);
        } else if (comptime builtin.cpu.arch == .riscv64) {
            const diff = @as(i64, @intCast(target_offset)) - @as(i64, @intCast(patch.patch_pos));
            if (@mod(diff, 2) != 0 or diff < -(1 << 20) or diff >= (1 << 20)) return error.CallTargetOutOfRange;
            const uimm: u32 = @bitCast(@as(i32, @intCast(diff)));
            const orig_word = std.mem.readInt(u32, total_code[patch.patch_pos..][0..4], .little);
            const jal_word: u32 = (((uimm >> 20) & 1) << 31) |
                (((uimm >> 1) & 0x3FF) << 21) |
                (((uimm >> 11) & 1) << 20) |
                (((uimm >> 12) & 0xFF) << 12) |
                (orig_word & 0x00000FFF);
            std.mem.writeInt(u32, total_code[patch.patch_pos..][0..4], jal_word, .little);
        } else {
            const next_pc = patch.patch_pos + 4;
            const diff = @as(i64, @intCast(target_offset)) - @as(i64, @intCast(next_pc));
            if (diff < std.math.minInt(i32) or diff > std.math.maxInt(i32)) return error.CallTargetOutOfRange;
            std.mem.writeInt(i32, total_code[patch.patch_pos..][0..4], @intCast(diff), .little);
        }
    }
}

pub const Tier3BridgeMeta = struct {
    allocator: std.mem.Allocator,
    tier3_fn_ptr: *const anyopaque,
    param_types: []const types.ValType,
    result_type: ?types.ValType,
    module: *const module_pkg.Module,
    globals_scratch: []i64,
    imported_func_ptrs: []const *const anyopaque = &.{},
};

pub const Tier3BridgeEntry = struct {
    meta: Tier3BridgeMeta,
    stub_ptr: ?[*]const u8 = null,
    own_mem: ?disp.JitMemory = null,
    import_relocs: LlvmImportRelocations = .{},

    pub fn deinit(self: *Tier3BridgeEntry, allocator: std.mem.Allocator) void {
        if (self.meta.param_types.len > 0) allocator.free(self.meta.param_types);
        if (self.meta.globals_scratch.len > 0) allocator.free(self.meta.globals_scratch);
        self.import_relocs.deinit(allocator);
        if (self.own_mem) |*m| m.deinit();
    }
};

/// Adapts a runtime `JitContext` into an AOT/LLVM Tier 3 `VmContext`.
pub fn jitContextToVmContext(
    jit_ctx: *disp.JitContext,
    out_vmctx: *aot.VmContext,
    store: *@import("../../vm.zig").Store,
    mod: *const module_pkg.Module,
    globals_scratch: []i64,
) void {
    jitContextToVmContextWithImports(jit_ctx, out_vmctx, store, mod, globals_scratch, &.{});
}

/// Adapts a runtime `JitContext` into an AOT/LLVM Tier 3 `VmContext` with resolved imported function pointers.
pub fn jitContextToVmContextWithImports(
    jit_ctx: *disp.JitContext,
    out_vmctx: *aot.VmContext,
    store: *@import("../../vm.zig").Store,
    mod: *const module_pkg.Module,
    globals_scratch: []i64,
    imported_func_ptrs: []const *const anyopaque,
) void {
    var max_pages: u32 = 65536;
    if (mod.memories.len > 0) {
        if (mod.memories[0].limits.max) |m| max_pages = m;
    }

    var globals_ptr: ?[*]i64 = null;
    if (globals_scratch.len > 0) {
        if (store.active_instance) |inst| {
            const count = @min(inst.global_addrs.len, globals_scratch.len);
            for (0..count) |i| {
                const g_addr = inst.global_addrs[i];
                if (g_addr < store.globals.items.len) {
                    globals_scratch[i] = @bitCast(osr_mod.valueToRawU64(store.globals.items[g_addr].value));
                }
            }
            globals_ptr = globals_scratch.ptr;
        }
    }

    out_vmctx.* = .{
        .memory_base = jit_ctx.memory_base,
        .memory_size = jit_ctx.memory_size,
        .globals = globals_ptr,
        .epoch_ptr = store.epoch_ptr,
        .epoch_deadline = store.epoch_deadline,
        .stack_depth = store.call_stack_depth,
        .imported_funcs = if (imported_func_ptrs.len > 0) imported_func_ptrs.ptr else null,
        .trap_oob_ptr = &aot.trapOobHandler,
        .trap_epoch_ptr = &aot.trapEpochHandler,
        .trap_stack_ptr = &aot.trapStackHandler,
        .memory_grow_ptr = &aot.aotMemoryGrowRuntimeHelper,
        .memory_max_pages = max_pages,
        .memory_mutex = 0,
        .retired_allocs = null,
        .owns_current_memory = 0,
    };
}

/// Synchronizes modified mutable globals and linear memory metadata back from `VmContext`.
pub fn syncVmContextToJitContext(
    vmctx: *aot.VmContext,
    jit_ctx: *disp.JitContext,
    store: *@import("../../vm.zig").Store,
    globals_scratch: []const i64,
) void {
    if (store.active_instance) |inst| {
        const count = @min(inst.global_addrs.len, globals_scratch.len);
        for (0..count) |i| {
            const g_addr = inst.global_addrs[i];
            if (g_addr < store.globals.items.len and store.globals.items[g_addr].mutable) {
                store.globals.items[g_addr].value = osr_mod.rawToTypedValue(
                    store.globals.items[g_addr].value,
                    @bitCast(globals_scratch[i]),
                );
            }
        }
    }
    if (vmctx.owns_current_memory != 0) {
        if (vmctx.memory_base) |base| {
            jit_ctx.memory_base = base;
            jit_ctx.memory_size = vmctx.memory_size;
        }
        aot.freeVmContextMemory(vmctx);
    }
}

/// Invokes a Tier 3 LLVM / AOT typed-ABI native function from a JIT-ABI caller.
pub fn invokeTier3WithJitContext(
    meta: *const Tier3BridgeMeta,
    jit_ctx: *disp.JitContext,
    raw_args: [*]const u64,
) callconv(.c) i64 {
    var vmctx: aot.VmContext = undefined;
    jitContextToVmContextWithImports(
        jit_ctx,
        &vmctx,
        jit_ctx.store,
        meta.module,
        meta.globals_scratch,
        meta.imported_func_ptrs,
    );

    var call_args = aot_instance.NativeCallArgs{
        .func_ptr = meta.tier3_fn_ptr,
    };

    var stack_buf: [64]u64 = @splat(0);
    var stack_count: usize = 0;

    call_args.gp[0] = @intFromPtr(&vmctx);
    if (comptime builtin.os.tag == .windows) {
        for (meta.param_types, 0..) |pt, i| {
            const slot_idx = i + 1;
            const raw = raw_args[i];
            if (slot_idx < 4) {
                if (pt == .f32 or pt == .f64) {
                    call_args.fp[slot_idx] = raw;
                } else {
                    call_args.gp[slot_idx] = raw;
                }
            } else if (stack_count < stack_buf.len) {
                stack_buf[stack_count] = raw;
                stack_count += 1;
            }
        }
    } else {
        var gp_i: usize = 1;
        var fp_i: usize = 0;
        for (meta.param_types, 0..) |pt, i| {
            const raw = raw_args[i];
            if (pt == .f32 or pt == .f64) {
                if (fp_i < 8) {
                    call_args.fp[fp_i] = raw;
                    fp_i += 1;
                } else if (stack_count < stack_buf.len) {
                    stack_buf[stack_count] = raw;
                    stack_count += 1;
                }
            } else {
                if (gp_i < 6) {
                    call_args.gp[gp_i] = raw;
                    gp_i += 1;
                } else if (stack_count < stack_buf.len) {
                    stack_buf[stack_count] = raw;
                    stack_count += 1;
                }
            }
        }
    }
    if (stack_count > 0) {
        call_args.stack_ptr = &stack_buf;
        call_args.stack_count = stack_count;
    }

    const prev_armed = aot.is_trap_jmp_armed;
    aot.is_trap_jmp_armed = true;
    defer {
        aot.is_trap_jmp_armed = prev_armed;
        syncVmContextToJitContext(&vmctx, jit_ctx, jit_ctx.store, meta.globals_scratch);
    }

    aot_instance.invokeNativeAbi(&call_args);

    if (meta.result_type) |rt| {
        return switch (rt) {
            .f32 => @bitCast(@as(u64, @as(u32, @truncate(call_args.out_xmm0)))),
            .f64 => @bitCast(call_args.out_xmm0),
            else => @bitCast(call_args.out_rax),
        };
    }
    return 0;
}

/// Emits an x86_64 JIT-ABI wrapper (`fn(*JitContext, ...args) callconv(.c) i64`)
/// that translates calls through `invokeTier3WithJitContext`.
pub fn emitTier3AbiBridgeStub(
    allocator: std.mem.Allocator,
    slab_alloc: ?*mem_manager.JitSlabAllocator,
    meta: *const Tier3BridgeMeta,
) !struct { ptr: [*]const u8, mem: ?disp.JitMemory } {
    if (comptime builtin.cpu.arch != .x86_64) return error.UnsupportedArchitecture;

    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);

    const meta_addr: u64 = @intFromPtr(meta);
    const cb_addr: u64 = @intFromPtr(&invokeTier3WithJitContext);

    if (comptime builtin.os.tag == .windows) {
        try code.appendSlice(allocator, &.{ 0xF3, 0x0F, 0x1E, 0xFA }); // endbr64
        try code.appendSlice(allocator, &.{ 0x48, 0x83, 0xEC, 0x58 }); // sub rsp, 88
        try code.appendSlice(allocator, &.{ 0x48, 0x89, 0x54, 0x24, 0x20 });
        try code.appendSlice(allocator, &.{ 0x4C, 0x89, 0x44, 0x24, 0x28 });
        try code.appendSlice(allocator, &.{ 0x4C, 0x89, 0x4C, 0x24, 0x30 });
        try code.appendSlice(allocator, &.{ 0x48, 0x8B, 0x84, 0x24, 0x80, 0x00, 0x00, 0x00 });
        try code.appendSlice(allocator, &.{ 0x48, 0x89, 0x44, 0x24, 0x38 });
        try code.appendSlice(allocator, &.{ 0x48, 0x8B, 0x84, 0x24, 0x88, 0x00, 0x00, 0x00 });
        try code.appendSlice(allocator, &.{ 0x48, 0x89, 0x44, 0x24, 0x40 });
        try code.appendSlice(allocator, &.{ 0x48, 0x8B, 0x84, 0x24, 0x90, 0x00, 0x00, 0x00 });
        try code.appendSlice(allocator, &.{ 0x48, 0x89, 0x44, 0x24, 0x48 });
        try code.appendSlice(allocator, &.{ 0x48, 0x89, 0xCA });
        try code.appendSlice(allocator, &.{ 0x48, 0xB9 });
        try code.appendSlice(allocator, &std.mem.toBytes(meta_addr));
        try code.appendSlice(allocator, &.{ 0x4C, 0x8D, 0x44, 0x24, 0x20 });
        try code.appendSlice(allocator, &.{ 0x48, 0xB8 });
        try code.appendSlice(allocator, &std.mem.toBytes(cb_addr));
        try code.appendSlice(allocator, &.{ 0xFF, 0xD0 });
        try code.appendSlice(allocator, &.{ 0x48, 0x83, 0xC4, 0x58, 0xC3 });
    } else {
        try code.appendSlice(allocator, &.{ 0xF3, 0x0F, 0x1E, 0xFA }); // endbr64
        try code.appendSlice(allocator, &.{ 0x48, 0x83, 0xEC, 0x38 }); // sub rsp, 56
        try code.appendSlice(allocator, &.{ 0x48, 0x89, 0x34, 0x24 });
        try code.appendSlice(allocator, &.{ 0x48, 0x89, 0x54, 0x24, 0x08 });
        try code.appendSlice(allocator, &.{ 0x48, 0x89, 0x4C, 0x24, 0x10 });
        try code.appendSlice(allocator, &.{ 0x4C, 0x89, 0x44, 0x24, 0x18 });
        try code.appendSlice(allocator, &.{ 0x4C, 0x89, 0x4C, 0x24, 0x20 });
        try code.appendSlice(allocator, &.{ 0x48, 0x8B, 0x44, 0x24, 0x40 });
        try code.appendSlice(allocator, &.{ 0x48, 0x89, 0x44, 0x24, 0x28 });
        try code.appendSlice(allocator, &.{ 0x48, 0x89, 0xFE });
        try code.appendSlice(allocator, &.{ 0x48, 0xBF });
        try code.appendSlice(allocator, &std.mem.toBytes(meta_addr));
        try code.appendSlice(allocator, &.{ 0x48, 0x89, 0xE2 });
        try code.appendSlice(allocator, &.{ 0x48, 0xB8 });
        try code.appendSlice(allocator, &std.mem.toBytes(cb_addr));
        try code.appendSlice(allocator, &.{ 0xFF, 0xD0 });
        try code.appendSlice(allocator, &.{ 0x48, 0x83, 0xC4, 0x38, 0xC3 });
    }

    if (slab_alloc) |sa| {
        const ptr = try sa.allocateCode(code.items);
        return .{ .ptr = ptr, .mem = null };
    }
    var mem = try disp.JitMemory.alloc(allocator, code.items.len);
    errdefer mem.deinit();
    _ = try mem.writeCode(code.items);
    try mem.protectAndFlush();
    if (mem.interpreter_fallback) return error.PermissionDenied;
    return .{ .ptr = mem.ptr, .mem = mem };
}

fn syncPgoProfilerToTier3Engine(
    allocator: std.mem.Allocator,
    pgo: *const @import("../pgo_profiler.zig").PgoProfiler,
    engine: *aot.LlvmTier3Engine,
    func_idx: u32,
    imported_funcs: u32,
) void {
    const PgoEntry = struct { branch_id: u64, taken: u64, not_taken: u64 };
    var entries: std.ArrayList(PgoEntry) = .empty;
    defer entries.deinit(allocator);

    const local_idx = func_idx - imported_funcs;
    const m = @constCast(&pgo.mutex);
    m.lock();
    var pc_it = pgo.pc_counters.iterator();
    while (pc_it.next()) |kv| {
        if (kv.key_ptr.func_idx == func_idx or kv.key_ptr.func_idx == local_idx) {
            const t = kv.value_ptr.*.true_count.load(.monotonic);
            const f = kv.value_ptr.*.false_count.load(.monotonic);
            const bid = (@as(u64, local_idx) << 32) | @as(u64, kv.key_ptr.wasm_pc);
            entries.append(allocator, .{ .branch_id = bid, .taken = t, .not_taken = f }) catch {};
        }
    }
    var blk_it = pgo.counters.iterator();
    while (blk_it.next()) |kv| {
        if (kv.key_ptr.func_idx == func_idx or kv.key_ptr.func_idx == local_idx) {
            const t = kv.value_ptr.*.true_count.load(.monotonic);
            const f = kv.value_ptr.*.false_count.load(.monotonic);
            entries.append(allocator, .{ .branch_id = @as(u64, kv.key_ptr.block_id), .taken = t, .not_taken = f }) catch {};
        }
    }
    m.unlock();

    for (entries.items) |e| {
        engine.pgo_stats.syncBranchCounts(e.branch_id, e.taken, e.not_taken);
    }
}

/// Escalates a hot function in `JitDispatcher` to Tier 3 LLVM codegen behind a
/// JIT-ABI <-> VmContext-ABI bridge stub stored atomically in `jit_code_ptrs`.
pub fn dispatchOptimizeLlvm(dispatcher: *tramp.JitDispatcher, store: *@import("../../vm.zig").Store, func_idx: u32) !void {
    if (comptime !@import("../../aot/llvm_codegen.zig").has_llvm) {
        return error.LlvmBackendUnavailable;
    }
    if (comptime builtin.cpu.arch != .x86_64) {
        return error.UnsupportedArchitecture;
    }

    dispatcher.lock();
    const mod = dispatcher.module orelse {
        dispatcher.unlock();
        return error.NoModule;
    };
    for (dispatcher.compiled_funcs.items) |f| {
        if (f.func_idx == func_idx and f.tier == .tier3) {
            dispatcher.unlock();
            return;
        }
    }
    const spec = resolveModuleFuncSpec(mod, func_idx) catch |err| {
        dispatcher.unlock();
        return err;
    };
    if (dispatcher.tier3_engine == null) {
        const eng = try dispatcher.allocator.create(aot.LlvmTier3Engine);
        eng.* = aot.LlvmTier3Engine.init(dispatcher.allocator, .{
            .osr_hotness_threshold = 1,
        });
        dispatcher.tier3_engine = eng;
    }
    const engine = dispatcher.tier3_engine.?;
    dispatcher.unlock();

    syncPgoProfilerToTier3Engine(dispatcher.allocator, &dispatcher.pgo_profiler, engine, func_idx, spec.imported_funcs);

    const local_idx = func_idx - spec.imported_funcs;
    const raw_tier3_ptr = (try engine.maybeTriggerOsr(local_idx, std.math.maxInt(u32), mod)) orelse {
        return error.LlvmBackendUnavailable;
    };

    const bridge = try dispatcher.allocator.create(Tier3BridgeEntry);
    var bridge_owned = true;
    errdefer if (bridge_owned) {
        bridge.deinit(dispatcher.allocator);
        dispatcher.allocator.destroy(bridge);
    };

    const duped_params = try dispatcher.allocator.dupe(types.ValType, spec.func_type.params);
    errdefer if (duped_params.len > 0) dispatcher.allocator.free(duped_params);

    const g_count: usize = if (store.active_instance) |inst|
        inst.global_addrs.len
    else
        mod.globals.len;
    const g_scratch: []i64 = if (g_count > 0) blk: {
        const s = try dispatcher.allocator.alloc(i64, g_count);
        @memset(s, 0);
        break :blk s;
    } else &.{};

    var import_relocs = try buildLlvmImportRelocations(dispatcher.allocator, store, mod);
    errdefer import_relocs.deinit(dispatcher.allocator);

    bridge.* = .{
        .meta = .{
            .allocator = dispatcher.allocator,
            .tier3_fn_ptr = raw_tier3_ptr,
            .param_types = duped_params,
            .result_type = if (spec.func_type.results.len > 0) spec.func_type.results[0] else null,
            .module = mod,
            .globals_scratch = g_scratch,
            .imported_func_ptrs = import_relocs.ptrs,
        },
        .import_relocs = import_relocs,
    };
    import_relocs = .{};

    const stub_res = try emitTier3AbiBridgeStub(dispatcher.allocator, &dispatcher.slab_alloc, &bridge.meta);
    bridge.stub_ptr = stub_res.ptr;
    bridge.own_mem = stub_res.mem;

    // Publish Tier 3 bridge atomically without a stop-the-world safepoint; prior Tier 1/2 RX memory
    // stays valid until dispatcher.deinit() so threads mid-flight return cleanly.
    dispatcher.lock();
    defer dispatcher.unlock();

    var target_func: ?*tramp.JitCompiledFunc = null;
    for (dispatcher.compiled_funcs.items) |*f| {
        if (f.func_idx == func_idx) {
            if (f.tier == .tier3) {
                bridge.deinit(dispatcher.allocator);
                dispatcher.allocator.destroy(bridge);
                bridge_owned = false;
                return;
            }
            target_func = f;
            break;
        }
    }
    const f = target_func orelse {
        bridge.deinit(dispatcher.allocator);
        dispatcher.allocator.destroy(bridge);
        bridge_owned = false;
        return;
    };

    try dispatcher.tier3_bridges.append(bridge);
    bridge_owned = false;

    dispatcher.obsolete_code_bytes +|= f.code_size;
    f.tier = .tier3;
    f.opt_ptr = @constCast(stub_res.ptr);
    f.is_lazy = false;
    if (func_idx < dispatcher.jit_code_ptrs.len) {
        dispatcher.jit_code_ptrs[func_idx].store(@intFromPtr(stub_res.ptr), .release);
    }
    dispatcher.recordPerfMapSymbol(func_idx, @intFromPtr(stub_res.ptr), 64, .tier3);
    if (dispatcher.enable_jit_coverage) dispatcher.coverage_generator.markFunctionPromoted(func_idx);
}

pub fn appendWindowsUnwindTable(
    total_code: *ArrayList(u8),
    funcs: []const tramp.JitCompiledFunc,
) !struct { base_rva: usize, count: u32 } {
    while (total_code.items.len % 4 != 0) {
        try total_code.append(0);
    }
    const base_rva = total_code.items.len;
    const count: u32 = @intCast(funcs.len);
    const base_rva_unwind_infos = base_rva + funcs.len * 12;

    for (funcs, 0..) |func, idx| {
        var rt_buf: [12]u8 = undefined;
        std.mem.writeInt(u32, rt_buf[0..4], @intCast(func.code_offset), .little);
        std.mem.writeInt(u32, rt_buf[4..8], @intCast(func.code_offset + func.code_size), .little);
        std.mem.writeInt(u32, rt_buf[8..12], @intCast(base_rva_unwind_infos + idx * 4), .little);
        try total_code.appendSlice(&rt_buf);
    }
    for (funcs) |func| {
        var unwind_buf: [4]u8 = .{ 0x01, func.prolog_size, 0x00, 0x00 };
        try total_code.appendSlice(&unwind_buf);
    }
    return .{ .base_rva = base_rva, .count = count };
}

pub const ModuleFuncSpec = struct {
    imported_funcs: u32,
    code: module_pkg.FuncBody,
    type_idx: u32,
    func_type: types.FuncType,
    is_mem64: bool,
};

pub fn resolveModuleFuncSpec(mod: *const module_pkg.Module, func_idx: u32) !ModuleFuncSpec {
    var imported_funcs: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) imported_funcs += 1;
    }
    if (func_idx < imported_funcs) return error.FunctionIndexOutOfRange;
    const local_idx = func_idx - imported_funcs;
    if (local_idx >= mod.codes.len or local_idx >= mod.functions.len) return error.FunctionIndexOutOfRange;
    const type_idx = mod.functions[local_idx];
    if (type_idx >= mod.types.len) return error.ValidationError;
    const func_type = switch (mod.types[type_idx].def) {
        .func => |f| f,
        else => return error.ValidationError,
    };
    return .{
        .imported_funcs = imported_funcs,
        .code = mod.codes[local_idx],
        .type_idx = type_idx,
        .func_type = func_type,
        .is_mem64 = if (mod.memories.len > 0) mod.memories[0].limits.is_64 else false,
    };
}

pub const FuncPerfTelemetry = struct {
    call_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    baseline_ewma_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    opt_feedback_done: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
};

/// Patches direct inter-function relative calls inside compiled code using published entry pointers.
pub fn patchCallTargets(
    code_payload: []u8,
    opt_entry: usize,
    patches: []const disp.CallPatch,
    code_ptrs: []const std.atomic.Value(usize),
) bool {
    for (patches) |patch| {
        if (patch.patch_pos + 4 > code_payload.len) return false;
        const target_addr = if (patch.target_func_idx < code_ptrs.len)
            code_ptrs[patch.target_func_idx].load(.acquire)
        else
            0;
        if (target_addr == 0) return false;
        if (comptime builtin.cpu.arch == .aarch64) {
            const diff = @as(i128, @intCast(target_addr)) - @as(i128, @intCast(opt_entry + patch.patch_pos));
            const word_off = diff >> 2;
            if (word_off < -(1 << 25) or word_off >= (1 << 25)) return false;
            const imm26: u32 = @bitCast(@as(i32, @intCast(word_off)));
            const orig_word = std.mem.readInt(u32, code_payload[patch.patch_pos..][0..4], .little);
            const bl_word: u32 = (orig_word & 0xFC000000) | (imm26 & 0x03FFFFFF);
            std.mem.writeInt(u32, code_payload[patch.patch_pos..][0..4], bl_word, .little);
        } else if (comptime builtin.cpu.arch == .riscv64) {
            const diff = @as(i128, @intCast(target_addr)) - @as(i128, @intCast(opt_entry + patch.patch_pos));
            if (@mod(diff, 2) != 0 or diff < -(1 << 20) or diff >= (1 << 20)) return false;
            const uimm: u32 = @bitCast(@as(i32, @intCast(diff)));
            const orig_word = std.mem.readInt(u32, code_payload[patch.patch_pos..][0..4], .little);
            const jal_word: u32 = (((uimm >> 20) & 1) << 31) |
                (((uimm >> 1) & 0x3FF) << 21) |
                (((uimm >> 11) & 1) << 20) |
                (((uimm >> 12) & 0xFF) << 12) |
                (orig_word & 0x00000FFF);
            std.mem.writeInt(u32, code_payload[patch.patch_pos..][0..4], jal_word, .little);
        } else {
            const next_pc = opt_entry + patch.patch_pos + 4;
            const diff = @as(i128, @intCast(target_addr)) - @as(i128, @intCast(next_pc));
            if (diff < std.math.minInt(i32) or diff > std.math.maxInt(i32)) return false;
            std.mem.writeInt(i32, code_payload[patch.patch_pos..][0..4], @intCast(diff), .little);
        }
    }
    return true;
}

/// Transfers ownership of compiled deopt metadata entries into the dispatcher's active table.
pub fn installDeoptMetadata(
    allocator: std.mem.Allocator,
    dest: *std.AutoHashMap(DeoptKey, DeoptMetadata),
    src: *ArrayList(DeoptMetadata),
    func_idx: u32,
) void {
    for (src.items) |*meta| {
        const key = DeoptKey{ .func_idx = func_idx, .pc = meta.pc };
        const gop = dest.getOrPut(key) catch continue;
        if (gop.found_existing) {
            gop.value_ptr.deinit();
        }
        gop.value_ptr.* = meta.*;
        meta.stack_map = disp.StackMap.init(allocator);
    }
}
