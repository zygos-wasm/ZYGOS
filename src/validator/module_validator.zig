//! module_validator.zig — Module-level and signature validation for WASM modules

const std = @import("std");
const types = @import("../types.zig");
const errors = @import("../errors.zig");
const module = @import("../module.zig");
const decoder_mod = @import("../decoder.zig");
const val_types = @import("types.zig");

const ValType = types.ValType;
const RefType = types.RefType;
const WasmError = errors.WasmError;
const Module = module.Module;
const Decoder = decoder_mod.Decoder;

pub fn validateMemoryCount(mod: *const Module) WasmError!void {
    var total_memories: usize = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .memory) total_memories += 1;
    }
    total_memories += mod.memories.len;
    if (total_memories > 64) {
        return error.InvalidMemoryAccess;
    }
}

pub fn validateMemories(mod: *const Module) WasmError!void {
    for (mod.imports) |imp| {
        if (imp.desc == .memory) {
            const limits = imp.desc.memory.limits;
            if (limits.shared and limits.max == null) return error.ValidationError;
            const max_pages: u64 = if (limits.is_64) 0x1000000000000 else 65536;
            if (limits.min > max_pages) return error.InvalidMemoryAccess;
            if (limits.max) |mx| {
                if (mx > max_pages or mx < limits.min) return error.InvalidMemoryAccess;
            }
        }
    }
    for (mod.memories) |mem| {
        const limits = mem.limits;
        if (limits.shared and limits.max == null) return error.ValidationError;
        const max_pages: u64 = if (limits.is_64) 0x1000000000000 else 65536;
        if (limits.min > max_pages) return error.InvalidMemoryAccess;
        if (limits.max) |mx| {
            if (mx > max_pages or mx < limits.min) return error.InvalidMemoryAccess;
        }
    }
}

fn validateTableLimits(limits: module.Limits) WasmError!void {
    // WebAssembly threads only permits shared limits on memories, not tables.
    if (limits.shared) return error.ValidationError;
    const max_entries: u64 = if (limits.is_64) std.math.maxInt(u64) else std.math.maxInt(u32);
    if (limits.min > max_entries) return error.InvalidTableAccess;
    if (limits.max) |mx| {
        if (mx > max_entries or mx < limits.min) return error.InvalidTableAccess;
    }
}

pub fn validateTables(mod: *const Module) WasmError!void {
    for (mod.imports) |imp| {
        if (imp.desc == .table) {
            const tbl = imp.desc.table;
            if (tbl.ref_meta.kind == .concrete and tbl.ref_meta.type_idx >= mod.types.len) {
                return error.ValidationError;
            }
            try validateTableLimits(tbl.limits);
        }
    }
    for (mod.tables) |t| {
        if (t.ref_meta.kind == .concrete and t.ref_meta.type_idx >= mod.types.len) {
            return error.ValidationError;
        }
        if (!types.RefMeta.isDefaultable(t.ref_type.toValType(), t.ref_meta) and !t.has_init_expr) {
            return error.TypeMismatch;
        }
        try validateTableLimits(t.limits);
    }
}

pub fn validateTableInits(allocator: std.mem.Allocator, mod: *const Module) WasmError!void {
    const imported_globals = countImportedGlobals(mod);
    for (mod.tables) |t| {
        if (t.has_init_expr) {
            try validateConstExprEx(allocator, mod, t.init_expr, t.ref_type.toValType(), t.ref_meta, imported_globals);
        }
    }
}

fn validateMetaBound(vt: ValType, meta: types.RefMeta, max_type_idx: usize) bool {
    if (!vt.isRef()) return true;
    if (meta.kind == .concrete) return meta.type_idx < max_type_idx;
    return true;
}

pub fn validateTypes(mod: *const Module) WasmError!void {
    // Types are visited group by group and the end of each recursive
    // group is computed once, so the cost of this pass stays linear in
    // the number of types instead of growing with the square of the
    // largest group.
    var group_start: usize = 0;
    while (group_start < mod.types.len) {
        const group_id = mod.types[group_start].rec_group_id;
        var group_end: usize = group_start + 1;
        while (group_end < mod.types.len and mod.types[group_end].rec_group_id == group_id) {
            group_end += 1;
        }
        for (mod.types[group_start..group_end], group_start..) |ct, i| {
            switch (ct.def) {
                .func => |f| {
                    for (f.params, 0..) |p, pi| {
                        if (!validateMetaBound(p, f.paramMetaAt(pi), group_end)) return error.ValidationError;
                    }
                    for (f.results, 0..) |r, ri| {
                        if (!validateMetaBound(r, f.resultMetaAt(ri), group_end)) return error.ValidationError;
                    }
                },
                .struct_type => |s| {
                    for (s.fields) |fld| {
                        if (fld.storage == .val and !validateMetaBound(fld.storage.val, fld.ref_meta, group_end)) {
                            return error.ValidationError;
                        }
                    }
                },
                .array => |a| {
                    if (a.element.storage == .val and !validateMetaBound(a.element.storage.val, a.element.ref_meta, group_end)) {
                        return error.ValidationError;
                    }
                },
            }
            if (ct.super_types.len > 1) return error.ValidationError;
            for (ct.super_types) |st_idx| {
                if (st_idx >= mod.types.len or st_idx >= i) return error.ValidationError;
                if (mod.types[st_idx].is_final) return error.ValidationError;
                if (!ct.matchesSupertypeStructurally(mod.types[st_idx], mod.types)) return error.ValidationError;
            }
        }
        group_start = group_end;
    }
    for (mod.functions) |ft_idx| {
        if (ft_idx >= mod.types.len) return error.ValidationError;
        if (mod.types[ft_idx].def != .func) return error.ValidationError;
    }
    for (mod.globals) |g| {
        if (g.type.ref_meta.kind == .concrete and g.type.ref_meta.type_idx >= mod.types.len) {
            return error.ValidationError;
        }
    }
}

pub fn validateTags(mod: *const Module) WasmError!void {
    for (mod.imports) |imp| {
        if (imp.desc == .tag) {
            const tag_type = imp.desc.tag;
            if (tag_type.attribute != 0) return error.ValidationError;
            if (tag_type.type_idx >= mod.types.len) return error.ValidationError;
            switch (mod.types[tag_type.type_idx].def) {
                .func => |f| if (f.results.len != 0) return error.ValidationError,
                else => return error.ValidationError,
            }
        }
    }
    for (mod.tags) |tag| {
        if (tag.type.attribute != 0) return error.ValidationError;
        if (tag.type.type_idx >= mod.types.len) return error.ValidationError;
        switch (mod.types[tag.type.type_idx].def) {
            .func => |f| if (f.results.len != 0) return error.ValidationError,
            else => return error.ValidationError,
        }
    }
}

pub fn validateStart(mod: *const Module) WasmError!void {
    if (mod.start) |start_idx| {
        const func_type = try getFuncType(mod, start_idx);
        if (func_type.params.len != 0 or func_type.results.len != 0) {
            return error.ValidationError;
        }
    }
}

pub fn hasMemory(mod: *const Module) bool {
    for (mod.imports) |imp| {
        if (imp.desc == .memory) return true;
    }
    return mod.memories.len > 0;
}

pub fn getFuncTypeIdx(mod: *const Module, func_idx: u32) WasmError!u32 {
    var current_idx: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) {
            if (current_idx == func_idx) {
                const type_idx = imp.desc.func;
                if (type_idx >= mod.types.len) return error.ValidationError;
                return type_idx;
            }
            current_idx += 1;
        }
    }
    const internal_idx = func_idx - current_idx;
    if (internal_idx >= mod.functions.len) return error.ValidationError;
    const type_idx = mod.functions[internal_idx];
    if (type_idx >= mod.types.len) return error.ValidationError;
    return type_idx;
}

pub fn getFuncType(mod: *const Module, func_idx: u32) WasmError!types.FuncType {
    var current_idx: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) {
            if (current_idx == func_idx) {
                const type_idx = imp.desc.func;
                if (type_idx >= mod.types.len) return error.ValidationError;
                return switch (mod.types[type_idx].def) {
                    .func => |f| f,
                    else => return error.ValidationError,
                };
            }
            current_idx += 1;
        }
    }
    const internal_idx = func_idx - current_idx;
    if (internal_idx >= mod.functions.len) return error.ValidationError;
    const type_idx = mod.functions[internal_idx];
    if (type_idx >= mod.types.len) return error.ValidationError;
    return switch (mod.types[type_idx].def) {
        .func => |f| f,
        else => return error.ValidationError,
    };
}

pub fn getBlockTypeSig(mod: *const Module, block_type: types.BlockType) WasmError!types.FuncType {
    return switch (block_type) {
        .empty => .{ .params = &.{}, .results = &.{} },
        .type => |vt| {
            const results = switch (vt) {
                .i32 => @as([]const ValType, &[_]ValType{.i32}),
                .i64 => &[_]ValType{.i64},
                .f32 => &[_]ValType{.f32},
                .f64 => &[_]ValType{.f64},
                .v128 => &[_]ValType{.v128},
                .funcref => &[_]ValType{.funcref},
                .externref => &[_]ValType{.externref},
                .anyref => &[_]ValType{.anyref},
                .eqref => &[_]ValType{.eqref},
                .i31ref => &[_]ValType{.i31ref},
                .structref => &[_]ValType{.structref},
                .arrayref => &[_]ValType{.arrayref},
                .contref => &[_]ValType{.contref},
            };
            return .{ .params = &.{}, .results = results };
        },
        .index => |idx| {
            if (idx >= mod.types.len) return error.ValidationError;
            const comp = mod.types[idx];
            return switch (comp.def) {
                .func => |f| f,
                else => return error.TypeMismatch,
            };
        },
    };
}

pub const BlockSigEx = struct {
    sig: types.FuncType,
    result_meta0: ?types.RefMeta = null,
};

pub fn readBlockTypeEx(dec: *Decoder, mod: *const Module) WasmError!BlockSigEx {
    const byte = try dec.readByte();
    if (byte == 0x40) return .{ .sig = .{ .params = &.{}, .results = &.{} } };
    if (byte == 0x63 or byte == 0x64) {
        const ex = try dec.readHeapTypeEx(byte == 0x63);
        if (ex.meta.kind == .concrete and ex.meta.type_idx >= mod.types.len) {
            return error.ValidationError;
        }
        const sig = try getBlockTypeSig(mod, .{ .type = ex.rt.toValType() });
        return .{ .sig = sig, .result_meta0 = ex.meta };
    }
    const meta0: ?types.RefMeta = switch (byte) {
        0x70 => .{ .nullable = true, .kind = .abs_func },
        0x73 => .{ .nullable = true, .kind = .abs_nofunc },
        0x6F => .{ .nullable = true, .kind = .abs_extern },
        0x72 => .{ .nullable = true, .kind = .abs_noextern },
        0x6E => .{ .nullable = true, .kind = .abs_any },
        0x71 => .{ .nullable = true, .kind = .abs_none },
        0x68 => .{ .nullable = true, .kind = .abs_cont },
        0x74 => .{ .nullable = true, .kind = .abs_noexn },
        0x6D => .{ .nullable = true, .kind = .abs_eq },
        0x6C => .{ .nullable = true, .kind = .abs_i31 },
        0x6B => .{ .nullable = true, .kind = .abs_struct },
        0x6A => .{ .nullable = true, .kind = .abs_array },
        0x69 => .{ .nullable = true, .kind = .abs_exn },
        else => null,
    };
    dec.pos -= 1;
    const bt = try readBlockType(dec);
    const sig = try getBlockTypeSig(mod, bt);
    return .{ .sig = sig, .result_meta0 = meta0 };
}

pub fn readBlockType(dec: *Decoder) WasmError!types.BlockType {
    const byte = try dec.readByte();
    if (byte == 0x40) return .empty;
    return switch (byte) {
        0x7F => .{ .type = .i32 },
        0x7E => .{ .type = .i64 },
        0x7D => .{ .type = .f32 },
        0x7C => .{ .type = .f64 },
        0x7B => .{ .type = .v128 },
        0x70, 0x73 => .{ .type = .funcref },
        0x6F, 0x72 => .{ .type = .externref },
        0x6E, 0x71, 0x74, 0x69 => .{ .type = .anyref },
        0x6D => .{ .type = .eqref },
        0x6C => .{ .type = .i31ref },
        0x6B => .{ .type = .structref },
        0x6A => .{ .type = .arrayref },
        0x68 => .{ .type = .contref },
        0x63, 0x64 => .{ .type = (try dec.readHeapType()).toValType() },
        else => {
            dec.pos -= 1;
            const idx = try dec.readVarInt(i32);
            if (idx < 0) return error.MalformedSection;
            return .{ .index = @intCast(idx) };
        },
    };
}

pub fn getGlobalType(mod: *const Module, global_idx: u32) WasmError!module.GlobalType {
    var current_idx: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .global) {
            if (current_idx == global_idx) {
                return imp.desc.global;
            }
            current_idx += 1;
        }
    }
    const internal_idx = global_idx - current_idx;
    if (internal_idx >= mod.globals.len) {
        return error.ValidationError;
    }
    return mod.globals[internal_idx].type;
}

pub fn getMemoryType(mod: *const Module, mem_idx: u32) WasmError!module.MemoryType {
    var current_idx: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .memory) {
            if (current_idx == mem_idx) {
                return imp.desc.memory;
            }
            current_idx += 1;
        }
    }
    const internal_idx = mem_idx - current_idx;
    if (internal_idx >= mod.memories.len) return error.ValidationError;
    return mod.memories[internal_idx];
}

pub fn getTagType(mod: *const Module, tag_idx: u32) WasmError!types.FuncType {
    var current_idx: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .tag) {
            if (current_idx == tag_idx) {
                const type_idx = imp.desc.tag.type_idx;
                if (type_idx >= mod.types.len) return error.ValidationError;
                return switch (mod.types[type_idx].def) {
                    .func => |f| f,
                    else => return error.ValidationError,
                };
            }
            current_idx += 1;
        }
    }
    const internal_idx = tag_idx - current_idx;
    if (internal_idx >= mod.tags.len) return error.ValidationError;
    const type_idx = mod.tags[internal_idx].type.type_idx;
    if (type_idx >= mod.types.len) return error.ValidationError;
    return switch (mod.types[type_idx].def) {
        .func => |f| f,
        else => return error.ValidationError,
    };
}

pub fn getTableRefMeta(mod: *const Module, table_idx: u32) WasmError!types.RefMeta {
    var current_idx: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .table) {
            if (current_idx == table_idx) {
                return types.RefMeta.resolve(imp.desc.table.ref_type.toValType(), imp.desc.table.ref_meta);
            }
            current_idx += 1;
        }
    }
    const internal_idx = table_idx - current_idx;
    if (internal_idx >= mod.tables.len) return error.ValidationError;
    return types.RefMeta.resolve(mod.tables[internal_idx].ref_type.toValType(), mod.tables[internal_idx].ref_meta);
}

pub fn getTableRefType(mod: *const Module, table_idx: u32) WasmError!types.RefType {
    var current_idx: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .table) {
            if (current_idx == table_idx) {
                return imp.desc.table.ref_type;
            }
            current_idx += 1;
        }
    }
    const internal_idx = table_idx - current_idx;
    if (internal_idx >= mod.tables.len) {
        return error.ValidationError;
    }
    return mod.tables[internal_idx].ref_type;
}

pub fn getTableCount(mod: *const Module) usize {
    var table_count: usize = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .table) table_count += 1;
    }
    return table_count + mod.tables.len;
}

const IndexCounts = struct {
    funcs: usize = 0,
    tables: usize = 0,
    mems: usize = 0,
    globals: usize = 0,
    tags: usize = 0,
};

fn countModuleIndices(mod: *const Module) IndexCounts {
    var c = IndexCounts{};
    for (mod.imports) |imp| {
        switch (imp.desc) {
            .func => c.funcs += 1,
            .table => c.tables += 1,
            .memory => c.mems += 1,
            .global => c.globals += 1,
            .tag => c.tags += 1,
        }
    }
    c.funcs += mod.functions.len;
    c.tables += mod.tables.len;
    c.mems += mod.memories.len;
    c.globals += mod.globals.len;
    c.tags += mod.tags.len;
    return c;
}

pub fn validateImports(mod: *const Module) WasmError!void {
    for (mod.imports) |imp| {
        switch (imp.desc) {
            .func => |type_idx| {
                if (type_idx >= mod.types.len) return error.ValidationError;
                switch (mod.types[type_idx].def) {
                    .func => {},
                    else => return error.ValidationError,
                }
            },
            .table => |t| {
                if (t.ref_meta.kind == .concrete and t.ref_meta.type_idx >= mod.types.len) {
                    return error.ValidationError;
                }
            },
            .global => |g| {
                if (g.ref_meta.kind == .concrete and g.ref_meta.type_idx >= mod.types.len) {
                    return error.ValidationError;
                }
            },
            else => {},
        }
    }
}

pub fn validateExports(allocator: std.mem.Allocator, mod: *const Module) WasmError!void {
    const counts = countModuleIndices(mod);
    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();

    for (mod.exports) |exp| {
        const gop = seen.getOrPut(exp.name) catch return error.OutOfMemory;
        if (gop.found_existing) return error.ValidationError;
        const ok = switch (exp.desc) {
            .func => |idx| idx < counts.funcs,
            .table => |idx| idx < counts.tables,
            .memory => |idx| idx < counts.mems,
            .global => |idx| idx < counts.globals,
            .tag => |idx| idx < counts.tags,
        };
        if (!ok) return error.ValidationError;
    }
}

pub fn validateDatas(allocator: std.mem.Allocator, mod: *const Module) WasmError!void {
    const counts = countModuleIndices(mod);
    for (mod.datas) |d| {
        if (!d.passive) {
            if (d.memory_index >= counts.mems) return error.InvalidMemoryAccess;
            const mem_type = try getMemoryType(mod, d.memory_index);
            const expected_offset_vt: ValType = if (mem_type.limits.is_64) .i64 else .i32;
            // Segment offsets are validated in the full module context
            // (spec 3.0): any immutable global, imported or defined.
            try validateConstExpr(allocator, mod, d.offset_expr, expected_offset_vt, counts.globals);
        }
    }
}

fn getTableMetaByIdx(mod: *const Module, idx: u32) ?struct { rt: types.RefType, meta: types.RefMeta } {
    var cur: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .table) {
            if (cur == idx) return .{ .rt = imp.desc.table.ref_type, .meta = imp.desc.table.ref_meta };
            cur += 1;
        }
    }
    const local_idx = idx - cur;
    if (local_idx < mod.tables.len) return .{ .rt = mod.tables[local_idx].ref_type, .meta = mod.tables[local_idx].ref_meta };
    return null;
}

pub fn validateElements(allocator: std.mem.Allocator, mod: *const Module) WasmError!void {
    const counts = countModuleIndices(mod);
    for (mod.elements) |el| {
        const el_meta = if (el.init_exprs.len == 0 and el.ref_meta.kind == .unspecified)
            types.RefMeta{ .nullable = false, .kind = .abs_func }
        else
            types.RefMeta.resolve(el.ref_type.toValType(), el.ref_meta);
        if (el_meta.kind == .concrete and el_meta.type_idx >= mod.types.len) {
            return error.ValidationError;
        }
        if (!el.passive) {
            if (el.table_index >= counts.tables) return error.InvalidTableAccess;
            const tbl = getTableMetaByIdx(mod, el.table_index) orelse return error.InvalidTableAccess;
            if (!types.isValTypeSubtype(el.ref_type.toValType(), el_meta, tbl.rt.toValType(), tbl.meta, mod.types, mod.types)) {
                return error.TypeMismatch;
            }
            // Element offsets and items share the data segments'
            // full-context rule (spec 3.0).
            try validateConstExpr(allocator, mod, el.offset_expr, .i32, counts.globals);
        }
        if (el.init_exprs.len > 0) {
            for (el.init_exprs) |expr| {
                try validateConstExprEx(allocator, mod, expr, el.ref_type.toValType(), el_meta, counts.globals);
            }
        } else if (el.ref_type != .funcref) {
            return error.TypeMismatch;
        }
        // func_indices holds real function indices only for index-form
        // segments (kinds 0-3, which carry no init_exprs). Expression-form
        // segments store a placeholder there for items that are not
        // ref.func; those items were validated expression by expression
        // above, and validateConstExprEx range-checks ref.func operands
        // itself, so the range check below applies to index form only.
        if (el.init_exprs.len == 0) {
            for (el.func_indices, 0..) |f_idx, i| {
                const is_n = i < el.is_null.len and el.is_null[i];
                if (!is_n and f_idx >= counts.funcs) {
                    return error.ValidationError;
                }
            }
        }
    }
}

fn countImportedGlobals(mod: *const Module) usize {
    var n: usize = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .global) n += 1;
    }
    return n;
}

pub fn validateGlobals(allocator: std.mem.Allocator, mod: *const Module) WasmError!void {
    const imported_globals = countImportedGlobals(mod);
    for (mod.globals, 0..) |g, i| {
        try validateConstExprEx(allocator, mod, g.init_expr, g.type.val_type, g.type.ref_meta, imported_globals + i);
    }
}

fn getGlobalTypeByIdx(mod: *const Module, idx: u32) ?module.GlobalType {
    var cur: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .global) {
            if (cur == idx) return imp.desc.global;
            cur += 1;
        }
    }
    const local_idx = idx - cur;
    if (local_idx < mod.globals.len) return mod.globals[local_idx].type;
    return null;
}

fn validateConstExpr(
    allocator: std.mem.Allocator,
    mod: *const Module,
    expr: []const u8,
    expected: ValType,
    max_global_idx: usize,
) WasmError!void {
    return validateConstExprEx(allocator, mod, expr, expected, types.RefMeta.fromValType(expected), max_global_idx);
}

fn validateConstExprEx(
    allocator: std.mem.Allocator,
    mod: *const Module,
    expr: []const u8,
    expected: ValType,
    expected_meta: types.RefMeta,
    max_global_idx: usize,
) WasmError!void {
    const ConstItem = struct { vt: ValType, meta: types.RefMeta };
    if (expr.len == 0) return error.ValidationError;
    var stack = std.ArrayList(ConstItem).empty;
    defer stack.deinit(allocator);

    var dec = Decoder.init(expr);
    dec.module_types = mod.types;
    var saw_end = false;
    while (dec.pos < dec.data.len) {
        const op = try dec.readByte();
        switch (op) {
            0x0B => {
                saw_end = true;
                break;
            },
            0x41 => {
                _ = try dec.readVarInt(i32);
                stack.append(allocator, .{ .vt = .i32, .meta = .{} }) catch return error.OutOfMemory;
            },
            0x42 => {
                _ = try dec.readVarInt(i64);
                stack.append(allocator, .{ .vt = .i64, .meta = .{} }) catch return error.OutOfMemory;
            },
            0x43 => {
                _ = try dec.readBytes(4);
                stack.append(allocator, .{ .vt = .f32, .meta = .{} }) catch return error.OutOfMemory;
            },
            0x44 => {
                _ = try dec.readBytes(8);
                stack.append(allocator, .{ .vt = .f64, .meta = .{} }) catch return error.OutOfMemory;
            },
            0xD0 => {
                const ex = try dec.readHeapTypeEx(true);
                if (ex.meta.kind == .concrete and ex.meta.type_idx >= mod.types.len) return error.ValidationError;
                stack.append(allocator, .{ .vt = ex.rt.toValType(), .meta = ex.meta }) catch return error.OutOfMemory;
            },
            0xD2 => {
                const fidx = try dec.readVarUint(u32);
                const counts = countModuleIndices(mod);
                if (fidx >= counts.funcs) return error.ValidationError;
                const ft_idx = try getFuncTypeIdx(mod, fidx);
                stack.append(allocator, .{
                    .vt = .funcref,
                    .meta = .{ .nullable = false, .kind = .concrete, .type_idx = ft_idx },
                }) catch return error.OutOfMemory;
            },
            0x23 => { // global.get
                const gidx = try dec.readVarUint(u32);
                if (gidx >= max_global_idx) return error.ValidationError;
                const gt = getGlobalTypeByIdx(mod, gidx) orelse return error.ValidationError;
                if (gt.mutable) return error.ValidationError;
                stack.append(allocator, .{ .vt = gt.val_type, .meta = gt.ref_meta }) catch return error.OutOfMemory;
            },
            0x6A, 0x6B, 0x6C => { // i32.add/sub/mul
                if (stack.items.len < 2) return error.TypeMismatch;
                const b = stack.pop().?;
                const a = stack.pop().?;
                if (a.vt != .i32 or b.vt != .i32) return error.TypeMismatch;
                stack.append(allocator, .{ .vt = .i32, .meta = .{} }) catch return error.OutOfMemory;
            },
            0x7C, 0x7D, 0x7E => { // i64.add/sub/mul
                if (stack.items.len < 2) return error.TypeMismatch;
                const b = stack.pop().?;
                const a = stack.pop().?;
                if (a.vt != .i64 or b.vt != .i64) return error.TypeMismatch;
                stack.append(allocator, .{ .vt = .i64, .meta = .{} }) catch return error.OutOfMemory;
            },
            0xFD => {
                const sub = try dec.readVarUint(u32);
                if (sub == 12) { // v128.const
                    _ = try dec.readBytes(16);
                    stack.append(allocator, .{ .vt = .v128, .meta = .{} }) catch return error.OutOfMemory;
                } else return error.ValidationError;
            },
            0xFB => {
                const sub = try dec.readVarUint(u32);
                switch (sub) {
                    0x00, 0x01 => { // struct.new, struct.new_default
                        const type_idx = try dec.readVarUint(u32);
                        if (type_idx >= mod.types.len) return error.ValidationError;
                        const s = switch (mod.types[type_idx].def) {
                            .struct_type => |st| st,
                            else => return error.ValidationError,
                        };
                        if (sub == 0x00) {
                            var fi: usize = s.fields.len;
                            while (fi > 0) {
                                fi -= 1;
                                if (stack.items.len == 0) return error.TypeMismatch;
                                const actual = stack.pop().?;
                                const expected_ft: ValType = switch (s.fields[fi].storage) {
                                    .i8, .i16 => .i32,
                                    .val => |v| v,
                                };
                                const exp_meta = s.fields[fi].effectiveMeta();
                                if (!types.isValTypeSubtype(actual.vt, actual.meta, expected_ft, exp_meta, mod.types, mod.types)) return error.TypeMismatch;
                            }
                        }
                        stack.append(allocator, .{ .vt = .structref, .meta = .{ .nullable = false, .kind = .concrete, .type_idx = type_idx } }) catch return error.OutOfMemory;
                    },
                    0x06, 0x07, 0x08 => { // array.new, array.new_default, array.new_fixed
                        const type_idx = try dec.readVarUint(u32);
                        if (type_idx >= mod.types.len) return error.ValidationError;
                        const a = switch (mod.types[type_idx].def) {
                            .array => |ar| ar,
                            else => return error.ValidationError,
                        };
                        const elem_vt: ValType = switch (a.element.storage) {
                            .i8, .i16 => .i32,
                            .val => |v| v,
                        };
                        const elem_meta = a.element.effectiveMeta();
                        if (sub == 0x06) {
                            if (stack.items.len < 2) return error.TypeMismatch;
                            const len_vt = stack.pop().?;
                            const init_vt = stack.pop().?;
                            if (len_vt.vt != .i32 or !types.isValTypeSubtype(init_vt.vt, init_vt.meta, elem_vt, elem_meta, mod.types, mod.types)) return error.TypeMismatch;
                        } else if (sub == 0x07) {
                            if (stack.items.len < 1) return error.TypeMismatch;
                            if (stack.pop().?.vt != .i32) return error.TypeMismatch;
                        } else {
                            const n = try dec.readVarUint(u32);
                            var ai: usize = n;
                            while (ai > 0) {
                                ai -= 1;
                                if (stack.items.len == 0) return error.TypeMismatch;
                                const popped = stack.pop().?;
                                if (!types.isValTypeSubtype(popped.vt, popped.meta, elem_vt, elem_meta, mod.types, mod.types)) return error.TypeMismatch;
                            }
                        }
                        stack.append(allocator, .{ .vt = .arrayref, .meta = .{ .nullable = false, .kind = .concrete, .type_idx = type_idx } }) catch return error.OutOfMemory;
                    },
                    0x1A => { // any.convert_extern
                        if (stack.items.len < 1) return error.TypeMismatch;
                        const popped = stack.pop().?;
                        if (!types.isValTypeSubtype(popped.vt, popped.meta, .externref, types.RefMeta.fromValType(.externref), mod.types, mod.types)) return error.TypeMismatch;
                        const res_meta = types.RefMeta{ .nullable = types.RefMeta.resolve(popped.vt, popped.meta).nullable, .kind = .abs_any };
                        stack.append(allocator, .{ .vt = .anyref, .meta = res_meta }) catch return error.OutOfMemory;
                    },
                    0x1B => { // extern.convert_any
                        if (stack.items.len < 1) return error.TypeMismatch;
                        const popped = stack.pop().?;
                        if (!types.isValTypeSubtype(popped.vt, popped.meta, .anyref, types.RefMeta.fromValType(.anyref), mod.types, mod.types)) return error.TypeMismatch;
                        const res_meta = types.RefMeta{ .nullable = types.RefMeta.resolve(popped.vt, popped.meta).nullable, .kind = .abs_extern };
                        stack.append(allocator, .{ .vt = .externref, .meta = res_meta }) catch return error.OutOfMemory;
                    },
                    0x1C, 0x28 => { // ref.i31
                        if (stack.items.len < 1 or stack.pop().?.vt != .i32) return error.TypeMismatch;
                        stack.append(allocator, .{ .vt = .i31ref, .meta = .{ .nullable = false, .kind = .abs_i31 } }) catch return error.OutOfMemory;
                    },
                    else => return error.ValidationError,
                }
            },
            else => return error.ValidationError,
        }
    }
    if (!saw_end or dec.pos != dec.data.len) return error.ValidationError;
    if (stack.items.len != 1) return error.TypeMismatch;
    if (!types.isValTypeSubtype(stack.items[0].vt, stack.items[0].meta, expected, expected_meta, mod.types, mod.types)) return error.TypeMismatch;
}
