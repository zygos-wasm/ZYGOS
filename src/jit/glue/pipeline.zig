const std = @import("std");
const types = @import("../../types.zig");
const module_pkg = @import("../../module.zig");
const jit = @import("../../jit_impl.zig");
const call_bridge = @import("../dispatcher/call_bridge.zig");
const gc_sp = @import("../gc_statepoints.zig");

const FuncType = types.FuncType;
const Module = module_pkg.Module;
const FuncBody = module_pkg.FuncBody;
const ArrayList = jit.ArrayList;
const DeoptMetadata = jit.DeoptMetadata;
const JitDispatcher = jit.JitDispatcher;

pub const CallPatch = call_bridge.CallPatch;
pub const JitTier = call_bridge.JitTier;

pub const CompiledFunctionResult = struct {
    code: []const u8,
    deopt_metadata: ArrayList(DeoptMetadata),
    call_patches: ArrayList(CallPatch),
};

pub fn compileFunctionJit(
    allocator: std.mem.Allocator,
    func_type: FuncType,
    code: FuncBody,
    imported_funcs: u32,
    tier: JitTier,
    is_mem64: bool,
) !CompiledFunctionResult {
    const res = try call_bridge.compileFunctionJit(allocator, func_type, code, imported_funcs, tier, is_mem64, null, false);
    if (res.exception_table.len > 0) {
        allocator.free(res.exception_table);
    }
    if (res.gc_statepoints.len > 0) {
        gc_sp.freeSites(allocator, res.gc_statepoints);
    }
    if (res.gc_root_locations.len > 0) {
        allocator.free(res.gc_root_locations);
    }
    return .{
        .code = res.code,
        .deopt_metadata = res.deopt_metadata,
        .call_patches = res.call_patches,
    };
}

pub fn compileModuleJit(allocator: std.mem.Allocator, mod: *const Module) !*JitDispatcher {
    return call_bridge.compileModuleJit(allocator, mod, false);
}
