const std = @import("std");
const module_pkg = @import("../../module.zig");
const errors = @import("../../errors.zig");
const vm = @import("../../vm.zig");
const invoke_mod = @import("../../vm/store/invoke.zig");
const prometheus = @import("../../metrics/prometheus.zig");

const Store = vm.Store;
const Module = module_pkg.Module;
const WasmError = errors.WasmError;

/// Performs uniform trap accounting, DWARF stack dump capture, and WASI resource cleanup for native JIT traps.
pub fn handleJitTrap(
    allocator: std.mem.Allocator,
    store: *Store,
    mod: ?*const Module,
    err: WasmError,
) WasmError {
    prometheus.global_metrics.wasm_traps_total.inc();
    _ = store.metrics.trap_count.fetchAdd(1, .monotonic);
    if (store.telemetry) |tel| {
        if (invoke_mod.isGuestTrapError(err)) {
            tel.logTrapStructured(0, 0, @errorName(err));
        }
    }
    if (mod) |m| {
        invoke_mod.emitDwarfStackDumpForStoreTrap(allocator, store, m, err);
    }
    if (@atomicLoad(usize, &store.call_stack_depth, .seq_cst) == 0 and invoke_mod.isGuestTrapError(err)) {
        invoke_mod.cleanupWasiOnTrap(store);
    }
    return err;
}

/// Maps a pending trap error left by generated code to the error
/// the dispatcher landing returns. The arms are the dispatcher's
/// own set (the invoke-side map in vm/store/trap_map.zig keeps its
/// separate, smaller set), plus one: an exception that crossed a
/// compiled frame with its object live keeps its name here too.
/// With no exception pending, this is exactly the mapping the
/// landing switch in invokeWithTraps had.
pub fn mapPendingTrapError(err: anyerror) WasmError {
    return switch (err) {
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
        error.UncaughtException => error.UncaughtException,
        else => error.MemoryOutOfBounds,
    };
}
