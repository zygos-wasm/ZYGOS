const std = @import("std");
const builtin = @import("builtin");
const types = @import("../../types.zig");
const module_pkg = @import("../../module.zig");
const vm = @import("../../vm.zig");
const traps = @import("../../vm/traps.zig");
const hardware_sandbox = @import("../../vm/hardware_sandbox.zig");
const disp = @import("../dispatcher.zig");
const osr_mod = @import("../osr.zig");
const mem_manager = @import("../mem_manager.zig");
const aot = @import("../../aot.zig");
const aot_instance = @import("../../aot/instance.zig");
const llvm_relocs = @import("llvm_relocations.zig");

const PAGE_SIZE: usize = 65536;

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
    import_relocs: llvm_relocs.LlvmImportRelocations = .{},

    pub fn deinit(self: *Tier3BridgeEntry, allocator: std.mem.Allocator) void {
        if (self.meta.param_types.len > 0) allocator.free(self.meta.param_types);
        if (self.meta.globals_scratch.len > 0) allocator.free(self.meta.globals_scratch);
        self.import_relocs.deinit(allocator);
        if (self.own_mem) |*m| m.deinit();
    }
};

fn resolveStoreMemory0(store: *vm.Store, base_hint: ?[*]u8) ?*vm.MemoryInstance {
    if (store.active_instance) |inst| {
        if (inst.mem_addrs.len > 0) {
            const addr = inst.mem_addrs[0];
            if (addr < store.mems.items.len) return &store.mems.items[addr];
        }
    }
    if (base_hint) |hint| {
        for (store.mems.items) |*mem| {
            if (mem.data.ptr == hint) return mem;
        }
    }
    return null;
}

fn publishMemoryToJitContext(jit_ctx: *disp.JitContext, base: ?[*]u8, size: usize) void {
    jit_ctx.memory_base = base;
    jit_ctx.memory_size = size;
    if (jit_ctx.num_memories > 0) {
        jit_ctx.memories_bases[0] = base;
        jit_ctx.memories_sizes[0] = size;
    }
    if (traps.active_jit_context == jit_ctx) {
        traps.active_memory_base = if (base) |b| @intFromPtr(b) else 0;
        traps.active_memory_size = size;
    }
}

fn copyIntoMemoryInstance(mem: *vm.MemoryInstance, src: []const u8) void {
    const copy_len = @min(src.len, mem.data.len);
    if (copy_len == 0) return;
    var host_window = hardware_sandbox.AccessWindow{};
    if (mem.virtual_mem) |*v| {
        if (v.sandbox) |*sb| host_window.grant(sb);
    }
    @memcpy(mem.data[0..copy_len], src[0..copy_len]);
    host_window.close();
    mem.markMemoryWrite(0, copy_len);
}

fn resolveMemory0MaxPages(mod: *const module_pkg.Module) u32 {
    for (mod.imports) |imp| {
        if (imp.desc == .memory) {
            return imp.desc.memory.limits.max orelse 65536;
        }
    }
    if (mod.memories.len > 0) {
        return mod.memories[0].limits.max orelse 65536;
    }
    return 65536;
}

/// Bridge memory.grow callback that grows Store memory 0 directly when present, keeping
/// single ownership inside `store.mems` and never minting a competing `VmContext` buffer.
/// Falls back to `aotMemoryGrowRuntimeHelper` only when no `MemoryInstance` exists in `store`;
/// `syncVmContextToJitContext` then transfers ownership of that buffer back into `store.mems`.
pub fn jitBridgeMemoryGrowHelper(vmctx: *aot.VmContext, delta_pages: u32) callconv(.c) i32 {
    if (vmctx.tls_store) |store_ptr| {
        const store: *vm.Store = @ptrCast(@alignCast(store_ptr));
        const cur_base = @atomicLoad(?[*]u8, &vmctx.memory_base, .acquire);
        if (resolveStoreMemory0(store, cur_base)) |mem| {
            if (delta_pages == 0) {
                return std.math.cast(i32, mem.data.len / PAGE_SIZE) orelse -1;
            }
            const prev = mem.grow(store.allocator, delta_pages) catch return -1;
            if (prev < 0) return -1;
            @atomicStore(?[*]u8, &vmctx.memory_base, mem.data.ptr, .release);
            @atomicStore(usize, &vmctx.memory_size, mem.data.len, .release);
            return std.math.cast(i32, prev) orelse -1;
        }
    }
    return aot.aotMemoryGrowRuntimeHelper(vmctx, delta_pages);
}

/// Adapts a runtime `JitContext` into an AOT/LLVM Tier 3 `VmContext`.
pub fn jitContextToVmContext(
    jit_ctx: *disp.JitContext,
    out_vmctx: *aot.VmContext,
    store: *vm.Store,
    mod: *const module_pkg.Module,
    globals_scratch: []i64,
) void {
    jitContextToVmContextWithImports(jit_ctx, out_vmctx, store, mod, globals_scratch, &.{});
}

/// Adapts a runtime `JitContext` into an AOT/LLVM Tier 3 `VmContext` with resolved imported function pointers.
pub fn jitContextToVmContextWithImports(
    jit_ctx: *disp.JitContext,
    out_vmctx: *aot.VmContext,
    store: *vm.Store,
    mod: *const module_pkg.Module,
    globals_scratch: []i64,
    imported_func_ptrs: []const *const anyopaque,
) void {
    const max_pages = resolveMemory0MaxPages(mod);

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
        .memory_grow_ptr = &jitBridgeMemoryGrowHelper,
        .memory_max_pages = max_pages,
        .memory_mutex = 0,
        .retired_allocs = null,
        .owns_current_memory = 0,
        .tls_store = @ptrCast(store),
        .tls_instance = if (store.active_instance) |inst| @ptrCast(inst) else null,
    };
}

/// Synchronizes modified mutable globals and linear memory metadata back from `VmContext`.
/// Any buffer owned by `vmctx` is transferred into `store.mems` before `freeVmContextMemory`
/// releases `vmctx`'s temporary OS mapping and retired list, so `jit_ctx.memory_base` always
/// points to a live single-owner buffer (or `null` on allocation failure / empty state).
pub fn syncVmContextToJitContext(
    vmctx: *aot.VmContext,
    jit_ctx: *disp.JitContext,
    store: *vm.Store,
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
        defer aot.freeVmContextMemory(vmctx);
        const owned_base = @atomicLoad(?[*]u8, &vmctx.memory_base, .acquire) orelse return;
        const owned_size = @atomicLoad(usize, &vmctx.memory_size, .acquire);

        if (resolveStoreMemory0(store, jit_ctx.memory_base)) |mem| {
            if (owned_size > mem.data.len) {
                const delta_bytes = owned_size - mem.data.len;
                const delta_pages: u64 = (delta_bytes + PAGE_SIZE - 1) / PAGE_SIZE;
                const prev = mem.grow(store.allocator, delta_pages) catch {
                    publishMemoryToJitContext(jit_ctx, null, 0);
                    return;
                };
                if (prev < 0 or mem.data.len < owned_size) {
                    publishMemoryToJitContext(jit_ctx, null, 0);
                    return;
                }
            }
            copyIntoMemoryInstance(mem, owned_base[0..owned_size]);
            publishMemoryToJitContext(jit_ctx, mem.data.ptr, mem.data.len);
        } else {
            const pages: u32 = @intCast(@min((owned_size + PAGE_SIZE - 1) / PAGE_SIZE, 65536));
            const max_p: u32 = @max(pages, @min(vmctx.memory_max_pages, 65536));
            var new_mem = vm.MemoryInstance.init(store.allocator, .{
                .min = pages,
                .max = max_p,
                .is_64 = false,
            }) catch {
                publishMemoryToJitContext(jit_ctx, null, 0);
                return;
            };
            copyIntoMemoryInstance(&new_mem, owned_base[0..owned_size]);
            store.mems.append(store.allocator, new_mem) catch {
                new_mem.deinit(store.allocator);
                publishMemoryToJitContext(jit_ctx, null, 0);
                return;
            };
            const stored = &store.mems.items[store.mems.items.len - 1];
            publishMemoryToJitContext(jit_ctx, stored.data.ptr, stored.data.len);
        }
        return;
    }

    const cur_base = @atomicLoad(?[*]u8, &vmctx.memory_base, .acquire);
    const cur_size = @atomicLoad(usize, &vmctx.memory_size, .acquire);
    if (cur_base != null) {
        publishMemoryToJitContext(jit_ctx, cur_base, cur_size);
    }
    if (vmctx.retired_allocs != null) {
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
