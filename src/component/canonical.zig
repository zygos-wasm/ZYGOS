const std = @import("std");
const component = @import("../component.zig");
const types = @import("../types.zig");
const wasi_canon = @import("../wasi/canonical_abi.zig").CanonicalAbi;
const Value = types.Value;
const ValType = types.ValType;
const ComponentType = component.ComponentType;

/// Canonical ABI Coercions, String Lift/Lower (UTF-8 / UTF-16 / Latin1+UTF-16), and Register Argument Flattening
pub const CanonicalAbi = struct {
    pub const MaxFlatParams: usize = 16;
    pub const MaxFlatResults: usize = 1;
    pub const ComponentValue = wasi_canon.ComponentValue;

    pub const StringEncoding = enum {
        utf8,
        utf16,
        latin1_utf16,
    };

    fn joinValType(a: ValType, b: ValType) ValType {
        if (a == b) return a;
        if ((a == .i32 and b == .f32) or (a == .f32 and b == .i32)) return .i32;
        return .i64;
    }

    fn mergeVariantPayload(joined: *std.ArrayList(ValType), case_flat: []const ValType, allocator: std.mem.Allocator) !void {
        for (case_flat, 0..) |vt, idx| {
            if (idx < joined.items.len) {
                joined.items[idx] = joinValType(joined.items[idx], vt);
            } else {
                try joined.append(allocator, vt);
            }
        }
    }

    /// Flattens a ComponentType into Core Wasm ValTypes for register parameter passing.
    /// Applies Canonical ABI spill to linear memory (`i32` pointer) when total flat params > `MaxFlatParams`.
    pub fn flattenType(comp_type: ComponentType, out_types: *std.ArrayList(ValType), allocator: std.mem.Allocator) !void {
        try flattenTypeWithLimit(comp_type, out_types, allocator, MaxFlatParams);
    }

    /// Flattens a ComponentType as a function result, applying `MaxFlatResults = 1` spill to `i32`.
    pub fn flattenResultType(comp_type: ComponentType, out_types: *std.ArrayList(ValType), allocator: std.mem.Allocator) !void {
        try flattenTypeWithLimit(comp_type, out_types, allocator, MaxFlatResults);
    }

    /// Flattens an entire parameter list, spilling to a single `i32` linear memory pointer if total > `MaxFlatParams`.
    pub fn flattenParams(params: []const ComponentType, out_types: *std.ArrayList(ValType), allocator: std.mem.Allocator) !void {
        var tmp = std.ArrayList(ValType).empty;
        defer tmp.deinit(allocator);
        for (params) |pt| {
            try flattenTypeDepth(pt, &tmp, allocator, 0);
            if (tmp.items.len > MaxFlatParams) {
                out_types.clearRetainingCapacity();
                try out_types.append(allocator, .i32);
                return;
            }
        }
        const total = std.math.add(usize, out_types.items.len, tmp.items.len) catch std.math.maxInt(usize);
        if (total > MaxFlatParams) {
            out_types.clearRetainingCapacity();
            try out_types.append(allocator, .i32);
        } else {
            try out_types.appendSlice(allocator, tmp.items);
        }
    }

    /// Flattens an entire result list, spilling to a single `i32` linear memory pointer if total > `MaxFlatResults`.
    pub fn flattenResults(results: []const ComponentType, out_types: *std.ArrayList(ValType), allocator: std.mem.Allocator) !void {
        var tmp = std.ArrayList(ValType).empty;
        defer tmp.deinit(allocator);
        for (results) |rt| {
            try flattenTypeDepth(rt, &tmp, allocator, 0);
            if (tmp.items.len > MaxFlatResults) {
                out_types.clearRetainingCapacity();
                try out_types.append(allocator, .i32);
                return;
            }
        }
        const total = std.math.add(usize, out_types.items.len, tmp.items.len) catch std.math.maxInt(usize);
        if (total > MaxFlatResults) {
            out_types.clearRetainingCapacity();
            try out_types.append(allocator, .i32);
        } else {
            try out_types.appendSlice(allocator, tmp.items);
        }
    }

    fn flattenTypeWithLimit(
        comp_type: ComponentType,
        out_types: *std.ArrayList(ValType),
        allocator: std.mem.Allocator,
        max_flat: usize,
    ) !void {
        var tmp = std.ArrayList(ValType).empty;
        defer tmp.deinit(allocator);

        try flattenTypeDepth(comp_type, &tmp, allocator, 0);

        const total = std.math.add(usize, out_types.items.len, tmp.items.len) catch std.math.maxInt(usize);
        if (total > max_flat) {
            out_types.clearRetainingCapacity();
            try out_types.append(allocator, .i32);
        } else {
            try out_types.appendSlice(allocator, tmp.items);
        }
    }

    fn flattenTypeDepth(comp_type: ComponentType, out_types: *std.ArrayList(ValType), allocator: std.mem.Allocator, depth: usize) !void {
        if (depth > 64) return error.TypeNestingTooDeep;
        switch (comp_type) {
            .primitive => |p| switch (p) {
                .bool, .s8, .u8, .s16, .u16, .s32, .u32, .char => try out_types.append(allocator, .i32),
                .s64, .u64 => try out_types.append(allocator, .i64),
                .float32 => try out_types.append(allocator, .f32),
                .float64 => try out_types.append(allocator, .f64),
                .string => {
                    // String flattens to ptr (i32) + len (i32)
                    try out_types.append(allocator, .i32);
                    try out_types.append(allocator, .i32);
                },
            },
            .own, .borrow => try out_types.append(allocator, .i32),
            .record => |r| {
                for (r.fields) |f| {
                    try flattenTypeDepth(f.type, out_types, allocator, depth + 1);
                }
            },
            .tuple => |t| {
                for (t.fields) |field_type| {
                    try flattenTypeDepth(field_type, out_types, allocator, depth + 1);
                }
            },
            .option => |opt| {
                // Option flattens to discriminant (i32) + flattened inner
                try out_types.append(allocator, .i32);
                try flattenTypeDepth(opt.inner.*, out_types, allocator, depth + 1);
            },
            .list => {
                // List flattens to ptr (i32) + len (i32)
                try out_types.append(allocator, .i32);
                try out_types.append(allocator, .i32);
            },
            .flags => |f| {
                const words = if (f.names.len == 0) 0 else (f.names.len + 31) / 32;
                try out_types.appendNTimes(allocator, .i32, words);
            },
            .@"enum" => try out_types.append(allocator, .i32),
            .variant => |v| {
                try out_types.append(allocator, .i32);
                var joined = std.ArrayList(ValType).empty;
                defer joined.deinit(allocator);
                for (v.cases) |c| {
                    if (c.type) |ct| {
                        var case_flat = std.ArrayList(ValType).empty;
                        defer case_flat.deinit(allocator);
                        try flattenTypeDepth(ct, &case_flat, allocator, depth + 1);
                        try mergeVariantPayload(&joined, case_flat.items, allocator);
                    }
                }
                try out_types.appendSlice(allocator, joined.items);
            },
            .result => |res| {
                try out_types.append(allocator, .i32);
                var joined = std.ArrayList(ValType).empty;
                defer joined.deinit(allocator);
                if (res.ok) |ok_t| {
                    var ok_flat = std.ArrayList(ValType).empty;
                    defer ok_flat.deinit(allocator);
                    try flattenTypeDepth(ok_t.*, &ok_flat, allocator, depth + 1);
                    try mergeVariantPayload(&joined, ok_flat.items, allocator);
                }
                if (res.err) |err_t| {
                    var err_flat = std.ArrayList(ValType).empty;
                    defer err_flat.deinit(allocator);
                    try flattenTypeDepth(err_t.*, &err_flat, allocator, depth + 1);
                    try mergeVariantPayload(&joined, err_flat.items, allocator);
                }
                try out_types.appendSlice(allocator, joined.items);
            },
        }
    }

    /// Validates UTF-8 string encoding zero-copy
    pub fn validateUtf8(bytes: []const u8) bool {
        return std.unicode.utf8ValidateSlice(bytes);
    }

    /// Performs zero-copy string Lift from WebAssembly memory offset
    pub fn liftString(memory: []const u8, ptr: u32, len: u32) ![]const u8 {
        const start = @as(usize, ptr);
        const res = @addWithOverflow(start, @as(usize, len));
        if (res[1] != 0 or res[0] > memory.len) return error.MemoryOutOfBounds;
        const end = res[0];

        const slice = memory[start..end];
        if (!validateUtf8(slice)) return error.InvalidUtf8String;

        return slice;
    }

    /// Lower UTF-8 validated string into WebAssembly memory offset
    pub fn lowerString(memory: []u8, ptr: u32, str: []const u8) !u32 {
        if (!validateUtf8(str)) return error.InvalidUtf8String;
        const len_u32 = std.math.cast(u32, str.len) orelse return error.StringTooLarge;

        const start = @as(usize, ptr);
        const end = std.math.add(usize, start, str.len) catch return error.MemoryOutOfBounds;
        if (end > memory.len) return error.MemoryOutOfBounds;

        @memcpy(memory[start..end], str);
        return len_u32;
    }

    /// Validates well-formed UTF-16 code units (rejects unpaired surrogates).
    pub fn validateUtf16(code_units: []const u16) bool {
        var i: usize = 0;
        while (i < code_units.len) {
            const cu = code_units[i];
            if (std.unicode.utf16IsHighSurrogate(cu)) {
                if (i + 1 >= code_units.len or !std.unicode.utf16IsLowSurrogate(code_units[i + 1])) {
                    return false;
                }
                i += 2;
            } else if (std.unicode.utf16IsLowSurrogate(cu)) {
                return false;
            } else {
                i += 1;
            }
        }
        return true;
    }

    /// Lifts a UTF-16LE string from guest linear memory and transcodes it to owned UTF-8.
    pub fn liftStringUtf16(allocator: std.mem.Allocator, memory: []const u8, ptr: u32, code_units_len: u32) ![]u8 {
        if (ptr % 2 != 0) return error.MisalignedGuestPointer;
        const byte_len = std.math.mul(usize, code_units_len, 2) catch return error.MemoryOutOfBounds;
        const start: usize = ptr;
        const end = std.math.add(usize, start, byte_len) catch return error.MemoryOutOfBounds;
        if (end > memory.len) return error.MemoryOutOfBounds;
        if (code_units_len == 0) return try allocator.dupe(u8, "");

        const code_units = try allocator.alloc(u16, code_units_len);
        defer allocator.free(code_units);
        for (0..code_units_len) |i| {
            code_units[i] = std.mem.readInt(u16, memory[start + i * 2 ..][0..2], .little);
        }
        if (!validateUtf16(code_units)) return error.InvalidUtf16String;
        return std.unicode.utf16LeToUtf8Alloc(allocator, code_units) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidUtf16String,
        };
    }

    /// Lowers a UTF-8 string into guest linear memory encoded as UTF-16LE, returning code unit count.
    pub fn lowerStringUtf16(memory: []u8, ptr: u32, utf8_str: []const u8) !u32 {
        if (!validateUtf8(utf8_str)) return error.InvalidUtf8String;
        if (ptr % 2 != 0) return error.MisalignedGuestPointer;
        const code_units_len = std.unicode.calcUtf16LeLen(utf8_str) catch return error.InvalidUtf8String;
        const len_u32 = std.math.cast(u32, code_units_len) orelse return error.StringTooLarge;
        const byte_len = std.math.mul(usize, code_units_len, 2) catch return error.MemoryOutOfBounds;
        const start: usize = ptr;
        const end = std.math.add(usize, start, byte_len) catch return error.MemoryOutOfBounds;
        if (end > memory.len) return error.MemoryOutOfBounds;
        if (code_units_len == 0) return 0;

        var utf16_stack: [256]u16 = undefined;
        var out_idx: usize = 0;
        var it = std.unicode.Utf8View.initUnchecked(utf8_str).iterator();
        while (it.nextCodepoint()) |cp| {
            if (cp <= 0xFFFF) {
                utf16_stack[0] = @intCast(cp);
                std.mem.writeInt(u16, memory[start + out_idx * 2 ..][0..2], utf16_stack[0], .little);
                out_idx += 1;
            } else {
                const adj = cp - 0x10000;
                const high: u16 = @intCast(0xD800 + (adj >> 10));
                const low: u16 = @intCast(0xDC00 + (adj & 0x3FF));
                std.mem.writeInt(u16, memory[start + out_idx * 2 ..][0..2], high, .little);
                std.mem.writeInt(u16, memory[start + (out_idx + 1) * 2 ..][0..2], low, .little);
                out_idx += 2;
            }
        }
        return len_u32;
    }

    /// Lifts a string from guest memory using Canonical ABI encoding rules (UTF-8, UTF-16, or Latin1+UTF-16).
    pub fn liftStringWithEncoding(
        allocator: std.mem.Allocator,
        memory: []const u8,
        ptr: u32,
        len_or_tagged: u32,
        encoding: StringEncoding,
    ) ![]u8 {
        switch (encoding) {
            .utf8 => {
                const slice = try liftString(memory, ptr, len_or_tagged);
                return try allocator.dupe(u8, slice);
            },
            .utf16 => return try liftStringUtf16(allocator, memory, ptr, len_or_tagged),
            .latin1_utf16 => {
                const is_utf16 = (len_or_tagged & 0x8000_0000) != 0;
                const count = len_or_tagged & 0x7FFF_FFFF;
                if (is_utf16) {
                    return try liftStringUtf16(allocator, memory, ptr, count);
                }
                const start: usize = ptr;
                const end = std.math.add(usize, start, count) catch return error.MemoryOutOfBounds;
                if (end > memory.len) return error.MemoryOutOfBounds;
                var utf8_out = std.ArrayList(u8).empty;
                errdefer utf8_out.deinit(allocator);
                for (memory[start..end]) |b| {
                    var enc_buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(b, &enc_buf) catch return error.InvalidUtf8String;
                    try utf8_out.appendSlice(allocator, enc_buf[0..n]);
                }
                return utf8_out.toOwnedSlice(allocator);
            },
        }
    }

    /// Lowers a UTF-8 string into guest memory using Canonical ABI encoding rules, returning length/tagged length.
    pub fn lowerStringWithEncoding(
        memory: []u8,
        ptr: u32,
        utf8_str: []const u8,
        encoding: StringEncoding,
    ) !u32 {
        switch (encoding) {
            .utf8 => return try lowerString(memory, ptr, utf8_str),
            .utf16 => return try lowerStringUtf16(memory, ptr, utf8_str),
            .latin1_utf16 => {
                if (!validateUtf8(utf8_str)) return error.InvalidUtf8String;
                var all_latin1 = true;
                var latin1_len: usize = 0;
                var it = std.unicode.Utf8View.initUnchecked(utf8_str).iterator();
                while (it.nextCodepoint()) |cp| {
                    if (cp > 0xFF) {
                        all_latin1 = false;
                        break;
                    }
                    latin1_len += 1;
                }
                if (all_latin1) {
                    const len_u32 = std.math.cast(u32, latin1_len) orelse return error.StringTooLarge;
                    if (len_u32 > 0x7FFF_FFFF) return error.StringTooLarge;
                    const start: usize = ptr;
                    const end = std.math.add(usize, start, latin1_len) catch return error.MemoryOutOfBounds;
                    if (end > memory.len) return error.MemoryOutOfBounds;
                    var w_it = std.unicode.Utf8View.initUnchecked(utf8_str).iterator();
                    var idx: usize = 0;
                    while (w_it.nextCodepoint()) |cp| {
                        memory[start + idx] = @intCast(cp);
                        idx += 1;
                    }
                    return len_u32;
                }
                const cu_len = try lowerStringUtf16(memory, ptr, utf8_str);
                if (cu_len > 0x7FFF_FFFF) return error.StringTooLarge;
                return cu_len | 0x8000_0000;
            },
        }
    }

    /// Lowers a scalar or flat ComponentValue into core register values.
    pub fn lowerFlatValue(
        comp_type: ComponentType,
        val: ComponentValue,
        out_vals: *std.ArrayList(Value),
        allocator: std.mem.Allocator,
    ) !void {
        switch (comp_type) {
            .primitive => |p| {
                if (val != .primitive) return error.CanonicalTypeMismatch;
                switch (p) {
                    .bool => try out_vals.append(allocator, .{ .i32 = if (val.primitive.bool) 1 else 0 }),
                    .s8 => try out_vals.append(allocator, .{ .i32 = @as(i32, val.primitive.s8) }),
                    .u8 => try out_vals.append(allocator, .{ .i32 = @as(i32, val.primitive.u8) }),
                    .s16 => try out_vals.append(allocator, .{ .i32 = @as(i32, val.primitive.s16) }),
                    .u16 => try out_vals.append(allocator, .{ .i32 = @as(i32, val.primitive.u16) }),
                    .s32 => try out_vals.append(allocator, .{ .i32 = val.primitive.s32 }),
                    .u32 => try out_vals.append(allocator, .{ .i32 = @bitCast(val.primitive.u32) }),
                    .s64 => try out_vals.append(allocator, .{ .i64 = val.primitive.s64 }),
                    .u64 => try out_vals.append(allocator, .{ .i64 = @bitCast(val.primitive.u64) }),
                    .float32 => try out_vals.append(allocator, .{ .f32 = val.primitive.float32 }),
                    .float64 => try out_vals.append(allocator, .{ .f64 = val.primitive.float64 }),
                    .char => try out_vals.append(allocator, .{ .i32 = @bitCast(val.primitive.char) }),
                    .string => return error.RequiresMemoryAllocation,
                }
            },
            .own, .borrow => {
                if (val != .primitive or val.primitive != .u32) return error.CanonicalTypeMismatch;
                try out_vals.append(allocator, .{ .i32 = @bitCast(val.primitive.u32) });
            },
            .@"enum" => {
                if (val != .@"enum") return error.CanonicalTypeMismatch;
                try out_vals.append(allocator, .{ .i32 = @bitCast(val.@"enum") });
            },
            .flags => |f| {
                if (val != .flags or val.flags.len != f.names.len) return error.CanonicalTypeMismatch;
                const words = if (f.names.len == 0) 0 else (f.names.len + 31) / 32;
                for (0..words) |w| {
                    var word: u32 = 0;
                    for (0..32) |b| {
                        const bit_idx = w * 32 + b;
                        if (bit_idx < val.flags.len and val.flags[bit_idx]) {
                            word |= @as(u32, 1) << @intCast(b);
                        }
                    }
                    try out_vals.append(allocator, .{ .i32 = @bitCast(word) });
                }
            },
            .record => |r| {
                if (val != .record or val.record.len != r.fields.len) return error.CanonicalTypeMismatch;
                for (r.fields, 0..) |f, i| {
                    try lowerFlatValue(f.type, val.record[i], out_vals, allocator);
                }
            },
            .tuple => |t| {
                if (val != .record or val.record.len != t.fields.len) return error.CanonicalTypeMismatch;
                for (t.fields, 0..) |ft, i| {
                    try lowerFlatValue(ft, val.record[i], out_vals, allocator);
                }
            },
            .option => |o| {
                if (val != .option) return error.CanonicalTypeMismatch;
                if (val.option) |inner| {
                    try out_vals.append(allocator, .{ .i32 = 1 });
                    try lowerFlatValue(o.inner.*, inner.*, out_vals, allocator);
                } else {
                    try out_vals.append(allocator, .{ .i32 = 0 });
                    var dummy = std.ArrayList(ValType).empty;
                    defer dummy.deinit(allocator);
                    try flattenTypeDepth(o.inner.*, &dummy, allocator, 0);
                    for (dummy.items) |vt| {
                        try out_vals.append(allocator, switch (vt) {
                            .i32 => .{ .i32 = 0 },
                            .i64 => .{ .i64 = 0 },
                            .f32 => .{ .f32 = 0 },
                            .f64 => .{ .f64 = 0 },
                            else => .{ .i32 = 0 },
                        });
                    }
                }
            },
            else => return error.RequiresMemoryAllocation,
        }
    }

    /// Lifts a flat core value slice back into a ComponentValue (or reads spilled linear memory if `spilled`).
    pub fn liftFlatValue(
        comp_type: ComponentType,
        flat_vals: []const Value,
        consumed: *usize,
        allocator: std.mem.Allocator,
    ) !ComponentValue {
        switch (comp_type) {
            .primitive => |p| {
                if (flat_vals.len == 0) return error.EmptyCoreValueStack;
                consumed.* = 1;
                return switch (p) {
                    .bool => .{ .primitive = .{ .bool = flat_vals[0].i32 != 0 } },
                    .s8 => .{ .primitive = .{ .s8 = @truncate(flat_vals[0].i32) } },
                    .u8 => .{ .primitive = .{ .u8 = @truncate(@as(u32, @bitCast(flat_vals[0].i32))) } },
                    .s16 => .{ .primitive = .{ .s16 = @truncate(flat_vals[0].i32) } },
                    .u16 => .{ .primitive = .{ .u16 = @truncate(@as(u32, @bitCast(flat_vals[0].i32))) } },
                    .s32 => .{ .primitive = .{ .s32 = flat_vals[0].i32 } },
                    .u32 => .{ .primitive = .{ .u32 = @bitCast(flat_vals[0].i32) } },
                    .s64 => .{ .primitive = .{ .s64 = flat_vals[0].i64 } },
                    .u64 => .{ .primitive = .{ .u64 = @bitCast(flat_vals[0].i64) } },
                    .float32 => .{ .primitive = .{ .float32 = flat_vals[0].f32 } },
                    .float64 => .{ .primitive = .{ .float64 = flat_vals[0].f64 } },
                    .char => .{ .primitive = .{ .char = @bitCast(flat_vals[0].i32) } },
                    .string => return error.RequiresMemoryAllocation,
                };
            },
            .own, .borrow => {
                if (flat_vals.len == 0) return error.EmptyCoreValueStack;
                consumed.* = 1;
                return .{ .primitive = .{ .u32 = @bitCast(flat_vals[0].i32) } };
            },
            .@"enum" => |e| {
                if (flat_vals.len == 0) return error.EmptyCoreValueStack;
                const disc: u32 = @bitCast(flat_vals[0].i32);
                if (disc >= e.names.len) return error.InvalidEnumDiscriminant;
                consumed.* = 1;
                return .{ .@"enum" = disc };
            },
            .flags => |f| {
                const words = if (f.names.len == 0) 0 else (f.names.len + 31) / 32;
                if (flat_vals.len < words) return error.EmptyCoreValueStack;
                const out = try allocator.alloc(bool, f.names.len);
                errdefer allocator.free(out);
                for (0..f.names.len) |i| {
                    const w: u32 = @bitCast(flat_vals[i / 32].i32);
                    out[i] = (w & (@as(u32, 1) << @intCast(i % 32))) != 0;
                }
                consumed.* = words;
                return .{ .flags = out };
            },
            .record => |r| {
                const fields = try allocator.alloc(ComponentValue, r.fields.len);
                var init_n: usize = 0;
                errdefer {
                    for (fields[0..init_n]) |v| v.deinit(allocator);
                    allocator.free(fields);
                }
                var cursor: usize = 0;
                for (r.fields) |f| {
                    var used: usize = 0;
                    fields[init_n] = try liftFlatValue(f.type, flat_vals[cursor..], &used, allocator);
                    init_n += 1;
                    cursor += used;
                }
                consumed.* = cursor;
                return .{ .record = fields };
            },
            .tuple => |t| {
                const fields = try allocator.alloc(ComponentValue, t.fields.len);
                var init_n: usize = 0;
                errdefer {
                    for (fields[0..init_n]) |v| v.deinit(allocator);
                    allocator.free(fields);
                }
                var cursor: usize = 0;
                for (t.fields) |ft| {
                    var used: usize = 0;
                    fields[init_n] = try liftFlatValue(ft, flat_vals[cursor..], &used, allocator);
                    init_n += 1;
                    cursor += used;
                }
                consumed.* = cursor;
                return .{ .record = fields };
            },
            .option => |o| {
                if (flat_vals.len == 0) return error.EmptyCoreValueStack;
                const disc = flat_vals[0].i32;
                if (disc != 0 and disc != 1) return error.InvalidVariantDiscriminant;
                var inner_flat = std.ArrayList(ValType).empty;
                defer inner_flat.deinit(allocator);
                try flattenTypeDepth(o.inner.*, &inner_flat, allocator, 0);
                if (flat_vals.len < 1 + inner_flat.items.len) return error.EmptyCoreValueStack;
                consumed.* = 1 + inner_flat.items.len;
                if (disc == 0) {
                    return .{ .option = null };
                }
                var used: usize = 0;
                const inner_val = try liftFlatValue(o.inner.*, flat_vals[1..], &used, allocator);
                errdefer inner_val.deinit(allocator);
                const ptr = try allocator.create(ComponentValue);
                ptr.* = inner_val;
                return .{ .option = ptr };
            },
            else => return error.RequiresMemoryAllocation,
        }
    }
};

test "CanonicalAbi: flattens string into i32 i32 and validates UTF-8" {
    const allocator = std.testing.allocator;

    var flat = std.ArrayList(ValType).empty;
    defer flat.deinit(allocator);

    const string_type = ComponentType{ .primitive = .string };
    try CanonicalAbi.flattenType(string_type, &flat, allocator);

    try std.testing.expectEqual(@as(usize, 2), flat.items.len);
    try std.testing.expectEqual(ValType.i32, flat.items[0]);
    try std.testing.expectEqual(ValType.i32, flat.items[1]);

    var mem: [64]u8 = undefined;
    const str = "ZYGOS WIT String";
    const len = try CanonicalAbi.lowerString(&mem, 0, str);
    const lifted = try CanonicalAbi.liftString(&mem, 0, len);

    try std.testing.expectEqualSlices(u8, str, lifted);
    try std.testing.expectError(error.InvalidUtf8String, CanonicalAbi.lowerString(&mem, 0, &[_]u8{ 0xFF, 0xFE }));
}

test "CanonicalAbi: liftString refuses a string ending past the memory end" {
    const memory = "hello";

    // A string ending exactly at the memory end is in bounds.
    try std.testing.expectEqualStrings("lo", try CanonicalAbi.liftString(memory, 3, 2));
    // One byte past the end is out of bounds, never a longer string.
    try std.testing.expectError(error.MemoryOutOfBounds, CanonicalAbi.liftString(memory, 3, 3));
}

test "CanonicalAbi: spills when exceeding MaxFlatParams or MaxFlatResults" {
    const allocator = std.testing.allocator;

    var fields: [17]component.RecordField = undefined;
    for (&fields) |*f| {
        f.* = .{ .name = "x", .type = .{ .primitive = .u32 } };
    }
    const large_rec = ComponentType{ .record = .{ .fields = &fields } };

    var flat_params = std.ArrayList(ValType).empty;
    defer flat_params.deinit(allocator);
    try CanonicalAbi.flattenType(large_rec, &flat_params, allocator);
    try std.testing.expectEqual(@as(usize, 1), flat_params.items.len);
    try std.testing.expectEqual(ValType.i32, flat_params.items[0]);

    var flat_res = std.ArrayList(ValType).empty;
    defer flat_res.deinit(allocator);
    try CanonicalAbi.flattenResultType(.{ .primitive = .string }, &flat_res, allocator);
    try std.testing.expectEqual(@as(usize, 1), flat_res.items.len);
    try std.testing.expectEqual(ValType.i32, flat_res.items[0]);
}
