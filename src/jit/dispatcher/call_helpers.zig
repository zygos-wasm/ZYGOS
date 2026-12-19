//! Call helpers extracted from osr.zig: the slow-path helpers that
//! generated JIT code calls for indirect calls, host calls and traps.
//! osr.zig re-exports them, so existing call sites are unchanged.

const std = @import("std");
const types = @import("../../types.zig");
const vm = @import("../../vm.zig");
const traps = @import("../../vm/traps.zig");
const disp = @import("../dispatcher.zig");
const call_ref_opt = @import("../call_ref_opt.zig");
const abi_trampolines = @import("abi_trampolines.zig");
const osr = @import("osr.zig");

const Store = vm.Store;
const JitDispatcher = disp.JitDispatcher;
const JitContext = osr.JitContext;
const InlineCacheEntry = osr.InlineCacheEntry;

pub fn trapJitWithError(err: anyerror) noreturn {
    traps.pending_trap_error = err;
    disp.triggerOobTrap();
}

pub fn jitCallIndirectResultHelper(jit_ctx: *JitContext) callconv(.c) i64 {
    return jit_ctx.indirect_result;
}

pub fn invokeStoreFuncFromJit(
    store: *Store,
    func_addr: u32,
    func_type: types.FuncType,
    arg0: i64,
    arg1: i64,
    jit_ctx_opt: ?*JitContext,
) i64 {
    if (func_type.params.len > 8) trapJitWithError(error.ValidationError);
    var val_args: [8]types.Value = undefined;
    if (func_type.params.len >= 1) val_args[0] = disp.safepoints.i64ToValue(arg0, func_type.params[0]);
    if (func_type.params.len >= 2) val_args[1] = disp.safepoints.i64ToValue(arg1, func_type.params[1]);
    if (func_type.params.len > 2) {
        const ctx = jit_ctx_opt orelse trapJitWithError(error.ValidationError);
        for (2..func_type.params.len) |idx| {
            val_args[idx] = disp.safepoints.i64ToValue(ctx.extra_call_args[idx], func_type.params[idx]);
        }
    }

    const saved_jmp_buf = traps.active_jmp_buf;
    const saved_in_jit = @atomicLoad(bool, &traps.is_in_jit, .acquire);
    const saved_mem_base = traps.active_memory_base;
    const saved_mem_size = traps.active_memory_size;
    traps.setInJit(false);
    defer {
        traps.active_jmp_buf = saved_jmp_buf;
        traps.active_memory_base = saved_mem_base;
        traps.active_memory_size = saved_mem_size;
        traps.setInJit(saved_in_jit);
    }

    // While the callee runs below this bridge (interpreted, or JIT
    // under a younger context), the caller frames suspended in this
    // context stay reachable only through the published frame chain
    // (GC Phase 3.1).
    var chain_pub: disp.runtime_helpers.JitChainPublication = .{ .heap = &store.gc_heap };
    if (jit_ctx_opt) |ctx| {
        chain_pub = disp.runtime_helpers.publishJitChain(&store.gc_heap, ctx, null);
    }
    defer chain_pub.restore();

    const caller_tag_addrs: []const u32 = if (store.active_instance) |inst| inst.tag_addrs else &.{};
    const results = vm.invoke(store.allocator, store, func_addr, val_args[0..func_type.params.len]) catch |err| {
        if (err == error.UncaughtException and landExceptionOnCtx(store, caller_tag_addrs, jit_ctx_opt)) {
            return 0;
        }
        trapJitWithError(err);
    };
    defer store.allocator.free(results);

    if (func_type.results.len > 0 and results.len > 0) {
        return disp.safepoints.valueToI64(results[0]);
    }
    return 0;
}

/// Lands an exception that came back from the callee invoke on
/// the caller's context, so the compiled caller's own dispatch
/// block receives it: the tag is translated from its store-global
/// address into the caller module's local tag index (no match --
/// a foreign tag, or the host sentinel -- leaves the tag at -1,
/// which only a catch_all receives, the same answer the
/// interpreter gives for a host exception), the payload is staged
/// where the dispatch reads it, and the object itself moves out
/// of the store slot into the context, mirroring the interpreter,
/// whose dispatch moves the object into the catching frame. The
/// invoke has already restored the caller's instance by the time
/// control returns here; the tag table is the caller's, captured
/// before the invoke. Answers false when the exception cannot
/// land (no context, no try open in the caller, no live object),
/// and the caller then takes the trap path it always took.
fn landExceptionOnCtx(store: *Store, caller_tag_addrs: []const u32, jit_ctx_opt: ?*JitContext) bool {
    const ctx = jit_ctx_opt orelse return false;
    if (ctx.try_depth == 0) return false;
    const exc = store.active_exception orelse return false;
    var local_tag: i64 = -1;
    for (caller_tag_addrs, 0..) |addr, idx| {
        if (addr == exc.tag_addr) {
            local_tag = @intCast(idx);
            break;
        }
    }
    const staged = @min(exc.values.len, ctx.caught_exception_vals.len);
    for (0..ctx.caught_exception_vals.len) |i| {
        ctx.caught_exception_vals[i] = if (i < staged) disp.safepoints.valueToI64(exc.values[i]) else 0;
    }
    const box = store.allocator.create(vm.ExceptionInstance) catch return false;
    box.* = exc;
    store.active_exception = null;
    if (ctx.transferred_exception) |old_box| {
        var old_exc = old_box.*;
        old_exc.deinit(store.allocator);
        store.allocator.destroy(old_box);
    }
    ctx.transferred_exception = box;
    ctx.active_exception_tag = local_tag;
    ctx.exception_pending = 1;
    return true;
}

/// Heap reference types: their values are pointers into the GC
/// heap. funcref/externref are NOT heap references — they are
/// integer handles (a store address / an id) and stay served.
fn isHeapRefType(t: types.ValType) bool {
    return switch (t) {
        .anyref, .eqref, .structref, .arrayref, .contref => true,
        else => false,
    };
}

/// The hand-written switch that invokeHostOrStoreFunc degrades to
/// when no 346d trampoline serves a plain c_func target. It calls
/// the target through a cast function pointer for the integer
/// subclass it was written for (0-2 integer parameters, integer or
/// void result) and answers null for everything else, so the
/// caller falls through to the generic route. The float refusal
/// is the point: the switch passes every argument in a
/// general-purpose register and reads the result back from rax,
/// so an f32/f64 parameter or result used to be answered with a
/// silent 0 (346d report, section 5.2) - those signatures belong
/// to the generic route, which calls with the real C ABI (or
/// refuses the signature with a named error). The v128 refusal
/// is the same point one type over: a v128 travels in a vector
/// register as two 64-bit lanes, which the switch's one general-
/// purpose register per argument cannot carry - a (v128) -> i64
/// target used to receive register garbage in its vector
/// register and answer a wrong sum in silence (auditor probe on
/// the stubs/float front: the target saw (139844691722784, 1)
/// for the vector (111, 222) and returned 139844691722785
/// instead of 333). v128 signatures belong to the generic route
/// too, which refuses them with
/// error.UnsupportedHostSignature without calling the target.
/// The heap-reference refusal is the same point once more: a
/// heap reference's raw word is a pointer into the GC heap, and
/// handing it to a C target would create an untracked root and a
/// forgery channel, so anyref-family signatures belong to the
/// generic route too, which refuses them with the same named
/// error — the two routes never disagree on a heap-reference
/// shape. Handle references (funcref, externref) are NOT refused
/// here: their raw word is an integer handle (a store address /
/// an id), the switch's raw-word service is exactly their
/// canonical form, and the generic route serves the same two
/// types under the same contract.
fn manualSwitchPlainCFunc(c_func: *const anyopaque, func_type: types.FuncType, arg0: i64, arg1: i64) ?i64 {
    for (func_type.params) |pt| {
        if (pt == .f32 or pt == .f64 or pt == .v128) return null;
        if (isHeapRefType(pt)) return null;
    }
    if (func_type.results.len == 1 and (func_type.results[0] == .f32 or func_type.results[0] == .f64 or func_type.results[0] == .v128 or isHeapRefType(func_type.results[0]))) return null;
    const ret_is_i32 = func_type.results.len == 1 and func_type.results[0] == .i32;
    if (func_type.params.len == 0) {
        if (ret_is_i32) {
            const f0 = @as(*const fn () callconv(.c) i32, @ptrCast(@alignCast(c_func)));
            return @as(i64, f0());
        }
        const f0 = @as(*const fn () callconv(.c) i64, @ptrCast(@alignCast(c_func)));
        return f0();
    } else if (func_type.params.len == 1) {
        if (func_type.params[0] == .i32) {
            if (ret_is_i32) {
                const f1 = @as(*const fn (i32) callconv(.c) i32, @ptrCast(@alignCast(c_func)));
                return @as(i64, f1(@truncate(arg0)));
            }
            const f1 = @as(*const fn (i32) callconv(.c) i64, @ptrCast(@alignCast(c_func)));
            return f1(@truncate(arg0));
        }
        if (ret_is_i32) {
            const f1 = @as(*const fn (i64) callconv(.c) i32, @ptrCast(@alignCast(c_func)));
            return @as(i64, f1(arg0));
        }
        const f1 = @as(*const fn (i64) callconv(.c) i64, @ptrCast(@alignCast(c_func)));
        return f1(arg0);
    } else if (func_type.params.len == 2) {
        if (func_type.params[0] == .i32 and func_type.params[1] == .i32) {
            if (ret_is_i32) {
                const f2 = @as(*const fn (i32, i32) callconv(.c) i32, @ptrCast(@alignCast(c_func)));
                return @as(i64, f2(@truncate(arg0), @truncate(arg1)));
            }
            const f2 = @as(*const fn (i32, i32) callconv(.c) i64, @ptrCast(@alignCast(c_func)));
            return f2(@truncate(arg0), @truncate(arg1));
        }
        if (ret_is_i32) {
            const f2 = @as(*const fn (i64, i64) callconv(.c) i32, @ptrCast(@alignCast(c_func)));
            return @as(i64, f2(arg0, arg1));
        }
        const f2 = @as(*const fn (i64, i64) callconv(.c) i64, @ptrCast(@alignCast(c_func)));
        return f2(arg0, arg1);
    }
    return null;
}

pub fn invokeHostOrStoreFunc(
    store: *Store,
    func_addr: u32,
    target_func: vm.FunctionInstance,
    arg0: i64,
    arg1: i64,
    jit_ctx_opt: ?*JitContext,
) i64 {
    const func_type = switch (target_func) {
        .wasm => |w| w.type,
        .host => |h| blk: {
            if (h.c_func) |cf| {
                if (!h.c_func_is_w3c and !h.c_func_is_ffi) {
                    // 346d: Direct ABI trampoline path. For a signature
                    // in the scalar class, the generated per-signature
                    // trampoline calls the target with its real C ABI
                    // straight from the raw argument bits: no [8]Value
                    // boxing and no round trip through vm.invoke. The
                    // hit counter is the path evidence: a correct
                    // result alone cannot distinguish this path from
                    // the (now honest) generic fallback below.
                    if (abi_trampolines.getOrGenerate(store, h.type)) |trampoline_fn| {
                        if (h.type.params.len <= 2 or jit_ctx_opt != null) {
                            var raw_args: [8]u64 = @splat(0);
                            if (h.type.params.len >= 1) raw_args[0] = @bitCast(arg0);
                            if (h.type.params.len >= 2) raw_args[1] = @bitCast(arg1);
                            if (jit_ctx_opt) |ctx| {
                                var idx: usize = 2;
                                while (idx < h.type.params.len) : (idx += 1) {
                                    raw_args[idx] = @bitCast(ctx.extra_call_args[idx]);
                                }
                            }
                            const raw_result = trampoline_fn(@intFromPtr(cf), &raw_args);
                            store.metrics.incJitTrampolineHit();
                            if (h.type.results.len == 0) return 0;
                            return switch (h.type.results[0]) {
                                .i32 => @as(i64, @as(i32, @bitCast(@as(u32, @truncate(raw_result))))),
                                .i64 => @bitCast(raw_result),
                                // A reference result is the raw handle
                                // word the target returned in rax (the
                                // opaque handle contract of the widened
                                // trampoline class); the word is already
                                // the canonical form the caller reads.
                                .funcref, .externref => @bitCast(raw_result),
                                .f32 => @intCast(@as(u32, @truncate(raw_result))),
                                .f64 => @bitCast(raw_result),
                                else => unreachable,
                            };
                        }
                    }
                    // The hand switch serves only the integer subclass
                    // it was written for; for anything else (float
                    // signatures included) it answers null and the
                    // generic route below takes over.
                    if (manualSwitchPlainCFunc(cf, h.type, arg0, arg1)) |res| return res;
                }
            }
            break :blk h.type;
        },
    };
    return invokeStoreFuncFromJit(store, func_addr, func_type, arg0, arg1, jit_ctx_opt);
}

pub fn jitCallHostHelper(
    jit_ctx: *JitContext,
    import_func_idx: u32,
    arg0: i64,
    arg1: i64,
) callconv(.c) i64 {
    const store = jit_ctx.store;
    const instance = store.active_instance orelse trapJitWithError(error.NullPointerDereference);
    if (import_func_idx >= instance.func_addrs.len) trapJitWithError(error.ValidationError);
    const func_addr = instance.func_addrs[import_func_idx];
    if (func_addr >= store.funcs.items.len) trapJitWithError(error.ValidationError);

    return invokeHostOrStoreFunc(store, func_addr, store.funcs.items[func_addr], arg0, arg1, jit_ctx);
}

pub fn resolveWasmTargetPtr(
    instance: anytype,
    dispatcher: *JitDispatcher,
    func_addr: usize,
    callee_instance: anytype,
) ?*const anyopaque {
    var local_func_idx: ?u32 = null;
    for (callee_instance.func_addrs, 0..) |addr, idx| {
        if (addr == func_addr) {
            local_func_idx = @intCast(idx);
            break;
        }
    }
    if (local_func_idx) |idx| {
        if (callee_instance.module.jit_dispatcher) |disp_ptr| {
            const callee_dispatcher = @as(*JitDispatcher, @ptrCast(@alignCast(disp_ptr)));
            if (idx < callee_dispatcher.jit_code_ptrs.len) {
                const code_val = callee_dispatcher.jit_code_ptrs[idx].load(.acquire);
                if (code_val != 0) return @ptrFromInt(code_val);
            }
        } else if (callee_instance == instance and idx < dispatcher.jit_code_ptrs.len) {
            const code_val = dispatcher.jit_code_ptrs[idx].load(.acquire);
            if (code_val != 0) return @ptrFromInt(code_val);
        }
    }
    return null;
}

fn populateCallRefPic(
    dispatcher: *JitDispatcher,
    store: *Store,
    ic_index: u32,
    func_addr: usize,
    type_idx: u32,
    target_ptr: *const anyopaque,
) void {
    const caches_ptr = store.jit_inline_caches orelse return;
    const caches = @as([*]InlineCacheEntry, @ptrCast(@alignCast(caches_ptr)))[0..store.jit_inline_caches_len];
    if (ic_index >= caches.len) return;
    dispatcher.pic_lock.lock();
    defer dispatcher.pic_lock.unlock();
    const entry = &caches[ic_index];
    updatePicSlot(entry, func_addr, type_idx, target_ptr, true);
    // 346c: re-evaluate the monomorphic specialization against the
    // entry's new contents. The predicate sees a CallRefPicCache view
    // of the populated slots, compacted in slot order; it answers
    // true only when the entry holds exactly the target just
    // resolved, which is what arms the emitted single-slot guard.
    var view = call_ref_opt.CallRefPicCache{};
    for (entry.targets) |t| {
        if (t.callee_ptr != null) {
            view.entries[view.num_entries] = .{
                .cached_func_addr = t.callee_idx,
                .cached_native_code = @ptrCast(t.callee_ptr.?),
            };
            view.num_entries += 1;
        }
    }
    entry.devirt_slot = if (call_ref_opt.speculativeDevirtualizeCallRef(ic_index, type_idx, @intCast(func_addr), &view)) 0 else std.math.maxInt(u32);
}

// Shared body of the call_ref slow paths. The raw funcref
// representation uses -1 (all ones) for null, matching i64ToValue, so
// only a negative value is null here; store address 0 is an ordinary
// target. When ic_index is set, a call that resolves counts one IC
// miss and populates the site's PIC slot with the resolved native
// entry point, keyed by the callee's store address. The result
// trampoline returned on the invoke path below is never cached: it
// is not callee code.
fn callRefSlowPathImpl(
    jit_ctx: *JitContext,
    type_idx: u32,
    func_ref_val: i64,
    ic_index: ?u32,
) *const anyopaque {
    if (func_ref_val < 0) trapJitWithError(error.NullPointerDereference);
    const func_addr: usize = @intCast(func_ref_val);
    const store = jit_ctx.store;
    const instance = store.active_instance orelse trapJitWithError(error.NullPointerDereference);
    const dispatcher = @as(*JitDispatcher, @ptrCast(@alignCast(store.jit_dispatcher orelse trapJitWithError(error.FunctionNotCompiled))));
    if (func_addr >= store.funcs.items.len or type_idx >= instance.types.len) trapJitWithError(error.ValidationError);
    const target_func = store.funcs.items[func_addr];
    const func_type = switch (target_func) {
        .wasm => |w| w.type,
        .host => |h| h.type,
    };
    const expected_type = switch (instance.types[type_idx].def) {
        .func => |f| f,
        else => trapJitWithError(error.ValidationError),
    };
    if (!expected_type.equals(func_type)) trapJitWithError(error.IndirectCallTypeMismatch);
    if (ic_index != null) store.metrics.incJitIcMiss();
    const arg1_extra = if (func_type.params.len >= 2) jit_ctx.extra_call_args[1] else 0;
    switch (target_func) {
        .wasm => |w| {
            if (resolveWasmTargetPtr(instance, dispatcher, func_addr, w.module_instance)) |ptr| {
                if (ic_index) |idx| populateCallRefPic(dispatcher, store, idx, func_addr, type_idx, ptr);
                return ptr;
            }
            jit_ctx.indirect_result = invokeStoreFuncFromJit(store, @intCast(func_addr), func_type, jit_ctx.indirect_arg0, arg1_extra, jit_ctx);
            return @ptrCast(&jitCallIndirectResultHelper);
        },
        .host => {
            jit_ctx.indirect_result = invokeHostOrStoreFunc(store, @intCast(func_addr), target_func, jit_ctx.indirect_arg0, arg1_extra, jit_ctx);
            return @ptrCast(&jitCallIndirectResultHelper);
        },
    }
}

pub fn jitCallRefSlowPathHelper(
    jit_ctx: *JitContext,
    type_idx: u32,
    func_ref_val: i64,
) callconv(.c) *const anyopaque {
    return callRefSlowPathImpl(jit_ctx, type_idx, func_ref_val, null);
}

// IC-aware entry point used by the x86_64 emitter: type_and_ic packs
// the type index in the high 32 bits and the site's inline-cache
// index in the low 32 bits, the same packing as the call_indirect
// slow path.
pub fn jitCallRefSlowPathHelperIc(
    jit_ctx: *JitContext,
    type_and_ic: u64,
    func_ref_val: i64,
) callconv(.c) *const anyopaque {
    const type_idx: u32 = @truncate(type_and_ic >> 32);
    const ic_index: u32 = @truncate(type_and_ic);
    return callRefSlowPathImpl(jit_ctx, type_idx, func_ref_val, ic_index);
}

pub fn updatePicSlot(
    entry: *InlineCacheEntry,
    elem_idx: usize,
    type_idx: u32,
    target_ptr: *const anyopaque,
    evict_lru_count: bool,
) void {
    var found_slot: ?usize = null;
    var empty_slot: ?usize = null;
    for (entry.targets, 0..) |t, i| {
        if (t.callee_idx == @as(u32, @intCast(elem_idx))) {
            found_slot = i;
            break;
        }
        if (t.callee_idx == std.math.maxInt(u32) and empty_slot == null) {
            empty_slot = i;
        }
    }

    if (found_slot) |slot_idx| {
        entry.targets[slot_idx].hit_count += 1;
        return;
    }

    const slot_idx: usize = empty_slot orelse blk: {
        if (evict_lru_count) {
            var min_idx: usize = 0;
            var min_count = entry.targets[0].hit_count;
            for (1..4) |i| {
                if (entry.targets[i].hit_count < min_count) {
                    min_count = entry.targets[i].hit_count;
                    min_idx = i;
                }
            }
            break :blk min_idx;
        }
        for (0..3) |i| {
            entry.targets[i] = entry.targets[i + 1];
        }
        break :blk @as(usize, 3);
    };

    entry.targets[slot_idx].callee_ptr = target_ptr;
    entry.targets[slot_idx].type_idx = type_idx;
    entry.targets[slot_idx].hit_count = 1;
    @atomicStore(u32, &entry.targets[slot_idx].callee_idx, @intCast(elem_idx), .release);
}

pub fn jitCallIndirectSlowPathHelper(
    jit_ctx: *JitContext,
    type_and_ic: u64,
    elem_idx: i32,
    wasm_pc: u64,
) callconv(.c) *const anyopaque {
    _ = wasm_pc;
    const type_idx = @as(u32, @intCast(type_and_ic >> 32));
    const ic_index = @as(u32, @intCast(type_and_ic & 0xFFFFFFFF));
    const table_idx = 0;

    const store = jit_ctx.store;
    const instance = store.active_instance orelse trapJitWithError(error.NullPointerDereference);
    const dispatcher = @as(*JitDispatcher, @ptrCast(@alignCast(store.jit_dispatcher orelse trapJitWithError(error.FunctionNotCompiled))));

    const caches = if (store.jit_inline_caches) |c_ptr|
        @as([*]InlineCacheEntry, @ptrCast(@alignCast(c_ptr)))[0..store.jit_inline_caches_len]
    else
        dispatcher.inline_cache_entries;

    if (table_idx >= instance.table_addrs.len) trapJitWithError(error.TableOutOfBounds);
    const table_addr = instance.table_addrs[table_idx];
    const table = store.tables.items[table_addr];

    if (elem_idx < 0 or elem_idx >= table.elements.len) trapJitWithError(error.TableOutOfBounds);

    const cond = @intFromBool(elem_idx >= 0 and elem_idx < table.elements.len);
    const mask = 0 -% @as(usize, cond);
    const safe_elem_idx = @as(usize, @intCast(elem_idx)) & mask;
    const func_addr = table.elements[safe_elem_idx] orelse trapJitWithError(error.UninitializedElement);

    const target_func = store.funcs.items[func_addr];
    const func_type = switch (target_func) {
        .wasm => |w| w.type,
        .host => |h| h.type,
    };

    if (type_idx >= instance.types.len) trapJitWithError(error.ValidationError);
    const expected_type = switch (instance.types[type_idx].def) {
        .func => |f| f,
        else => trapJitWithError(error.ValidationError),
    };
    if (!expected_type.equals(func_type)) trapJitWithError(error.IndirectCallTypeMismatch);

    switch (target_func) {
        .wasm => |w| {
            const final_ptr = resolveWasmTargetPtr(instance, dispatcher, func_addr, w.module_instance) orelse {
                store.metrics.incJitIcMiss();
                const arg1_extra = if (func_type.params.len >= 2) jit_ctx.extra_call_args[1] else 0;
                jit_ctx.indirect_result = invokeStoreFuncFromJit(store, func_addr, func_type, jit_ctx.indirect_arg0, arg1_extra, jit_ctx);
                return @ptrCast(&jitCallIndirectResultHelper);
            };
            store.metrics.incJitIcMiss();

            if (ic_index < caches.len) {
                dispatcher.pic_lock.lock();
                defer dispatcher.pic_lock.unlock();
                updatePicSlot(&caches[ic_index], @intCast(elem_idx), type_idx, final_ptr, true);
            }

            return final_ptr;
        },
        .host => {
            const StubsMap = std.AutoHashMap(u32, ?*const anyopaque);
            if (store.jit_host_stubs) |stubs_ptr| {
                const stubs = @as(*const StubsMap, @ptrCast(@alignCast(stubs_ptr)));
                if (stubs.get(func_addr)) |maybe_stub| {
                    if (maybe_stub) |stub_ptr| {
                        store.metrics.incJitIcMiss();

                        if (ic_index < caches.len) {
                            dispatcher.pic_lock.lock();
                            defer dispatcher.pic_lock.unlock();
                            updatePicSlot(&caches[ic_index], @intCast(elem_idx), type_idx, stub_ptr, false);
                        }
                        return stub_ptr;
                    }
                }
            }
            store.metrics.incJitIcMiss();
            const arg1_extra = if (func_type.params.len >= 2) jit_ctx.extra_call_args[1] else 0;
            jit_ctx.indirect_result = invokeHostOrStoreFunc(store, func_addr, target_func, jit_ctx.indirect_arg0, arg1_extra, jit_ctx);
            return @ptrCast(&jitCallIndirectResultHelper);
        },
    }
}
