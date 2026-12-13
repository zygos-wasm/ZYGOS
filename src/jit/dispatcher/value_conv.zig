//! Raw-word <-> Value conversions for the JIT dispatcher bridges.
//!
//! Extracted verbatim from dispatcher/safepoints.zig, which sat at
//! the 800-line cap: the pair is re-exported by safepoints.zig so
//! every existing call site keeps resolving through the same names.
//!
//! This pair is the canonical raw convention for references on the
//! dispatcher bridges (compiled caller <-> interpreted callee, the
//! dispatcher fallback entry, and the deopt result):
//!   funcref:   the store address (>= 0); -1 is null. Address 0 is
//!              a valid funcref (the first defined function).
//!   externref: the id itself; -1 is null. Id 0 is a valid
//!              externref -- ids are pointer-derived or come from
//!              anyref.extern (an i31ref 0 becomes externref 0), and
//!              no allocator reserves 0 -- so 0 cannot be the null
//!              sentinel for this class.
//!   heap refs: the object pointer; 0 is null, as on every other
//!              heap boundary.

const types = @import("../../types.zig");

const ValType = types.ValType;
const Value = types.Value;

pub fn i64ToValue(val: i64, val_type: ValType) Value {
    return switch (val_type) {
        .i32 => Value{ .i32 = @truncate(val) },
        .i64 => Value{ .i64 = val },
        .f32 => Value{ .f32 = @bitCast(@as(u32, @truncate(@as(u64, @bitCast(val))))) },
        .f64 => Value{ .f64 = @bitCast(val) },
        .v128 => Value{ .v128 = @as(u128, @as(u64, @bitCast(val))) },
        .funcref => Value{ .funcref = if (val == -1) null else @truncate(@as(u64, @bitCast(val))) },
        .externref => Value{ .externref = if (val == -1) null else @truncate(@as(u64, @bitCast(val))) },
        .anyref => Value{ .anyref = if (val == -1 or val == 0) null else @ptrFromInt(@as(usize, @bitCast(val))) },
        .eqref => Value{ .eqref = if (val == -1 or val == 0) null else @ptrFromInt(@as(usize, @bitCast(val))) },
        .i31ref => Value{ .i31ref = @truncate(@as(u32, @bitCast(@as(i32, @truncate(val))))) },
        .structref => Value{ .structref = if (val == -1 or val == 0) null else @ptrFromInt(@as(usize, @bitCast(val))) },
        .arrayref => Value{ .arrayref = if (val == -1 or val == 0) null else @ptrFromInt(@as(usize, @bitCast(val))) },
        .contref => Value{ .contref = if (val == -1 or val == 0) null else @ptrFromInt(@as(usize, @bitCast(val))) },
    };
}

pub fn valueToI64(val: Value) i64 {
    return switch (val) {
        .i32 => |v| @as(i64, v),
        .i64 => |v| v,
        .f32 => |v| @as(i64, @bitCast(@as(u64, @as(u32, @bitCast(v))))),
        .f64 => |v| @bitCast(v),
        // A v128 does not fit in one raw word and path selection
        // keeps v128 values off these bridges, so this arm is
        // unreachable by construction: an explicit placeholder,
        // not a silent catch-all.
        .v128 => 0,
        .funcref => |f| if (f) |addr| @as(i64, addr) else -1,
        .externref => |e| if (e) |id| @as(i64, id) else -1,
        .anyref => |p| if (p) |ptr| @as(i64, @bitCast(@intFromPtr(ptr))) else 0,
        .eqref => |p| if (p) |ptr| @as(i64, @bitCast(@intFromPtr(ptr))) else 0,
        .i31ref => |v| @as(i64, v),
        .structref => |p| if (p) |ptr| @as(i64, @bitCast(@intFromPtr(ptr))) else 0,
        .arrayref => |p| if (p) |ptr| @as(i64, @bitCast(@intFromPtr(ptr))) else 0,
        .contref => |p| if (p) |ptr| @as(i64, @bitCast(@intFromPtr(ptr))) else 0,
    };
}
