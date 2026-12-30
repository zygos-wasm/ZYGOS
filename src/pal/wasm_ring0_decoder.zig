const std = @import("std");

pub const WasmValType = enum(u8) {
    i32 = 0x7F,
    i64 = 0x7E,
    f32 = 0x7D,
    f64 = 0x7C,
    v128 = 0x7B,
    funcref = 0x70,
    externref = 0x6F,
};

pub const WasmValue = union(enum) {
    i32: i32,
    i64: i64 align(16),
    f32: f32,
    f64: f64,

    pub fn asI32(self: WasmValue) WasmError!i32 {
        return switch (self) {
            .i32 => |v| v,
            else => error.TypeMismatch,
        };
    }

    pub fn asI64(self: WasmValue) WasmError!i64 {
        return switch (self) {
            .i64 => |v| v,
            else => error.TypeMismatch,
        };
    }

    pub fn asF32(self: WasmValue) WasmError!f32 {
        return switch (self) {
            .f32 => |v| v,
            else => error.TypeMismatch,
        };
    }

    pub fn asF64(self: WasmValue) WasmError!f64 {
        return switch (self) {
            .f64 => |v| v,
            else => error.TypeMismatch,
        };
    }
};

comptime {
    if (@sizeOf(WasmValue) != 16) @compileError("WasmValue must remain 16 bytes");
}

pub const WasmError = error{
    InvalidMagic,
    InvalidVersion,
    TruncatedSection,
    MalformedLeb128,
    ExportNotFound,
    FunctionNotFound,
    StackOverflow,
    StackUnderflow,
    DivisionByZero,
    IntegerOverflow,
    MemoryOutOfBounds,
    Trap,
    UnsupportedOpcode,
    TypeMismatch,
    IndirectCallTypeMismatch,
    UndefinedElement,
    InvalidModule,
    InvalidConversionToInteger,
};

pub fn readVarUint32(bytes: []const u8, pos: *usize) !u32 {
    var result: u32 = 0;
    var shift: u6 = 0;
    while (pos.* < bytes.len) {
        const byte = bytes[pos.*];
        pos.* += 1;
        if (shift < 32) {
            result |= @as(u32, byte & 0x7F) << @as(u5, @truncate(shift));
        }
        if ((byte & 0x80) == 0) return result;
        shift += 7;
        if (shift >= 35) return error.MalformedLeb128;
    }
    return error.TruncatedSection;
}

pub fn readVarInt32(bytes: []const u8, pos: *usize) !i32 {
    var result: i32 = 0;
    var shift: u6 = 0;
    var byte: u8 = 0;
    while (pos.* < bytes.len) {
        byte = bytes[pos.*];
        pos.* += 1;
        if (shift < 32) {
            result |= @as(i32, byte & 0x7F) << @as(u5, @truncate(shift));
        }
        shift += 7;
        if ((byte & 0x80) == 0) {
            if (shift < 32 and (byte & 0x40) != 0) {
                result |= ~@as(i32, 0) << @as(u5, @truncate(shift));
            }
            return result;
        }
        if (shift >= 35) return error.MalformedLeb128;
    }
    return error.TruncatedSection;
}

pub fn readVarUint64(bytes: []const u8, pos: *usize) !u64 {
    var result: u64 = 0;
    var shift: u7 = 0;
    while (pos.* < bytes.len) {
        const byte = bytes[pos.*];
        pos.* += 1;
        if (shift == 63) {
            if (byte > 0x01) return error.MalformedLeb128;
            result |= @as(u64, byte) << 63;
            return result;
        }
        result |= @as(u64, byte & 0x7F) << @as(u6, @intCast(shift));
        if ((byte & 0x80) == 0) return result;
        shift += 7;
    }
    return error.TruncatedSection;
}

pub fn readVarInt64(bytes: []const u8, pos: *usize) !i64 {
    var result: u64 = 0;
    var shift: u7 = 0;
    while (pos.* < bytes.len) {
        const byte = bytes[pos.*];
        pos.* += 1;
        if (shift == 63) {
            // Only 0x00 and 0x7F are valid sign-extended terminating bytes at bit 63.
            if (byte != 0x00 and byte != 0x7F) return error.MalformedLeb128;
            if (byte == 0x7F) result |= @as(u64, 1) << 63;
            return @bitCast(result);
        }
        result |= @as(u64, byte & 0x7F) << @as(u6, @intCast(shift));
        shift += 7;
        if ((byte & 0x80) == 0) {
            if ((byte & 0x40) != 0) {
                result |= ~@as(u64, 0) << @as(u6, @intCast(shift));
            }
            return @bitCast(result);
        }
    }
    return error.TruncatedSection;
}

pub const MAX_STACK: usize = 128;
pub const MAX_LOCALS: usize = 32;

pub const WasmFunction = struct {
    type_idx: u32,
    code: []const u8,
};

pub const WasmModule = struct {
    raw: []const u8,

    pub fn init(raw: []const u8) !WasmModule {
        if (raw.len < 8) return error.InvalidMagic;
        if (!std.mem.eql(u8, raw[0..4], "\x00asm")) return error.InvalidMagic;
        const ver = std.mem.readInt(u32, raw[4..8], .little);
        if (ver != 1) return error.InvalidVersion;
        return .{ .raw = raw };
    }

    fn skipLimits(bytes: []const u8, pos: *usize, sec_end: usize) !void {
        if (pos.* >= sec_end) return error.TruncatedSection;
        const flags = bytes[pos.*];
        pos.* += 1;
        _ = try readVarUint32(bytes, pos);
        if ((flags & 1) != 0) {
            _ = try readVarUint32(bytes, pos);
        }
        if (pos.* > sec_end) return error.TruncatedSection;
    }

    pub fn countImportedFunctions(self: *const WasmModule) !u32 {
        var pos: usize = 8;
        while (pos < self.raw.len) {
            if (self.raw.len - pos < 2) return error.TruncatedSection;
            const sec_id = self.raw[pos];
            pos += 1;
            const sec_len = try readVarUint32(self.raw, &pos);
            if (sec_len > self.raw.len - pos) return error.TruncatedSection;
            const sec_end = pos + sec_len;

            if (sec_id == 2) { // Import Section
                var imported_funcs: u32 = 0;
                const count = try readVarUint32(self.raw, &pos);
                var i: u32 = 0;
                while (i < count and pos < sec_end) : (i += 1) {
                    const mod_len = try readVarUint32(self.raw, &pos);
                    if (mod_len > sec_end - pos) return error.TruncatedSection;
                    pos += mod_len;
                    const name_len = try readVarUint32(self.raw, &pos);
                    if (name_len > sec_end - pos) return error.TruncatedSection;
                    pos += name_len;
                    if (pos >= sec_end) return error.TruncatedSection;
                    const kind = self.raw[pos];
                    pos += 1;
                    switch (kind) {
                        0 => { // func
                            _ = try readVarUint32(self.raw, &pos);
                            imported_funcs += 1;
                        },
                        1 => { // table
                            if (pos >= sec_end) return error.TruncatedSection;
                            pos += 1;
                            try skipLimits(self.raw, &pos, sec_end);
                        },
                        2 => { // memory
                            try skipLimits(self.raw, &pos, sec_end);
                        },
                        3 => { // global
                            if (sec_end - pos < 2) return error.TruncatedSection;
                            pos += 2;
                        },
                        else => return error.TruncatedSection,
                    }
                }
                return imported_funcs;
            }
            pos = sec_end;
        }
        return 0;
    }

    pub fn findExport(self: *const WasmModule, name: []const u8) !u32 {
        var pos: usize = 8;
        while (pos < self.raw.len) {
            if (self.raw.len - pos < 2) return error.TruncatedSection;
            const sec_id = self.raw[pos];
            pos += 1;
            const sec_len = try readVarUint32(self.raw, &pos);
            if (sec_len > self.raw.len - pos) return error.TruncatedSection;
            const sec_end = pos + sec_len;

            if (sec_id == 7) { // Export Section
                const count = try readVarUint32(self.raw, &pos);
                var i: u32 = 0;
                while (i < count and pos < sec_end) : (i += 1) {
                    const name_len = try readVarUint32(self.raw, &pos);
                    if (name_len > sec_end - pos) return error.TruncatedSection;
                    const exp_name = self.raw[pos .. pos + name_len];
                    pos += name_len;
                    if (pos >= sec_end) return error.TruncatedSection;
                    const kind = self.raw[pos];
                    pos += 1;
                    const func_idx = try readVarUint32(self.raw, &pos);
                    if (kind == 0 and std.mem.eql(u8, exp_name, name)) {
                        return func_idx;
                    }
                }
            }
            pos = sec_end;
        }
        return error.ExportNotFound;
    }

    pub fn getFunctionCode(self: *const WasmModule, func_idx: u32) ![]const u8 {
        const num_imported = try self.countImportedFunctions();
        if (func_idx < num_imported) return error.FunctionNotFound;
        const local_idx = func_idx - num_imported;

        var pos: usize = 8;
        while (pos < self.raw.len) {
            if (self.raw.len - pos < 2) return error.TruncatedSection;
            const sec_id = self.raw[pos];
            pos += 1;
            const sec_len = try readVarUint32(self.raw, &pos);
            if (sec_len > self.raw.len - pos) return error.TruncatedSection;
            const sec_end = pos + sec_len;

            if (sec_id == 10) { // Code Section
                const count = try readVarUint32(self.raw, &pos);
                if (local_idx >= count) return error.FunctionNotFound;
                var i: u32 = 0;
                while (i < count and pos < sec_end) : (i += 1) {
                    const body_size = try readVarUint32(self.raw, &pos);
                    if (body_size > sec_end - pos) return error.TruncatedSection;
                    const body_end = pos + body_size;
                    if (i == local_idx) {
                        return self.raw[pos..body_end];
                    }
                    pos = body_end;
                }
            }
            pos = sec_end;
        }
        return error.FunctionNotFound;
    }

    pub const FunctionSignature = struct {
        params: u32 = 0,
        results: u32 = 0,
        param_types: []const u8 = &.{},
        result_types: []const u8 = &.{},

        pub fn eql(self: FunctionSignature, other: FunctionSignature) bool {
            return std.mem.eql(u8, self.param_types, other.param_types) and
                std.mem.eql(u8, self.result_types, other.result_types);
        }
    };

    pub fn getTypeSignatureByIndex(self: *const WasmModule, type_idx: u32) !FunctionSignature {
        var pos: usize = 8;
        while (pos < self.raw.len) {
            if (self.raw.len - pos < 2) return error.TruncatedSection;
            const sec_id = self.raw[pos];
            pos += 1;
            const sec_len = try readVarUint32(self.raw, &pos);
            if (sec_len > self.raw.len - pos) return error.TruncatedSection;
            const sec_end = pos + sec_len;
            if (sec_id == 1) { // Type Section
                const count = try readVarUint32(self.raw, &pos);
                var i: u32 = 0;
                while (i < count and pos < sec_end) : (i += 1) {
                    if (pos >= sec_end or self.raw[pos] != 0x60) return error.TruncatedSection;
                    pos += 1;
                    const p_cnt = try readVarUint32(self.raw, &pos);
                    if (p_cnt > sec_end - pos) return error.TruncatedSection;
                    const p_types = self.raw[pos .. pos + p_cnt];
                    pos += p_cnt;
                    const r_cnt = try readVarUint32(self.raw, &pos);
                    if (r_cnt > sec_end - pos) return error.TruncatedSection;
                    const r_types = self.raw[pos .. pos + r_cnt];
                    pos += r_cnt;
                    if (i == type_idx) return .{
                        .params = p_cnt,
                        .results = r_cnt,
                        .param_types = p_types,
                        .result_types = r_types,
                    };
                }
            }
            pos = sec_end;
        }
        return error.FunctionNotFound;
    }

    pub fn getFunctionSignature(self: *const WasmModule, func_idx: u32) !FunctionSignature {
        const num_imported = try self.countImportedFunctions();
        if (func_idx < num_imported) return error.FunctionNotFound;
        const local_idx = func_idx - num_imported;

        var target_type_idx: ?u32 = null;
        var pos: usize = 8;
        while (pos < self.raw.len) {
            if (self.raw.len - pos < 2) return error.TruncatedSection;
            const sec_id = self.raw[pos];
            pos += 1;
            const sec_len = try readVarUint32(self.raw, &pos);
            if (sec_len > self.raw.len - pos) return error.TruncatedSection;
            const sec_end = pos + sec_len;
            if (sec_id == 3) { // Function Section
                const count = try readVarUint32(self.raw, &pos);
                if (local_idx >= count) return error.FunctionNotFound;
                var i: u32 = 0;
                while (i < count and pos < sec_end) : (i += 1) {
                    const tidx = try readVarUint32(self.raw, &pos);
                    if (i == local_idx) {
                        target_type_idx = tidx;
                        break;
                    }
                }
                break;
            }
            pos = sec_end;
        }
        const type_idx = target_type_idx orelse return error.FunctionNotFound;
        return try self.getTypeSignatureByIndex(type_idx);
    }
};
