const std = @import("std");
const jit = @import("../../jit_impl.zig");
const ArrayList = jit.ArrayList;
const IrInstr = jit.IrInstr;
const ControlFlowGraph = jit.ControlFlowGraph;

const scalar = @import("scalar.zig");
const rv_mem = @import("riscv64_mem.zig");
const rv_gc_eh = @import("riscv64_gc_eh.zig");
const MachInstr = scalar.MachInstr;
const ConvKind = @import("../arm64_conv_helpers.zig").ConvKind;

const RV_T0 = rv_mem.RV_T0;
const RV_T1 = rv_mem.RV_T1;
const RV_T2 = rv_mem.RV_T2;
const RV_FP = rv_mem.RV_FP;
const RV_A0 = rv_mem.RV_A0;
const resolveDstRiscV64 = rv_mem.resolveDstRiscV64;
const storeIfSpilled = rv_mem.storeIfSpilled;
const riscv64MaterializeOperand = rv_mem.riscv64MaterializeOperand;

pub fn selectInstructionsRiscV64(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    imported_funcs: u32,
    num_locals: u32,
    ic_index_offset: u32,
) !ArrayList(MachInstr) {
    var output = ArrayList(MachInstr).init(allocator);
    errdefer output.deinit();

    var temp_label_counter: u32 = 0x80000000;
    const use_custom_order = cfg.block_layout_order.items.len == cfg.blocks.items.len;
    const total_blocks = cfg.blocks.items.len;
    for (0..total_blocks) |order_idx| {
        const bb_idx: usize = if (use_custom_order) cfg.block_layout_order.items[order_idx] else order_idx;
        const bb = cfg.blocks.items[bb_idx];
        try output.append(.{ .kind = .label, .jump_target = @intCast(bb_idx) });

        if (bb_idx == 0 or bb.is_loop_header) {
            try output.append(.{ .kind = .epoch_check });
        }

        for (bb.instructions.items, 0..) |instr, instr_idx| {
            if (try rv_mem.selectMemoryRiscV64(instr, cfg, reg_map, num_locals, &temp_label_counter, &output)) {
                continue;
            }
            const has_unwind = (instr_idx + 1 < bb.instructions.items.len and bb.instructions.items[instr_idx + 1].op == .check_exception_unwind);
            if (try rv_gc_eh.selectGcEhOrCallRiscV64(instr, cfg, reg_map, imported_funcs, num_locals, ic_index_offset, has_unwind, &output)) {
                continue;
            }
            switch (instr.op) {
                .const_i32 => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    try output.append(.{ .kind = .mov_imm, .rd = dst, .imm = instr.src1.imm_i32, .op_size = 32 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .const_i64, .ref_null => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    try output.append(.{ .kind = .mov_imm64, .rd = dst, .imm = instr.src1.imm_i64, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .const_f32 => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const bits: u32 = @bitCast(instr.src1.imm_f32);
                    try output.append(.{ .kind = .mov_imm, .rd = dst, .imm = @as(i32, @bitCast(bits)), .op_size = 32 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .const_f64 => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const bits: u64 = @bitCast(instr.src1.imm_f64);
                    try output.append(.{ .kind = .mov_imm64, .rd = dst, .imm = @bitCast(bits), .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i32_clz, .i64_clz, .i32_ctz, .i64_ctz, .i32_popcnt, .i64_popcnt => {
                    const op_size: u8 = switch (instr.op) {
                        .i64_clz, .i64_ctz, .i64_popcnt => 64,
                        else => 32,
                    };
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const rn = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, op_size);
                    const kind: scalar.MachInstrKind = switch (instr.op) {
                        .i32_clz, .i64_clz => .clz_reg,
                        .i32_ctz, .i64_ctz => .ctz_reg,
                        .i32_popcnt, .i64_popcnt => .popcnt_reg,
                        else => unreachable,
                    };
                    try output.append(.{ .kind = kind, .rd = dst, .rn = rn, .op_size = op_size });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i32_rotl, .i64_rotl, .i32_rotr, .i64_rotr => {
                    const op_size: u8 = if (instr.op == .i64_rotl or instr.op == .i64_rotr) 64 else 32;
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const rn = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, op_size);
                    const rm = try riscv64MaterializeOperand(&output, instr.src2, reg_map, num_locals, RV_T1, op_size);
                    const kind: scalar.MachInstrKind = if (instr.op == .i32_rotl or instr.op == .i64_rotl) .rotl_reg else .rotr_reg;
                    try output.append(.{ .kind = kind, .rd = dst, .rn = rn, .rm = rm, .op_size = op_size });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i32_div_s, .i32_div_u, .i64_div_s, .i64_div_u, .i32_rem_s, .i32_rem_u, .i64_rem_s, .i64_rem_u => {
                    const is64 = switch (instr.op) {
                        .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u => true,
                        else => false,
                    };
                    const is_signed = switch (instr.op) {
                        .i32_div_s, .i64_div_s, .i32_rem_s, .i64_rem_s => true,
                        else => false,
                    };
                    const is_div = switch (instr.op) {
                        .i32_div_s, .i32_div_u, .i64_div_s, .i64_div_u => true,
                        else => false,
                    };
                    const op_size: u8 = if (is64) 64 else 32;
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const rn_raw = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T1, op_size);
                    const rm_raw = try riscv64MaterializeOperand(&output, instr.src2, reg_map, num_locals, RV_T2, op_size);
                    try output.append(.{ .kind = .mov_reg, .rd = RV_T1, .rn = rn_raw, .op_size = op_size });
                    try output.append(.{ .kind = .mov_reg, .rd = RV_T2, .rn = rm_raw, .op_size = op_size });

                    const div0_lbl = temp_label_counter;
                    temp_label_counter += 1;
                    const ovf_lbl = temp_label_counter;
                    temp_label_counter += 1;
                    const ok_lbl = temp_label_counter;
                    temp_label_counter += 1;
                    const done_lbl = temp_label_counter;
                    temp_label_counter += 1;

                    try output.append(.{ .kind = .cmp_imm, .rn = RV_T2, .imm = 0, .op_size = op_size });
                    try output.append(.{ .kind = .jcc, .imm = 0, .jump_target = div0_lbl });

                    if (is_signed and is_div) {
                        try output.append(.{ .kind = .mov_imm64, .rd = RV_T0, .imm = -1, .op_size = 64 });
                        try output.append(.{ .kind = .cmp_reg, .rn = RV_T2, .rm = RV_T0, .op_size = op_size });
                        try output.append(.{ .kind = .jcc, .imm = 1, .jump_target = ok_lbl });
                        const min_val: i64 = if (is64) std.math.minInt(i64) else std.math.minInt(i32);
                        try output.append(.{ .kind = .mov_imm64, .rd = RV_T0, .imm = min_val, .op_size = 64 });
                        try output.append(.{ .kind = .cmp_reg, .rn = RV_T1, .rm = RV_T0, .op_size = op_size });
                        try output.append(.{ .kind = .jcc, .imm = 0, .jump_target = ovf_lbl });
                    }

                    try output.append(.{ .kind = .label, .jump_target = ok_lbl });
                    if (is_div) {
                        try output.append(.{ .kind = if (is_signed) .div_s_reg else .div_u_reg, .rd = dst, .rn = RV_T1, .rm = RV_T2, .op_size = op_size });
                    } else {
                        try output.append(.{ .kind = if (is_signed) .div_s_reg else .div_u_reg, .rd = RV_T0, .rn = RV_T1, .rm = RV_T2, .op_size = op_size });
                        try output.append(.{ .kind = .msub_reg, .rd = dst, .rn = RV_T0, .rm = RV_T2, .imm = RV_T1, .op_size = op_size });
                    }
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                    try output.append(.{ .kind = .jmp, .jump_target = done_lbl });

                    try output.append(.{ .kind = .label, .jump_target = div0_lbl });
                    try output.append(.{ .kind = .div_zero_trap });
                    if (is_signed and is_div) {
                        try output.append(.{ .kind = .label, .jump_target = ovf_lbl });
                        try output.append(.{ .kind = .int_overflow_trap });
                    }
                    try output.append(.{ .kind = .label, .jump_target = done_lbl });
                },
                .f32_add, .f32_sub, .f32_mul, .f32_div, .f64_add, .f64_sub, .f64_mul, .f64_div => {
                    const is64 = switch (instr.op) {
                        .f64_add, .f64_sub, .f64_mul, .f64_div => true,
                        else => false,
                    };
                    const op_size: u8 = if (is64) 64 else 32;
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const rn = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, op_size);
                    const rm = try riscv64MaterializeOperand(&output, instr.src2, reg_map, num_locals, RV_T1, op_size);
                    const kind: scalar.MachInstrKind = switch (instr.op) {
                        .f32_add => .f32_add_gp,
                        .f32_sub => .f32_sub_gp,
                        .f32_mul => .f32_mul_gp,
                        .f32_div => .f32_div_gp,
                        .f64_add => .f64_add_gp,
                        .f64_sub => .f64_sub_gp,
                        .f64_mul => .f64_mul_gp,
                        .f64_div => .f64_div_gp,
                        else => unreachable,
                    };
                    try output.append(.{ .kind = kind, .rd = dst, .rn = rn, .rm = rm, .op_size = op_size });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .f32_abs, .f32_neg, .f32_sqrt, .f64_abs, .f64_neg, .f64_sqrt => {
                    const is64 = switch (instr.op) {
                        .f64_abs, .f64_neg, .f64_sqrt => true,
                        else => false,
                    };
                    const op_size: u8 = if (is64) 64 else 32;
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const rn = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, op_size);
                    const kind: scalar.MachInstrKind = switch (instr.op) {
                        .f32_abs, .f64_abs => .f_abs_gp,
                        .f32_neg, .f64_neg => .f_neg_gp,
                        .f32_sqrt, .f64_sqrt => .f_sqrt_gp,
                        else => unreachable,
                    };
                    try output.append(.{ .kind = kind, .rd = dst, .rn = rn, .op_size = op_size });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge, .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge => {
                    const is64 = switch (instr.op) {
                        .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge => true,
                        else => false,
                    };
                    const op_size: u8 = if (is64) 64 else 32;
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const rn = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, op_size);
                    const rm = try riscv64MaterializeOperand(&output, instr.src2, reg_map, num_locals, RV_T1, op_size);
                    const cond: i64 = switch (instr.op) {
                        .f32_eq, .f64_eq => 0,
                        .f32_ne, .f64_ne => 1,
                        .f32_lt, .f64_lt => 4,
                        .f32_le, .f64_le => 9,
                        .f32_gt, .f64_gt => 12,
                        .f32_ge, .f64_ge => 10,
                        else => unreachable,
                    };
                    try output.append(.{ .kind = .fcmp_gp, .rd = dst, .rn = rn, .rm = rm, .imm = cond, .op_size = op_size });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .load_local => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const local_idx = instr.src1.local;
                    try output.append(.{
                        .kind = .load_mem,
                        .rd = dst,
                        .rn = RV_FP,
                        .mem_offset = -@as(i32, @intCast((local_idx + 1) * 8)),
                        .op_size = 64,
                    });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .store_local => {
                    const local_idx = instr.dst.local;
                    const src = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, 64);
                    try output.append(.{
                        .kind = .store_mem,
                        .rd = src,
                        .rn = RV_FP,
                        .mem_offset = -@as(i32, @intCast((local_idx + 1) * 8)),
                        .op_size = 64,
                    });
                },
                .i32_add, .i64_add, .i32_sub, .i64_sub, .i32_mul, .i64_mul, .i32_and, .i64_and, .i32_or, .i64_or, .i32_xor, .i64_xor, .i32_shl, .i64_shl, .i32_shr_s, .i64_shr_s, .i32_shr_u, .i64_shr_u => {
                    const is64 = switch (instr.op) {
                        .i64_add, .i64_sub, .i64_mul, .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_s, .i64_shr_u => true,
                        else => false,
                    };
                    const op_size: u8 = if (is64) 64 else 32;
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const rn = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, op_size);
                    const rm = try riscv64MaterializeOperand(&output, instr.src2, reg_map, num_locals, RV_T1, op_size);
                    const kind: scalar.MachInstrKind = switch (instr.op) {
                        .i32_add, .i64_add => .add_reg,
                        .i32_sub, .i64_sub => .sub_reg,
                        .i32_mul, .i64_mul => .mul_reg,
                        .i32_and, .i64_and => .and_reg,
                        .i32_or, .i64_or => .or_reg,
                        .i32_xor, .i64_xor => .xor_reg,
                        .i32_shl, .i64_shl => .shl_reg,
                        .i32_shr_s, .i64_shr_s => .shr_s_reg,
                        .i32_shr_u, .i64_shr_u => .shr_u_reg,
                        else => unreachable,
                    };
                    try output.append(.{ .kind = kind, .rd = dst, .rn = rn, .rm = rm, .op_size = op_size });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i32_eqz, .i64_eqz => {
                    const op_size: u8 = if (instr.op == .i64_eqz) 64 else 32;
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const rn = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, op_size);
                    try output.append(.{ .kind = .cmp_imm, .rn = rn, .imm = 0, .op_size = op_size });
                    try output.append(.{ .kind = .sete, .rd = dst, .op_size = 32 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u, .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u => {
                    const is64 = switch (instr.op) {
                        .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u => true,
                        else => false,
                    };
                    const op_size: u8 = if (is64) 64 else 32;
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const rn = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, op_size);
                    const rm = try riscv64MaterializeOperand(&output, instr.src2, reg_map, num_locals, RV_T1, op_size);
                    try output.append(.{ .kind = .cmp_reg, .rn = rn, .rm = rm, .op_size = op_size });
                    const set_kind: scalar.MachInstrKind = switch (instr.op) {
                        .i32_eq, .i64_eq => .sete,
                        .i32_ne, .i64_ne => .setne,
                        .i32_lt_s, .i64_lt_s => .setl,
                        .i32_lt_u, .i64_lt_u => .setb,
                        .i32_gt_s, .i64_gt_s => .setg,
                        .i32_gt_u, .i64_gt_u => .seta,
                        .i32_le_s, .i64_le_s => .setle,
                        .i32_le_u, .i64_le_u => .setbe,
                        .i32_ge_s, .i64_ge_s => .setge,
                        .i32_ge_u, .i64_ge_u => .setae,
                        else => unreachable,
                    };
                    try output.append(.{ .kind = set_kind, .rd = dst, .op_size = 32 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .select => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const cond_vreg: u16 = @intCast(instr.extra & 0xFFFF);
                    const cond_reg = try riscv64MaterializeOperand(&output, .{ .vreg = cond_vreg }, reg_map, num_locals, RV_T0, 32);
                    const v1 = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T1, 64);
                    const v2 = try riscv64MaterializeOperand(&output, instr.src2, reg_map, num_locals, RV_T2, 64);
                    try output.append(.{ .kind = .cmp_imm, .rn = cond_reg, .imm = 0, .op_size = 32 });
                    try output.append(.{ .kind = .csel, .rd = dst, .rn = v1, .rm = v2, .imm = 1, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i32_wrap_i64, .i64_extend_i32_u, .i32_reinterpret_f32, .f32_reinterpret_i32 => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const rn = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, 32);
                    try output.append(.{ .kind = .conv_op, .rd = dst, .rn = rn, .imm = @backingInt(ConvKind.wrap_i64) });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i64_extend_i32_s => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const rn = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, 32);
                    try output.append(.{ .kind = .sxtw, .rd = dst, .rn = rn, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i64_reinterpret_f64, .f64_reinterpret_i64 => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const rn = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, 64);
                    if (dst != rn) try output.append(.{ .kind = .mov_reg, .rd = dst, .rn = rn, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .f32_convert_i32_s, .f32_convert_i32_u, .f64_convert_i32_s, .f64_convert_i32_u, .f32_convert_i64_s, .f64_convert_i64_s, .f64_promote_f32, .f32_demote_f64, .i32_trunc_f32_s, .i32_trunc_f64_s => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const src_sz: u8 = switch (instr.op) {
                        .f32_convert_i64_s, .f64_convert_i64_s, .f32_demote_f64, .i32_trunc_f64_s => 64,
                        else => 32,
                    };
                    const rn = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, src_sz);
                    const ck: ConvKind = switch (instr.op) {
                        .f32_convert_i32_s => .f32_from_i32_s,
                        .f32_convert_i32_u => .f32_from_i32_u,
                        .f64_convert_i32_s => .f64_from_i32_s,
                        .f64_convert_i32_u => .f64_from_i32_u,
                        .f32_convert_i64_s => .f32_from_i64_s,
                        .f64_convert_i64_s => .f64_from_i64_s,
                        .f64_promote_f32 => .f64_promote_f32,
                        .f32_demote_f64 => .f32_demote_f64,
                        .i32_trunc_f32_s => .i32_trunc_f32_s,
                        .i32_trunc_f64_s => .i32_trunc_f64_s,
                        else => unreachable,
                    };
                    try output.append(.{ .kind = .conv_op, .rd = dst, .rn = rn, .imm = @backingInt(ck) });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .call_indirect,
                .call,
                .return_call,
                .return_call_indirect,
                .call_ref,
                .return_call_ref,
                .throw_exception,
                .rethrow_exception,
                .load_exception_param,
                .store_exception_param,
                .try_begin,
                .try_end,
                .clear_exception,
                .check_exception_tag,
                .check_exception_unwind,
                .struct_new,
                .gc_struct_new,
                .struct_get,
                .gc_struct_get,
                .struct_set,
                .gc_struct_set,
                .array_new,
                .gc_array_new,
                .array_get,
                .gc_array_get,
                .array_set,
                .gc_array_set,
                .array_len,
                .ref_test,
                .ref_cast,
                => unreachable,
                .simd_v128_const => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                    try output.append(.{ .kind = .simd_v128_const_helper, .rd = dst, .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .simd_v128_load => {
                    if (instr.mem_idx >= 16) {
                        try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
                    } else {
                        const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                        const base = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T1, if (cfg.is_mem64) 64 else 32);
                        const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                        try output.append(.{ .kind = .simd_v128_load_helper, .rd = dst, .rn = base, .imm = @intCast(instr.extra), .mem_offset = ctx_slot, .op_size = @intCast(instr.mem_idx) });
                        try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                    }
                },
                .simd_i8x16_add, .simd_v128_and, .simd_v128_or, .simd_v128_xor => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const a = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T1, 64);
                    const b = try riscv64MaterializeOperand(&output, instr.src2, reg_map, num_locals, RV_T2, 64);
                    const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                    const kind: scalar.MachInstrKind = switch (instr.op) {
                        .simd_i8x16_add => .simd_i8x16_add_helper,
                        .simd_v128_and => .simd_v128_and_helper,
                        .simd_v128_or => .simd_v128_or_helper,
                        .simd_v128_xor => .simd_v128_xor_helper,
                        else => unreachable,
                    };
                    try output.append(.{ .kind = kind, .rd = dst, .rn = a, .rm = b, .mem_offset = ctx_slot });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .simd_v128_not => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const a = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T1, 64);
                    const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                    try output.append(.{ .kind = .simd_v128_not_helper, .rd = dst, .rn = a, .mem_offset = ctx_slot });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .unreachable_trap => try output.append(.{ .kind = .ud2 }),
                .jump => {
                    const target: u32 = if (instr.extra == 0 and instr.src1 == .imm_i32 and instr.src1.imm_i32 >= 0)
                        @intCast(instr.src1.imm_i32)
                    else
                        @intCast(instr.extra);
                    try output.append(.{ .kind = .jmp, .jump_target = target });
                },
                .branch_if => {
                    const rn = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, 32);
                    try output.append(.{ .kind = .cmp_imm, .rn = rn, .imm = 0, .op_size = 32 });
                    const jcc_cond: i64 = if (instr.invert_cond) 0 else 1;
                    try output.append(.{ .kind = .jcc, .imm = jcc_cond, .jump_target = @intCast(instr.extra) });
                },
                .mov => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const src = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, 64);
                    if (dst != src) try output.append(.{ .kind = .mov_reg, .rd = dst, .rn = src, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .nop => try output.append(.{ .kind = .nop }),
                .ret => {
                    if (instr.src1 != .none) {
                        const src = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_A0, 64);
                        if (src != RV_A0) try output.append(.{ .kind = .mov_reg, .rd = RV_A0, .rn = src, .op_size = 64 });
                    }
                    try output.append(.{ .kind = .jmp, .jump_target = 0xFFFFFFFE });
                },
                .atomic_fence => try output.append(.{ .kind = .dmb_ish }),
                .i32_extend8_s => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const src = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, 32);
                    try output.append(.{ .kind = .sxtb, .rd = dst, .rn = src, .op_size = 32 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i32_extend16_s => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const src = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, 32);
                    try output.append(.{ .kind = .sxth, .rd = dst, .rn = src, .op_size = 32 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i64_extend8_s => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const src = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, 64);
                    try output.append(.{ .kind = .sxtb, .rd = dst, .rn = src, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i64_extend16_s => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const src = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, 64);
                    try output.append(.{ .kind = .sxth, .rd = dst, .rn = src, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i64_extend32_s => {
                    const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                    const src = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T0, 64);
                    try output.append(.{ .kind = .sxtw, .rd = dst, .rn = src, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .other => {
                    const IrOtherTag = @import("mach.zig").IrOtherTag;
                    if (instr.alignment == IrOtherTag.simd_i8x16_shuffle) {
                        const dst = resolveDstRiscV64(instr.dst, reg_map, RV_T0);
                        const a = try riscv64MaterializeOperand(&output, instr.src1, reg_map, num_locals, RV_T1, 64);
                        const b = try riscv64MaterializeOperand(&output, instr.src2, reg_map, num_locals, RV_T2, 64);
                        const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                        try output.append(.{ .kind = .simd_i8x16_shuffle_helper, .rd = dst, .rn = a, .rm = b, .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
                        try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                    } else {
                        try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
                    }
                },
                else => try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) }),
            }
        }
        const next_idx: u32 = if (order_idx + 1 < total_blocks)
            (if (use_custom_order) cfg.block_layout_order.items[order_idx + 1] else @as(u32, @intCast(order_idx + 1)))
        else
            std.math.maxInt(u32);
        switch (bb.terminator) {
            .jump, .fallthrough => {
                if (bb.successors[0]) |target| {
                    if (target != next_idx) try output.append(.{ .kind = .jmp, .jump_target = target });
                }
            },
            .branch => {
                if (bb.successors[1]) |target_false| {
                    if (target_false != next_idx) try output.append(.{ .kind = .jmp, .jump_target = target_false });
                }
            },
            else => {},
        }
    }
    return output;
}
