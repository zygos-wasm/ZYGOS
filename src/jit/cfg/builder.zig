const std = @import("std");
const types = @import("../../types.zig");
const module_pkg = @import("../../module.zig");
const decoder_pkg = @import("../../decoder.zig");
const ir = @import("../ir.zig");
const jit = @import("../../jit_impl.zig");
const blocks = @import("blocks.zig");
const loops = @import("loops.zig");
const refs = @import("refs.zig");

const FuncType = types.FuncType;
const Module = module_pkg.Module;
const FuncBody = module_pkg.FuncBody;
const Decoder = decoder_pkg.Decoder;

pub const IrOperand = ir.IrOperand;
pub const IrOpcode = ir.IrOpcode;
pub const IrInstr = ir.IrInstr;
pub const BasicBlock = ir.BasicBlock;
pub const TryBlockMetadata = ir.TryBlockMetadata;
pub const ControlFlowGraph = ir.ControlFlowGraph;
pub const ArrayList = ir.ArrayList;

fn containsPc(pcs: []const u32, pc: u32) bool {
    for (pcs) |p| {
        if (p == pc) return true;
    }
    return false;
}

fn localValType(func_type: FuncType, code: FuncBody, idx: u32) types.ValType {
    if (idx < func_type.params.len) return func_type.params[idx];
    var rem: u32 = idx - @as(u32, @intCast(func_type.params.len));
    for (code.locals) |loc| {
        if (rem < loc.count) return loc.type;
        rem -= loc.count;
    }
    return .i32;
}

fn globalValType(module: ?*const Module, idx: u32) types.ValType {
    const mod = module orelse return .i32;
    var imp_globals: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .global) {
            if (imp_globals == idx) return imp.desc.global.val_type;
            imp_globals += 1;
        }
    }
    if (idx >= imp_globals) {
        const local_idx = idx - imp_globals;
        if (local_idx < mod.globals.len) return mod.globals[local_idx].type.val_type;
    }
    return .i32;
}

pub fn buildCfg(
    allocator: std.mem.Allocator,
    func_type: FuncType,
    code: FuncBody,
    is_mem64: bool,
    module: ?*const Module,
    constant_time: bool,
) !ControlFlowGraph {
    return buildCfgWithOsr(allocator, func_type, code, is_mem64, module, constant_time, null);
}

pub fn buildCfgWithOsr(
    allocator: std.mem.Allocator,
    func_type: FuncType,
    code: FuncBody,
    is_mem64: bool,
    module: ?*const Module,
    constant_time: bool,
    capture_osr_pcs: ?[]const u32,
) !ControlFlowGraph {
    _ = constant_time;
    var cfg = ControlFlowGraph.init(allocator);
    cfg.is_mem64 = is_mem64;
    cfg.module = module;
    cfg.capture_osr = (capture_osr_pcs != null);
    errdefer cfg.deinit();

    const entry_id = try cfg.newBlock();
    cfg.entry_block = entry_id;
    var current_block = entry_id;

    // Calculate total local variables with overflow check
    var total_locals: u32 = @intCast(func_type.params.len);
    for (code.locals) |loc| {
        total_locals = try std.math.add(u32, total_locals, loc.count);
    }

    var vstack = ArrayList(u16).init(allocator);
    defer vstack.deinit();

    var control_stack = ArrayList(blocks.ControlEntry).init(allocator);
    defer {
        for (control_stack.items) |*ce| ce.deinit(allocator);
        control_stack.deinit();
    }

    var dec = Decoder.init(code.code);
    while (dec.pos < dec.data.len) {
        jit.current_dec_pc = @intCast(dec.pos);
        if (capture_osr_pcs) |pcs| {
            if (pcs.len == 0 or containsPc(pcs, jit.current_dec_pc)) {
                const cur_bb = cfg.getBlock(current_block);
                try blocks.recordOsrSnapshot(
                    &cfg,
                    jit.current_dec_pc,
                    current_block,
                    @intCast(cur_bb.instructions.items.len),
                    vstack.items,
                    control_stack.items,
                );
            }
        }
        const byte = try dec.readByte();
        switch (byte) {
            0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x18, 0x19 => {
                const ok = try blocks.emitControlOrCallOp(
                    &cfg,
                    &current_block,
                    &vstack,
                    &control_stack,
                    func_type,
                    &dec,
                    byte,
                );
                if (!ok) return error.UnexpectedEOF;
            },
            0xFB, 0xFC, 0xFD, 0xFE => {
                try loops.emitPrefixOp(&cfg, current_block, &vstack, &dec, byte, func_type, code);
            },
            0x1A => { // drop
                if (vstack.items.len > 0) {
                    _ = vstack.pop().?;
                }
            },
            0x1B, 0x1C => { // select / select t
                if (byte == 0x1C) {
                    const cnt = try dec.readVarUint(u32);
                    var si: u32 = 0;
                    while (si < cnt) : (si += 1) {
                        _ = try dec.readValType();
                    }
                }
                if (vstack.items.len >= 3) {
                    const cond = vstack.pop().?;
                    const val2 = vstack.pop().?;
                    const val1 = vstack.pop().?;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .select,
                        .dst = .{ .vreg = dst },
                        .src1 = .{ .vreg = val1 },
                        .src2 = .{ .vreg = val2 },
                        .extra = cond,
                    });
                    try cfg.setVregType(dst, cfg.getVregType(val1));
                    try vstack.append(dst);
                }
            },
            0x20 => { // local.get
                const idx = try dec.readVarUint(u32);
                const dst = try cfg.allocVreg();
                var bb = cfg.getBlock(current_block);
                try bb.addInstr(.{
                    .op = .load_local,
                    .dst = .{ .vreg = dst },
                    .src1 = .{ .local = idx },
                });
                try cfg.setVregType(dst, localValType(func_type, code, idx));
                try vstack.append(dst);
            },
            0x21 => { // local.set
                const idx = try dec.readVarUint(u32);
                if (vstack.items.len > 0) {
                    const val = vstack.pop().?;
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .store_local,
                        .dst = .{ .local = idx },
                        .src1 = .{ .vreg = val },
                    });
                }
            },
            0x22 => { // local.tee
                const idx = try dec.readVarUint(u32);
                if (vstack.items.len > 0) {
                    const val = vstack.items[vstack.items.len - 1];
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .store_local,
                        .dst = .{ .local = idx },
                        .src1 = .{ .vreg = val },
                    });
                }
            },
            0x23 => { // global.get
                const idx = try dec.readVarUint(u32);
                const dst = try cfg.allocVreg();
                var bb = cfg.getBlock(current_block);
                try bb.addInstr(.{
                    .op = .global_get,
                    .dst = .{ .vreg = dst },
                    .extra = idx,
                });
                try cfg.setVregType(dst, globalValType(module, idx));
                try vstack.append(dst);
            },
            0x24 => { // global.set
                const idx = try dec.readVarUint(u32);
                if (vstack.items.len > 0) {
                    const val = vstack.pop().?;
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .global_set,
                        .src1 = .{ .vreg = val },
                        .extra = idx,
                    });
                }
            },
            0x25 => { // table.get
                const table_idx = try dec.readVarUint(u32);
                if (vstack.items.len >= 1) {
                    const elem_idx = vstack.pop().?;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .table_get,
                        .dst = .{ .vreg = dst },
                        .src1 = .{ .vreg = elem_idx },
                        .extra = table_idx,
                    });
                    try cfg.setVregType(dst, .funcref);
                    try vstack.append(dst);
                }
            },
            0x26 => { // table.set
                const table_idx = try dec.readVarUint(u32);
                if (vstack.items.len >= 2) {
                    const val = vstack.pop().?;
                    const elem_idx = vstack.pop().?;
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .table_set,
                        .src1 = .{ .vreg = elem_idx },
                        .src2 = .{ .vreg = val },
                        .extra = table_idx,
                    });
                }
            },
            0x41 => { // i32.const
                const val = try dec.readVarInt(i32);
                const dst = try cfg.allocVreg();
                var bb = cfg.getBlock(current_block);
                try bb.addInstr(.{
                    .op = .const_i32,
                    .dst = .{ .vreg = dst },
                    .src1 = .{ .imm_i32 = val },
                });
                try vstack.append(dst);
            },
            0x42 => { // i64.const
                const val = try dec.readVarInt(i64);
                const dst = try cfg.allocVreg();
                var bb = cfg.getBlock(current_block);
                try bb.addInstr(.{
                    .op = .const_i64,
                    .dst = .{ .vreg = dst },
                    .src1 = .{ .imm_i64 = val },
                });
                try cfg.setVregType(dst, .i64);
                try vstack.append(dst);
            },
            0x43 => { // f32.const
                var f32_bytes: [4]u8 = undefined;
                for (&f32_bytes) |*b| {
                    b.* = try dec.readByte();
                }
                const val: f32 = @bitCast(std.mem.readInt(u32, &f32_bytes, .little));
                const dst = try cfg.allocVreg();
                var bb = cfg.getBlock(current_block);
                try bb.addInstr(.{
                    .op = .const_f32,
                    .dst = .{ .vreg = dst },
                    .src1 = .{ .imm_f32 = val },
                });
                try cfg.setVregType(dst, .f32);
                try vstack.append(dst);
            },
            0x44 => { // f64.const
                var f64_bytes: [8]u8 = undefined;
                for (&f64_bytes) |*b| {
                    b.* = try dec.readByte();
                }
                const val: f64 = @bitCast(std.mem.readInt(u64, &f64_bytes, .little));
                const dst = try cfg.allocVreg();
                var bb = cfg.getBlock(current_block);
                try bb.addInstr(.{
                    .op = .const_f64,
                    .dst = .{ .vreg = dst },
                    .src1 = .{ .imm_f64 = val },
                });
                try cfg.setVregType(dst, .f64);
                try vstack.append(dst);
            },
            0xD2 => { // ref.func
                const func_idx = try dec.readVarUint(u32);
                const dst = try cfg.allocVreg();
                var bb = cfg.getBlock(current_block);
                try bb.addInstr(.{
                    .op = .ref_func,
                    .dst = .{ .vreg = dst },
                    .extra = func_idx,
                });
                try cfg.setVregType(dst, .funcref);
                try vstack.append(dst);
            },
            0xD0 => { // ref.null
                try refs.emitRefNull(&cfg, current_block, &vstack, &dec);
            },
            0xD1 => { // ref.is_null
                try refs.emitRefIsNull(&cfg, current_block, &vstack, func_type, code);
            },
            0xD3 => { // ref.eq
                try refs.emitRefEq(&cfg, current_block, &vstack, func_type, code);
            },
            0xD4 => { // ref.as_non_null
                try refs.emitRefAsNonNull(&cfg, current_block, &vstack, func_type, code);
            },
            0xD5 => { // br_on_null
                try refs.emitBrOnNull(&cfg, &current_block, &vstack, &control_stack, func_type, code, &dec);
            },
            0xD6 => { // br_on_non_null
                try refs.emitBrOnNonNull(&cfg, &current_block, &vstack, &control_stack, func_type, code, &dec);
            },
            0x50 => { // i64.eqz
                if (vstack.items.len >= 1) {
                    const a = vstack.pop().?;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{ .op = .i64_eqz, .dst = .{ .vreg = dst }, .src1 = .{ .vreg = a } });
                    try cfg.setVregType(dst, .i32);
                    try vstack.append(dst);
                }
            },
            0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x5B, 0x5C, 0x5D, 0x5E, 0x5F, 0x60, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66 => {
                const op: IrOpcode = switch (byte) {
                    0x51 => .i64_eq,
                    0x52 => .i64_ne,
                    0x53 => .i64_lt_s,
                    0x54 => .i64_lt_u,
                    0x55 => .i64_gt_s,
                    0x56 => .i64_gt_u,
                    0x57 => .i64_le_s,
                    0x58 => .i64_le_u,
                    0x59 => .i64_ge_s,
                    0x5A => .i64_ge_u,
                    0x5B => .f32_eq,
                    0x5C => .f32_ne,
                    0x5D => .f32_lt,
                    0x5E => .f32_gt,
                    0x5F => .f32_le,
                    0x60 => .f32_ge,
                    0x61 => .f64_eq,
                    0x62 => .f64_ne,
                    0x63 => .f64_lt,
                    0x64 => .f64_gt,
                    0x65 => .f64_le,
                    0x66 => .f64_ge,
                    else => unreachable,
                };
                if (vstack.items.len >= 2) {
                    const rhs = vstack.pop().?;
                    const lhs = vstack.pop().?;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{ .op = op, .dst = .{ .vreg = dst }, .src1 = .{ .vreg = lhs }, .src2 = .{ .vreg = rhs } });
                    try cfg.setVregType(dst, .i32);
                    try vstack.append(dst);
                }
            },
            0x67, 0x68, 0x69, 0x6A, 0x6B, 0x6C, 0x6D, 0x6E, 0x6F, 0x70, 0x71, 0x72, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78 => {
                const op: IrOpcode = switch (byte) {
                    0x67 => .i32_clz,
                    0x68 => .i32_ctz,
                    0x69 => .i32_popcnt,
                    0x6A => .i32_add,
                    0x6B => .i32_sub,
                    0x6C => .i32_mul,
                    0x6D => .i32_div_s,
                    0x6E => .i32_div_u,
                    0x6F => .i32_rem_s,
                    0x70 => .i32_rem_u,
                    0x71 => .i32_and,
                    0x72 => .i32_or,
                    0x73 => .i32_xor,
                    0x74 => .i32_shl,
                    0x75 => .i32_shr_s,
                    0x76 => .i32_shr_u,
                    0x77 => .i32_rotl,
                    0x78 => .i32_rotr,
                    else => unreachable,
                };
                if (byte <= 0x69) {
                    if (vstack.items.len >= 1) {
                        const a = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{ .op = op, .dst = .{ .vreg = dst }, .src1 = .{ .vreg = a } });
                        try cfg.setVregType(dst, .i32);
                        try vstack.append(dst);
                    }
                } else if (vstack.items.len >= 2) {
                    const b = vstack.pop().?;
                    const a = vstack.pop().?;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{ .op = op, .dst = .{ .vreg = dst }, .src1 = .{ .vreg = a }, .src2 = .{ .vreg = b } });
                    try cfg.setVregType(dst, .i32);
                    try vstack.append(dst);
                }
            },
            0x79, 0x7A, 0x7B, 0x7C, 0x7D, 0x7E, 0x7F, 0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8A => {
                const op: IrOpcode = switch (byte) {
                    0x79 => .i64_clz,
                    0x7A => .i64_ctz,
                    0x7B => .i64_popcnt,
                    0x7C => .i64_add,
                    0x7D => .i64_sub,
                    0x7E => .i64_mul,
                    0x7F => .i64_div_s,
                    0x80 => .i64_div_u,
                    0x81 => .i64_rem_s,
                    0x82 => .i64_rem_u,
                    0x83 => .i64_and,
                    0x84 => .i64_or,
                    0x85 => .i64_xor,
                    0x86 => .i64_shl,
                    0x87 => .i64_shr_s,
                    0x88 => .i64_shr_u,
                    0x89 => .i64_rotl,
                    0x8A => .i64_rotr,
                    else => unreachable,
                };
                if (byte <= 0x7B) {
                    if (vstack.items.len >= 1) {
                        const a = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{ .op = op, .dst = .{ .vreg = dst }, .src1 = .{ .vreg = a } });
                        try cfg.setVregType(dst, .i64);
                        try vstack.append(dst);
                    }
                } else if (vstack.items.len >= 2) {
                    const b = vstack.pop().?;
                    const a = vstack.pop().?;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{ .op = op, .dst = .{ .vreg = dst }, .src1 = .{ .vreg = a }, .src2 = .{ .vreg = b } });
                    try cfg.setVregType(dst, .i64);
                    try vstack.append(dst);
                }
            },
            0x8B, 0x8C, 0x8D, 0x8E, 0x8F, 0x90, 0x91, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0x9B, 0x9C, 0x9D, 0x9E, 0x9F, 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6 => {
                const is64 = byte >= 0x99;
                const is_unary = (byte <= 0x91) or (byte >= 0x99 and byte <= 0x9F);
                const op: IrOpcode = switch (byte) {
                    0x8B => .f32_abs,
                    0x8C => .f32_neg,
                    0x8D => .f32_ceil,
                    0x8E => .f32_floor,
                    0x8F => .f32_trunc,
                    0x90 => .f32_nearest,
                    0x91 => .f32_sqrt,
                    0x92 => .f32_add,
                    0x93 => .f32_sub,
                    0x94 => .f32_mul,
                    0x95 => .f32_div,
                    0x96 => .f32_min,
                    0x97 => .f32_max,
                    0x98 => .f32_copysign,
                    0x99 => .f64_abs,
                    0x9A => .f64_neg,
                    0x9B => .f64_ceil,
                    0x9C => .f64_floor,
                    0x9D => .f64_trunc,
                    0x9E => .f64_nearest,
                    0x9F => .f64_sqrt,
                    0xA0 => .f64_add,
                    0xA1 => .f64_sub,
                    0xA2 => .f64_mul,
                    0xA3 => .f64_div,
                    0xA4 => .f64_min,
                    0xA5 => .f64_max,
                    0xA6 => .f64_copysign,
                    else => unreachable,
                };
                const res_ty: types.ValType = if (is64) .f64 else .f32;
                if (is_unary) {
                    if (vstack.items.len >= 1) {
                        const a = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{ .op = op, .dst = .{ .vreg = dst }, .src1 = .{ .vreg = a } });
                        try cfg.setVregType(dst, res_ty);
                        try vstack.append(dst);
                    }
                } else if (vstack.items.len >= 2) {
                    const b = vstack.pop().?;
                    const a = vstack.pop().?;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{ .op = op, .dst = .{ .vreg = dst }, .src1 = .{ .vreg = a }, .src2 = .{ .vreg = b } });
                    try cfg.setVregType(dst, res_ty);
                    try vstack.append(dst);
                }
            },
            0xA7, 0xA8, 0xAA, 0xAC, 0xAD, 0xB2, 0xB3, 0xB4, 0xB6, 0xB7, 0xB8, 0xB9, 0xBB, 0xBC, 0xBD, 0xBE, 0xBF => {
                const op: IrOpcode = switch (byte) {
                    0xA7 => .i32_wrap_i64,
                    0xA8 => .i32_trunc_f32_s,
                    0xAA => .i32_trunc_f64_s,
                    0xAC => .i64_extend_i32_s,
                    0xAD => .i64_extend_i32_u,
                    0xB2 => .f32_convert_i32_s,
                    0xB3 => .f32_convert_i32_u,
                    0xB4 => .f32_convert_i64_s,
                    0xB6 => .f32_demote_f64,
                    0xB7 => .f64_convert_i32_s,
                    0xB8 => .f64_convert_i32_u,
                    0xB9 => .f64_convert_i64_s,
                    0xBB => .f64_promote_f32,
                    0xBC => .i32_reinterpret_f32,
                    0xBD => .i64_reinterpret_f64,
                    0xBE => .f32_reinterpret_i32,
                    0xBF => .f64_reinterpret_i64,
                    else => unreachable,
                };
                const res_ty: types.ValType = switch (op) {
                    .i32_wrap_i64, .i32_trunc_f32_s, .i32_trunc_f64_s, .i32_reinterpret_f32 => .i32,
                    .i64_extend_i32_s, .i64_extend_i32_u, .i64_reinterpret_f64 => .i64,
                    .f32_convert_i32_s, .f32_convert_i32_u, .f32_convert_i64_s, .f32_demote_f64, .f32_reinterpret_i32 => .f32,
                    else => .f64,
                };
                if (vstack.items.len >= 1) {
                    const a = vstack.pop().?;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{ .op = op, .dst = .{ .vreg = dst }, .src1 = .{ .vreg = a } });
                    try cfg.setVregType(dst, res_ty);
                    try vstack.append(dst);
                }
            },
            0x45 => { // i32.eqz
                if (vstack.items.len >= 1) {
                    const a = vstack.pop().?;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .i32_eqz,
                        .dst = .{ .vreg = dst },
                        .src1 = .{ .vreg = a },
                    });
                    try vstack.append(dst);
                }
            },
            0x46, 0x47, 0x48, 0x49, 0x4A, 0x4B, 0x4C, 0x4D, 0x4E, 0x4F => {
                const op: IrOpcode = switch (byte) {
                    0x46 => .i32_eq,
                    0x47 => .i32_ne,
                    0x48 => .i32_lt_s,
                    0x49 => .i32_lt_u,
                    0x4A => .i32_gt_s,
                    0x4B => .i32_gt_u,
                    0x4C => .i32_le_s,
                    0x4D => .i32_le_u,
                    0x4E => .i32_ge_s,
                    0x4F => .i32_ge_u,
                    else => unreachable,
                };
                if (vstack.items.len >= 2) {
                    const rhs = vstack.pop().?;
                    const lhs = vstack.pop().?;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = op,
                        .dst = .{ .vreg = dst },
                        .src1 = .{ .vreg = lhs },
                        .src2 = .{ .vreg = rhs },
                    });
                    try vstack.append(dst);
                }
            },
            0x28, 0x29, 0x2A, 0x2B, 0x2C, 0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35 => {
                const raw_align = try dec.readVarUint(u32);
                const alignment = raw_align & ~@as(u32, 0x40);
                const mem_idx: u16 = if ((raw_align & 0x40) != 0) @truncate(try dec.readVarUint(u32)) else 0;
                const offset = try dec.readVarUint(u64);
                const op: IrOpcode = switch (byte) {
                    0x28 => .i32_load,
                    0x29 => .i64_load,
                    0x2A => .f32_load,
                    0x2B => .f64_load,
                    0x2C => .i32_load8_s,
                    0x2D => .i32_load8_u,
                    0x2E => .i32_load16_s,
                    0x2F => .i32_load16_u,
                    0x30 => .i64_load8_s,
                    0x31 => .i64_load8_u,
                    0x32 => .i64_load16_s,
                    0x33 => .i64_load16_u,
                    0x34 => .i64_load32_s,
                    0x35 => .i64_load32_u,
                    else => unreachable,
                };
                if (vstack.items.len >= 1) {
                    const base = vstack.pop().?;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = op,
                        .dst = .{ .vreg = dst },
                        .src1 = .{ .vreg = base },
                        .extra = offset,
                        .alignment = alignment,
                        .mem_idx = mem_idx,
                    });
                    const load_ty: types.ValType = switch (op) {
                        .i64_load, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u => .i64,
                        .f32_load => .f32,
                        .f64_load => .f64,
                        else => .i32,
                    };
                    try cfg.setVregType(dst, load_ty);
                    try vstack.append(dst);
                }
            },
            0x36, 0x37, 0x38, 0x39, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E => {
                const raw_align = try dec.readVarUint(u32);
                const alignment = raw_align & ~@as(u32, 0x40);
                const mem_idx: u16 = if ((raw_align & 0x40) != 0) @truncate(try dec.readVarUint(u32)) else 0;
                const offset = try dec.readVarUint(u64);
                const op: IrOpcode = switch (byte) {
                    0x36 => .i32_store,
                    0x37 => .i64_store,
                    0x38 => .f32_store,
                    0x39 => .f64_store,
                    0x3A => .i32_store8,
                    0x3B => .i32_store16,
                    0x3C => .i64_store8,
                    0x3D => .i64_store16,
                    0x3E => .i64_store32,
                    else => unreachable,
                };
                if (vstack.items.len >= 2) {
                    const val = vstack.pop().?;
                    const base = vstack.pop().?;
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = op,
                        .src1 = .{ .vreg = base },
                        .src2 = .{ .vreg = val },
                        .extra = offset,
                        .alignment = alignment,
                        .mem_idx = mem_idx,
                    });
                }
            },
            0x3F => { // memory.size
                const mem_idx_sz = try dec.readVarUint(u32);
                const dst = try cfg.allocVreg();
                var bb = cfg.getBlock(current_block);
                try bb.addInstr(.{
                    .op = .memory_size,
                    .dst = .{ .vreg = dst },
                    .extra = mem_idx_sz,
                });
                try vstack.append(dst);
            },
            0x40 => { // memory.grow
                const mem_idx_grow = try dec.readVarUint(u32);
                if (vstack.items.len >= 1) {
                    const pages = vstack.pop().?;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .memory_grow,
                        .dst = .{ .vreg = dst },
                        .src1 = .{ .vreg = pages },
                        .extra = mem_idx_grow,
                    });
                    try vstack.append(dst);
                }
            },
            0xC0, 0xC1, 0xC2, 0xC3, 0xC4 => {
                const op: IrOpcode = switch (byte) {
                    0xC0 => .i32_extend8_s,
                    0xC1 => .i32_extend16_s,
                    0xC2 => .i64_extend8_s,
                    0xC3 => .i64_extend16_s,
                    0xC4 => .i64_extend32_s,
                    else => unreachable,
                };
                if (vstack.items.len >= 1) {
                    const a = vstack.pop().?;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = op,
                        .dst = .{ .vreg = dst },
                        .src1 = .{ .vreg = a },
                    });
                    if (op == .i64_extend8_s or op == .i64_extend16_s or op == .i64_extend32_s) {
                        try cfg.setVregType(dst, .i64);
                    }
                    try vstack.append(dst);
                }
            },
            0xE0...0xE6 => {
                try loops.emitWasmFxOp(&cfg, current_block, &vstack, &dec, byte);
            },
            else => {
                return error.UnsupportedOpcode;
            },
        }
    }

    return cfg;
}
