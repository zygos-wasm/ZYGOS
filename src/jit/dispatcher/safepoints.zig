const std = @import("std");
const builtin = @import("builtin");
const types = @import("../../types.zig");
const vm = @import("../../vm.zig");
const traps = @import("../../vm/traps.zig");
const gdb_pkg = @import("../../gdb.zig");
const telemetry = @import("../../debug/telemetry.zig");
const disp = @import("../dispatcher.zig");
const value_conv = @import("value_conv.zig");

const ValType = types.ValType;
const Value = types.Value;
const Interpreter = vm.Interpreter;
const Store = vm.Store;
const JitDispatcher = disp.JitDispatcher;
const JitContext = disp.JitContext;
const executeDeoptTransition = disp.executeDeoptTransition;

pub const FpuControl = struct {
    pub inline fn saveAndSetup() u32 {
        var original: u32 = 0;
        if (comptime builtin.cpu.arch == .x86_64) {
            asm volatile (
                \\sub $8, %%rsp
                \\stmxcsr (%%rsp)
                \\movl (%%rsp), %[original]
                \\add $8, %%rsp
                : [original] "=r" (original),
            );
            const wasm_mxcsr = @as(u32, 0x1f80);
            asm volatile (
                \\sub $8, %%rsp
                \\movl %[wasm], (%%rsp)
                \\ldmxcsr (%%rsp)
                \\add $8, %%rsp
                :
                : [wasm] "r" (wasm_mxcsr),
            );
        } else if (comptime builtin.cpu.arch == .aarch64) {
            asm volatile (
                \\mrs %[original], fpcr
                : [original] "=r" (original),
            );
            const wasm_fpcr = @as(u32, 0x02000000);
            asm volatile (
                \\msr fpcr, %[wasm]
                :
                : [wasm] "r" (wasm_fpcr),
            );
        }
        return original;
    }

    pub inline fn restore(original: u32) void {
        if (comptime builtin.cpu.arch == .x86_64) {
            asm volatile (
                \\sub $8, %%rsp
                \\movl %[original], (%%rsp)
                \\ldmxcsr (%%rsp)
                \\add $8, %%rsp
                :
                : [original] "r" (original),
            );
        } else if (comptime builtin.cpu.arch == .aarch64) {
            asm volatile (
                \\msr fpcr, %[original]
                :
                : [original] "r" (original),
            );
        }
    }
};

fn runInterpreterFallback(
    self: *JitDispatcher,
    store: *Store,
    func_idx: u32,
    func_addr: u32,
    args: []const i64,
    allow_promote: bool,
) !i64 {
    const wasm_func = store.funcs.items[func_addr];
    const func_type = switch (wasm_func) {
        .wasm => |w| w.type,
        .host => |h| h.type,
    };
    if (args.len != func_type.params.len) {
        self.unlockShared();
        return error.UnsupportedArity;
    }

    var val_args = self.allocator.alloc(Value, args.len) catch |err| {
        self.unlockShared();
        return err;
    };
    defer self.allocator.free(val_args);

    for (args, 0..) |arg, i| {
        val_args[i] = i64ToValue(arg, func_type.params[i]);
    }
    self.unlockShared();

    const results = try vm.invoke(self.allocator, store, func_addr, val_args);
    defer self.allocator.free(results);

    if (allow_promote and store.jit_dispatcher != @as(?*anyopaque, @ptrCast(self))) {
        self.onInterpreterEntry(store, func_idx);
    }

    if (func_type.results.len > 0) {
        return valueToI64(results[0]);
    }
    return 0;
}

fn maybeScheduleTier3(self: *JitDispatcher, store: *Store, func_idx: u32) void {
    if (comptime !@import("../../aot/llvm_codegen.zig").has_llvm) return;
    const is_hiper_hot = (self.hotness_profiler.increment(func_idx + 100000) catch false);
    if (!is_hiper_hot) return;

    self.unlockShared();
    self.lock();
    var locked_excl = true;
    errdefer if (locked_excl) self.unlock();

    if (!self.compiling_set.contains(func_idx + 100000)) {
        self.compiling_set.put(func_idx + 100000, {}) catch {
            self.unlock();
            locked_excl = false;
            self.lockShared();
            return;
        };
        _ = self.active_compilations.fetchAdd(1, .seq_cst);
        if (builtin.single_threaded or self.bg_pool == null) {
            self.unlock();
            locked_excl = false;
            self.optimizeFunctionLlvm(store, func_idx) catch {};
            self.lock();
            locked_excl = true;
            _ = self.compiling_set.remove(func_idx + 100000);
            self.unlock();
            locked_excl = false;
            _ = self.active_compilations.fetchSub(1, .seq_cst);
            self.notifyIdleIfZero();
        } else {
            self.unlock();
            locked_excl = false;
            const thread = std.Thread.spawn(.{}, JitDispatcher.optimizeFunctionLlvmBg, .{ self, store, func_idx }) catch {
                self.lock();
                _ = self.compiling_set.remove(func_idx + 100000);
                self.unlock();
                if (self.active_compilations.fetchSub(1, .seq_cst) == 1) {
                    self.notifyIdleIfZero();
                }
                self.lockShared();
                return;
            };
            thread.detach();
        }
    } else {
        self.unlock();
        locked_excl = false;
    }

    self.lockShared();
}

pub fn invokeWithTraps(self: *JitDispatcher, store: *Store, func_idx: u32, args: []const i64) !i64 {
    // Entry epoch check, mirroring the predicate the emitted code tests
    // (*epoch_ptr >= epoch_deadline, skipped when epoch_ptr is null). The
    // ARM64 software epoch check is not emitted for leaf functions, so an
    // invoke entered with an already-expired deadline would run a leaf
    // function to completion; the host check closes that entry case.
    if (store.epoch_ptr) |epoch_ptr| {
        if (epoch_ptr.* >= store.epoch_deadline) return error.EpochDeadlineExceeded;
    }
    vm.traps_mod.enforceMonotonicRoundingMode();
    traps.initTraps();
    const store_def = @import("../../vm/store/store_def.zig");
    const prev_active_store = store_def.threadlocal_active_store;
    store_def.threadlocal_active_store = store;
    defer store_def.threadlocal_active_store = prev_active_store;
    const prev_thread_id = store.setActiveThreadId(std.Thread.getCurrentId());
    defer _ = store.setActiveThreadId(prev_thread_id);
    // Hardware debug state arming for this thread (hw_arming.zig).
    // The exit defer is registered at function scope on purpose: a
    // defer inside the if block would run at the end of the block,
    // disarming the thread again before any guest code executes.
    const hw_gdb: ?*gdb_pkg.GdbState = if (store.gdb_state) |gdb_ptr|
        @as(*gdb_pkg.GdbState, @ptrCast(@alignCast(gdb_ptr)))
    else
        null;
    if (hw_gdb) |gdb| gdb_pkg.hw_arming.enterExecution(gdb);
    defer if (hw_gdb) |gdb| gdb_pkg.hw_arming.exitExecution(gdb);
    self.lockShared();
    var has_breakpoints = false;
    var func_addr: u32 = 0;
    var has_func_addr = false;

    if (store.gdb_state) |gdb_ptr| {
        if (store.active_instance) |active_inst| {
            if (func_idx < active_inst.func_addrs.len) {
                func_addr = active_inst.func_addrs[func_idx];
                has_func_addr = true;
                const gdb = @as(*gdb_pkg.GdbState, @ptrCast(@alignCast(gdb_ptr)));
                var it = gdb.breakpoints.keyIterator();
                while (it.next()) |bp_addr| {
                    if ((bp_addr.* >> 32) == func_addr) {
                        has_breakpoints = true;
                        break;
                    }
                }
            }
        }
    }

    if (self.jit_mem.interpreter_fallback or has_breakpoints) {
        const active_inst = store.active_instance orelse {
            self.unlockShared();
            return error.NoActiveInstance;
        };
        if (!has_func_addr) {
            if (func_idx >= active_inst.func_addrs.len) {
                self.unlockShared();
                return error.NullPointerDereference;
            }
            func_addr = active_inst.func_addrs[func_idx];
        }
        return runInterpreterFallback(self, store, func_idx, func_addr, args, false);
    }

    var func = for (self.compiled_funcs.items) |f| {
        if (f.func_idx == func_idx) break f;
    } else {
        const active_inst = store.active_instance orelse {
            self.unlockShared();
            return error.FunctionNotCompiled;
        };
        if (func_idx >= active_inst.func_addrs.len) {
            self.unlockShared();
            return error.FunctionNotCompiled;
        }
        func_addr = active_inst.func_addrs[func_idx];
        has_func_addr = true;
        return runInterpreterFallback(self, store, func_idx, func_addr, args, true);
    };

    if (func.tier == .baseline and !func.is_lazy) {
        self.unlockShared();
        self.lock();
        var locked_excl = true;
        errdefer if (locked_excl) self.unlock();

        func = for (self.compiled_funcs.items) |f| {
            if (f.func_idx == func_idx) break f;
        } else {
            self.unlock();
            locked_excl = false;
            return error.FunctionNotCompiled;
        };
        if (func.tier == .baseline and !func.is_lazy) {
            const is_hot = try self.hotness_profiler.increment(func_idx);
            if (is_hot) {
                if (!self.compiling_set.contains(func_idx)) {
                    try self.compiling_set.put(func_idx, {});
                    _ = self.active_compilations.fetchAdd(1, .seq_cst);
                    if (comptime builtin.single_threaded) {
                        self.unlock();
                        locked_excl = false;
                        self.optimizeFunction(store, func_idx) catch {};
                        self.lock();
                        locked_excl = true;
                        _ = self.compiling_set.remove(func_idx);
                        if (self.active_compilations.fetchSub(1, .seq_cst) == 1) {
                            self.notifyIdleIfZero();
                        }
                        func = for (self.compiled_funcs.items) |f| {
                            if (f.func_idx == func_idx) break f;
                        } else {
                            self.unlock();
                            locked_excl = false;
                            return error.FunctionNotCompiled;
                        };
                    } else if (self.bg_pool) |pool| {
                        const submitted = pool.submit(.{
                            .func_idx = func_idx,
                            .hotness_snapshot = self.hotness_profiler.getCount(func_idx),
                            .target_tier = .optimizing,
                        });
                        if (!submitted) {
                            _ = self.compiling_set.remove(func_idx);
                            self.unlock();
                            locked_excl = false;
                            if (self.active_compilations.fetchSub(1, .seq_cst) == 1) {
                                self.notifyIdleIfZero();
                            }
                            if (store.metrics.bg_jit_jobs_dropped.load(.monotonic) < std.math.maxInt(u64)) {
                                store.metrics.incBgJitDropped();
                            }
                        } else {
                            self.unlock();
                            locked_excl = false;
                            store.metrics.incBgJitEnqueued();
                        }
                    } else {
                        self.unlock();
                        locked_excl = false;
                        self.optimizeFunction(store, func_idx) catch {};
                        self.lock();
                        locked_excl = true;
                        _ = self.compiling_set.remove(func_idx);
                        if (self.active_compilations.fetchSub(1, .seq_cst) == 1) {
                            self.notifyIdleIfZero();
                        }
                        func = for (self.compiled_funcs.items) |f| {
                            if (f.func_idx == func_idx) break f;
                        } else {
                            self.unlock();
                            locked_excl = false;
                            return error.FunctionNotCompiled;
                        };
                    }
                }
            }
        }
        if (locked_excl) {
            self.unlock();
            locked_excl = false;
        }
        self.lockShared();
    }

    if (func.tier == .optimizing) {
        maybeScheduleTier3(self, store, func_idx);
        func = for (self.compiled_funcs.items) |f| {
            if (f.func_idx == func_idx) break f;
        } else {
            self.unlockShared();
            return error.FunctionNotCompiled;
        };
    }

    const func_ptr: [*]const u8 = blk: {
        if (func.func_idx < self.jit_code_ptrs.len) {
            const atomic_ptr = self.jit_code_ptrs[func.func_idx].load(.acquire);
            if (atomic_ptr != 0) break :blk @ptrFromInt(atomic_ptr);
        }
        if (func.opt_ptr) |p| {
            break :blk p;
        }
        break :blk self.jit_mem.ptr + func.code_offset;
    };
    self.unlockShared();

    if (args.len < func.num_params) return error.UnsupportedArity;
    if (func.num_params > 6) return error.UnsupportedArity;

    var memory_base: ?[*]u8 = null;
    var memory_size: usize = 0;
    var mem_bases: [16]?[*]u8 = @splat(null);
    var mem_sizes: [16]usize = @splat(0);
    var num_mems: u32 = 0;
    if (store.active_instance) |inst| {
        num_mems = @intCast(@min(inst.mem_addrs.len, 16));
        var m_i: usize = 0;
        while (m_i < num_mems) : (m_i += 1) {
            const mem = &store.mems.items[inst.mem_addrs[m_i]];
            mem_bases[m_i] = mem.data.ptr;
            mem_sizes[m_i] = mem.data.len;
        }
        if (num_mems > 0) {
            memory_base = mem_bases[0];
            memory_size = mem_sizes[0];
        }
    }

    var jit_ctx = JitContext{
        .store = store,
        .memory_base = memory_base,
        .memory_size = memory_size,
        .memories_bases = mem_bases,
        .memories_sizes = mem_sizes,
        .num_memories = num_mems,
        .jit_dispatcher = self,
        .inline_cache_ptr = if (store.jit_inline_caches) |c| @ptrCast(@alignCast(c)) else if (self.inline_cache_entries.len > 0) self.inline_cache_entries.ptr else null,
        .inline_cache_len = if (store.jit_inline_caches != null) store.jit_inline_caches_len else self.inline_cache_entries.len,
        .metric_ic_hits_ptr = &store.metrics.jit_ic_hits.raw,
        .metric_ic_misses_ptr = &store.metrics.jit_ic_misses.raw,
        .metric_devirt_hits_ptr = &store.metrics.jit_devirt_hits.raw,
        .deopt_func_idx = func_idx,
        .gc_segments_ptr = &store.gc_heap.segments,
    };
    disp.osr_mod.populateJitContextCardTable(&jit_ctx, store);
    jit_ctx.stack_limit = computeSafeStackLimit(@intFromPtr(&jit_ctx));

    const prev_jmp_buf = traps.active_jmp_buf;
    const prev_jit_ctx = traps.active_jit_context;
    // GC Phase 3.1: a context born while another is suspended (the
    // JIT -> interpreter -> JIT form) joins the same frame chain.
    if (prev_jit_ctx) |outer_ctx| {
        if (outer_ctx != &jit_ctx) jit_ctx.gc_chain_outer = outer_ctx;
    }
    const prev_in_jit = @atomicLoad(bool, &traps.is_in_jit, .acquire);
    if (!prev_in_jit and self.needsCodeGc()) {
        self.maybeCollectCodeCache(store, @intFromPtr(func_ptr));
    }
    const prev_mem_base = traps.active_memory_base;
    const prev_mem_size = traps.active_memory_size;
    traps.setInJit(false);
    traps.active_jit_context = &jit_ctx;
    if (memory_base) |base| {
        traps.active_memory_base = @intFromPtr(base);
        traps.active_memory_size = memory_size;
    }
    defer {
        traps.setInJit(false);
        traps.active_jmp_buf = prev_jmp_buf;
        traps.active_jit_context = prev_jit_ctx;
        traps.active_memory_base = prev_mem_base;
        traps.active_memory_size = prev_mem_size;
        if (!prev_in_jit) {
            traps.triggerHardwareSafepointPageFault(false);
        }
        traps.setInJit(prev_in_jit);
    }

    const fpu_state = FpuControl.saveAndSetup();
    defer FpuControl.restore(fpu_state);

    traps.pending_trap_error = null;
    const setjmp_res = traps.zygosSetJmp(&traps.active_jmp_buf);
    if (setjmp_res != 0) {
        traps.setInJit(false);
        const trap_cleanup = @import("trap_cleanup.zig");
        const trap_err: @import("../../errors.zig").WasmError = if (setjmp_res == 1) blk: {
            if (traps.pending_trap_error) |e| {
                traps.pending_trap_error = null;
                break :blk switch (e) {
                    error.UnreachableInstruction => error.UnreachableInstruction,
                    error.DivisionByZero => error.DivisionByZero,
                    error.IntegerOverflow => error.IntegerOverflow,
                    error.TableOutOfBounds => error.TableOutOfBounds,
                    error.UninitializedElement => error.UninitializedElement,
                    error.IndirectCallTypeMismatch => error.IndirectCallTypeMismatch,
                    error.NullPointerDereference => error.NullPointerDereference,
                    error.EpochDeadlineExceeded => error.EpochDeadlineExceeded,
                    error.StackOverflow => error.StackOverflow,
                    error.UnsupportedHostSignature => error.UnsupportedHostSignature,
                    else => error.MemoryOutOfBounds,
                };
            }
            break :blk error.MemoryOutOfBounds;
        } else if (setjmp_res == 2) {
            return try executeDeoptFallback(self, store, &jit_ctx, has_func_addr, func_addr, null);
        } else if (setjmp_res == 3)
            error.EpochDeadlineExceeded
        else if (setjmp_res == 4)
            error.StackOverflow
        else if (setjmp_res == 5)
            error.DivisionByZero
        else if (setjmp_res == 6)
            error.IntegerOverflow
        else
            error.MemoryOutOfBounds;
        return trap_cleanup.handleJitTrap(self.allocator, store, self.module, trap_err);
    }

    const sample_telemetry = func_idx < self.func_telemetry.len and
        (self.func_telemetry[func_idx].call_count.fetchAdd(1, .monotonic) & 15) == 0;
    const sample_t0: u64 = if (sample_telemetry) telemetry.getNsTimestamp() else 0;

    traps.setInJit(true);
    const res = switch (func.num_params) {
        0 => blk: {
            const f = @as(*const fn (*JitContext) callconv(.c) i64, @ptrCast(@alignCast(func_ptr)));
            break :blk f(&jit_ctx);
        },
        1 => blk: {
            const f = @as(*const fn (*JitContext, i64) callconv(.c) i64, @ptrCast(@alignCast(func_ptr)));
            break :blk f(&jit_ctx, args[0]);
        },
        2 => blk: {
            const f = @as(*const fn (*JitContext, i64, i64) callconv(.c) i64, @ptrCast(@alignCast(func_ptr)));
            break :blk f(&jit_ctx, args[0], args[1]);
        },
        3 => blk: {
            const f = @as(*const fn (*JitContext, i64, i64, i64) callconv(.c) i64, @ptrCast(@alignCast(func_ptr)));
            break :blk f(&jit_ctx, args[0], args[1], args[2]);
        },
        4 => blk: {
            const f = @as(*const fn (*JitContext, i64, i64, i64, i64) callconv(.c) i64, @ptrCast(@alignCast(func_ptr)));
            break :blk f(&jit_ctx, args[0], args[1], args[2], args[3]);
        },
        5 => blk: {
            const f = @as(*const fn (*JitContext, i64, i64, i64, i64, i64) callconv(.c) i64, @ptrCast(@alignCast(func_ptr)));
            break :blk f(&jit_ctx, args[0], args[1], args[2], args[3], args[4]);
        },
        6 => blk: {
            const f = @as(*const fn (*JitContext, i64, i64, i64, i64, i64, i64) callconv(.c) i64, @ptrCast(@alignCast(func_ptr)));
            break :blk f(&jit_ctx, args[0], args[1], args[2], args[3], args[4], args[5]);
        },
        else => unreachable,
    };
    traps.setInJit(false);

    if (sample_telemetry) {
        const elapsed_ns = telemetry.getNsTimestamp() -| sample_t0;
        const slot = &self.func_telemetry[func_idx];
        if (func.tier == .baseline and !func.is_lazy) {
            const prev = slot.baseline_ewma_ns.load(.monotonic);
            const next_val = if (prev == 0) @max(elapsed_ns, 1) else ((prev * 3) + elapsed_ns) / 4;
            slot.baseline_ewma_ns.store(@max(next_val, 1), .release);
        } else if (func.has_neuro_embedding) {
            const base_ns = slot.baseline_ewma_ns.load(.acquire);
            if (base_ns > 0 and slot.opt_feedback_done.cmpxchgStrong(0, 1, .acq_rel, .monotonic) == null) {
                const diff = @as(i64, @intCast(base_ns)) - @as(i64, @intCast(elapsed_ns));
                const speedup_pct: i32 = @intCast(std.math.clamp(@divTrunc(diff * 100, @as(i64, @intCast(base_ns))), -32, 32));
                if (speedup_pct != 0) {
                    self.recordObservedSpeedupFeedback(func.neuro_embedding, speedup_pct);
                }
            }
        }
    }

    return if (func.has_return) res else 0;
}

pub const i64ToValue = value_conv.i64ToValue;
pub const valueToI64 = value_conv.valueToI64;

fn readCpuReg64(cpu_ctx: *const disp.CpuContext, reg: u8) u64 {
    return switch (reg) {
        0 => cpu_ctx.rax,
        1 => cpu_ctx.rcx,
        2 => cpu_ctx.rdx,
        3 => cpu_ctx.rbx,
        4 => cpu_ctx.rsp,
        5 => cpu_ctx.rbp,
        6 => cpu_ctx.rsi,
        7 => cpu_ctx.rdi,
        8 => cpu_ctx.r8,
        9 => cpu_ctx.r9,
        10 => cpu_ctx.r10,
        11 => cpu_ctx.r11,
        12 => cpu_ctx.r12,
        13 => cpu_ctx.r13,
        14 => cpu_ctx.r14,
        15 => cpu_ctx.r15,
        else => 0,
    };
}

fn readDeoptLocalRaw(jit_ctx: *const JitContext, l_idx: usize) u64 {
    if (l_idx < jit_ctx.deopt_locals.len) {
        return jit_ctx.deopt_locals[l_idx];
    }
    if (jit_ctx.deopt_ctx.rbp != 0) {
        const slot_addr = jit_ctx.deopt_ctx.rbp - (l_idx + 1) * 8;
        return @as(*const u64, @ptrFromInt(slot_addr)).*;
    }
    return 0;
}

fn computeSafeStackLimit(sp_ref: usize) usize {
    const requested = sp_ref -| (512 * 1024);
    if (comptime builtin.os.tag == .windows) {
        const kernel32 = struct {
            pub extern "kernel32" fn GetCurrentThreadStackLimits(
                LowLimit: *usize,
                HighLimit: *usize,
            ) callconv(.winapi) void;
        };
        var low: usize = 0;
        var high: usize = 0;
        kernel32.GetCurrentThreadStackLimits(&low, &high);
        if (low != 0 and sp_ref > low) {
            const safe_floor = low + (64 * 1024);
            if (safe_floor < sp_ref) return @max(requested, safe_floor);
        }
    }
    return requested;
}

fn executeDeoptFallback(
    self: *JitDispatcher,
    store: *Store,
    jit_ctx: *JitContext,
    has_func_addr: bool,
    fallback_func_addr: u32,
    arm64_regs: ?[*]const u64,
) !i64 {
    const deopt_func_addr = blk: {
        const active_inst = store.active_instance orelse return error.NoActiveInstance;
        if (jit_ctx.deopt_func_idx < active_inst.func_addrs.len) {
            break :blk active_inst.func_addrs[jit_ctx.deopt_func_idx];
        }
        if (has_func_addr) break :blk fallback_func_addr;
        return error.NullPointerDereference;
    };
    const func_entry = store.funcs.items[deopt_func_addr];
    const wasm_func = switch (func_entry) {
        .wasm => |w| w,
        .host => return error.DeoptOnHostFunctionNotSupported,
    };

    var deopt_lock_held = true;
    self.lockShared();
    errdefer if (deopt_lock_held) self.unlockShared();

    const deopt_meta = self.deopt_metadata.get(.{
        .func_idx = jit_ctx.deopt_func_idx,
        .pc = @intCast(jit_ctx.deopt_pc),
    });
    const is_mid_osr = if (deopt_meta) |m| m.stack_map.has_osr_frame else false;

    const num_params = wasm_func.type.params.len;
    if (!is_mid_osr and num_params > jit_ctx.deopt_locals.len) return error.ValidationError;
    var num_locals: usize = num_params;
    for (wasm_func.code.locals) |loc| {
        num_locals = std.math.add(usize, num_locals, loc.count) catch return error.ValidationError;
    }
    if (num_locals > 65536) return error.ValidationError;
    const locals = try self.allocator.alloc(Value, num_locals);
    var locals_transferred = false;
    errdefer if (!locals_transferred) self.allocator.free(locals);

    var l_idx: usize = 0;
    for (wasm_func.type.params) |p_type| {
        locals[l_idx] = i64ToValue(@bitCast(readDeoptLocalRaw(jit_ctx, l_idx)), p_type);
        l_idx += 1;
    }
    for (wasm_func.code.locals) |loc| {
        for (0..loc.count) |_| {
            locals[l_idx] = if (is_mid_osr)
                i64ToValue(@bitCast(readDeoptLocalRaw(jit_ctx, l_idx)), loc.type)
            else
                defaultValForType(loc.type);
            l_idx += 1;
        }
    }

    const interpreter_ptr = try self.allocator.create(Interpreter);
    interpreter_ptr.* = Interpreter.init(self.allocator, store, deopt_func_addr);
    var keep_interpreter = false;
    defer if (!keep_interpreter) {
        interpreter_ptr.deinit();
        self.allocator.destroy(interpreter_ptr);
    };

    try interpreter_ptr.frame_stack.frames.append(self.allocator, .{
        .module_instance = store.active_instance.?,
        .locals = locals,
    });
    locals_transferred = true;

    if (is_mid_osr) {
        const meta = deopt_meta.?;
        try interpreter_ptr.control_frames.append(self.allocator, .{
            .pc = std.math.maxInt(usize),
            .opcode = 0x02,
            .stack_size = 0,
            .arity = @intCast(wasm_func.type.results.len),
        });
        for (meta.stack_map.osr_control.items) |cf| {
            try interpreter_ptr.control_frames.append(self.allocator, .{
                .pc = cf.pc,
                .opcode = cf.opcode,
                .stack_size = cf.stack_size,
                .arity = cf.arity,
                .try_pc = cf.try_pc,
            });
        }
        for (meta.stack_map.osr_stack.items) |slot| {
            const raw_val: u64 = if ((builtin.cpu.arch == .riscv64 or builtin.cpu.arch == .x86_64) and slot.reg >= 0x80 and jit_ctx.deopt_ctx.rbp != 0) blk: {
                const spill_slot_idx: usize = @intCast(slot.reg - 0x80);
                const slot_addr = jit_ctx.deopt_ctx.rbp - (num_locals + 2 + spill_slot_idx) * 8;
                break :blk @as(*const u64, @ptrFromInt(slot_addr)).*;
            } else if (arm64_regs) |regs| blk: {
                const max_regs: usize = if (builtin.cpu.arch == .riscv64) 64 else 29;
                break :blk if (slot.reg < max_regs) regs[slot.reg] else 0;
            } else readCpuReg64(&jit_ctx.deopt_ctx, slot.reg);
            try interpreter_ptr.stack.values.append(
                self.allocator,
                i64ToValue(@bitCast(raw_val), slot.val_type),
            );
        }
        interpreter_ptr.is_suspended = true;
        interpreter_ptr.suspended_pc = @intCast(jit_ctx.deopt_pc);
    }

    self.unlockShared();
    deopt_lock_held = false;

    const run_res = interpreter_ptr.run(wasm_func.code.code, wasm_func.jump_table, wasm_func.type.results.len);

    if (run_res == error.Suspended) {
        store.suspended_interpreter = interpreter_ptr;
        keep_interpreter = true;
        return error.Suspended;
    }

    interpreter_ptr.cleanLocalAllocations(interpreter_ptr.frame_stack.frames.items.len);
    while (interpreter_ptr.frame_stack.frames.items.len > 0) {
        self.allocator.free(interpreter_ptr.frame_stack.frames.pop().?.locals);
    }

    try run_res;

    if (wasm_func.type.results.len > 0) {
        const popped_val = try interpreter_ptr.popValue();
        return valueToI64(popped_val);
    } else {
        return 0;
    }
}

fn defaultValForType(val_type: ValType) Value {
    return switch (val_type) {
        .i32 => .{ .i32 = 0 },
        .i64 => .{ .i64 = 0 },
        .f32 => .{ .f32 = 0.0 },
        .f64 => .{ .f64 = 0.0 },
        .v128 => .{ .v128 = 0 },
        .funcref => .{ .funcref = null },
        .externref => .{ .externref = null },
        .anyref => .{ .anyref = null },
        .eqref => .{ .eqref = null },
        .i31ref => .{ .i31ref = 0 },
        .structref => .{ .structref = null },
        .arrayref => .{ .arrayref = null },
        .contref => .{ .contref = null },
    };
}

pub fn triggerDeopt() callconv(.c) noreturn {
    traps.zygosLongJmp(&traps.active_jmp_buf, 2);
}

fn jitDeoptInPlaceWithRegs(jit_ctx: *JitContext, arm64_regs: ?[*]const u64) i64 {
    const disp_ptr_raw = jit_ctx.jit_dispatcher orelse {
        traps.zygosLongJmp(&traps.active_jmp_buf, 2);
    };
    const dispatcher: *JitDispatcher = @ptrCast(@alignCast(disp_ptr_raw));
    const was_in_jit = @atomicLoad(bool, &traps.is_in_jit, .acquire);
    traps.setInJit(false);
    defer traps.setInJit(was_in_jit);

    const res = executeDeoptFallback(dispatcher, jit_ctx.store, jit_ctx, false, 0, arm64_regs) catch |err| {
        traps.pending_trap_error = err;
        traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    };
    return res;
}

pub fn jitDeoptInPlace(jit_ctx: *JitContext) callconv(.c) i64 {
    return jitDeoptInPlaceWithRegs(jit_ctx, null);
}

pub fn jitDeoptArm64(pc: u64, func_idx: u32, fp: usize, num_locals: u32, regs_ptr: ?[*]const u64) callconv(.c) i64 {
    const raw_ctx = traps.active_jit_context orelse {
        traps.zygosLongJmp(&traps.active_jmp_buf, 2);
    };
    const jit_ctx: *JitContext = @ptrCast(@alignCast(raw_ctx));
    jit_ctx.deopt_pc = pc;
    jit_ctx.deopt_func_idx = func_idx;
    if (fp != 0) {
        jit_ctx.deopt_ctx.rbp = @intCast(fp);
        const count: usize = @min(num_locals, 64);
        for (0..count) |idx| {
            const slot_addr = fp - (idx + 1) * 8;
            jit_ctx.deopt_locals[idx] = @as(*const u64, @ptrFromInt(slot_addr)).*;
        }
    }
    return jitDeoptInPlaceWithRegs(jit_ctx, regs_ptr);
}

pub fn triggerOobTrap() callconv(.c) noreturn {
    traps.zygosLongJmp(&traps.active_jmp_buf, 1);
}

pub fn triggerEpochDeadline() callconv(.c) noreturn {
    traps.zygosLongJmp(&traps.active_jmp_buf, 3);
}

pub fn triggerStackOverflow() callconv(.c) noreturn {
    traps.zygosLongJmp(&traps.active_jmp_buf, 4);
}

pub fn triggerDivZeroTrap() callconv(.c) noreturn {
    traps.zygosLongJmp(&traps.active_jmp_buf, 5);
}

pub fn triggerIntOverflowTrap() callconv(.c) noreturn {
    traps.zygosLongJmp(&traps.active_jmp_buf, 6);
}
