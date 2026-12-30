const std = @import("std");
const builtin = @import("builtin");
const module = @import("../module.zig");
const types = @import("../types.zig");

pub const ZygosBinaryHeader = extern struct {
    magic: [8]u8 = "ZYGOSMOD".*,
    version: u32 = 2,
    checksum: u32 = 0,
    module_flags: u32 = 0,
    func_count: u32 = 0,
    type_count: u32 = 0,
    memory_count: u32 = 0,
    table_count: u32 = 0,
};

const HEADER_BYTES: usize = @sizeOf(ZygosBinaryHeader);
const MAX_IMAGE_BYTES: u64 = 256 * 1024 * 1024;
const loader_mod = @import("loader.zig");
const MappedFile = loader_mod.MappedFile;
pub const MappedBinaryImage = loader_mod.MappedBinaryImage;
pub const flat = @import("binary_image_flat.zig");
pub const FlatBinaryImage = flat.FlatBinaryImage;

fn writeU8(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, v: u8) !void {
    try buf.append(alloc, v);
}

fn writeU32(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try buf.appendSlice(alloc, &b);
}

fn writeBytes(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, data: []const u8) !void {
    const len = std.math.cast(u32, data.len) orelse return error.InvalidBinaryImage;
    try writeU32(buf, alloc, len);
    try buf.appendSlice(alloc, data);
}

fn writeRefMeta(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, meta: types.RefMeta) !void {
    try writeU8(buf, alloc, @intFromBool(meta.nullable));
    try writeU8(buf, alloc, @backingInt(meta.kind));
    try writeU32(buf, alloc, meta.type_idx);
}

fn writeLimits(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, lim: module.Limits) !void {
    try writeU32(buf, alloc, lim.min);
    const has_max: u8 = if (lim.max != null) 1 else 0;
    try writeU8(buf, alloc, has_max);
    if (lim.max) |m| try writeU32(buf, alloc, m);
    try writeU8(buf, alloc, @intFromBool(lim.is_64));
    try writeU8(buf, alloc, @intFromBool(lim.shared));
}

fn writeTableType(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, tt: module.TableType) !void {
    try writeU8(buf, alloc, @backingInt(tt.ref_type));
    try writeLimits(buf, alloc, tt.limits);
    try writeRefMeta(buf, alloc, tt.ref_meta);
    try writeU8(buf, alloc, @intFromBool(tt.has_init_expr));
    if (tt.has_init_expr) {
        try writeBytes(buf, alloc, tt.init_expr);
    }
}

fn writeGlobalType(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, gt: module.GlobalType) !void {
    try writeU8(buf, alloc, @backingInt(gt.val_type));
    try writeU8(buf, alloc, @intFromBool(gt.mutable));
    try writeRefMeta(buf, alloc, gt.ref_meta);
}

fn writeFieldType(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, ft: types.FieldType) !void {
    switch (ft.storage) {
        .i8 => try writeU8(buf, alloc, 0),
        .i16 => try writeU8(buf, alloc, 1),
        .val => |vt| {
            try writeU8(buf, alloc, 2);
            try writeU8(buf, alloc, @backingInt(vt));
        },
    }
    try writeU8(buf, alloc, @intFromBool(ft.mutable));
    try writeRefMeta(buf, alloc, ft.ref_meta);
}

const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn rem(self: *const Reader) usize {
        return self.data.len - self.pos;
    }

    fn readU8(self: *Reader) !u8 {
        if (self.pos >= self.data.len) return error.TruncatedBinaryImage;
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }

    fn readBool(self: *Reader) !bool {
        return switch (try self.readU8()) {
            0 => false,
            1 => true,
            else => error.InvalidBinaryImage,
        };
    }

    fn readU32(self: *Reader) !u32 {
        if (self.rem() < 4) return error.TruncatedBinaryImage;
        const v = std.mem.readInt(u32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }

    fn readSliceMaybe(self: *Reader, alloc: std.mem.Allocator, comptime zero_copy: bool) ![]u8 {
        const len = try self.readU32();
        if (len > self.rem()) return error.TruncatedBinaryImage;
        const raw = self.data[self.pos .. self.pos + len];
        self.pos += len;
        if (zero_copy) {
            return @constCast(raw);
        }
        return try alloc.dupe(u8, raw);
    }

    fn readValType(self: *Reader) !types.ValType {
        return std.enums.fromInt(types.ValType, try self.readU8()) orelse error.InvalidBinaryImage;
    }

    fn readRefType(self: *Reader) !types.RefType {
        return std.enums.fromInt(types.RefType, try self.readU8()) orelse error.InvalidBinaryImage;
    }

    fn readRefMeta(self: *Reader) !types.RefMeta {
        const nullable = try self.readBool();
        const kind = std.enums.fromInt(types.HeapKind, try self.readU8()) orelse return error.InvalidBinaryImage;
        const type_idx = try self.readU32();
        return .{ .nullable = nullable, .kind = kind, .type_idx = type_idx };
    }

    fn readLimits(self: *Reader) !module.Limits {
        const min = try self.readU32();
        const has_max = try self.readBool();
        const max: ?u32 = if (has_max) try self.readU32() else null;
        const is_64 = try self.readBool();
        const shared = try self.readBool();
        return .{ .min = min, .max = max, .is_64 = is_64, .shared = shared };
    }

    fn readTableTypeMaybe(self: *Reader, alloc: std.mem.Allocator, comptime zero_copy: bool) !module.TableType {
        const ref_type = try self.readRefType();
        const limits = try self.readLimits();
        const ref_meta = try self.readRefMeta();
        const has_init = try self.readBool();
        const init_expr: []const u8 = if (has_init) try self.readSliceMaybe(alloc, zero_copy) else &.{};
        return .{
            .ref_type = ref_type,
            .limits = limits,
            .ref_meta = ref_meta,
            .has_init_expr = has_init,
            .init_expr = init_expr,
        };
    }

    fn readGlobalType(self: *Reader) !module.GlobalType {
        const val_type = try self.readValType();
        const mutable = try self.readBool();
        const ref_meta = try self.readRefMeta();
        return .{ .val_type = val_type, .mutable = mutable, .ref_meta = ref_meta };
    }

    fn readFieldType(self: *Reader) !types.FieldType {
        const tag = try self.readU8();
        const storage: types.StorageType = switch (tag) {
            0 => .i8,
            1 => .i16,
            2 => .{ .val = try self.readValType() },
            else => return error.InvalidBinaryImage,
        };
        const mutable = try self.readBool();
        const ref_meta = try self.readRefMeta();
        return .{ .storage = storage, .mutable = mutable, .ref_meta = ref_meta };
    }
};

/// Binary Image Loader for Pre-Compiled .zygos_mod files via OS memory-mapping.
pub const BinaryImageLoader = struct {
    fn encodeModulePayload(allocator: std.mem.Allocator, mod: *const module.Module, payload: *std.ArrayList(u8)) !void {
        // 1. Types
        try writeU32(payload, allocator, std.math.cast(u32, mod.types.len) orelse return error.InvalidBinaryImage);
        for (mod.types) |t| {
            try writeU32(payload, allocator, std.math.cast(u32, t.super_types.len) orelse return error.InvalidBinaryImage);
            for (t.super_types) |st| try writeU32(payload, allocator, st);
            try writeU8(payload, allocator, @intFromBool(t.is_final));
            try writeU32(payload, allocator, t.rec_group_id);
            switch (t.def) {
                .func => |f| {
                    try writeU8(payload, allocator, 0);
                    try writeU32(payload, allocator, std.math.cast(u32, f.params.len) orelse return error.InvalidBinaryImage);
                    for (f.params, 0..) |p, idx| {
                        try writeU8(payload, allocator, @backingInt(p));
                        try writeRefMeta(payload, allocator, f.paramMetaAt(idx));
                    }
                    try writeU32(payload, allocator, std.math.cast(u32, f.results.len) orelse return error.InvalidBinaryImage);
                    for (f.results, 0..) |r, idx| {
                        try writeU8(payload, allocator, @backingInt(r));
                        try writeRefMeta(payload, allocator, f.resultMetaAt(idx));
                    }
                },
                .struct_type => |s| {
                    try writeU8(payload, allocator, 1);
                    try writeU32(payload, allocator, std.math.cast(u32, s.fields.len) orelse return error.InvalidBinaryImage);
                    for (s.fields) |fld| try writeFieldType(payload, allocator, fld);
                },
                .array => |a| {
                    try writeU8(payload, allocator, 2);
                    try writeFieldType(payload, allocator, a.element);
                },
            }
        }

        // 2. Imports
        try writeU32(payload, allocator, std.math.cast(u32, mod.imports.len) orelse return error.InvalidBinaryImage);
        for (mod.imports) |imp| {
            try writeBytes(payload, allocator, imp.module);
            try writeBytes(payload, allocator, imp.name);
            switch (imp.desc) {
                .func => |ti| {
                    try writeU8(payload, allocator, 0);
                    try writeU32(payload, allocator, ti);
                },
                .table => |tt| {
                    try writeU8(payload, allocator, 1);
                    try writeTableType(payload, allocator, tt);
                },
                .memory => |mt| {
                    try writeU8(payload, allocator, 2);
                    try writeLimits(payload, allocator, mt.limits);
                },
                .global => |gt| {
                    try writeU8(payload, allocator, 3);
                    try writeGlobalType(payload, allocator, gt);
                },
                .tag => |tag_t| {
                    try writeU8(payload, allocator, 4);
                    try writeU8(payload, allocator, tag_t.attribute);
                    try writeU32(payload, allocator, tag_t.type_idx);
                },
            }
        }

        // 3. Functions
        try writeU32(payload, allocator, std.math.cast(u32, mod.functions.len) orelse return error.InvalidBinaryImage);
        for (mod.functions) |ft_idx| try writeU32(payload, allocator, ft_idx);

        // 4. Tables
        try writeU32(payload, allocator, std.math.cast(u32, mod.tables.len) orelse return error.InvalidBinaryImage);
        for (mod.tables) |tab| try writeTableType(payload, allocator, tab);

        // 5. Memories
        try writeU32(payload, allocator, std.math.cast(u32, mod.memories.len) orelse return error.InvalidBinaryImage);
        for (mod.memories) |mem| try writeLimits(payload, allocator, mem.limits);

        // 6. Globals
        try writeU32(payload, allocator, std.math.cast(u32, mod.globals.len) orelse return error.InvalidBinaryImage);
        for (mod.globals) |glob| {
            try writeGlobalType(payload, allocator, glob.type);
            try writeBytes(payload, allocator, glob.init_expr);
        }

        // 7. Tags
        try writeU32(payload, allocator, std.math.cast(u32, mod.tags.len) orelse return error.InvalidBinaryImage);
        for (mod.tags) |tg| {
            try writeU8(payload, allocator, tg.type.attribute);
            try writeU32(payload, allocator, tg.type.type_idx);
        }

        // 8. Exports
        try writeU32(payload, allocator, std.math.cast(u32, mod.exports.len) orelse return error.InvalidBinaryImage);
        for (mod.exports) |exp| {
            try writeBytes(payload, allocator, exp.name);
            switch (exp.desc) {
                .func => |idx| {
                    try writeU8(payload, allocator, 0);
                    try writeU32(payload, allocator, idx);
                },
                .table => |idx| {
                    try writeU8(payload, allocator, 1);
                    try writeU32(payload, allocator, idx);
                },
                .memory => |idx| {
                    try writeU8(payload, allocator, 2);
                    try writeU32(payload, allocator, idx);
                },
                .global => |idx| {
                    try writeU8(payload, allocator, 3);
                    try writeU32(payload, allocator, idx);
                },
                .tag => |idx| {
                    try writeU8(payload, allocator, 4);
                    try writeU32(payload, allocator, idx);
                },
            }
        }

        // 9. Optional start / data_count
        if (mod.start) |s| try writeU32(payload, allocator, s);
        if (mod.data_count) |dc| try writeU32(payload, allocator, dc);

        // 10. Elements
        try writeU32(payload, allocator, std.math.cast(u32, mod.elements.len) orelse return error.InvalidBinaryImage);
        for (mod.elements) |el| {
            try writeU32(payload, allocator, el.table_index);
            try writeBytes(payload, allocator, el.offset_expr);
            try writeU32(payload, allocator, std.math.cast(u32, el.func_indices.len) orelse return error.InvalidBinaryImage);
            for (el.func_indices) |fi| try writeU32(payload, allocator, fi);
            try writeU32(payload, allocator, std.math.cast(u32, el.is_null.len) orelse return error.InvalidBinaryImage);
            for (el.is_null) |isn| try writeU8(payload, allocator, @intFromBool(isn));
            try writeU32(payload, allocator, std.math.cast(u32, el.init_exprs.len) orelse return error.InvalidBinaryImage);
            for (el.init_exprs) |expr| try writeBytes(payload, allocator, expr);
            try writeU8(payload, allocator, @backingInt(el.ref_type));
            try writeRefMeta(payload, allocator, el.ref_meta);
            try writeU8(payload, allocator, @intFromBool(el.passive));
            try writeU8(payload, allocator, @intFromBool(el.declarative));
        }

        // 11. Datas
        try writeU32(payload, allocator, std.math.cast(u32, mod.datas.len) orelse return error.InvalidBinaryImage);
        for (mod.datas) |dt| {
            try writeU32(payload, allocator, dt.memory_index);
            try writeBytes(payload, allocator, dt.offset_expr);
            try writeBytes(payload, allocator, dt.init_data);
            try writeU8(payload, allocator, @intFromBool(dt.passive));
        }

        // 12. Codes
        for (mod.codes) |code| {
            try writeBytes(payload, allocator, code.code);
            try writeU32(payload, allocator, std.math.cast(u32, code.locals.len) orelse return error.InvalidBinaryImage);
            for (code.locals) |loc| {
                try writeU32(payload, allocator, loc.count);
                try writeU8(payload, allocator, @backingInt(loc.type));
                try writeRefMeta(payload, allocator, loc.ref_meta);
            }
        }
    }

    pub fn saveBinaryImage(allocator: std.mem.Allocator, mod: *const module.Module, file_path: []const u8) !void {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(allocator);
        try encodeModulePayload(allocator, mod, &payload);

        const flags: u32 = (@as(u32, @intFromBool(mod.start != null))) |
            (@as(u32, @intFromBool(mod.data_count != null)) << 1);
        var header_buf: [HEADER_BYTES]u8 = undefined;
        @memcpy(header_buf[0..8], "ZYGOSMOD");
        std.mem.writeInt(u32, header_buf[8..12], 2, .little);
        std.mem.writeInt(u32, header_buf[12..16], std.hash.Crc32.hash(payload.items), .little);
        std.mem.writeInt(u32, header_buf[16..20], flags, .little);
        std.mem.writeInt(u32, header_buf[20..24], std.math.cast(u32, mod.codes.len) orelse return error.InvalidBinaryImage, .little);
        std.mem.writeInt(u32, header_buf[24..28], std.math.cast(u32, mod.types.len) orelse return error.InvalidBinaryImage, .little);
        std.mem.writeInt(u32, header_buf[28..32], std.math.cast(u32, mod.memories.len) orelse return error.InvalidBinaryImage, .little);
        std.mem.writeInt(u32, header_buf[32..36], std.math.cast(u32, mod.tables.len) orelse return error.InvalidBinaryImage, .little);

        var file = std.Io.Dir.cwd().createFile(std.Options.debug_io, file_path, .{}) catch return error.FileCreateError;
        defer file.close(std.Options.debug_io);
        file.writeStreamingAll(std.Options.debug_io, &header_buf) catch return error.FileWriteError;
        file.writeStreamingAll(std.Options.debug_io, payload.items) catch return error.FileWriteError;
    }

    /// Saves a `.zygos_mod` v3 image with O(1) aligned POD flat tables and backward-compatible payload.
    pub fn saveBinaryImageV3(allocator: std.mem.Allocator, mod: *const module.Module, file_path: []const u8) !void {
        var v2_payload: std.ArrayList(u8) = .empty;
        defer v2_payload.deinit(allocator);
        try encodeModulePayload(allocator, mod, &v2_payload);
        try flat.saveBinaryImageV3(allocator, mod, v2_payload.items, file_path);
    }

    /// Maps a v3 `.zygos_mod` file with zero heap allocations and O(1) flat POD slice access.
    pub fn mapBinaryImageFlatZeroCopy(file_path: []const u8, verify_checksum: bool) !FlatBinaryImage {
        return flat.mapBinaryImageFlatZeroCopy(file_path, verify_checksum);
    }

    /// Maps a `.zygos_mod` file directly via OS `mmap` / `MapViewOfFile` without allocating
    /// or copying function bytecodes, active/passive data payloads, or constant expressions.
    pub fn mapBinaryImageZeroCopy(allocator: std.mem.Allocator, file_path: []const u8) !MappedBinaryImage {
        return mapBinaryImageZeroCopyExt(allocator, file_path, true);
    }

    /// Maps a `.zygos_mod` file via OS `mmap` / `MapViewOfFile`, optionally skipping full-file CRC32
    /// verification for trusted pre-verified images while still checking magic, version, and bounds.
    pub fn mapBinaryImageZeroCopyExt(
        allocator: std.mem.Allocator,
        file_path: []const u8,
        verify_checksum: bool,
    ) !MappedBinaryImage {
        var mapped = try MappedFile.open(file_path, HEADER_BYTES, MAX_IMAGE_BYTES);
        errdefer mapped.deinit();
        var used_flat_v3 = false;
        const mod = try loadBinaryFromMemoryImplExt(allocator, mapped.slice(), true, verify_checksum, &used_flat_v3);
        return .{
            .allocator = allocator,
            .mapped_file = mapped,
            .mapped_len = mapped.len,
            .mod = mod,
            .used_flat_v3_fast_path = used_flat_v3,
        };
    }

    /// Loads a pre-compiled binary image using OS memory-mapping (`mmap` on POSIX, `CreateFileMappingA`/`MapViewOfFile` on Windows).
    pub fn loadBinaryImageMmap(allocator: std.mem.Allocator, file_path: []const u8) !module.Module {
        if (MappedFile.open(file_path, HEADER_BYTES, MAX_IMAGE_BYTES)) |mapped_init| {
            var mapped = mapped_init;
            defer mapped.deinit();
            return loadBinaryFromMemory(allocator, mapped.slice());
        } else |err| switch (err) {
            error.FileNotFound, error.InvalidBinaryImage, error.FileReadError => return err,
            else => {
                var cwd = std.Io.Dir.cwd();
                const data = try cwd.readFileAlloc(std.Options.debug_io, file_path, allocator, std.Io.Limit.limited(@intCast(MAX_IMAGE_BYTES)));
                defer allocator.free(data);
                return loadBinaryFromMemory(allocator, data);
            },
        }
    }
};

fn loadBinaryFromMemory(allocator: std.mem.Allocator, data: []const u8) !module.Module {
    return loadBinaryFromMemoryImplExt(allocator, data, false, true, null);
}

fn loadBinaryFromMemoryImplExt(
    allocator: std.mem.Allocator,
    data: []const u8,
    comptime zero_copy: bool,
    verify_checksum: bool,
    used_flat_v3_out: ?*bool,
) !module.Module {
    if (data.len < HEADER_BYTES) return error.InvalidBinaryImage;
    if (!std.mem.eql(u8, data[0..8], "ZYGOSMOD")) return error.InvalidBinaryImageMagic;
    const version = std.mem.readInt(u32, data[8..12], .little);
    if (version != 2 and version != 3) return error.UnsupportedBinaryImageVersion;
    const checksum = std.mem.readInt(u32, data[12..16], .little);
    const flags = std.mem.readInt(u32, data[16..20], .little);
    const func_count = std.mem.readInt(u32, data[20..24], .little);
    const type_count_hdr = std.mem.readInt(u32, data[24..28], .little);
    const mem_count_hdr = std.mem.readInt(u32, data[28..32], .little);
    const table_count_hdr = std.mem.readInt(u32, data[32..36], .little);

    const raw_payload = data[HEADER_BYTES..];
    if (verify_checksum and std.hash.Crc32.hash(raw_payload) != checksum) return error.BinaryImageChecksumMismatch;
    const flat_view: ?flat.FlatBinaryView = if (version == 3) try flat.parseFlatView(data, false) else null;
    if (zero_copy) {
        if (flat_view) |fv| {
            if (flat.canMaterializeDirect(&fv)) {
                if (used_flat_v3_out) |flag| flag.* = true;
                return try flat.materializeModuleFromFlatView(allocator, fv);
            }
        }
    }
    const payload = if (flat_view) |fv| try fv.v2Payload() else raw_payload;
    const min_payload_bytes: u64 = 40 +
        @as(u64, type_count_hdr) * 7 +
        @as(u64, table_count_hdr) * 14 +
        @as(u64, mem_count_hdr) * 7 +
        @as(u64, func_count) * 8;
    if (min_payload_bytes > payload.len) return error.TruncatedBinaryImage;

    var r = Reader{ .data = payload };
    var mod = module.Module{ .allocator = allocator };
    errdefer if (zero_copy) loader_mod.deinitZeroCopyModule(allocator, data, &mod) else mod.deinit();

    // 1. Types
    const type_count = try r.readU32();
    if (type_count != type_count_hdr or @as(u64, type_count) * 7 > r.rem()) return error.TruncatedBinaryImage;
    if (type_count > 0) {
        const types_arr = try allocator.alloc(types.CompositeType, type_count);
        var built: usize = 0;
        errdefer {
            for (types_arr[0..built]) |*ct| ct.deinit(allocator);
            allocator.free(types_arr);
        }
        for (types_arr) |*ct| {
            const st_len = try r.readU32();
            if (@as(u64, st_len) * 4 > r.rem()) return error.TruncatedBinaryImage;
            const super_types = try allocator.alloc(u32, st_len);
            errdefer allocator.free(super_types);
            for (super_types) |*s| s.* = try r.readU32();
            const is_final = try r.readBool();
            const rec_group_id = try r.readU32();
            const def_kind = try r.readU8();
            const def: @TypeOf(ct.def) = switch (def_kind) {
                0 => blk: {
                    const p_len = try r.readU32();
                    if (@as(u64, p_len) * 7 > r.rem()) return error.TruncatedBinaryImage;
                    const params = try allocator.alloc(types.ValType, p_len);
                    errdefer allocator.free(params);
                    const p_metas = try allocator.alloc(types.RefMeta, p_len);
                    errdefer allocator.free(p_metas);
                    for (0..p_len) |i| {
                        params[i] = try r.readValType();
                        p_metas[i] = try r.readRefMeta();
                    }
                    const r_len = try r.readU32();
                    if (@as(u64, r_len) * 7 > r.rem()) return error.TruncatedBinaryImage;
                    const results = try allocator.alloc(types.ValType, r_len);
                    errdefer allocator.free(results);
                    const r_metas = try allocator.alloc(types.RefMeta, r_len);
                    errdefer allocator.free(r_metas);
                    for (0..r_len) |i| {
                        results[i] = try r.readValType();
                        r_metas[i] = try r.readRefMeta();
                    }
                    break :blk .{ .func = .{ .params = params, .results = results, .param_metas = p_metas, .result_metas = r_metas } };
                },
                1 => blk: {
                    const f_len = try r.readU32();
                    if (@as(u64, f_len) * 8 > r.rem()) return error.TruncatedBinaryImage;
                    const fields = try allocator.alloc(types.FieldType, f_len);
                    errdefer allocator.free(fields);
                    for (fields) |*fld| fld.* = try r.readFieldType();
                    break :blk .{ .struct_type = .{ .fields = fields } };
                },
                2 => .{ .array = .{ .element = try r.readFieldType() } },
                else => return error.InvalidBinaryImage,
            };
            ct.* = .{ .def = def, .super_types = super_types, .is_final = is_final, .rec_group_id = rec_group_id };
            built += 1;
        }
        mod.types = types_arr;
    }

    // 2. Imports
    const imp_count = try r.readU32();
    if (@as(u64, imp_count) * 9 > r.rem()) return error.TruncatedBinaryImage;
    if (imp_count > 0) {
        const imps = try allocator.alloc(module.Import, imp_count);
        var built: usize = 0;
        errdefer {
            if (!zero_copy) {
                for (imps[0..built]) |imp| {
                    allocator.free(imp.module);
                    allocator.free(imp.name);
                }
            }
            allocator.free(imps);
        }
        for (imps) |*imp| {
            const m_name = try r.readSliceMaybe(allocator, zero_copy);
            errdefer if (!zero_copy) allocator.free(m_name);
            const i_name = try r.readSliceMaybe(allocator, zero_copy);
            errdefer if (!zero_copy) allocator.free(i_name);
            const desc_kind = try r.readU8();
            const desc: module.ImportDesc = switch (desc_kind) {
                0 => .{ .func = try r.readU32() },
                1 => .{ .table = try r.readTableTypeMaybe(allocator, zero_copy) },
                2 => .{ .memory = .{ .limits = try r.readLimits() } },
                3 => .{ .global = try r.readGlobalType() },
                4 => .{ .tag = .{ .attribute = try r.readU8(), .type_idx = try r.readU32() } },
                else => return error.InvalidBinaryImage,
            };
            imp.* = .{ .module = m_name, .name = i_name, .desc = desc };
            built += 1;
        }
        mod.imports = imps;
    }

    // 3. Functions
    const fn_count = try r.readU32();
    if (@as(u64, fn_count) * 4 > r.rem()) return error.TruncatedBinaryImage;
    if (fn_count > 0) {
        const funcs = try allocator.alloc(u32, fn_count);
        errdefer allocator.free(funcs);
        if (flat_view) |fv| {
            if (fv.functions.len != fn_count) return error.InvalidBinaryImage;
            @memcpy(funcs, fv.functions);
            r.pos += @as(usize, fn_count) * 4;
        } else {
            for (funcs) |*f| f.* = try r.readU32();
        }
        mod.functions = funcs;
    }

    // 4. Tables
    const tab_count = try r.readU32();
    if (tab_count != table_count_hdr or @as(u64, tab_count) * 14 > r.rem()) return error.TruncatedBinaryImage;
    if (tab_count > 0) {
        const tabs = try allocator.alloc(module.TableType, tab_count);
        var built: usize = 0;
        errdefer {
            if (!zero_copy) {
                for (tabs[0..built]) |tb| {
                    if (tb.has_init_expr and tb.init_expr.len > 0) allocator.free(tb.init_expr);
                }
            }
            allocator.free(tabs);
        }
        for (tabs) |*tb| {
            tb.* = try r.readTableTypeMaybe(allocator, zero_copy);
            built += 1;
        }
        mod.tables = tabs;
    }

    // 5. Memories
    const mem_count = try r.readU32();
    if (mem_count != mem_count_hdr or @as(u64, mem_count) * 7 > r.rem()) return error.TruncatedBinaryImage;
    if (mem_count > 0) {
        const mems = try allocator.alloc(module.MemoryType, mem_count);
        errdefer allocator.free(mems);
        for (mems) |*m| m.* = .{ .limits = try r.readLimits() };
        mod.memories = mems;
    }

    // 6. Globals
    const glob_count = try r.readU32();
    if (@as(u64, glob_count) * 12 > r.rem()) return error.TruncatedBinaryImage;
    if (glob_count > 0) {
        const globs = try allocator.alloc(module.Global, glob_count);
        var built: usize = 0;
        errdefer {
            if (!zero_copy) {
                for (globs[0..built]) |g| allocator.free(g.init_expr);
            }
            allocator.free(globs);
        }
        for (globs) |*g| {
            const gt = try r.readGlobalType();
            const expr = try r.readSliceMaybe(allocator, zero_copy);
            g.* = .{ .type = gt, .init_expr = expr };
            built += 1;
        }
        mod.globals = globs;
    }

    // 7. Tags
    const tag_count = try r.readU32();
    if (@as(u64, tag_count) * 5 > r.rem()) return error.TruncatedBinaryImage;
    if (tag_count > 0) {
        const tgs = try allocator.alloc(module.Tag, tag_count);
        errdefer allocator.free(tgs);
        for (tgs) |*tg| tg.* = .{ .type = .{ .attribute = try r.readU8(), .type_idx = try r.readU32() } };
        mod.tags = tgs;
    }

    // 8. Exports
    const exp_count = try r.readU32();
    if (@as(u64, exp_count) * 9 > r.rem()) return error.TruncatedBinaryImage;
    if (exp_count > 0) {
        const exps = try allocator.alloc(module.Export, exp_count);
        var built: usize = 0;
        errdefer {
            if (!zero_copy) {
                for (exps[0..built]) |ex| allocator.free(ex.name);
            }
            allocator.free(exps);
        }
        for (exps) |*ex| {
            const name = try r.readSliceMaybe(allocator, zero_copy);
            errdefer if (!zero_copy) allocator.free(name);
            const ekind = try r.readU8();
            const eidx = try r.readU32();
            const edesc: module.ExportDesc = switch (ekind) {
                0 => .{ .func = eidx },
                1 => .{ .table = eidx },
                2 => .{ .memory = eidx },
                3 => .{ .global = eidx },
                4 => .{ .tag = eidx },
                else => return error.InvalidBinaryImage,
            };
            ex.* = .{ .name = name, .desc = edesc };
            built += 1;
        }
        mod.exports = exps;
    }

    // 9. Optional start / data_count
    if ((flags & 1) != 0) mod.start = try r.readU32();
    if ((flags & 2) != 0) mod.data_count = try r.readU32();

    // 10. Elements
    const elem_count = try r.readU32();
    if (@as(u64, elem_count) * 20 > r.rem()) return error.TruncatedBinaryImage;
    if (elem_count > 0) {
        const elems = try allocator.alloc(module.Element, elem_count);
        var built: usize = 0;
        errdefer {
            for (elems[0..built]) |el| {
                if (!zero_copy and el.offset_expr.len > 0) allocator.free(el.offset_expr);
                if (el.func_indices.len > 0) allocator.free(el.func_indices);
                if (el.is_null.len > 0) allocator.free(el.is_null);
                if (!zero_copy) {
                    for (el.init_exprs) |ie| allocator.free(ie);
                }
                if (el.init_exprs.len > 0) allocator.free(el.init_exprs);
            }
            allocator.free(elems);
        }
        for (elems) |*el| {
            const table_index = try r.readU32();
            const offset_expr = try r.readSliceMaybe(allocator, zero_copy);
            errdefer if (!zero_copy) allocator.free(offset_expr);
            const fi_len = try r.readU32();
            if (@as(u64, fi_len) * 4 > r.rem()) return error.TruncatedBinaryImage;
            const func_indices = try allocator.alloc(u32, fi_len);
            errdefer allocator.free(func_indices);
            for (func_indices) |*fi| fi.* = try r.readU32();
            const null_len = try r.readU32();
            if (@as(u64, null_len) > r.rem()) return error.TruncatedBinaryImage;
            const is_null = try allocator.alloc(bool, null_len);
            errdefer allocator.free(is_null);
            for (is_null) |*isn| isn.* = try r.readBool();
            const expr_len = try r.readU32();
            if (@as(u64, expr_len) * 4 > r.rem()) return error.TruncatedBinaryImage;
            const init_exprs = try allocator.alloc([]u8, expr_len);
            var expr_built: usize = 0;
            errdefer {
                if (!zero_copy) for (init_exprs[0..expr_built]) |ie| allocator.free(ie);
                allocator.free(init_exprs);
            }
            for (init_exprs) |*ie| {
                ie.* = try r.readSliceMaybe(allocator, zero_copy);
                expr_built += 1;
            }
            el.* = .{
                .table_index = table_index,
                .offset_expr = offset_expr,
                .func_indices = func_indices,
                .is_null = is_null,
                .init_exprs = init_exprs,
                .ref_type = try r.readRefType(),
                .ref_meta = try r.readRefMeta(),
                .passive = try r.readBool(),
                .declarative = try r.readBool(),
            };
            built += 1;
        }
        mod.elements = elems;
    }

    // 11. Datas
    const data_count = try r.readU32();
    if (@as(u64, data_count) * 13 > r.rem()) return error.TruncatedBinaryImage;
    if (data_count > 0) {
        const dts = try allocator.alloc(module.Data, data_count);
        var built: usize = 0;
        errdefer {
            if (!zero_copy) for (dts[0..built]) |dt| {
                if (dt.offset_expr.len > 0) allocator.free(dt.offset_expr);
                if (dt.init_data.len > 0) allocator.free(dt.init_data);
            };
            allocator.free(dts);
        }
        for (dts) |*dt| {
            const mem_idx = try r.readU32();
            const off_expr = try r.readSliceMaybe(allocator, zero_copy);
            errdefer if (!zero_copy) allocator.free(off_expr);
            const init_data = try r.readSliceMaybe(allocator, zero_copy);
            errdefer if (!zero_copy) allocator.free(init_data);
            dt.* = .{ .memory_index = mem_idx, .offset_expr = off_expr, .init_data = init_data, .passive = try r.readBool() };
            built += 1;
        }
        mod.datas = dts;
    }

    // 12. Codes
    if (@as(u64, func_count) * 8 > r.rem()) return error.TruncatedBinaryImage;
    if (func_count > 0) {
        const codes = try allocator.alloc(module.FuncBody, func_count);
        var built: usize = 0;
        errdefer {
            for (codes[0..built]) |c| {
                if (c.locals.len > 0) allocator.free(c.locals);
                if (!zero_copy) allocator.free(c.code);
            }
            allocator.free(codes);
        }
        for (codes) |*c| {
            const code_copy = try r.readSliceMaybe(allocator, zero_copy);
            errdefer if (!zero_copy) allocator.free(code_copy);
            const locals_count = try r.readU32();
            if (@as(u64, locals_count) * 11 > r.rem()) return error.TruncatedBinaryImage;
            const locals = try allocator.alloc(module.Locals, locals_count);
            errdefer allocator.free(locals);
            for (locals) |*loc| {
                loc.* = .{ .count = try r.readU32(), .type = try r.readValType(), .ref_meta = try r.readRefMeta() };
            }
            c.* = .{ .code = code_copy, .locals = locals, .non_escaping_pcs = null };
            built += 1;
        }
        mod.codes = codes;
    }

    return mod;
}
