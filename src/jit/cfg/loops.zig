const std = @import("std");
const decoder_pkg = @import("../../decoder.zig");
const types = @import("../../types.zig");
const ir = @import("../ir.zig");

const Decoder = decoder_pkg.Decoder;
const ControlFlowGraph = ir.ControlFlowGraph;
const ArrayList = ir.ArrayList;
const IrOtherTag = @import("../selector/mach.zig").IrOtherTag;
const module_pkg = @import("../../module.zig");
const refs = @import("refs.zig");

const FuncType = types.FuncType;
const FuncBody = module_pkg.FuncBody;

pub const emitWasmFxOp = @import("wasmfx.zig").emitWasmFxOp;

fn decodeCastHeapType(rt: i32) u64 {
    if (rt < 0 and rt >= -0x40) {
        // Abstract heap type: keep the byte and mark it, so the
        // target stays distinct from the concrete index of the
        // same numeric value downstream.
        return ir.cast_target_abstract_mark | @as(u64, @as(u32, @bitCast(rt)) & 0x7F);
    }
    return @as(u64, @as(u32, @bitCast(rt)));
}

fn storageToValType(st: types.StorageType) types.ValType {
    return switch (st) {
        .val => |vt| vt,
        .i8, .i16 => .i32,
    };
}

/// Emits multi-byte prefix opcodes (`0xFB` GC, `0xFC` Bulk Memory/Table, `0xFD` SIMD, `0xFE` Atomics).
pub fn emitPrefixOp(
    cfg: *ControlFlowGraph,
    current_block: u32,
    vstack: *ArrayList(u16),
    dec: *Decoder,
    byte: u8,
    func_type: FuncType,
    code: FuncBody,
) !void {
    switch (byte) {
        0xFB => { // WasmGC instructions
            const sub_op = try dec.readVarUint(u32);
            const mod = cfg.module orelse return error.UnsupportedOpcode;
            switch (sub_op) {
                0x00, 0x01 => { // struct.new, struct.new_default
                    const type_idx = try dec.readVarUint(u32);
                    if (type_idx >= mod.types.len or mod.types[type_idx].def != .struct_type) return error.UnsupportedOpcode;
                    const s_type = mod.types[type_idx].def.struct_type;
                    var src1: ir.IrOperand = .none;
                    var src2: ir.IrOperand = .none;
                    var align_meta: u32 = 0x80000000;
                    var arg_start: u32 = 0;
                    var arg_len: u16 = 0;
                    if (sub_op == 0x00) {
                        if (s_type.fields.len > 8 or vstack.items.len < s_type.fields.len) return error.UnsupportedOpcode;
                        align_meta = @intCast(s_type.fields.len);
                        var tmp_fields: [8]u16 = undefined;
                        var fi = s_type.fields.len;
                        while (fi > 0) {
                            fi -= 1;
                            tmp_fields[fi] = vstack.pop().?;
                        }
                        if (s_type.fields.len >= 1) src1 = .{ .vreg = tmp_fields[0] };
                        if (s_type.fields.len >= 2) src2 = .{ .vreg = tmp_fields[1] };
                        if (s_type.fields.len > 2) {
                            arg_start = try cfg.appendExtraArgs(tmp_fields[2..s_type.fields.len]);
                            arg_len = @intCast(s_type.fields.len - 2);
                        }
                    }
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .struct_new,
                        .dst = .{ .vreg = dst },
                        .src1 = src1,
                        .src2 = src2,
                        .extra = type_idx,
                        .alignment = align_meta,
                        .arg_start = arg_start,
                        .arg_len = arg_len,
                    });
                    try cfg.setVregType(dst, .structref);
                    try vstack.append(dst);
                },
                0x02, 0x03, 0x04 => { // struct.get, struct.get_s, struct.get_u
                    const type_idx = try dec.readVarUint(u32);
                    const field_idx = try dec.readVarUint(u32);
                    if (type_idx >= mod.types.len or mod.types[type_idx].def != .struct_type) return error.UnsupportedOpcode;
                    const s_type = mod.types[type_idx].def.struct_type;
                    if (field_idx >= s_type.fields.len or type_idx >= (1 << 30)) return error.UnsupportedOpcode;
                    if (vstack.items.len < 1) return error.UnsupportedOpcode;
                    const obj = vstack.pop().?;
                    const sign_mode: u32 = switch (sub_op) {
                        0x03 => 1,
                        0x04 => 2,
                        else => 0,
                    };
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .struct_get,
                        .dst = .{ .vreg = dst },
                        .src1 = .{ .vreg = obj },
                        .extra = field_idx,
                        .alignment = type_idx | (sign_mode << 30),
                    });
                    try cfg.setVregType(dst, storageToValType(s_type.fields[field_idx].storage));
                    try vstack.append(dst);
                },
                0x05 => { // struct.set
                    const type_idx = try dec.readVarUint(u32);
                    const field_idx = try dec.readVarUint(u32);
                    if (type_idx >= mod.types.len or mod.types[type_idx].def != .struct_type) return error.UnsupportedOpcode;
                    if (vstack.items.len < 2) return error.UnsupportedOpcode;
                    const val = vstack.pop().?;
                    const obj = vstack.pop().?;
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .struct_set,
                        .src1 = .{ .vreg = obj },
                        .src2 = .{ .vreg = val },
                        .extra = field_idx,
                        .alignment = type_idx,
                    });
                },
                0x06, 0x07 => { // array.new, array.new_default
                    const type_idx = try dec.readVarUint(u32);
                    if (type_idx >= mod.types.len or mod.types[type_idx].def != .array) return error.UnsupportedOpcode;
                    const needed: usize = if (sub_op == 0x06) 2 else 1;
                    if (vstack.items.len < needed) return error.UnsupportedOpcode;
                    const len_v = vstack.pop().?;
                    const init_op: ir.IrOperand = if (sub_op == 0x06) .{ .vreg = vstack.pop().? } else .none;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .array_new,
                        .dst = .{ .vreg = dst },
                        .src1 = init_op,
                        .src2 = .{ .vreg = len_v },
                        .extra = type_idx,
                        .alignment = if (sub_op == 0x07) 1 else 0,
                    });
                    try cfg.setVregType(dst, .arrayref);
                    try vstack.append(dst);
                },
                0x0B, 0x0C, 0x0D => { // array.get, array.get_s, array.get_u
                    const type_idx = try dec.readVarUint(u32);
                    if (type_idx >= mod.types.len or mod.types[type_idx].def != .array) return error.UnsupportedOpcode;
                    const a_type = mod.types[type_idx].def.array;
                    if (vstack.items.len < 2) return error.UnsupportedOpcode;
                    const idx_v = vstack.pop().?;
                    const obj_v = vstack.pop().?;
                    const sign_mode: u32 = switch (sub_op) {
                        0x0C => 1,
                        0x0D => 2,
                        else => 0,
                    };
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .array_get,
                        .dst = .{ .vreg = dst },
                        .src1 = .{ .vreg = obj_v },
                        .src2 = .{ .vreg = idx_v },
                        .extra = type_idx,
                        .alignment = sign_mode,
                    });
                    try cfg.setVregType(dst, storageToValType(a_type.element.storage));
                    try vstack.append(dst);
                },
                0x0E => { // array.set
                    const type_idx = try dec.readVarUint(u32);
                    if (type_idx >= mod.types.len or mod.types[type_idx].def != .array) return error.UnsupportedOpcode;
                    if (vstack.items.len < 3) return error.UnsupportedOpcode;
                    const val_v = vstack.pop().?;
                    const idx_v = vstack.pop().?;
                    const obj_v = vstack.pop().?;
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .array_set,
                        .src1 = .{ .vreg = obj_v },
                        .src2 = .{ .vreg = idx_v },
                        .extra = val_v,
                        .alignment = type_idx,
                    });
                },
                0x0F => { // array.len
                    if (vstack.items.len < 1) return error.UnsupportedOpcode;
                    const obj_v = vstack.pop().?;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .array_len,
                        .dst = .{ .vreg = dst },
                        .src1 = .{ .vreg = obj_v },
                    });
                    try cfg.setVregType(dst, .i32);
                    try vstack.append(dst);
                },
                0x14, 0x15 => { // ref.test, ref.test_null
                    const ht = decodeCastHeapType(try dec.readVarInt(i32));
                    if (vstack.items.len < 1) return error.UnsupportedOpcode;
                    const ref_v = vstack.pop().?;
                    const op_class = refs.castOperandClass(cfg, func_type, code, ref_v) orelse return error.UnsupportedOpcode;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .ref_test,
                        .dst = .{ .vreg = dst },
                        .src1 = .{ .vreg = ref_v },
                        .extra = ht | (op_class << ir.cast_operand_class_shift),
                        .alignment = if (sub_op == 0x15) 1 else 0,
                    });
                    try cfg.setVregType(dst, .i32);
                    try vstack.append(dst);
                },
                0x16, 0x17 => { // ref.cast, ref.cast_null
                    const ht = decodeCastHeapType(try dec.readVarInt(i32));
                    if (vstack.items.len < 1) return error.UnsupportedOpcode;
                    const ref_v = vstack.pop().?;
                    const op_class = refs.castOperandClass(cfg, func_type, code, ref_v) orelse return error.UnsupportedOpcode;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .ref_cast,
                        .dst = .{ .vreg = dst },
                        .src1 = .{ .vreg = ref_v },
                        .extra = ht | (op_class << ir.cast_operand_class_shift),
                        .alignment = if (sub_op == 0x17) 1 else 0,
                    });
                    try cfg.setVregType(dst, cfg.getVregType(ref_v));
                    try vstack.append(dst);
                },
                else => return error.UnsupportedOpcode,
            }
            return;
        },
        0xFC => { // Bulk Memory and Table instructions
            const sub_op = try dec.readVarUint(u32);
            switch (sub_op) {
                0...7 => { // i32/i64.trunc_sat_f32/f64_s/u
                    if (vstack.items.len >= 1) {
                        const src = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{
                            .op = .other,
                            .dst = .{ .vreg = dst },
                            .src1 = .{ .vreg = src },
                            .alignment = IrOtherTag.trunc_sat,
                            .extra = sub_op,
                        });
                        try cfg.setVregType(dst, if (sub_op >= 4) .i64 else .i32);
                        try vstack.append(dst);
                    }
                },
                10 => { // memory.copy
                    const dst_mem_idx = try dec.readVarUint(u32);
                    const src_mem_idx = try dec.readVarUint(u32);
                    if (dst_mem_idx != 0 or src_mem_idx != 0) return error.UnsupportedOpcode;
                    if (vstack.items.len >= 3) {
                        const len = vstack.pop().?;
                        const src_addr = vstack.pop().?;
                        const dst_addr = vstack.pop().?;
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{
                            .op = .memory_copy,
                            .src1 = .{ .vreg = dst_addr },
                            .src2 = .{ .vreg = src_addr },
                            .extra = len,
                        });
                    }
                },
                11 => { // memory.fill
                    const dst_mem_idx = try dec.readVarUint(u32);
                    if (dst_mem_idx != 0) return error.UnsupportedOpcode;
                    if (vstack.items.len >= 3) {
                        const len = vstack.pop().?;
                        const val = vstack.pop().?;
                        const dst_addr = vstack.pop().?;
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{
                            .op = .memory_fill,
                            .src1 = .{ .vreg = dst_addr },
                            .src2 = .{ .vreg = val },
                            .extra = len,
                        });
                    }
                },
                12 => { // table.init
                    _ = try dec.readVarUint(u32);
                    _ = try dec.readVarUint(u32);
                    return error.UnsupportedOpcode;
                },
                13 => { // elem.drop
                    _ = try dec.readVarUint(u32);
                    return error.UnsupportedOpcode;
                },
                14 => { // table.copy
                    _ = try dec.readVarUint(u32);
                    _ = try dec.readVarUint(u32);
                    return error.UnsupportedOpcode;
                },
                15 => { // table.grow
                    const table_idx = try dec.readVarUint(u32);
                    if (vstack.items.len >= 2) {
                        const n = vstack.pop().?;
                        const init_val = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{
                            .op = .table_set,
                            .dst = .{ .vreg = dst },
                            .src1 = .{ .vreg = init_val },
                            .src2 = .{ .vreg = n },
                            .extra = table_idx | (1 << 24),
                        });
                        try cfg.setVregType(dst, .i32);
                        try vstack.append(dst);
                    }
                },
                16 => { // table.size
                    const table_idx = try dec.readVarUint(u32);
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .table_get,
                        .dst = .{ .vreg = dst },
                        .extra = table_idx | (2 << 24),
                    });
                    try cfg.setVregType(dst, .i32);
                    try vstack.append(dst);
                },
                17 => { // table.fill
                    _ = try dec.readVarUint(u32);
                    return error.UnsupportedOpcode;
                },
                else => return error.UnsupportedOpcode,
            }
        },
        0xFD => { // SIMD instructions
            const sub_op = try dec.readVarUint(u32);
            switch (sub_op) {
                0x00 => { // v128.load
                    const raw_align = try dec.readVarUint(u32);
                    const mem_idx: u16 = if ((raw_align & 0x40) != 0) @truncate(try dec.readVarUint(u32)) else 0;
                    const offset = try dec.readVarUint(u64);
                    if (vstack.items.len >= 1) {
                        const base = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{
                            .op = .simd_v128_load,
                            .dst = .{ .vreg = dst },
                            .src1 = .{ .vreg = base },
                            .extra = offset,
                            .mem_idx = mem_idx,
                        });
                        try cfg.setVregType(dst, .v128);
                        try vstack.append(dst);
                    }
                },
                0x0C => { // v128.const
                    var bytes: [16]u8 = undefined;
                    for (&bytes) |*b| {
                        b.* = try dec.readByte();
                    }
                    const val = @as(u128, @bitCast(bytes));
                    const const_idx = @as(u32, @intCast(cfg.simd_consts.items.len));
                    try cfg.simd_consts.append(val);
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{
                        .op = .simd_v128_const,
                        .dst = .{ .vreg = dst },
                        .extra = const_idx,
                    });
                    try cfg.setVregType(dst, .v128);
                    try vstack.append(dst);
                },
                0x0D => { // i8x16.shuffle
                    var lanes: [16]u8 = undefined;
                    for (&lanes) |*b| b.* = try dec.readByte();
                    const const_idx = @as(u32, @intCast(cfg.simd_consts.items.len));
                    try cfg.simd_consts.append(@as(u128, @bitCast(lanes)));
                    if (vstack.items.len >= 2) {
                        const b = vstack.pop().?;
                        const a = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{
                            .op = .other,
                            .dst = .{ .vreg = dst },
                            .src1 = .{ .vreg = a },
                            .src2 = .{ .vreg = b },
                            .alignment = IrOtherTag.simd_i8x16_shuffle,
                            .extra = const_idx,
                        });
                        try cfg.setVregType(dst, .v128);
                        try vstack.append(dst);
                    }
                },
                0x6E => { // i8x16.add
                    if (vstack.items.len >= 2) {
                        const b = vstack.pop().?;
                        const a = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{
                            .op = .simd_i8x16_add,
                            .dst = .{ .vreg = dst },
                            .src1 = .{ .vreg = a },
                            .src2 = .{ .vreg = b },
                        });
                        try cfg.setVregType(dst, .v128);
                        try vstack.append(dst);
                    }
                },
                0x4D => { // v128.not
                    if (vstack.items.len >= 1) {
                        const a = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{
                            .op = .simd_v128_not,
                            .dst = .{ .vreg = dst },
                            .src1 = .{ .vreg = a },
                        });
                        try cfg.setVregType(dst, .v128);
                        try vstack.append(dst);
                    }
                },
                0x4E => { // v128.and
                    if (vstack.items.len >= 2) {
                        const b = vstack.pop().?;
                        const a = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{
                            .op = .simd_v128_and,
                            .dst = .{ .vreg = dst },
                            .src1 = .{ .vreg = a },
                            .src2 = .{ .vreg = b },
                        });
                        try cfg.setVregType(dst, .v128);
                        try vstack.append(dst);
                    }
                },
                0x50 => { // v128.or
                    if (vstack.items.len >= 2) {
                        const b = vstack.pop().?;
                        const a = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{
                            .op = .simd_v128_or,
                            .dst = .{ .vreg = dst },
                            .src1 = .{ .vreg = a },
                            .src2 = .{ .vreg = b },
                        });
                        try cfg.setVregType(dst, .v128);
                        try vstack.append(dst);
                    }
                },
                0x51 => { // v128.xor
                    if (vstack.items.len >= 2) {
                        const b = vstack.pop().?;
                        const a = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{
                            .op = .simd_v128_xor,
                            .dst = .{ .vreg = dst },
                            .src1 = .{ .vreg = a },
                            .src2 = .{ .vreg = b },
                        });
                        try cfg.setVregType(dst, .v128);
                        try vstack.append(dst);
                    }
                },
                0x8E, 0x91, 0xAE, 0xB1, 0xCE, 0xD1 => { // i16x8/i32x4/i64x2 add/sub
                    const tag: u32 = switch (sub_op) {
                        0x8E => IrOtherTag.simd_i16x8_add,
                        0x91 => IrOtherTag.simd_i16x8_sub,
                        0xAE => IrOtherTag.simd_i32x4_add,
                        0xB1 => IrOtherTag.simd_i32x4_sub,
                        0xCE => IrOtherTag.simd_i64x2_add,
                        0xD1 => IrOtherTag.simd_i64x2_sub,
                        else => unreachable,
                    };
                    if (vstack.items.len >= 2) {
                        const b = vstack.pop().?;
                        const a = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{
                            .op = .other,
                            .dst = .{ .vreg = dst },
                            .src1 = .{ .vreg = a },
                            .src2 = .{ .vreg = b },
                            .alignment = tag,
                        });
                        try cfg.setVregType(dst, .v128);
                        try vstack.append(dst);
                    }
                },
                0xBA => { // i32x4.dot_i16x8_s
                    if (vstack.items.len >= 2) {
                        const b = vstack.pop().?;
                        const a = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{
                            .op = .avx512_vpmaddwd,
                            .dst = .{ .vreg = dst },
                            .src1 = .{ .vreg = a },
                            .src2 = .{ .vreg = b },
                        });
                        try cfg.setVregType(dst, .v128);
                        try vstack.append(dst);
                    }
                },
                0x112, 0x113 => { // i32x4.relaxed_dot_i8x16_i7x16_s / _add_s
                    // The _add_s form has a third operand, the
                    // accumulator; it rides the extra-args range so
                    // each backend selector can resolve its register.
                    var acc_start: u32 = 0;
                    var acc_len: u16 = 0;
                    if (sub_op == 0x113 and vstack.items.len >= 3) {
                        const acc = vstack.pop().?;
                        acc_start = try cfg.appendExtraArgs(&.{acc});
                        acc_len = 1;
                    }
                    if (vstack.items.len >= 2) {
                        const b = vstack.pop().?;
                        const a = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{
                            .op = .other,
                            .dst = .{ .vreg = dst },
                            .src1 = .{ .vreg = a },
                            .src2 = .{ .vreg = b },
                            .alignment = if (sub_op == 0x112) IrOtherTag.simd_i32x4_dot_i8x16_s else IrOtherTag.simd_i32x4_dot_i8x16_u,
                            .arg_start = acc_start,
                            .arg_len = acc_len,
                        });
                        try cfg.setVregType(dst, .v128);
                        try vstack.append(dst);
                    }
                },
                else => return error.UnsupportedOpcode,
            }
        },
        0xFE => { // Atomics instructions
            const sub_op = try dec.readVarUint(u32);
            if (sub_op == 0x11) {
                return error.UnsupportedOpcode;
            }
            switch (sub_op) {
                0x00 => { // memory.atomic.notify
                    const align_val = try dec.readVarUint(u32);
                    const mem_idx: u32 = if ((align_val & 0x40) != 0) try dec.readVarUint(u32) else 0;
                    const offset = try dec.readVarUint(u64);
                    if (mem_idx != 0) return error.UnsupportedOpcode;
                    if (vstack.items.len >= 2) {
                        const count = vstack.pop().?;
                        const address = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{
                            .op = .atomic_notify,
                            .dst = .{ .vreg = dst },
                            .src1 = .{ .vreg = address },
                            .src2 = .{ .vreg = count },
                            .extra = offset,
                        });
                        try vstack.append(dst);
                    }
                },
                0x01 => { // memory.atomic.wait32
                    const align_val = try dec.readVarUint(u32);
                    const mem_idx: u32 = if ((align_val & 0x40) != 0) try dec.readVarUint(u32) else 0;
                    const offset = try dec.readVarUint(u64);
                    if (mem_idx != 0 or offset > std.math.maxInt(u32)) return error.UnsupportedOpcode;
                    if (vstack.items.len >= 3) {
                        const timeout = vstack.pop().?;
                        const expected = vstack.pop().?;
                        const address = vstack.pop().?;
                        const dst = try cfg.allocVreg();
                        var bb = cfg.getBlock(current_block);
                        try bb.addInstr(.{
                            .op = .atomic_wait32,
                            .dst = .{ .vreg = dst },
                            .src1 = .{ .vreg = address },
                            .src2 = .{ .vreg = expected },
                            .extra = timeout,
                            .alignment = @intCast(offset),
                        });
                        try vstack.append(dst);
                    }
                },
                0x03 => { // atomic.fence (reserved 0x00 immediate byte)
                    _ = try dec.readByte();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{ .op = .atomic_fence });
                },
                0x51 => { // thread.tls_base
                    const mod = cfg.module orelse return error.UnsupportedOpcode;
                    if (mod.memories.len == 0) return error.UnsupportedOpcode;
                    const dst = try cfg.allocVreg();
                    var bb = cfg.getBlock(current_block);
                    try bb.addInstr(.{ .op = .tls_base, .dst = .{ .vreg = dst } });
                    try cfg.setVregType(dst, if (mod.memories[0].limits.is_64) .i64 else .i32);
                    try vstack.append(dst);
                },
                else => return error.UnsupportedOpcode,
            }
        },
        else => unreachable,
    }
}
