const std = @import("std");
pub const primitives = @import("decoder/primitives.zig");
pub const sections = @import("decoder/sections.zig");

const types = @import("types.zig");
const errors = @import("errors.zig");
const module = @import("module.zig");

pub const WasmError = errors.WasmError;
pub const Module = module.Module;

pub const Decoder = struct {
    data: []const u8,
    pos: usize,
    module_types: []const types.CompositeType = &.{},

    pub fn init(data: []const u8) Decoder {
        return .{
            .data = data,
            .pos = 0,
            .module_types = &.{},
        };
    }

    pub inline fn readByte(self: *Decoder) WasmError!u8 {
        return primitives.readByte(self);
    }

    pub inline fn readBytes(self: *Decoder, count: usize) WasmError![]const u8 {
        return primitives.readBytes(self, count);
    }

    pub inline fn readHeader(self: *Decoder) WasmError!void {
        return primitives.readHeader(self);
    }

    pub inline fn readVarUint(self: *Decoder, comptime T: type) WasmError!T {
        return primitives.readVarUint(self, T);
    }

    pub inline fn readVarUintSimd(self: *Decoder, comptime T: type) WasmError!T {
        return primitives.readVarUintSimd(self, T);
    }

    pub inline fn validateUtf8Simd(slice: []const u8) bool {
        return primitives.validateUtf8Simd(slice);
    }

    pub inline fn readVarInt(self: *Decoder, comptime T: type) WasmError!T {
        return primitives.readVarInt(self, T);
    }

    pub inline fn readFloat(self: *Decoder, comptime T: type) WasmError!T {
        return primitives.readFloat(self, T);
    }

    pub inline fn readName(self: *Decoder) WasmError![]const u8 {
        return primitives.readName(self);
    }

    pub inline fn readNameAlloc(self: *Decoder, allocator: std.mem.Allocator) WasmError![]const u8 {
        return primitives.readNameAlloc(self, allocator);
    }

    pub inline fn readRefTypeEx(self: *Decoder) WasmError!primitives.RefTypeEx {
        return primitives.readRefTypeEx(self);
    }

    pub inline fn readRefType(self: *Decoder) WasmError!types.RefType {
        return primitives.readRefType(self);
    }

    pub inline fn readHeapTypeEx(self: *Decoder, nullable: bool) WasmError!primitives.RefTypeEx {
        return primitives.readHeapTypeEx(self, nullable);
    }

    pub inline fn readHeapType(self: *Decoder) WasmError!types.RefType {
        return primitives.readHeapType(self);
    }

    pub inline fn readValTypeEx(self: *Decoder) WasmError!primitives.ValTypeEx {
        return primitives.readValTypeEx(self);
    }

    pub inline fn readValType(self: *Decoder) WasmError!types.ValType {
        return primitives.readValType(self);
    }

    pub inline fn readStorageType(self: *Decoder) WasmError!types.StorageType {
        return primitives.readStorageType(self);
    }

    pub inline fn readFieldType(self: *Decoder) WasmError!types.FieldType {
        return primitives.readFieldType(self);
    }

    pub inline fn readLimits(self: *Decoder) WasmError!module.Limits {
        return primitives.readLimits(self);
    }

    pub inline fn readTableType(self: *Decoder) WasmError!module.TableType {
        return primitives.readTableType(self);
    }

    pub inline fn readMemoryType(self: *Decoder) WasmError!module.MemoryType {
        return primitives.readMemoryType(self);
    }

    pub inline fn readGlobalType(self: *Decoder) WasmError!module.GlobalType {
        return primitives.readGlobalType(self);
    }

    pub inline fn readInitExprAlloc(self: *Decoder, allocator: std.mem.Allocator) WasmError![]const u8 {
        return primitives.readInitExprAlloc(self, allocator);
    }

    pub inline fn decodeTypeSection(self: *Decoder, mod: *Module) WasmError!void {
        return sections.decodeTypeSection(self, mod);
    }

    pub inline fn decodeImportSection(self: *Decoder, mod: *Module) WasmError!void {
        return sections.decodeImportSection(self, mod);
    }

    pub inline fn decodeFunctionSection(self: *Decoder, mod: *Module) WasmError!void {
        return sections.decodeFunctionSection(self, mod);
    }

    pub inline fn decodeTableSection(self: *Decoder, mod: *Module) WasmError!void {
        return sections.decodeTableSection(self, mod);
    }

    pub inline fn decodeMemorySection(self: *Decoder, mod: *Module) WasmError!void {
        return sections.decodeMemorySection(self, mod);
    }

    pub inline fn decodeGlobalSection(self: *Decoder, mod: *Module) WasmError!void {
        return sections.decodeGlobalSection(self, mod);
    }

    pub inline fn decodeExportSection(self: *Decoder, mod: *Module) WasmError!void {
        return sections.decodeExportSection(self, mod);
    }

    pub inline fn decodeStartSection(self: *Decoder, mod: *Module) WasmError!void {
        return sections.decodeStartSection(self, mod);
    }

    pub inline fn decodeElementSection(self: *Decoder, mod: *Module) WasmError!void {
        return sections.decodeElementSection(self, mod);
    }

    pub inline fn decodeCodeSection(self: *Decoder, mod: *Module) WasmError!void {
        return sections.decodeCodeSection(self, mod);
    }

    pub inline fn decodeDataSection(self: *Decoder, mod: *Module) WasmError!void {
        return sections.decodeDataSection(self, mod);
    }

    pub inline fn decodeDataCountSection(self: *Decoder, mod: *Module) WasmError!void {
        return sections.decodeDataCountSection(self, mod);
    }

    pub inline fn decodeCustomSection(self: *Decoder, mod: *Module) WasmError!void {
        return sections.decodeCustomSection(self, mod);
    }

    pub inline fn decodeTagSection(self: *Decoder, mod: *Module) WasmError!void {
        return sections.decodeTagSection(self, mod);
    }

    pub fn decode(self: *Decoder, allocator: std.mem.Allocator) WasmError!Module {
        const start_time = @import("debug/telemetry.zig").getNsTimestamp();
        var mod = Module{ .allocator = allocator };
        errdefer mod.deinit();

        const saved_pos = self.pos;
        if (self.readHeader()) |_| {} else |err| {
            if (err == error.Unsupported) {
                self.pos = saved_pos;
                _ = try self.readBytes(4); // magic
                _ = try self.readBytes(4); // version
                mod.is_component = true;
                const comp_ptr = allocator.create(@import("component.zig").Component) catch return error.OutOfMemory;
                errdefer allocator.destroy(comp_ptr);
                var comp_dec = @import("component.zig").ComponentDecoder.init(self.data);
                comp_dec.pos = saved_pos;
                comp_ptr.* = comp_dec.decode(allocator) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidMagic => return error.InvalidMagicNumber,
                    error.InvalidVersion => return error.InvalidVersion,
                    error.UnexpectedEOF => return error.UnexpectedEOF,
                    error.IntegerOverflow => return error.IntegerOverflow,
                    error.UnsupportedComponentSection,
                    error.UnsupportedComponentDefinition,
                    error.UnsupportedCanonDefinition,
                    error.UnsupportedCanonOption,
                    error.UnsupportedComponentType,
                    => return error.Unsupported,
                    else => return error.MalformedSection,
                };
                self.pos = comp_dec.pos;
                mod.component = comp_ptr;
                return mod;
            } else {
                return err;
            }
        }

        var last_section_id: ?u8 = null;
        while (self.pos < self.data.len) {
            const section_id = try self.readByte();
            const section_len = try self.readVarUint(u32);
            if (section_len > self.data.len - self.pos) {
                return error.MalformedSection;
            }
            if (section_id > 13) {
                return error.UnknownSection;
            }

            if (section_id > 0) {
                if (last_section_id) |last_id| {
                    if (last_id > 0) {
                        const current_order = getSectionOrder(section_id);
                        const last_order = getSectionOrder(last_id);
                        if (current_order <= last_order) {
                            return error.MalformedSection;
                        }
                    }
                }
                last_section_id = section_id;
            }

            const section_bytes = self.data[self.pos .. self.pos + section_len];
            self.pos += section_len;

            var sec_dec = Decoder.init(section_bytes);
            sec_dec.module_types = mod.types;
            switch (section_id) {
                0 => try sec_dec.decodeCustomSection(&mod),
                1 => try sec_dec.decodeTypeSection(&mod),
                2 => try sec_dec.decodeImportSection(&mod),
                3 => try sec_dec.decodeFunctionSection(&mod),
                4 => try sec_dec.decodeTableSection(&mod),
                5 => try sec_dec.decodeMemorySection(&mod),
                6 => try sec_dec.decodeGlobalSection(&mod),
                7 => try sec_dec.decodeExportSection(&mod),
                8 => try sec_dec.decodeStartSection(&mod),
                9 => try sec_dec.decodeElementSection(&mod),
                10 => try sec_dec.decodeCodeSection(&mod),
                11 => try sec_dec.decodeDataSection(&mod),
                12 => try sec_dec.decodeDataCountSection(&mod),
                13 => try sec_dec.decodeTagSection(&mod),
                else => unreachable,
            }

            if (sec_dec.pos != section_bytes.len) {
                return error.MalformedSection;
            }
        }

        const duration = @import("debug/telemetry.zig").getNsTimestamp() - start_time;
        _ = @import("debug/telemetry.zig").global_decoding_time_ns.fetchAdd(@intCast(duration), .monotonic);

        return mod;
    }

    pub fn getSectionOrder(section_id: u8) u8 {
        return switch (section_id) {
            0 => 0, // Custom
            1 => 1, // Type
            2 => 2, // Import
            3 => 3, // Function
            4 => 4, // Table
            5 => 5, // Memory
            13 => 6, // Tag (Exception Handling proposal)
            6 => 7, // Global
            7 => 8, // Export
            8 => 9, // Start
            9 => 10, // Element
            12 => 11, // DataCount
            10 => 12, // Code
            11 => 13, // Data
            else => 255,
        };
    }
};
