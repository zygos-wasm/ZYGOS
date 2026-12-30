//! primitives.zig — Core binary reading primitives for WASM bytecode

const std = @import("std");
const types = @import("../types.zig");
const errors = @import("../errors.zig");
const module = @import("../module.zig");

const WasmError = errors.WasmError;

pub fn readByte(dec: anytype) WasmError!u8 {
    if (dec.pos >= dec.data.len) return error.UnexpectedEOF;
    const byte = dec.data[dec.pos];
    dec.pos += 1;
    return byte;
}

pub fn readBytes(dec: anytype, count: usize) WasmError![]const u8 {
    if (count > dec.data.len - dec.pos) return error.UnexpectedEOF;
    const bytes = dec.data[dec.pos .. dec.pos + count];
    dec.pos += count;
    return bytes;
}

pub fn readHeader(dec: anytype) WasmError!void {
    const magic = try readBytes(dec, 4);
    if (!std.mem.eql(u8, magic, "\x00asm")) {
        return error.InvalidMagicNumber;
    }
    const version_bytes = try readBytes(dec, 4);
    // Version 1: [1, 0, 0, 0] (little-endian u32)
    if (std.mem.eql(u8, version_bytes, &[_]u8{ 1, 0, 0, 0 })) {
        return;
    }
    // Component Model binaries route to the component decoder:
    // version 0x0a (legacy, [10, 0, 1, 0]) and 0x0d (current,
    // [13, 0, 1, 0]) with layer 1.
    if (std.mem.eql(u8, version_bytes, &[_]u8{ 10, 0, 1, 0 }) or
        std.mem.eql(u8, version_bytes, &[_]u8{ 13, 0, 1, 0 }))
    {
        return error.Unsupported;
    }
    return error.InvalidVersion;
}

pub fn readVarUint(dec: anytype, comptime T: type) WasmError!T {
    if (dec.pos < dec.data.len) {
        const byte = dec.data[dec.pos];
        if (byte & 0x80 == 0) {
            dec.pos += 1;
            return @as(T, byte);
        }
    }

    var result: T = 0;
    var shift: u8 = 0;
    var i: usize = 0;

    while (true) : (i += 1) {
        if (dec.pos >= dec.data.len) return error.UnexpectedEOF;
        const byte = dec.data[dec.pos];
        dec.pos += 1;
        const value = @as(T, byte & 0x7F);

        if (shift >= @typeInfo(T).int.bits) {
            return error.IntegerOverflow;
        }

        if (shift < @typeInfo(T).int.bits and shift + 7 > @typeInfo(T).int.bits) {
            const remaining_bits = @typeInfo(T).int.bits - shift;
            const max_allowed = @as(T, 1) << @intCast(remaining_bits);
            if (value >= max_allowed) {
                return error.IntegerOverflow;
            }
        }

        result |= value << @intCast(shift);
        if (byte & 0x80 == 0) {
            if (i >= 5 and T == u32) return error.IntegerOverflow;
            if (i >= 10 and T == u64) return error.IntegerOverflow;
            return result;
        }
        shift += 7;
    }
}

pub fn readVarUintSimd(dec: anytype, comptime T: type) WasmError!T {
    const bit_width = @typeInfo(T).int.bits;
    const max_bytes: usize = comptime @divFloor(bit_width + 6, 7);
    if (dec.pos + 16 <= dec.data.len) {
        const vec: @Vector(16, u8) = dec.data[dec.pos..][0..16].*;
        const mask_vec: @Vector(16, u8) = vec & @as(@Vector(16, u8), @splat(0x80));
        const is_end = mask_vec == @as(@Vector(16, u8), @splat(0));
        const end_mask: u16 = @bitCast(is_end);
        if (end_mask == 0) return error.IntegerOverflow;

        const term_idx: usize = @ctz(end_mask);
        if (term_idx >= max_bytes) return error.IntegerOverflow;
        if (term_idx == 0) {
            dec.pos += 1;
            return @intCast(vec[0]);
        }

        const last_payload = dec.data[dec.pos + term_idx];
        const rem_bits = bit_width - term_idx * 7;
        if (rem_bits < 7 and last_payload >= (@as(u8, 1) << @intCast(rem_bits))) {
            return error.IntegerOverflow;
        }

        var result: T = 0;
        inline for (0..max_bytes) |i| {
            if (i <= term_idx) {
                const payload: T = @intCast(vec[i] & 0x7F);
                result |= payload << @intCast(i * 7);
            }
        }
        dec.pos += term_idx + 1;
        return result;
    }
    return readVarUint(dec, T);
}

pub fn validateUtf8Simd(slice: []const u8) bool {
    var idx: usize = 0;
    while (idx + 16 <= slice.len) : (idx += 16) {
        const vec: @Vector(16, u8) = slice[idx..][0..16].*;
        const is_ascii = vec < @as(@Vector(16, u8), @splat(0x80));
        if (!@reduce(.And, is_ascii)) {
            return isValidUtf8(slice[idx..]);
        }
    }
    return isValidUtf8(slice[idx..]);
}

pub fn readVarInt(dec: anytype, comptime T: type) WasmError!T {
    if (dec.pos < dec.data.len) {
        const byte = dec.data[dec.pos];
        if (byte & 0x80 == 0) {
            dec.pos += 1;
            const val = @as(T, @intCast(byte));
            if (byte & 0x40 != 0) {
                return val | ~(@as(T, 0x7F));
            } else {
                return val;
            }
        }
    }

    const UT = switch (T) {
        i32 => u32,
        i64 => u64,
        else => @compileError("Unsupported type"),
    };

    const max_bytes = comptime @divFloor(@typeInfo(T).int.bits + 6, 7);
    var result: UT = 0;
    var shift: u8 = 0;
    var i: usize = 0;
    var byte: u8 = 0;

    while (true) : (i += 1) {
        if (dec.pos >= dec.data.len) return error.UnexpectedEOF;
        byte = dec.data[dec.pos];
        dec.pos += 1;
        const value = @as(UT, byte & 0x7F);

        if (shift >= @typeInfo(T).int.bits) {
            return error.IntegerOverflow;
        }

        if (shift + 7 > @typeInfo(T).int.bits) {
            const remaining_bits = @typeInfo(T).int.bits - shift;
            const sign_bit_in_byte = (value >> @intCast(remaining_bits - 1)) & 1;
            const expected_padding: UT = if (sign_bit_in_byte == 1)
                (@as(UT, 0x7F) >> @intCast(remaining_bits)) << @intCast(remaining_bits)
            else
                0;
            const actual_padding = value & ~((@as(UT, 1) << @intCast(remaining_bits)) - 1);
            if (actual_padding != expected_padding) {
                return error.IntegerOverflow;
            }
        }

        result |= value << @intCast(shift);
        shift += 7;

        if (byte & 0x80 == 0) {
            break;
        }

        if (i + 1 >= max_bytes) {
            return error.IntegerOverflow;
        }
    }

    if (shift < @typeInfo(T).int.bits and (byte & 0x40 != 0)) {
        result |= ~(@as(UT, 0)) << @intCast(shift);
    }

    return @bitCast(result);
}

pub fn isValidUtf8(bytes: []const u8) bool {
    var i: usize = 0;
    while (i < bytes.len) {
        const byte = bytes[i];
        if (byte < 0x80) {
            i += 1;
        } else if (byte >= 0xC2 and byte < 0xE0) {
            if (i + 1 >= bytes.len) return false;
            if (bytes[i + 1] & 0xC0 != 0x80) return false;
            i += 2;
        } else if (byte >= 0xE0 and byte < 0xF0) {
            if (i + 2 >= bytes.len) return false;
            if (bytes[i + 1] & 0xC0 != 0x80) return false;
            if (bytes[i + 2] & 0xC0 != 0x80) return false;
            const code_point = (@as(u32, byte & 0x0F) << 12) |
                (@as(u32, bytes[i + 1] & 0x3F) << 6) |
                (bytes[i + 2] & 0x3F);
            if (code_point < 0x0800 or (code_point >= 0xD800 and code_point <= 0xDFFF)) return false;
            i += 3;
        } else if (byte >= 0xF0 and byte < 0xF5) {
            if (i + 3 >= bytes.len) return false;
            if (bytes[i + 1] & 0xC0 != 0x80) return false;
            if (bytes[i + 2] & 0xC0 != 0x80) return false;
            if (bytes[i + 3] & 0xC0 != 0x80) return false;
            const code_point = (@as(u32, byte & 0x07) << 18) |
                (@as(u32, bytes[i + 1] & 0x3F) << 12) |
                (@as(u32, bytes[i + 2] & 0x3F) << 6) |
                (bytes[i + 3] & 0x3F);
            if (code_point < 0x10000 or code_point > 0x10FFFF) return false;
            i += 4;
        } else {
            return false;
        }
    }
    return true;
}

pub fn readFloat(dec: anytype, comptime T: type) WasmError!T {
    const bytes = try readBytes(dec, @sizeOf(T));
    return switch (T) {
        f32 => @bitCast(std.mem.readInt(u32, bytes[0..4], .little)),
        f64 => @bitCast(std.mem.readInt(u64, bytes[0..8], .little)),
        else => @compileError("Unsupported float type"),
    };
}

pub fn readName(dec: anytype) WasmError![]const u8 {
    const len = try readVarUint(dec, u32);
    const bytes = try readBytes(dec, len);
    if (!validateUtf8Simd(bytes)) {
        return error.MalformedSection;
    }
    return bytes;
}

pub fn readNameAlloc(dec: anytype, allocator: std.mem.Allocator) WasmError![]const u8 {
    const name = try readName(dec);
    return allocator.dupe(u8, name) catch return error.OutOfMemory;
}

pub const RefTypeEx = struct {
    rt: types.RefType,
    meta: types.RefMeta,
};

pub const ValTypeEx = struct {
    vt: types.ValType,
    meta: types.RefMeta,
};

pub fn readHeapTypeEx(dec: anytype, nullable: bool) WasmError!RefTypeEx {
    const ht = try readVarInt(dec, i64);
    if (ht < 0) {
        const b: u8 = @intCast(@as(u64, @bitCast(ht)) & 0x7F);
        return switch (b) {
            0x70 => .{ .rt = .funcref, .meta = .{ .nullable = nullable, .kind = .abs_func } },
            0x73 => .{ .rt = .funcref, .meta = .{ .nullable = nullable, .kind = .abs_nofunc } },
            0x6F => .{ .rt = .externref, .meta = .{ .nullable = nullable, .kind = .abs_extern } },
            0x72 => .{ .rt = .externref, .meta = .{ .nullable = nullable, .kind = .abs_noextern } },
            0x6E => .{ .rt = .anyref, .meta = .{ .nullable = nullable, .kind = .abs_any } },
            0x71 => .{ .rt = .anyref, .meta = .{ .nullable = nullable, .kind = .abs_none } },
            0x68 => .{ .rt = .contref, .meta = .{ .nullable = nullable, .kind = .abs_cont } },
            0x74 => .{ .rt = .anyref, .meta = .{ .nullable = nullable, .kind = .abs_noexn } },
            0x6D => .{ .rt = .eqref, .meta = .{ .nullable = nullable, .kind = .abs_eq } },
            0x6C => .{ .rt = .i31ref, .meta = .{ .nullable = nullable, .kind = .abs_i31 } },
            0x6B => .{ .rt = .structref, .meta = .{ .nullable = nullable, .kind = .abs_struct } },
            0x6A => .{ .rt = .arrayref, .meta = .{ .nullable = nullable, .kind = .abs_array } },
            0x69 => .{ .rt = .anyref, .meta = .{ .nullable = nullable, .kind = .abs_exn } },
            else => error.MalformedSection,
        };
    }
    if (ht > std.math.maxInt(u32)) return error.MalformedSection;
    const idx: u32 = @intCast(ht);
    var rt: types.RefType = .funcref;
    if (@hasField(@TypeOf(dec.*), "module_types") and idx < dec.module_types.len) {
        rt = switch (dec.module_types[idx].def) {
            .func => .funcref,
            .struct_type => .structref,
            .array => .arrayref,
        };
    }
    return .{
        .rt = rt,
        .meta = .{ .nullable = nullable, .kind = .concrete, .type_idx = idx },
    };
}

pub fn readHeapType(dec: anytype) WasmError!types.RefType {
    return (try readHeapTypeEx(dec, true)).rt;
}

pub fn readRefTypeEx(dec: anytype) WasmError!RefTypeEx {
    const byte = try readByte(dec);
    return switch (byte) {
        0x70 => .{ .rt = .funcref, .meta = .{ .nullable = true, .kind = .abs_func } },
        0x73 => .{ .rt = .funcref, .meta = .{ .nullable = true, .kind = .abs_nofunc } },
        0x6F => .{ .rt = .externref, .meta = .{ .nullable = true, .kind = .abs_extern } },
        0x72 => .{ .rt = .externref, .meta = .{ .nullable = true, .kind = .abs_noextern } },
        0x6E => .{ .rt = .anyref, .meta = .{ .nullable = true, .kind = .abs_any } },
        0x71 => .{ .rt = .anyref, .meta = .{ .nullable = true, .kind = .abs_none } },
        0x68 => .{ .rt = .contref, .meta = .{ .nullable = true, .kind = .abs_cont } },
        0x74 => .{ .rt = .anyref, .meta = .{ .nullable = true, .kind = .abs_noexn } },
        0x6D => .{ .rt = .eqref, .meta = .{ .nullable = true, .kind = .abs_eq } },
        0x6C => .{ .rt = .i31ref, .meta = .{ .nullable = true, .kind = .abs_i31 } },
        0x6B => .{ .rt = .structref, .meta = .{ .nullable = true, .kind = .abs_struct } },
        0x6A => .{ .rt = .arrayref, .meta = .{ .nullable = true, .kind = .abs_array } },
        0x69 => .{ .rt = .anyref, .meta = .{ .nullable = true, .kind = .abs_exn } },
        0x63 => try readHeapTypeEx(dec, true),
        0x64 => try readHeapTypeEx(dec, false),
        else => error.MalformedSection,
    };
}

pub fn readRefType(dec: anytype) WasmError!types.RefType {
    return (try readRefTypeEx(dec)).rt;
}

pub fn readValTypeEx(dec: anytype) WasmError!ValTypeEx {
    const byte = try readByte(dec);
    return switch (byte) {
        0x7F => .{ .vt = .i32, .meta = .{} },
        0x7E => .{ .vt = .i64, .meta = .{} },
        0x7D => .{ .vt = .f32, .meta = .{} },
        0x7C => .{ .vt = .f64, .meta = .{} },
        0x7B => .{ .vt = .v128, .meta = .{} },
        0x70 => .{ .vt = .funcref, .meta = .{ .nullable = true, .kind = .abs_func } },
        0x73 => .{ .vt = .funcref, .meta = .{ .nullable = true, .kind = .abs_nofunc } },
        0x6F => .{ .vt = .externref, .meta = .{ .nullable = true, .kind = .abs_extern } },
        0x72 => .{ .vt = .externref, .meta = .{ .nullable = true, .kind = .abs_noextern } },
        0x6E => .{ .vt = .anyref, .meta = .{ .nullable = true, .kind = .abs_any } },
        0x71 => .{ .vt = .anyref, .meta = .{ .nullable = true, .kind = .abs_none } },
        0x68 => .{ .vt = .contref, .meta = .{ .nullable = true, .kind = .abs_cont } },
        0x74 => .{ .vt = .anyref, .meta = .{ .nullable = true, .kind = .abs_noexn } },
        0x6D => .{ .vt = .eqref, .meta = .{ .nullable = true, .kind = .abs_eq } },
        0x6C => .{ .vt = .i31ref, .meta = .{ .nullable = true, .kind = .abs_i31 } },
        0x6B => .{ .vt = .structref, .meta = .{ .nullable = true, .kind = .abs_struct } },
        0x6A => .{ .vt = .arrayref, .meta = .{ .nullable = true, .kind = .abs_array } },
        0x69 => .{ .vt = .anyref, .meta = .{ .nullable = true, .kind = .abs_exn } },
        0x63 => blk: {
            const ex = try readHeapTypeEx(dec, true);
            break :blk .{ .vt = ex.rt.toValType(), .meta = ex.meta };
        },
        0x64 => blk: {
            const ex = try readHeapTypeEx(dec, false);
            break :blk .{ .vt = ex.rt.toValType(), .meta = ex.meta };
        },
        else => error.MalformedSection,
    };
}

pub fn readValType(dec: anytype) WasmError!types.ValType {
    return (try readValTypeEx(dec)).vt;
}

pub fn readStorageTypeEx(dec: anytype) WasmError!struct { storage: types.StorageType, meta: types.RefMeta } {
    const peek = try readByte(dec);
    dec.pos -= 1;
    return switch (peek) {
        0x78 => blk: {
            _ = try readByte(dec);
            break :blk .{ .storage = .i8, .meta = .{} };
        },
        0x77 => blk: {
            _ = try readByte(dec);
            break :blk .{ .storage = .i16, .meta = .{} };
        },
        else => blk: {
            const vx = try readValTypeEx(dec);
            break :blk .{ .storage = .{ .val = vx.vt }, .meta = vx.meta };
        },
    };
}

pub fn readStorageType(dec: anytype) WasmError!types.StorageType {
    return (try readStorageTypeEx(dec)).storage;
}

pub fn readFieldType(dec: anytype) WasmError!types.FieldType {
    const stx = try readStorageTypeEx(dec);
    const mut_byte = try readByte(dec);
    if (mut_byte > 1) return error.MalformedSection;
    const mutable = mut_byte == 1;
    return .{ .storage = stx.storage, .mutable = mutable, .ref_meta = stx.meta };
}

pub fn readLimits(dec: anytype) WasmError!module.Limits {
    const flags = try readByte(dec);
    if ((flags & ~@as(u8, 7)) != 0) return error.MalformedSection;
    const has_max = (flags & 1) != 0;
    const is_shared = (flags & 2) != 0;
    const is_mem64 = (flags & 4) != 0;

    if (is_shared and !has_max) return error.MalformedSection;

    if (is_mem64) {
        const min = try readVarUint(dec, u64);
        const max: ?u64 = if (has_max) try readVarUint(dec, u64) else null;
        if (max) |mx| {
            if (mx < min) return error.MalformedSection;
        }
        const min_u32 = std.math.cast(u32, min) orelse return error.IntegerOverflow;
        const max_u32 = if (max) |mx| std.math.cast(u32, mx) orelse return error.IntegerOverflow else null;
        return .{ .min = min_u32, .max = max_u32, .is_64 = true, .shared = is_shared };
    } else {
        const min = try readVarUint(dec, u32);
        const max: ?u32 = if (has_max) try readVarUint(dec, u32) else null;
        if (max) |mx| {
            if (mx < min) return error.MalformedSection;
        }
        return .{ .min = min, .max = max, .is_64 = false, .shared = is_shared };
    }
}

pub fn readTableType(dec: anytype) WasmError!module.TableType {
    const rtx = try readRefTypeEx(dec);
    const limits = try readLimits(dec);
    // WebAssembly threads only permits shared limits on memories, not tables.
    if (limits.shared) return error.MalformedSection;
    return .{ .ref_type = rtx.rt, .limits = limits, .ref_meta = rtx.meta };
}

pub fn readMemoryType(dec: anytype) WasmError!module.MemoryType {
    const limits = try readLimits(dec);
    return .{ .limits = limits };
}

pub fn readGlobalType(dec: anytype) WasmError!module.GlobalType {
    const vtx = try readValTypeEx(dec);
    const mut_byte = try readByte(dec);
    const mutable = switch (mut_byte) {
        0x00 => false,
        0x01 => true,
        else => return error.MalformedSection,
    };
    return .{ .val_type = vtx.vt, .mutable = mutable, .ref_meta = vtx.meta };
}

pub fn readInitExprAlloc(dec: anytype, allocator: std.mem.Allocator) WasmError![]const u8 {
    const start_pos = dec.pos;
    var depth: u32 = 1;

    while (depth > 0) {
        const byte = try readByte(dec);
        switch (byte) {
            0x0B => {
                depth -= 1;
            },
            0x02, 0x03, 0x04, 0x06 => {
                depth += 1;
            },
            0x41, 0x42, 0x23, 0xD2 => {
                _ = try readVarInt(dec, i64);
            },
            0x43 => {
                if (dec.pos + 4 > dec.data.len) return error.UnexpectedEOF;
                dec.pos += 4;
            },
            0x44 => {
                if (dec.pos + 8 > dec.data.len) return error.UnexpectedEOF;
                dec.pos += 8;
            },
            0xD0 => {
                _ = try readVarInt(dec, i64);
            },
            0xFB => {
                const sub_op = try readVarUint(dec, u32);
                switch (sub_op) {
                    0x00, 0x01, 0x06, 0x07, 0x10 => {
                        _ = try readVarUint(dec, u32);
                    },
                    0x08, 0x09, 0x0A, 0x11, 0x12, 0x13 => {
                        _ = try readVarUint(dec, u32);
                        _ = try readVarUint(dec, u32);
                    },
                    0x1A, 0x1B, 0x1C, 0x28 => {},
                    else => return error.MalformedSection,
                }
            },
            0xFD => {
                const op2 = try readVarUint(dec, u32);
                if (op2 == 0x0C) {
                    if (dec.pos + 16 > dec.data.len) return error.UnexpectedEOF;
                    dec.pos += 16;
                }
            },
            0x6A, 0x6B, 0x6C, 0x7C, 0x7D, 0x7E => {},
            0x1D...0x1F, 0xC5...0xCF, 0xD7...0xDF, 0xE0...0xFA, 0xFF => return error.MalformedSection,
            else => {},
        }
        if (dec.pos - start_pos > 1024) {
            return error.MalformedSection;
        }
    }

    const len = dec.pos - start_pos;
    const expr_bytes = dec.data[start_pos .. start_pos + len];
    return allocator.dupe(u8, expr_bytes) catch return error.OutOfMemory;
}
