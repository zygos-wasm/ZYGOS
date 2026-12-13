const std = @import("std");
const vm = @import("../../vm.zig");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const p1_types = @import("types.zig");
const Value = types.Value;
const Store = vm.Store;
const WasmError = errors.WasmError;
const WasiContext = p1_types.WasiContext;

pub fn wasi_proc_exit(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    _ = allocator;
    _ = results;
    const exit_code = @as(u32, @bitCast(args[0].i32));
    if (store.wasi_ctx) |ctx_ptr| {
        const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));
        ctx.exit_code = exit_code;
    }
    if (p1_types.resolveHostBackend(userdata, store)) |backend| {
        if (backend.proc_exit_fn) |exit_fn| {
            exit_fn(backend.opaque_ctx, exit_code);
        }
    }
    return error.UnreachableInstruction;
}
