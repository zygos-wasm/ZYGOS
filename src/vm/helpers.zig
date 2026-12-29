const std = @import("std");
const types = @import("../types.zig");
const errors = @import("../errors.zig");
const decoder = @import("../decoder.zig");
const module = @import("../module.zig");
const vm_module = @import("../vm.zig");

const Value = types.Value;
const ValType = types.ValType;
const RefType = types.RefType;
const FuncType = types.FuncType;
const WasmError = errors.WasmError;
const Decoder = decoder.Decoder;
const Store = vm_module.Store;
const Instance = vm_module.Instance;

pub fn safeDivS(comptime T: type, a: T, b: T, constant_time: bool) !T {
    if (b == 0) return error.DivisionByZero;
    if (a == std.math.minInt(T) and b == -1) return error.IntegerOverflow;
    if (constant_time) {
        return constantTimeDivS(T, a, b);
    }
    return @divTrunc(a, b);
}

pub fn safeDivU(comptime T: type, a: T, b: T, constant_time: bool) !T {
    if (b == 0) return error.DivisionByZero;
    if (constant_time) {
        return constantTimeDivU(T, a, b);
    }
    return a / b;
}

pub fn safeRemS(comptime T: type, a: T, b: T, constant_time: bool) !T {
    if (b == 0) return error.DivisionByZero;
    if (a == std.math.minInt(T) and b == -1) return 0;
    if (constant_time) {
        return constantTimeRemS(T, a, b);
    }
    return @rem(a, b);
}

pub fn safeRemU(comptime T: type, a: T, b: T, constant_time: bool) !T {
    if (b == 0) return error.DivisionByZero;
    if (constant_time) {
        return constantTimeRemU(T, a, b);
    }
    return a % b;
}

fn constantTimeDivU(comptime T: type, a: T, b: T) T {
    const num_bits = @bitSizeOf(T);
    const Widen = if (num_bits <= 32) u64 else u128;
    var q: T = 0;
    var r: Widen = 0;
    const is_zero_mask = @as(T, @intFromBool(b == 0));
    const wide_b: Widen = @as(Widen, b | is_zero_mask);

    var i: usize = num_bits;
    while (i > 0) {
        i -= 1;
        r = (r << 1) | @as(Widen, (a >> @intCast(i)) & 1);
        const diff = r -% wide_b;
        const fits: Widen = (~diff >> num_bits) & 1;
        r = r - (wide_b & (0 -% fits));
        q |= @as(T, @truncate(fits)) << @intCast(i);
    }
    return q;
}

fn constantTimeRemU(comptime T: type, a: T, b: T) T {
    const num_bits = @bitSizeOf(T);
    const Widen = if (num_bits <= 32) u64 else u128;
    var r: Widen = 0;
    const is_zero_mask = @as(T, @intFromBool(b == 0));
    const wide_b: Widen = @as(Widen, b | is_zero_mask);

    var i: usize = num_bits;
    while (i > 0) {
        i -= 1;
        r = (r << 1) | @as(Widen, (a >> @intCast(i)) & 1);
        const diff = r -% wide_b;
        const fits: Widen = (~diff >> num_bits) & 1;
        r = r - (wide_b & (0 -% fits));
    }
    return @truncate(r);
}

fn constantTimeDivS(comptime T: type, a: T, b: T) T {
    const UT = switch (T) {
        i32 => u32,
        i64 => u64,
        else => unreachable,
    };
    const num_bits = @bitSizeOf(T);
    const a_sign = a >> (num_bits - 1);
    const b_sign = b >> (num_bits - 1);

    const abs_a = @as(UT, @bitCast((a ^ a_sign) -% a_sign));
    const abs_b = @as(UT, @bitCast((b ^ b_sign) -% b_sign));

    const abs_q = constantTimeDivU(UT, abs_a, abs_b);
    const res_sign = a_sign ^ b_sign;
    const q_signed = @as(T, @bitCast(abs_q));

    return (q_signed ^ res_sign) -% res_sign;
}

fn constantTimeRemS(comptime T: type, a: T, b: T) T {
    const UT = switch (T) {
        i32 => u32,
        i64 => u64,
        else => unreachable,
    };
    const num_bits = @bitSizeOf(T);
    const a_sign = a >> (num_bits - 1);
    const b_sign = b >> (num_bits - 1);

    const abs_a = @as(UT, @bitCast((a ^ a_sign) -% a_sign));
    const abs_b = @as(UT, @bitCast((b ^ b_sign) -% b_sign));

    const abs_r = constantTimeRemU(UT, abs_a, abs_b);
    const res_sign = a_sign;
    const r_signed = @as(T, @bitCast(abs_r));

    return (r_signed ^ res_sign) -% res_sign;
}

pub fn wasmMin(comptime T: type, x: T, y: T) T {
    if (std.math.isNan(x) or std.math.isNan(y)) {
        return std.math.nan(T);
    }
    if (x == 0.0 and y == 0.0) {
        const x_neg = std.math.copysign(@as(T, 1.0), x) < 0.0;
        const y_neg = std.math.copysign(@as(T, 1.0), y) < 0.0;
        if (x_neg or y_neg) {
            return std.math.copysign(@as(T, 0.0), -1.0);
        }
    }
    return @min(x, y);
}

pub fn wasmMax(comptime T: type, x: T, y: T) T {
    if (std.math.isNan(x) or std.math.isNan(y)) {
        return std.math.nan(T);
    }
    if (x == 0.0 and y == 0.0) {
        const x_pos = std.math.copysign(@as(T, 1.0), x) > 0.0;
        const y_pos = std.math.copysign(@as(T, 1.0), y) > 0.0;
        if (x_pos or y_pos) {
            return std.math.copysign(@as(T, 0.0), 1.0);
        }
    }
    return @max(x, y);
}

pub fn wasmNearest(comptime T: type, x: T) T {
    if (std.math.isNan(x) or std.math.isInf(x)) return x;
    const res = blk: {
        const f = @floor(x);
        const diff = x - f;
        if (diff < 0.5) break :blk f;
        if (diff > 0.5) break :blk f + 1.0;
        if (@mod(f, 2.0) == 0.0) {
            break :blk f;
        } else {
            break :blk f + 1.0;
        }
    };
    if (res == 0.0) return std.math.copysign(@as(T, 0.0), x);
    return res;
}

pub fn wasmTruncS(comptime IT: type, comptime FT: type, x: FT) !IT {
    if (std.math.isNan(x)) return error.IntegerOverflow;
    if (std.math.isInf(x)) return error.IntegerOverflow;
    const rounded = @trunc(x);
    if (IT == i32) {
        if (rounded < -2147483648.0 or rounded >= 2147483648.0) return error.IntegerOverflow;
    } else if (IT == i64) {
        if (rounded < -9223372036854775808.0 or rounded >= 9223372036854775808.0) return error.IntegerOverflow;
    } else unreachable;
    if (rounded == 0.0) return 0;
    return @intFromFloat(rounded);
}

pub fn wasmTruncU(comptime IT: type, comptime FT: type, x: FT) !IT {
    if (std.math.isNan(x)) return error.IntegerOverflow;
    if (std.math.isInf(x)) return error.IntegerOverflow;
    const rounded = @trunc(x);
    if (IT == u32) {
        if (rounded < 0.0 or rounded >= 4294967296.0) return error.IntegerOverflow;
    } else if (IT == u64) {
        if (rounded < 0.0 or rounded >= 18446744073709551616.0) return error.IntegerOverflow;
    } else unreachable;
    if (rounded == 0.0) return 0;
    return @intFromFloat(rounded);
}

pub fn wasmTruncSatS(comptime IT: type, comptime FT: type, x: FT) !IT {
    if (std.math.isNan(x)) return 0;
    if (std.math.isInf(x)) {
        if (x > 0) {
            return std.math.maxInt(IT);
        } else {
            return std.math.minInt(IT);
        }
    }
    const rounded = @trunc(x);
    if (IT == i32) {
        if (rounded <= -2147483648.0) return std.math.minInt(i32);
        if (rounded >= 2147483647.0) return std.math.maxInt(i32);
    } else if (IT == i64) {
        if (rounded <= -9223372036854775808) return std.math.minInt(i64);
        if (rounded >= 9223372036854775808.0) return std.math.maxInt(i64);
    } else unreachable;
    return @intFromFloat(rounded);
}

pub fn wasmTruncSatU(comptime IT: type, comptime FT: type, x: FT) !IT {
    if (std.math.isNan(x)) return 0;
    if (std.math.isInf(x)) {
        if (x > 0) {
            return std.math.maxInt(IT);
        } else {
            return 0;
        }
    }
    const rounded = @trunc(x);
    if (IT == u32) {
        if (rounded <= 0.0) return 0;
        if (rounded >= 4294967295.0) return std.math.maxInt(u32);
    } else if (IT == u64) {
        if (rounded <= 0.0) return 0;
        if (rounded >= 18446744073709551615.0) return std.math.maxInt(u64);
    } else unreachable;
    return @intFromFloat(rounded);
}

pub fn readBlockTypeForJumpTable(dec: *Decoder) !void {
    const byte = try dec.readByte();
    if (byte == 0x40) return;
    switch (byte) {
        0x7F, 0x7E, 0x7D, 0x7C, 0x7B, 0x70, 0x6F, 0x6E, 0x6D, 0x6C, 0x6B, 0x6A, 0x69, 0x71, 0x72, 0x73, 0x74, 0x68 => return,
        0x63, 0x64 => {
            _ = try dec.readVarInt(i64);
        },
        else => {
            dec.pos -= 1;
            _ = try dec.readVarInt(i32);
        },
    }
}

pub const BlockSig = struct {
    params: u32,
    results: u32,
};

pub fn parseBlockSig(dec: *Decoder, instance: *Instance) !BlockSig {
    const byte = try dec.readByte();
    if (byte == 0x40) return .{ .params = 0, .results = 0 };
    switch (byte) {
        0x7F, 0x7E, 0x7D, 0x7C, 0x7B, 0x70, 0x6F, 0x6E, 0x6D, 0x6C, 0x6B, 0x6A, 0x69, 0x71, 0x72, 0x73, 0x74, 0x68 => return .{ .params = 0, .results = 1 },
        0x63, 0x64 => {
            _ = try dec.readVarInt(i64);
            return .{ .params = 0, .results = 1 };
        },
        else => {
            dec.pos -= 1;
            const idx = try dec.readVarInt(i32);
            if (idx < 0) return error.ValidationError;
            const u_idx = @as(usize, @intCast(idx));
            if (u_idx >= instance.types.len) return error.ValidationError;
            const ft = instance.types[u_idx];
            return switch (ft.def) {
                .func => |f| .{
                    .params = @as(u32, @intCast(f.params.len)),
                    .results = @as(u32, @intCast(f.results.len)),
                },
                else => return error.ValidationError,
            };
        },
    }
}

fn skipMemArg(dec: *Decoder) !void {
    const align_val = try dec.readVarUint(u32);
    _ = try dec.readVarUint(u64);
    if ((align_val & 0x40) != 0) {
        _ = try dec.readVarUint(u32);
    }
}

pub fn skipInstructionArgs(dec: *Decoder, byte: u8, func_type: FuncType) !void {
    _ = func_type;
    switch (byte) {
        0x02, 0x03, 0x04, 0x06 => {
            // block, loop, if, try: skip the block type. Callers used to
            // pre-skip these opcodes and this helper declared them
            // unreachable; a caller that does not pre-skip (the CLI SIMD
            // scan) turned that implicit contract into a process panic on
            // any valid module using exception handling. Skipping here
            // makes every caller safe: a malformed immediate surfaces as
            // an error, and callers already treat a skip error as the end
            // of their scan, never as a panic.
            try readBlockTypeForJumpTable(dec);
        },

        0x07 => { // catch: skip the tag index
            _ = try dec.readVarUint(u32);
        },

        0x1F => { // try_table: skip the block type, then the catch clauses
            try readBlockTypeForJumpTable(dec);
            const catch_count = try dec.readVarUint(u32);
            var c_idx: u32 = 0;
            while (c_idx < catch_count) : (c_idx += 1) {
                const kind = try dec.readByte();
                switch (kind) {
                    0x00, 0x01 => { // catch / catch_ref: tag index, then label index
                        _ = try dec.readVarUint(u32);
                        _ = try dec.readVarUint(u32);
                    },
                    0x02, 0x03 => { // catch_all / catch_all_ref: label index only
                        _ = try dec.readVarUint(u32);
                    },
                    else => return error.ValidationError,
                }
            }
        },

        0x05, 0x0B, 0x19 => {}, // else, end, catch_all: no immediates

        0x08, 0x09, 0x18 => {
            _ = try dec.readVarUint(u32);
        },

        0x0C, 0x0D => {
            _ = try dec.readVarUint(u32);
        },

        0x0E => {
            const count = try dec.readVarUint(u32);
            var i: u64 = 0;
            const limit = @as(u64, count) + 1;
            while (i < limit) : (i += 1) {
                _ = try dec.readVarUint(u32);
            }
        },

        0x10, 0x12, 0x14, 0x15 => {
            _ = try dec.readVarUint(u32);
        },

        0x11, 0x13 => {
            _ = try dec.readVarUint(u32);
            _ = try dec.readVarUint(u32);
        },

        0x1C => {
            const count = try dec.readVarUint(u32);
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                _ = try dec.readValType();
            }
        },

        0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26 => {
            _ = try dec.readVarUint(u32);
        },

        0x28...0x3E => {
            try skipMemArg(dec);
        },

        0x3F, 0x40 => {
            _ = try dec.readVarUint(u32);
        },

        0x41 => {
            _ = try dec.readVarInt(i32);
        },

        0x42 => {
            _ = try dec.readVarInt(i64);
        },

        0x43 => {
            if (4 > dec.data.len - dec.pos) return error.UnexpectedEOF;
            dec.pos += 4;
        },

        0x44 => {
            if (8 > dec.data.len - dec.pos) return error.UnexpectedEOF;
            dec.pos += 8;
        },

        0xD0 => {
            _ = try dec.readVarInt(i64);
        },

        0xD1, 0xD3, 0xD4 => {},
        0xD2, 0xD5, 0xD6 => {
            _ = try dec.readVarUint(u32);
        },
        0xFC => {
            const sub_op = try dec.readVarUint(u32);
            switch (sub_op) {
                0...7 => {},
                8 => {
                    _ = try dec.readVarUint(u32);
                    _ = try dec.readVarUint(u32);
                },
                9 => {
                    _ = try dec.readVarUint(u32);
                },
                10 => {
                    _ = try dec.readVarUint(u32);
                    _ = try dec.readVarUint(u32);
                },
                11 => {
                    _ = try dec.readVarUint(u32);
                },
                12 => {
                    _ = try dec.readVarUint(u32);
                    _ = try dec.readVarUint(u32);
                },
                13 => {
                    _ = try dec.readVarUint(u32);
                },
                14 => {
                    _ = try dec.readVarUint(u32);
                    _ = try dec.readVarUint(u32);
                },
                15, 16, 17 => {
                    _ = try dec.readVarUint(u32);
                },
                else => return error.ValidationError,
            }
        },
        0xFD => {
            const sub_op = try dec.readVarUint(u32);
            switch (sub_op) {
                0...11, 92, 93 => {
                    try skipMemArg(dec);
                },
                12, 13 => { // v128.const, i8x16.shuffle
                    if (16 > dec.data.len - dec.pos) return error.UnexpectedEOF;
                    dec.pos += 16;
                },
                21...34 => { // extract_lane / replace_lane
                    _ = try dec.readByte();
                },
                84...91 => { // v128.load*_lane / store*_lane
                    try skipMemArg(dec);
                    _ = try dec.readByte();
                },
                else => {},
            }
        },
        0xFE => {
            const sub_op = try dec.readVarUint(u32);
            if (sub_op == 0x03) {
                _ = try dec.readByte();
            } else if (sub_op == 0x50) {
                _ = try dec.readVarUint(u32);
            } else if (sub_op == 0x51) {
                // thread.tls_base: no arguments
            } else {
                try skipMemArg(dec);
            }
        },
        0xFB => {
            const sub_op = try dec.readVarUint(u32);
            switch (sub_op) {
                0x00, 0x01, 0x06, 0x07, 0x0B, 0x0C, 0x0D, 0x0E, 0x10, 0x14, 0x15, 0x16, 0x17 => {
                    _ = try dec.readVarUint(u32); // type_idx / target_type
                },
                0x0F, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x28, 0x29, 0x2A => {}, // no arguments
                0x02, 0x03, 0x04, 0x05, 0x08, 0x09, 0x0A, 0x11, 0x12, 0x13 => {
                    _ = try dec.readVarUint(u32);
                    _ = try dec.readVarUint(u32);
                },
                0x18, 0x19 => {
                    _ = try dec.readByte(); // flags
                    _ = try dec.readVarUint(u32); // label
                    _ = try dec.readVarInt(i32); // rt1
                    _ = try dec.readVarInt(i32); // rt2
                },
                else => return error.ValidationError,
            }
        },

        0xE0, 0xE2, 0xE5 => { // cont.new, suspend, resume_throw_ref
            _ = try dec.readVarUint(u32);
            if (byte == 0xE5) {
                const num_handlers = try dec.readVarUint(u32);
                var i: u32 = 0;
                while (i < num_handlers) : (i += 1) {
                    const kind = try dec.readByte();
                    if (kind == 0x00) {
                        _ = try dec.readVarUint(u32);
                        _ = try dec.readVarUint(u32);
                    } else if (kind == 0x01) {
                        _ = try dec.readVarUint(u32);
                    }
                }
            }
        },
        0xE1, 0xE6 => { // cont.bind, switch
            _ = try dec.readVarUint(u32);
            _ = try dec.readVarUint(u32);
        },
        0xE3, 0xE4 => { // resume, resume_throw
            _ = try dec.readVarUint(u32);
            if (byte == 0xE4) {
                _ = try dec.readVarUint(u32);
            }
            const num_handlers = try dec.readVarUint(u32);
            var i: u32 = 0;
            while (i < num_handlers) : (i += 1) {
                const kind = try dec.readByte();
                if (kind == 0x00) {
                    _ = try dec.readVarUint(u32);
                    _ = try dec.readVarUint(u32);
                } else if (kind == 0x01) {
                    _ = try dec.readVarUint(u32);
                }
            }
        },
        else => {},
    }
}

pub fn buildJumpTable(allocator: std.mem.Allocator, code: []const u8, func_type: FuncType) !std.AutoHashMap(usize, usize) {
    var targets = std.AutoHashMap(usize, usize).init(allocator);
    errdefer targets.deinit();

    var stack = std.ArrayList(struct {
        pc: usize,
        opcode: u8,
    }).empty;
    defer stack.deinit(allocator);

    var dec = Decoder.init(code);
    while (dec.pos < dec.data.len) {
        const pc = dec.pos;
        const byte = try dec.readByte();
        switch (byte) {
            0x02, 0x03, 0x04, 0x06, 0x1F => { // block, loop, if, try, try_table
                try readBlockTypeForJumpTable(&dec);
                if (byte == 0x1F) {
                    const catch_count = try dec.readVarUint(u32);
                    var c_idx: u32 = 0;
                    while (c_idx < catch_count) : (c_idx += 1) {
                        const kind = try dec.readByte();
                        if (kind == 0x00 or kind == 0x01) {
                            _ = try dec.readVarUint(u32);
                        }
                        _ = try dec.readVarUint(u32);
                    }
                }
                try stack.append(allocator, .{ .pc = pc, .opcode = byte });
            },
            0x05 => { // else
                const popped = stack.pop() orelse return error.ValidationError;
                if (popped.opcode != 0x04) return error.ValidationError;
                try targets.put(popped.pc, dec.pos);
                try stack.append(allocator, .{ .pc = pc, .opcode = 0x05 });
            },
            0x07 => { // catch tag_idx
                const popped = stack.pop() orelse return error.ValidationError;
                if (popped.opcode != 0x06 and popped.opcode != 0x07) return error.ValidationError;
                try targets.put(popped.pc, pc);
                const tag_idx = try dec.readVarUint(u32);
                _ = tag_idx;
                try stack.append(allocator, .{ .pc = pc, .opcode = 0x07 });
            },
            0x18 => { // delegate
                _ = try dec.readVarUint(u32);
                if (stack.items.len > 0) {
                    const popped = stack.pop().?;
                    try targets.put(popped.pc, pc);
                    try targets.put(pc, dec.pos);
                }
            },
            0x19 => { // catch_all
                const popped = stack.pop() orelse return error.ValidationError;
                if (popped.opcode != 0x06 and popped.opcode != 0x07) return error.ValidationError;
                try targets.put(popped.pc, pc);
                try stack.append(allocator, .{ .pc = pc, .opcode = 0x19 });
            },
            0x0B => { // end
                if (stack.items.len > 0) {
                    const popped = stack.pop().?;
                    if (popped.opcode == 0x03) {
                        var temp_dec = Decoder.init(code);
                        temp_dec.pos = popped.pc + 1;
                        try readBlockTypeForJumpTable(&temp_dec);
                        try targets.put(popped.pc, temp_dec.pos);
                    } else {
                        try targets.put(popped.pc, dec.pos);
                    }
                }
            },
            else => {
                try skipInstructionArgs(&dec, byte, func_type);
            },
        }
    }
    // Map functions implicit block (PC maxInt) to end of code
    try targets.put(std.math.maxInt(usize), code.len);
    return targets;
}

pub const evaluateConstExpr = @import("interpreter/const_expr.zig").evaluateConstExpr;
pub const evaluateConstExprWithVisited = @import("interpreter/const_expr.zig").evaluateConstExprWithVisited;

/// Runtime membership test used by global.set and table.set: the value is
/// checked against the DECLARED type of the destination slot, never against
/// the type of the value the slot currently holds. A null reference fits any
/// nullable declared type whose heap family covers the null's own class. A
/// non-null GC object is checked against a concrete declared type through
/// the heap, the same lookup ref.cast performs. Everything else is compared
/// at class level, the granularity runtime values carry.
pub fn valueFitsDeclaredType(
    heap: *const @import("../gc.zig").GcHeap,
    val: Value,
    decl_vt: ValType,
    decl_meta: types.RefMeta,
    owner_types: []const types.CompositeType,
) bool {
    const vt = val.getType();
    if (!vt.isRef()) return vt == decl_vt;
    const dm = types.RefMeta.resolve(decl_vt, decl_meta);
    const is_null = switch (val) {
        .funcref => |r| r == null,
        .externref => |r| r == null,
        .anyref => |r| r == null,
        .eqref => |r| r == null,
        .structref => |r| r == null,
        .arrayref => |r| r == null,
        .contref => |r| r == null,
        .i31ref => false,
        else => return false,
    };
    if (is_null) {
        if (!dm.nullable) return false;
        return switch (dm.kind) {
            .concrete => blk: {
                if (dm.type_idx >= owner_types.len) break :blk false;
                const target_vt: ValType = switch (owner_types[dm.type_idx].def) {
                    .struct_type => .structref,
                    .array => .arrayref,
                    .func => .funcref,
                };
                break :blk vt.isSubtypeOf(target_vt);
            },
            else => vt.isSubtypeOf(decl_vt),
        };
    }
    if (dm.kind == .concrete and (vt == .structref or vt == .arrayref)) {
        if (dm.type_idx >= owner_types.len) return false;
        const ptr = switch (val) {
            .structref => |r| r.?,
            .arrayref => |r| r.?,
            else => unreachable,
        };
        const obj_id = @intFromPtr(ptr);
        const seg = obj_id / 65536;
        const ent = obj_id % 65536;
        if (seg >= 1024 or heap.segments[seg] == null) return false;
        const item = heap.segments[seg].?[ent] orelse return false;
        const value_type_idx = switch (item.object) {
            .@"struct" => |s| s.type_idx,
            .array => |a| a.type_idx,
        };
        if (value_type_idx >= owner_types.len) return false;
        return owner_types[value_type_idx].isSubtypeOf(owner_types[dm.type_idx], owner_types);
    }
    return vt.isSubtypeOf(decl_vt);
}

/// Returns the canonical null value matching a declared reference type.
pub fn nullValueForRefType(rt: RefType) Value {
    return switch (rt) {
        .funcref => .{ .funcref = null },
        .externref => .{ .externref = null },
        .anyref => .{ .anyref = null },
        .eqref => .{ .eqref = null },
        .i31ref => .{ .i31ref = 0 },
        .structref => .{ .structref = null },
        .arrayref => .{ .arrayref = null },
        .contref => .{ .contref = null },
    };
}

/// Validates a runtime value against a table's declared element type and encodes
/// it into the table's compact `?u32` slot representation.
pub fn encodeTableValue(
    heap: *const @import("../gc.zig").GcHeap,
    table: *const vm_module.TableInstance,
    val: Value,
) WasmError!?u32 {
    if (!valueFitsDeclaredType(heap, val, table.ref_type.toValType(), table.ref_meta, table.owner_types)) {
        return error.TypeMismatch;
    }
    return switch (val) {
        .funcref => |f| f,
        .externref => |e| e,
        .i31ref => |v| @as(u32, v),
        .anyref => |r| if (r) |p| std.math.cast(u32, @intFromPtr(p)) orelse return error.TypeMismatch else null,
        .eqref => |r| if (r) |p| std.math.cast(u32, @intFromPtr(p)) orelse return error.TypeMismatch else null,
        .structref => |r| if (r) |p| std.math.cast(u32, @intFromPtr(p)) orelse return error.TypeMismatch else null,
        .arrayref => |r| if (r) |p| std.math.cast(u32, @intFromPtr(p)) orelse return error.TypeMismatch else null,
        .contref => |r| if (r) |p| std.math.cast(u32, @intFromPtr(p)) orelse return error.TypeMismatch else null,
        else => error.TypeMismatch,
    };
}

/// Evaluates `dst.len` items from `elem` starting at `s` into `dst` without
/// mutating any destination table or GC array.
pub fn evalElemRangeToValues(
    allocator: std.mem.Allocator,
    store: *Store,
    instance: *Instance,
    elem: module.Element,
    s: usize,
    dst: []Value,
) WasmError!void {
    for (dst, 0..) |*slot, i| {
        if (elem.init_exprs.len > s + i and elem.init_exprs[s + i].len > 0) {
            slot.* = try evaluateConstExpr(allocator, store, instance, elem.init_exprs[s + i]);
        } else if (elem.is_null.len > s + i and elem.is_null[s + i]) {
            slot.* = nullValueForRefType(elem.ref_type);
        } else {
            const f_idx = elem.func_indices[s + i];
            if (f_idx >= instance.func_addrs.len) return error.ValidationError;
            slot.* = .{ .funcref = instance.func_addrs[f_idx] };
        }
    }
}
