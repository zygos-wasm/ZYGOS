const std = @import("std");

/// WIT (Wasm Interface Type) Canonical ABI Type Descriptors and Values
pub const WitTypeKind = enum {
    bool_type,
    s8_type,
    u8_type,
    s16_type,
    u16_type,
    s32_type,
    u32_type,
    s64_type,
    u64_type,
    float32_type,
    float64_type,
    string_type,
    list_type,
    record_type,
    variant_type,
    resource_type,
};

pub const WitLayout = struct {
    size: usize,
    alignment: usize,
};

pub const WitRecordFieldDesc = struct {
    name: []const u8,
    type_desc: WitTypeDesc,
};

pub const WitVariantCaseDesc = struct {
    name: []const u8,
    payload: ?*const WitTypeDesc = null,
};

pub const WitTypeDesc = union(WitTypeKind) {
    bool_type: void,
    s8_type: void,
    u8_type: void,
    s16_type: void,
    u16_type: void,
    s32_type: void,
    u32_type: void,
    s64_type: void,
    u64_type: void,
    float32_type: void,
    float64_type: void,
    string_type: void,
    list_type: *const WitTypeDesc,
    record_type: []const WitRecordFieldDesc,
    variant_type: []const WitVariantCaseDesc,
    resource_type: void,

    pub fn alignForwardChecked(val: usize, alignment: usize) !usize {
        const a = if (alignment == 0) 1 else alignment;
        const rem = val % a;
        if (rem == 0) return val;
        return std.math.add(usize, val, a - rem) catch return error.OutOfBoundsMemoryAccess;
    }

    pub fn getLayout(self: WitTypeDesc) !WitLayout {
        return switch (self) {
            .bool_type, .s8_type, .u8_type => .{ .size = 1, .alignment = 1 },
            .s16_type, .u16_type => .{ .size = 2, .alignment = 2 },
            .s32_type, .u32_type, .float32_type, .resource_type => .{ .size = 4, .alignment = 4 },
            .s64_type, .u64_type, .float64_type => .{ .size = 8, .alignment = 8 },
            .string_type, .list_type => .{ .size = 8, .alignment = 4 },
            .record_type => |fields| {
                var offset: usize = 0;
                var max_align: usize = 1;
                for (fields) |f| {
                    const fl = try f.type_desc.getLayout();
                    if (fl.alignment > max_align) max_align = fl.alignment;
                    offset = try alignForwardChecked(offset, fl.alignment);
                    offset = std.math.add(usize, offset, fl.size) catch return error.OutOfBoundsMemoryAccess;
                }
                const size = try alignForwardChecked(offset, max_align);
                return .{ .size = size, .alignment = max_align };
            },
            .variant_type => |cases| {
                const disc_size: usize = if (cases.len <= 256) 1 else if (cases.len <= 65536) 2 else 4;
                var max_align: usize = disc_size;
                var max_payload: usize = 0;
                for (cases) |c| {
                    if (c.payload) |p| {
                        const pl = try p.getLayout();
                        if (pl.alignment > max_align) max_align = pl.alignment;
                        if (pl.size > max_payload) max_payload = pl.size;
                    }
                }
                var offset = try alignForwardChecked(disc_size, max_align);
                offset = std.math.add(usize, offset, max_payload) catch return error.OutOfBoundsMemoryAccess;
                const size = try alignForwardChecked(offset, max_align);
                return .{ .size = size, .alignment = max_align };
            },
        };
    }
};

pub const WitField = struct {
    name: []const u8,
    value: WitValue,
};

pub const WitValue = union(WitTypeKind) {
    bool_type: bool,
    s8_type: i8,
    u8_type: u8,
    s16_type: i16,
    u16_type: u16,
    s32_type: i32,
    u32_type: u32,
    s64_type: i64,
    u64_type: u64,
    float32_type: f32,
    float64_type: f64,
    string_type: []const u8,
    list_type: []const WitValue,
    record_type: []const WitField,
    variant_type: struct {
        discriminant: u32,
        payload: ?*const WitValue = null,
    },
    resource_type: u32,

    pub fn getLayout(self: WitValue) !WitLayout {
        return switch (self) {
            .bool_type, .s8_type, .u8_type => .{ .size = 1, .alignment = 1 },
            .s16_type, .u16_type => .{ .size = 2, .alignment = 2 },
            .s32_type, .u32_type, .float32_type, .resource_type => .{ .size = 4, .alignment = 4 },
            .s64_type, .u64_type, .float64_type => .{ .size = 8, .alignment = 8 },
            .string_type, .list_type => .{ .size = 8, .alignment = 4 },
            .record_type => |fields| {
                var offset: usize = 0;
                var max_align: usize = 1;
                for (fields) |f| {
                    const fl = try f.value.getLayout();
                    if (fl.alignment > max_align) max_align = fl.alignment;
                    offset = try WitTypeDesc.alignForwardChecked(offset, fl.alignment);
                    offset = std.math.add(usize, offset, fl.size) catch return error.OutOfBoundsMemoryAccess;
                }
                const size = try WitTypeDesc.alignForwardChecked(offset, max_align);
                return .{ .size = size, .alignment = max_align };
            },
            .variant_type => |v| {
                var max_align: usize = 1;
                var payload_size: usize = 0;
                if (v.payload) |p| {
                    const pl = try p.getLayout();
                    if (pl.alignment > max_align) max_align = pl.alignment;
                    payload_size = pl.size;
                }
                var offset = try WitTypeDesc.alignForwardChecked(1, max_align);
                offset = std.math.add(usize, offset, payload_size) catch return error.OutOfBoundsMemoryAccess;
                const size = try WitTypeDesc.alignForwardChecked(offset, max_align);
                return .{ .size = size, .alignment = max_align };
            },
        };
    }

    pub fn deinit(self: WitValue, allocator: std.mem.Allocator) void {
        switch (self) {
            .bool_type,
            .s8_type,
            .u8_type,
            .s16_type,
            .u16_type,
            .s32_type,
            .u32_type,
            .s64_type,
            .u64_type,
            .float32_type,
            .float64_type,
            .resource_type,
            => {},
            .string_type => |s| {
                if (s.len > 0) allocator.free(s);
            },
            .list_type => |items| {
                for (items) |item| item.deinit(allocator);
                if (items.len > 0) allocator.free(items);
            },
            .record_type => |fields| {
                for (fields) |f| {
                    allocator.free(f.name);
                    f.value.deinit(allocator);
                }
                if (fields.len > 0) allocator.free(fields);
            },
            .variant_type => |v| {
                if (v.payload) |p| {
                    p.deinit(allocator);
                    allocator.destroy(p);
                }
            },
        }
    }
};
