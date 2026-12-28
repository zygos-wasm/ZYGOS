const std = @import("std");
const jit = @import("../../jit_impl.zig");
const ArrayList = jit.ArrayList;
const IrInstr = jit.IrInstr;
const ControlFlowGraph = jit.ControlFlowGraph;

const scalar = @import("scalar.zig");
const mach = @import("mach.zig");
const la_mem = @import("loongarch64_mem.zig");
const la_calls = @import("loongarch64_calls.zig");
const MachInstr = scalar.MachInstr;
const ConvKind = @import("../arm64_conv_helpers.zig").ConvKind;

const LA_T0 = la_mem.LA_T0;
const LA_T1 = la_mem.LA_T1;
const LA_T2 = la_mem.LA_T2;
const LA_FP = la_mem.LA_FP;
const LA_A0 = la_mem.LA_A0;
const resolveDstLoongArch64 = la_mem.resolveDstLoongArch64;
const storeIfSpilled = la_mem.storeIfSpilled;
const loongArch64MaterializeOperand = la_mem.loongArch64MaterializeOperand;

/// LoongArch 64-bit Mach instruction selection: the scalar,
/// memory, call, helper and SIMD surface of the backend. Frame
/// access, integer and floating-point arithmetic, comparisons
/// and branches, loads and stores with the shared bounds-check
/// shape, direct and indirect calls, the global_get /
/// global_set / tls_base runtime helpers and the SIMD surface
/// the CFG builder lowers (v128 load and constant, the bitwise
/// operations, the lane-wise additions and subtractions and
/// the dot products) are selected; the atomic memory
/// operations, the GC/EH operations, tail calls and call_ref
/// are refused with error.UnsupportedLoongArchOp, which the
/// compile driver turns into a per-function interpreter
/// fallback. Nothing is silently dropped and nothing is
/// approximated: the two hand-rolled LoongArch pipelines
/// discarded unknown operations without a word, and the
/// production path must never inherit that behavior.
///
/// One scope boundary is enforced here, by name: spilled
/// allocations are refused with error.UnsupportedLoongArchSpill.
/// The production driver already refuses spills before
/// selection; this guard keeps the selector sound under every
/// entry point.
pub fn selectInstructionsLoongArch64(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    imported_funcs: u32,
    num_locals: u32,
    ic_index_offset: u32,
) !ArrayList(MachInstr) {
    for (reg_map) |phys| {
        if (phys >= la_mem.LA_SPILL_BASE) return error.UnsupportedLoongArchSpill;
    }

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
            if (try la_mem.selectMemoryLoongArch64(instr, cfg, reg_map, num_locals, &temp_label_counter, &output)) {
                continue;
            }
            const has_unwind = (instr_idx + 1 < bb.instructions.items.len and bb.instructions.items[instr_idx + 1].op == .check_exception_unwind);
            if (try la_calls.selectCallsLoongArch64(instr, cfg, reg_map, imported_funcs, num_locals, ic_index_offset, has_unwind, &output)) {
                continue;
            }
            switch (instr.op) {
                .const_i32 => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    try output.append(.{ .kind = .mov_imm, .rd = dst, .imm = instr.src1.imm_i32, .op_size = 32 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .const_i64, .ref_null => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    try output.append(.{ .kind = .mov_imm64, .rd = dst, .imm = instr.src1.imm_i64, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .const_f32 => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const bits: u32 = @bitCast(instr.src1.imm_f32);
                    try output.append(.{ .kind = .mov_imm, .rd = dst, .imm = @as(i32, @bitCast(bits)), .op_size = 32 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .const_f64 => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const bits: u64 = @bitCast(instr.src1.imm_f64);
                    try output.append(.{ .kind = .mov_imm64, .rd = dst, .imm = @bitCast(bits), .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i32_clz, .i64_clz, .i32_ctz, .i64_ctz, .i32_popcnt, .i64_popcnt => {
                    const op_size: u8 = switch (instr.op) {
                        .i64_clz, .i64_ctz, .i64_popcnt => 64,
                        else => 32,
                    };
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const rn = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, op_size);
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
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const rn = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, op_size);
                    var rm = try loongArch64MaterializeOperand(&output, instr.src2, reg_map, num_locals, LA_T1, op_size);
                    if (instr.op == .i32_rotl or instr.op == .i64_rotl) {
                        // LoongArch has no rotate-left: rotl by k is
                        // rotr by -k, and the hardware masks the
                        // count, so the negation is exact for both
                        // widths. The negated count is staged in
                        // LA_T1, the one register the sequence owns.
                        if (rm != LA_T1) try output.append(.{ .kind = .mov_reg, .rd = LA_T1, .rn = rm, .op_size = 64 });
                        try output.append(.{ .kind = .neg_reg, .rd = LA_T1, .rn = LA_T1, .op_size = op_size });
                        rm = LA_T1;
                    }
                    try output.append(.{ .kind = .rotr_reg, .rd = dst, .rn = rn, .rm = rm, .op_size = op_size });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i32_div_s, .i32_div_u, .i64_div_s, .i64_div_u, .i32_rem_s, .i32_rem_u, .i64_rem_s, .i64_rem_u => {
                    try selectDivRemLoongArch64(&output, instr, reg_map, num_locals, &temp_label_counter);
                },
                .f32_add, .f32_sub, .f32_mul, .f32_div, .f64_add, .f64_sub, .f64_mul, .f64_div => {
                    const is64 = switch (instr.op) {
                        .f64_add, .f64_sub, .f64_mul, .f64_div => true,
                        else => false,
                    };
                    const op_size: u8 = if (is64) 64 else 32;
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const rn = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, op_size);
                    const rm = try loongArch64MaterializeOperand(&output, instr.src2, reg_map, num_locals, LA_T1, op_size);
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
                .f32_min, .f32_max, .f32_copysign, .f64_min, .f64_max, .f64_copysign => {
                    const is64 = switch (instr.op) {
                        .f64_min, .f64_max, .f64_copysign => true,
                        else => false,
                    };
                    const op_size: u8 = if (is64) 64 else 32;
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const rn = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, op_size);
                    const rm = try loongArch64MaterializeOperand(&output, instr.src2, reg_map, num_locals, LA_T1, op_size);
                    const kind: scalar.MachInstrKind = switch (instr.op) {
                        .f32_min, .f64_min => .f_min_gp,
                        .f32_max, .f64_max => .f_max_gp,
                        .f32_copysign, .f64_copysign => .f_copysign_gp,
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
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const rn = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, op_size);
                    const kind: scalar.MachInstrKind = switch (instr.op) {
                        .f32_abs, .f64_abs => .f_abs_gp,
                        .f32_neg, .f64_neg => .f_neg_gp,
                        .f32_sqrt, .f64_sqrt => .f_sqrt_gp,
                        else => unreachable,
                    };
                    try output.append(.{ .kind = kind, .rd = dst, .rn = rn, .op_size = op_size });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .f32_ceil, .f32_floor, .f32_trunc, .f32_nearest, .f64_ceil, .f64_floor, .f64_trunc, .f64_nearest => {
                    const is64 = switch (instr.op) {
                        .f64_ceil, .f64_floor, .f64_trunc, .f64_nearest => true,
                        else => false,
                    };
                    const op_size: u8 = if (is64) 64 else 32;
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const rn = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, op_size);
                    // The immediate is the FCSR rounding-mode
                    // encoding the frint sequence installs:
                    // 0 nearest-even, 1 toward zero, 2 toward
                    // positive infinity, 3 toward negative
                    // infinity (measured on the bench probe).
                    const rm_mode: i64 = switch (instr.op) {
                        .f32_nearest, .f64_nearest => 0,
                        .f32_trunc, .f64_trunc => 1,
                        .f32_ceil, .f64_ceil => 2,
                        .f32_floor, .f64_floor => 3,
                        else => unreachable,
                    };
                    try output.append(.{ .kind = .f_round_gp, .rd = dst, .rn = rn, .imm = rm_mode, .op_size = op_size });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge, .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge => {
                    const is64 = switch (instr.op) {
                        .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge => true,
                        else => false,
                    };
                    const op_size: u8 = if (is64) 64 else 32;
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const rn = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, op_size);
                    const rm = try loongArch64MaterializeOperand(&output, instr.src2, reg_map, num_locals, LA_T1, op_size);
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
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const local_idx = instr.src1.local;
                    try output.append(.{
                        .kind = .load_mem,
                        .rd = dst,
                        .rn = LA_FP,
                        .mem_offset = -@as(i32, @intCast((local_idx + 1) * 8)),
                        .op_size = 64,
                    });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .store_local => {
                    const local_idx = instr.dst.local;
                    const src = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 64);
                    try output.append(.{
                        .kind = .store_mem,
                        .rd = src,
                        .rn = LA_FP,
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
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const rn = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, op_size);
                    const rm = try loongArch64MaterializeOperand(&output, instr.src2, reg_map, num_locals, LA_T1, op_size);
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
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const rn = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, op_size);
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
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const rn = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, op_size);
                    const rm = try loongArch64MaterializeOperand(&output, instr.src2, reg_map, num_locals, LA_T1, op_size);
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
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const cond_vreg: u16 = @intCast(instr.extra & 0xFFFF);
                    const cond_reg = try loongArch64MaterializeOperand(&output, .{ .vreg = cond_vreg }, reg_map, num_locals, LA_T0, 32);
                    const v1 = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T1, 64);
                    const v2 = try loongArch64MaterializeOperand(&output, instr.src2, reg_map, num_locals, LA_T2, 64);
                    try output.append(.{ .kind = .cmp_imm, .rn = cond_reg, .imm = 0, .op_size = 32 });
                    try output.append(.{ .kind = .csel, .rd = dst, .rn = v1, .rm = v2, .imm = 1, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i32_wrap_i64, .i64_extend_i32_u, .i32_reinterpret_f32, .f32_reinterpret_i32 => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const rn = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 32);
                    try output.append(.{ .kind = .conv_op, .rd = dst, .rn = rn, .imm = @backingInt(ConvKind.wrap_i64), .op_size = if (instr.op == .i64_extend_i32_u) @as(u8, 64) else 32 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i64_extend_i32_s => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const rn = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 32);
                    try output.append(.{ .kind = .sxtw, .rd = dst, .rn = rn, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i64_reinterpret_f64, .f64_reinterpret_i64 => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const rn = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 64);
                    if (dst != rn) try output.append(.{ .kind = .mov_reg, .rd = dst, .rn = rn, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .f32_convert_i32_s, .f32_convert_i32_u, .f64_convert_i32_s, .f64_convert_i32_u, .f32_convert_i64_s, .f64_convert_i64_s, .f64_promote_f32, .f32_demote_f64, .i32_trunc_f32_s, .i32_trunc_f64_s => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const src_sz: u8 = switch (instr.op) {
                        .f32_convert_i64_s, .f64_convert_i64_s, .f32_demote_f64, .i32_trunc_f64_s => 64,
                        else => 32,
                    };
                    const rn = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, src_sz);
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
                .simd_v128_const => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                    try output.append(.{ .kind = .simd_v128_const_helper, .rd = dst, .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .simd_v128_load => {
                    if (instr.mem_idx >= 16) return error.UnsupportedLoongArchOp;
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const base = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T1, if (cfg.is_mem64) 64 else 32);
                    const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                    try output.append(.{ .kind = .simd_v128_load_helper, .rd = dst, .rn = base, .imm = @intCast(instr.extra), .mem_offset = ctx_slot, .op_size = @intCast(instr.mem_idx) });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .simd_i8x16_add, .simd_v128_and, .simd_v128_or, .simd_v128_xor => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const a = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 64);
                    const b = try loongArch64MaterializeOperand(&output, instr.src2, reg_map, num_locals, LA_T1, 64);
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
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const a = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 64);
                    const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                    try output.append(.{ .kind = .simd_v128_not_helper, .rd = dst, .rn = a, .mem_offset = ctx_slot });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .other => {
                    // The lane-wise additions and subtractions,
                    // the shuffle and the relaxed dot products
                    // the builder tags onto .other select to the
                    // helper kinds the shared SIMD selector
                    // names; every other tag refuses by name
                    // below.
                    const kind: scalar.MachInstrKind = switch (instr.alignment) {
                        mach.IrOtherTag.simd_i8x16_shuffle => .simd_i8x16_shuffle_helper,
                        mach.IrOtherTag.simd_i32x4_dot_i8x16_s => .simd_i32x4_dot_i8x16_s_helper,
                        mach.IrOtherTag.simd_i32x4_dot_i8x16_u => .simd_i32x4_dot_i8x16_u_helper,
                        mach.IrOtherTag.simd_i16x8_add => .simd_i16x8_add_helper,
                        mach.IrOtherTag.simd_i16x8_sub => .simd_i16x8_sub_helper,
                        mach.IrOtherTag.simd_i32x4_add => .simd_i32x4_add_helper,
                        mach.IrOtherTag.simd_i32x4_sub => .simd_i32x4_sub_helper,
                        mach.IrOtherTag.simd_i64x2_add => .simd_i64x2_add_helper,
                        mach.IrOtherTag.simd_i64x2_sub => .simd_i64x2_sub_helper,
                        else => return error.UnsupportedLoongArchOp,
                    };
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const a = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 64);
                    const b = try loongArch64MaterializeOperand(&output, instr.src2, reg_map, num_locals, LA_T1, 64);
                    const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                    var mach_instr: scalar.MachInstr = .{ .kind = kind, .rd = dst, .rn = a, .rm = b, .imm = @intCast(instr.extra), .mem_offset = ctx_slot };
                    if (kind == .simd_i32x4_dot_i8x16_u_helper and instr.arg_len > 0) {
                        mach_instr.has_index = true;
                        mach_instr.op_size = try loongArch64MaterializeOperand(&output, .{ .vreg = cfg.extra_args.items[instr.arg_start] }, reg_map, num_locals, LA_T0, 64);
                    }
                    try output.append(mach_instr);
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .avx512_vpmaddwd => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const a = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 64);
                    const b = try loongArch64MaterializeOperand(&output, instr.src2, reg_map, num_locals, LA_T1, 64);
                    const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                    try output.append(.{ .kind = .simd_i32x4_dot_i16x8_s_helper, .rd = dst, .rn = a, .rm = b, .mem_offset = ctx_slot });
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
                    const rn = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 32);
                    try output.append(.{ .kind = .cmp_imm, .rn = rn, .imm = 0, .op_size = 32 });
                    const jcc_cond: i64 = if (instr.invert_cond) 0 else 1;
                    try output.append(.{ .kind = .jcc, .imm = jcc_cond, .jump_target = @intCast(instr.extra) });
                },
                .mov => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const src = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 64);
                    if (dst != src) try output.append(.{ .kind = .mov_reg, .rd = dst, .rn = src, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .nop => try output.append(.{ .kind = .nop }),
                .ret => {
                    if (instr.src1 != .none) {
                        const src = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_A0, 64);
                        if (src != LA_A0) try output.append(.{ .kind = .mov_reg, .rd = LA_A0, .rn = src, .op_size = 64 });
                    }
                    try output.append(.{ .kind = .jmp, .jump_target = 0xFFFFFFFE });
                },
                .atomic_fence => try output.append(.{ .kind = .dmb_ish }),
                .i32_extend8_s => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const src = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 32);
                    try output.append(.{ .kind = .sxtb, .rd = dst, .rn = src, .op_size = 32 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i32_extend16_s => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const src = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 32);
                    try output.append(.{ .kind = .sxth, .rd = dst, .rn = src, .op_size = 32 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i64_extend8_s => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const src = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 64);
                    try output.append(.{ .kind = .sxtb, .rd = dst, .rn = src, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i64_extend16_s => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const src = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 64);
                    try output.append(.{ .kind = .sxth, .rd = dst, .rn = src, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                .i64_extend32_s => {
                    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T0);
                    const src = try loongArch64MaterializeOperand(&output, instr.src1, reg_map, num_locals, LA_T0, 64);
                    try output.append(.{ .kind = .sxtw, .rd = dst, .rn = src, .op_size = 64 });
                    try storeIfSpilled(&output, instr.dst, reg_map, num_locals, dst);
                },
                // Everything below reaches this switch only when
                // the call layer did not handle it: tail calls,
                // call_ref, the exception-handling surface and the
                // GC operations have no LoongArch selection yet and
                // refuse by name, as do all remaining operations
                // (atomics, memory.grow and friends) through the
                // else branch.
                .return_call, .return_call_indirect, .call_ref, .return_call_ref, .throw_exception, .rethrow_exception, .load_exception_param, .store_exception_param, .try_begin, .try_end, .clear_exception, .check_exception_tag, .check_exception_unwind, .struct_new, .gc_struct_new, .struct_get, .gc_struct_get, .struct_set, .gc_struct_set, .array_new, .gc_array_new, .array_get, .gc_array_get, .array_set, .gc_array_set, .array_len, .ref_test, .ref_cast => return error.UnsupportedLoongArchOp,
                else => return error.UnsupportedLoongArchOp,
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

/// Checked division and remainder, mirroring the riscv64
/// selector's sequence: the dividend is staged in LA_T0 and the
/// divisor in LA_T1, a zero divisor traps, and a signed division
/// additionally traps on INT_MIN / -1 (the remainder form needs
/// no overflow check: INT_MIN % -1 is 0, which the
/// divide-and-multiply-subtract sequence below produces
/// naturally). The check constants stage in LA_T2, the
/// sequence-local scratch. The quotient of the remainder form
/// also lands in LA_T2, which is why the destination fallback
/// for the whole family is LA_T2: no live operand of the
/// sequence sits there when the result is written.
fn selectDivRemLoongArch64(
    output: *ArrayList(MachInstr),
    instr: IrInstr,
    reg_map: []const u8,
    num_locals: u32,
    temp_label_counter: *u32,
) !void {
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
    const dst = resolveDstLoongArch64(instr.dst, reg_map, LA_T2);
    const rn_raw = try loongArch64MaterializeOperand(output, instr.src1, reg_map, num_locals, LA_T0, op_size);
    const rm_raw = try loongArch64MaterializeOperand(output, instr.src2, reg_map, num_locals, LA_T1, op_size);
    try output.append(.{ .kind = .mov_reg, .rd = LA_T0, .rn = rn_raw, .op_size = op_size });
    try output.append(.{ .kind = .mov_reg, .rd = LA_T1, .rn = rm_raw, .op_size = op_size });

    const div0_lbl = temp_label_counter.*;
    temp_label_counter.* += 1;
    const ovf_lbl = temp_label_counter.*;
    temp_label_counter.* += 1;
    const ok_lbl = temp_label_counter.*;
    temp_label_counter.* += 1;
    const done_lbl = temp_label_counter.*;
    temp_label_counter.* += 1;

    try output.append(.{ .kind = .cmp_imm, .rn = LA_T1, .imm = 0, .op_size = op_size });
    try output.append(.{ .kind = .jcc, .imm = 0, .jump_target = div0_lbl });

    if (is_signed and is_div) {
        try output.append(.{ .kind = .mov_imm64, .rd = LA_T2, .imm = -1, .op_size = 64 });
        try output.append(.{ .kind = .cmp_reg, .rn = LA_T1, .rm = LA_T2, .op_size = op_size });
        try output.append(.{ .kind = .jcc, .imm = 1, .jump_target = ok_lbl });
        const min_val: i64 = if (is64) std.math.minInt(i64) else std.math.minInt(i32);
        try output.append(.{ .kind = .mov_imm64, .rd = LA_T2, .imm = min_val, .op_size = 64 });
        try output.append(.{ .kind = .cmp_reg, .rn = LA_T0, .rm = LA_T2, .op_size = op_size });
        try output.append(.{ .kind = .jcc, .imm = 0, .jump_target = ovf_lbl });
    }

    try output.append(.{ .kind = .label, .jump_target = ok_lbl });
    if (is_div) {
        try output.append(.{ .kind = if (is_signed) .div_s_reg else .div_u_reg, .rd = dst, .rn = LA_T0, .rm = LA_T1, .op_size = op_size });
    } else {
        try output.append(.{ .kind = if (is_signed) .div_s_reg else .div_u_reg, .rd = LA_T2, .rn = LA_T0, .rm = LA_T1, .op_size = op_size });
        try output.append(.{ .kind = .msub_reg, .rd = dst, .rn = LA_T2, .rm = LA_T1, .imm = LA_T0, .op_size = op_size });
    }
    try storeIfSpilled(output, instr.dst, reg_map, num_locals, dst);
    try output.append(.{ .kind = .jmp, .jump_target = done_lbl });

    try output.append(.{ .kind = .label, .jump_target = div0_lbl });
    try output.append(.{ .kind = .div_zero_trap });
    if (is_signed and is_div) {
        try output.append(.{ .kind = .label, .jump_target = ovf_lbl });
        try output.append(.{ .kind = .int_overflow_trap });
    }
    try output.append(.{ .kind = .label, .jump_target = done_lbl });
}
