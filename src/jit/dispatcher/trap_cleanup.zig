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
    if (store.call_stack_depth == 0 and invoke_mod.isGuestTrapError(err)) {
        invoke_mod.cleanupWasiOnTrap(store);
    }
    return err;
}
