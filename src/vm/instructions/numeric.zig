//! numeric.zig — WebAssembly numeric operations (0x41 to 0xC4)

const std = @import("std");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const decoder_mod = @import("../../decoder.zig");
const vm_module = @import("../../vm.zig");
const helpers = @import("../helpers.zig");

const Value = types.Value;
const WasmError = errors.WasmError;
const Decoder = decoder_mod.Decoder;
const Interpreter = vm_module.Interpreter;
const wasmTruncS = helpers.wasmTruncS;
const wasmTruncU = helpers.wasmTruncU;

pub fn executeNumeric(
    self: *Interpreter,
    byte: u8,
    dec: *Decoder,
) WasmError!bool {
    switch (byte) {
        // Constants
        0x41 => { // i32.const
            const val = try dec.readVarInt(i32);
            try self.pushValue(.{ .i32 = val });
        },
        0x42 => { // i64.const
            const val = try dec.readVarInt(i64);
            try self.pushValue(.{ .i64 = val });
        },
        0x43 => { // f32.const
            const bytes = try dec.readBytes(4);
            const val = @as(f32, @bitCast(std.mem.readInt(u32, bytes[0..4], .little)));
            try self.pushValue(.{ .f32 = val });
        },
        0x44 => { // f64.const
            const bytes = try dec.readBytes(8);
            const val = @as(f64, @bitCast(std.mem.readInt(u64, bytes[0..8], .little)));
            try self.pushValue(.{ .f64 = val });
        },

        // i32 numeric & logical
        0x45 => { // i32.eqz
            const x = try self.popValue();
            if (x != .i32) return error.TypeMismatch;
            try self.pushValue(.{ .i32 = if (x.i32 == 0) 1 else 0 });
        },
        0x46 => try self.compareI32(.eq),
        0x47 => try self.compareI32(.ne),
        0x48 => try self.compareI32(.lt_s),
        0x49 => try self.compareI32(.lt_u),
        0x4A => try self.compareI32(.gt_s),
        0x4B => try self.compareI32(.gt_u),
        0x4C => try self.compareI32(.le_s),
        0x4D => try self.compareI32(.le_u),
        0x4E => try self.compareI32(.ge_s),
        0x4F => try self.compareI32(.ge_u),

        // i64 numeric & logical
        0x50 => { // i64.eqz
            const x = try self.popValue();
            if (x != .i64) return error.TypeMismatch;
            try self.pushValue(.{ .i32 = if (x.i64 == 0) 1 else 0 });
        },
        0x51 => try self.compareI64(.eq),
        0x52 => try self.compareI64(.ne),
        0x53 => try self.compareI64(.lt_s),
        0x54 => try self.compareI64(.lt_u),
        0x55 => try self.compareI64(.gt_s),
        0x56 => try self.compareI64(.gt_u),
        0x57 => try self.compareI64(.le_s),
        0x58 => try self.compareI64(.le_u),
        0x59 => try self.compareI64(.ge_s),
        0x5A => try self.compareI64(.ge_u),

        // f32 comparisons
        0x5B => try self.compareF32(.eq),
        0x5C => try self.compareF32(.ne),
        0x5D => try self.compareF32(.lt),
        0x5E => try self.compareF32(.gt),
        0x5F => try self.compareF32(.le),
        0x60 => try self.compareF32(.ge),

        // f64 comparisons
        0x61 => try self.compareF64(.eq),
        0x62 => try self.compareF64(.ne),
        0x63 => try self.compareF64(.lt),
        0x64 => try self.compareF64(.gt),
        0x65 => try self.compareF64(.le),
        0x66 => try self.compareF64(.ge),

        // i32 arithmetic / logical
        0x67 => try self.unOpI32(.clz),
        0x68 => try self.unOpI32(.ctz),
        0x69 => try self.unOpI32(.popcnt),
        0x6A => try self.binOpI32(.add),
        0x6B => try self.binOpI32(.sub),
        0x6C => try self.binOpI32(.mul),
        0x6D => try self.binOpI32(.div_s),
        0x6E => try self.binOpI32(.div_u),
        0x6F => try self.binOpI32(.rem_s),
        0x70 => try self.binOpI32(.rem_u),
        0x71 => try self.binOpI32(.and_op),
        0x72 => try self.binOpI32(.or_op),
        0x73 => try self.binOpI32(.xor_op),
        0x74 => try self.binOpI32(.shl),
        0x75 => try self.binOpI32(.shr_s),
        0x76 => try self.binOpI32(.shr_u),
        0x77 => try self.binOpI32(.rotl),
        0x78 => try self.binOpI32(.rotr),

        // i64 arithmetic / logical
        0x79 => try self.unOpI64(.clz),
        0x7A => try self.unOpI64(.ctz),
        0x7B => try self.unOpI64(.popcnt),
        0x7C => try self.binOpI64(.add),
        0x7D => try self.binOpI64(.sub),
        0x7E => try self.binOpI64(.mul),
        0x7F => try self.binOpI64(.div_s),
        0x80 => try self.binOpI64(.div_u),
        0x81 => try self.binOpI64(.rem_s),
        0x82 => try self.binOpI64(.rem_u),
        0x83 => try self.binOpI64(.and_op),
        0x84 => try self.binOpI64(.or_op),
        0x85 => try self.binOpI64(.xor_op),
        0x86 => try self.binOpI64(.shl),
        0x87 => try self.binOpI64(.shr_s),
        0x88 => try self.binOpI64(.shr_u),
        0x89 => try self.binOpI64(.rotl),
        0x8A => try self.binOpI64(.rotr),

        // f32 arithmetic / unary
        0x8B => try self.unOpF32(.abs),
        0x8C => try self.unOpF32(.neg),
        0x8D => try self.unOpF32(.ceil),
        0x8E => try self.unOpF32(.floor),
        0x8F => try self.unOpF32(.trunc),
        0x90 => try self.unOpF32(.nearest),
        0x91 => try self.unOpF32(.sqrt),
        0x92 => try self.binOpF32(.add),
        0x93 => try self.binOpF32(.sub),
        0x94 => try self.binOpF32(.mul),
        0x95 => try self.binOpF32(.div),
        0x96 => try self.binOpF32(.min),
        0x97 => try self.binOpF32(.max),
        0x98 => try self.binOpF32(.copysign),

        // f64 arithmetic / unary
        0x99 => try self.unOpF64(.abs),
        0x9A => try self.unOpF64(.neg),
        0x9B => try self.unOpF64(.ceil),
        0x9C => try self.unOpF64(.floor),
        0x9D => try self.unOpF64(.trunc),
        0x9E => try self.unOpF64(.nearest),
        0x9F => try self.unOpF64(.sqrt),
        0xA0 => try self.binOpF64(.add),
        0xA1 => try self.binOpF64(.sub),
        0xA2 => try self.binOpF64(.mul),
        0xA3 => try self.binOpF64(.div),
        0xA4 => try self.binOpF64(.min),
        0xA5 => try self.binOpF64(.max),
        0xA6 => try self.binOpF64(.copysign),

        // Conversions
        0xA7 => { // i32.wrap.i64
            const x = try self.popValue();
            if (x != .i64) return error.TypeMismatch;
            try self.pushValue(.{ .i32 = @bitCast(@as(u32, @intCast(@as(u64, @bitCast(x.i64)) & 0xFFFFFFFF))) });
        },
        0xA8 => { // i32.trunc_f32_s
            const x = try self.popValue();
            if (x != .f32) return error.TypeMismatch;
            try self.pushValue(.{ .i32 = try wasmTruncS(i32, f32, x.f32) });
        },
        0xA9 => { // i32.trunc_f32_u
            const x = try self.popValue();
            if (x != .f32) return error.TypeMismatch;
            try self.pushValue(.{ .i32 = @bitCast(try wasmTruncU(u32, f32, x.f32)) });
        },
        0xAA => { // i32.trunc_f64_s
            const x = try self.popValue();
            if (x != .f64) return error.TypeMismatch;
            try self.pushValue(.{ .i32 = try wasmTruncS(i32, f64, x.f64) });
        },
        0xAB => { // i32.trunc_f64_u
            const x = try self.popValue();
            if (x != .f64) return error.TypeMismatch;
            try self.pushValue(.{ .i32 = @bitCast(try wasmTruncU(u32, f64, x.f64)) });
        },
        0xAC => { // i64.extend_i32_s
            const x = try self.popValue();
            if (x != .i32) return error.TypeMismatch;
            try self.pushValue(.{ .i64 = @as(i64, x.i32) });
        },
        0xAD => { // i64.extend_i32_u
            const x = try self.popValue();
            if (x != .i32) return error.TypeMismatch;
            try self.pushValue(.{ .i64 = @bitCast(@as(u64, @as(u32, @bitCast(x.i32)))) });
        },
        0xAE => { // i64.trunc_f32_s
            const x = try self.popValue();
            if (x != .f32) return error.TypeMismatch;
            try self.pushValue(.{ .i64 = try wasmTruncS(i64, f32, x.f32) });
        },
        0xAF => { // i64.trunc_f32_u
            const x = try self.popValue();
            if (x != .f32) return error.TypeMismatch;
            try self.pushValue(.{ .i64 = @bitCast(try wasmTruncU(u64, f32, x.f32)) });
        },
        0xB0 => { // i64.trunc_f64_s
            const x = try self.popValue();
            if (x != .f64) return error.TypeMismatch;
            try self.pushValue(.{ .i64 = try wasmTruncS(i64, f64, x.f64) });
        },
        0xB1 => { // i64.trunc_f64_u
            const x = try self.popValue();
            if (x != .f64) return error.TypeMismatch;
            try self.pushValue(.{ .i64 = @bitCast(try wasmTruncU(u64, f64, x.f64)) });
        },
        0xB2 => { // f32.convert_i32_s
            const x = try self.popValue();
            if (x != .i32) return error.TypeMismatch;
            try self.pushValue(.{ .f32 = @floatFromInt(x.i32) });
        },
        0xB3 => { // f32.convert_i32_u
            const x = try self.popValue();
            if (x != .i32) return error.TypeMismatch;
            try self.pushValue(.{ .f32 = @floatFromInt(@as(u32, @bitCast(x.i32))) });
        },
        0xB4 => { // f32.convert_i64_s
            const x = try self.popValue();
            if (x != .i64) return error.TypeMismatch;
            try self.pushValue(.{ .f32 = @floatFromInt(x.i64) });
        },
        0xB5 => { // f32.convert_i64_u
            const x = try self.popValue();
            if (x != .i64) return error.TypeMismatch;
            try self.pushValue(.{ .f32 = @floatFromInt(@as(u64, @bitCast(x.i64))) });
        },
        0xB6 => { // f32.demote_f64
            const x = try self.popValue();
            if (x != .f64) return error.TypeMismatch;
            try self.pushValue(.{ .f32 = vm_module.canonicalizeNaN32(@floatCast(x.f64)) });
        },
        0xB7 => { // f64.convert_i32_s
            const x = try self.popValue();
            if (x != .i32) return error.TypeMismatch;
            try self.pushValue(.{ .f64 = @floatFromInt(x.i32) });
        },
        0xB8 => { // f64.convert_i32_u
            const x = try self.popValue();
            if (x != .i32) return error.TypeMismatch;
            try self.pushValue(.{ .f64 = @floatFromInt(@as(u32, @bitCast(x.i32))) });
        },
        0xB9 => { // f64.convert_i64_s
            const x = try self.popValue();
            if (x != .i64) return error.TypeMismatch;
            try self.pushValue(.{ .f64 = @floatFromInt(x.i64) });
        },
        0xBA => { // f64.convert_i64_u
            const x = try self.popValue();
            if (x != .i64) return error.TypeMismatch;
            try self.pushValue(.{ .f64 = @floatFromInt(@as(u64, @bitCast(x.i64))) });
        },
        0xBB => { // f64.promote_f32
            const x = try self.popValue();
            if (x != .f32) return error.TypeMismatch;
            try self.pushValue(.{ .f64 = vm_module.canonicalizeNaN64(@floatCast(x.f32)) });
        },
        0xBC => { // i32.reinterpret_f32
            const x = try self.popValue();
            if (x != .f32) return error.TypeMismatch;
            try self.pushValue(.{ .i32 = @bitCast(x.f32) });
        },
        0xBD => { // i64.reinterpret_f64
            const x = try self.popValue();
            if (x != .f64) return error.TypeMismatch;
            try self.pushValue(.{ .i64 = @bitCast(x.f64) });
        },
        0xBE => { // f32.reinterpret_i32
            const x = try self.popValue();
            if (x != .i32) return error.TypeMismatch;
            try self.pushValue(.{ .f32 = @bitCast(x.i32) });
        },
        0xBF => { // f64.reinterpret_i64
            const x = try self.popValue();
            if (x != .i64) return error.TypeMismatch;
            try self.pushValue(.{ .f64 = @bitCast(x.i64) });
        },
        0xC0 => { // i32.extend8_s
            const x = try self.popValue();
            if (x != .i32) return error.TypeMismatch;
            const u_val = @as(u32, @bitCast(x.i32));
            try self.pushValue(.{ .i32 = @as(i32, @as(i8, @bitCast(@as(u8, @intCast(u_val & 0xFF))))) });
        },
        0xC1 => { // i32.extend16_s
            const x = try self.popValue();
            if (x != .i32) return error.TypeMismatch;
            const u_val = @as(u32, @bitCast(x.i32));
            try self.pushValue(.{ .i32 = @as(i32, @as(i16, @bitCast(@as(u16, @intCast(u_val & 0xFFFF))))) });
        },
        0xC2 => { // i64.extend8_s
            const x = try self.popValue();
            if (x != .i64) return error.TypeMismatch;
            const u_val = @as(u64, @bitCast(x.i64));
            try self.pushValue(.{ .i64 = @as(i64, @as(i8, @bitCast(@as(u8, @intCast(u_val & 0xFF))))) });
        },
        0xC3 => { // i64.extend16_s
            const x = try self.popValue();
            if (x != .i64) return error.TypeMismatch;
            const u_val = @as(u64, @bitCast(x.i64));
            try self.pushValue(.{ .i64 = @as(i64, @as(i16, @bitCast(@as(u16, @intCast(u_val & 0xFFFF))))) });
        },
        0xC4 => { // i64.extend32_s
            const x = try self.popValue();
            if (x != .i64) return error.TypeMismatch;
            const u_val = @as(u64, @bitCast(x.i64));
            try self.pushValue(.{ .i64 = @as(i64, @as(i32, @bitCast(@as(u32, @intCast(u_val & 0xFFFFFFFF))))) });
        },

        else => return false,
    }

    return true;
}
