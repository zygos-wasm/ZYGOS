const std = @import("std");
const vm = @import("../vm.zig");
const types = @import("../types.zig");
const component = @import("../component.zig");
const preview3 = @import("preview3.zig");
const BlockingMutex = @import("../module.zig").BlockingMutex;
const wasmfx_fibers = @import("../wasmfx/fibers.zig");
const ComponentType = component.ComponentType;
const PrimitiveType = component.PrimitiveType;

/// Complete implementation of Canonical ABI rules for Component Model (Wasm 3.0)
/// managing strings, records, variants, lists, options, results, flags, streams, and futures.
pub const CanonicalAbi = struct {
    pub const ComponentValue = union(enum) {
        primitive: union(enum) {
            bool: bool,
            s8: i8,
            u8: u8,
            s16: i16,
            u16: u16,
            s32: i32,
            u32: u32,
            s64: i64,
            u64: u64,
            float32: f32,
            float64: f64,
            char: u32,
            string: []const u8,
        },
        record: []const ComponentValue,
        variant: struct {
            discriminant: u32,
            payload: ?*const ComponentValue,
        },
        list: []const ComponentValue,
        flags: []const bool,
        @"enum": u32,
        option: ?*const ComponentValue,
        result: union(enum) {
            ok: ?*const ComponentValue,
            err: ?*const ComponentValue,
        },

        pub fn deinit(self: ComponentValue, allocator: std.mem.Allocator) void {
            switch (self) {
                .primitive => |p| {
                    if (p == .string) {
                        allocator.free(p.string);
                    }
                },
                .record => |r| {
                    for (r) |val| {
                        val.deinit(allocator);
                    }
                    allocator.free(r);
                },
                .variant => |v| {
                    if (v.payload) |payload| {
                        payload.deinit(allocator);
                        allocator.destroy(payload);
                    }
                },
                .list => |l| {
                    for (l) |val| {
                        val.deinit(allocator);
                    }
                    allocator.free(l);
                },
                .flags => |f| {
                    allocator.free(f);
                },
                .@"enum" => {},
                .option => |o| {
                    if (o) |val| {
                        val.deinit(allocator);
                        allocator.destroy(val);
                    }
                },
                .result => |r| {
                    switch (r) {
                        .ok => |ok| {
                            if (ok) |val| {
                                val.deinit(allocator);
                                allocator.destroy(val);
                            }
                        },
                        .err => |err| {
                            if (err) |val| {
                                val.deinit(allocator);
                                allocator.destroy(val);
                            }
                        },
                    }
                },
            }
        }
    };

    /// Lifts a string from guest linear memory to host heap (canon lift).
    pub fn canonLiftString(store: *vm.Store, address: i32, length: usize, allocator: std.mem.Allocator) ![]const u8 {
        if (store.mems.items.len == 0) return error.MemoryOutOfBounds;
        const mem = &store.mems.items[0];
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();

        if (address < 0) return error.MemoryOutOfBounds;
        const uaddr: usize = @intCast(address);
        if (uaddr > mem.data.len or length > mem.data.len - uaddr) return error.MemoryOutOfBounds;

        const slice = mem.data[uaddr .. uaddr + length];
        if (!std.unicode.utf8ValidateSlice(slice)) return error.InvalidUtf8;

        const dest = try allocator.alloc(u8, length);
        @memcpy(dest[0..length], slice);
        return dest;
    }

    /// Lowers a string from host to guest linear memory (canon lower).
    pub fn canonLowerString(store: *vm.Store, address: i32, max_length: usize, source: []const u8) !void {
        if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidUtf8;
        if (store.mems.items.len == 0) return error.MemoryOutOfBounds;
        const mem = &store.mems.items[0];
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();

        if (address < 0) return error.MemoryOutOfBounds;
        const uaddr: usize = @intCast(address);
        const write_len = @min(max_length, source.len);
        if (uaddr > mem.data.len or write_len > mem.data.len - uaddr) return error.MemoryOutOfBounds;

        @memcpy(mem.data[uaddr .. uaddr + write_len], source[0..write_len]);
    }

    fn alignForward(val: usize, alignment: usize) !usize {
        if (alignment == 0) return error.MemoryOutOfBounds;
        const rem = val % alignment;
        if (rem == 0) return val;
        return std.math.add(usize, val, alignment - rem) catch error.MemoryOutOfBounds;
    }

    fn isValidUnicodeScalar(cp: u32) bool {
        return cp <= 0x10FFFF and !(cp >= 0xD800 and cp <= 0xDFFF);
    }

    /// Performs generic lift (canon lift) of a WIT type from guest linear memory.
    pub fn canonLift(store: *vm.Store, address: i32, comp_type: ComponentType, allocator: std.mem.Allocator) !ComponentValue {
        if (store.mems.items.len == 0) return error.MemoryOutOfBounds;
        const mem = &store.mems.items[0];
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();

        if (address < 0) return error.MemoryOutOfBounds;
        const uaddr = @as(u64, @intCast(address));

        return try canonLiftInternal(mem.data, uaddr, comp_type, allocator);
    }

    fn canonLiftInternal(data: []const u8, addr: u64, comp_type: ComponentType, allocator: std.mem.Allocator) !ComponentValue {
        if (addr > data.len) return error.MemoryOutOfBounds;
        const uaddr: usize = @intCast(addr);
        switch (comp_type) {
            .primitive => |p| {
                const layout = comp_type.getLayout();
                if (layout.size > data.len - uaddr) return error.MemoryOutOfBounds;
                switch (p) {
                    .bool => return .{ .primitive = .{ .bool = data[uaddr] != 0 } },
                    .s8 => return .{ .primitive = .{ .s8 = @bitCast(data[uaddr]) } },
                    .u8 => return .{ .primitive = .{ .u8 = data[uaddr] } },
                    .s16 => return .{ .primitive = .{ .s16 = std.mem.readInt(i16, data[uaddr..][0..2], .little) } },
                    .u16 => return .{ .primitive = .{ .u16 = std.mem.readInt(u16, data[uaddr..][0..2], .little) } },
                    .s32 => return .{ .primitive = .{ .s32 = std.mem.readInt(i32, data[uaddr..][0..4], .little) } },
                    .u32 => return .{ .primitive = .{ .u32 = std.mem.readInt(u32, data[uaddr..][0..4], .little) } },
                    .s64 => return .{ .primitive = .{ .s64 = std.mem.readInt(i64, data[uaddr..][0..8], .little) } },
                    .u64 => return .{ .primitive = .{ .u64 = std.mem.readInt(u64, data[uaddr..][0..8], .little) } },
                    .float32 => return .{ .primitive = .{ .float32 = @bitCast(std.mem.readInt(u32, data[uaddr..][0..4], .little)) } },
                    .float64 => return .{ .primitive = .{ .float64 = @bitCast(std.mem.readInt(u64, data[uaddr..][0..8], .little)) } },
                    .char => {
                        const cp = std.mem.readInt(u32, data[uaddr..][0..4], .little);
                        if (!isValidUnicodeScalar(cp)) return error.InvalidUnicodeScalar;
                        return .{ .primitive = .{ .char = cp } };
                    },
                    .string => {
                        const str_ptr: usize = std.mem.readInt(u32, data[uaddr..][0..4], .little);
                        const str_len: usize = std.mem.readInt(u32, data[uaddr + 4 ..][0..4], .little);
                        if (str_ptr > data.len or str_len > data.len - str_ptr) return error.MemoryOutOfBounds;
                        const slice = data[str_ptr .. str_ptr + str_len];
                        if (!std.unicode.utf8ValidateSlice(slice)) return error.InvalidUtf8;
                        const str_val = try allocator.alloc(u8, str_len);
                        @memcpy(str_val, slice);
                        return .{ .primitive = .{ .string = str_val } };
                    },
                }
            },
            .record => |r| {
                var fields = try allocator.alloc(ComponentValue, r.fields.len);
                var initialized_count: usize = 0;
                errdefer {
                    for (fields[0..initialized_count]) |val| {
                        val.deinit(allocator);
                    }
                    allocator.free(fields);
                }
                var offset: usize = 0;
                for (r.fields, 0..) |field, i| {
                    const fl = field.type.getLayout();
                    offset = try alignForward(offset, fl.alignment);
                    const field_addr = std.math.add(u64, addr, offset) catch return error.MemoryOutOfBounds;
                    fields[i] = try canonLiftInternal(data, field_addr, field.type, allocator);
                    initialized_count += 1;
                    offset = std.math.add(usize, offset, fl.size) catch return error.MemoryOutOfBounds;
                }
                return .{ .record = fields };
            },
            .variant => |v| {
                const disc_size: usize = if (v.cases.len <= 256) 1 else if (v.cases.len <= 65536) 2 else 4;
                if (disc_size > data.len - uaddr) return error.MemoryOutOfBounds;
                const disc: u32 = switch (disc_size) {
                    1 => data[uaddr],
                    2 => std.mem.readInt(u16, data[uaddr..][0..2], .little),
                    4 => std.mem.readInt(u32, data[uaddr..][0..4], .little),
                    else => unreachable,
                };
                if (disc >= v.cases.len) return error.InvalidVariantDiscriminant;

                const c = v.cases[disc];
                var max_align = disc_size;
                for (v.cases) |case| {
                    if (case.type) |ct| {
                        const cl = ct.getLayout();
                        if (cl.alignment > max_align) max_align = cl.alignment;
                    }
                }
                var offset = disc_size;
                offset = try alignForward(offset, max_align);

                var payload: ?*ComponentValue = null;
                if (c.type) |ct| {
                    const p_ptr = try allocator.create(ComponentValue);
                    errdefer allocator.destroy(p_ptr);
                    const payload_addr = std.math.add(u64, addr, offset) catch return error.MemoryOutOfBounds;
                    p_ptr.* = try canonLiftInternal(data, payload_addr, ct, allocator);
                    payload = p_ptr;
                }
                return .{ .variant = .{ .discriminant = disc, .payload = payload } };
            },
            .list => |l| {
                if (8 > data.len - uaddr) return error.MemoryOutOfBounds;
                const list_ptr: usize = std.mem.readInt(u32, data[uaddr..][0..4], .little);
                const list_len: usize = std.mem.readInt(u32, data[uaddr + 4 ..][0..4], .little);

                const el_layout = l.element.getLayout();
                if (el_layout.size == 0 and list_len > @min(data.len, 65_536)) return error.MemoryOutOfBounds;
                const total_bytes = std.math.mul(usize, list_len, el_layout.size) catch return error.MemoryOutOfBounds;
                if (list_ptr > data.len or total_bytes > data.len - list_ptr) return error.MemoryOutOfBounds;

                var elements = try allocator.alloc(ComponentValue, list_len);
                var initialized_count: usize = 0;
                errdefer {
                    for (elements[0..initialized_count]) |val| {
                        val.deinit(allocator);
                    }
                    allocator.free(elements);
                }

                var i: usize = 0;
                while (i < list_len) : (i += 1) {
                    const elem_addr = @as(u64, list_ptr) + @as(u64, i) * @as(u64, el_layout.size);
                    elements[i] = try canonLiftInternal(data, elem_addr, l.element.*, allocator);
                    initialized_count += 1;
                }
                return .{ .list = elements };
            },
            .flags => |f| {
                const count = f.names.len;
                const size: usize = if (count == 0) 0 else if (count <= 8) 1 else if (count <= 16) 2 else 4 * ((count + 31) / 32);
                if (size > data.len - uaddr) return error.MemoryOutOfBounds;

                var flags = try allocator.alloc(bool, count);
                errdefer allocator.free(flags);

                var i: usize = 0;
                while (i < count) : (i += 1) {
                    const byte_idx = i / 8;
                    const bit_idx: u3 = @intCast(i % 8);
                    flags[i] = (data[uaddr + byte_idx] & (@as(u8, 1) << bit_idx)) != 0;
                }
                return .{ .flags = flags };
            },
            .@"enum" => |e| {
                const size: usize = if (e.names.len <= 256) 1 else if (e.names.len <= 65536) 2 else 4;
                if (size > data.len - uaddr) return error.MemoryOutOfBounds;
                const val: u32 = switch (size) {
                    1 => data[uaddr],
                    2 => std.mem.readInt(u16, data[uaddr..][0..2], .little),
                    4 => std.mem.readInt(u32, data[uaddr..][0..4], .little),
                    else => unreachable,
                };
                if (val >= e.names.len) return error.InvalidEnumDiscriminant;
                return .{ .@"enum" = val };
            },
            .option => |o| {
                if (1 > data.len - uaddr) return error.MemoryOutOfBounds;
                if (data[uaddr] > 1) return error.InvalidVariantDiscriminant;
                const has_val = data[uaddr] == 1;
                const ol = o.inner.getLayout();
                const max_align = @max(@as(usize, 1), ol.alignment);
                var offset: usize = 1;
                offset = try alignForward(offset, max_align);

                var payload: ?*ComponentValue = null;
                if (has_val) {
                    const p_ptr = try allocator.create(ComponentValue);
                    errdefer allocator.destroy(p_ptr);
                    const payload_addr = std.math.add(u64, addr, offset) catch return error.MemoryOutOfBounds;
                    p_ptr.* = try canonLiftInternal(data, payload_addr, o.inner.*, allocator);
                    payload = p_ptr;
                }
                return .{ .option = payload };
            },
            .result => |r| {
                if (1 > data.len - uaddr) return error.MemoryOutOfBounds;
                if (data[uaddr] > 1) return error.InvalidVariantDiscriminant;
                const is_err = data[uaddr] == 1;
                var max_align: usize = 1;
                if (r.ok) |ok| max_align = @max(max_align, ok.getLayout().alignment);
                if (r.err) |err| max_align = @max(max_align, err.getLayout().alignment);
                var offset: usize = 1;
                offset = try alignForward(offset, max_align);
                const payload_addr = std.math.add(u64, addr, offset) catch return error.MemoryOutOfBounds;

                if (!is_err) {
                    var payload: ?*ComponentValue = null;
                    if (r.ok) |ok| {
                        const p_ptr = try allocator.create(ComponentValue);
                        errdefer allocator.destroy(p_ptr);
                        p_ptr.* = try canonLiftInternal(data, payload_addr, ok.*, allocator);
                        payload = p_ptr;
                    }
                    return .{ .result = .{ .ok = payload } };
                } else {
                    var payload: ?*ComponentValue = null;
                    if (r.err) |err| {
                        const p_ptr = try allocator.create(ComponentValue);
                        errdefer allocator.destroy(p_ptr);
                        p_ptr.* = try canonLiftInternal(data, payload_addr, err.*, allocator);
                        payload = p_ptr;
                    }
                    return .{ .result = .{ .err = payload } };
                }
            },
            .tuple => |t| {
                const fields = try allocator.alloc(ComponentValue, t.fields.len);
                var count: usize = 0;
                errdefer {
                    for (fields[0..count]) |v| v.deinit(allocator);
                    allocator.free(fields);
                }
                var offset: usize = 0;
                for (t.fields, 0..) |ft, i| {
                    const fl = ft.getLayout();
                    offset = try alignForward(offset, fl.alignment);
                    const field_addr = std.math.add(u64, addr, offset) catch return error.MemoryOutOfBounds;
                    fields[i] = try canonLiftInternal(data, field_addr, ft, allocator);
                    count += 1;
                    offset = std.math.add(usize, offset, fl.size) catch return error.MemoryOutOfBounds;
                }
                return .{ .record = fields };
            },
            .own, .borrow => {
                if (4 > data.len - uaddr) return error.MemoryOutOfBounds;
                return .{ .primitive = .{ .u32 = std.mem.readInt(u32, data[uaddr..][0..4], .little) } };
            },
        }
    }

    /// Performs generic lower (canon lower) of a WIT type to guest linear memory.
    pub fn canonLower(store: *vm.Store, address: i32, comp_type: ComponentType, value: ComponentValue) !void {
        if (store.mems.items.len == 0) return error.MemoryOutOfBounds;
        const mem = &store.mems.items[0];
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();

        if (address < 0) return error.MemoryOutOfBounds;
        const uaddr = @as(u64, @intCast(address));

        try canonLowerInternal(mem.data, uaddr, comp_type, value);
    }

    fn canonLowerInternal(data: []u8, addr: u64, comp_type: ComponentType, value: ComponentValue) !void {
        if (addr > data.len) return error.MemoryOutOfBounds;
        const uaddr: usize = @intCast(addr);
        switch (comp_type) {
            .primitive => |p| {
                if (value != .primitive) return error.CanonicalTypeMismatch;
                if (!std.mem.eql(u8, @tagName(std.meta.activeTag(value.primitive)), @tagName(p))) {
                    return error.CanonicalTypeMismatch;
                }
                const layout = comp_type.getLayout();
                if (layout.size > data.len - uaddr) return error.MemoryOutOfBounds;
                switch (p) {
                    .bool => data[uaddr] = if (value.primitive.bool) 1 else 0,
                    .s8 => data[uaddr] = @bitCast(value.primitive.s8),
                    .u8 => data[uaddr] = value.primitive.u8,
                    .s16 => std.mem.writeInt(i16, data[uaddr..][0..2], value.primitive.s16, .little),
                    .u16 => std.mem.writeInt(u16, data[uaddr..][0..2], value.primitive.u16, .little),
                    .s32 => std.mem.writeInt(i32, data[uaddr..][0..4], value.primitive.s32, .little),
                    .u32 => std.mem.writeInt(u32, data[uaddr..][0..4], value.primitive.u32, .little),
                    .s64 => std.mem.writeInt(i64, data[uaddr..][0..8], value.primitive.s64, .little),
                    .u64 => std.mem.writeInt(u64, data[uaddr..][0..8], value.primitive.u64, .little),
                    .float32 => std.mem.writeInt(u32, data[uaddr..][0..4], @bitCast(value.primitive.float32), .little),
                    .float64 => std.mem.writeInt(u64, data[uaddr..][0..8], @bitCast(value.primitive.float64), .little),
                    .char => {
                        if (!isValidUnicodeScalar(value.primitive.char)) return error.InvalidUnicodeScalar;
                        std.mem.writeInt(u32, data[uaddr..][0..4], value.primitive.char, .little);
                    },
                    .string => {
                        if (!std.unicode.utf8ValidateSlice(value.primitive.string)) return error.InvalidUtf8;
                        const str_ptr: usize = std.mem.readInt(u32, data[uaddr..][0..4], .little);
                        const str_len = std.math.cast(u32, value.primitive.string.len) orelse return error.MemoryOutOfBounds;
                        if (str_ptr > data.len or str_len > data.len - str_ptr) return error.MemoryOutOfBounds;
                        @memcpy(data[str_ptr .. str_ptr + str_len], value.primitive.string);
                        std.mem.writeInt(u32, data[uaddr + 4 ..][0..4], str_len, .little);
                    },
                }
            },
            .record => |r| {
                if (value != .record or value.record.len != r.fields.len) return error.CanonicalTypeMismatch;
                var offset: usize = 0;
                for (r.fields, 0..) |field, i| {
                    const fl = field.type.getLayout();
                    offset = try alignForward(offset, fl.alignment);
                    const field_addr = std.math.add(u64, addr, offset) catch return error.MemoryOutOfBounds;
                    try canonLowerInternal(data, field_addr, field.type, value.record[i]);
                    offset = std.math.add(usize, offset, fl.size) catch return error.MemoryOutOfBounds;
                }
            },
            .variant => |v| {
                if (value != .variant) return error.CanonicalTypeMismatch;
                if (value.variant.discriminant >= v.cases.len) return error.InvalidVariantDiscriminant;
                const disc_size: usize = if (v.cases.len <= 256) 1 else if (v.cases.len <= 65536) 2 else 4;
                if (disc_size > data.len - uaddr) return error.MemoryOutOfBounds;
                switch (disc_size) {
                    1 => data[uaddr] = @intCast(value.variant.discriminant),
                    2 => std.mem.writeInt(u16, data[uaddr..][0..2], @intCast(value.variant.discriminant), .little),
                    4 => std.mem.writeInt(u32, data[uaddr..][0..4], value.variant.discriminant, .little),
                    else => unreachable,
                }
                var max_align = disc_size;
                for (v.cases) |case| {
                    if (case.type) |ct| {
                        const cl = ct.getLayout();
                        if (cl.alignment > max_align) max_align = cl.alignment;
                    }
                }
                var offset = disc_size;
                offset = try alignForward(offset, max_align);

                const c = v.cases[value.variant.discriminant];
                if (c.type) |ct| {
                    const payload = value.variant.payload orelse return error.CanonicalTypeMismatch;
                    const payload_addr = std.math.add(u64, addr, offset) catch return error.MemoryOutOfBounds;
                    try canonLowerInternal(data, payload_addr, ct, payload.*);
                } else if (value.variant.payload != null) {
                    return error.CanonicalTypeMismatch;
                }
            },
            .list => |l| {
                if (value != .list) return error.CanonicalTypeMismatch;
                if (8 > data.len - uaddr) return error.MemoryOutOfBounds;
                const list_ptr: usize = std.mem.readInt(u32, data[uaddr..][0..4], .little);
                const list_len = std.math.cast(u32, value.list.len) orelse return error.MemoryOutOfBounds;

                const el_layout = l.element.getLayout();
                const total_bytes = std.math.mul(usize, list_len, el_layout.size) catch return error.MemoryOutOfBounds;
                if (list_ptr > data.len or total_bytes > data.len - list_ptr) return error.MemoryOutOfBounds;

                std.mem.writeInt(u32, data[uaddr + 4 ..][0..4], list_len, .little);

                for (value.list, 0..) |val, i| {
                    const elem_addr = @as(u64, list_ptr) + @as(u64, i) * @as(u64, el_layout.size);
                    try canonLowerInternal(data, elem_addr, l.element.*, val);
                }
            },
            .flags => |f| {
                if (value != .flags or value.flags.len != f.names.len) return error.CanonicalTypeMismatch;
                const count = f.names.len;
                const size: usize = if (count == 0) 0 else if (count <= 8) 1 else if (count <= 16) 2 else 4 * ((count + 31) / 32);
                if (size > data.len - uaddr) return error.MemoryOutOfBounds;

                @memset(data[uaddr .. uaddr + size], 0);
                for (value.flags, 0..) |flag, i| {
                    if (flag) {
                        const byte_idx = i / 8;
                        const bit_idx: u3 = @intCast(i % 8);
                        data[uaddr + byte_idx] |= (@as(u8, 1) << bit_idx);
                    }
                }
            },
            .@"enum" => |e| {
                if (value != .@"enum") return error.CanonicalTypeMismatch;
                if (value.@"enum" >= e.names.len) return error.InvalidEnumDiscriminant;
                const size: usize = if (e.names.len <= 256) 1 else if (e.names.len <= 65536) 2 else 4;
                if (size > data.len - uaddr) return error.MemoryOutOfBounds;
                switch (size) {
                    1 => data[uaddr] = @intCast(value.@"enum"),
                    2 => std.mem.writeInt(u16, data[uaddr..][0..2], @intCast(value.@"enum"), .little),
                    4 => std.mem.writeInt(u32, data[uaddr..][0..4], value.@"enum", .little),
                    else => unreachable,
                }
            },
            .option => |o| {
                if (value != .option) return error.CanonicalTypeMismatch;
                if (1 > data.len - uaddr) return error.MemoryOutOfBounds;
                const ol = o.inner.getLayout();
                const max_align = @max(@as(usize, 1), ol.alignment);
                var offset: usize = 1;
                offset = try alignForward(offset, max_align);

                if (value.option) |payload| {
                    data[uaddr] = 1;
                    const payload_addr = std.math.add(u64, addr, offset) catch return error.MemoryOutOfBounds;
                    try canonLowerInternal(data, payload_addr, o.inner.*, payload.*);
                } else {
                    data[uaddr] = 0;
                }
            },
            .result => |r| {
                if (value != .result) return error.CanonicalTypeMismatch;
                if (1 > data.len - uaddr) return error.MemoryOutOfBounds;
                var max_align: usize = 1;
                if (r.ok) |ok| max_align = @max(max_align, ok.getLayout().alignment);
                if (r.err) |err| max_align = @max(max_align, err.getLayout().alignment);
                var offset: usize = 1;
                offset = try alignForward(offset, max_align);
                const payload_addr = std.math.add(u64, addr, offset) catch return error.MemoryOutOfBounds;

                switch (value.result) {
                    .ok => |ok_val| {
                        data[uaddr] = 0;
                        if (r.ok) |ok_type| {
                            const payload = ok_val orelse return error.CanonicalTypeMismatch;
                            try canonLowerInternal(data, payload_addr, ok_type.*, payload.*);
                        } else if (ok_val != null) {
                            return error.CanonicalTypeMismatch;
                        }
                    },
                    .err => |err_val| {
                        data[uaddr] = 1;
                        if (r.err) |err_type| {
                            const payload = err_val orelse return error.CanonicalTypeMismatch;
                            try canonLowerInternal(data, payload_addr, err_type.*, payload.*);
                        } else if (err_val != null) {
                            return error.CanonicalTypeMismatch;
                        }
                    },
                }
            },
            .tuple => |t| {
                if (value != .record or value.record.len != t.fields.len) return error.CanonicalTypeMismatch;
                var offset: usize = 0;
                for (t.fields, 0..) |ft, i| {
                    const fl = ft.getLayout();
                    offset = try alignForward(offset, fl.alignment);
                    const field_addr = std.math.add(u64, addr, offset) catch return error.MemoryOutOfBounds;
                    try canonLowerInternal(data, field_addr, ft, value.record[i]);
                    offset = std.math.add(usize, offset, fl.size) catch return error.MemoryOutOfBounds;
                }
            },
            .own, .borrow => {
                if (value != .primitive or value.primitive != .u32) return error.CanonicalTypeMismatch;
                if (4 > data.len - uaddr) return error.MemoryOutOfBounds;
                std.mem.writeInt(u32, data[uaddr..][0..4], value.primitive.u32, .little);
            },
        }
    }

    /// Resource ownership tracker and complex resource cleanup manager.
    pub const ResourceTracker = struct {
        allocator: std.mem.Allocator,
        active_resources: std.AutoHashMap(i32, *anyopaque),
        destructors: std.AutoHashMap(i32, *const fn (std.mem.Allocator, *anyopaque) void),
        next_id: i32 = 1,
        mutex: BlockingMutex = .{},

        pub fn init(allocator: std.mem.Allocator) ResourceTracker {
            return .{
                .allocator = allocator,
                .active_resources = std.AutoHashMap(i32, *anyopaque).init(allocator),
                .destructors = std.AutoHashMap(i32, *const fn (std.mem.Allocator, *anyopaque) void).init(allocator),
            };
        }

        pub fn deinit(self: *ResourceTracker) void {
            self.mutex.lock();
            defer self.mutex.unlock();

            var it = self.active_resources.iterator();
            while (it.next()) |entry| {
                if (self.destructors.get(entry.key_ptr.*)) |dtor| {
                    dtor(self.allocator, entry.value_ptr.*);
                }
            }
            self.active_resources.deinit();
            self.destructors.deinit();
        }

        pub fn track(self: *ResourceTracker, ptr: *anyopaque, dtor: *const fn (std.mem.Allocator, *anyopaque) void) !i32 {
            self.mutex.lock();
            defer self.mutex.unlock();

            if (self.next_id == std.math.maxInt(i32)) return error.ResourceTableFull;
            while (self.active_resources.contains(self.next_id)) {
                if (self.next_id == std.math.maxInt(i32)) return error.ResourceTableFull;
                self.next_id += 1;
            }
            const id = self.next_id;
            try self.active_resources.put(id, ptr);
            errdefer _ = self.active_resources.remove(id);
            try self.destructors.put(id, dtor);
            self.next_id += 1;
            return id;
        }

        pub fn untrackAndDestroy(self: *ResourceTracker, id: i32) bool {
            self.mutex.lock();
            const entry = self.active_resources.fetchRemove(id) orelse {
                self.mutex.unlock();
                return false;
            };
            const dtor_entry = self.destructors.fetchRemove(id);
            self.mutex.unlock();

            if (dtor_entry) |de| {
                de.value(self.allocator, entry.value);
            }
            return true;
        }
    };

    /// Canonical ABI 3.0 Asynchronous Stream & Future Channel Table
    /// Bridges guest linear memory with WasmFX Fibers and thread-safe Zero-Copy Ring Buffers.
    pub const AsyncChannelTable = struct {
        engine: preview3.WasiPreview3Engine,

        pub fn init(allocator: std.mem.Allocator, default_stream_capacity: usize) !AsyncChannelTable {
            return .{
                .engine = try preview3.WasiPreview3Engine.init(allocator, default_stream_capacity),
            };
        }

        pub fn deinit(self: *AsyncChannelTable) void {
            self.engine.deinit();
        }

        pub fn createStream(self: *AsyncChannelTable, capacity: usize) !u32 {
            return self.engine.resources.createStreamResource(capacity, null);
        }

        pub fn createFuture(self: *AsyncChannelTable) !u32 {
            return self.engine.resources.createFutureResource(null);
        }

        /// Canonical `stream.write` from guest linear memory into zero-copy ring buffer
        pub fn stream_write(self: *AsyncChannelTable, memory: []const u8, handle: u32, ptr: usize, len: usize) !usize {
            if (ptr > memory.len or len > memory.len - ptr) return error.MemoryOutOfBounds;
            return self.engine.stream_write(handle, memory[ptr .. ptr + len]);
        }

        /// Canonical `stream.read` from zero-copy ring buffer into guest linear memory
        pub fn stream_read(self: *AsyncChannelTable, memory: []u8, handle: u32, ptr: usize, max_len: usize) !usize {
            if (ptr > memory.len or max_len > memory.len - ptr) return error.MemoryOutOfBounds;
            return self.engine.stream_read(handle, memory[ptr .. ptr + max_len]);
        }

        /// Canonical `future.await` lowering resolved payload into guest linear memory
        pub fn future_await(self: *AsyncChannelTable, memory: []u8, handle: u32, dest_ptr: usize, max_len: usize) !usize {
            if (dest_ptr > memory.len or max_len > memory.len - dest_ptr) return error.MemoryOutOfBounds;
            return try self.engine.future_await_into(handle, memory[dest_ptr .. dest_ptr + max_len]);
        }

        /// Canonical `async.poll` over guest linear memory handle array
        pub fn async_poll(self: *AsyncChannelTable, handles: []const u32, ready_out: []bool) !usize {
            return self.engine.async_poll(handles, ready_out);
        }
    };
};
