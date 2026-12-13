//! numeric_ops.zig — Arithmetic, logical, floating-point and comparison operations for the interpreter

const std = @import("std");
const types = @import("../../types.zig");
const vm = @import("../../vm.zig");

const Value = types.Value;
const safeDivS = vm.safeDivS;
const safeDivU = vm.safeDivU;
const safeRemS = vm.safeRemS;
const safeRemU = vm.safeRemU;
const wasmMin = vm.wasmMin;
const wasmMax = vm.wasmMax;
const wasmNearest = vm.wasmNearest;

pub const Relation = enum { eq, ne, lt_s, lt_u, gt_s, gt_u, le_s, le_u, ge_s, ge_u };
pub const FloatRelation = enum { eq, ne, lt, gt, le, ge };
pub const BinOp = enum { add, sub, mul, div_s, div_u, rem_s, rem_u, and_op, or_op, xor_op, shl, shr_s, shr_u, rotl, rotr };
pub const UnOp = enum { clz, ctz, popcnt };
pub const FloatBinOp = enum { add, sub, mul, div, min, max, copysign };
pub const FloatUnOp = enum { abs, neg, ceil, floor, trunc, nearest, sqrt };

pub fn compareI32(interp: anytype, rel: Relation) !void {
    const y = try interp.popValue();
    const x = try interp.popValue();
    if (x != .i32 or y != .i32) return error.TypeMismatch;
    const xv = x.i32;
    const yv = y.i32;
    const res: bool = switch (rel) {
        .eq => xv == yv,
        .ne => xv != yv,
        .lt_s => xv < yv,
        .lt_u => @as(u32, @bitCast(xv)) < @as(u32, @bitCast(yv)),
        .gt_s => xv > yv,
        .gt_u => @as(u32, @bitCast(xv)) > @as(u32, @bitCast(yv)),
        .le_s => xv <= yv,
        .le_u => @as(u32, @bitCast(xv)) <= @as(u32, @bitCast(yv)),
        .ge_s => xv >= yv,
        .ge_u => @as(u32, @bitCast(xv)) >= @as(u32, @bitCast(yv)),
    };
    try interp.pushValue(.{ .i32 = if (res) 1 else 0 });
}

pub fn compareI64(interp: anytype, rel: Relation) !void {
    const y = try interp.popValue();
    const x = try interp.popValue();
    if (x != .i64 or y != .i64) return error.TypeMismatch;
    const xv = x.i64;
    const yv = y.i64;
    const res: bool = switch (rel) {
        .eq => xv == yv,
        .ne => xv != yv,
        .lt_s => xv < yv,
        .lt_u => @as(u64, @bitCast(xv)) < @as(u64, @bitCast(yv)),
        .gt_s => xv > yv,
        .gt_u => @as(u64, @bitCast(xv)) > @as(u64, @bitCast(yv)),
        .le_s => xv <= yv,
        .le_u => @as(u64, @bitCast(xv)) <= @as(u64, @bitCast(yv)),
        .ge_s => xv >= yv,
        .ge_u => @as(u64, @bitCast(xv)) >= @as(u64, @bitCast(yv)),
    };
    try interp.pushValue(.{ .i32 = if (res) 1 else 0 });
}

pub fn compareF32(interp: anytype, rel: FloatRelation) !void {
    const y = try interp.popValue();
    const x = try interp.popValue();
    if (x != .f32 or y != .f32) return error.TypeMismatch;
    const xv = x.f32;
    const yv = y.f32;
    const res: bool = switch (rel) {
        .eq => xv == yv,
        .ne => xv != yv,
        .lt => xv < yv,
        .gt => xv > yv,
        .le => xv <= yv,
        .ge => xv >= yv,
    };
    try interp.pushValue(.{ .i32 = if (res) 1 else 0 });
}

pub fn compareF64(interp: anytype, rel: FloatRelation) !void {
    const y = try interp.popValue();
    const x = try interp.popValue();
    if (x != .f64 or y != .f64) return error.TypeMismatch;
    const xv = x.f64;
    const yv = y.f64;
    const res: bool = switch (rel) {
        .eq => xv == yv,
        .ne => xv != yv,
        .lt => xv < yv,
        .gt => xv > yv,
        .le => xv <= yv,
        .ge => xv >= yv,
    };
    try interp.pushValue(.{ .i32 = if (res) 1 else 0 });
}

pub fn binOpI32(interp: anytype, op: BinOp) !void {
    const y = try interp.popValue();
    const x = try interp.popValue();

    if (x != .i32 or y != .i32) return error.TypeMismatch;
    const xv = x.i32;
    const yv = y.i32;
    const ct = interp.store.constant_time;
    const res: i32 = switch (op) {
        .add => xv +% yv,
        .sub => xv -% yv,
        .mul => xv *% yv,
        .div_s => try safeDivS(i32, xv, yv, ct),
        .div_u => @bitCast(try safeDivU(u32, @bitCast(xv), @bitCast(yv), ct)),
        .rem_s => try safeRemS(i32, xv, yv, ct),
        .rem_u => @bitCast(try safeRemU(u32, @bitCast(xv), @bitCast(yv), ct)),
        .and_op => xv & yv,
        .or_op => xv | yv,
        .xor_op => xv ^ yv,
        .shl => @bitCast(@as(u32, @bitCast(xv)) << @intCast(@as(u5, @intCast(@as(u32, @bitCast(yv)) & 31)))),
        .shr_s => xv >> @intCast(@as(u5, @intCast(@as(u32, @bitCast(yv)) & 31))),
        .shr_u => @bitCast(@as(u32, @bitCast(xv)) >> @intCast(@as(u5, @intCast(@as(u32, @bitCast(yv)) & 31)))),
        .rotl => @bitCast(std.math.rotl(u32, @bitCast(xv), @as(u5, @intCast(@as(u32, @bitCast(yv)) & 31)))),
        .rotr => @bitCast(std.math.rotr(u32, @bitCast(xv), @as(u5, @intCast(@as(u32, @bitCast(yv)) & 31)))),
    };
    try interp.pushValue(.{ .i32 = res });
}

pub fn binOpI64(interp: anytype, op: BinOp) !void {
    const y = try interp.popValue();
    const x = try interp.popValue();
    if (x != .i64 or y != .i64) return error.TypeMismatch;
    const xv = x.i64;
    const yv = y.i64;
    const ct = interp.store.constant_time;
    const res: i64 = switch (op) {
        .add => xv +% yv,
        .sub => xv -% yv,
        .mul => xv *% yv,
        .div_s => try safeDivS(i64, xv, yv, ct),
        .div_u => @bitCast(try safeDivU(u64, @bitCast(xv), @bitCast(yv), ct)),
        .rem_s => try safeRemS(i64, xv, yv, ct),
        .rem_u => @bitCast(try safeRemU(u64, @bitCast(xv), @bitCast(yv), ct)),
        .and_op => xv & yv,
        .or_op => xv | yv,
        .xor_op => xv ^ yv,
        .shl => @bitCast(@as(u64, @bitCast(xv)) << @intCast(@as(u6, @intCast(@as(u64, @bitCast(yv)) & 63)))),
        .shr_s => xv >> @intCast(@as(u6, @intCast(@as(u64, @bitCast(yv)) & 63))),
        .shr_u => @bitCast(@as(u64, @bitCast(xv)) >> @intCast(@as(u6, @intCast(@as(u64, @bitCast(yv)) & 63)))),
        .rotl => @bitCast(std.math.rotl(u64, @bitCast(xv), @as(u6, @intCast(@as(u64, @bitCast(yv)) & 63)))),
        .rotr => @bitCast(std.math.rotr(u64, @bitCast(xv), @as(u6, @intCast(@as(u64, @bitCast(yv)) & 63)))),
    };
    try interp.pushValue(.{ .i64 = res });
}

pub fn unOpI32(interp: anytype, op: UnOp) !void {
    const x = try interp.popValue();
    if (x != .i32) return error.TypeMismatch;
    const xv = @as(u32, @bitCast(x.i32));
    const res: u32 = switch (op) {
        .clz => @clz(xv),
        .ctz => @ctz(xv),
        .popcnt => @popCount(xv),
    };
    try interp.pushValue(.{ .i32 = @bitCast(res) });
}

pub fn unOpI64(interp: anytype, op: UnOp) !void {
    const x = try interp.popValue();
    if (x != .i64) return error.TypeMismatch;
    const xv = @as(u64, @bitCast(x.i64));
    const res: u64 = switch (op) {
        .clz => @clz(xv),
        .ctz => @ctz(xv),
        .popcnt => @popCount(xv),
    };
    try interp.pushValue(.{ .i64 = @bitCast(res) });
}

pub fn canonizeF32(v: f32) f32 {
    if (std.math.isNan(v)) {
        return @bitCast(@as(u32, 0x7fc00000));
    }
    return v;
}

pub fn canonizeF64(v: f64) f64 {
    if (std.math.isNan(v)) {
        return @bitCast(@as(u64, 0x7ff8000000000000));
    }
    return v;
}

pub fn binOpF32(interp: anytype, op: FloatBinOp) !void {
    const y = try interp.popValue();
    const x = try interp.popValue();
    if (x != .f32 or y != .f32) return error.TypeMismatch;
    const xv = x.f32;
    const yv = y.f32;
    if (op == .copysign) {
        const xb: u32 = @bitCast(xv);
        const yb: u32 = @bitCast(yv);
        const bits: u32 = (xb & 0x7FFF_FFFF) | (yb & 0x8000_0000);
        try interp.pushValue(.{ .f32 = @bitCast(bits) });
        return;
    }
    const res: f32 = switch (op) {
        .add => xv + yv,
        .sub => xv - yv,
        .mul => xv * yv,
        .div => xv / yv,
        .min => wasmMin(f32, xv, yv),
        .max => wasmMax(f32, xv, yv),
        .copysign => unreachable,
    };
    try interp.pushValue(.{ .f32 = canonizeF32(res) });
}

pub fn binOpF64(interp: anytype, op: FloatBinOp) !void {
    const y = try interp.popValue();
    const x = try interp.popValue();
    if (x != .f64 or y != .f64) return error.TypeMismatch;
    const xv = x.f64;
    const yv = y.f64;
    if (op == .copysign) {
        const xb: u64 = @bitCast(xv);
        const yb: u64 = @bitCast(yv);
        const bits: u64 = (xb & 0x7FFF_FFFF_FFFF_FFFF) | (yb & 0x8000_0000_0000_0000);
        try interp.pushValue(.{ .f64 = @bitCast(bits) });
        return;
    }
    const res: f64 = switch (op) {
        .add => xv + yv,
        .sub => xv - yv,
        .mul => xv * yv,
        .div => xv / yv,
        .min => wasmMin(f64, xv, yv),
        .max => wasmMax(f64, xv, yv),
        .copysign => unreachable,
    };
    try interp.pushValue(.{ .f64 = canonizeF64(res) });
}

pub fn unOpF32(interp: anytype, op: FloatUnOp) !void {
    const x = try interp.popValue();
    if (x != .f32) return error.TypeMismatch;
    const xv = x.f32;
    if (op == .abs or op == .neg) {
        const xb: u32 = @bitCast(xv);
        const bits: u32 = if (op == .abs) (xb & 0x7FFF_FFFF) else (xb ^ 0x8000_0000);
        try interp.pushValue(.{ .f32 = @bitCast(bits) });
        return;
    }
    const res: f32 = switch (op) {
        .abs, .neg => unreachable,
        .ceil => @ceil(xv),
        .floor => @floor(xv),
        .trunc => @trunc(xv),
        .nearest => wasmNearest(f32, xv),
        .sqrt => @sqrt(xv),
    };
    try interp.pushValue(.{ .f32 = canonizeF32(res) });
}

pub fn unOpF64(interp: anytype, op: FloatUnOp) !void {
    const x = try interp.popValue();
    if (x != .f64) return error.TypeMismatch;
    const xv = x.f64;
    if (op == .abs or op == .neg) {
        const xb: u64 = @bitCast(xv);
        const bits: u64 = if (op == .abs) (xb & 0x7FFF_FFFF_FFFF_FFFF) else (xb ^ 0x8000_0000_0000_0000);
        try interp.pushValue(.{ .f64 = @bitCast(bits) });
        return;
    }
    const res: f64 = switch (op) {
        .abs, .neg => unreachable,
        .ceil => @ceil(xv),
        .floor => @floor(xv),
        .trunc => @trunc(xv),
        .nearest => wasmNearest(f64, xv),
        .sqrt => @sqrt(xv),
    };
    try interp.pushValue(.{ .f64 = canonizeF64(res) });
}
