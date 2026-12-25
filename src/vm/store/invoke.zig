//! invoke.zig - Function invocation, execution resumption, host function creation, and module instantiation

const std = @import("std");
const builtin = @import("builtin");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const module = @import("../../module.zig");
const wasm_c_api = @import("../../ffi/wasm_c_api.zig");
const helpers = @import("../helpers.zig");
const store_def = @import("store_def.zig");
const vm_types = @import("../types.zig");
const instance_store = @import("instance_store.zig");
const memory_store = @import("memory_store.zig");
const table_store = @import("table_store.zig");
const interpreter_mod = @import("../interpreter.zig");
const linker_mod = @import("../linker.zig");
const host_c_call = @import("host_c_call.zig");

const ValType = types.ValType;
const FuncType = types.FuncType;
const Value = types.Value;
const WasmError = errors.WasmError;
const Module = module.Module;
const Store = store_def.Store;
const Instance = instance_store.Instance;
const FunctionInstance = instance_store.FunctionInstance;
const GlobalInstance = instance_store.GlobalInstance;
const TagInstance = instance_store.TagInstance;
const ExternalValue = instance_store.ExternalValue;
const ExportInstance = instance_store.ExportInstance;
const MemoryInstance = memory_store.MemoryInstance;
const TableInstance = table_store.TableInstance;
const Interpreter = interpreter_mod.Interpreter;
const Linker = linker_mod.Linker;
const HostFn = instance_store.HostFn;
const PAGE_SIZE = instance_store.PAGE_SIZE;
const MAX_CALL_STACK_DEPTH = instance_store.MAX_CALL_STACK_DEPTH;
const MAX_VM_NESTING_DEPTH = instance_store.MAX_VM_NESTING_DEPTH;
const defaultValue = instance_store.defaultValue;
const cloneFuncType = instance_store.cloneFuncType;
const cloneCompositeTypes = instance_store.cloneCompositeTypes;
const buildJumpTable = helpers.buildJumpTable;
const evaluateConstExpr = helpers.evaluateConstExpr;

threadlocal var vm_nesting_depth: usize = 0;
threadlocal var last_trap_stack_dump_buf: [4096]u8 = undefined;
threadlocal var last_trap_stack_dump_len: usize = 0;

pub fn getLastTrapStackDump() []const u8 {
    return last_trap_stack_dump_buf[0..last_trap_stack_dump_len];
}

pub fn isGuestTrapError(err: WasmError) bool {
    return switch (err) {
        error.DivisionByZero,
        error.MemoryOutOfBounds,
        error.TableOutOfBounds,
        error.UnreachableInstruction,
        error.UninitializedElement,
        error.IndirectCallTypeMismatch,
        error.StackOverflow,
        error.CallStackOverflow,
        error.NullPointerDereference,
        error.HardwareProtectionViolation,
        error.MemoryAccessTagMismatch,
        error.IntegerOverflow,
        error.OutOfFuel,
        error.EpochDeadlineExceeded,
        error.RuntimePanic,
        error.UncaughtException,
        => true,
        else => false,
    };
}

pub fn cleanupWasiOnTrap(store: *Store) void {
    if (store.wasi_ctx == null) return;
    if (store.wasi_ctx_owned) {
        @import("../traps.zig").emergencyCleanupWasi();
        return;
    }
    if (store.wasi_version == 2) {
        const Preview2Context = @import("../../wasi/preview2.zig").Preview2Context;
        const ctx = @as(*Preview2Context, @ptrCast(@alignCast(store.wasi_ctx.?)));
        ctx.cleanupOnTrap();
    } else {
        const WasiContext = @import("../../wasi/p1/types.zig").WasiContext;
        const ctx = @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?)));
        ctx.cleanupOnTrap();
    }
}

fn emitDwarfStackDumpOnTrap(
    allocator: std.mem.Allocator,
    interp: *Interpreter,
    mod: *const Module,
    err: WasmError,
) void {
    if (!isGuestTrapError(err)) return;
    if (comptime @import("build_options").wasm_freestanding_minimal) return;
    const dwarf = @import("../../dwarf.zig");
    if (comptime !dwarf.is_enabled) return;

    var has_dwarf = false;
    for (mod.custom_sections) |sec| {
        if (std.mem.eql(u8, sec.name, ".debug_line") or std.mem.eql(u8, sec.name, ".debug_info")) {
            has_dwarf = true;
            break;
        }
    }
    if (!has_dwarf) return;

    const pcs = interp.getBacktrace(allocator) catch return;
    defer allocator.free(pcs);

    var dwarf_ctx = dwarf.DwarfContext.init(allocator);
    defer dwarf_ctx.deinit();
    dwarf_ctx.loadFromSections(mod.custom_sections);
    dwarf_ctx.decodeAll() catch return;

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    dwarf_ctx.formatStackDump(pcs, &aw.writer) catch return;
    if (pcs.len > 0) {
        dwarf_ctx.formatCoreProfileEntry(pcs[0], 1, &aw.writer) catch {};
    }

    const dumped = aw.written();
    const copy_len = @min(dumped.len, last_trap_stack_dump_buf.len);
    @memcpy(last_trap_stack_dump_buf[0..copy_len], dumped[0..copy_len]);
    last_trap_stack_dump_len = copy_len;

    if (dumped.len > 0 and !builtin.is_test) {
        std.debug.print("WASM Trap ({s}) Stack Dump:\n{s}", .{ @errorName(err), dumped });
    }
}

pub fn emitDwarfStackDumpForStoreTrap(
    allocator: std.mem.Allocator,
    store: *Store,
    mod: *const Module,
    err: WasmError,
) void {
    if (!isGuestTrapError(err)) return;
    if (comptime @import("build_options").wasm_freestanding_minimal) return;
    const dwarf = @import("../../dwarf.zig");
    if (comptime !dwarf.is_enabled) return;

    var has_dwarf = false;
    for (mod.custom_sections) |sec| {
        if (std.mem.eql(u8, sec.name, ".debug_line") or std.mem.eql(u8, sec.name, ".debug_info")) {
            has_dwarf = true;
            break;
        }
    }
    if (!has_dwarf) return;

    var dwarf_ctx = dwarf.DwarfContext.init(allocator);
    defer dwarf_ctx.deinit();
    dwarf_ctx.loadFromSections(mod.custom_sections);
    dwarf_ctx.decodeAll() catch return;

    var fallback_pcs = [_]usize{0};
    var owned_pcs: ?[]usize = null;
    defer if (owned_pcs) |slice| allocator.free(slice);

    if (interpreter_mod.active_interpreter) |interp| {
        if (interp.getBacktrace(allocator)) |bt| {
            owned_pcs = bt;
        } else |_| {}
    } else if (store.suspended_interpreter) |interp| {
        if (interp.getBacktrace(allocator)) |bt| {
            owned_pcs = bt;
        } else |_| {}
    } else if (comptime !@import("build_options").pure_interpreter and !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
        const traps = @import("../traps.zig");
        if (traps.active_jit_context) |jit_ctx| {
            if (jit_ctx.deopt_pc != 0) {
                fallback_pcs[0] = @intCast(jit_ctx.deopt_pc);
            } else if (traps.trap_fault_address != 0) {
                fallback_pcs[0] = traps.trap_fault_address;
            }
        } else if (traps.trap_fault_address != 0) {
            fallback_pcs[0] = traps.trap_fault_address;
        }
    }

    const pcs: []const usize = if (owned_pcs) |slice| (if (slice.len > 0) slice else &fallback_pcs) else &fallback_pcs;

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    dwarf_ctx.formatStackDump(pcs, &aw.writer) catch return;
    if (pcs.len > 0) {
        dwarf_ctx.formatCoreProfileEntry(pcs[0], 1, &aw.writer) catch {};
    }

    const dumped = aw.written();
    const copy_len = @min(dumped.len, last_trap_stack_dump_buf.len);
    @memcpy(last_trap_stack_dump_buf[0..copy_len], dumped[0..copy_len]);
    last_trap_stack_dump_len = copy_len;

    if (dumped.len > 0 and !builtin.is_test) {
        std.debug.print("WASM Trap ({s}) Stack Dump:\n{s}", .{ @errorName(err), dumped });
    }
}

pub fn createHostFunction(
    allocator: std.mem.Allocator,
    store: *Store,
    func_type: FuncType,
    host_fn: HostFn,
    userdata: ?*anyopaque,
) !u32 {
    var cloned_type = try cloneFuncType(allocator, func_type);
    errdefer cloned_type.deinit(allocator);

    const func_inst = FunctionInstance{
        .host = .{
            .type = cloned_type,
            .func = host_fn,
            .userdata = userdata,
        },
    };

    const addr = @as(u32, @intCast(store.funcs.items.len));
    try store.funcs.append(allocator, func_inst);
    return addr;
}

/// The channel generation whose message was most recently
/// materialized into an exception object. A host exception set
/// inside a nested invoke is materialized at the inner boundary;
/// when the same call chain later reaches an enclosing host
/// boundary, the generation comparison alone would raise it a
/// second time even if a guest clause already caught it inside.
/// The watermark separates the cases: at or below it, delivery
/// already happened, and the exception crosses the enclosing
/// boundary only while it is still in flight -- still the store's
/// active exception, carrying the host tag. A clause that takes
/// the exception consumes the object (the propagation handler
/// clears store.active_exception), so a caught exception stays
/// caught; an exception nobody caught is still the active object
/// when the enclosing boundary is reached and must not be lost.
threadlocal var host_exception_delivered_generation: u64 = 0;

/// Materialize the pending host exception as an exception object
/// in the store, so the guest's propagation machinery can deliver
/// it to a catch clause. The channel carries only a message string,
/// which becomes no payload: values stays empty. The message is
/// NOT consumed: it stays readable through zygos_get_host_exception
/// after the invoke, which is the embedder's error channel. The
/// delivery is exactly-once because the detection sites compare
/// the channel generation against the value sampled before the
/// host call -- a message only raises in the invoke whose call
/// set it. The object needs no allocation and cannot fail.
fn materializeHostException(store: *Store) void {
    if (store.active_exception) |*old| old.deinit(store.allocator);
    store.active_exception = .{
        .tag_addr = vm_types.host_exception_tag_addr,
        .values = &.{},
        .stack_trace = &.{},
    };
    host_exception_delivered_generation = store_def.ffi_exception_generation;
}

const HostExceptionAction = enum { none, materialize, propagate };

/// Decide what a host boundary does about the pending host
/// exception message, given the channel generation sampled before
/// the host call ran. A message set during this call and not yet
/// delivered materializes here (the U1 delivery). A message at the
/// delivered watermark was already materialized at an inner
/// boundary: it crosses this boundary only as .propagate, while
/// its object is still the store's active exception, and is .none
/// once a clause inside has consumed it.
fn hostExceptionAction(store: *Store, sampled_gen: u64) HostExceptionAction {
    if (store_def.ffi_exception_msg == null) return .none;
    const gen = store_def.ffi_exception_generation;
    if (gen == sampled_gen) return .none;
    if (gen == host_exception_delivered_generation) {
        if (store.active_exception) |exc| {
            if (exc.tag_addr == vm_types.host_exception_tag_addr) return .propagate;
        }
        return .none;
    }
    return .materialize;
}

fn raiseHostException(store: *Store, sampled_gen: u64) ?WasmError {
    switch (hostExceptionAction(store, sampled_gen)) {
        .materialize => {
            materializeHostException(store);
            return error.UncaughtException;
        },
        .propagate => return error.UncaughtException,
        .none => return null,
    }
}

fn invokeInner(
    allocator: std.mem.Allocator,
    store: *Store,
    func_addr: u32,
    args: []const Value,
) WasmError![]Value {
    const prev_active_store = store_def.threadlocal_active_store;
    store_def.threadlocal_active_store = store;
    defer store_def.threadlocal_active_store = prev_active_store;

    if (store.parent) |parent| {
        if (parent.epoch_ptr) |pep| {
            store.epoch_ptr = pep;
        }
        if (parent.epoch_deadline < store.epoch_deadline) {
            store.epoch_deadline = parent.epoch_deadline;
        }
    }

    if (vm_nesting_depth >= MAX_VM_NESTING_DEPTH) return error.CallStackOverflow;
    vm_nesting_depth += 1;
    defer vm_nesting_depth -= 1;

    if (@atomicLoad(usize, &store.call_stack_depth, .seq_cst) >= MAX_CALL_STACK_DEPTH) return error.CallStackOverflow;
    _ = @atomicRmw(usize, &store.call_stack_depth, .Add, 1, .seq_cst);
    defer _ = @atomicRmw(usize, &store.call_stack_depth, .Sub, 1, .seq_cst);

    if (func_addr >= store.funcs.items.len) return error.ValidationError;
    const func = store.funcs.items[func_addr];

    const func_type = switch (func) {
        .wasm => |w| w.type,
        .host => |h| h.type,
    };

    if (args.len != func_type.params.len) return error.TypeMismatch;
    for (args, func_type.params) |a, expected| {
        if (!a.getType().isSubtypeOf(expected)) return error.TypeMismatch;
    }

    switch (func) {
        .host => |h| {
            const host_exc_gen = store_def.ffi_exception_generation;
            const results = try allocator.alloc(Value, func_type.results.len);
            errdefer allocator.free(results);

            if (h.c_func) |cf| {
                if (h.c_func_is_w3c) {
                    var w3c_args_data = try allocator.alloc(wasm_c_api.wasm_val_t, args.len);
                    defer allocator.free(w3c_args_data);
                    for (args, 0..) |arg, idx| {
                        w3c_args_data[idx] = wasm_c_api.wasm_val_t.fromValue(arg);
                    }
                    const w3c_args = wasm_c_api.wasm_val_vec_stub{
                        .size = args.len,
                        .data = w3c_args_data.ptr,
                    };

                    var w3c_results_data = try allocator.alloc(wasm_c_api.wasm_val_t, func_type.results.len);
                    defer allocator.free(w3c_results_data);
                    for (func_type.results, 0..) |rt, idx| {
                        w3c_results_data[idx] = wasm_c_api.wasm_val_t.fromValue(defaultValue(rt));
                    }
                    var w3c_results = wasm_c_api.wasm_val_vec_stub{
                        .size = func_type.results.len,
                        .data = w3c_results_data.ptr,
                    };

                    const trap = if (h.c_func_env) |env| label: {
                        const cb = @as(*const fn (?*anyopaque, ?*const wasm_c_api.wasm_val_vec_stub, ?*wasm_c_api.wasm_val_vec_stub) callconv(.c) ?*anyopaque, @ptrCast(@alignCast(cf)));
                        break :label cb(env, &w3c_args, &w3c_results);
                    } else label: {
                        const cb = @as(*const fn (?*const wasm_c_api.wasm_val_vec_stub, ?*wasm_c_api.wasm_val_vec_stub) callconv(.c) ?*anyopaque, @ptrCast(@alignCast(cf)));
                        break :label cb(&w3c_args, &w3c_results);
                    };

                    if (raiseHostException(store, host_exc_gen)) |err| {
                        return err;
                    }
                    if (trap != null) {
                        // A trap out of the callback while an exception
                        // object is live in the store is that exception
                        // crossing this boundary -- the callback received
                        // it as a trap from its own nested invoke -- not
                        // an unreachable instruction: the object keeps
                        // its identity and the caller's clauses decide.
                        if (store.active_exception != null) {
                            return error.UncaughtException;
                        }
                        return error.UnreachableInstruction;
                    }

                    for (w3c_results_data, 0..) |w_res, idx| {
                        const val = w_res.toValue();
                        if (!val.getType().isSubtypeOf(func_type.results[idx])) {
                            return error.TypeMismatch;
                        }
                        results[idx] = val;
                    }
                } else if (h.c_func_is_ffi) {
                    const ffi = @import("../../ffi.zig");
                    var c_args = try allocator.alloc(ffi.zygos_value_ffi, args.len);
                    defer allocator.free(c_args);
                    for (args, 0..) |arg, idx| {
                        c_args[idx] = ffi.zygos_value_ffi.fromNative(arg);
                    }

                    var c_results = try allocator.alloc(ffi.zygos_value_ffi, func_type.results.len);
                    defer allocator.free(c_results);
                    for (func_type.results, 0..) |rt, idx| {
                        c_results[idx] = ffi.zygos_value_ffi.fromNative(defaultValue(rt));
                    }

                    const f = @as(ffi.zygos_host_fn, @ptrCast(@alignCast(cf)));
                    f(store, c_args.ptr, c_results.ptr);

                    for (c_results, 0..) |c_res, idx| {
                        const val = c_res.toNative();
                        if (!val.getType().isSubtypeOf(func_type.results[idx])) {
                            return error.TypeMismatch;
                        }
                        results[idx] = val;
                    }
                } else {
                    // Plain C host function (neither w3c nor FFI): the
                    // wasm signature is the C signature, so it must never
                    // go through the FFI branch above - that convention
                    // silently produced wrong results. The generic route
                    // calls it with its real signature for the scalar
                    // class and refuses the rest with a named error.
                    try host_c_call.callPlainCFunc(allocator, cf, func_type, args, results);
                }
            } else {
                try h.func(h.userdata, allocator, store, args, results);
            }

            if (raiseHostException(store, host_exc_gen)) |err| {
                return err;
            }
            return results;
        },

        .wasm => |w| {
            const prev_active = store.active_instance;
            store.active_instance = w.module_instance;
            defer store.active_instance = prev_active;

            if (comptime @import("../../jit.zig").has_native_jit) {
                if (store.jit_dispatcher) |disp_ptr| {
                    const jit_tramp = @import("../../jit/dispatcher/trampoline.zig");
                    const dispatcher: *jit_tramp.JitDispatcher = @ptrCast(@alignCast(disp_ptr));
                    for (w.module_instance.func_addrs, 0..) |addr, fidx| {
                        if (addr == func_addr) {
                            dispatcher.onInterpreterEntry(store, @intCast(fidx));
                            break;
                        }
                    }
                }
            }

            const MAX_LOCALS_PER_FUNC: usize = 50_000;
            var num_locals: usize = w.type.params.len;
            for (w.code.locals) |loc| {
                const new_count = @addWithOverflow(num_locals, @as(usize, loc.count));
                if (new_count[1] != 0 or new_count[0] > MAX_LOCALS_PER_FUNC) {
                    return error.ValidationError;
                }
                num_locals = new_count[0];
            }

            const locals = try allocator.alloc(Value, num_locals);
            var locals_owned = true;
            errdefer if (locals_owned) allocator.free(locals);
            @memcpy(locals[0..w.type.params.len], args);
            var offset: usize = w.type.params.len;
            for (w.code.locals) |loc| {
                const def = defaultValue(loc.type);
                var i: usize = 0;
                while (i < loc.count) : (i += 1) {
                    locals[offset] = def;
                    offset += 1;
                }
            }

            const interpreter_ptr = try allocator.create(Interpreter);
            interpreter_ptr.* = Interpreter.init(allocator, store, func_addr);
            var keep_interpreter = false;
            errdefer if (!keep_interpreter) {
                while (interpreter_ptr.frame_stack.frames.items.len > 0) {
                    allocator.free(interpreter_ptr.frame_stack.frames.pop().?.locals);
                }
                interpreter_ptr.deinit();
                allocator.destroy(interpreter_ptr);
            };

            const run_res = blk: {
                try interpreter_ptr.frame_stack.frames.append(allocator, .{
                    .module_instance = w.module_instance,
                    .locals = locals,
                    .pc = interpreter_ptr.current_pc,
                    .func_addr = func_addr,
                });
                locals_owned = false;

                const traps = @import("../traps.zig");
                traps.initTraps();
                traps.is_in_interpreter = true;
                defer traps.is_in_interpreter = false;

                const instance = w.module_instance;
                if (instance.mem_addrs.len > 0) {
                    const mem = &store.mems.items[instance.mem_addrs[0]];
                    traps.active_memory_base = @intFromPtr(mem.data.ptr);
                    traps.active_memory_size = if (@sizeOf(usize) >= 8) 8 * 1024 * 1024 * 1024 else std.math.maxInt(usize);
                } else {
                    traps.active_memory_base = 0;
                    traps.active_memory_size = 0;
                }

                // Save/restore window over the protection keys of ALL store
                // memories (not just memory 0): access is granted for the
                // execute and each key's previous state is restored after —
                // the thread is never left sealed.
                var sandbox_window = store.openMemoryKeyWindow();
                defer {
                    traps.active_memory_base = 0;
                    traps.active_memory_size = 0;
                    sandbox_window.close();
                }

                // The trap buffer is shared caller state: the setjmp
                // target installed here belongs to this invoke only. A
                // caller that flattens a callee error into a trap after
                // this invoke returns (the JIT bridge does) longjmps
                // through the buffer, and it must find the caller's
                // landing pad there, not this frame's.
                const saved_jmp_buf = traps.active_jmp_buf;
                defer traps.active_jmp_buf = saved_jmp_buf;

                traps.pending_trap_error = null;
                const setjmp_res = traps.zygosSetJmp(&traps.active_jmp_buf);
                const res = if (setjmp_res == 0)
                    interpreter_ptr.run(w.code.code, w.jump_table, w.type.results.len)
                else
                    mapSetjmpTrapError(setjmp_res);

                if (res == error.Suspended or res == error.EpochDeadlineExceeded) {
                    setSuspendedInterpreter(store, interpreter_ptr);
                    keep_interpreter = true;
                    break :blk res;
                }

                if (res) |_| {} else |err| {
                    emitDwarfStackDumpOnTrap(allocator, interpreter_ptr, w.module_instance.module, err);
                }

                interpreter_ptr.cleanLocalAllocations(interpreter_ptr.frame_stack.frames.items.len);
                const popped = interpreter_ptr.frame_stack.frames.pop().?;
                allocator.free(popped.locals);
                break :blk res;
            };

            if (run_res == error.Suspended) return error.Suspended;
            if (run_res == error.EpochDeadlineExceeded) return error.EpochDeadlineExceeded;
            run_res catch |err| {
                return @errorCast(err);
            };

            const results = try allocator.alloc(Value, func_type.results.len);
            errdefer allocator.free(results);
            var i: usize = func_type.results.len;
            while (i > 0) {
                i -= 1;
                const val = try interpreter_ptr.popValue();
                if (!val.getType().isSubtypeOf(func_type.results[i])) return error.TypeMismatch;
                results[i] = val;
            }

            interpreter_ptr.deinit();
            allocator.destroy(interpreter_ptr);
            return results;
        },
    }
}

pub fn invokeFunction(
    allocator: std.mem.Allocator,
    store: *Store,
    func_addr: u32,
    args: []const Value,
) WasmError![]Value {
    // Telemetry span of the invocation, when the Store has an active manager.
    var span_invoke: ?@import("../../debug/telemetry.zig").Span = null;
    if (store.telemetry) |tel| span_invoke = tel.startSpan("invoke");
    defer if (store.telemetry) |tel| {
        if (span_invoke) |*s| tel.endSpan(s);
    };
    const traps_mod = @import("../traps.zig");
    traps_mod.enforceMonotonicRoundingMode();

    last_trap_stack_dump_len = 0;
    const prev_thread_id = store.setActiveThreadId(std.Thread.getCurrentId());
    defer _ = store.setActiveThreadId(prev_thread_id);

    const results = invokeInner(allocator, store, func_addr, args) catch |err| {
        if (isGuestTrapError(err)) {
            _ = store.metrics.trap_count.fetchAdd(1, .monotonic);
            if (comptime !@import("build_options").wasm_freestanding_minimal) {
                @import("../../metrics/prometheus.zig").global_metrics.wasm_traps_total.inc();
            }
        }
        if (store.telemetry) |tel| {
            switch (err) {
                error.DivisionByZero, error.MemoryOutOfBounds, error.TableOutOfBounds, error.UnreachableInstruction, error.UninitializedElement, error.IndirectCallTypeMismatch, error.StackOverflow, error.CallStackOverflow, error.NullPointerDereference, error.HardwareProtectionViolation, error.MemoryAccessTagMismatch => {
                    tel.logTrapStructured(0, 0, @errorName(err));
                },
                else => {},
            }
        }
        if (@atomicLoad(usize, &store.call_stack_depth, .seq_cst) == 0 and isGuestTrapError(err)) {
            cleanupWasiOnTrap(store);
        }
        return err;
    };
    return results;
}

pub const invoke = invokeFunction;

fn setSuspendedInterpreter(store: *Store, interpreter_ptr: *Interpreter) void {
    if (store.suspended_interpreter) |prev| {
        if (prev != interpreter_ptr) {
            while (prev.frame_stack.frames.items.len > 0) {
                prev.allocator.free(prev.frame_stack.frames.pop().?.locals);
            }
            prev.deinit();
            prev.allocator.destroy(prev);
        }
    }
    store.suspended_interpreter = interpreter_ptr;
}

fn resumeExecutionInner(store: *Store) WasmError![]Value {
    const interpreter_ptr = store.suspended_interpreter orelse return error.ValidationError;
    if (interpreter_ptr.suspended_epoch != store.epoch) {
        return error.ValidationError;
    }
    store.suspended_interpreter = null;

    const traps = @import("../traps.zig");
    traps.initTraps();
    traps.is_in_interpreter = true;
    defer traps.is_in_interpreter = false;
    const prev_active_store = store_def.threadlocal_active_store;
    store_def.threadlocal_active_store = store;
    defer store_def.threadlocal_active_store = prev_active_store;

    const saved_instance: ?*Instance = if (interpreter_ptr.frame_stack.frames.items.len > 0)
        interpreter_ptr.frame_stack.frames.items[0].module_instance
    else
        null;

    if (saved_instance) |instance| {
        if (instance.mem_addrs.len > 0) {
            const mem = &store.mems.items[instance.mem_addrs[0]];
            traps.active_memory_base = @intFromPtr(mem.data.ptr);
            traps.active_memory_size = if (@sizeOf(usize) >= 8) 8 * 1024 * 1024 * 1024 else std.math.maxInt(usize);
        } else {
            traps.active_memory_base = 0;
            traps.active_memory_size = 0;
        }
    } else {
        traps.active_memory_base = 0;
        traps.active_memory_size = 0;
    }

    // Save/restore window over the protection keys of ALL store memories
    // (not just memory 0): access is granted for the resumed execute and
    // each key's previous state is restored after — never an absolute seal.
    var sandbox_window = store.openMemoryKeyWindow();
    defer {
        traps.active_memory_base = 0;
        traps.active_memory_size = 0;
        sandbox_window.close();
    }

    // Same save/restore as in invokeInner: the setjmp target installed
    // here belongs to this resume only.
    const saved_jmp_buf = traps.active_jmp_buf;
    defer traps.active_jmp_buf = saved_jmp_buf;

    traps.pending_trap_error = null;
    const setjmp_res = traps.zygosSetJmp(&traps.active_jmp_buf);
    var keep_interpreter = false;
    errdefer if (!keep_interpreter) {
        while (interpreter_ptr.frame_stack.frames.items.len > 0) {
            interpreter_ptr.allocator.free(interpreter_ptr.frame_stack.frames.pop().?.locals);
        }
        interpreter_ptr.deinit();
        interpreter_ptr.allocator.destroy(interpreter_ptr);
    };

    const run_res = blk: {
        const res = if (setjmp_res == 0)
            interpreter_ptr.resumeExecution()
        else
            mapSetjmpTrapError(setjmp_res);

        if (res == error.Suspended or res == error.EpochDeadlineExceeded) {
            setSuspendedInterpreter(store, interpreter_ptr);
            keep_interpreter = true;
            break :blk res;
        }

        if (res) |_| {} else |err| {
            if (saved_instance) |inst| {
                emitDwarfStackDumpOnTrap(interpreter_ptr.allocator, interpreter_ptr, inst.module, err);
            }
        }

        interpreter_ptr.cleanLocalAllocations(interpreter_ptr.frame_stack.frames.items.len);
        while (interpreter_ptr.frame_stack.frames.items.len > 0) {
            interpreter_ptr.allocator.free(interpreter_ptr.frame_stack.frames.pop().?.locals);
        }
        break :blk res;
    };

    if (run_res == error.Suspended) return error.Suspended;
    if (run_res == error.EpochDeadlineExceeded) return error.EpochDeadlineExceeded;
    run_res catch |err| {
        return @errorCast(err);
    };

    const results = try interpreter_ptr.allocator.alloc(Value, interpreter_ptr.suspended_results_len);
    errdefer interpreter_ptr.allocator.free(results);
    var i: usize = interpreter_ptr.suspended_results_len;
    while (i > 0) {
        i -= 1;
        const val = try interpreter_ptr.popValue();
        results[i] = val;
    }

    interpreter_ptr.deinit();
    interpreter_ptr.allocator.destroy(interpreter_ptr);
    return results;
}

pub fn resumeExecution(store: *Store) WasmError![]Value {
    last_trap_stack_dump_len = 0;
    const results = resumeExecutionInner(store) catch |err| {
        if (store.telemetry) |tel| {
            switch (err) {
                error.DivisionByZero, error.MemoryOutOfBounds, error.TableOutOfBounds, error.UnreachableInstruction, error.UninitializedElement, error.IndirectCallTypeMismatch, error.StackOverflow, error.CallStackOverflow, error.NullPointerDereference => {
                    tel.logTrapStructured(0, 0, @errorName(err));
                },
                else => {},
            }
        }
        if (@atomicLoad(usize, &store.call_stack_depth, .seq_cst) == 0 and isGuestTrapError(err)) {
            cleanupWasiOnTrap(store);
        }
        return err;
    };
    return results;
}

pub const instantiate = @import("instantiate.zig").instantiate;
pub const instantiateUnchecked = @import("instantiate.zig").instantiateUnchecked;

const mapSetjmpTrapError = @import("trap_map.zig").mapSetjmpTrapError;
