const std = @import("std");
const builtin = @import("builtin");
const types = @import("../types.zig");
const module_pkg = @import("../module.zig");
const streaming = @import("zero_ir_streaming_jit.zig");

pub const ZeroIrStreamingJit = streaming.ZeroIrStreamingJit;
pub const matchLocalGetConstPair = streaming.matchLocalGetConstPair;
pub const LocalGetConstPair = streaming.LocalGetConstPair;
pub const FusedLocalConstOp = streaming.FusedLocalConstOp;

pub const StreamingBaselineCode = struct {
    code: []u8,
    matched_pairs: u32,
    fused_pairs: u32,
};

fn isEligibleLeafI32(func_type: types.FuncType, body: module_pkg.FuncBody) bool {
    if (comptime builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return false;
    if (body.locals.len != 0 or func_type.params.len > 2 or func_type.results.len != 1) return false;
    if (func_type.results[0] != .i32) return false;
    for (func_type.params) |p| {
        if (p != .i32) return false;
    }
    return body.code.len > 0;
}

/// Attempts Zero-IR streaming baseline compilation with sequential `matchLocalGetConstPair` fusion.
/// Returns `null` when the function uses constructs outside the pure i32 leaf streaming subset,
/// allowing the dispatcher to fall back to CFG-based baseline codegen.
pub fn tryCompileStreamingBaseline(
    allocator: std.mem.Allocator,
    func_type: types.FuncType,
    body: module_pkg.FuncBody,
) !?StreamingBaselineCode {
    if (!isEligibleLeafI32(func_type, body)) return null;
    var stream_jit = ZeroIrStreamingJit.init(allocator);
    defer stream_jit.deinit();

    stream_jit.compileForJitContext(@intCast(func_type.params.len), body.code) catch |err| switch (err) {
        error.UnsupportedOpcode, error.UnexpectedEOF => return null,
        else => return err,
    };

    const owned = try allocator.dupe(u8, stream_jit.code_buffer.items);
    return .{
        .code = owned,
        .matched_pairs = stream_jit.matched_local_const_pairs,
        .fused_pairs = stream_jit.fused_local_const_count,
    };
}
