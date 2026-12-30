//! component/decoder.zig — Component Model binary decoder (spec subset).
//!
//! Decodes a component in the encoding of the Component Model Binary.md:
//! header version 0x0d (the legacy 0x0a version word is also accepted, as
//! before) and the section subset the v1 CLI host consumes:
//!   1 core module, 2 core instance, 6 alias, 7 type, 8 canon, 11 export.
//! Custom sections (0) carry no semantics and are skipped. Any other
//! section is a named error (UnsupportedComponentSection), never silently
//! ignored. Canon definitions other than `lift` are named errors as well,
//! and so is any lift option other than `async`.

const std = @import("std");
const component = @import("../component.zig");
const module = @import("../module.zig");

const Component = component.Component;
const ComponentType = component.ComponentType;

pub const ComponentDecoder = struct {
    data: []const u8,
    pos: usize,
    depth: usize = 0,

    pub fn init(data: []const u8) ComponentDecoder {
        return .{
            .data = data,
            .pos = 0,
            .depth = 0,
        };
    }

    fn readByte(self: *ComponentDecoder) !u8 {
        if (self.pos >= self.data.len) return error.UnexpectedEOF;
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }

    fn readBytes(self: *ComponentDecoder, count: usize) ![]const u8 {
        if (count > self.data.len - self.pos) return error.UnexpectedEOF;
        const b = self.data[self.pos .. self.pos + count];
        self.pos += count;
        return b;
    }

    fn readVarUint(self: *ComponentDecoder, comptime T: type) !T {
        var result: T = 0;
        var shift: u8 = 0;
        while (true) {
            const byte = try self.readByte();
            if (shift >= @typeInfo(T).int.bits) return error.IntegerOverflow;
            result |= @as(T, byte & 0x7F) << @intCast(shift);
            if (byte & 0x80 == 0) break;
            shift += 7;
        }
        return result;
    }

    fn readVarInt(self: *ComponentDecoder, comptime T: type) !T {
        var result: T = 0;
        var shift: u8 = 0;
        while (true) {
            const byte = try self.readByte();
            if (shift >= @typeInfo(T).int.bits) return error.IntegerOverflow;
            result |= @as(T, byte & 0x7F) << @intCast(shift);
            shift += 7;
            if (byte & 0x80 == 0) {
                if (shift < @typeInfo(T).int.bits and byte & 0x40 != 0) {
                    result |= -(@as(T, 1) << @intCast(shift));
                }
                break;
            }
        }
        return result;
    }

    fn readStringAlloc(self: *ComponentDecoder, allocator: std.mem.Allocator) ![]const u8 {
        const len = try self.readVarUint(usize);
        const bytes = try self.readBytes(len);
        return try allocator.dupe(u8, bytes);
    }

    /// Reads a name and discards it (used for parameter labels, which the
    /// runtime does not need to keep).
    fn skipName(self: *ComponentDecoder) !void {
        const len = try self.readVarUint(usize);
        _ = try self.readBytes(len);
    }

    pub fn decode(self: *ComponentDecoder, allocator: std.mem.Allocator) !Component {
        var comp = Component.init(allocator);
        errdefer comp.deinit();

        const magic = try self.readBytes(4);
        if (!std.mem.eql(u8, magic, "\x00asm")) return error.InvalidMagic;
        const version = try self.readBytes(4);
        const ver_u16 = std.mem.readInt(u16, version[0..2], .little);
        const layer_u16 = std.mem.readInt(u16, version[2..4], .little);
        if (layer_u16 != 0x0001) return error.InvalidVersion;
        if (ver_u16 != 0x000A and ver_u16 != 0x000D) return error.InvalidVersion;

        while (self.pos < self.data.len) {
            const section_id = try self.readByte();
            const section_len = try self.readVarUint(usize);
            if (section_len > self.data.len - self.pos) return error.MalformedSection;

            const section_bytes = self.data[self.pos .. self.pos + section_len];
            self.pos += section_len;

            var sec_dec = ComponentDecoder.init(section_bytes);

            switch (section_id) {
                0 => {}, // Custom section: no semantics, skipped by spec.
                1 => { // Core module section
                    var core_dec = @import("../decoder.zig").Decoder.init(section_bytes);
                    const mod = try allocator.create(module.Module);
                    errdefer allocator.destroy(mod);
                    mod.* = try core_dec.decode(allocator);
                    errdefer mod.deinit();
                    try comp.modules.append(allocator, mod);
                },
                2 => try sec_dec.decodeCoreInstanceSection(allocator, &comp),
                6 => try sec_dec.decodeAliasSection(allocator, &comp),
                7 => try sec_dec.decodeTypeSection(allocator, &comp),
                8 => try sec_dec.decodeCanonSection(allocator, &comp),
                11 => try sec_dec.decodeExportSection(allocator, &comp),
                // Core type (3), nested component (4), instance (5), start (9),
                // import (10) and value (12) sections are outside the v1
                // hosting subset: named error, never silently ignored.
                3, 4, 5, 9, 10, 12 => return error.UnsupportedComponentSection,
                else => return error.MalformedSection,
            }

            if (section_id != 1 and sec_dec.pos != section_bytes.len) {
                return error.MalformedSection;
            }
        }

        return comp;
    }

    fn decodeCoreInstanceSection(self: *ComponentDecoder, allocator: std.mem.Allocator, comp: *Component) !void {
        const count = try self.readVarUint(u32);
        if (count > self.data.len - self.pos) return error.MalformedSection;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const form = try self.readByte();
            switch (form) {
                0x00 => { // Instantiate a core module
                    const module_idx = try self.readVarUint(u32);
                    const arg_count = try self.readVarUint(u32);
                    if (arg_count > self.data.len - self.pos) return error.MalformedSection;
                    const args = try allocator.alloc(component.ComponentInstanceArg, arg_count);
                    var init_args: u32 = 0;
                    errdefer {
                        for (args[0..init_args]) |arg| {
                            allocator.free(arg.name);
                        }
                        allocator.free(args);
                    }
                    while (init_args < arg_count) : (init_args += 1) {
                        const name = try self.readStringAlloc(allocator);
                        errdefer allocator.free(name);
                        const kind = try self.readByte();
                        const index = try self.readVarUint(u32);
                        args[init_args] = .{ .name = name, .kind = kind, .index = index };
                    }
                    try comp.instances.append(allocator, .{
                        .module_idx = module_idx,
                        .args = args,
                    });
                },
                // The inline-exports form (0x01) is outside the v1 subset.
                0x01 => return error.UnsupportedComponentDefinition,
                else => return error.MalformedSection,
            }
        }
    }

    fn readSort(self: *ComponentDecoder) !struct { sort: component.Sort, core_sort: component.CoreSort } {
        const sort_byte = try self.readByte();
        switch (sort_byte) {
            0x00 => {
                const core_byte = try self.readByte();
                const core_sort: component.CoreSort = switch (core_byte) {
                    0x00 => .func,
                    0x01 => .table,
                    0x02 => .memory,
                    0x03 => .global,
                    0x04 => .tag,
                    0x10 => .type,
                    0x11 => .module,
                    0x12 => .instance,
                    else => return error.MalformedSection,
                };
                return .{ .sort = .core, .core_sort = core_sort };
            },
            0x01 => return .{ .sort = .func, .core_sort = .func },
            0x02 => return .{ .sort = .value, .core_sort = .func },
            0x03 => return .{ .sort = .type, .core_sort = .func },
            0x04 => return .{ .sort = .component, .core_sort = .func },
            0x05 => return .{ .sort = .instance, .core_sort = .func },
            else => return error.MalformedSection,
        }
    }

    fn decodeAliasSection(self: *ComponentDecoder, allocator: std.mem.Allocator, comp: *Component) !void {
        const count = try self.readVarUint(u32);
        if (count > self.data.len - self.pos) return error.MalformedSection;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const s = try self.readSort();
            const target_kind = try self.readByte();
            const target: component.AliasTarget = switch (target_kind) {
                0x00 => .{ .export_of_instance = .{
                    .instance = try self.readVarUint(u32),
                    .name = try self.readStringAlloc(allocator),
                } },
                0x01 => .{ .export_of_core_instance = .{
                    .instance = try self.readVarUint(u32),
                    .name = try self.readStringAlloc(allocator),
                } },
                0x02 => .{ .outer = .{
                    .count = try self.readVarUint(u32),
                    .index = try self.readVarUint(u32),
                } },
                else => return error.MalformedSection,
            };
            var target_transferred = false;
            errdefer if (!target_transferred) switch (target) {
                .export_of_instance => |t| allocator.free(t.name),
                .export_of_core_instance => |t| allocator.free(t.name),
                .outer => {},
            };
            const alias_idx: u32 = @intCast(comp.aliases.items.len);
            try comp.aliases.append(allocator, .{
                .sort = s.sort,
                .core_sort = s.core_sort,
                .target = target,
            });
            target_transferred = true;
            // Track the index spaces the hosting bridge resolves through.
            if (s.sort == .core and s.core_sort == .func) {
                try comp.core_funcs.append(allocator, alias_idx);
            } else if (s.sort == .func) {
                try comp.funcs.append(allocator, .{ .alias = alias_idx });
            }
        }
    }

    fn decodeTypeSection(self: *ComponentDecoder, allocator: std.mem.Allocator, comp: *Component) !void {
        const count = try self.readVarUint(u32);
        if (count > self.data.len - self.pos) return error.MalformedSection;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const save = self.pos;
            const first = try self.readByte();
            switch (first) {
                0x40, 0x43 => { // Function type (0x43 is the async form)
                    var ft = try self.decodeFuncType(allocator);
                    errdefer ft.deinit(allocator);
                    ft.is_async = first == 0x43;
                    try comp.type_defs.append(allocator, .{ .func = ft });
                },
                // Component types (0x41), instance types (0x42) and
                // resource types (0x3f) are outside the v1 subset.
                0x41, 0x42, 0x3F => return error.UnsupportedComponentType,
                else => { // Defined value type
                    self.pos = save;
                    const vt = try self.decodeType(allocator);
                    errdefer vt.deinitType(allocator);
                    try comp.type_defs.append(allocator, .{ .value = vt });
                },
            }
        }
    }

    fn decodeFuncType(self: *ComponentDecoder, allocator: std.mem.Allocator) !component.ComponentFuncType {
        const param_count = try self.readVarUint(u32);
        if (param_count > self.data.len - self.pos) return error.MalformedSection;
        const params = try allocator.alloc(component.ComponentTypeRef, param_count);
        var init_params: u32 = 0;
        errdefer {
            for (params[0..init_params]) |*p| p.deinit(allocator);
            allocator.free(params);
        }
        while (init_params < param_count) : (init_params += 1) {
            try self.skipName(); // Parameter label: parsed, not stored.
            params[init_params] = try self.decodeValTypeRef(allocator);
        }

        var results = std.ArrayList(component.ComponentTypeRef).empty;
        errdefer {
            for (results.items) |*r| r.deinit(allocator);
            results.deinit(allocator);
        }
        const result_tag = try self.readByte();
        switch (result_tag) {
            0x00 => { // Exactly one result
                const r = try self.decodeValTypeRef(allocator);
                try results.append(allocator, r);
            },
            0x01 => { // No results; a trailing 0x00 byte follows
                const tail = try self.readByte();
                if (tail != 0x00) return error.MalformedSection;
            },
            else => return error.MalformedSection,
        }

        return .{
            .params = params,
            .results = try results.toOwnedSlice(allocator),
        };
    }

    /// Decodes a `valtype` in a function signature: either a primitive
    /// (negative SLEB128 tag) or a type index (non-negative SLEB128).
    fn decodeValTypeRef(self: *ComponentDecoder, allocator: std.mem.Allocator) !component.ComponentTypeRef {
        _ = allocator;
        const v = try self.readVarInt(i64);
        if (v >= 0) {
            return .{ .index = @intCast(v) };
        }
        const prim: component.PrimitiveType = switch (v) {
            -1 => .bool,
            -2 => .s8,
            -3 => .u8,
            -4 => .s16,
            -5 => .u16,
            -6 => .s32,
            -7 => .u32,
            -8 => .s64,
            -9 => .u64,
            -10 => .float32,
            -11 => .float64,
            -12 => .char,
            -13 => .string,
            else => return error.InvalidComponentTypeTag,
        };
        return .{ .direct = .{ .primitive = prim } };
    }

    fn decodeCanonSection(self: *ComponentDecoder, allocator: std.mem.Allocator, comp: *Component) !void {
        const count = try self.readVarUint(u32);
        if (count > self.data.len - self.pos) return error.MalformedSection;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const op = try self.readByte();
            switch (op) {
                0x00 => { // Canon lift
                    const sort_byte = try self.readByte();
                    if (sort_byte != 0x00) return error.MalformedSection; // func sort
                    const core_func_idx = try self.readVarUint(u32);
                    const opt_count = try self.readVarUint(u32);
                    if (opt_count > self.data.len - self.pos) return error.MalformedSection;
                    var is_async = false;
                    var opt_i: u32 = 0;
                    while (opt_i < opt_count) : (opt_i += 1) {
                        const opt = try self.readByte();
                        switch (opt) {
                            0x06 => { // async
                                if (is_async) return error.MalformedSection;
                                is_async = true;
                            },
                            // String-encoding, memory, realloc, post-return
                            // and callback options are outside the v1
                            // flat-scalar subset.
                            else => return error.UnsupportedCanonOption,
                        }
                    }
                    const type_idx = try self.readVarUint(u32);
                    try comp.funcs.append(allocator, .{ .lift = .{
                        .core_func_idx = core_func_idx,
                        .type_idx = type_idx,
                        .is_async = is_async,
                    } });
                },
                // Canon lower, resource.*, task.*, stream/future and thread
                // builtins are outside the v1 subset.
                else => return error.UnsupportedCanonDefinition,
            }
        }
    }

    fn decodeExportSection(self: *ComponentDecoder, allocator: std.mem.Allocator, comp: *Component) !void {
        const count = try self.readVarUint(u32);
        if (count > self.data.len - self.pos) return error.MalformedSection;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const name = try self.readExportName(allocator);
            errdefer allocator.free(name);
            const s = try self.readSort();
            const index = try self.readVarUint(u32);
            const has_extern_type = try self.readByte();
            switch (has_extern_type) {
                0x00 => {},
                // An explicit extern-type annotation on an export is
                // outside the v1 subset.
                0x01 => return error.UnsupportedComponentDefinition,
                else => return error.MalformedSection,
            }
            try comp.exports.append(allocator, .{
                .name = name,
                .sort = s.sort,
                .core_sort = s.core_sort,
                .index = index,
            });
        }
    }

    /// Reads `nameattributes`: a kind byte, the byte length of the encoded
    /// extern name, and the name bytes. Attribute lists (kind 0x02) are
    /// parsed and discarded.
    fn readExportName(self: *ComponentDecoder, allocator: std.mem.Allocator) ![]const u8 {
        const kind = try self.readByte();
        switch (kind) {
            0x00, 0x01 => {
                const len = try self.readVarUint(usize);
                const bytes = try self.readBytes(len);
                return try allocator.dupe(u8, bytes);
            },
            0x02 => {
                const len = try self.readVarUint(usize);
                const bytes = try self.readBytes(len);
                const name = try allocator.dupe(u8, bytes);
                errdefer allocator.free(name);
                const attr_count = try self.readVarUint(u32);
                var a: u32 = 0;
                while (a < attr_count) : (a += 1) {
                    const attr_kind = try self.readByte();
                    switch (attr_kind) {
                        0x00, 0x01 => try self.skipName(),
                        0x02 => try self.skipName(),
                        else => return error.MalformedSection,
                    }
                }
                return name;
            },
            else => return error.MalformedSection,
        }
    }

    /// Decodes a defined value type. Tag codes follow Binary.md
    /// (`primvaltype` / `defvaltype`): primitives 0x7f..0x73, record 0x72,
    /// variant 0x71, list 0x70, tuple 0x6f, flags 0x6e, enum 0x6d,
    /// option 0x6b, result 0x6a, own 0x69, borrow 0x68.
    pub fn decodeType(self: *ComponentDecoder, allocator: std.mem.Allocator) !ComponentType {
        if (self.depth >= 100) return error.MalformedSection;
        self.depth += 1;
        defer self.depth -= 1;

        const tag = try self.readByte();
        switch (tag) {
            // Primitives
            0x7F => return .{ .primitive = .bool },
            0x7E => return .{ .primitive = .s8 },
            0x7D => return .{ .primitive = .u8 },
            0x7C => return .{ .primitive = .s16 },
            0x7B => return .{ .primitive = .u16 },
            0x7A => return .{ .primitive = .s32 },
            0x79 => return .{ .primitive = .u32 },
            0x78 => return .{ .primitive = .s64 },
            0x77 => return .{ .primitive = .u64 },
            0x76 => return .{ .primitive = .float32 },
            0x75 => return .{ .primitive = .float64 },
            0x74 => return .{ .primitive = .char },
            0x73 => return .{ .primitive = .string },

            // Record
            0x72 => {
                const field_count = try self.readVarUint(u32);
                if (field_count > self.data.len - self.pos) return error.MalformedSection;
                const fields = try allocator.alloc(component.RecordField, field_count);
                var init_count: u32 = 0;
                errdefer {
                    for (fields[0..init_count]) |field| {
                        allocator.free(field.name);
                        field.type.deinitType(allocator);
                    }
                    allocator.free(fields);
                }
                while (init_count < field_count) : (init_count += 1) {
                    const name = try self.readStringAlloc(allocator);
                    errdefer allocator.free(name);
                    var field_type = try self.decodeType(allocator);
                    errdefer field_type.deinitType(allocator);
                    fields[init_count] = .{ .name = name, .type = field_type };
                }
                return .{ .record = .{ .fields = fields } };
            },

            // Variant (each case carries a trailing 0x00 byte per spec)
            0x71 => {
                const case_count = try self.readVarUint(u32);
                if (case_count > self.data.len - self.pos) return error.MalformedSection;
                const cases = try allocator.alloc(component.VariantCase, case_count);
                var init_count: u32 = 0;
                errdefer {
                    for (cases[0..init_count]) |c| {
                        allocator.free(c.name);
                        if (c.type) |ct| ct.deinitType(allocator);
                    }
                    allocator.free(cases);
                }
                while (init_count < case_count) : (init_count += 1) {
                    const name = try self.readStringAlloc(allocator);
                    errdefer allocator.free(name);
                    const has_payload = try self.readByte();
                    const payload_type = if (has_payload != 0) try self.decodeType(allocator) else null;
                    errdefer if (payload_type) |pt| pt.deinitType(allocator);
                    const tail = try self.readByte();
                    if (tail != 0x00) return error.MalformedSection;
                    cases[init_count] = .{ .name = name, .type = payload_type };
                }
                return .{ .variant = .{ .cases = cases } };
            },

            // List
            0x70 => {
                var elem_type = try self.decodeType(allocator);
                errdefer elem_type.deinitType(allocator);
                const elem_ptr = try allocator.create(ComponentType);
                elem_ptr.* = elem_type;
                return .{ .list = .{ .element = elem_ptr } };
            },

            // Tuple
            0x6F => {
                const field_count = try self.readVarUint(u32);
                if (field_count > self.data.len - self.pos) return error.MalformedSection;
                const fields = try allocator.alloc(ComponentType, field_count);
                var init_count: u32 = 0;
                errdefer {
                    for (fields[0..init_count]) |ft| ft.deinitType(allocator);
                    allocator.free(fields);
                }
                while (init_count < field_count) : (init_count += 1) {
                    fields[init_count] = try self.decodeType(allocator);
                }
                return .{ .tuple = .{ .fields = fields } };
            },

            // Flags
            0x6E => {
                const count = try self.readVarUint(u32);
                if (count > self.data.len - self.pos) return error.MalformedSection;
                const names = try allocator.alloc([]const u8, count);
                var init_count: u32 = 0;
                errdefer {
                    for (names[0..init_count]) |name| allocator.free(name);
                    allocator.free(names);
                }
                while (init_count < count) : (init_count += 1) {
                    names[init_count] = try self.readStringAlloc(allocator);
                }
                return .{ .flags = .{ .names = names } };
            },

            // Enum
            0x6D => {
                const count = try self.readVarUint(u32);
                if (count > self.data.len - self.pos) return error.MalformedSection;
                const names = try allocator.alloc([]const u8, count);
                var init_count: u32 = 0;
                errdefer {
                    for (names[0..init_count]) |name| allocator.free(name);
                    allocator.free(names);
                }
                while (init_count < count) : (init_count += 1) {
                    names[init_count] = try self.readStringAlloc(allocator);
                }
                return .{ .@"enum" = .{ .names = names } };
            },

            // Option
            0x6B => {
                var inner_type = try self.decodeType(allocator);
                errdefer inner_type.deinitType(allocator);
                const inner_ptr = try allocator.create(ComponentType);
                inner_ptr.* = inner_type;
                return .{ .option = .{ .inner = inner_ptr } };
            },

            // Result
            0x6A => {
                const has_ok = try self.readByte();
                const ok_ptr = if (has_ok != 0) blk: {
                    var ok_type = try self.decodeType(allocator);
                    errdefer ok_type.deinitType(allocator);
                    const ptr = try allocator.create(ComponentType);
                    ptr.* = ok_type;
                    break :blk ptr;
                } else null;
                errdefer if (ok_ptr) |ptr| {
                    ptr.deinitType(allocator);
                    allocator.destroy(ptr);
                };

                const has_err = try self.readByte();
                const err_ptr = if (has_err != 0) blk: {
                    var err_type = try self.decodeType(allocator);
                    errdefer err_type.deinitType(allocator);
                    const ptr = try allocator.create(ComponentType);
                    ptr.* = err_type;
                    break :blk ptr;
                } else null;

                return .{ .result = .{ .ok = ok_ptr, .err = err_ptr } };
            },

            // Own / Borrow resource handles
            0x69 => return .{ .own = try self.readVarUint(u32) },
            0x68 => return .{ .borrow = try self.readVarUint(u32) },

            else => return error.InvalidComponentTypeTag,
        }
    }
};

test "ComponentDecoder: rejects invalid layer and unknown core instance form" {
    const allocator = std.testing.allocator;

    const bad_layer = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x02, 0x00 };
    var dec1 = ComponentDecoder.init(&bad_layer);
    try std.testing.expectError(error.InvalidVersion, dec1.decode(allocator));

    const bad_instance_form = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00,
        0x02, 0x02, 0x01, 0x7F, // Core instance section, len=2, count=1, unknown form=0x7F
    };
    var dec2 = ComponentDecoder.init(&bad_instance_form);
    try std.testing.expectError(error.MalformedSection, dec2.decode(allocator));
}

test "ComponentDecoder: import section is a named unsupported error" {
    const allocator = std.testing.allocator;

    const with_import = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00,
        0x0A, 0x02, 0x01, 0x00, // Import section (10), len=2, count=1, ...
    };
    var dec = ComponentDecoder.init(&with_import);
    try std.testing.expectError(error.UnsupportedComponentSection, dec.decode(allocator));
}
