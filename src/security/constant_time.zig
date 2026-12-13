const std = @import("std");

/// Prevents the compiler from optimizing away constant-time masks into conditional branches.
inline fn ctBarrierU64(v: u64) u64 {
    var x = v;
    asm volatile (""
        : [x] "+r" (x),
    );
    return x;
}

/// Returns all-1s mask (`0xFFFFFFFFFFFFFFFF`) if `cond == 1`, else `0`.
pub inline fn ctMaskU64(cond: u1) u64 {
    const c = ctBarrierU64(@as(u64, cond));
    return 0 -% c;
}

/// Constant-time conditional select: returns `a` if `cond == 1`, else `b`.
pub inline fn ctSelectU64(cond: u1, a: u64, b: u64) u64 {
    const mask = ctMaskU64(cond);
    return (a & mask) | (b & ~mask);
}

/// Constant-time equality comparison: returns `1` if `a == b`, else `0`.
pub inline fn ctEqU64(a: u64, b: u64) u1 {
    const diff = ctBarrierU64(a ^ b);
    const nz = (diff | (0 -% diff)) >> 63;
    return @truncate(1 ^ nz);
}

/// Constant-time unsigned less-than comparison (`a < b`): returns `1` if `a < b`, else `0`.
pub inline fn ctLtU64(a: u64, b: u64) u1 {
    const xor = a ^ b;
    const diff = a -% b;
    const borrow = (a ^ ((a ^ b) | (diff ^ b))) >> 63;
    _ = xor;
    return @truncate(borrow);
}

/// Constant-time slice equality comparison over the full buffer length.
pub fn ctMemEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var acc: u8 = 0;
    for (a, b) |ba, bb| {
        acc |= ba ^ bb;
    }
    return ctEqU64(acc, 0) == 1;
}

/// Constant-time conditional copy into `dst` from `src`.
pub fn ctCopyIf(cond: u1, dst: []u8, src: []const u8) void {
    std.debug.assert(dst.len == src.len);
    const mask: u8 = @truncate(ctMaskU64(cond));
    for (dst, src) |*d, s| {
        d.* = (s & mask) | (d.* & ~mask);
    }
}

/// Constant-time table lookup preventing cache-timing side channels.
pub fn ctTableLookup(table: []const u8, secret_idx: usize) u8 {
    var result: u8 = 0;
    for (table, 0..) |entry, i| {
        const is_match = ctEqU64(@intCast(i), @intCast(secret_idx));
        const mask: u8 = @truncate(ctMaskU64(is_match));
        result |= entry & mask;
    }
    return result;
}

/// Constant-time 64-bit unsigned restoring division (fixed 64 iterations, no hardware DIV instruction).
pub fn ctDivModU64(dividend: u64, divisor: u64) struct { q: u64, r: u64 } {
    if (divisor == 0) return .{ .q = 0, .r = 0 };
    var q: u64 = 0;
    var r: u64 = 0;
    var i: usize = 64;
    while (i > 0) {
        i -= 1;
        r = (r << 1) | ((dividend >> @intCast(i)) & 1);
        const ge = 1 ^ ctLtU64(r, divisor);
        const mask = ctMaskU64(ge);
        r = (r -% (divisor & mask));
        q |= (@as(u64, ge) << @intCast(i));
    }
    return .{ .q = q, .r = r };
}
