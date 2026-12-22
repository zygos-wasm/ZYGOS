//! opcodes_simd_atomic.zig — Validation of SIMD and Atomic/Thread opcodes

const std = @import("std");
const types = @import("../types.zig");
const errors = @import("../errors.zig");
const decoder_mod = @import("../decoder.zig");
const val_types = @import("types.zig");
const ComptimeFeatureStripper = @import("../security/comptime_feature_stripper.zig").ComptimeFeatureStripper;

const ValType = types.ValType;
const WasmError = errors.WasmError;
const ControlFrame = val_types.ControlFrame;
const Decoder = decoder_mod.Decoder;

fn validateSimdMemArg(val: anytype, dec: *Decoder, max_align: u32) WasmError!ValType {
    if (!val.hasMemory()) return error.InvalidMemoryAccess;
    const raw_align = try dec.readVarUint(u32);
    const mem_idx: u32 = if ((raw_align & 0x40) != 0) try dec.readVarUint(u32) else 0;
    const align_val = raw_align & ~@as(u32, 0x40);
    const offset_val = try dec.readVarUint(u64);
    if (align_val > max_align) return error.ValidationError;
    const mem_type = try val.getMemoryType(mem_idx);
    if (!mem_type.limits.is_64 and offset_val > std.math.maxInt(u32)) return error.MalformedSection;
    return if (mem_type.limits.is_64) .i64 else .i32;
}

fn validateLaneIdx(dec: *Decoder, max_lanes: u8) WasmError!void {
    const lane = try dec.readByte();
    if (lane >= max_lanes) return error.ValidationError;
}

pub fn validateSimdAtomicOpcode(
    val: anytype,
    byte: u8,
    dec: *Decoder,
    control_stack: *std.ArrayList(ControlFrame),
    type_stack: *std.ArrayList(ValType),
) WasmError!bool {
    const current_frame = control_stack.items[control_stack.items.len - 1];

    switch (byte) {
        0xFD => {
            if (!ComptimeFeatureStripper.isSimdEnabled()) return error.DisabledWasmFeature;
            const sub_op = try dec.readVarUint(u32);
            switch (sub_op) {
                0...10, 92, 93 => {
                    const max_align: u32 = switch (sub_op) {
                        0 => 4,
                        1...6, 10, 93 => 3,
                        7 => 0,
                        8 => 1,
                        9, 92 => 2,
                        else => unreachable,
                    };
                    const addr_type = try validateSimdMemArg(val, dec, max_align);
                    try val.popExpected(type_stack, current_frame, addr_type);
                    try type_stack.append(val.allocator, .v128);
                },
                11 => { // v128.store
                    const addr_type = try validateSimdMemArg(val, dec, 4);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try val.popExpected(type_stack, current_frame, addr_type);
                },
                12 => { // v128.const
                    _ = try dec.readBytes(16);
                    try type_stack.append(val.allocator, .v128);
                },
                13 => { // i8x16.shuffle
                    const lanes = try dec.readBytes(16);
                    for (lanes) |lane| {
                        if (lane >= 32) return error.ValidationError;
                    }
                    try val.popExpected(type_stack, current_frame, .v128);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .v128);
                },
                14 => { // i8x16.swizzle
                    try val.popExpected(type_stack, current_frame, .v128);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .v128);
                },
                15, 16, 17 => { // i8x16.splat, i16x8.splat, i32x4.splat
                    try val.popExpected(type_stack, current_frame, .i32);
                    try type_stack.append(val.allocator, .v128);
                },
                18 => { // i64x2.splat
                    try val.popExpected(type_stack, current_frame, .i64);
                    try type_stack.append(val.allocator, .v128);
                },
                19 => { // f32x4.splat
                    try val.popExpected(type_stack, current_frame, .f32);
                    try type_stack.append(val.allocator, .v128);
                },
                20 => { // f64x2.splat
                    try val.popExpected(type_stack, current_frame, .f64);
                    try type_stack.append(val.allocator, .v128);
                },
                21, 22 => { // i8x16.extract_lane_s, i8x16.extract_lane_u
                    try validateLaneIdx(dec, 16);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .i32);
                },
                23 => { // i8x16.replace_lane
                    try validateLaneIdx(dec, 16);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .v128);
                },
                24, 25 => { // i16x8.extract_lane_s, i16x8.extract_lane_u
                    try validateLaneIdx(dec, 8);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .i32);
                },
                26 => { // i16x8.replace_lane
                    try validateLaneIdx(dec, 8);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .v128);
                },
                27 => { // i32x4.extract_lane
                    try validateLaneIdx(dec, 4);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .i32);
                },
                28 => { // i32x4.replace_lane
                    try validateLaneIdx(dec, 4);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .v128);
                },
                29 => { // i64x2.extract_lane
                    try validateLaneIdx(dec, 2);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .i64);
                },
                30 => { // i64x2.replace_lane
                    try validateLaneIdx(dec, 2);
                    try val.popExpected(type_stack, current_frame, .i64);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .v128);
                },
                31 => { // f32x4.extract_lane
                    try validateLaneIdx(dec, 4);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .f32);
                },
                32 => { // f32x4.replace_lane
                    try validateLaneIdx(dec, 4);
                    try val.popExpected(type_stack, current_frame, .f32);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .v128);
                },
                33 => { // f64x2.extract_lane
                    try validateLaneIdx(dec, 2);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .f64);
                },
                34 => { // f64x2.replace_lane
                    try validateLaneIdx(dec, 2);
                    try val.popExpected(type_stack, current_frame, .f64);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .v128);
                },
                82, 261...268, 275 => { // v128.bitselect and Relaxed SIMD ternary ops
                    try val.popExpected(type_stack, current_frame, .v128);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .v128);
                },
                83, 99, 100, 131, 132, 163, 164, 195, 196 => { // any_true, all_true, bitmask
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .i32);
                },
                84...91 => { // load*_lane and store*_lane
                    const lane_order: u32 = (sub_op - 84) % 4;
                    const max_lanes: u8 = @as(u8, 16) >> @intCast(lane_order);
                    const addr_type = try validateSimdMemArg(val, dec, lane_order);
                    try validateLaneIdx(dec, max_lanes);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try val.popExpected(type_stack, current_frame, addr_type);
                    if (sub_op <= 87) {
                        try type_stack.append(val.allocator, .v128);
                    }
                },
                107...109, 139...141, 171...173, 203...205 => { // vector shifts
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .v128);
                },
                77,
                94...98,
                103...106,
                116,
                117,
                122,
                124,
                125,
                126,
                127...129,
                135...138,
                148,
                154,
                160,
                161,
                167...170,
                175,
                187,
                192,
                193,
                199...202,
                224,
                225,
                227,
                236,
                237,
                239,
                248...255,
                257...260,
                => { // unary [v128] -> [v128]
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .v128);
                },
                35...76,
                78...81,
                101,
                102,
                110...115,
                118...121,
                123,
                130,
                133,
                134,
                142...147,
                149...153,
                155...159,
                174,
                177...179,
                181...186,
                188...191,
                206,
                207,
                209,
                211,
                213...223,
                228...235,
                240...247,
                256,
                269...274,
                => { // binary [v128, v128] -> [v128]
                    try val.popExpected(type_stack, current_frame, .v128);
                    try val.popExpected(type_stack, current_frame, .v128);
                    try type_stack.append(val.allocator, .v128);
                },
                else => return error.ValidationError,
            }
        },
        0xFE => { // Atomic/Thread instructions
            if (!ComptimeFeatureStripper.isThreadsEnabled()) return error.DisabledWasmFeature;
            const sub_op = try dec.readVarUint(u32);
            if (sub_op == 0x03) { // atomic.fence
                const fence_byte = try dec.readByte();
                if (fence_byte != 0x00) return error.MalformedSection;
            } else if (sub_op == 0x50) { // thread.spawn
                const spawn_func_idx = try dec.readVarUint(u32);
                const target_sig = try val.getFuncType(spawn_func_idx);

                if (target_sig.results.len != 0) return error.ValidationError;
                if (target_sig.params.len > 1) return error.ValidationError;
                if (target_sig.params.len == 1 and target_sig.params[0] != .i32) return error.ValidationError;

                if (target_sig.params.len == 1) {
                    try val.popExpected(type_stack, current_frame, .i32);
                }
                try type_stack.append(val.allocator, .i32);
            } else if (sub_op == 0x51) { // thread.tls_base
                if (!val.hasMemory()) return error.InvalidMemoryAccess;
                const tls_mem_type = try val.getMemoryType(0);
                try type_stack.append(val.allocator, if (tls_mem_type.limits.is_64) .i64 else .i32);
            } else {
                if (!val.hasMemory()) return error.InvalidMemoryAccess;
                const raw_align = try dec.readVarUint(u32);
                const mem_idx: u32 = if ((raw_align & 0x40) != 0) try dec.readVarUint(u32) else 0;
                const align_val = raw_align & ~@as(u32, 0x40);
                const offset_val = try dec.readVarUint(u64);
                const mem_type = try val.getMemoryType(mem_idx);
                if (!mem_type.limits.is_64 and offset_val > std.math.maxInt(u32)) return error.MalformedSection;
                const addr_type: ValType = if (mem_type.limits.is_64) .i64 else .i32;

                const expected_align: u32 = switch (sub_op) {
                    0x00 => 2, // memory.atomic.notify
                    0x01 => 2, // memory.atomic.wait32
                    0x02 => 3, // memory.atomic.wait64

                    0x10 => 2, // i32.atomic.load
                    0x11 => 3, // i64.atomic.load
                    0x12 => 0, // i32.atomic.load8_u
                    0x13 => 1, // i32.atomic.load16_u
                    0x14 => 0, // i64.atomic.load8_u
                    0x15 => 1, // i64.atomic.load16_u
                    0x16 => 2, // i64.atomic.load32_u

                    0x17 => 2, // i32.atomic.store
                    0x18 => 3, // i64.atomic.store
                    0x19 => 0, // i32.atomic.store8
                    0x1A => 1, // i32.atomic.store16
                    0x1B => 0, // i64.atomic.store8
                    0x1C => 1, // i64.atomic.store16
                    0x1D => 2, // i64.atomic.store32

                    // RMW i32
                    0x1E, 0x25, 0x2C, 0x33, 0x3A, 0x41 => 2,
                    0x20, 0x27, 0x2E, 0x35, 0x3C, 0x43 => 0,
                    0x21, 0x28, 0x2F, 0x36, 0x3D, 0x44 => 1,

                    // RMW i64
                    0x1F, 0x26, 0x2D, 0x34, 0x3B, 0x42 => 3,
                    0x22, 0x29, 0x30, 0x37, 0x3E, 0x45 => 0,
                    0x23, 0x2A, 0x31, 0x38, 0x3F, 0x46 => 1,
                    0x24, 0x2B, 0x32, 0x39, 0x40, 0x47 => 2,

                    // cmpxchg
                    0x48 => 2,
                    0x49 => 3,
                    0x4A => 0,
                    0x4B => 1,
                    0x4C => 0,
                    0x4D => 1,
                    0x4E => 2,

                    else => return error.ValidationError,
                };

                if (align_val != expected_align) return error.ValidationError;

                switch (sub_op) {
                    0x00 => { // memory.atomic.notify
                        try val.popExpected(type_stack, current_frame, .i32);
                        try val.popExpected(type_stack, current_frame, addr_type);
                        try type_stack.append(val.allocator, .i32);
                    },
                    0x01 => { // memory.atomic.wait32
                        try val.popExpected(type_stack, current_frame, .i64);
                        try val.popExpected(type_stack, current_frame, .i32);
                        try val.popExpected(type_stack, current_frame, addr_type);
                        try type_stack.append(val.allocator, .i32);
                    },
                    0x02 => { // memory.atomic.wait64
                        try val.popExpected(type_stack, current_frame, .i64);
                        try val.popExpected(type_stack, current_frame, .i64);
                        try val.popExpected(type_stack, current_frame, addr_type);
                        try type_stack.append(val.allocator, .i32);
                    },
                    0x10, 0x12, 0x13 => { // i32.atomic.loads
                        try val.popExpected(type_stack, current_frame, addr_type);
                        try type_stack.append(val.allocator, .i32);
                    },
                    0x11, 0x14, 0x15, 0x16 => { // i64.atomic.loads
                        try val.popExpected(type_stack, current_frame, addr_type);
                        try type_stack.append(val.allocator, .i64);
                    },
                    0x17, 0x19, 0x1A => { // i32.atomic.stores
                        try val.popExpected(type_stack, current_frame, .i32);
                        try val.popExpected(type_stack, current_frame, addr_type);
                    },
                    0x18, 0x1B, 0x1C, 0x1D => { // i64.atomic.stores
                        try val.popExpected(type_stack, current_frame, .i64);
                        try val.popExpected(type_stack, current_frame, addr_type);
                    },
                    0x1E, 0x20, 0x21, 0x25, 0x27, 0x28, 0x2C, 0x2E, 0x2F, 0x33, 0x35, 0x36, 0x3A, 0x3C, 0x3D, 0x41, 0x43, 0x44 => {
                        try val.popExpected(type_stack, current_frame, .i32);
                        try val.popExpected(type_stack, current_frame, addr_type);
                        try type_stack.append(val.allocator, .i32);
                    },
                    0x1F, 0x22, 0x23, 0x24, 0x26, 0x29, 0x2A, 0x2B, 0x2D, 0x30, 0x31, 0x32, 0x34, 0x37, 0x38, 0x39, 0x3B, 0x3E, 0x3F, 0x40, 0x42, 0x45, 0x46, 0x47 => {
                        try val.popExpected(type_stack, current_frame, .i64);
                        try val.popExpected(type_stack, current_frame, addr_type);
                        try type_stack.append(val.allocator, .i64);
                    },
                    0x48, 0x4A, 0x4B => {
                        try val.popExpected(type_stack, current_frame, .i32);
                        try val.popExpected(type_stack, current_frame, .i32);
                        try val.popExpected(type_stack, current_frame, addr_type);
                        try type_stack.append(val.allocator, .i32);
                    },
                    0x49, 0x4C, 0x4D, 0x4E => {
                        try val.popExpected(type_stack, current_frame, .i64);
                        try val.popExpected(type_stack, current_frame, .i64);
                        try val.popExpected(type_stack, current_frame, addr_type);
                        try type_stack.append(val.allocator, .i64);
                    },
                    else => return error.ValidationError,
                }
            }
        },
        else => return false,
    }

    return true;
}
