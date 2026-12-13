const std = @import("std");
const gl = @import("goldilocks.zig");
const dec = @import("wasm_decoder.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Fp = dec.Fp;
pub const WASM_PAGE_SIZE = dec.WASM_PAGE_SIZE;
pub const MAX_PAGE_COUNT = dec.MAX_PAGE_COUNT;
pub const MAX_PARAMS_PER_FUNC = dec.MAX_PARAMS_PER_FUNC;
pub const MAX_LOCALS_PER_FUNC = dec.MAX_LOCALS_PER_FUNC;
pub const MAX_BLOCK_DEPTH = dec.MAX_BLOCK_DEPTH;
pub const MAX_CALL_DEPTH = dec.MAX_CALL_DEPTH;
pub const MIN_PREPROCESSED_LEN = dec.MIN_PREPROCESSED_LEN;

pub const SPACE_STACK = dec.SPACE_STACK;
pub const SPACE_LOCAL = dec.SPACE_LOCAL;
pub const SPACE_GLOBAL = dec.SPACE_GLOBAL;
pub const SPACE_RAM = dec.SPACE_RAM;
pub const SPACE_CALL_STACK = dec.SPACE_CALL_STACK;
pub const SPACE_BLOCK_STACK = dec.SPACE_BLOCK_STACK;
pub const SPACE_TABLE = dec.SPACE_TABLE;

pub const OpClass = dec.OpClass;
pub const NUM_ROM_COLS = dec.NUM_ROM_COLS;
pub const RomCol = dec.RomCol;
pub const NUM_INIT_MEM_COLS = dec.NUM_INIT_MEM_COLS;
pub const InitMemCol = dec.InitMemCol;
pub const RomRow = dec.RomRow;
pub const InitMemRow = dec.InitMemRow;
pub const ValType = dec.ValType;
pub const FuncType = dec.FuncType;
pub const GlobalInit = dec.GlobalInit;
pub const ExportInfo = dec.ExportInfo;
pub const DecodedInstr = dec.DecodedInstr;
pub const FuncInfo = dec.FuncInfo;
pub const u64ToLimbs = dec.u64ToLimbs;
pub const limbsToU64 = dec.limbsToU64;
pub const encodeI32U64 = dec.encodeI32U64;
pub const decodeI32U64 = dec.decodeI32U64;

pub const ProgramVk = struct {
    wasm_sha256: [32]u8,
    rom_root: gl.Hash,
    rom_domain_len: usize,
    init_mem_root: gl.Hash,
    init_mem_domain_len: usize,
    init_pages: u32,
    max_pages: u32,
    exports: []ExportInfo,
    vk_digest: [32]u8,

    pub fn findExport(self: *const ProgramVk, name: []const u8) ?ExportInfo {
        for (self.exports) |exp| {
            if (std.mem.eql(u8, exp.name, name)) return exp;
        }
        return null;
    }

    pub fn clone(self: *const ProgramVk, allocator: std.mem.Allocator) !ProgramVk {
        const exps = try allocator.alloc(ExportInfo, self.exports.len);
        var built: usize = 0;
        errdefer {
            for (exps[0..built]) |e| {
                allocator.free(e.name);
                if (e.param_is_64.len > 0) allocator.free(e.param_is_64);
            }
            allocator.free(exps);
        }
        for (self.exports, 0..) |e, i| {
            exps[i] = e;
            exps[i].name = try allocator.dupe(u8, e.name);
            errdefer allocator.free(exps[i].name);
            exps[i].param_is_64 = if (e.param_is_64.len > 0) try allocator.dupe(bool, e.param_is_64) else &.{};
            built += 1;
        }
        return .{
            .wasm_sha256 = self.wasm_sha256,
            .rom_root = self.rom_root,
            .rom_domain_len = self.rom_domain_len,
            .init_mem_root = self.init_mem_root,
            .init_mem_domain_len = self.init_mem_domain_len,
            .init_pages = self.init_pages,
            .max_pages = self.max_pages,
            .exports = exps,
            .vk_digest = self.vk_digest,
        };
    }

    pub fn deinit(self: *ProgramVk, allocator: std.mem.Allocator) void {
        for (self.exports) |e| {
            allocator.free(e.name);
            if (e.param_is_64.len > 0) allocator.free(e.param_is_64);
        }
        allocator.free(self.exports);
    }

    pub fn toBytes(self: *const ProgramVk, allocator: std.mem.Allocator) ![]u8 {
        var w = gl.WireWriter.init(allocator);
        errdefer w.deinit();
        try w.writeBytes("ZYGV");
        try w.writeU16(1);
        try w.writeHash(self.wasm_sha256);
        try w.writeHash(self.rom_root);
        try w.writeU64(self.rom_domain_len);
        try w.writeHash(self.init_mem_root);
        try w.writeU64(self.init_mem_domain_len);
        try w.writeU32(self.init_pages);
        try w.writeU32(self.max_pages);
        const exp_count = std.math.cast(u32, self.exports.len) orelse return error.InvalidWireFormat;
        try w.writeU32(exp_count);
        for (self.exports) |e| {
            const name_len = std.math.cast(u32, e.name.len) orelse return error.InvalidWireFormat;
            const param_len = std.math.cast(u32, e.param_is_64.len) orelse return error.InvalidWireFormat;
            try w.writeU32(name_len);
            try w.writeBytes(e.name);
            try w.writeU32(e.func_idx);
            try w.writeU32(e.entry_pc);
            try w.writeU32(e.num_params);
            try w.writeU32(e.num_declared_locals);
            try w.writeU8(e.result_arity);
            try w.writeU8(@intFromBool(e.result_is_64));
            try w.writeU32(param_len);
            for (e.param_is_64) |p64| try w.writeU8(@intFromBool(p64));
        }
        try w.writeHash(self.vk_digest);
        return w.toOwnedSlice();
    }

    pub fn fromBytes(allocator: std.mem.Allocator, data: []const u8) !ProgramVk {
        var r = gl.WireReader.init(data);
        const magic = try r.readBytes(4);
        if (!std.mem.eql(u8, magic, "ZYGV")) return error.InvalidWireFormat;
        if (try r.readU16() != 1) return error.InvalidWireFormat;

        const wasm_sha256 = try r.readHash();
        const rom_root = try r.readHash();
        const rom_dom_u64 = try r.readU64();
        const max_dom = @as(usize, 1) << @min(28, @bitSizeOf(usize) - 5);
        const rom_domain_len = std.math.cast(usize, rom_dom_u64) orelse return error.InvalidWireFormat;
        if (rom_domain_len < 8 or rom_domain_len > max_dom or !std.math.isPowerOfTwo(rom_domain_len)) return error.InvalidProgramVk;
        const init_mem_root = try r.readHash();
        const init_dom_u64 = try r.readU64();
        const init_mem_domain_len = std.math.cast(usize, init_dom_u64) orelse return error.InvalidWireFormat;
        if (init_mem_domain_len < 8 or init_mem_domain_len > max_dom or !std.math.isPowerOfTwo(init_mem_domain_len)) return error.InvalidProgramVk;
        const init_pages = try r.readU32();
        const max_pages = try r.readU32();
        if (init_pages > max_pages or max_pages > MAX_PAGE_COUNT) return error.InvalidProgramVk;

        const exp_count = try r.readCheckedLen(26);
        const exports = try allocator.alloc(ExportInfo, exp_count);
        var built: usize = 0;
        errdefer {
            for (exports[0..built]) |e| {
                allocator.free(e.name);
                if (e.param_is_64.len > 0) allocator.free(e.param_is_64);
            }
            allocator.free(exports);
        }

        var seen_names: std.StringHashMapUnmanaged(void) = .empty;
        defer seen_names.deinit(allocator);

        for (0..exp_count) |i| {
            const name_len = try r.readCheckedLen(1);
            const raw_name = try r.readBytes(name_len);
            if (!std.unicode.utf8ValidateSlice(raw_name)) return error.InvalidProgramVk;
            const gop = try seen_names.getOrPut(allocator, raw_name);
            if (gop.found_existing) return error.InvalidProgramVk;
            const name = try allocator.dupe(u8, raw_name);
            errdefer allocator.free(name);

            const func_idx = try r.readU32();
            const entry_pc = try r.readU32();
            const num_params = try r.readU32();
            const num_declared_locals = try r.readU32();
            const result_arity = try r.readU8();
            const res64_u8 = try r.readU8();
            if (res64_u8 > 1 or result_arity > 1 or entry_pc == 0 or (result_arity == 0 and res64_u8 != 0)) return error.InvalidProgramVk;
            if (num_params > MAX_PARAMS_PER_FUNC or num_declared_locals > MAX_LOCALS_PER_FUNC or num_params > MAX_LOCALS_PER_FUNC - num_declared_locals) {
                return error.InvalidProgramVk;
            }

            const param_len = try r.readCheckedLen(1);
            if (param_len != num_params) return error.InvalidWireFormat;
            const param_is_64: []bool = if (param_len > 0) try allocator.alloc(bool, param_len) else &.{};
            errdefer if (param_len > 0) allocator.free(param_is_64);
            for (0..param_len) |j| {
                const b = try r.readU8();
                if (b > 1) return error.InvalidWireFormat;
                param_is_64[j] = b == 1;
            }

            exports[i] = .{
                .name = name,
                .func_idx = func_idx,
                .entry_pc = entry_pc,
                .num_params = num_params,
                .num_declared_locals = num_declared_locals,
                .result_arity = result_arity,
                .param_is_64 = param_is_64,
                .result_is_64 = res64_u8 == 1,
            };
            built += 1;
        }

        const vk_digest = try r.readHash();
        try r.ensureEof();

        const vk = ProgramVk{
            .wasm_sha256 = wasm_sha256,
            .rom_root = rom_root,
            .rom_domain_len = rom_domain_len,
            .init_mem_root = init_mem_root,
            .init_mem_domain_len = init_mem_domain_len,
            .init_pages = init_pages,
            .max_pages = max_pages,
            .exports = exports,
            .vk_digest = vk_digest,
        };
        const expected_digest = computeVkDigest(&vk);
        if (!std.mem.eql(u8, &expected_digest, &vk.vk_digest)) return error.InvalidProgramVk;
        return vk;
    }
};

pub const PreparedProgram = struct {
    allocator: std.mem.Allocator,
    types: []FuncType,
    funcs: []FuncInfo,
    globals: []GlobalInit,
    table_elems: []?u32,
    init_ram_bytes: []u8,
    init_ram_addrs: []u32,
    instrs: []DecodedInstr,
    rom_rows: []RomRow,
    init_mem_rows: []InitMemRow,
    rom_cols: [NUM_ROM_COLS][]Fp,
    init_mem_cols: [NUM_INIT_MEM_COLS][]Fp,
    vk: ProgramVk,

    pub fn deinit(self: *PreparedProgram) void {
        for (self.types) |t| {
            self.allocator.free(t.params);
            self.allocator.free(t.results);
        }
        self.allocator.free(self.types);
        for (self.funcs) |f| self.allocator.free(f.local_types);
        self.allocator.free(self.funcs);
        self.allocator.free(self.globals);
        self.allocator.free(self.table_elems);
        self.allocator.free(self.init_ram_bytes);
        self.allocator.free(self.init_ram_addrs);
        for (self.instrs) |inst| {
            if (inst.raw_targets.len > 0) self.allocator.free(inst.raw_targets);
            if (inst.br_cases.len > 0) self.allocator.free(inst.br_cases);
        }
        self.allocator.free(self.instrs);
        self.allocator.free(self.rom_rows);
        self.allocator.free(self.init_mem_rows);
        for (self.rom_cols) |c| self.allocator.free(c);
        for (self.init_mem_cols) |c| self.allocator.free(c);
        self.vk.deinit(self.allocator);
    }

    pub fn compile(allocator: std.mem.Allocator, wasm_bytes: []const u8) !PreparedProgram {
        var mod = try dec.ParsedModule.parse(allocator, wasm_bytes);
        defer mod.deinit();
        var wasm_sha256: [32]u8 = undefined;
        Sha256.hash(wasm_bytes, &wasm_sha256, .{});
        try resolveControlFlow(&mod);
        return try finalizePrepared(&mod, wasm_sha256);
    }
};

const ControlFrame = struct {
    kind: enum { func, block, loop, @"if" },
    start_idx: usize,
    else_idx: ?usize,
    depth: u32,
    arity: u8,
};

fn resolveBranchTarget(
    instrs: []const DecodedInstr,
    func: FuncInfo,
    ctl_stack: []const ControlFrame,
    end_map: []const usize,
    label_idx: u32,
) !struct { target_pc: u32, target_depth: u32, arity: u8, read_depth: u32, is_func_exit: bool } {
    const curr_depth = ctl_stack[ctl_stack.len - 1].depth;
    if (label_idx > curr_depth) return error.InvalidBranchLabel;
    if (label_idx == curr_depth) {
        return .{ .target_pc = 0, .target_depth = 0, .arity = func.result_arity, .read_depth = 0, .is_func_exit = true };
    }
    const ctl = ctl_stack[ctl_stack.len - 1 - @as(usize, label_idx)];
    const start_inst = instrs[ctl.start_idx];
    if (ctl.kind == .loop) {
        return .{ .target_pc = start_inst.pc + 1, .target_depth = ctl.depth, .arity = 0, .read_depth = ctl.depth, .is_func_exit = false };
    }
    const end_pc = instrs[end_map[ctl.start_idx]].pc;
    return .{ .target_pc = end_pc + 1, .target_depth = ctl.depth - 1, .arity = ctl.arity, .read_depth = ctl.depth, .is_func_exit = false };
}

fn resolveControlFlow(mod: *dec.ParsedModule) !void {
    const n = mod.instrs.items.len;
    const end_map = try mod.allocator.alloc(usize, n);
    defer mod.allocator.free(end_map);
    const else_map = try mod.allocator.alloc(?usize, n);
    defer mod.allocator.free(else_map);
    @memset(end_map, 0);
    @memset(else_map, null);

    var ctl: std.ArrayListUnmanaged(ControlFrame) = .empty;
    defer ctl.deinit(mod.allocator);

    for (mod.funcs.items) |func| {
        ctl.clearRetainingCapacity();
        try ctl.append(mod.allocator, .{ .kind = .func, .start_idx = func.instr_start, .else_idx = null, .depth = 0, .arity = func.result_arity });
        const stop = func.instr_start + func.instr_count;
        for (func.instr_start..stop) |idx| {
            const inst = mod.instrs.items[idx];
            const d_curr = ctl.items[ctl.items.len - 1].depth;
            switch (inst.opcode) {
                0x02, 0x03, 0x04 => {
                    if (d_curr + 1 >= MAX_BLOCK_DEPTH) return error.BlockDepthExceeded;
                    try ctl.append(mod.allocator, .{
                        .kind = switch (inst.opcode) {
                            0x02 => .block,
                            0x03 => .loop,
                            else => .@"if",
                        },
                        .start_idx = idx,
                        .else_idx = null,
                        .depth = d_curr + 1,
                        .arity = inst.arity,
                    });
                },
                0x05 => {
                    if (ctl.items.len == 0 or ctl.items[ctl.items.len - 1].kind != .@"if") return error.UnexpectedElse;
                    if (ctl.items[ctl.items.len - 1].else_idx != null) return error.DuplicateElse;
                    ctl.items[ctl.items.len - 1].else_idx = idx;
                },
                0x0B => {
                    const top = ctl.pop() orelse return error.InvalidControlFlow;
                    if (top.kind != .func) {
                        end_map[top.start_idx] = idx;
                        else_map[top.start_idx] = top.else_idx;
                    }
                },
                else => {},
            }
        }

        ctl.clearRetainingCapacity();
        try ctl.append(mod.allocator, .{ .kind = .func, .start_idx = func.instr_start, .else_idx = null, .depth = 0, .arity = func.result_arity });
        for (func.instr_start..stop) |idx| {
            const inst = &mod.instrs.items[idx];
            const d_curr = ctl.items[ctl.items.len - 1].depth;
            inst.static_depth = d_curr;
            switch (inst.opcode) {
                0x02, 0x03 => {
                    inst.target_depth = d_curr + 1;
                    inst.target_pc = if (inst.opcode == 0x02) mod.instrs.items[end_map[idx]].pc + 1 else inst.pc + 1;
                    try ctl.append(mod.allocator, .{ .kind = if (inst.opcode == 0x02) .block else .loop, .start_idx = idx, .else_idx = null, .depth = d_curr + 1, .arity = inst.arity });
                },
                0x04 => {
                    const has_else = else_map[idx] != null;
                    inst.imm_u64 = if (has_else) 1 else 0;
                    inst.target_depth = if (has_else) d_curr + 1 else d_curr;
                    inst.target_pc = if (else_map[idx]) |eidx| mod.instrs.items[eidx].pc + 1 else mod.instrs.items[end_map[idx]].pc + 1;
                    try ctl.append(mod.allocator, .{ .kind = .@"if", .start_idx = idx, .else_idx = else_map[idx], .depth = d_curr + 1, .arity = inst.arity });
                },
                0x05 => {
                    const top = ctl.items[ctl.items.len - 1];
                    inst.target_pc = mod.instrs.items[end_map[top.start_idx]].pc + 1;
                    inst.target_depth = d_curr - 1;
                    inst.block_read_depth = d_curr;
                    inst.imm_u64 = (@as(u64, d_curr) << 16);
                    inst.arity = top.arity;
                },
                0x0B => {
                    const top = ctl.pop() orelse return error.InvalidControlFlow;
                    if (top.kind == .func) {
                        inst.is_func_exit = true;
                        inst.fallthrough_pc = 0;
                        inst.target_pc = 0;
                        inst.arity = func.result_arity;
                        inst.imm_u64 = 1;
                    } else {
                        inst.target_depth = d_curr - 1;
                        inst.arity = top.arity;
                        inst.block_read_depth = d_curr;
                        inst.imm_u64 = (@as(u64, d_curr) << 16);
                    }
                },
                0x0C, 0x0D => {
                    const t = try resolveBranchTarget(mod.instrs.items, func, ctl.items, end_map, @intCast(inst.imm_u64));
                    inst.target_pc = t.target_pc;
                    inst.target_depth = t.target_depth;
                    inst.arity = t.arity;
                    inst.block_read_depth = t.read_depth;
                    inst.imm_u64 = (@as(u64, t.read_depth) << 16) | (inst.imm_u64 & 0xFFFF);
                    inst.is_func_exit = t.is_func_exit;
                },
                0x0E => {
                    inst.br_cases = try mod.allocator.alloc(RomRow, inst.raw_targets.len);
                    const tbl_max: u64 = @as(u64, @intCast(inst.raw_targets.len - 1));
                    for (inst.raw_targets, 0..) |lbl, c_idx| {
                        const t = try resolveBranchTarget(mod.instrs.items, func, ctl.items, end_map, lbl);
                        var tmp = inst.*;
                        tmp.target_pc = t.target_pc;
                        tmp.target_depth = t.target_depth;
                        tmp.arity = t.arity;
                        tmp.block_read_depth = t.read_depth;
                        tmp.imm_u64 = (@as(u64, t.read_depth) << 16) | (tbl_max & 0xFFFF);
                        tmp.is_func_exit = t.is_func_exit;
                        inst.br_cases[c_idx] = buildRomRow(tmp, @intCast(c_idx));
                    }
                    const t0 = try resolveBranchTarget(mod.instrs.items, func, ctl.items, end_map, inst.raw_targets[0]);
                    inst.target_pc = t0.target_pc;
                    inst.target_depth = t0.target_depth;
                    inst.arity = t0.arity;
                    inst.block_read_depth = t0.read_depth;
                    inst.is_func_exit = t0.is_func_exit;
                },
                0x0F => {
                    inst.is_func_exit = true;
                    inst.target_pc = 0;
                    inst.arity = func.result_arity;
                },
                0x10 => {
                    const callee = mod.funcs.items[@intCast(inst.imm_u64)];
                    inst.target_pc = callee.entry_pc;
                    inst.callee_params = callee.num_params;
                    inst.callee_locals = callee.total_locals;
                    inst.arity = callee.result_arity;
                },
                0x11 => {
                    if (!mod.has_table) return error.TableNotDefined;
                    const type_idx: usize = @intCast(inst.imm_u64);
                    const expected_ft = mod.types.items[type_idx];
                    inst.callee_params = @intCast(expected_ft.params.len);
                    inst.arity = @intCast(expected_ft.results.len);
                    inst.imm_u64 = try canonicalSigId(mod.types.items, type_idx);
                    inst.target_pc = 0;
                    inst.callee_locals = 0;
                },
                0x20, 0x21, 0x22 => if (inst.imm_u64 >= func.total_locals) return error.LocalIndexOutOfBounds,
                0x23, 0x24 => {
                    if (inst.imm_u64 >= mod.globals.items.len) return error.GlobalIndexOutOfBounds;
                    if (inst.opcode == 0x24 and !mod.globals.items[@intCast(inst.imm_u64)].mutable) return error.ImmutableGlobal;
                },
                0x28, 0x29, 0x2C...0x35, 0x36, 0x37, 0x3A...0x40, 0xFC => if (!mod.has_memory) return error.MemoryNotDefined,
                else => {},
            }
        }
    }
}

fn funcTypesEqual(a: dec.FuncType, b: dec.FuncType) bool {
    return std.mem.eql(dec.ValType, a.params, b.params) and std.mem.eql(dec.ValType, a.results, b.results);
}

pub fn canonicalSigId(types: []const dec.FuncType, type_idx: usize) !u16 {
    const target = types[type_idx];
    for (types[0 .. type_idx + 1], 0..) |ft, idx| {
        if (funcTypesEqual(ft, target)) {
            if (idx >= 65535) return error.TooManyFunctionTypes;
            return @intCast(idx);
        }
    }
    unreachable;
}

fn buildRomRow(inst: DecodedInstr, case_idx: u32) RomRow {
    const limbs = u64ToLimbs(inst.imm_u64);
    var row: RomRow = undefined;
    row[RomCol.SEL] = if (inst.opcode == 0x00) Fp.ZERO else Fp.ONE;
    row[RomCol.PC] = Fp.init(inst.pc);
    row[RomCol.CASE_IDX] = Fp.init(case_idx);
    row[RomCol.OPCODE] = Fp.init(inst.opcode);
    row[RomCol.OP_CLASS] = Fp.init(@backingInt(inst.op_class));
    row[RomCol.SUB_OP] = Fp.init(inst.sub_op);
    row[RomCol.IS_64] = if (inst.is_64) Fp.ONE else Fp.ZERO;
    row[RomCol.IS_SIGNED] = if (inst.is_signed) Fp.ONE else Fp.ZERO;
    row[RomCol.IMM0] = limbs[0];
    row[RomCol.IMM1] = limbs[1];
    row[RomCol.IMM2] = limbs[2];
    row[RomCol.IMM3] = limbs[3];
    row[RomCol.FALLTHROUGH_PC] = Fp.init(inst.fallthrough_pc);
    row[RomCol.TARGET_PC] = Fp.init(inst.target_pc);
    row[RomCol.STATIC_DEPTH] = Fp.init(inst.static_depth);
    row[RomCol.TARGET_DEPTH] = Fp.init(inst.target_depth);
    row[RomCol.ARITY] = Fp.init(inst.arity);
    row[RomCol.CALLEE_PARAMS] = Fp.init(inst.callee_params);
    row[RomCol.CALLEE_LOCALS] = Fp.init(inst.callee_locals);
    row[RomCol.IS_FUNC_EXIT] = if (inst.is_func_exit) Fp.ONE else Fp.ZERO;
    return row;
}

fn commitTableRows(
    allocator: std.mem.Allocator,
    comptime n_cols: usize,
    raw_rows: []const [n_cols]Fp,
) !struct { rows: [][n_cols]Fp, cols: [n_cols][]Fp, root: gl.Hash, domain_len: usize } {
    const domain_len = @max(MIN_PREPROCESSED_LEN, std.math.ceilPowerOfTwo(usize, @max(raw_rows.len, 1)) catch return error.TooLarge);
    const rows = try allocator.alloc([n_cols]Fp, domain_len);
    errdefer allocator.free(rows);
    const empty_row: [n_cols]Fp = @splat(Fp.ZERO);
    @memset(rows, empty_row);
    @memcpy(rows[0..raw_rows.len], raw_rows);

    var cols: [n_cols][]Fp = undefined;
    var ldes: [n_cols][]Fp = undefined;
    var built_c: usize = 0;
    var built_l: usize = 0;
    errdefer {
        for (cols[0..built_c]) |c| allocator.free(c);
        for (ldes[0..built_l]) |l| allocator.free(l);
    }
    const shift = Fp.init(gl.GENERATOR);
    for (0..n_cols) |c_idx| {
        cols[c_idx] = try allocator.alloc(Fp, domain_len);
        built_c += 1;
        for (0..domain_len) |r_idx| cols[c_idx][r_idx] = rows[r_idx][c_idx];
        ldes[c_idx] = try gl.extendCosetLde(allocator, cols[c_idx], 16, shift);
        built_l += 1;
    }
    var tree = try gl.MerkleTree.buildPairedFromRowSlices(allocator, &ldes, domain_len * 16);
    defer tree.deinit(allocator);
    for (ldes) |l| allocator.free(l);
    built_l = 0;
    return .{ .rows = rows, .cols = cols, .root = tree.root(), .domain_len = domain_len };
}

pub fn computeVkDigest(vk: *const ProgramVk) [32]u8 {
    var h = Sha256.init(.{});
    h.update("ZYGOS_PROGRAM_VK_V1");
    h.update(&vk.wasm_sha256);
    h.update(&vk.rom_root);
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, vk.rom_domain_len, .little);
    h.update(&buf);
    h.update(&vk.init_mem_root);
    std.mem.writeInt(u64, &buf, vk.init_mem_domain_len, .little);
    h.update(&buf);
    std.mem.writeInt(u32, buf[0..4], vk.init_pages, .little);
    h.update(buf[0..4]);
    std.mem.writeInt(u32, buf[0..4], vk.max_pages, .little);
    h.update(buf[0..4]);
    std.mem.writeInt(u64, &buf, vk.exports.len, .little);
    h.update(&buf);
    for (vk.exports) |e| {
        std.mem.writeInt(u32, buf[0..4], @intCast(e.name.len), .little);
        h.update(buf[0..4]);
        h.update(e.name);
        std.mem.writeInt(u32, buf[0..4], e.func_idx, .little);
        h.update(buf[0..4]);
        std.mem.writeInt(u32, buf[0..4], e.entry_pc, .little);
        h.update(buf[0..4]);
        std.mem.writeInt(u32, buf[0..4], e.num_params, .little);
        h.update(buf[0..4]);
        std.mem.writeInt(u32, buf[0..4], e.num_declared_locals, .little);
        h.update(buf[0..4]);
        h.update(&[_]u8{ e.result_arity, @intFromBool(e.result_is_64) });
        for (e.param_is_64) |p64| h.update(&[_]u8{@intFromBool(p64)});
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

fn finalizePrepared(mod: *dec.ParsedModule, wasm_sha256: [32]u8) !PreparedProgram {
    const alloc = mod.allocator;
    var rom_list: std.ArrayListUnmanaged(RomRow) = .empty;
    defer rom_list.deinit(alloc);
    for (mod.instrs.items) |inst| {
        if (inst.opcode == 0x0E) {
            if (inst.br_cases.len > 0) {
                for (inst.br_cases) |row| try rom_list.append(alloc, row);
            } else {
                var row = buildRomRow(inst, 0);
                row[RomCol.SEL] = Fp.ZERO;
                try rom_list.append(alloc, row);
            }
        } else {
            try rom_list.append(alloc, buildRomRow(inst, 0));
        }
    }
    const rom_commit = try commitTableRows(alloc, NUM_ROM_COLS, rom_list.items);
    errdefer {
        alloc.free(rom_commit.rows);
        for (rom_commit.cols) |c| alloc.free(c);
    }

    if (mod.start_func) |sf| {
        const vm_mod = @import("wasm_trace_vm.zig");
        try vm_mod.TraceVm.applyStartFunc(
            alloc,
            mod.types.items,
            mod.funcs.items,
            mod.table_elems.items,
            mod.instrs.items,
            mod.globals.items,
            &mod.ram_map,
            &mod.init_pages,
            mod.max_pages,
            sf,
            vm_mod.TraceVm.MAX_START_STEPS,
        );
    }

    const n_ram = mod.ram_map.count();
    const ram_addrs = try alloc.alloc(u32, n_ram);
    errdefer alloc.free(ram_addrs);
    const ram_bytes = try alloc.alloc(u8, n_ram);
    errdefer alloc.free(ram_bytes);
    var it = mod.ram_map.iterator();
    var ri: usize = 0;
    while (it.next()) |e| : (ri += 1) ram_addrs[ri] = e.key_ptr.*;
    std.mem.sort(u32, ram_addrs, {}, std.sort.asc(u32));
    for (ram_addrs, 0..) |addr, idx| ram_bytes[idx] = mod.ram_map.get(addr).?;

    var mem_list: std.ArrayListUnmanaged(InitMemRow) = .empty;
    defer mem_list.deinit(alloc);
    for (mod.globals.items, 0..) |g, g_idx| {
        const limbs = u64ToLimbs(g.init_val);
        try mem_list.append(alloc, .{ Fp.ONE, Fp.init(SPACE_GLOBAL), Fp.init(g_idx), limbs[0], limbs[1], limbs[2], limbs[3] });
    }
    for (ram_addrs, ram_bytes) |addr, b| {
        try mem_list.append(alloc, .{ Fp.ONE, Fp.init(SPACE_RAM), Fp.init(addr), Fp.init(b), Fp.ZERO, Fp.ZERO, Fp.ZERO });
    }
    for (mod.table_elems.items, 0..) |maybe_fidx, elem_idx| {
        const fidx = maybe_fidx orelse continue;
        const callee = mod.funcs.items[fidx];
        const sig_id = try canonicalSigId(mod.types.items, callee.type_idx);
        const pc_lo: u16 = @truncate(callee.entry_pc);
        const pc_hi: u16 = @truncate(callee.entry_pc >> 16);
        try mem_list.append(alloc, .{
            Fp.ONE,
            Fp.init(SPACE_TABLE),
            Fp.init(elem_idx),
            Fp.init(pc_lo),
            Fp.init(pc_hi),
            Fp.init(callee.total_locals),
            Fp.init(@as(u64, sig_id) + 1),
        });
    }
    const mem_commit = try commitTableRows(alloc, NUM_INIT_MEM_COLS, mem_list.items);
    errdefer {
        alloc.free(mem_commit.rows);
        for (mem_commit.cols) |c| alloc.free(c);
    }

    var vk = ProgramVk{
        .wasm_sha256 = wasm_sha256,
        .rom_root = rom_commit.root,
        .rom_domain_len = rom_commit.domain_len,
        .init_mem_root = mem_commit.root,
        .init_mem_domain_len = mem_commit.domain_len,
        .init_pages = mod.init_pages,
        .max_pages = mod.max_pages,
        .exports = try mod.exports.toOwnedSlice(alloc),
        .vk_digest = @splat(0),
    };
    errdefer vk.deinit(alloc);
    vk.vk_digest = computeVkDigest(&vk);

    const out_types = try mod.types.toOwnedSlice(alloc);
    errdefer {
        for (out_types) |t| {
            alloc.free(t.params);
            alloc.free(t.results);
        }
        alloc.free(out_types);
    }
    const out_funcs = try mod.funcs.toOwnedSlice(alloc);
    errdefer {
        for (out_funcs) |f| alloc.free(f.local_types);
        alloc.free(out_funcs);
    }
    const out_globals = try mod.globals.toOwnedSlice(alloc);
    errdefer alloc.free(out_globals);
    const out_table_elems = try mod.table_elems.toOwnedSlice(alloc);
    errdefer alloc.free(out_table_elems);
    const out_instrs = try mod.instrs.toOwnedSlice(alloc);

    return .{
        .allocator = alloc,
        .types = out_types,
        .funcs = out_funcs,
        .globals = out_globals,
        .table_elems = out_table_elems,
        .init_ram_bytes = ram_bytes,
        .init_ram_addrs = ram_addrs,
        .instrs = out_instrs,
        .rom_rows = rom_commit.rows,
        .init_mem_rows = mem_commit.rows,
        .rom_cols = rom_commit.cols,
        .init_mem_cols = mem_commit.cols,
        .vk = vk,
    };
}

test {
    _ = @import("wasm_program_vk_test.zig");
}
