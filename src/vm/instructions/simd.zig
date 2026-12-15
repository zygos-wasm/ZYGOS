//! simd.zig — WebAssembly SIMD memory, lane, comparison, bitwise, i8x16, and i16x8 instructions (0xFD)

const std = @import("std");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const decoder_mod = @import("../../decoder.zig");
const vm_module = @import("../../vm.zig");
const simd_ext = @import("simd_ext.zig");

const Value = types.Value;
const WasmError = errors.WasmError;
const Decoder = decoder_mod.Decoder;
const Interpreter = vm_module.Interpreter;

pub fn popV128(self: *Interpreter) WasmError!u128 {
    const val = try self.popValue();
    if (val != .v128) return error.TypeMismatch;
    return val.v128;
}

pub fn popI32(self: *Interpreter) WasmError!i32 {
    const val = try self.popValue();
    if (val != .i32) return error.TypeMismatch;
    return val.i32;
}

fn popI64(self: *Interpreter) WasmError!i64 {
    const val = try self.popValue();
    if (val != .i64) return error.TypeMismatch;
    return val.i64;
}

fn popF32(self: *Interpreter) WasmError!f32 {
    const val = try self.popValue();
    if (val != .f32) return error.TypeMismatch;
    return val.f32;
}

fn popF64(self: *Interpreter) WasmError!f64 {
    const val = try self.popValue();
    if (val != .f64) return error.TypeMismatch;
    return val.f64;
}

fn narrowI16ToI8(val: i16) i8 {
    return if (val > 127) 127 else if (val < -128) -128 else @intCast(val);
}

fn narrowI16ToU8(val: i16) u8 {
    return if (val > 255) 255 else if (val < 0) 0 else @intCast(val);
}

fn narrowI32ToI16(val: i32) i16 {
    return if (val > 32767) 32767 else if (val < -32768) -32768 else @intCast(val);
}

fn narrowI32ToU16(val: i32) u16 {
    return if (val > 65535) 65535 else if (val < 0) 0 else @intCast(val);
}

fn cmpVec(comptime T: type, comptime N: usize, comptime MaskT: type, a_val: u128, b_val: u128, op: u32) u128 {
    const a: [N]T = @bitCast(a_val);
    const b: [N]T = @bitCast(b_val);
    var r: [N]MaskT = undefined;
    const all_ones: MaskT = ~@as(MaskT, 0);
    for (0..N) |i| {
        const cond = switch (op) {
            0 => a[i] == b[i],
            1 => a[i] != b[i],
            2 => a[i] < b[i],
            3 => a[i] > b[i],
            4 => a[i] <= b[i],
            5 => a[i] >= b[i],
            else => unreachable,
        };
        r[i] = if (cond) all_ones else 0;
    }
    return @bitCast(r);
}

pub fn executeSimd(
    self: *Interpreter,
    byte: u8,
    dec: *Decoder,
) WasmError!bool {
    if (byte != 0xFD) return false;

    const sub_op = try dec.readVarUint(u32);
    switch (sub_op) {
        0 => { // v128.load
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(u128, access.mem, access.address);
            try self.pushValue(.{ .v128 = val });
        },
        1, 2 => { // v128.load8x8_s, v128.load8x8_u
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const raw = try self.readMemory(u64, access.mem, access.address);
            const bytes: [8]u8 = @bitCast(raw);
            var res: [8]u16 = undefined;
            for (0..8) |i| {
                res[i] = if (sub_op == 1) @bitCast(@as(i16, @as(i8, @bitCast(bytes[i])))) else @as(u16, bytes[i]);
            }
            try self.pushValue(.{ .v128 = @bitCast(res) });
        },
        3, 4 => { // v128.load16x4_s, v128.load16x4_u
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const raw = try self.readMemory(u64, access.mem, access.address);
            const words: [4]u16 = @bitCast(raw);
            var res: [4]u32 = undefined;
            for (0..4) |i| {
                res[i] = if (sub_op == 3) @bitCast(@as(i32, @as(i16, @bitCast(words[i])))) else @as(u32, words[i]);
            }
            try self.pushValue(.{ .v128 = @bitCast(res) });
        },
        5, 6 => { // v128.load32x2_s, v128.load32x2_u
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const raw = try self.readMemory(u64, access.mem, access.address);
            const dwords: [2]u32 = @bitCast(raw);
            var res: [2]u64 = undefined;
            for (0..2) |i| {
                res[i] = if (sub_op == 5) @bitCast(@as(i64, @as(i32, @bitCast(dwords[i])))) else @as(u64, dwords[i]);
            }
            try self.pushValue(.{ .v128 = @bitCast(res) });
        },
        7 => { // v128.load8_splat
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(u8, access.mem, access.address);
            const v: @Vector(16, u8) = @splat(val);
            try self.pushValue(.{ .v128 = @bitCast(v) });
        },
        8 => { // v128.load16_splat
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(u16, access.mem, access.address);
            const v: @Vector(8, u16) = @splat(val);
            try self.pushValue(.{ .v128 = @bitCast(v) });
        },
        9 => { // v128.load32_splat
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(u32, access.mem, access.address);
            const v: @Vector(4, u32) = @splat(val);
            try self.pushValue(.{ .v128 = @bitCast(v) });
        },
        10 => { // v128.load64_splat
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(u64, access.mem, access.address);
            const v: @Vector(2, u64) = @splat(val);
            try self.pushValue(.{ .v128 = @bitCast(v) });
        },
        11 => { // v128.store
            const val = try popV128(self);
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            try self.writeMemory(u128, access.mem, access.address, val);
        },
        12 => { // v128.const
            if (16 > dec.data.len - dec.pos) return error.UnexpectedEOF;
            const bytes = dec.data[dec.pos .. dec.pos + 16];
            dec.pos += 16;
            const val = std.mem.readInt(u128, bytes[0..16], .little);
            try self.pushValue(.{ .v128 = val });
        },
        13 => { // i8x16.shuffle
            if (16 > dec.data.len - dec.pos) return error.UnexpectedEOF;
            const lanes = dec.data[dec.pos .. dec.pos + 16];
            dec.pos += 16;
            const y = try popV128(self);
            const x = try popV128(self);
            const vx: [16]u8 = @bitCast(x);
            const vy: [16]u8 = @bitCast(y);
            var res: [16]u8 = undefined;
            for (0..16) |i| {
                const lane = lanes[i];
                if (lane < 16) {
                    res[i] = vx[lane];
                } else if (lane < 32) {
                    res[i] = vy[lane - 16];
                } else {
                    return error.ValidationError;
                }
            }
            try self.pushValue(.{ .v128 = @bitCast(res) });
        },
        14 => { // i8x16.swizzle
            const s = try popV128(self);
            const x = try popV128(self);
            const vx: [16]u8 = @bitCast(x);
            const vs: [16]u8 = @bitCast(s);
            var res: [16]u8 = undefined;
            for (0..16) |i| {
                const idx = vs[i];
                res[i] = if (idx < 16) vx[idx] else 0;
            }
            try self.pushValue(.{ .v128 = @bitCast(res) });
        },
        15 => { // i8x16.splat
            const x: u8 = @truncate(@as(u32, @bitCast(try popI32(self))));
            const v: @Vector(16, u8) = @splat(x);
            try self.pushValue(.{ .v128 = @bitCast(v) });
        },
        16 => { // i16x8.splat
            const x: u16 = @truncate(@as(u32, @bitCast(try popI32(self))));
            const v: @Vector(8, u16) = @splat(x);
            try self.pushValue(.{ .v128 = @bitCast(v) });
        },
        17 => { // i32x4.splat
            const x: u32 = @bitCast(try popI32(self));
            const v: @Vector(4, u32) = @splat(x);
            try self.pushValue(.{ .v128 = @bitCast(v) });
        },
        18 => { // i64x2.splat
            const x: u64 = @bitCast(try popI64(self));
            const v: @Vector(2, u64) = @splat(x);
            try self.pushValue(.{ .v128 = @bitCast(v) });
        },
        19 => { // f32x4.splat
            const x: u32 = @bitCast(try popF32(self));
            const v: @Vector(4, u32) = @splat(x);
            try self.pushValue(.{ .v128 = @bitCast(v) });
        },
        20 => { // f64x2.splat
            const x: u64 = @bitCast(try popF64(self));
            const v: @Vector(2, u64) = @splat(x);
            try self.pushValue(.{ .v128 = @bitCast(v) });
        },
        21, 22 => { // i8x16.extract_lane_s, i8x16.extract_lane_u
            const lane = try dec.readByte();
            if (lane >= 16) return error.ValidationError;
            const v = try popV128(self);
            const lanes: [16]u8 = @bitCast(v);
            const res: i32 = if (sub_op == 21) @as(i32, @as(i8, @bitCast(lanes[lane]))) else @as(i32, lanes[lane]);
            try self.pushValue(.{ .i32 = res });
        },
        23 => { // i8x16.replace_lane
            const lane = try dec.readByte();
            if (lane >= 16) return error.ValidationError;
            const val: u8 = @truncate(@as(u32, @bitCast(try popI32(self))));
            var lanes: [16]u8 = @bitCast(try popV128(self));
            lanes[lane] = val;
            try self.pushValue(.{ .v128 = @bitCast(lanes) });
        },
        24, 25 => { // i16x8.extract_lane_s, i16x8.extract_lane_u
            const lane = try dec.readByte();
            if (lane >= 8) return error.ValidationError;
            const v = try popV128(self);
            const lanes: [8]u16 = @bitCast(v);
            const res: i32 = if (sub_op == 24) @as(i32, @as(i16, @bitCast(lanes[lane]))) else @as(i32, lanes[lane]);
            try self.pushValue(.{ .i32 = res });
        },
        26 => { // i16x8.replace_lane
            const lane = try dec.readByte();
            if (lane >= 8) return error.ValidationError;
            const val: u16 = @truncate(@as(u32, @bitCast(try popI32(self))));
            var lanes: [8]u16 = @bitCast(try popV128(self));
            lanes[lane] = val;
            try self.pushValue(.{ .v128 = @bitCast(lanes) });
        },
        27 => { // i32x4.extract_lane
            const lane = try dec.readByte();
            if (lane >= 4) return error.ValidationError;
            const v = try popV128(self);
            const lanes: [4]i32 = @bitCast(v);
            try self.pushValue(.{ .i32 = lanes[lane] });
        },
        28 => { // i32x4.replace_lane
            const lane = try dec.readByte();
            if (lane >= 4) return error.ValidationError;
            const val = try popI32(self);
            var lanes: [4]i32 = @bitCast(try popV128(self));
            lanes[lane] = val;
            try self.pushValue(.{ .v128 = @bitCast(lanes) });
        },
        29 => { // i64x2.extract_lane
            const lane = try dec.readByte();
            if (lane >= 2) return error.ValidationError;
            const v = try popV128(self);
            const lanes: [2]i64 = @bitCast(v);
            try self.pushValue(.{ .i64 = lanes[lane] });
        },
        30 => { // i64x2.replace_lane
            const lane = try dec.readByte();
            if (lane >= 2) return error.ValidationError;
            const val = try popI64(self);
            var lanes: [2]i64 = @bitCast(try popV128(self));
            lanes[lane] = val;
            try self.pushValue(.{ .v128 = @bitCast(lanes) });
        },
        31 => { // f32x4.extract_lane
            const lane = try dec.readByte();
            if (lane >= 4) return error.ValidationError;
            const v = try popV128(self);
            const lanes: [4]f32 = @bitCast(v);
            try self.pushValue(.{ .f32 = lanes[lane] });
        },
        32 => { // f32x4.replace_lane
            const lane = try dec.readByte();
            if (lane >= 4) return error.ValidationError;
            const val: u32 = @bitCast(try popF32(self));
            var lanes: [4]u32 = @bitCast(try popV128(self));
            lanes[lane] = val;
            try self.pushValue(.{ .v128 = @bitCast(lanes) });
        },
        33 => { // f64x2.extract_lane
            const lane = try dec.readByte();
            if (lane >= 2) return error.ValidationError;
            const v = try popV128(self);
            const lanes: [2]f64 = @bitCast(v);
            try self.pushValue(.{ .f64 = lanes[lane] });
        },
        34 => { // f64x2.replace_lane
            const lane = try dec.readByte();
            if (lane >= 2) return error.ValidationError;
            const val: u64 = @bitCast(try popF64(self));
            var lanes: [2]u64 = @bitCast(try popV128(self));
            lanes[lane] = val;
            try self.pushValue(.{ .v128 = @bitCast(lanes) });
        },
        35...44 => { // i8x16 comparisons
            const b = try popV128(self);
            const a = try popV128(self);
            const res = switch (sub_op) {
                35 => cmpVec(u8, 16, u8, a, b, 0),
                36 => cmpVec(u8, 16, u8, a, b, 1),
                37 => cmpVec(i8, 16, u8, a, b, 2),
                38 => cmpVec(u8, 16, u8, a, b, 2),
                39 => cmpVec(i8, 16, u8, a, b, 3),
                40 => cmpVec(u8, 16, u8, a, b, 3),
                41 => cmpVec(i8, 16, u8, a, b, 4),
                42 => cmpVec(u8, 16, u8, a, b, 4),
                43 => cmpVec(i8, 16, u8, a, b, 5),
                44 => cmpVec(u8, 16, u8, a, b, 5),
                else => unreachable,
            };
            try self.pushValue(.{ .v128 = res });
        },
        45...54 => { // i16x8 comparisons
            const b = try popV128(self);
            const a = try popV128(self);
            const res = switch (sub_op) {
                45 => cmpVec(u16, 8, u16, a, b, 0),
                46 => cmpVec(u16, 8, u16, a, b, 1),
                47 => cmpVec(i16, 8, u16, a, b, 2),
                48 => cmpVec(u16, 8, u16, a, b, 2),
                49 => cmpVec(i16, 8, u16, a, b, 3),
                50 => cmpVec(u16, 8, u16, a, b, 3),
                51 => cmpVec(i16, 8, u16, a, b, 4),
                52 => cmpVec(u16, 8, u16, a, b, 4),
                53 => cmpVec(i16, 8, u16, a, b, 5),
                54 => cmpVec(u16, 8, u16, a, b, 5),
                else => unreachable,
            };
            try self.pushValue(.{ .v128 = res });
        },
        55...64 => { // i32x4 comparisons
            const b = try popV128(self);
            const a = try popV128(self);
            const res = switch (sub_op) {
                55 => cmpVec(u32, 4, u32, a, b, 0),
                56 => cmpVec(u32, 4, u32, a, b, 1),
                57 => cmpVec(i32, 4, u32, a, b, 2),
                58 => cmpVec(u32, 4, u32, a, b, 2),
                59 => cmpVec(i32, 4, u32, a, b, 3),
                60 => cmpVec(u32, 4, u32, a, b, 3),
                61 => cmpVec(i32, 4, u32, a, b, 4),
                62 => cmpVec(u32, 4, u32, a, b, 4),
                63 => cmpVec(i32, 4, u32, a, b, 5),
                64 => cmpVec(u32, 4, u32, a, b, 5),
                else => unreachable,
            };
            try self.pushValue(.{ .v128 = res });
        },
        65...70 => { // f32x4 comparisons
            const b = try popV128(self);
            const a = try popV128(self);
            try self.pushValue(.{ .v128 = cmpVec(f32, 4, u32, a, b, sub_op - 65) });
        },
        71...76 => { // f64x2 comparisons
            const b = try popV128(self);
            const a = try popV128(self);
            try self.pushValue(.{ .v128 = cmpVec(f64, 2, u64, a, b, sub_op - 71) });
        },
        77 => { // v128.not
            const x = try popV128(self);
            try self.pushValue(.{ .v128 = ~x });
        },
        78 => { // v128.and
            const y = try popV128(self);
            const x = try popV128(self);
            try self.pushValue(.{ .v128 = x & y });
        },
        79 => { // v128.andnot
            const y = try popV128(self);
            const x = try popV128(self);
            try self.pushValue(.{ .v128 = x & ~y });
        },
        80 => { // v128.or
            const y = try popV128(self);
            const x = try popV128(self);
            try self.pushValue(.{ .v128 = x | y });
        },
        81 => { // v128.xor
            const y = try popV128(self);
            const x = try popV128(self);
            try self.pushValue(.{ .v128 = x ^ y });
        },
        82 => { // v128.bitselect
            const c = try popV128(self);
            const v2 = try popV128(self);
            const v1 = try popV128(self);
            try self.pushValue(.{ .v128 = (v1 & c) | (v2 & ~c) });
        },
        83 => { // v128.any_true
            const x = try popV128(self);
            try self.pushValue(.{ .i32 = if (x != 0) 1 else 0 });
        },
        84...87 => { // v128.load8/16/32/64_lane
            const v = try popV128(self);
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const lane = try dec.readByte();
            switch (sub_op) {
                84 => {
                    if (lane >= 16) return error.ValidationError;
                    var lanes: [16]u8 = @bitCast(v);
                    lanes[lane] = try self.readMemory(u8, access.mem, access.address);
                    try self.pushValue(.{ .v128 = @bitCast(lanes) });
                },
                85 => {
                    if (lane >= 8) return error.ValidationError;
                    var lanes: [8]u16 = @bitCast(v);
                    lanes[lane] = try self.readMemory(u16, access.mem, access.address);
                    try self.pushValue(.{ .v128 = @bitCast(lanes) });
                },
                86 => {
                    if (lane >= 4) return error.ValidationError;
                    var lanes: [4]u32 = @bitCast(v);
                    lanes[lane] = try self.readMemory(u32, access.mem, access.address);
                    try self.pushValue(.{ .v128 = @bitCast(lanes) });
                },
                87 => {
                    if (lane >= 2) return error.ValidationError;
                    var lanes: [2]u64 = @bitCast(v);
                    lanes[lane] = try self.readMemory(u64, access.mem, access.address);
                    try self.pushValue(.{ .v128 = @bitCast(lanes) });
                },
                else => unreachable,
            }
        },
        88...91 => { // v128.store8/16/32/64_lane
            const v = try popV128(self);
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const lane = try dec.readByte();
            switch (sub_op) {
                88 => {
                    if (lane >= 16) return error.ValidationError;
                    const lanes: [16]u8 = @bitCast(v);
                    try self.writeMemory(u8, access.mem, access.address, lanes[lane]);
                },
                89 => {
                    if (lane >= 8) return error.ValidationError;
                    const lanes: [8]u16 = @bitCast(v);
                    try self.writeMemory(u16, access.mem, access.address, lanes[lane]);
                },
                90 => {
                    if (lane >= 4) return error.ValidationError;
                    const lanes: [4]u32 = @bitCast(v);
                    try self.writeMemory(u32, access.mem, access.address, lanes[lane]);
                },
                91 => {
                    if (lane >= 2) return error.ValidationError;
                    const lanes: [2]u64 = @bitCast(v);
                    try self.writeMemory(u64, access.mem, access.address, lanes[lane]);
                },
                else => unreachable,
            }
        },
        92 => { // v128.load32_zero
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(u32, access.mem, access.address);
            try self.pushValue(.{ .v128 = @as(u128, val) });
        },
        93 => { // v128.load64_zero
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(u64, access.mem, access.address);
            try self.pushValue(.{ .v128 = @as(u128, val) });
        },
        96 => { // i8x16.abs
            const a: [16]i8 = @bitCast(try popV128(self));
            var r: [16]u8 = undefined;
            for (0..16) |i| r[i] = @abs(a[i]);
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        97 => { // i8x16.neg
            const a: [16]i8 = @bitCast(try popV128(self));
            var r: [16]i8 = undefined;
            for (0..16) |i| r[i] = 0 -% a[i];
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        98 => { // i8x16.popcnt
            const a: [16]u8 = @bitCast(try popV128(self));
            var r: [16]u8 = undefined;
            for (0..16) |i| r[i] = @popCount(a[i]);
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        99 => { // i8x16.all_true
            const a: [16]u8 = @bitCast(try popV128(self));
            var all: i32 = 1;
            for (a) |v| if (v == 0) {
                all = 0;
                break;
            };
            try self.pushValue(.{ .i32 = all });
        },
        100 => { // i8x16.bitmask
            const a: [16]i8 = @bitCast(try popV128(self));
            var mask: u32 = 0;
            for (0..16) |i| {
                if (a[i] < 0) mask |= (@as(u32, 1) << @intCast(i));
            }
            try self.pushValue(.{ .i32 = @bitCast(mask) });
        },
        101, 102 => { // i8x16.narrow_i16x8_s, i8x16.narrow_i16x8_u
            const b: [8]i16 = @bitCast(try popV128(self));
            const a: [8]i16 = @bitCast(try popV128(self));
            var r: [16]u8 = undefined;
            for (0..8) |i| {
                r[i] = if (sub_op == 101) @bitCast(narrowI16ToI8(a[i])) else narrowI16ToU8(a[i]);
                r[i + 8] = if (sub_op == 101) @bitCast(narrowI16ToI8(b[i])) else narrowI16ToU8(b[i]);
            }
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        107...109 => { // i8x16.shl, i8x16.shr_s, i8x16.shr_u
            const shift: u3 = @truncate(@as(u32, @bitCast(try popI32(self))));
            const a = try popV128(self);
            if (sub_op == 108) {
                const lanes: [16]i8 = @bitCast(a);
                var r: [16]i8 = undefined;
                for (0..16) |i| r[i] = lanes[i] >> shift;
                try self.pushValue(.{ .v128 = @bitCast(r) });
            } else {
                const lanes: [16]u8 = @bitCast(a);
                var r: [16]u8 = undefined;
                for (0..16) |i| r[i] = if (sub_op == 107) (lanes[i] << shift) else (lanes[i] >> shift);
                try self.pushValue(.{ .v128 = @bitCast(r) });
            }
        },
        110...115, 118...121, 123 => { // i8x16 binary ops
            const b_val = try popV128(self);
            const a_val = try popV128(self);
            switch (sub_op) {
                110, 111, 113, 114, 118, 120 => {
                    const a: [16]i8 = @bitCast(a_val);
                    const b: [16]i8 = @bitCast(b_val);
                    var r: [16]i8 = undefined;
                    for (0..16) |i| {
                        r[i] = switch (sub_op) {
                            110 => a[i] +% b[i],
                            111 => a[i] +| b[i],
                            113 => a[i] -% b[i],
                            114 => a[i] -| b[i],
                            118 => @min(a[i], b[i]),
                            120 => @max(a[i], b[i]),
                            else => unreachable,
                        };
                    }
                    try self.pushValue(.{ .v128 = @bitCast(r) });
                },
                else => {
                    const a: [16]u8 = @bitCast(a_val);
                    const b: [16]u8 = @bitCast(b_val);
                    var r: [16]u8 = undefined;
                    for (0..16) |i| {
                        r[i] = switch (sub_op) {
                            112 => a[i] +| b[i],
                            115 => a[i] -| b[i],
                            119 => @min(a[i], b[i]),
                            121 => @max(a[i], b[i]),
                            123 => @intCast((@as(u16, a[i]) + @as(u16, b[i]) + 1) >> 1),
                            else => unreachable,
                        };
                    }
                    try self.pushValue(.{ .v128 = @bitCast(r) });
                },
            }
        },
        124, 125 => { // i16x8.extadd_pairwise_i8x16_s, i16x8.extadd_pairwise_i8x16_u
            const a_val = try popV128(self);
            if (sub_op == 124) {
                const a: [16]i8 = @bitCast(a_val);
                var r: [8]i16 = undefined;
                for (0..8) |i| r[i] = @as(i16, a[i * 2]) + @as(i16, a[i * 2 + 1]);
                try self.pushValue(.{ .v128 = @bitCast(r) });
            } else {
                const a: [16]u8 = @bitCast(a_val);
                var r: [8]u16 = undefined;
                for (0..8) |i| r[i] = @as(u16, a[i * 2]) + @as(u16, a[i * 2 + 1]);
                try self.pushValue(.{ .v128 = @bitCast(r) });
            }
        },
        126 => { // i32x4.extadd_pairwise_i16x8_s
            const a: [8]i16 = @bitCast(try popV128(self));
            var r: [4]i32 = undefined;
            for (0..4) |i| r[i] = @as(i32, a[i * 2]) + @as(i32, a[i * 2 + 1]);
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        127 => { // i32x4.extadd_pairwise_i16x8_u
            const a: [8]u16 = @bitCast(try popV128(self));
            var r: [4]u32 = undefined;
            for (0..4) |i| r[i] = @as(u32, a[i * 2]) + @as(u32, a[i * 2 + 1]);
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        128 => { // i16x8.abs
            const a: [8]i16 = @bitCast(try popV128(self));
            var r: [8]u16 = undefined;
            for (0..8) |i| r[i] = @abs(a[i]);
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        129 => { // i16x8.neg
            const a: [8]i16 = @bitCast(try popV128(self));
            var r: [8]i16 = undefined;
            for (0..8) |i| r[i] = 0 -% a[i];
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        130 => { // i16x8.q15mulr_sat_s
            const b: [8]i16 = @bitCast(try popV128(self));
            const a: [8]i16 = @bitCast(try popV128(self));
            var r: [8]i16 = undefined;
            for (0..8) |i| {
                const prod: i32 = (@as(i32, a[i]) * @as(i32, b[i]) + 0x4000) >> 15;
                r[i] = narrowI32ToI16(prod);
            }
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        131 => { // i16x8.all_true
            const a: [8]u16 = @bitCast(try popV128(self));
            var all: i32 = 1;
            for (a) |v| if (v == 0) {
                all = 0;
                break;
            };
            try self.pushValue(.{ .i32 = all });
        },
        132 => { // i16x8.bitmask
            const a: [8]i16 = @bitCast(try popV128(self));
            var mask: u32 = 0;
            for (0..8) |i| {
                if (a[i] < 0) mask |= (@as(u32, 1) << @intCast(i));
            }
            try self.pushValue(.{ .i32 = @bitCast(mask) });
        },
        133, 134 => { // i16x8.narrow_i32x4_s, i16x8.narrow_i32x4_u
            const b: [4]i32 = @bitCast(try popV128(self));
            const a: [4]i32 = @bitCast(try popV128(self));
            var r: [8]u16 = undefined;
            for (0..4) |i| {
                r[i] = if (sub_op == 133) @bitCast(narrowI32ToI16(a[i])) else narrowI32ToU16(a[i]);
                r[i + 4] = if (sub_op == 133) @bitCast(narrowI32ToI16(b[i])) else narrowI32ToU16(b[i]);
            }
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        135...138 => { // i16x8.extend_low/high_i8x16_s/u
            const a_val = try popV128(self);
            const offset: usize = if (sub_op == 136 or sub_op == 138) 8 else 0;
            if (sub_op == 135 or sub_op == 136) {
                const a: [16]i8 = @bitCast(a_val);
                var r: [8]i16 = undefined;
                for (0..8) |i| r[i] = a[i + offset];
                try self.pushValue(.{ .v128 = @bitCast(r) });
            } else {
                const a: [16]u8 = @bitCast(a_val);
                var r: [8]u16 = undefined;
                for (0..8) |i| r[i] = a[i + offset];
                try self.pushValue(.{ .v128 = @bitCast(r) });
            }
        },
        139...141 => { // i16x8.shl, i16x8.shr_s, i16x8.shr_u
            const shift: u4 = @truncate(@as(u32, @bitCast(try popI32(self))));
            const a = try popV128(self);
            if (sub_op == 140) {
                const lanes: [8]i16 = @bitCast(a);
                var r: [8]i16 = undefined;
                for (0..8) |i| r[i] = lanes[i] >> shift;
                try self.pushValue(.{ .v128 = @bitCast(r) });
            } else {
                const lanes: [8]u16 = @bitCast(a);
                var r: [8]u16 = undefined;
                for (0..8) |i| r[i] = if (sub_op == 139) (lanes[i] << shift) else (lanes[i] >> shift);
                try self.pushValue(.{ .v128 = @bitCast(r) });
            }
        },
        else => try simd_ext.executeSimdExt(self, sub_op),
    }

    return true;
}
