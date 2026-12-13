//! simd_ext.zig — Extended SIMD execution (i32x4, i64x2, f32x4, f64x2, conversions, Relaxed SIMD)

const std = @import("std");
const errors = @import("../../errors.zig");
const vm_module = @import("../../vm.zig");
const simd = @import("simd.zig");

const WasmError = errors.WasmError;
const Interpreter = vm_module.Interpreter;
const popV128 = simd.popV128;
const popI32 = simd.popI32;

fn nearestFloat(comptime F: type, x: F) F {
    if (std.math.isNan(x) or std.math.isInf(x) or x == 0.0) return x;
    const f = @floor(x);
    const diff = x - f;
    if (diff < 0.5) {
        return if (f == 0.0 and std.math.signbit(x)) -0.0 else f;
    }
    if (diff > 0.5) {
        const c = f + 1.0;
        return if (c == 0.0 and std.math.signbit(x)) -0.0 else c;
    }
    const half = f * 0.5;
    const is_even = (@floor(half) == half);
    const res = if (is_even) f else f + 1.0;
    return if (res == 0.0 and std.math.signbit(x)) -0.0 else res;
}

fn wasmFloatMinMax(comptime F: type, a: F, b: F, is_max: bool) F {
    const UInt = if (F == f32) u32 else u64;
    const canonical_nan: F = @bitCast(if (F == f32) @as(u32, 0x7fc00000) else @as(u64, 0x7ff8000000000000));
    if (std.math.isNan(a) or std.math.isNan(b)) return canonical_nan;
    if (a == 0.0 and b == 0.0) {
        const a_bits: UInt = @bitCast(a);
        const b_bits: UInt = @bitCast(b);
        return @bitCast(if (is_max) (a_bits & b_bits) else (a_bits | b_bits));
    }
    return if (is_max) @max(a, b) else @min(a, b);
}

fn truncSatS(comptime F: type, x: F) i32 {
    if (std.math.isNan(x)) return 0;
    if (x >= 2147483647.0) return std.math.maxInt(i32);
    if (x <= -2147483648.0) return std.math.minInt(i32);
    return @intFromFloat(x);
}

fn truncSatU(comptime F: type, x: F) u32 {
    if (std.math.isNan(x) or x <= 0.0) return 0;
    if (x >= 4294967295.0) return std.math.maxInt(u32);
    return @intFromFloat(x);
}

pub fn executeSimdExt(self: *Interpreter, sub_op: u32) WasmError!void {
    switch (sub_op) {
        94 => { // f32x4.demote_f64x2_zero
            const a: [2]f64 = @bitCast(try popV128(self));
            const r: [4]f32 = .{ @floatCast(a[0]), @floatCast(a[1]), 0.0, 0.0 };
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        95 => { // f64x2.promote_low_f32x4
            const a: [4]f32 = @bitCast(try popV128(self));
            const r: [2]f64 = .{ @floatCast(a[0]), @floatCast(a[1]) };
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        103...106, 224, 225, 227 => { // f32x4 unary ops (ceil, floor, trunc, nearest, abs, neg, sqrt)
            const a: [4]f32 = @bitCast(try popV128(self));
            var r: [4]f32 = undefined;
            for (0..4) |i| {
                r[i] = switch (sub_op) {
                    103 => @ceil(a[i]),
                    104 => @floor(a[i]),
                    105 => @trunc(a[i]),
                    106 => nearestFloat(f32, a[i]),
                    224 => @bitCast(@as(u32, @bitCast(a[i])) & 0x7fffffff),
                    225 => @bitCast(@as(u32, @bitCast(a[i])) ^ 0x80000000),
                    227 => if (a[i] < 0.0) @bitCast(@as(u32, 0x7fc00000)) else @sqrt(a[i]),
                    else => unreachable,
                };
            }
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        116, 117, 122, 148, 154, 175, 187, 236, 237, 239 => { // f64x2 unary ops (ceil, floor, trunc, nearest, abs, neg, sqrt)
            const a: [2]f64 = @bitCast(try popV128(self));
            var r: [2]f64 = undefined;
            for (0..2) |i| {
                r[i] = switch (sub_op) {
                    116, 175 => @ceil(a[i]),
                    117, 187 => @floor(a[i]),
                    122, 154 => @trunc(a[i]),
                    148 => nearestFloat(f64, a[i]),
                    236 => @bitCast(@as(u64, @bitCast(a[i])) & 0x7fffffffffffffff),
                    237 => @bitCast(@as(u64, @bitCast(a[i])) ^ 0x8000000000000000),
                    239 => if (a[i] < 0.0) @bitCast(@as(u64, 0x7ff8000000000000)) else @sqrt(a[i]),
                    else => unreachable,
                };
            }
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        142...147, 149...153, 155...159 => { // i16x8 binary ops
            const b_val = try popV128(self);
            const a_val = try popV128(self);
            switch (sub_op) {
                142, 143, 145, 146, 149, 150, 152 => {
                    const a: [8]i16 = @bitCast(a_val);
                    const b: [8]i16 = @bitCast(b_val);
                    var r: [8]i16 = undefined;
                    for (0..8) |i| {
                        r[i] = switch (sub_op) {
                            142 => a[i] +% b[i],
                            143 => a[i] +| b[i],
                            145 => a[i] -% b[i],
                            146 => a[i] -| b[i],
                            149 => a[i] *% b[i],
                            150 => @min(a[i], b[i]),
                            152 => @max(a[i], b[i]),
                            else => unreachable,
                        };
                    }
                    try self.pushValue(.{ .v128 = @bitCast(r) });
                },
                144, 147, 151, 153, 155 => {
                    const a: [8]u16 = @bitCast(a_val);
                    const b: [8]u16 = @bitCast(b_val);
                    var r: [8]u16 = undefined;
                    for (0..8) |i| {
                        r[i] = switch (sub_op) {
                            144 => a[i] +| b[i],
                            147 => a[i] -| b[i],
                            151 => @min(a[i], b[i]),
                            153 => @max(a[i], b[i]),
                            155 => @intCast((@as(u32, a[i]) + @as(u32, b[i]) + 1) >> 1),
                            else => unreachable,
                        };
                    }
                    try self.pushValue(.{ .v128 = @bitCast(r) });
                },
                156...159 => { // i16x8.extmul_low/high_i8x16_s/u
                    const offset: usize = if (sub_op == 157 or sub_op == 159) 8 else 0;
                    if (sub_op == 156 or sub_op == 157) {
                        const a: [16]i8 = @bitCast(a_val);
                        const b: [16]i8 = @bitCast(b_val);
                        var r: [8]i16 = undefined;
                        for (0..8) |i| r[i] = @as(i16, a[i + offset]) * @as(i16, b[i + offset]);
                        try self.pushValue(.{ .v128 = @bitCast(r) });
                    } else {
                        const a: [16]u8 = @bitCast(a_val);
                        const b: [16]u8 = @bitCast(b_val);
                        var r: [8]u16 = undefined;
                        for (0..8) |i| r[i] = @as(u16, a[i + offset]) * @as(u16, b[i + offset]);
                        try self.pushValue(.{ .v128 = @bitCast(r) });
                    }
                },
                else => unreachable,
            }
        },
        160 => { // i32x4.abs
            const a: [4]i32 = @bitCast(try popV128(self));
            var r: [4]u32 = undefined;
            for (0..4) |i| r[i] = @abs(a[i]);
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        161 => { // i32x4.neg
            const a: [4]i32 = @bitCast(try popV128(self));
            var r: [4]i32 = undefined;
            for (0..4) |i| r[i] = 0 -% a[i];
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        163 => { // i32x4.all_true
            const a: [4]u32 = @bitCast(try popV128(self));
            var all: i32 = 1;
            for (a) |v| if (v == 0) {
                all = 0;
                break;
            };
            try self.pushValue(.{ .i32 = all });
        },
        164 => { // i32x4.bitmask
            const a: [4]i32 = @bitCast(try popV128(self));
            var mask: u32 = 0;
            for (0..4) |i| {
                if (a[i] < 0) mask |= (@as(u32, 1) << @intCast(i));
            }
            try self.pushValue(.{ .i32 = @bitCast(mask) });
        },
        167...170 => { // i32x4.extend_low/high_i16x8_s/u
            const a_val = try popV128(self);
            const offset: usize = if (sub_op == 168 or sub_op == 170) 4 else 0;
            if (sub_op == 167 or sub_op == 168) {
                const a: [8]i16 = @bitCast(a_val);
                var r: [4]i32 = undefined;
                for (0..4) |i| r[i] = a[i + offset];
                try self.pushValue(.{ .v128 = @bitCast(r) });
            } else {
                const a: [8]u16 = @bitCast(a_val);
                var r: [4]u32 = undefined;
                for (0..4) |i| r[i] = a[i + offset];
                try self.pushValue(.{ .v128 = @bitCast(r) });
            }
        },
        171...173 => { // i32x4.shl, i32x4.shr_s, i32x4.shr_u
            const shift: u5 = @truncate(@as(u32, @bitCast(try popI32(self))));
            const a = try popV128(self);
            if (sub_op == 172) {
                const lanes: [4]i32 = @bitCast(a);
                var r: [4]i32 = undefined;
                for (0..4) |i| r[i] = lanes[i] >> shift;
                try self.pushValue(.{ .v128 = @bitCast(r) });
            } else {
                const lanes: [4]u32 = @bitCast(a);
                var r: [4]u32 = undefined;
                for (0..4) |i| r[i] = if (sub_op == 171) (lanes[i] << shift) else (lanes[i] >> shift);
                try self.pushValue(.{ .v128 = @bitCast(r) });
            }
        },
        174, 177...179, 181, 182, 184 => { // i32x4 signed binary ops (add, sub, mul, min_s, max_s)
            const b: [4]i32 = @bitCast(try popV128(self));
            const a: [4]i32 = @bitCast(try popV128(self));
            var r: [4]i32 = undefined;
            for (0..4) |i| {
                r[i] = switch (sub_op) {
                    174 => a[i] +% b[i],
                    177, 178 => a[i] -% b[i],
                    179, 181 => a[i] *% b[i],
                    182 => @min(a[i], b[i]),
                    184 => @max(a[i], b[i]),
                    else => unreachable,
                };
            }
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        183, 185 => { // i32x4.min_u, i32x4.max_u
            const b: [4]u32 = @bitCast(try popV128(self));
            const a: [4]u32 = @bitCast(try popV128(self));
            var r: [4]u32 = undefined;
            for (0..4) |i| r[i] = if (sub_op == 183) @min(a[i], b[i]) else @max(a[i], b[i]);
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        186 => { // i32x4.dot_i16x8_s
            const b: [8]i16 = @bitCast(try popV128(self));
            const a: [8]i16 = @bitCast(try popV128(self));
            var r: [4]i32 = undefined;
            for (0..4) |i| {
                const p0: i32 = @as(i32, a[i * 2]) * @as(i32, b[i * 2]);
                const p1: i32 = @as(i32, a[i * 2 + 1]) * @as(i32, b[i * 2 + 1]);
                r[i] = p0 +% p1;
            }
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        188...191 => { // i32x4.extmul_low/high_i16x8_s/u
            const b_val = try popV128(self);
            const a_val = try popV128(self);
            const offset: usize = if (sub_op == 189 or sub_op == 191) 4 else 0;
            if (sub_op == 188 or sub_op == 189) {
                const a: [8]i16 = @bitCast(a_val);
                const b: [8]i16 = @bitCast(b_val);
                var r: [4]i32 = undefined;
                for (0..4) |i| r[i] = @as(i32, a[i + offset]) * @as(i32, b[i + offset]);
                try self.pushValue(.{ .v128 = @bitCast(r) });
            } else {
                const a: [8]u16 = @bitCast(a_val);
                const b: [8]u16 = @bitCast(b_val);
                var r: [4]u32 = undefined;
                for (0..4) |i| r[i] = @as(u32, a[i + offset]) * @as(u32, b[i + offset]);
                try self.pushValue(.{ .v128 = @bitCast(r) });
            }
        },
        192 => { // i64x2.abs
            const a: [2]i64 = @bitCast(try popV128(self));
            const r: [2]u64 = .{ @abs(a[0]), @abs(a[1]) };
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        193 => { // i64x2.neg
            const a: [2]i64 = @bitCast(try popV128(self));
            const r: [2]i64 = .{ 0 -% a[0], 0 -% a[1] };
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        195 => { // i64x2.all_true
            const a: [2]u64 = @bitCast(try popV128(self));
            try self.pushValue(.{ .i32 = if (a[0] != 0 and a[1] != 0) 1 else 0 });
        },
        196 => { // i64x2.bitmask
            const a: [2]i64 = @bitCast(try popV128(self));
            const mask: u32 = (@as(u32, @intFromBool(a[0] < 0))) | (@as(u32, @intFromBool(a[1] < 0)) << 1);
            try self.pushValue(.{ .i32 = @bitCast(mask) });
        },
        199...202 => { // i64x2.extend_low/high_i32x4_s/u
            const a_val = try popV128(self);
            const offset: usize = if (sub_op == 200 or sub_op == 202) 2 else 0;
            if (sub_op == 199 or sub_op == 200) {
                const a: [4]i32 = @bitCast(a_val);
                const r: [2]i64 = .{ a[offset], a[offset + 1] };
                try self.pushValue(.{ .v128 = @bitCast(r) });
            } else {
                const a: [4]u32 = @bitCast(a_val);
                const r: [2]u64 = .{ a[offset], a[offset + 1] };
                try self.pushValue(.{ .v128 = @bitCast(r) });
            }
        },
        203...205 => { // i64x2.shl, i64x2.shr_s, i64x2.shr_u
            const shift: u6 = @truncate(@as(u32, @bitCast(try popI32(self))));
            const a = try popV128(self);
            if (sub_op == 204) {
                const lanes: [2]i64 = @bitCast(a);
                const r: [2]i64 = .{ lanes[0] >> shift, lanes[1] >> shift };
                try self.pushValue(.{ .v128 = @bitCast(r) });
            } else {
                const lanes: [2]u64 = @bitCast(a);
                const r: [2]u64 = if (sub_op == 203) .{ lanes[0] << shift, lanes[1] << shift } else .{ lanes[0] >> shift, lanes[1] >> shift };
                try self.pushValue(.{ .v128 = @bitCast(r) });
            }
        },
        206, 207, 209, 211, 213 => { // i64x2.add, sub, mul
            const b: [2]i64 = @bitCast(try popV128(self));
            const a: [2]i64 = @bitCast(try popV128(self));
            const r: [2]i64 = switch (sub_op) {
                206, 207 => .{ a[0] +% b[0], a[1] +% b[1] },
                209, 211 => .{ a[0] -% b[0], a[1] -% b[1] },
                213 => .{ a[0] *% b[0], a[1] *% b[1] },
                else => unreachable,
            };
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        214...219 => { // i64x2 comparisons (eq, ne, lt_s, gt_s, le_s, ge_s)
            const b: [2]i64 = @bitCast(try popV128(self));
            const a: [2]i64 = @bitCast(try popV128(self));
            var r: [2]u64 = undefined;
            const all_ones: u64 = ~@as(u64, 0);
            for (0..2) |i| {
                const cond = switch (sub_op) {
                    214 => a[i] == b[i],
                    215 => a[i] != b[i],
                    216 => a[i] < b[i],
                    217 => a[i] > b[i],
                    218 => a[i] <= b[i],
                    219 => a[i] >= b[i],
                    else => unreachable,
                };
                r[i] = if (cond) all_ones else 0;
            }
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        220...223 => { // i64x2.extmul_low/high_i32x4_s/u
            const b_val = try popV128(self);
            const a_val = try popV128(self);
            const offset: usize = if (sub_op == 221 or sub_op == 223) 2 else 0;
            if (sub_op == 220 or sub_op == 221) {
                const a: [4]i32 = @bitCast(a_val);
                const b: [4]i32 = @bitCast(b_val);
                const r: [2]i64 = .{ @as(i64, a[offset]) * @as(i64, b[offset]), @as(i64, a[offset + 1]) * @as(i64, b[offset + 1]) };
                try self.pushValue(.{ .v128 = @bitCast(r) });
            } else {
                const a: [4]u32 = @bitCast(a_val);
                const b: [4]u32 = @bitCast(b_val);
                const r: [2]u64 = .{ @as(u64, a[offset]) * @as(u64, b[offset]), @as(u64, a[offset + 1]) * @as(u64, b[offset + 1]) };
                try self.pushValue(.{ .v128 = @bitCast(r) });
            }
        },
        228...235 => { // f32x4 binary ops
            const b: [4]f32 = @bitCast(try popV128(self));
            const a: [4]f32 = @bitCast(try popV128(self));
            var r: [4]f32 = undefined;
            for (0..4) |i| {
                r[i] = switch (sub_op) {
                    228 => a[i] + b[i],
                    229 => a[i] - b[i],
                    230 => a[i] * b[i],
                    231 => a[i] / b[i],
                    232 => wasmFloatMinMax(f32, a[i], b[i], false),
                    233 => wasmFloatMinMax(f32, a[i], b[i], true),
                    234 => if (b[i] < a[i]) b[i] else a[i],
                    235 => if (a[i] < b[i]) b[i] else a[i],
                    else => unreachable,
                };
            }
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        240...247 => { // f64x2 binary ops
            const b: [2]f64 = @bitCast(try popV128(self));
            const a: [2]f64 = @bitCast(try popV128(self));
            var r: [2]f64 = undefined;
            for (0..2) |i| {
                r[i] = switch (sub_op) {
                    240 => a[i] + b[i],
                    241 => a[i] - b[i],
                    242 => a[i] * b[i],
                    243 => a[i] / b[i],
                    244 => wasmFloatMinMax(f64, a[i], b[i], false),
                    245 => wasmFloatMinMax(f64, a[i], b[i], true),
                    246 => if (b[i] < a[i]) b[i] else a[i],
                    247 => if (a[i] < b[i]) b[i] else a[i],
                    else => unreachable,
                };
            }
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        248...255 => { // conversions
            const a_val = try popV128(self);
            switch (sub_op) {
                248 => { // i32x4.trunc_sat_f32x4_s
                    const a: [4]f32 = @bitCast(a_val);
                    const r: [4]i32 = .{ truncSatS(f32, a[0]), truncSatS(f32, a[1]), truncSatS(f32, a[2]), truncSatS(f32, a[3]) };
                    try self.pushValue(.{ .v128 = @bitCast(r) });
                },
                249 => { // i32x4.trunc_sat_f32x4_u
                    const a: [4]f32 = @bitCast(a_val);
                    const r: [4]u32 = .{ truncSatU(f32, a[0]), truncSatU(f32, a[1]), truncSatU(f32, a[2]), truncSatU(f32, a[3]) };
                    try self.pushValue(.{ .v128 = @bitCast(r) });
                },
                250 => { // f32x4.convert_i32x4_s
                    const a: [4]i32 = @bitCast(a_val);
                    const r: [4]f32 = .{ @floatFromInt(a[0]), @floatFromInt(a[1]), @floatFromInt(a[2]), @floatFromInt(a[3]) };
                    try self.pushValue(.{ .v128 = @bitCast(r) });
                },
                251 => { // f32x4.convert_i32x4_u
                    const a: [4]u32 = @bitCast(a_val);
                    const r: [4]f32 = .{ @floatFromInt(a[0]), @floatFromInt(a[1]), @floatFromInt(a[2]), @floatFromInt(a[3]) };
                    try self.pushValue(.{ .v128 = @bitCast(r) });
                },
                252 => { // i32x4.trunc_sat_f64x2_s_zero
                    const a: [2]f64 = @bitCast(a_val);
                    const r: [4]i32 = .{ truncSatS(f64, a[0]), truncSatS(f64, a[1]), 0, 0 };
                    try self.pushValue(.{ .v128 = @bitCast(r) });
                },
                253 => { // i32x4.trunc_sat_f64x2_u_zero
                    const a: [2]f64 = @bitCast(a_val);
                    const r: [4]u32 = .{ truncSatU(f64, a[0]), truncSatU(f64, a[1]), 0, 0 };
                    try self.pushValue(.{ .v128 = @bitCast(r) });
                },
                254 => { // f64x2.convert_low_i32x4_s
                    const a: [4]i32 = @bitCast(a_val);
                    const r: [2]f64 = .{ @floatFromInt(a[0]), @floatFromInt(a[1]) };
                    try self.pushValue(.{ .v128 = @bitCast(r) });
                },
                255 => { // f64x2.convert_low_i32x4_u
                    const a: [4]u32 = @bitCast(a_val);
                    const r: [2]f64 = .{ @floatFromInt(a[0]), @floatFromInt(a[1]) };
                    try self.pushValue(.{ .v128 = @bitCast(r) });
                },
                else => unreachable,
            }
        },
        256...275 => try executeRelaxedSimd(self, sub_op),
        else => return error.ValidationError,
    }
}

fn executeRelaxedSimd(self: *Interpreter, sub_op: u32) WasmError!void {
    switch (sub_op) {
        256 => { // i8x16.relaxed_swizzle
            const b: [16]u8 = @bitCast(try popV128(self));
            const a: [16]u8 = @bitCast(try popV128(self));
            var r: [16]u8 = undefined;
            for (0..16) |i| r[i] = if (b[i] < 16) a[b[i]] else 0;
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        257 => { // i32x4.relaxed_trunc_f32x4_s
            const a: [4]f32 = @bitCast(try popV128(self));
            const r: [4]i32 = .{ truncSatS(f32, a[0]), truncSatS(f32, a[1]), truncSatS(f32, a[2]), truncSatS(f32, a[3]) };
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        258 => { // i32x4.relaxed_trunc_f32x4_u
            const a: [4]f32 = @bitCast(try popV128(self));
            const r: [4]u32 = .{ truncSatU(f32, a[0]), truncSatU(f32, a[1]), truncSatU(f32, a[2]), truncSatU(f32, a[3]) };
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        259 => { // i32x4.relaxed_trunc_f64x2_s_zero
            const a: [2]f64 = @bitCast(try popV128(self));
            const r: [4]i32 = .{ truncSatS(f64, a[0]), truncSatS(f64, a[1]), 0, 0 };
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        260 => { // i32x4.relaxed_trunc_f64x2_u_zero
            const a: [2]f64 = @bitCast(try popV128(self));
            const r: [4]u32 = .{ truncSatU(f64, a[0]), truncSatU(f64, a[1]), 0, 0 };
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        261, 262 => { // f32x4.relaxed_madd, f32x4.relaxed_nmadd
            const c: [4]f32 = @bitCast(try popV128(self));
            const b: [4]f32 = @bitCast(try popV128(self));
            const a: [4]f32 = @bitCast(try popV128(self));
            var r: [4]f32 = undefined;
            for (0..4) |i| r[i] = if (sub_op == 261) (a[i] * b[i] + c[i]) else (-(a[i] * b[i]) + c[i]);
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        263, 264 => { // f64x2.relaxed_madd, f64x2.relaxed_nmadd
            const c: [2]f64 = @bitCast(try popV128(self));
            const b: [2]f64 = @bitCast(try popV128(self));
            const a: [2]f64 = @bitCast(try popV128(self));
            var r: [2]f64 = undefined;
            for (0..2) |i| r[i] = if (sub_op == 263) (a[i] * b[i] + c[i]) else (-(a[i] * b[i]) + c[i]);
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        265...268 => { // laneselect (i8x16, i16x8, i32x4, i64x2)
            const m = try popV128(self);
            const b = try popV128(self);
            const a = try popV128(self);
            try self.pushValue(.{ .v128 = (a & m) | (b & ~m) });
        },
        269, 270 => { // f32x4.relaxed_min, f32x4.relaxed_max
            const b: [4]f32 = @bitCast(try popV128(self));
            const a: [4]f32 = @bitCast(try popV128(self));
            var r: [4]f32 = undefined;
            for (0..4) |i| r[i] = wasmFloatMinMax(f32, a[i], b[i], sub_op == 270);
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        271, 272 => { // f64x2.relaxed_min, f64x2.relaxed_max
            const b: [2]f64 = @bitCast(try popV128(self));
            const a: [2]f64 = @bitCast(try popV128(self));
            var r: [2]f64 = undefined;
            for (0..2) |i| r[i] = wasmFloatMinMax(f64, a[i], b[i], sub_op == 272);
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        273 => { // i16x8.relaxed_q15mulr_s
            const b: [8]i16 = @bitCast(try popV128(self));
            const a: [8]i16 = @bitCast(try popV128(self));
            var r: [8]i16 = undefined;
            for (0..8) |i| {
                const prod: i32 = (@as(i32, a[i]) * @as(i32, b[i]) + 0x4000) >> 15;
                r[i] = if (prod > 32767) 32767 else if (prod < -32768) -32768 else @intCast(prod);
            }
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        274 => { // i16x8.relaxed_dot_i8x16_i7x16_s
            const b: [16]i8 = @bitCast(try popV128(self));
            const a: [16]i8 = @bitCast(try popV128(self));
            var r: [8]i16 = undefined;
            for (0..8) |i| {
                const p1: i16 = @as(i16, a[i * 2]) *% @as(i16, b[i * 2]);
                const p2: i16 = @as(i16, a[i * 2 + 1]) *% @as(i16, b[i * 2 + 1]);
                r[i] = p1 +% p2;
            }
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        275 => { // i32x4.relaxed_dot_i8x16_i7x16_add_s
            const c: [4]i32 = @bitCast(try popV128(self));
            const b: [16]i8 = @bitCast(try popV128(self));
            const a: [16]i8 = @bitCast(try popV128(self));
            var r: [4]i32 = undefined;
            for (0..4) |i| {
                var dot: i32 = 0;
                for (0..4) |j| {
                    dot +%= @as(i32, a[i * 4 + j]) *% @as(i32, b[i * 4 + j]);
                }
                r[i] = dot +% c[i];
            }
            try self.pushValue(.{ .v128 = @bitCast(r) });
        },
        else => unreachable,
    }
}
