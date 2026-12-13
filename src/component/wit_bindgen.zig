const std = @import("std");
const types = @import("../types.zig");
const vm = @import("../vm.zig");
const wit_types = @import("wit_types.zig");

pub const WitTypeKind = wit_types.WitTypeKind;
pub const WitLayout = wit_types.WitLayout;
pub const WitRecordFieldDesc = wit_types.WitRecordFieldDesc;
pub const WitVariantCaseDesc = wit_types.WitVariantCaseDesc;
pub const WitTypeDesc = wit_types.WitTypeDesc;
pub const WitField = wit_types.WitField;
pub const WitValue = wit_types.WitValue;

pub fn translateGuestPointer(comptime T: type, memory_base: [*]const u8, memory_size: usize, guest_offset: u32) !*const T {
    const type_size = @sizeOf(T);
    if (type_size == 0) return error.InvalidTypeAlignment;
    const end_offset = @as(u64, guest_offset) + type_size;
    if (end_offset > memory_size) {
        return error.OutOfBoundsMemoryAccess;
    }
    const host_addr = @intFromPtr(memory_base) + @as(usize, guest_offset);
    if (host_addr % @alignOf(T) != 0) return error.MisalignedGuestPointer;
    return @ptrFromInt(host_addr);
}

pub const CabiReallocFn = *const fn (
    ctx: ?*anyopaque,
    old_ptr: u32,
    old_size: u32,
    align_bytes: u32,
    new_size: u32,
) anyerror!u32;

/// WIT Canonical ABI Parser & Generator (wit-bindgen compatible)
pub const WitBindgenEngine = struct {
    allocator: std.mem.Allocator,
    memory_base: ?[*]const u8 = null,
    memory_size: usize = 0,
    writable_memory: ?[]u8 = null,
    store: ?*vm.Store = null,
    instance: ?*vm.Instance = null,
    cabi_realloc_fn: ?CabiReallocFn = null,
    cabi_realloc_ctx: ?*anyopaque = null,

    pub fn init(allocator: std.mem.Allocator) WitBindgenEngine {
        return .{ .allocator = allocator };
    }

    pub fn setMemory(self: *WitBindgenEngine, base: [*]const u8, size: usize) void {
        self.memory_base = base;
        self.memory_size = size;
    }

    pub fn setWritableMemory(self: *WitBindgenEngine, mem: []u8) void {
        self.writable_memory = mem;
        self.memory_base = mem.ptr;
        self.memory_size = mem.len;
    }

    pub fn setReallocCallback(self: *WitBindgenEngine, ctx: ?*anyopaque, cb: CabiReallocFn) void {
        self.cabi_realloc_ctx = ctx;
        self.cabi_realloc_fn = cb;
    }

    pub fn bindGuestInstance(self: *WitBindgenEngine, store: *vm.Store, instance: *vm.Instance) void {
        self.store = store;
        self.instance = instance;
        self.refreshInstanceMemory();
    }

    fn refreshInstanceMemory(self: *WitBindgenEngine) void {
        const store = self.store orelse return;
        const instance = self.instance orelse return;
        if (instance.mem_addrs.len == 0) return;
        const mem_addr = instance.mem_addrs[0];
        if (mem_addr >= store.mems.items.len) return;
        const mem = &store.mems.items[mem_addr];
        self.setWritableMemory(mem.data);
    }

    fn findGuestCabiRealloc(instance: *vm.Instance) ?u32 {
        for (instance.exports) |exp| {
            if (exp.value == .func and std.mem.eql(u8, exp.name, "cabi_realloc")) {
                return exp.value.func;
            }
        }
        return null;
    }

    fn allocGuest(self: *WitBindgenEngine, size: usize, alignment: usize) !u32 {
        const align_u32 = std.math.cast(u32, @max(alignment, 1)) orelse return error.OutOfBoundsMemoryAccess;
        const size_u32 = std.math.cast(u32, size) orelse return error.OutOfBoundsMemoryAccess;

        const guest_ptr: u32 = if (self.cabi_realloc_fn) |cb|
            try cb(self.cabi_realloc_ctx, 0, 0, align_u32, size_u32)
        else if (self.store != null and self.instance != null) blk: {
            const store = self.store.?;
            const instance = self.instance.?;
            const realloc_addr = findGuestCabiRealloc(instance) orelse return error.MissingCabiRealloc;
            const args = [_]types.Value{
                .{ .i32 = 0 },
                .{ .i32 = 0 },
                .{ .i32 = @bitCast(align_u32) },
                .{ .i32 = @bitCast(size_u32) },
            };
            const res = try vm.invokeFunction(self.allocator, store, realloc_addr, &args);
            defer self.allocator.free(res);
            if (res.len == 0 or res[0] != .i32) return error.InvalidCabiReallocReturn;
            self.refreshInstanceMemory();
            break :blk @bitCast(res[0].i32);
        } else return error.MissingCabiRealloc;

        const mem = self.writable_memory orelse return error.MemoryNotBound;
        if (guest_ptr % align_u32 != 0) return error.MisalignedGuestPointer;
        const end = std.math.add(usize, guest_ptr, size) catch return error.OutOfBoundsMemoryAccess;
        if (end > mem.len) return error.OutOfBoundsMemoryAccess;
        return guest_ptr;
    }

    fn readFromLinearMemory(self: *WitBindgenEngine, desc: WitTypeDesc, base: [*]const u8, offset: usize) !WitValue {
        const layout = try desc.getLayout();
        if (offset % layout.alignment != 0) return error.MisalignedGuestPointer;
        const end = std.math.add(usize, offset, layout.size) catch return error.OutOfBoundsMemoryAccess;
        if (end > self.memory_size) return error.OutOfBoundsMemoryAccess;

        return switch (desc) {
            .bool_type => .{ .bool_type = base[offset] != 0 },
            .s8_type => .{ .s8_type = @bitCast(base[offset]) },
            .u8_type => .{ .u8_type = base[offset] },
            .s16_type => .{ .s16_type = std.mem.readInt(i16, base[offset..][0..2], .little) },
            .u16_type => .{ .u16_type = std.mem.readInt(u16, base[offset..][0..2], .little) },
            .s32_type => .{ .s32_type = std.mem.readInt(i32, base[offset..][0..4], .little) },
            .u32_type => .{ .u32_type = std.mem.readInt(u32, base[offset..][0..4], .little) },
            .resource_type => .{ .resource_type = std.mem.readInt(u32, base[offset..][0..4], .little) },
            .float32_type => .{ .float32_type = @bitCast(std.mem.readInt(u32, base[offset..][0..4], .little)) },
            .s64_type => .{ .s64_type = std.mem.readInt(i64, base[offset..][0..8], .little) },
            .u64_type => .{ .u64_type = std.mem.readInt(u64, base[offset..][0..8], .little) },
            .float64_type => .{ .float64_type = @bitCast(std.mem.readInt(u64, base[offset..][0..8], .little)) },
            .string_type => {
                const str_ptr = std.mem.readInt(u32, base[offset..][0..4], .little);
                const str_len = std.mem.readInt(u32, base[offset + 4 ..][0..4], .little);
                if (str_len == 0) return .{ .string_type = "" };
                const str_end = std.math.add(usize, str_ptr, str_len) catch return error.OutOfBoundsMemoryAccess;
                if (str_end > self.memory_size) return error.OutOfBoundsMemoryAccess;
                const slice = base[str_ptr..str_end];
                if (!std.unicode.utf8ValidateSlice(slice)) return error.InvalidUtf8String;
                return .{ .string_type = try self.allocator.dupe(u8, slice) };
            },
            .list_type => |elem_desc| {
                const ptr = std.mem.readInt(u32, base[offset..][0..4], .little);
                const count = std.mem.readInt(u32, base[offset + 4 ..][0..4], .little);
                if (count == 0) return .{ .list_type = &.{} };
                const elem_layout = try elem_desc.getLayout();
                if (ptr % elem_layout.alignment != 0) return error.MisalignedGuestPointer;
                const total = std.math.mul(usize, count, elem_layout.size) catch return error.OutOfBoundsMemoryAccess;
                const list_end = std.math.add(usize, ptr, total) catch return error.OutOfBoundsMemoryAccess;
                if (list_end > self.memory_size) return error.OutOfBoundsMemoryAccess;
                const items = try self.allocator.alloc(WitValue, count);
                var init_n: usize = 0;
                errdefer {
                    for (items[0..init_n]) |it| it.deinit(self.allocator);
                    self.allocator.free(items);
                }
                while (init_n < count) : (init_n += 1) {
                    items[init_n] = try self.readFromLinearMemory(elem_desc.*, base, ptr + init_n * elem_layout.size);
                }
                return .{ .list_type = items };
            },
            .record_type => |field_descs| {
                if (field_descs.len == 0) return .{ .record_type = &.{} };
                const fields = try self.allocator.alloc(WitField, field_descs.len);
                var init_n: usize = 0;
                errdefer {
                    for (fields[0..init_n]) |f| {
                        self.allocator.free(f.name);
                        f.value.deinit(self.allocator);
                    }
                    self.allocator.free(fields);
                }
                var cur_off: usize = offset;
                for (field_descs) |fd| {
                    const fl = try fd.type_desc.getLayout();
                    cur_off = try WitTypeDesc.alignForwardChecked(cur_off, fl.alignment);
                    const fname = try self.allocator.dupe(u8, fd.name);
                    errdefer self.allocator.free(fname);
                    const fval = try self.readFromLinearMemory(fd.type_desc, base, cur_off);
                    fields[init_n] = .{ .name = fname, .value = fval };
                    init_n += 1;
                    cur_off += fl.size;
                }
                return .{ .record_type = fields };
            },
            .variant_type => |cases| {
                if (cases.len == 0) return error.InvalidVariantType;
                const disc_size: usize = if (cases.len <= 256) 1 else if (cases.len <= 65536) 2 else 4;
                const disc: u32 = switch (disc_size) {
                    1 => base[offset],
                    2 => std.mem.readInt(u16, base[offset..][0..2], .little),
                    else => std.mem.readInt(u32, base[offset..][0..4], .little),
                };
                if (disc >= cases.len) return error.InvalidVariantDiscriminant;
                const payload_desc = cases[disc].payload orelse {
                    return .{ .variant_type = .{ .discriminant = disc, .payload = null } };
                };
                const payload_off = try WitTypeDesc.alignForwardChecked(offset + disc_size, layout.alignment);
                const val = try self.readFromLinearMemory(payload_desc.*, base, payload_off);
                errdefer val.deinit(self.allocator);
                const payload_ptr = try self.allocator.create(WitValue);
                payload_ptr.* = val;
                return .{ .variant_type = .{ .discriminant = disc, .payload = payload_ptr } };
            },
        };
    }

    fn writeToLinearMemory(self: *WitBindgenEngine, val: WitValue, mem: []u8, offset: usize) anyerror!void {
        const layout = try val.getLayout();
        if (offset % layout.alignment != 0) return error.MisalignedGuestPointer;
        const end = std.math.add(usize, offset, layout.size) catch return error.OutOfBoundsMemoryAccess;
        if (end > mem.len) return error.OutOfBoundsMemoryAccess;

        switch (val) {
            .bool_type => |b| mem[offset] = if (b) 1 else 0,
            .s8_type => |v| mem[offset] = @bitCast(v),
            .u8_type => |v| mem[offset] = v,
            .s16_type => |v| std.mem.writeInt(i16, mem[offset..][0..2], v, .little),
            .u16_type => |v| std.mem.writeInt(u16, mem[offset..][0..2], v, .little),
            .s32_type => |v| std.mem.writeInt(i32, mem[offset..][0..4], v, .little),
            .u32_type => |v| std.mem.writeInt(u32, mem[offset..][0..4], v, .little),
            .resource_type => |v| std.mem.writeInt(u32, mem[offset..][0..4], v, .little),
            .float32_type => |v| std.mem.writeInt(u32, mem[offset..][0..4], @bitCast(v), .little),
            .s64_type => |v| std.mem.writeInt(i64, mem[offset..][0..8], v, .little),
            .u64_type => |v| std.mem.writeInt(u64, mem[offset..][0..8], v, .little),
            .float64_type => |v| std.mem.writeInt(u64, mem[offset..][0..8], @bitCast(v), .little),
            .string_type => |str| {
                if (!std.unicode.utf8ValidateSlice(str)) return error.InvalidUtf8String;
                const len = std.math.cast(u32, str.len) orelse return error.OutOfBoundsMemoryAccess;
                const guest_ptr: u32 = if (len == 0) 0 else blk: {
                    const p = try self.allocGuest(str.len, 1);
                    const wmem = self.writable_memory orelse return error.MemoryNotBound;
                    @memcpy(wmem[p .. p + str.len], str);
                    break :blk p;
                };
                const wmem = self.writable_memory orelse mem;
                std.mem.writeInt(u32, wmem[offset..][0..4], guest_ptr, .little);
                std.mem.writeInt(u32, wmem[offset + 4 ..][0..4], len, .little);
            },
            .list_type => |items| {
                const len = std.math.cast(u32, items.len) orelse return error.OutOfBoundsMemoryAccess;
                const guest_ptr: u32 = if (len == 0) 0 else blk: {
                    const elem_layout = try items[0].getLayout();
                    const total = std.math.mul(usize, items.len, elem_layout.size) catch return error.OutOfBoundsMemoryAccess;
                    const p = try self.allocGuest(total, elem_layout.alignment);
                    const wmem = self.writable_memory orelse return error.MemoryNotBound;
                    for (items, 0..) |item, idx| {
                        const item_l = try item.getLayout();
                        if (item_l.size != elem_layout.size or item_l.alignment != elem_layout.alignment) {
                            return error.HeterogeneousListElement;
                        }
                        try self.writeToLinearMemory(item, wmem, p + idx * elem_layout.size);
                    }
                    break :blk p;
                };
                const wmem = self.writable_memory orelse mem;
                std.mem.writeInt(u32, wmem[offset..][0..4], guest_ptr, .little);
                std.mem.writeInt(u32, wmem[offset + 4 ..][0..4], len, .little);
            },
            .record_type => |fields| {
                var cur_off = offset;
                for (fields) |f| {
                    const fl = try f.value.getLayout();
                    cur_off = try WitTypeDesc.alignForwardChecked(cur_off, fl.alignment);
                    const wmem = self.writable_memory orelse mem;
                    try self.writeToLinearMemory(f.value, wmem, cur_off);
                    cur_off += fl.size;
                }
            },
            .variant_type => |v| {
                mem[offset] = @truncate(v.discriminant);
                if (v.payload) |p| {
                    const pl = try p.getLayout();
                    const payload_off = try WitTypeDesc.alignForwardChecked(offset + 1, pl.alignment);
                    const wmem = self.writable_memory orelse mem;
                    try self.writeToLinearMemory(p.*, wmem, payload_off);
                }
            },
        }
    }

    fn canonLiftTypedSlice(
        self: *WitBindgenEngine,
        desc: WitTypeDesc,
        core_vals: []const types.Value,
        consumed: *usize,
    ) anyerror!WitValue {
        if (core_vals.len == 0) return error.EmptyCoreValueStack;

        switch (desc) {
            .bool_type => {
                consumed.* = 1;
                return .{ .bool_type = core_vals[0].i32 != 0 };
            },
            .s8_type => {
                consumed.* = 1;
                return .{ .s8_type = @truncate(core_vals[0].i32) };
            },
            .u8_type => {
                consumed.* = 1;
                return .{ .u8_type = @truncate(@as(u32, @bitCast(core_vals[0].i32))) };
            },
            .s16_type => {
                consumed.* = 1;
                return .{ .s16_type = @truncate(core_vals[0].i32) };
            },
            .u16_type => {
                consumed.* = 1;
                return .{ .u16_type = @truncate(@as(u32, @bitCast(core_vals[0].i32))) };
            },
            .s32_type => {
                consumed.* = 1;
                return .{ .s32_type = core_vals[0].i32 };
            },
            .u32_type => {
                consumed.* = 1;
                return .{ .u32_type = @bitCast(core_vals[0].i32) };
            },
            .s64_type => {
                consumed.* = 1;
                return .{ .s64_type = core_vals[0].i64 };
            },
            .u64_type => {
                consumed.* = 1;
                return .{ .u64_type = @bitCast(core_vals[0].i64) };
            },
            .float32_type => {
                consumed.* = 1;
                return .{ .float32_type = core_vals[0].f32 };
            },
            .float64_type => {
                consumed.* = 1;
                return .{ .float64_type = core_vals[0].f64 };
            },
            .resource_type => {
                consumed.* = 1;
                return .{ .resource_type = @bitCast(core_vals[0].i32) };
            },
            .string_type => {
                if (core_vals.len < 2) return error.InvalidStringValues;
                consumed.* = 2;
                const offset: u32 = @bitCast(core_vals[0].i32);
                const len: u32 = @bitCast(core_vals[1].i32);
                if (len == 0) return .{ .string_type = "" };
                const base = self.memory_base orelse return error.MemoryNotBound;
                const end = std.math.add(usize, offset, len) catch return error.OutOfBoundsMemoryAccess;
                if (end > self.memory_size) return error.OutOfBoundsMemoryAccess;
                const slice = base[offset..end];
                if (!std.unicode.utf8ValidateSlice(slice)) return error.InvalidUtf8String;
                return .{ .string_type = try self.allocator.dupe(u8, slice) };
            },
            .list_type => |elem_desc| {
                if (core_vals.len < 2) return error.InvalidListValues;
                consumed.* = 2;
                const offset: u32 = @bitCast(core_vals[0].i32);
                const elem_count: u32 = @bitCast(core_vals[1].i32);
                if (elem_count == 0) return .{ .list_type = &.{} };
                const base = self.memory_base orelse return error.MemoryNotBound;
                const elem_layout = try elem_desc.getLayout();
                if (offset % elem_layout.alignment != 0) return error.MisalignedGuestPointer;
                const total_bytes = std.math.mul(usize, elem_count, elem_layout.size) catch return error.OutOfBoundsMemoryAccess;
                const end = std.math.add(usize, offset, total_bytes) catch return error.OutOfBoundsMemoryAccess;
                if (end > self.memory_size) return error.OutOfBoundsMemoryAccess;

                const items = try self.allocator.alloc(WitValue, elem_count);
                var init_n: usize = 0;
                errdefer {
                    for (items[0..init_n]) |it| it.deinit(self.allocator);
                    self.allocator.free(items);
                }
                while (init_n < elem_count) : (init_n += 1) {
                    const elem_off = @as(usize, offset) + init_n * elem_layout.size;
                    items[init_n] = try self.readFromLinearMemory(elem_desc.*, base, elem_off);
                }
                return .{ .list_type = items };
            },
            .record_type => |field_descs| {
                if (field_descs.len == 0) {
                    consumed.* = 0;
                    return .{ .record_type = &.{} };
                }
                const fields = try self.allocator.alloc(WitField, field_descs.len);
                var init_count: usize = 0;
                errdefer {
                    for (fields[0..init_count]) |f| {
                        self.allocator.free(f.name);
                        f.value.deinit(self.allocator);
                    }
                    self.allocator.free(fields);
                }
                var cursor: usize = 0;
                for (field_descs) |fd| {
                    var field_used: usize = 0;
                    const fval = try self.canonLiftTypedSlice(fd.type_desc, core_vals[cursor..], &field_used);
                    errdefer fval.deinit(self.allocator);
                    const fname = try self.allocator.dupe(u8, fd.name);
                    fields[init_count] = .{ .name = fname, .value = fval };
                    init_count += 1;
                    cursor += field_used;
                }
                consumed.* = cursor;
                return .{ .record_type = fields };
            },
            .variant_type => |cases| {
                if (cases.len == 0) return error.InvalidVariantType;
                const disc: u32 = @bitCast(core_vals[0].i32);
                if (disc >= cases.len) return error.InvalidVariantDiscriminant;
                const payload_desc = cases[disc].payload orelse {
                    consumed.* = 1;
                    return .{ .variant_type = .{ .discriminant = disc, .payload = null } };
                };
                var payload_used: usize = 0;
                const payload_val = try self.canonLiftTypedSlice(payload_desc.*, core_vals[1..], &payload_used);
                errdefer payload_val.deinit(self.allocator);
                const payload_ptr = try self.allocator.create(WitValue);
                payload_ptr.* = payload_val;
                consumed.* = 1 + payload_used;
                return .{ .variant_type = .{ .discriminant = disc, .payload = payload_ptr } };
            },
        }
    }

    /// Lifts flat WebAssembly scalar values using a complete `WitTypeDesc` layout.
    pub fn canonLiftTyped(self: *WitBindgenEngine, desc: WitTypeDesc, core_vals: []const types.Value) !WitValue {
        var consumed: usize = 0;
        return self.canonLiftTypedSlice(desc, core_vals, &consumed);
    }

    /// Lifts flat WebAssembly scalar values into high-level WIT structured value.
    pub fn canonLift(self: *WitBindgenEngine, kind: WitTypeKind, core_vals: []const types.Value) !WitValue {
        if (core_vals.len == 0) return error.EmptyCoreValueStack;

        return switch (kind) {
            .bool_type => self.canonLiftTyped(.{ .bool_type = {} }, core_vals),
            .s8_type => self.canonLiftTyped(.{ .s8_type = {} }, core_vals),
            .u8_type => self.canonLiftTyped(.{ .u8_type = {} }, core_vals),
            .s16_type => self.canonLiftTyped(.{ .s16_type = {} }, core_vals),
            .u16_type => self.canonLiftTyped(.{ .u16_type = {} }, core_vals),
            .s32_type => self.canonLiftTyped(.{ .s32_type = {} }, core_vals),
            .u32_type => self.canonLiftTyped(.{ .u32_type = {} }, core_vals),
            .s64_type => self.canonLiftTyped(.{ .s64_type = {} }, core_vals),
            .u64_type => self.canonLiftTyped(.{ .u64_type = {} }, core_vals),
            .float32_type => self.canonLiftTyped(.{ .float32_type = {} }, core_vals),
            .float64_type => self.canonLiftTyped(.{ .float64_type = {} }, core_vals),
            .resource_type => self.canonLiftTyped(.{ .resource_type = {} }, core_vals),
            .string_type => self.canonLiftTyped(.{ .string_type = {} }, core_vals),
            .list_type => {
                const elem_u32 = WitTypeDesc{ .u32_type = {} };
                return self.canonLiftTyped(.{ .list_type = &elem_u32 }, core_vals);
            },
            .record_type => {
                const fields = try self.allocator.alloc(WitField, core_vals.len);
                var init_count: usize = 0;
                errdefer {
                    for (fields[0..init_count]) |f| self.allocator.free(f.name);
                    self.allocator.free(fields);
                }
                for (core_vals, 0..) |cv, fi| {
                    const name = try std.fmt.allocPrint(self.allocator, "field_{d}", .{fi});
                    errdefer self.allocator.free(name);
                    const val: WitValue = switch (cv) {
                        .i32 => |v| .{ .s32_type = v },
                        .i64 => |v| .{ .s64_type = v },
                        .f32 => |v| .{ .float32_type = v },
                        .f64 => |v| .{ .float64_type = v },
                        .funcref => |v| .{ .resource_type = v orelse 0 },
                        .externref => |v| .{ .resource_type = v orelse 0 },
                        else => return error.UnsupportedCoreValueType,
                    };
                    fields[fi] = .{ .name = name, .value = val };
                    init_count += 1;
                }
                return .{ .record_type = fields };
            },
            .variant_type => {
                const disc: u32 = @bitCast(core_vals[0].i32);
                if (core_vals.len == 1) {
                    return .{ .variant_type = .{ .discriminant = disc, .payload = null } };
                }
                const payload_val: WitValue = if (core_vals.len == 2) switch (core_vals[1]) {
                    .i32 => |v| .{ .s32_type = v },
                    .i64 => |v| .{ .s64_type = v },
                    .f32 => |v| .{ .float32_type = v },
                    .f64 => |v| .{ .float64_type = v },
                    .funcref => |v| .{ .resource_type = v orelse 0 },
                    .externref => |v| .{ .resource_type = v orelse 0 },
                    else => return error.UnsupportedCoreValueType,
                } else try self.canonLift(.record_type, core_vals[1..]);
                errdefer payload_val.deinit(self.allocator);
                const payload_ptr = try self.allocator.create(WitValue);
                payload_ptr.* = payload_val;
                return .{ .variant_type = .{ .discriminant = disc, .payload = payload_ptr } };
            },
        };
    }

    /// Lowers high-level WIT value into flat core WebAssembly scalar stack values
    pub fn canonLower(self: *WitBindgenEngine, wit_val: WitValue) ![]types.Value {
        var res = std.ArrayList(types.Value).empty;
        errdefer res.deinit(self.allocator);

        switch (wit_val) {
            .bool_type => |b| try res.append(self.allocator, .{ .i32 = if (b) 1 else 0 }),
            .s8_type => |v| try res.append(self.allocator, .{ .i32 = @as(i32, v) }),
            .u8_type => |v| try res.append(self.allocator, .{ .i32 = @as(i32, v) }),
            .s16_type => |v| try res.append(self.allocator, .{ .i32 = @as(i32, v) }),
            .u16_type => |v| try res.append(self.allocator, .{ .i32 = @as(i32, v) }),
            .s32_type => |v| try res.append(self.allocator, .{ .i32 = v }),
            .u32_type => |v| try res.append(self.allocator, .{ .i32 = @bitCast(v) }),
            .s64_type => |v| try res.append(self.allocator, .{ .i64 = v }),
            .u64_type => |v| try res.append(self.allocator, .{ .i64 = @bitCast(v) }),
            .float32_type => |v| try res.append(self.allocator, .{ .f32 = v }),
            .float64_type => |v| try res.append(self.allocator, .{ .f64 = v }),
            .resource_type => |v| try res.append(self.allocator, .{ .i32 = @bitCast(v) }),
            .string_type => |str| {
                if (!std.unicode.utf8ValidateSlice(str)) return error.InvalidUtf8String;
                const len = std.math.cast(u32, str.len) orelse return error.OutOfBoundsMemoryAccess;
                if (len == 0) {
                    try res.append(self.allocator, .{ .i32 = 0 });
                    try res.append(self.allocator, .{ .i32 = 0 });
                } else {
                    const guest_ptr = try self.allocGuest(str.len, 1);
                    const mem = self.writable_memory orelse return error.MemoryNotBound;
                    const start: usize = @intCast(guest_ptr);
                    @memcpy(mem[start .. start + str.len], str);
                    try res.append(self.allocator, .{ .i32 = @bitCast(guest_ptr) });
                    try res.append(self.allocator, .{ .i32 = @bitCast(len) });
                }
            },
            .list_type => |list| {
                const len = std.math.cast(u32, list.len) orelse return error.OutOfBoundsMemoryAccess;
                if (len == 0) {
                    try res.append(self.allocator, .{ .i32 = 0 });
                    try res.append(self.allocator, .{ .i32 = 0 });
                } else {
                    const elem_layout = try list[0].getLayout();
                    const byte_len = std.math.mul(usize, list.len, elem_layout.size) catch return error.OutOfBoundsMemoryAccess;
                    const guest_ptr = try self.allocGuest(byte_len, elem_layout.alignment);
                    const mem = self.writable_memory orelse return error.MemoryNotBound;
                    for (list, 0..) |elem, idx| {
                        const item_l = try elem.getLayout();
                        if (item_l.size != elem_layout.size or item_l.alignment != elem_layout.alignment) {
                            return error.HeterogeneousListElement;
                        }
                        try self.writeToLinearMemory(elem, mem, @as(usize, guest_ptr) + idx * elem_layout.size);
                    }
                    try res.append(self.allocator, .{ .i32 = @bitCast(guest_ptr) });
                    try res.append(self.allocator, .{ .i32 = @bitCast(len) });
                }
            },
            .record_type => |fields| {
                for (fields) |f| {
                    const lowered = try self.canonLower(f.value);
                    defer self.allocator.free(lowered);
                    for (lowered) |lv| {
                        try res.append(self.allocator, lv);
                    }
                }
            },
            .variant_type => |v| {
                try res.append(self.allocator, .{ .i32 = @bitCast(v.discriminant) });
                if (v.payload) |p| {
                    const lowered = try self.canonLower(p.*);
                    defer self.allocator.free(lowered);
                    for (lowered) |lv| {
                        try res.append(self.allocator, lv);
                    }
                }
            },
        }

        return res.toOwnedSlice(self.allocator);
    }
};

const TestBumpAllocator = struct {
    cursor: u32 = 2048,
    fn alloc(ctx: ?*anyopaque, _: u32, _: u32, align_bytes: u32, new_size: u32) !u32 {
        const self: *TestBumpAllocator = @ptrCast(@alignCast(ctx.?));
        const a = @max(align_bytes, 1);
        const rem = self.cursor % a;
        const aligned = if (rem == 0) self.cursor else self.cursor + (a - rem);
        self.cursor = aligned + new_size;
        return aligned;
    }
};

test "WitBindgenEngine: cabi_realloc, UTF-8 validation, typed list/record/variant and deinit" {
    const allocator = std.testing.allocator;
    var mem: [4096]u8 = @splat(0);

    var engine = WitBindgenEngine.init(allocator);
    engine.setWritableMemory(&mem);

    try std.testing.expectError(error.MissingCabiRealloc, engine.canonLower(.{ .string_type = "abc" }));
    try std.testing.expectError(error.InvalidUtf8String, engine.canonLower(.{ .string_type = &[_]u8{ 0xFF, 0x80 } }));

    var bump = TestBumpAllocator{};
    engine.setReallocCallback(&bump, TestBumpAllocator.alloc);

    const list_vals = [_]WitValue{ .{ .u16_type = 0x1234 }, .{ .u16_type = 0x5678 }, .{ .u16_type = 0x9ABC } };
    const lowered_list = try engine.canonLower(.{ .list_type = &list_vals });
    defer allocator.free(lowered_list);

    const elem_u16 = WitTypeDesc{ .u16_type = {} };
    const lifted_list = try engine.canonLiftTyped(.{ .list_type = &elem_u16 }, lowered_list);
    defer lifted_list.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), lifted_list.list_type.len);
    try std.testing.expectEqual(@as(u16, 0x5678), lifted_list.list_type[1].u16_type);

    const payload = WitValue{ .u64_type = 0xDEAD_BEEF_CAFE_BABE };
    const lowered_var = try engine.canonLower(.{ .variant_type = .{ .discriminant = 1, .payload = &payload } });
    defer allocator.free(lowered_var);

    const payload_desc = WitTypeDesc{ .u64_type = {} };
    const var_cases = [_]WitVariantCaseDesc{
        .{ .name = "none", .payload = null },
        .{ .name = "some", .payload = &payload_desc },
    };
    const lifted_var = try engine.canonLiftTyped(.{ .variant_type = &var_cases }, lowered_var);
    defer lifted_var.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), lifted_var.variant_type.discriminant);
    try std.testing.expectEqual(@as(u64, 0xDEAD_BEEF_CAFE_BABE), lifted_var.variant_type.payload.?.u64_type);
}
