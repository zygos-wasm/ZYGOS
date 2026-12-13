const std = @import("std");
const gl = @import("goldilocks.zig");
const types = @import("wasm_decoder_types.zig");

pub const Fp = gl.Fp;

pub const WASM_PAGE_SIZE = types.WASM_PAGE_SIZE;
pub const MAX_PAGE_COUNT = types.MAX_PAGE_COUNT;
pub const MAX_TABLE_SIZE = types.MAX_TABLE_SIZE;
pub const MAX_PARAMS_PER_FUNC = types.MAX_PARAMS_PER_FUNC;
pub const MAX_LOCALS_PER_FUNC = types.MAX_LOCALS_PER_FUNC;
pub const MAX_BLOCK_DEPTH = types.MAX_BLOCK_DEPTH;
pub const MAX_CALL_DEPTH = types.MAX_CALL_DEPTH;
pub const MAX_GLOBALS = types.MAX_GLOBALS;
pub const MAX_TYPES = types.MAX_TYPES;
pub const MAX_WASM_BYTES = types.MAX_WASM_BYTES;
pub const MIN_PREPROCESSED_LEN = types.MIN_PREPROCESSED_LEN;

pub const SPACE_STACK = types.SPACE_STACK;
pub const SPACE_LOCAL = types.SPACE_LOCAL;
pub const SPACE_GLOBAL = types.SPACE_GLOBAL;
pub const SPACE_RAM = types.SPACE_RAM;
pub const SPACE_CALL_STACK = types.SPACE_CALL_STACK;
pub const SPACE_BLOCK_STACK = types.SPACE_BLOCK_STACK;
pub const SPACE_TABLE = types.SPACE_TABLE;

pub const OpClass = types.OpClass;
pub const NUM_ROM_COLS = types.NUM_ROM_COLS;
pub const RomCol = types.RomCol;
pub const NUM_INIT_MEM_COLS = types.NUM_INIT_MEM_COLS;
pub const InitMemCol = types.InitMemCol;
pub const RomRow = types.RomRow;
pub const InitMemRow = types.InitMemRow;
pub const ValType = types.ValType;
pub const FuncType = types.FuncType;
pub const GlobalInit = types.GlobalInit;
pub const ExportInfo = types.ExportInfo;
pub const DecodedInstr = types.DecodedInstr;
pub const FuncInfo = types.FuncInfo;
pub const u64ToLimbs = types.u64ToLimbs;
pub const limbsToU64 = types.limbsToU64;
pub const encodeI32U64 = types.encodeI32U64;
pub const decodeI32U64 = types.decodeI32U64;
pub const OpClassification = types.OpClassification;
pub const classifyOpcode = types.classifyOpcode;

const ByteReader = struct {
    data: []const u8,
    pos: usize = 0,

    fn readByte(self: *ByteReader) !u8 {
        if (self.pos >= self.data.len) return error.UnexpectedEof;
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }

    fn readBytes(self: *ByteReader, len: usize) ![]const u8 {
        if (len > self.data.len - self.pos) return error.UnexpectedEof;
        const slice = self.data[self.pos .. self.pos + len];
        self.pos += len;
        return slice;
    }

    fn readUleb(self: *ByteReader) !u32 {
        var result: u32 = 0;
        var shift: u5 = 0;
        for (0..5) |count| {
            const b = try self.readByte();
            if (count == 4 and (b & 0xF0) != 0) return error.IntegerOverflow;
            result |= @as(u32, b & 0x7F) << shift;
            if ((b & 0x80) == 0) return result;
            shift +%= 7;
        }
        return error.IntegerOverflow;
    }

    fn readSleb(self: *ByteReader, comptime T: type) !T {
        const ShiftT = if (T == i32) u5 else u6;
        const max_bytes: usize = if (T == i32) 5 else 10;
        const bit_w: usize = @bitSizeOf(T);
        var result: T = 0;
        var shift: ShiftT = 0;
        for (0..max_bytes) |count| {
            const b = try self.readByte();
            result |= @as(T, b & 0x7F) << shift;
            if ((b & 0x80) == 0) {
                if (count < max_bytes - 1) {
                    const ext: ShiftT = @intCast(bit_w - 7 - shift);
                    return (result << ext) >> ext;
                }
                if (T == i32) {
                    const sb = (b & 0x08) != 0;
                    const up = b & 0x70;
                    if ((sb and up != 0x70) or (!sb and up != 0)) return error.IntegerOverflow;
                } else if (b != 0x00 and b != 0x7F) return error.IntegerOverflow;
                return result;
            }
            shift +%= 7;
        }
        return error.IntegerOverflow;
    }

    fn readBlockType(self: *ByteReader) !struct { arity: u8, is_64: bool } {
        return switch (try self.readByte()) {
            0x40 => .{ .arity = 0, .is_64 = false },
            0x7F => .{ .arity = 1, .is_64 = false },
            0x7E => .{ .arity = 1, .is_64 = true },
            else => error.UnsupportedBlockType,
        };
    }

    fn maxAlignFor(op: u8) u32 {
        return switch (op) {
            0x2C, 0x2D, 0x30, 0x31, 0x3A, 0x3C => 0,
            0x2E, 0x2F, 0x32, 0x33, 0x3B, 0x3D => 1,
            0x29, 0x37 => 3,
            else => 2,
        };
    }

    fn readName(self: *ByteReader) ![]const u8 {
        return try self.readBytes(try self.readUleb());
    }
};

pub const ParsedModule = struct {
    allocator: std.mem.Allocator,
    types: std.ArrayListUnmanaged(FuncType) = .empty,
    func_type_indices: std.ArrayListUnmanaged(u32) = .empty,
    funcs: std.ArrayListUnmanaged(FuncInfo) = .empty,
    globals: std.ArrayListUnmanaged(GlobalInit) = .empty,
    exports: std.ArrayListUnmanaged(ExportInfo) = .empty,
    ram_map: std.AutoHashMapUnmanaged(u32, u8) = .empty,
    table_elems: std.ArrayListUnmanaged(?u32) = .empty,
    instrs: std.ArrayListUnmanaged(DecodedInstr) = .empty,
    init_pages: u32 = 0,
    max_pages: u32 = MAX_PAGE_COUNT,
    has_memory: bool = false,
    has_table: bool = false,
    table_init_size: u32 = 0,
    table_max_size: u32 = MAX_TABLE_SIZE,
    start_func: ?u32 = null,
    data_count: ?u32 = null,
    data_seg_count: u32 = 0,

    fn sectionRank(sec_id: u8) !u8 {
        return switch (sec_id) {
            1...9 => sec_id,
            12 => 10,
            10 => 11,
            11 => 12,
            else => error.UnknownWasmSection,
        };
    }

    pub fn parse(allocator: std.mem.Allocator, wasm_bytes: []const u8) !ParsedModule {
        var mod = ParsedModule{ .allocator = allocator };
        errdefer mod.deinit();
        if (wasm_bytes.len < 8) return error.InvalidWasmMagic;
        if (wasm_bytes.len > MAX_WASM_BYTES) return error.ModuleTooLarge;
        if (!std.mem.eql(u8, wasm_bytes[0..4], "\x00asm")) return error.InvalidWasmMagic;
        if (!std.mem.eql(u8, wasm_bytes[4..8], "\x01\x00\x00\x00")) return error.InvalidWasmVersion;

        var r = ByteReader{ .data = wasm_bytes, .pos = 8 };
        var code_seen = false;
        var last_rank: u8 = 0;
        while (r.pos < r.data.len) {
            const sec_id = try r.readByte();
            if (sec_id != 0) {
                const rank = try sectionRank(sec_id);
                if (rank <= last_rank) return error.OutOfOrderWasmSection;
                last_rank = rank;
            }
            const payload = try r.readBytes(try r.readUleb());
            var sr = ByteReader{ .data = payload };
            switch (sec_id) {
                0 => {
                    const cname = try sr.readName();
                    if (!std.unicode.utf8ValidateSlice(cname)) return error.InvalidUtf8;
                },
                1 => try mod.parseTypeSection(&sr),
                2 => if ((try sr.readUleb()) > 0) return error.UnsupportedImports,
                3 => try mod.parseFuncSection(&sr),
                4 => try mod.parseTableSection(&sr),
                5 => try mod.parseMemorySection(&sr),
                6 => try mod.parseGlobalSection(&sr),
                7 => try mod.parseExportSection(&sr),
                8 => {
                    if (mod.start_func != null) return error.DuplicateStartSection;
                    mod.start_func = try sr.readUleb();
                },
                9 => try mod.parseElementSection(&sr),
                12 => mod.data_count = try sr.readUleb(),
                10 => {
                    code_seen = true;
                    try mod.parseCodeSection(&sr);
                },
                11 => try mod.parseDataSection(&sr),
                else => return error.UnknownWasmSection,
            }
            if (sec_id != 0 and sr.pos != sr.data.len) return error.TrailingSectionBytes;
        }
        if (mod.funcs.items.len != mod.func_type_indices.items.len) return error.CodeCountMismatch;
        if (mod.func_type_indices.items.len > 0 and !code_seen) return error.CodeCountMismatch;
        if (mod.data_count) |dc| if (dc != mod.data_seg_count) return error.DataCountMismatch;
        if (mod.start_func) |sf| {
            if (sf >= mod.funcs.items.len) return error.FunctionNotFound;
            const f = mod.funcs.items[sf];
            const ft = mod.types.items[f.type_idx];
            if (ft.params.len != 0 or ft.results.len != 0) return error.InvalidStartFunctionType;
        }
        for (mod.exports.items) |*exp| {
            if (exp.func_idx >= mod.funcs.items.len) return error.FunctionNotFound;
            const f = mod.funcs.items[exp.func_idx];
            const ft = mod.types.items[f.type_idx];
            const p64 = try mod.allocator.alloc(bool, ft.params.len);
            for (ft.params, 0..) |pt, pi| p64[pi] = pt == .i64;
            exp.entry_pc = f.entry_pc;
            exp.num_params = f.num_params;
            exp.num_declared_locals = f.num_declared_locals;
            exp.result_arity = f.result_arity;
            exp.param_is_64 = p64;
            exp.result_is_64 = ft.results.len > 0 and ft.results[0] == .i64;
        }
        try @import("wasm_validator.zig").validate(&mod);
        return mod;
    }

    pub fn deinit(self: *ParsedModule) void {
        for (self.types.items) |t| {
            self.allocator.free(t.params);
            self.allocator.free(t.results);
        }
        self.types.deinit(self.allocator);
        self.func_type_indices.deinit(self.allocator);
        for (self.funcs.items) |f| self.allocator.free(f.local_types);
        self.funcs.deinit(self.allocator);
        self.globals.deinit(self.allocator);
        for (self.exports.items) |e| {
            self.allocator.free(e.name);
            if (e.param_is_64.len > 0) self.allocator.free(e.param_is_64);
        }
        self.exports.deinit(self.allocator);
        self.ram_map.deinit(self.allocator);
        self.table_elems.deinit(self.allocator);
        for (self.instrs.items) |inst| {
            if (inst.raw_targets.len > 0) self.allocator.free(inst.raw_targets);
            if (inst.br_cases.len > 0) self.allocator.free(inst.br_cases);
        }
        self.instrs.deinit(self.allocator);
    }

    fn parseValType(b: u8) !ValType {
        return switch (b) {
            0x7F => .i32,
            0x7E => .i64,
            else => error.UnsupportedValType,
        };
    }

    fn parseTypeSection(self: *ParsedModule, r: *ByteReader) !void {
        const count = try r.readUleb();
        if (count > MAX_TYPES or count > MAX_TYPES - self.types.items.len) return error.TooManyFunctionTypes;
        for (0..count) |_| {
            if ((try r.readByte()) != 0x60) return error.InvalidTypeTag;
            const np = try r.readUleb();
            if (np > MAX_PARAMS_PER_FUNC) return error.TooManyCallArgs;
            const params = try self.allocator.alloc(ValType, np);
            errdefer self.allocator.free(params);
            for (params) |*p| p.* = try parseValType(try r.readByte());
            const nr = try r.readUleb();
            if (nr > 1) return error.UnsupportedMultiValue;
            const results = try self.allocator.alloc(ValType, nr);
            errdefer self.allocator.free(results);
            for (results) |*res| res.* = try parseValType(try r.readByte());
            try self.types.append(self.allocator, .{ .params = params, .results = results });
        }
    }

    fn parseFuncSection(self: *ParsedModule, r: *ByteReader) !void {
        for (0..try r.readUleb()) |_| {
            const type_idx = try r.readUleb();
            if (type_idx >= self.types.items.len) return error.TypeIndexOutOfBounds;
            try self.func_type_indices.append(self.allocator, type_idx);
        }
    }

    fn parseTableSection(self: *ParsedModule, r: *ByteReader) !void {
        const count = try r.readUleb();
        if (count > 1) return error.MultipleTablesUnsupported;
        if (count == 0) return;
        if ((try r.readByte()) != 0x70) return error.UnsupportedTableType;
        const flags = try r.readByte();
        if (flags > 1) return error.UnsupportedTableLimits;
        const init_s = try r.readUleb();
        const max_s = if ((flags & 0x01) != 0) try r.readUleb() else MAX_TABLE_SIZE;
        if (init_s > max_s or init_s > MAX_TABLE_SIZE) return error.TableLimitExceeded;
        self.has_table = true;
        self.table_init_size = init_s;
        self.table_max_size = @min(max_s, MAX_TABLE_SIZE);
        try self.table_elems.resize(self.allocator, init_s);
        @memset(self.table_elems.items, null);
    }

    fn parseMemorySection(self: *ParsedModule, r: *ByteReader) !void {
        const count = try r.readUleb();
        if (count > 1) return error.MultipleMemoriesUnsupported;
        if (count == 0) return;
        const flags = try r.readByte();
        if (flags > 1) return error.UnsupportedMemoryLimits;
        const init_p = try r.readUleb();
        const max_p = if ((flags & 0x01) != 0) try r.readUleb() else MAX_PAGE_COUNT;
        if (max_p > MAX_PAGE_COUNT or init_p > max_p or init_p > MAX_PAGE_COUNT) return error.MemoryLimitExceeded;
        self.has_memory = true;
        self.init_pages = init_p;
        self.max_pages = max_p;
    }

    fn parseInitConst(self: *const ParsedModule, r: *ByteReader, expected_type: ValType) !u64 {
        const Entry = struct { val: u64, vt: ValType };
        var stack: [16]Entry = undefined;
        var len: usize = 0;
        while (true) {
            const op = try r.readByte();
            switch (op) {
                0x0B => break,
                0x41, 0x42, 0x23 => {
                    if (len >= 16) return error.UnsupportedInitExpr;
                    stack[len] = switch (op) {
                        0x41 => .{ .val = encodeI32U64(try r.readSleb(i32)), .vt = .i32 },
                        0x42 => .{ .val = @bitCast(try r.readSleb(i64)), .vt = .i64 },
                        else => blk: {
                            const gidx = try r.readUleb();
                            if (gidx >= self.globals.items.len or self.globals.items[gidx].mutable) return error.UnsupportedInitExpr;
                            const g = self.globals.items[gidx];
                            break :blk .{ .val = g.init_val, .vt = g.val_type };
                        },
                    };
                    len += 1;
                },
                0x6A, 0x6B, 0x6C, 0x7C, 0x7D, 0x7E => {
                    if (len < 2) return error.UnsupportedInitExpr;
                    const vt: ValType = if (op <= 0x6C) .i32 else .i64;
                    const a = stack[len - 2];
                    const b = stack[len - 1];
                    if (a.vt != vt or b.vt != vt) return error.InitExprTypeMismatch;
                    const out: u64 = if (vt == .i32) blk: {
                        const x = decodeI32U64(a.val);
                        const y = decodeI32U64(b.val);
                        break :blk encodeI32U64(switch (op) {
                            0x6A => x +% y,
                            0x6B => x -% y,
                            else => x *% y,
                        });
                    } else switch (op) {
                        0x7C => a.val +% b.val,
                        0x7D => a.val -% b.val,
                        else => a.val *% b.val,
                    };
                    stack[len - 2] = .{ .val = out, .vt = vt };
                    len -= 1;
                },
                else => return error.UnsupportedInitExpr,
            }
        }
        if (len != 1) return error.UnsupportedInitExpr;
        if (stack[0].vt != expected_type) return error.InitExprTypeMismatch;
        return stack[0].val;
    }

    fn parseGlobalSection(self: *ParsedModule, r: *ByteReader) !void {
        const count = try r.readUleb();
        if (count > MAX_GLOBALS or count > MAX_GLOBALS - self.globals.items.len) return error.GlobalLimitExceeded;
        for (0..count) |_| {
            const vt = try parseValType(try r.readByte());
            const mut_b = try r.readByte();
            if (mut_b > 1) return error.InvalidMutability;
            try self.globals.append(self.allocator, .{ .val_type = vt, .mutable = mut_b == 1, .init_val = try self.parseInitConst(r, vt) });
        }
    }

    fn parseExportSection(self: *ParsedModule, r: *ByteReader) !void {
        var seen_names: std.StringHashMapUnmanaged(void) = .empty;
        defer seen_names.deinit(self.allocator);
        for (0..try r.readUleb()) |_| {
            const name = try r.readName();
            if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidUtf8;
            const gop = try seen_names.getOrPut(self.allocator, name);
            if (gop.found_existing) return error.DuplicateExport;
            const kind = try r.readByte();
            const idx = try r.readUleb();
            switch (kind) {
                0 => {
                    if (idx >= self.func_type_indices.items.len) return error.FunctionNotFound;
                    const owned = try self.allocator.dupe(u8, name);
                    errdefer self.allocator.free(owned);
                    try self.exports.append(self.allocator, .{ .name = owned, .func_idx = idx, .entry_pc = 0, .num_params = 0, .num_declared_locals = 0, .result_arity = 0, .param_is_64 = &.{}, .result_is_64 = false });
                },
                1 => if (!self.has_table or idx != 0) return error.TableNotDefined,
                2 => if (!self.has_memory or idx != 0) return error.MemoryNotDefined,
                3 => if (idx >= self.globals.items.len) return error.GlobalIndexOutOfBounds,
                else => return error.InvalidExportKind,
            }
        }
    }

    fn parseElemExpr(self: *const ParsedModule, r: *ByteReader) !?u32 {
        const res: ?u32 = switch (try r.readByte()) {
            0xD0 => blk: {
                if ((try r.readByte()) != 0x70) return error.UnsupportedTableType;
                break :blk null;
            },
            0xD2 => blk: {
                const fidx = try r.readUleb();
                if (fidx >= self.func_type_indices.items.len) return error.FunctionNotFound;
                break :blk fidx;
            },
            else => return error.UnsupportedElementExpr,
        };
        if ((try r.readByte()) != 0x0B) return error.UnsupportedElementExpr;
        return res;
    }

    fn readElemItems(self: *ParsedModule, r: *ByteReader, uses_expr: bool, active_base: ?usize) !void {
        const num_funcs = try r.readUleb();
        if (active_base) |base| {
            if (base > self.table_init_size or num_funcs > self.table_init_size - base) return error.ElementOutOfBounds;
        }
        for (0..num_funcs) |i| {
            const entry: ?u32 = if (uses_expr)
                try self.parseElemExpr(r)
            else blk: {
                const fidx = try r.readUleb();
                if (fidx >= self.func_type_indices.items.len) return error.FunctionNotFound;
                break :blk fidx;
            };
            if (active_base) |base| self.table_elems.items[base + i] = entry;
        }
    }

    fn parseElementSection(self: *ParsedModule, r: *ByteReader) !void {
        const count = try r.readUleb();
        for (0..count) |_| {
            const mode = try r.readUleb();
            if (mode > 7) return error.UnsupportedElementMode;
            const is_active = (mode & 1) == 0;
            const has_table_idx = mode == 2 or mode == 6;
            const uses_expr = mode >= 4;
            var active_base: ?usize = null;
            if (is_active) {
                if (!self.has_table) return error.TableNotDefined;
                if (has_table_idx and (try r.readUleb()) != 0) return error.MultipleTablesUnsupported;
                const offset = try self.parseInitConst(r, .i32);
                if (offset > self.table_init_size) return error.ElementOutOfBounds;
                active_base = @intCast(offset);
            }
            if (mode == 1 or mode == 2 or mode == 3) {
                if ((try r.readByte()) != 0x00) return error.UnsupportedElementKind;
            } else if (mode >= 5) {
                if ((try r.readByte()) != 0x70) return error.UnsupportedTableType;
            }
            try self.readElemItems(r, uses_expr, active_base);
        }
    }

    fn parseDataSection(self: *ParsedModule, r: *ByteReader) !void {
        const mem_bytes = @as(u64, self.init_pages) * WASM_PAGE_SIZE;
        const cnt = try r.readUleb();
        self.data_seg_count = cnt;
        for (0..cnt) |_| {
            const mode = try r.readUleb();
            if (mode > 2) return error.UnsupportedDataMode;
            if (mode == 2 and (try r.readUleb()) != 0) return error.MultipleMemoriesUnsupported;
            if (mode == 0 or mode == 2) {
                if (!self.has_memory) return error.MemoryNotDefined;
                const offset = try self.parseInitConst(r, .i32);
                const bytes = try r.readBytes(try r.readUleb());
                if (offset > mem_bytes or @as(u64, bytes.len) > mem_bytes - offset) return error.DataOutOfBounds;
                const base_off: u32 = @intCast(offset);
                for (bytes, 0..) |b, i| try self.ram_map.put(self.allocator, base_off + @as(u32, @intCast(i)), b);
            } else {
                _ = try r.readBytes(try r.readUleb());
            }
        }
    }

    fn parseCodeSection(self: *ParsedModule, r: *ByteReader) !void {
        const count = try r.readUleb();
        if (count != self.func_type_indices.items.len) return error.CodeCountMismatch;
        for (0..count) |f_idx| {
            var br = ByteReader{ .data = try r.readBytes(try r.readUleb()) };
            const type_idx = self.func_type_indices.items[f_idx];
            const ft = self.types.items[type_idx];
            var locals_list: std.ArrayListUnmanaged(ValType) = .empty;
            defer locals_list.deinit(self.allocator);
            for (ft.params) |p| try locals_list.append(self.allocator, p);

            var decl_total: u32 = 0;
            for (0..try br.readUleb()) |_| {
                const n = try br.readUleb();
                const vt = try parseValType(try br.readByte());
                if (n > MAX_LOCALS_PER_FUNC - locals_list.items.len) return error.TooManyLocals;
                decl_total += n;
                for (0..n) |_| try locals_list.append(self.allocator, vt);
            }

            const instr_start = self.instrs.items.len;
            const entry_pc: u32 = @intCast(instr_start + 1);
            try self.decodeFunctionInstrs(&br);
            if (br.pos != br.data.len) return error.TrailingCodeBytes;
            const instr_count = self.instrs.items.len - instr_start;
            if (instr_count == 0 or self.instrs.items[self.instrs.items.len - 1].opcode != 0x0B) return error.MissingFunctionEnd;

            const owned_locals = try self.allocator.dupe(ValType, locals_list.items);
            errdefer self.allocator.free(owned_locals);
            try self.funcs.append(self.allocator, .{
                .type_idx = type_idx,
                .num_params = @intCast(ft.params.len),
                .num_declared_locals = decl_total,
                .total_locals = @intCast(owned_locals.len),
                .result_arity = @intCast(ft.results.len),
                .entry_pc = entry_pc,
                .instr_start = instr_start,
                .instr_count = instr_count,
                .local_types = owned_locals,
            });
        }
    }

    fn decodeFunctionInstrs(self: *ParsedModule, r: *ByteReader) !void {
        var depth: i32 = 1;
        while (depth > 0) {
            const op = try r.readByte();
            var cls = try classifyOpcode(op);
            const pc: u32 = @intCast(self.instrs.items.len + 1);
            var imm_u64: u64 = 0;
            var arity: u8 = 0;
            var raw_targets: []u32 = &.{};
            errdefer if (raw_targets.len > 0) self.allocator.free(raw_targets);

            switch (op) {
                0x02, 0x03, 0x04 => {
                    const bt = try r.readBlockType();
                    arity = bt.arity;
                    cls.is_64 = bt.is_64;
                    if (depth >= MAX_BLOCK_DEPTH) return error.BlockDepthExceeded;
                    depth += 1;
                },
                0x05 => if (depth <= 1) return error.UnexpectedElse,
                0x0B => depth -= 1,
                0x0C, 0x0D => imm_u64 = try r.readUleb(),
                0x0E => {
                    const cnt = try r.readUleb();
                    if (cnt >= 65535) return error.BrTableTooLarge;
                    imm_u64 = cnt;
                    raw_targets = try self.allocator.alloc(u32, cnt + 1);
                    for (raw_targets) |*t| t.* = try r.readUleb();
                },
                0x10 => {
                    const fidx = try r.readUleb();
                    if (fidx >= self.func_type_indices.items.len) return error.FunctionNotFound;
                    imm_u64 = fidx;
                },
                0x11 => {
                    const type_idx = try r.readUleb();
                    if (type_idx >= self.types.items.len) return error.TypeIndexOutOfBounds;
                    if ((try r.readUleb()) != 0) return error.MultipleTablesUnsupported;
                    imm_u64 = type_idx;
                },
                0x1C => {
                    if ((try r.readUleb()) != 1) return error.UnsupportedMultiValue;
                    cls.is_64 = (try parseValType(try r.readByte())) == .i64;
                },
                0x20, 0x21, 0x22, 0x23, 0x24 => imm_u64 = try r.readUleb(),
                0x28, 0x29, 0x2C...0x35, 0x36, 0x37, 0x3A...0x3E => {
                    if ((try r.readUleb()) > ByteReader.maxAlignFor(op)) return error.InvalidAlignment;
                    imm_u64 = try r.readUleb();
                },
                0x3F, 0x40 => if ((try r.readByte()) != 0x00) return error.InvalidMemoryIndex,
                0x41 => imm_u64 = encodeI32U64(try r.readSleb(i32)),
                0x42 => imm_u64 = @bitCast(try r.readSleb(i64)),
                0xFC => {
                    const sub = try r.readUleb();
                    if (sub == 10) {
                        if ((try r.readByte()) != 0 or (try r.readByte()) != 0) return error.InvalidMemoryIndex;
                        cls.sub_op = 10;
                    } else if (sub == 11) {
                        if ((try r.readByte()) != 0) return error.InvalidMemoryIndex;
                        cls.sub_op = 11;
                    } else return error.UnsupportedOpcode;
                },
                else => {},
            }

            try self.instrs.append(self.allocator, .{
                .pc = pc,
                .opcode = op,
                .op_class = cls.op_class,
                .sub_op = cls.sub_op,
                .is_64 = cls.is_64,
                .is_signed = cls.is_signed,
                .imm_u64 = imm_u64,
                .fallthrough_pc = pc + 1,
                .arity = arity,
                .raw_targets = raw_targets,
            });
        }
    }
};

test {
    _ = @import("wasm_decoder_test.zig");
}
