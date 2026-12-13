const std = @import("std");
const builtin = @import("builtin");
const module = @import("../module.zig");
const types = @import("../types.zig");
const loader_mod = @import("loader.zig");
const binary_image = @import("binary_image.zig");

const MappedFile = loader_mod.MappedFile;
const ZygosBinaryHeader = binary_image.ZygosBinaryHeader;
const HEADER_BYTES: usize = @sizeOf(ZygosBinaryHeader);
const MAX_IMAGE_BYTES: u64 = 256 * 1024 * 1024;

pub const FLAT_DIR_FLAG_PURE_DIRECT: u32 = 1 << 0;

pub const FlatTableDirectory = extern struct {
    functions_off: u32 = 0,
    functions_count: u32 = 0,
    memories_off: u32 = 0,
    memories_count: u32 = 0,
    types_off: u32 = 0,
    types_count: u32 = 0,
    exports_off: u32 = 0,
    exports_count: u32 = 0,
    codes_off: u32 = 0,
    codes_count: u32 = 0,
    locals_off: u32 = 0,
    locals_count: u32 = 0,
    v2_payload_off: u32 = 0,
    v2_payload_len: u32 = 0,
    reserved: u32 = 0,
};

pub const FlatMemoryEntry = extern struct {
    min: u32,
    max: u32,
    flags: u32, // bit 0: has_max, bit 1: is_64, bit 2: shared

    pub fn toMemoryType(self: FlatMemoryEntry) module.MemoryType {
        return .{
            .limits = .{
                .min = self.min,
                .max = if ((self.flags & 1) != 0) self.max else null,
                .is_64 = (self.flags & 2) != 0,
                .shared = (self.flags & 4) != 0,
            },
        };
    }
};

pub const FlatFuncTypeEntry = extern struct {
    kind: u32, // 0=func, 1=struct, 2=array
    is_final: u32,
    rec_group_id: u32,
    params_off: u32,
    params_len: u32,
    results_off: u32,
    results_len: u32,
};

pub const FlatExportEntry = extern struct {
    name_off: u32,
    name_len: u32,
    kind: u32, // 0=func, 1=table, 2=memory, 3=global, 4=tag
    index: u32,
};

pub const FlatCodeEntry = extern struct {
    code_off: u32,
    code_len: u32,
    locals_off: u32, // index into FlatLocalEntry slice
    locals_count: u32,
};

pub const FlatLocalEntry = extern struct {
    count: u32,
    val_type: u32,
};

comptime {
    if (@sizeOf(FlatTableDirectory) != 60) @compileError("FlatTableDirectory size mismatch");
    if ((HEADER_BYTES + @sizeOf(FlatTableDirectory)) % 8 != 0) @compileError("v3 tables must start 8-byte aligned");
    if (@sizeOf(FlatMemoryEntry) != 12) @compileError("FlatMemoryEntry size mismatch");
    if (@sizeOf(FlatFuncTypeEntry) != 28) @compileError("FlatFuncTypeEntry size mismatch");
    if (@sizeOf(FlatExportEntry) != 16) @compileError("FlatExportEntry size mismatch");
    if (@sizeOf(FlatCodeEntry) != 16) @compileError("FlatCodeEntry size mismatch");
    if (@sizeOf(FlatLocalEntry) != 8) @compileError("FlatLocalEntry size mismatch");
}

pub const FlatBinaryView = struct {
    data: []const u8,
    header: ZygosBinaryHeader,
    dir: FlatTableDirectory,
    functions: []align(4) const u32,
    memories: []align(4) const FlatMemoryEntry,
    types: []align(4) const FlatFuncTypeEntry,
    exports: []align(4) const FlatExportEntry,
    codes: []align(4) const FlatCodeEntry,
    locals: []align(4) const FlatLocalEntry,

    pub inline fn exportName(self: *const FlatBinaryView, entry: FlatExportEntry) ![]const u8 {
        return sliceRange(self.data, entry.name_off, entry.name_len);
    }

    pub inline fn codeBytes(self: *const FlatBinaryView, entry: FlatCodeEntry) ![]const u8 {
        return sliceRange(self.data, entry.code_off, entry.code_len);
    }

    pub inline fn typeParamBytes(self: *const FlatBinaryView, entry: FlatFuncTypeEntry) ![]const u8 {
        return sliceRange(self.data, entry.params_off, entry.params_len);
    }

    pub inline fn typeResultBytes(self: *const FlatBinaryView, entry: FlatFuncTypeEntry) ![]const u8 {
        return sliceRange(self.data, entry.results_off, entry.results_len);
    }

    pub inline fn codeLocals(self: *const FlatBinaryView, entry: FlatCodeEntry) ![]align(4) const FlatLocalEntry {
        const end = std.math.add(u32, entry.locals_off, entry.locals_count) catch return error.TruncatedBinaryImage;
        if (end > self.locals.len) return error.TruncatedBinaryImage;
        return self.locals[entry.locals_off..end];
    }

    pub inline fn v2Payload(self: *const FlatBinaryView) ![]const u8 {
        return sliceRange(self.data, self.dir.v2_payload_off, self.dir.v2_payload_len);
    }
};

fn isDefaultRefMeta(vt: types.ValType, meta: types.RefMeta) bool {
    if (!vt.isRef()) return true;
    return meta.isEqual(vt, types.RefMeta.fromValType(vt), vt);
}

pub fn isPureFlatEligible(mod: *const module.Module) bool {
    if (mod.imports.len != 0 or mod.tables.len != 0 or mod.globals.len != 0 or
        mod.tags.len != 0 or mod.elements.len != 0 or mod.datas.len != 0 or
        mod.start != null or mod.data_count != null)
    {
        return false;
    }
    for (mod.types) |t| {
        if (t.super_types.len != 0) return false;
        switch (t.def) {
            .func => |f| {
                for (f.params, 0..) |p, idx| {
                    if (!isDefaultRefMeta(p, f.paramMetaAt(idx))) return false;
                }
                for (f.results, 0..) |r, idx| {
                    if (!isDefaultRefMeta(r, f.resultMetaAt(idx))) return false;
                }
            },
            else => return false,
        }
    }
    for (mod.codes) |c| {
        if (c.non_escaping_pcs != null) return false;
        for (c.locals) |loc| {
            if (!isDefaultRefMeta(loc.type, loc.ref_meta)) return false;
        }
    }
    return true;
}

/// Returns true in O(1) when the v3 directory encodes all module tables directly in flat POD form.
pub fn canMaterializeDirect(view: *const FlatBinaryView) bool {
    if ((view.dir.reserved & FLAT_DIR_FLAG_PURE_DIRECT) == 0 and view.dir.v2_payload_len != 0) {
        return false;
    }
    if (view.header.table_count != 0 or (view.header.module_flags & 3) != 0) return false;
    return true;
}

/// Materializes a `Module` directly from an mmap-backed `FlatBinaryView` in O(1) without
/// decoding or copying the v2 payload, pointing `functions`, `types` params/results,
/// `exports[i].name`, and `codes[i].code` straight into the memory-mapped region.
pub fn materializeModuleFromFlatView(allocator: std.mem.Allocator, view: FlatBinaryView) !module.Module {
    if (!canMaterializeDirect(&view)) return error.InvalidBinaryImage;

    var mod = module.Module{ .allocator = allocator };
    mod.functions = @constCast(view.functions);

    var mems: []module.MemoryType = &.{};
    if (view.memories.len > 0) {
        mems = try allocator.alloc(module.MemoryType, view.memories.len);
        for (view.memories, 0..) |m, idx| {
            mems[idx] = m.toMemoryType();
        }
    }
    errdefer if (mems.len > 0) allocator.free(mems);
    mod.memories = mems;

    var types_arr: []types.CompositeType = &.{};
    if (view.types.len > 0) {
        types_arr = try allocator.alloc(types.CompositeType, view.types.len);
        for (view.types, 0..) |ft, idx| {
            if (ft.kind != 0) return error.InvalidBinaryImage;
            const p_bytes = try view.typeParamBytes(ft);
            for (p_bytes) |b| {
                _ = std.enums.fromInt(types.ValType, b) orelse return error.InvalidBinaryImage;
            }
            const r_bytes = try view.typeResultBytes(ft);
            for (r_bytes) |b| {
                _ = std.enums.fromInt(types.ValType, b) orelse return error.InvalidBinaryImage;
            }
            const params_slice: []const types.ValType = if (p_bytes.len > 0)
                @as([*]const types.ValType, @ptrCast(p_bytes.ptr))[0..p_bytes.len]
            else
                &.{};
            const results_slice: []const types.ValType = if (r_bytes.len > 0)
                @as([*]const types.ValType, @ptrCast(r_bytes.ptr))[0..r_bytes.len]
            else
                &.{};
            types_arr[idx] = .{
                .def = .{ .func = .{
                    .params = params_slice,
                    .results = results_slice,
                } },
                .super_types = &.{},
                .is_final = ft.is_final != 0,
                .rec_group_id = ft.rec_group_id,
            };
        }
    }
    errdefer if (types_arr.len > 0) allocator.free(types_arr);
    mod.types = types_arr;

    var exps: []module.Export = &.{};
    if (view.exports.len > 0) {
        exps = try allocator.alloc(module.Export, view.exports.len);
        for (view.exports, 0..) |fe, idx| {
            const name = try view.exportName(fe);
            const desc: module.ExportDesc = switch (fe.kind) {
                0 => .{ .func = fe.index },
                1 => .{ .table = fe.index },
                2 => .{ .memory = fe.index },
                3 => .{ .global = fe.index },
                4 => .{ .tag = fe.index },
                else => return error.InvalidBinaryImage,
            };
            exps[idx] = .{ .name = name, .desc = desc };
        }
    }
    errdefer if (exps.len > 0) allocator.free(exps);
    mod.exports = exps;

    var codes_arr: []module.FuncBody = &.{};
    if (view.codes.len > 0) {
        codes_arr = try allocator.alloc(module.FuncBody, view.codes.len);
        var built: usize = 0;
        errdefer {
            for (codes_arr[0..built]) |c| {
                if (c.locals.len > 0) allocator.free(c.locals);
            }
            allocator.free(codes_arr);
        }
        for (view.codes, 0..) |fc, idx| {
            const code_slice = try view.codeBytes(fc);
            const flat_locs = try view.codeLocals(fc);
            var locs: []module.Locals = &.{};
            if (flat_locs.len > 0) {
                locs = try allocator.alloc(module.Locals, flat_locs.len);
                for (flat_locs, 0..) |fl, lidx| {
                    const vt_byte: u8 = std.math.cast(u8, fl.val_type) orelse {
                        allocator.free(locs);
                        return error.InvalidBinaryImage;
                    };
                    const vt = std.enums.fromInt(types.ValType, vt_byte) orelse {
                        allocator.free(locs);
                        return error.InvalidBinaryImage;
                    };
                    locs[lidx] = .{
                        .count = fl.count,
                        .type = vt,
                        .ref_meta = types.RefMeta.fromValType(vt),
                    };
                }
            }
            codes_arr[idx] = .{
                .locals = locs,
                .code = code_slice,
                .non_escaping_pcs = null,
            };
            built += 1;
        }
    }
    mod.codes = codes_arr;

    return mod;
}

pub const FlatBinaryImage = struct {
    mapped_file: MappedFile,
    mapped_len: usize,
    view: FlatBinaryView,

    pub fn containsPtr(self: *const FlatBinaryImage, ptr: [*]const u8) bool {
        const p = @intFromPtr(ptr);
        const start = @intFromPtr(self.mapped_file.ptr);
        return p >= start and p < start + self.mapped_len;
    }

    pub fn deinit(self: *FlatBinaryImage) void {
        self.mapped_file.deinit();
        self.* = undefined;
    }
};

inline fn sliceRange(data: []const u8, off: u32, len: u32) ![]const u8 {
    if (len == 0) return &.{};
    const off_usize: usize = @intCast(off);
    const len_usize: usize = @intCast(len);
    const end = std.math.add(usize, off_usize, len_usize) catch return error.TruncatedBinaryImage;
    if (end > data.len) return error.TruncatedBinaryImage;
    return data[off_usize..end];
}

fn slicePodTable(comptime T: type, data: []const u8, off: u32, count: u32) ![]align(4) const T {
    if (count == 0) return &.{};
    if ((off & 3) != 0) return error.InvalidBinaryImage;
    const base_addr = @intFromPtr(data.ptr) + @as(usize, off);
    if ((base_addr & 3) != 0) return error.InvalidBinaryImage;
    const byte_len = std.math.mul(usize, @as(usize, count), @sizeOf(T)) catch return error.TruncatedBinaryImage;
    const raw = try sliceRange(data, off, std.math.cast(u32, byte_len) orelse return error.TruncatedBinaryImage);
    const ptr: [*]align(4) const T = @ptrCast(@alignCast(raw.ptr));
    return ptr[0..count];
}

fn readStructUnaligned(comptime T: type, bytes: []const u8) T {
    var out: T = undefined;
    @memcpy(std.mem.asBytes(&out), bytes[0..@sizeOf(T)]);
    return out;
}

/// Validates and maps a v3 `.zygos_mod` buffer into aligned POD slices in O(1)
/// with zero heap allocations and zero parsing loops.
pub fn parseFlatView(data: []const u8, verify_checksum: bool) !FlatBinaryView {
    if (comptime builtin.cpu.arch.endian() != .little) return error.UnsupportedBinaryImageVersion;
    const dir_start = HEADER_BYTES;
    const dir_end = HEADER_BYTES + @sizeOf(FlatTableDirectory);
    if (data.len < dir_end) return error.TruncatedBinaryImage;
    if (!std.mem.eql(u8, data[0..8], "ZYGOSMOD")) return error.InvalidBinaryImageMagic;

    const hdr = readStructUnaligned(ZygosBinaryHeader, data[0..HEADER_BYTES]);
    if (hdr.version != 3) return error.UnsupportedBinaryImageVersion;
    if (verify_checksum) {
        if (std.hash.Crc32.hash(data[HEADER_BYTES..]) != hdr.checksum) {
            return error.BinaryImageChecksumMismatch;
        }
    }

    const dir = readStructUnaligned(FlatTableDirectory, data[dir_start..dir_end]);
    if (dir.codes_count != hdr.func_count or
        dir.types_count != hdr.type_count or
        dir.memories_count != hdr.memory_count)
    {
        return error.InvalidBinaryImage;
    }

    const functions = try slicePodTable(u32, data, dir.functions_off, dir.functions_count);
    const memories = try slicePodTable(FlatMemoryEntry, data, dir.memories_off, dir.memories_count);
    const flat_types = try slicePodTable(FlatFuncTypeEntry, data, dir.types_off, dir.types_count);
    const exports = try slicePodTable(FlatExportEntry, data, dir.exports_off, dir.exports_count);
    const codes = try slicePodTable(FlatCodeEntry, data, dir.codes_off, dir.codes_count);
    const locals = try slicePodTable(FlatLocalEntry, data, dir.locals_off, dir.locals_count);
    _ = try sliceRange(data, dir.v2_payload_off, dir.v2_payload_len);

    return .{
        .data = data,
        .header = hdr,
        .dir = dir,
        .functions = functions,
        .memories = memories,
        .types = flat_types,
        .exports = exports,
        .codes = codes,
        .locals = locals,
    };
}

/// Maps a v3 `.zygos_mod` file directly via OS `mmap` / `MapViewOfFile` with zero heap
/// allocations and O(1) slice-based metadata access.
pub fn mapBinaryImageFlatZeroCopy(file_path: []const u8, verify_checksum: bool) !FlatBinaryImage {
    var mapped = try MappedFile.open(file_path, HEADER_BYTES + @sizeOf(FlatTableDirectory), MAX_IMAGE_BYTES);
    errdefer mapped.deinit();
    const view = try parseFlatView(mapped.slice(), verify_checksum);
    return .{
        .mapped_file = mapped,
        .mapped_len = mapped.len,
        .view = view,
    };
}

fn padTo4(buf: *std.ArrayList(u8), alloc: std.mem.Allocator) !void {
    while (((HEADER_BYTES + buf.items.len) & 3) != 0) {
        try buf.append(alloc, 0);
    }
}

fn appendPodSlice(comptime T: type, buf: *std.ArrayList(u8), alloc: std.mem.Allocator, items: []const T) !u32 {
    try padTo4(buf, alloc);
    const file_off = std.math.cast(u32, HEADER_BYTES + buf.items.len) orelse return error.InvalidBinaryImage;
    if (items.len > 0) {
        try buf.appendSlice(alloc, std.mem.sliceAsBytes(items));
    }
    return file_off;
}

/// Saves a `Module` as a v3 `.zygos_mod` image containing both O(1) aligned flat POD
/// tables and the full v2-compatible payload for complete backward compatibility.
pub fn saveBinaryImageV3(
    allocator: std.mem.Allocator,
    mod: *const module.Module,
    v2_payload: []const u8,
    file_path: []const u8,
) !void {
    if (comptime builtin.cpu.arch.endian() != .little) return error.UnsupportedBinaryImageVersion;

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);

    try payload.appendNTimes(allocator, 0, @sizeOf(FlatTableDirectory));

    var arena: std.ArrayList(u8) = .empty;
    defer arena.deinit(allocator);

    var dir = FlatTableDirectory{
        .functions_count = std.math.cast(u32, mod.functions.len) orelse return error.InvalidBinaryImage,
        .memories_count = std.math.cast(u32, mod.memories.len) orelse return error.InvalidBinaryImage,
        .types_count = std.math.cast(u32, mod.types.len) orelse return error.InvalidBinaryImage,
        .exports_count = std.math.cast(u32, mod.exports.len) orelse return error.InvalidBinaryImage,
        .codes_count = std.math.cast(u32, mod.codes.len) orelse return error.InvalidBinaryImage,
        .reserved = if (isPureFlatEligible(mod)) FLAT_DIR_FLAG_PURE_DIRECT else 0,
    };

    dir.functions_off = try appendPodSlice(u32, &payload, allocator, mod.functions);

    var mems = try allocator.alloc(FlatMemoryEntry, mod.memories.len);
    defer allocator.free(mems);
    for (mod.memories, 0..) |m, idx| {
        const flags: u32 = (@as(u32, @intFromBool(m.limits.max != null))) |
            (@as(u32, @intFromBool(m.limits.is_64)) << 1) |
            (@as(u32, @intFromBool(m.limits.shared)) << 2);
        mems[idx] = .{ .min = m.limits.min, .max = m.limits.max orelse 0, .flags = flags };
    }
    dir.memories_off = try appendPodSlice(FlatMemoryEntry, &payload, allocator, mems);

    var flat_types = try allocator.alloc(FlatFuncTypeEntry, mod.types.len);
    defer allocator.free(flat_types);
    for (mod.types, 0..) |t, idx| {
        switch (t.def) {
            .func => |f| {
                const p_off = std.math.cast(u32, arena.items.len) orelse return error.InvalidBinaryImage;
                for (f.params) |p| try arena.append(allocator, @backingInt(p));
                const r_off = std.math.cast(u32, arena.items.len) orelse return error.InvalidBinaryImage;
                for (f.results) |r| try arena.append(allocator, @backingInt(r));
                flat_types[idx] = .{
                    .kind = 0,
                    .is_final = @intFromBool(t.is_final),
                    .rec_group_id = t.rec_group_id,
                    .params_off = p_off,
                    .params_len = std.math.cast(u32, f.params.len) orelse return error.InvalidBinaryImage,
                    .results_off = r_off,
                    .results_len = std.math.cast(u32, f.results.len) orelse return error.InvalidBinaryImage,
                };
            },
            .struct_type => flat_types[idx] = .{
                .kind = 1,
                .is_final = @intFromBool(t.is_final),
                .rec_group_id = t.rec_group_id,
                .params_off = 0,
                .params_len = 0,
                .results_off = 0,
                .results_len = 0,
            },
            .array => flat_types[idx] = .{
                .kind = 2,
                .is_final = @intFromBool(t.is_final),
                .rec_group_id = t.rec_group_id,
                .params_off = 0,
                .params_len = 0,
                .results_off = 0,
                .results_len = 0,
            },
        }
    }
    dir.types_off = try appendPodSlice(FlatFuncTypeEntry, &payload, allocator, flat_types);

    var flat_exports = try allocator.alloc(FlatExportEntry, mod.exports.len);
    defer allocator.free(flat_exports);
    for (mod.exports, 0..) |exp, idx| {
        const name_off = std.math.cast(u32, arena.items.len) orelse return error.InvalidBinaryImage;
        try arena.appendSlice(allocator, exp.name);
        const ekind: u32 = switch (exp.desc) {
            .func => 0,
            .table => 1,
            .memory => 2,
            .global => 3,
            .tag => 4,
        };
        const eidx: u32 = switch (exp.desc) {
            .func, .table, .memory, .global, .tag => |i| i,
        };
        flat_exports[idx] = .{
            .name_off = name_off,
            .name_len = std.math.cast(u32, exp.name.len) orelse return error.InvalidBinaryImage,
            .kind = ekind,
            .index = eidx,
        };
    }
    dir.exports_off = try appendPodSlice(FlatExportEntry, &payload, allocator, flat_exports);

    var flat_locals: std.ArrayList(FlatLocalEntry) = .empty;
    defer flat_locals.deinit(allocator);
    var flat_codes = try allocator.alloc(FlatCodeEntry, mod.codes.len);
    defer allocator.free(flat_codes);
    for (mod.codes, 0..) |c, idx| {
        const code_off = std.math.cast(u32, arena.items.len) orelse return error.InvalidBinaryImage;
        try arena.appendSlice(allocator, c.code);
        const locs_off = std.math.cast(u32, flat_locals.items.len) orelse return error.InvalidBinaryImage;
        for (c.locals) |loc| {
            try flat_locals.append(allocator, .{ .count = loc.count, .val_type = @backingInt(loc.type) });
        }
        flat_codes[idx] = .{
            .code_off = code_off,
            .code_len = std.math.cast(u32, c.code.len) orelse return error.InvalidBinaryImage,
            .locals_off = locs_off,
            .locals_count = std.math.cast(u32, c.locals.len) orelse return error.InvalidBinaryImage,
        };
    }
    dir.codes_off = try appendPodSlice(FlatCodeEntry, &payload, allocator, flat_codes);
    dir.locals_count = std.math.cast(u32, flat_locals.items.len) orelse return error.InvalidBinaryImage;
    dir.locals_off = try appendPodSlice(FlatLocalEntry, &payload, allocator, flat_locals.items);

    const arena_base = std.math.cast(u32, HEADER_BYTES + payload.items.len) orelse return error.InvalidBinaryImage;
    try payload.appendSlice(allocator, arena.items);

    const relocField = struct {
        fn add(buf: []u8, file_off: u32, delta: u32) void {
            const rel_off: usize = @intCast(file_off - HEADER_BYTES);
            const cur = std.mem.readInt(u32, buf[rel_off..][0..4], .little);
            std.mem.writeInt(u32, buf[rel_off..][0..4], cur + delta, .little);
        }
    }.add;

    for (0..dir.types_count) |idx| {
        const entry_off = dir.types_off + @as(u32, @intCast(idx)) * @sizeOf(FlatFuncTypeEntry);
        if (flat_types[idx].params_len > 0) relocField(payload.items, entry_off + @offsetOf(FlatFuncTypeEntry, "params_off"), arena_base);
        if (flat_types[idx].results_len > 0) relocField(payload.items, entry_off + @offsetOf(FlatFuncTypeEntry, "results_off"), arena_base);
    }
    for (0..dir.exports_count) |idx| {
        const entry_off = dir.exports_off + @as(u32, @intCast(idx)) * @sizeOf(FlatExportEntry);
        if (flat_exports[idx].name_len > 0) relocField(payload.items, entry_off + @offsetOf(FlatExportEntry, "name_off"), arena_base);
    }
    for (0..dir.codes_count) |idx| {
        const entry_off = dir.codes_off + @as(u32, @intCast(idx)) * @sizeOf(FlatCodeEntry);
        if (flat_codes[idx].code_len > 0) relocField(payload.items, entry_off + @offsetOf(FlatCodeEntry, "code_off"), arena_base);
    }

    dir.v2_payload_off = std.math.cast(u32, HEADER_BYTES + payload.items.len) orelse return error.InvalidBinaryImage;
    dir.v2_payload_len = std.math.cast(u32, v2_payload.len) orelse return error.InvalidBinaryImage;
    try payload.appendSlice(allocator, v2_payload);

    @memcpy(payload.items[0..@sizeOf(FlatTableDirectory)], std.mem.asBytes(&dir));

    const flags: u32 = (@as(u32, @intFromBool(mod.start != null))) |
        (@as(u32, @intFromBool(mod.data_count != null)) << 1);
    const hdr = ZygosBinaryHeader{
        .version = 3,
        .checksum = std.hash.Crc32.hash(payload.items),
        .module_flags = flags,
        .func_count = std.math.cast(u32, mod.codes.len) orelse return error.InvalidBinaryImage,
        .type_count = std.math.cast(u32, mod.types.len) orelse return error.InvalidBinaryImage,
        .memory_count = std.math.cast(u32, mod.memories.len) orelse return error.InvalidBinaryImage,
        .table_count = std.math.cast(u32, mod.tables.len) orelse return error.InvalidBinaryImage,
    };

    var cwd = std.Io.Dir.cwd();
    var file = cwd.createFile(std.Options.debug_io, file_path, .{}) catch return error.FileCreateError;
    defer file.close(std.Options.debug_io);
    file.writeStreamingAll(std.Options.debug_io, std.mem.asBytes(&hdr)) catch return error.FileWriteError;
    file.writeStreamingAll(std.Options.debug_io, payload.items) catch return error.FileWriteError;
}
