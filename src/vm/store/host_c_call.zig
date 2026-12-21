//! host_c_call.zig - Correct generic call route for plain C host functions.
//!
//! A host function registered with a raw C pointer (`c_func`) and neither
//! the w3c nor the FFI flag follows the plain C convention: the wasm
//! signature IS the C signature. invokeInner used to call such functions
//! through the FFI branch (the `zygos_host_fn` store/args/results
//! convention), which silently produced wrong results for every signature
//! outside the JIT hand switch's subclass: the function received pointer
//! truncations instead of its arguments and the caller got a pre-filled
//! default result. This module is the correct generic route:
//! signatures of the supported class are marshalled into the
//! native-ABI descriptor consumed by the existing assembly stub
//! (zygosAotInvokeNativeAbi, src/vm/traps_x86_64.S and
//! src/vm/traps_aarch64.S), and anything outside the class is
//! refused with error.UnsupportedHostSignature instead of being
//! called with the wrong convention.
//!
//! The supported class is the scalar class (i32/i64/f32/f64) plus
//! the two handle reference types, funcref and externref, as
//! parameters and as the single result — the same class the 346d
//! trampolines serve, so the compiled funnel and this generic route
//! accept exactly the same signatures. A reference travels as one
//! raw word, the canonical convention of value_conv.zig: a funcref
//! is its store address (>= 0) with -1 for null, an externref is
//! its id with -1 for null; address/id 0 is valid in both classes.
//! The C side of the contract: the host function declares each
//! reference parameter and result as an opaque integer handle of
//! pointer width (e.g. int64_t). It may store the handle, compare
//! it (including against -1 for null) and pass it back to the
//! engine; it must never dereference it — the word is an
//! engine-side address/id, not a pointer into host memory. Heap
//! references (anyref and family) stay refused: their raw word is
//! a GC heap pointer, which in host hands would be an untracked
//! root and a forgery channel.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");

const FuncType = types.FuncType;
const Value = types.Value;
const WasmError = errors.WasmError;

// Layout-identical twin of NativeCallArgs in src/aot/instance.zig: both
// describe the same descriptor consumed by zygosAotInvokeNativeAbi, and
// the comptime assertions below pin the offsets the assembly relies on.
const NativeCallArgs = extern struct {
    func_ptr: *const anyopaque,
    gp: [8]u64 = @splat(0),
    fp: [8]u64 = @splat(0),
    stack_ptr: ?[*]const u64 = null,
    stack_count: usize = 0,
    out_rax: u64 = 0,
    out_xmm0: u64 = 0,

    comptime {
        if (@offsetOf(NativeCallArgs, "func_ptr") != 0) @compileError("func_ptr offset");
        if (@offsetOf(NativeCallArgs, "gp") != 8) @compileError("gp offset");
        if (@offsetOf(NativeCallArgs, "fp") != 72) @compileError("fp offset");
        if (@offsetOf(NativeCallArgs, "stack_ptr") != 136) @compileError("stack_ptr offset");
        if (@offsetOf(NativeCallArgs, "stack_count") != 144) @compileError("stack_count offset");
        if (@offsetOf(NativeCallArgs, "out_rax") != 152) @compileError("out_rax offset");
        if (@offsetOf(NativeCallArgs, "out_xmm0") != 160) @compileError("out_xmm0 offset");
    }
};

extern fn zygosAotInvokeNativeAbi(call_args: *NativeCallArgs) callconv(.c) void;

fn invokeNativeAbi(call_args: *NativeCallArgs) void {
    if (comptime builtin.cpu.arch != .x86_64) return;
    zygosAotInvokeNativeAbi(call_args);
}

fn isScalarType(t: types.ValType) bool {
    return switch (t) {
        .i32, .i64, .f32, .f64 => true,
        else => false,
    };
}

/// The class this route serves: scalars plus the two handle
/// reference types (see the module header for the contract).
fn isSupportedType(t: types.ValType) bool {
    return isScalarType(t) or t == .funcref or t == .externref;
}

fn valueBits(val: Value) u64 {
    return switch (val) {
        .i32 => |v| @as(u64, @as(u32, @bitCast(v))),
        .i64 => |v| @bitCast(v),
        .f32 => |v| @as(u64, @as(u32, @bitCast(v))),
        .f64 => |v| @bitCast(v),
        // The raw-word convention of value_conv.zig, mirrored here
        // so this module does not depend on the JIT dispatcher:
        // the address/id itself, -1 (all ones) for null.
        .funcref => |f| if (f) |addr| @as(u64, addr) else @bitCast(@as(i64, -1)),
        .externref => |e| if (e) |id| @as(u64, id) else @bitCast(@as(i64, -1)),
        else => unreachable,
    };
}

/// Calls a plain C host function (raw `c_func`, neither w3c nor FFI) with
/// its real C signature and writes the converted result into `results`.
///
/// The supported class is: any number of parameters of the scalar
/// or handle-reference types (i32/i64/f32/f64/funcref/externref) and
/// zero or one result of the same set, on x86_64. The descriptor
/// stub also exists for AAPCS64, but this route's marshalling below
/// is the SysV register layout (six integer registers), so the
/// route stays x86_64-only until an AAPCS64 marshalling joins it.
/// Every other case (a v128 or heap-reference parameter, a result
/// outside the set, more than one result, or a non-x86_64 target)
/// returns error.UnsupportedHostSignature and the function is NOT
/// called: a named refusal instead of a wrong-convention call with
/// a silently wrong result.
pub fn callPlainCFunc(
    allocator: std.mem.Allocator,
    cf: *const anyopaque,
    func_type: FuncType,
    args: []const Value,
    results: []Value,
) WasmError!void {
    for (func_type.params) |pt| {
        if (!isSupportedType(pt)) return error.UnsupportedHostSignature;
    }
    if (func_type.results.len > 1) return error.UnsupportedHostSignature;
    if (func_type.results.len == 1 and !isSupportedType(func_type.results[0])) {
        return error.UnsupportedHostSignature;
    }
    if (comptime builtin.cpu.arch != .x86_64) return error.UnsupportedHostSignature;

    var stack_buf: std.ArrayList(u64) = .empty;
    defer stack_buf.deinit(allocator);

    var call_args = NativeCallArgs{ .func_ptr = cf };
    if (comptime builtin.os.tag == .windows) {
        // Win64: one register position per parameter — position i reads
        // gp[i] for an integer-class parameter and fp[i] for a
        // float-class one; positions past the fourth spill to the stack
        // in parameter order.
        for (args, func_type.params, 0..) |arg, pt, i| {
            const bits = valueBits(arg);
            if (i < 4) {
                if (pt == .f32 or pt == .f64) {
                    call_args.fp[i] = bits;
                } else {
                    call_args.gp[i] = bits;
                }
            } else {
                try stack_buf.append(allocator, bits);
            }
        }
    } else {
        // SysV: integer and float parameters consume independent
        // register counters (6 GP, 8 FP); overflow goes to the stack in
        // parameter order.
        var gp_idx: usize = 0;
        var fp_idx: usize = 0;
        for (args, func_type.params) |arg, pt| {
            const bits = valueBits(arg);
            if (pt == .f32 or pt == .f64) {
                if (fp_idx < 8) {
                    call_args.fp[fp_idx] = bits;
                    fp_idx += 1;
                } else {
                    try stack_buf.append(allocator, bits);
                }
            } else if (gp_idx < 6) {
                call_args.gp[gp_idx] = bits;
                gp_idx += 1;
            } else {
                try stack_buf.append(allocator, bits);
            }
        }
    }
    if (stack_buf.items.len > 0) {
        call_args.stack_ptr = stack_buf.items.ptr;
        call_args.stack_count = stack_buf.items.len;
    }

    invokeNativeAbi(&call_args);

    if (func_type.results.len == 1) {
        const rt = func_type.results[0];
        const raw_result: i64 = @bitCast(call_args.out_rax);
        const val: Value = switch (rt) {
            .i32 => .{ .i32 = @bitCast(@as(u32, @truncate(call_args.out_rax))) },
            .i64 => .{ .i64 = @bitCast(call_args.out_rax) },
            .f32 => .{ .f32 = @bitCast(@as(u32, @truncate(call_args.out_xmm0))) },
            .f64 => .{ .f64 = @bitCast(call_args.out_xmm0) },
            // The inverse of the parameter arms, mirroring
            // i64ToValue: -1 is null, anything else is the
            // address/id itself.
            .funcref => .{ .funcref = if (raw_result == -1) null else @truncate(@as(u64, @bitCast(raw_result))) },
            .externref => .{ .externref = if (raw_result == -1) null else @truncate(@as(u64, @bitCast(raw_result))) },
            else => unreachable,
        };
        if (!val.getType().isSubtypeOf(rt)) return error.TypeMismatch;
        results[0] = val;
    }
}
