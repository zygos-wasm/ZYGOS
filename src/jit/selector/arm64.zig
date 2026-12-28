const std = @import("std");
const jit = @import("../../jit_impl.zig");
const ArrayList = jit.ArrayList;
const IrOperand = jit.IrOperand;
const IrInstr = jit.IrInstr;
const ControlFlowGraph = jit.ControlFlowGraph;

const scalar = @import("scalar.zig");
const arm64_gc_eh = @import("arm64_gc_eh.zig");
const MachInstr = scalar.MachInstr;
const resolveRegGeneric = scalar.resolveRegGeneric;
const ConvKind = @import("../arm64_conv_helpers.zig").ConvKind;

fn arm64MaterializeOperand(
    output: *ArrayList(MachInstr),
    op: IrOperand,
    reg_map: []const u8,
    scratch: u8,
    op_size: u8,
) !u8 {
    switch (op) {
        .vreg => |v| return if (v < reg_map.len) reg_map[v] else scratch,
        .imm_i32 => |v| {
            try output.append(.{ .kind = .mov_imm, .rd = scratch, .imm = v, .op_size = op_size });
            return scratch;
        },
        .imm_i64 => |v| {
            try output.append(.{ .kind = .mov_imm64, .rd = scratch, .imm = v, .op_size = 64 });
            return scratch;
        },
        .imm_f32 => |v| {
            const bits: u32 = @bitCast(v);
            try output.append(.{ .kind = .mov_imm, .rd = scratch, .imm = @as(i32, @bitCast(bits)), .op_size = 32 });
            return scratch;
        },
        .imm_f64 => |v| {
            const bits: u64 = @bitCast(v);
            try output.append(.{ .kind = .mov_imm64, .rd = scratch, .imm = @bitCast(bits), .op_size = 64 });
            return scratch;
        },
        else => return scratch,
    }
}

fn selectMemoryArm64(
    instr: IrInstr,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    num_locals: u32,
    temp_label_counter: *u32,
    output: *ArrayList(MachInstr),
) !bool {
    const is_load = switch (instr.op) {
        .i32_load, .i64_load, .f32_load, .f64_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u, .atomic_load, .atomic_load8_u, .atomic_load16_u, .atomic_load32_u => true,
        .i32_store, .i64_store, .f32_store, .f64_store, .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32, .atomic_store, .atomic_store8, .atomic_store16, .atomic_store32, .atomic_rmw_add, .atomic_rmw8_add_u, .atomic_rmw16_add_u, .atomic_rmw32_add_u => false,
        else => return false,
    };

    const is_rmw = switch (instr.op) {
        .atomic_rmw_add, .atomic_rmw8_add_u, .atomic_rmw16_add_u, .atomic_rmw32_add_u => true,
        else => false,
    };
    const atomic_bytes: i64 = switch (instr.alignment) {
        1, 2, 4, 8 => @intCast(instr.alignment),
        16, 32, 64 => @intCast(instr.alignment / 8),
        else => 4,
    };

    const access_bytes: i64 = switch (instr.op) {
        .i32_load8_s, .i32_load8_u, .i64_load8_s, .i64_load8_u, .i32_store8, .i64_store8, .atomic_load8_u, .atomic_store8, .atomic_rmw8_add_u => 1,
        .i32_load16_s, .i32_load16_u, .i64_load16_s, .i64_load16_u, .i32_store16, .i64_store16, .atomic_load16_u, .atomic_store16, .atomic_rmw16_add_u => 2,
        .i64_load, .i64_store, .f64_load, .f64_store => 8,
        .atomic_rmw32_add_u, .atomic_load32_u, .atomic_store32 => 4,
        .atomic_load, .atomic_store, .atomic_rmw_add => atomic_bytes,
        else => 4,
    };

    const oob_label = temp_label_counter.*;
    temp_label_counter.* += 1;
    const after_label = temp_label_counter.*;
    temp_label_counter.* += 1;

    const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
    const mem_offs = @import("mach.zig").memoryContextOffsets(instr.mem_idx) orelse {
        try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
        return true;
    };
    const mem_base_off: i32 = mem_offs.base_off;
    const mem_size_off: i32 = mem_offs.size_off;

    // 1. Materialize base address into X16 (32-bit zero-extended for mem32, 64-bit for mem64)
    const addr_size: u8 = if (cfg.is_mem64) 64 else 32;
    switch (instr.src1) {
        .vreg => |v| {
            const addr_reg = if (v < reg_map.len) reg_map[v] else 16;
            try output.append(.{ .kind = .mov_reg, .rd = 16, .rn = addr_reg, .op_size = addr_size });
        },
        .imm_i32 => |imm| {
            const zimm: i64 = @as(u32, @bitCast(imm));
            try output.append(.{ .kind = .mov_imm64, .rd = 16, .imm = zimm, .op_size = 64 });
        },
        .imm_i64 => |imm| {
            try output.append(.{ .kind = .mov_imm64, .rd = 16, .imm = imm, .op_size = 64 });
        },
        else => try output.append(.{ .kind = .mov_imm64, .rd = 16, .imm = 0, .op_size = 64 }),
    }

    // 2. Add static offset in 64-bit with wrap check
    if (instr.extra > 0) {
        try output.append(.{ .kind = .mov_reg, .rd = 8, .rn = 16, .op_size = 64 });
        try output.append(.{ .kind = .mov_imm64, .rd = 17, .imm = @intCast(instr.extra), .op_size = 64 });
        try output.append(.{ .kind = .add_reg, .rd = 16, .rn = 16, .rm = 17, .op_size = 64 });
        try output.append(.{ .kind = .cmp_reg, .rn = 16, .rm = 8, .op_size = 64 });
        try output.append(.{ .kind = .jcc, .imm = 3, .jump_target = oob_label }); // B.CC (unsigned <)
    }

    // 3. Compute end_addr = eff_addr + access_bytes in X17 with wrap check
    try output.append(.{ .kind = .mov_imm64, .rd = 17, .imm = access_bytes, .op_size = 64 });
    try output.append(.{ .kind = .add_reg, .rd = 17, .rn = 16, .rm = 17, .op_size = 64 });
    try output.append(.{ .kind = .cmp_reg, .rn = 17, .rm = 16, .op_size = 64 });
    try output.append(.{ .kind = .jcc, .imm = 3, .jump_target = oob_label });

    // 4. Load memory_size from JitContext into X8 and compare end_addr <= memory_size
    try output.append(.{ .kind = .load_mem, .rd = 8, .rn = 29, .mem_offset = ctx_slot, .op_size = 64 });
    try output.append(.{ .kind = .load_mem, .rd = 8, .rn = 8, .mem_offset = mem_size_off, .op_size = 64 });
    try output.append(.{ .kind = .cmp_reg, .rn = 17, .rm = 8, .op_size = 64 });
    try output.append(.{ .kind = .jcc, .imm = 8, .jump_target = oob_label }); // B.HI (end_addr > memory_size)

    // 5. Branchless Spectre v1 mitigation: CSEL X16, X16, XZR, LS + CSDB + optional ISB
    try output.append(.{ .kind = .csel, .rd = 16, .rn = 16, .rm = 31, .imm = 9, .op_size = 64 });
    try output.append(.{ .kind = .csdb });
    if (cfg.spectre_mitigation) {
        try output.append(.{ .kind = .isb });
    }

    // 6. Load memory_base into X8 and perform indexed memory access [X8, X16]
    try output.append(.{ .kind = .load_mem, .rd = 8, .rn = 29, .mem_offset = ctx_slot, .op_size = 64 });
    try output.append(.{ .kind = .load_mem, .rd = 8, .rn = 8, .mem_offset = mem_base_off, .op_size = 64 });

    if (is_load) {
        const dst = resolveRegGeneric(instr.dst, reg_map, 17);
        const kind: scalar.MachInstrKind = switch (instr.op) {
            .i32_load, .i64_load, .f32_load, .f64_load => .load_mem,
            .i32_load8_s, .i64_load8_s => .load_mem8_s,
            .i32_load8_u, .i64_load8_u => .load_mem8_u,
            .i32_load16_s, .i64_load16_s => .load_mem16_s,
            .i32_load16_u, .i64_load16_u => .load_mem16_u,
            .i64_load32_s => .load_mem32_s,
            .i64_load32_u => .load_mem32_u,
            .atomic_load => .atomic_load_mem,
            .atomic_load8_u => .atomic_load_mem8_u,
            .atomic_load16_u => .atomic_load_mem16_u,
            .atomic_load32_u => .atomic_load_mem32_u,
            else => unreachable,
        };
        const op_sz: u8 = if (access_bytes == 8 or instr.op == .i64_load8_s or instr.op == .i64_load16_s or instr.op == .i64_load32_s) 64 else 32;
        try output.append(.{ .kind = kind, .rd = dst, .rn = 8, .rm = 16, .has_index = true, .op_size = op_sz });
    } else if (is_rmw) {
        const dst = resolveRegGeneric(instr.dst, reg_map, 17);
        const val_reg = try arm64MaterializeOperand(output, instr.src2, reg_map, 17, if (access_bytes == 8) 64 else 32);
        const rmw_kind: scalar.MachInstrKind = switch (instr.op) {
            .atomic_rmw8_add_u => .atomic_rmw8_add_u_mem,
            .atomic_rmw16_add_u => .atomic_rmw16_add_u_mem,
            .atomic_rmw32_add_u => .atomic_rmw32_add_u_mem,
            else => .atomic_rmw_add_mem,
        };
        try output.append(.{
            .kind = rmw_kind,
            .rd = dst,
            .rn = 8,
            .rm = val_reg,
            .has_index = true,
            .op_size = if (access_bytes == 8) 64 else 32,
        });
    } else {
        const val_reg = try arm64MaterializeOperand(output, instr.src2, reg_map, 17, if (access_bytes == 8) 64 else 32);
        const kind: scalar.MachInstrKind = switch (instr.op) {
            .i32_store, .i64_store, .f32_store, .f64_store => .store_mem,
            .i32_store8, .i64_store8 => .store_mem8,
            .i32_store16, .i64_store16 => .store_mem16,
            .i64_store32 => .store_mem32,
            .atomic_store => .atomic_store_mem,
            .atomic_store8 => .atomic_store_mem8,
            .atomic_store16 => .atomic_store_mem16,
            .atomic_store32 => .atomic_store_mem32,
            else => unreachable,
        };
        const op_sz: u8 = if (access_bytes == 8) 64 else 32;
        try output.append(.{ .kind = kind, .rd = val_reg, .rn = 8, .rm = 16, .has_index = true, .op_size = op_sz });
        try output.append(.{
            .kind = .mark_dirty_page,
            .rn = 16,
            .op_size = @intCast(access_bytes),
            .mem_offset = ctx_slot,
            .imm = instr.mem_idx,
        });
    }

    try output.append(.{ .kind = .jmp, .jump_target = after_label });
    try output.append(.{ .kind = .label, .jump_target = oob_label });
    try output.append(.{ .kind = .oob_trap });
    try output.append(.{ .kind = .label, .jump_target = after_label });
    return true;
}

pub fn selectInstructionsArm64(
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
        try output.append(.{
            .kind = .label,
            .jump_target = @intCast(bb_idx),
        });

        if (bb_idx == 0 or bb.is_loop_header) {
            try output.append(.{
                .kind = .epoch_check,
            });
        }

        var saw_store = false;
        for (bb.instructions.items, 0..) |instr, instr_idx| {
            const is_mem_store = @import("../peephole_superoptimizer.zig").isScalarMemStore(instr.op);
            const is_mem_load = @import("../peephole_superoptimizer.zig").isScalarMemOp(instr.op) and !is_mem_store;
            if (cfg.spectre_mitigation and saw_store and (is_mem_load or instr.op == .simd_v128_load)) {
                try output.append(.{ .kind = .isb });
            }
            if (try selectMemoryArm64(instr, cfg, reg_map, num_locals, &temp_label_counter, &output)) {
                if (is_mem_store) saw_store = true;
                continue;
            }
            const has_unwind = (instr_idx + 1 < bb.instructions.items.len and bb.instructions.items[instr_idx + 1].op == .check_exception_unwind);
            if (try arm64_gc_eh.selectGcEhOrCallArm64(instr, cfg, reg_map, imported_funcs, num_locals, ic_index_offset, has_unwind, &output)) {
                continue;
            }
            switch (instr.op) {
                .const_i32 => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    try output.append(.{
                        .kind = .mov_imm,
                        .rd = dst,
                        .imm = instr.src1.imm_i32,
                        .op_size = 32,
                    });
                },
                .const_i64, .ref_null => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    try output.append(.{
                        .kind = .mov_imm64,
                        .rd = dst,
                        .imm = instr.src1.imm_i64,
                        .op_size = 64,
                    });
                },
                .const_f32 => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const bits: u32 = @bitCast(instr.src1.imm_f32);
                    try output.append(.{ .kind = .mov_imm, .rd = dst, .imm = @as(i32, @bitCast(bits)), .op_size = 32 });
                },
                .const_f64 => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const bits: u64 = @bitCast(instr.src1.imm_f64);
                    try output.append(.{ .kind = .mov_imm64, .rd = dst, .imm = @bitCast(bits), .op_size = 64 });
                },
                .i32_clz, .i64_clz, .i32_ctz, .i64_ctz, .i32_popcnt, .i64_popcnt => {
                    const op_size: u8 = switch (instr.op) {
                        .i64_clz, .i64_ctz, .i64_popcnt => 64,
                        else => 32,
                    };
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const rn = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, op_size);
                    const kind: scalar.MachInstrKind = switch (instr.op) {
                        .i32_clz, .i64_clz => .clz_reg,
                        .i32_ctz, .i64_ctz => .ctz_reg,
                        .i32_popcnt, .i64_popcnt => .popcnt_reg,
                        else => unreachable,
                    };
                    try output.append(.{ .kind = kind, .rd = dst, .rn = rn, .op_size = op_size });
                },
                .i32_rotl, .i64_rotl, .i32_rotr, .i64_rotr => {
                    const op_size: u8 = if (instr.op == .i64_rotl or instr.op == .i64_rotr) 64 else 32;
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const rn = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, op_size);
                    const rm = try arm64MaterializeOperand(&output, instr.src2, reg_map, 17, op_size);
                    const kind: scalar.MachInstrKind = if (instr.op == .i32_rotl or instr.op == .i64_rotl) .rotl_reg else .rotr_reg;
                    try output.append(.{ .kind = kind, .rd = dst, .rn = rn, .rm = rm, .op_size = op_size });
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
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const rn_raw = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, op_size);
                    const rm_raw = try arm64MaterializeOperand(&output, instr.src2, reg_map, 17, op_size);
                    try output.append(.{ .kind = .mov_reg, .rd = 16, .rn = rn_raw, .op_size = op_size });
                    try output.append(.{ .kind = .mov_reg, .rd = 17, .rn = rm_raw, .op_size = op_size });

                    const div0_lbl = temp_label_counter;
                    temp_label_counter += 1;
                    const ovf_lbl = temp_label_counter;
                    temp_label_counter += 1;
                    const ok_lbl = temp_label_counter;
                    temp_label_counter += 1;
                    const done_lbl = temp_label_counter;
                    temp_label_counter += 1;

                    try output.append(.{ .kind = .cmp_imm, .rn = 17, .imm = 0, .op_size = op_size });
                    try output.append(.{ .kind = .jcc, .imm = 0, .jump_target = div0_lbl }); // B.EQ

                    if (is_signed and is_div) {
                        try output.append(.{ .kind = .mov_imm64, .rd = 8, .imm = -1, .op_size = 64 });
                        try output.append(.{ .kind = .cmp_reg, .rn = 17, .rm = 8, .op_size = op_size });
                        try output.append(.{ .kind = .jcc, .imm = 1, .jump_target = ok_lbl }); // B.NE
                        const min_val: i64 = if (is64) std.math.minInt(i64) else std.math.minInt(i32);
                        try output.append(.{ .kind = .mov_imm64, .rd = 8, .imm = min_val, .op_size = 64 });
                        try output.append(.{ .kind = .cmp_reg, .rn = 16, .rm = 8, .op_size = op_size });
                        try output.append(.{ .kind = .jcc, .imm = 0, .jump_target = ovf_lbl }); // B.EQ
                    }

                    try output.append(.{ .kind = .label, .jump_target = ok_lbl });
                    if (is_div) {
                        try output.append(.{ .kind = if (is_signed) .div_s_reg else .div_u_reg, .rd = dst, .rn = 16, .rm = 17, .op_size = op_size });
                    } else {
                        try output.append(.{ .kind = if (is_signed) .div_s_reg else .div_u_reg, .rd = 8, .rn = 16, .rm = 17, .op_size = op_size });
                        try output.append(.{ .kind = .msub_reg, .rd = dst, .rn = 8, .rm = 17, .imm = 16, .op_size = op_size });
                    }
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
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const rn = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, op_size);
                    const rm = try arm64MaterializeOperand(&output, instr.src2, reg_map, 17, op_size);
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
                },
                .f32_copysign, .f64_copysign => {
                    const op_size: u8 = if (instr.op == .f64_copysign) 64 else 32;
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const rn = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, op_size);
                    const rm = try arm64MaterializeOperand(&output, instr.src2, reg_map, 17, op_size);
                    try output.append(.{ .kind = .f_copysign, .rd = dst, .rn = rn, .rm = rm, .op_size = op_size });
                },
                .f32_fma, .f64_fma => {
                    const is64 = (instr.op == .f64_fma);
                    const op_size: u8 = if (is64) 64 else 32;
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const rn = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, op_size);
                    const rm = try arm64MaterializeOperand(&output, instr.src2, reg_map, 17, op_size);
                    const rc = resolveRegGeneric(.{ .vreg = @intCast(instr.extra) }, reg_map, 8);
                    try output.append(.{
                        .kind = if (is64) .f64_fma_helper else .f32_fma_helper,
                        .rd = dst,
                        .rn = rn,
                        .rm = rm,
                        .imm = rc,
                        .op_size = op_size,
                    });
                },
                .f32_abs, .f32_neg, .f32_sqrt, .f64_abs, .f64_neg, .f64_sqrt => {
                    const is64 = switch (instr.op) {
                        .f64_abs, .f64_neg, .f64_sqrt => true,
                        else => false,
                    };
                    const op_size: u8 = if (is64) 64 else 32;
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const rn = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, op_size);
                    const kind: scalar.MachInstrKind = switch (instr.op) {
                        .f32_abs, .f64_abs => .f_abs_gp,
                        .f32_neg, .f64_neg => .f_neg_gp,
                        .f32_sqrt, .f64_sqrt => .f_sqrt_gp,
                        else => unreachable,
                    };
                    try output.append(.{ .kind = kind, .rd = dst, .rn = rn, .op_size = op_size });
                },
                .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge, .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge => {
                    const is64 = switch (instr.op) {
                        .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge => true,
                        else => false,
                    };
                    const op_size: u8 = if (is64) 64 else 32;
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const rn = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, op_size);
                    const rm = try arm64MaterializeOperand(&output, instr.src2, reg_map, 17, op_size);
                    try output.append(.{ .kind = .fcmp_gp, .rn = rn, .rm = rm, .op_size = op_size });
                    const cond: i64 = switch (instr.op) {
                        .f32_eq, .f64_eq => 0, // EQ
                        .f32_ne, .f64_ne => 1, // NE
                        .f32_lt, .f64_lt => 4, // MI
                        .f32_le, .f64_le => 9, // LS
                        .f32_gt, .f64_gt => 12, // GT
                        .f32_ge, .f64_ge => 10, // GE
                        else => unreachable,
                    };
                    try output.append(.{ .kind = .mov_imm, .rd = 16, .imm = 1, .op_size = 32 });
                    try output.append(.{ .kind = .csel, .rd = dst, .rn = 16, .rm = 31, .imm = cond, .op_size = 32 });
                },
                .load_local => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const local_idx = instr.src1.local;
                    try output.append(.{
                        .kind = .load_mem,
                        .rd = dst,
                        .rn = 29, // FP
                        .mem_offset = -@as(i32, @intCast((local_idx + 1) * 8)),
                        .op_size = 64,
                    });
                },
                .store_local => {
                    const local_idx = instr.dst.local;
                    const src = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, 64);
                    try output.append(.{
                        .kind = .store_mem,
                        .rd = src,
                        .rn = 29, // FP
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
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const rn = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, op_size);
                    const rm = try arm64MaterializeOperand(&output, instr.src2, reg_map, 17, op_size);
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
                },
                .i32_eqz, .i64_eqz => {
                    const is64 = instr.op == .i64_eqz;
                    const op_size: u8 = if (is64) 64 else 32;
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const rn = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, op_size);
                    try output.append(.{ .kind = .cmp_imm, .rn = rn, .imm = 0, .op_size = op_size });
                    try output.append(.{ .kind = .sete, .rd = dst, .op_size = 32 });
                },
                .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u, .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u => {
                    const is64 = switch (instr.op) {
                        .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u => true,
                        else => false,
                    };
                    const op_size: u8 = if (is64) 64 else 32;
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const rn = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, op_size);
                    const rm = try arm64MaterializeOperand(&output, instr.src2, reg_map, 17, op_size);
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
                },
                .select => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const cond_vreg: u16 = @intCast(instr.extra & 0xFFFF);
                    const cond_reg = if (cond_vreg < reg_map.len) reg_map[cond_vreg] else 16;
                    const v1 = try arm64MaterializeOperand(&output, instr.src1, reg_map, 17, 64);
                    const v2 = try arm64MaterializeOperand(&output, instr.src2, reg_map, 8, 64);
                    try output.append(.{ .kind = .cmp_imm, .rn = cond_reg, .imm = 0, .op_size = 32 });
                    try output.append(.{ .kind = .csel, .rd = dst, .rn = v1, .rm = v2, .imm = 1, .op_size = 64 });
                },
                .i32_wrap_i64, .i64_extend_i32_u, .i32_reinterpret_f32, .f32_reinterpret_i32 => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const rn = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, 32);
                    try output.append(.{ .kind = .conv_op, .rd = dst, .rn = rn, .imm = @backingInt(ConvKind.wrap_i64) });
                },
                .i64_extend_i32_s => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const rn = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, 32);
                    try output.append(.{ .kind = .sxtw, .rd = dst, .rn = rn, .op_size = 64 });
                },
                .i64_reinterpret_f64, .f64_reinterpret_i64 => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const rn = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, 64);
                    if (dst != rn) try output.append(.{ .kind = .mov_reg, .rd = dst, .rn = rn, .op_size = 64 });
                },
                .f32_convert_i32_s, .f32_convert_i32_u, .f64_convert_i32_s, .f64_convert_i32_u, .f32_convert_i64_s, .f64_convert_i64_s, .f64_promote_f32, .f32_demote_f64, .i32_trunc_f32_s, .i32_trunc_f64_s => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const src_sz: u8 = switch (instr.op) {
                        .f32_convert_i64_s, .f64_convert_i64_s, .f32_demote_f64, .i32_trunc_f64_s => 64,
                        else => 32,
                    };
                    const rn = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, src_sz);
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
                },
                .simd_v128_const => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 0);
                    const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                    try output.append(.{
                        .kind = .simd_v128_const_helper,
                        .rd = dst,
                        .imm = @intCast(instr.extra),
                        .mem_offset = ctx_slot,
                    });
                },
                .simd_v128_load => {
                    if (instr.mem_idx >= 16) {
                        try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
                    } else {
                        const dst = resolveRegGeneric(instr.dst, reg_map, 0);
                        const base = try arm64MaterializeOperand(&output, instr.src1, reg_map, 15, if (cfg.is_mem64) 64 else 32);
                        const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                        try output.append(.{ .kind = .simd_v128_load_helper, .rd = dst, .rn = base, .imm = @intCast(instr.extra), .mem_offset = ctx_slot, .op_size = @intCast(instr.mem_idx) });
                    }
                },
                .simd_i8x16_add, .simd_v128_and, .simd_v128_or, .simd_v128_xor => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 0);
                    const a = resolveRegGeneric(instr.src1, reg_map, 14);
                    const b = resolveRegGeneric(instr.src2, reg_map, 15);
                    const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                    const kind: scalar.MachInstrKind = switch (instr.op) {
                        .simd_i8x16_add => .simd_i8x16_add_helper,
                        .simd_v128_and => .simd_v128_and_helper,
                        .simd_v128_or => .simd_v128_or_helper,
                        .simd_v128_xor => .simd_v128_xor_helper,
                        else => unreachable,
                    };
                    try output.append(.{ .kind = kind, .rd = dst, .rn = a, .rm = b, .mem_offset = ctx_slot });
                },
                .simd_v128_not => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 0);
                    const a = resolveRegGeneric(instr.src1, reg_map, 14);
                    const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                    try output.append(.{ .kind = .simd_v128_not_helper, .rd = dst, .rn = a, .mem_offset = ctx_slot });
                },
                .call,
                .return_call,
                .call_indirect,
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
                .unreachable_trap => {
                    try output.append(.{ .kind = .ud2 });
                },
                .jump => {
                    const target: u32 = if (instr.extra == 0 and instr.src1 == .imm_i32 and instr.src1.imm_i32 >= 0)
                        @intCast(instr.src1.imm_i32)
                    else
                        @intCast(instr.extra);
                    try output.append(.{ .kind = .jmp, .jump_target = target });
                },
                .branch_if => {
                    const rn = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, 32);
                    try output.append(.{ .kind = .cmp_imm, .rn = rn, .imm = 0, .op_size = 32 });
                    const cond: i64 = if (instr.invert_cond) 0 else 1;
                    try output.append(.{ .kind = .jcc, .imm = cond, .jump_target = @intCast(instr.extra) });
                },
                .mov => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const src = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, 64);
                    if (dst != src) {
                        try output.append(.{ .kind = .mov_reg, .rd = dst, .rn = src, .op_size = 64 });
                    }
                },
                .nop => {
                    try output.append(.{ .kind = .nop });
                },
                .ret => {
                    if (instr.src1 == .vreg) {
                        const src = resolveRegGeneric(instr.src1, reg_map, 16);
                        if (src != 0) {
                            try output.append(.{ .kind = .mov_reg, .rd = 0, .rn = src, .op_size = 64 });
                        }
                    }
                    try output.append(.{ .kind = .jmp, .jump_target = 0xFFFFFFFE });
                },
                .atomic_fence => {
                    try output.append(.{ .kind = .dmb_ish });
                },
                .i32_extend8_s => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const src = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, 32);
                    try output.append(.{ .kind = .sxtb, .rd = dst, .rn = src, .op_size = 32 });
                },
                .i32_extend16_s => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const src = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, 32);
                    try output.append(.{ .kind = .sxth, .rd = dst, .rn = src, .op_size = 32 });
                },
                .i64_extend8_s => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const src = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, 64);
                    try output.append(.{ .kind = .sxtb, .rd = dst, .rn = src, .op_size = 64 });
                },
                .i64_extend16_s => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const src = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, 64);
                    try output.append(.{ .kind = .sxth, .rd = dst, .rn = src, .op_size = 64 });
                },
                .i64_extend32_s => {
                    const dst = resolveRegGeneric(instr.dst, reg_map, 16);
                    const src = try arm64MaterializeOperand(&output, instr.src1, reg_map, 16, 64);
                    try output.append(.{ .kind = .sxtw, .rd = dst, .rn = src, .op_size = 64 });
                },
                .avx512_vpmaddwd => {
                    // SDOT accumulates into its destination, and
                    // nothing on this path loads the operands
                    // into vector registers or zeroes the
                    // destination first, so the strict dot goes
                    // through the runtime helper, like the
                    // relaxed forms below.
                    const dst = resolveRegGeneric(instr.dst, reg_map, 0);
                    const a = resolveRegGeneric(instr.src1, reg_map, 14);
                    const b = resolveRegGeneric(instr.src2, reg_map, 15);
                    const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                    try output.append(.{ .kind = .simd_i32x4_dot_i16x8_s_helper, .rd = dst, .rn = a, .rm = b, .mem_offset = ctx_slot });
                },
                .other => {
                    const IrOtherTag = @import("mach.zig").IrOtherTag;
                    if (instr.alignment == IrOtherTag.simd_i32x4_add) {
                        // Operands, predicate and result have no
                        // source or sink on this path, so the add
                        // goes through the runtime helper.
                        const dst = resolveRegGeneric(instr.dst, reg_map, 0);
                        const a = resolveRegGeneric(instr.src1, reg_map, 14);
                        const b = resolveRegGeneric(instr.src2, reg_map, 15);
                        const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                        try output.append(.{ .kind = .simd_i32x4_add_helper, .rd = dst, .rn = a, .rm = b, .mem_offset = ctx_slot });
                    } else if (instr.alignment == IrOtherTag.simd_i8x16_shuffle) {
                        const dst = resolveRegGeneric(instr.dst, reg_map, 0);
                        const a = resolveRegGeneric(instr.src1, reg_map, 14);
                        const b = resolveRegGeneric(instr.src2, reg_map, 15);
                        const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                        try output.append(.{ .kind = .simd_i8x16_shuffle_helper, .rd = dst, .rn = a, .rm = b, .imm = @intCast(instr.extra), .mem_offset = ctx_slot });
                    } else if (instr.alignment == IrOtherTag.simd_i32x4_dot_i8x16_s) {
                        // The pairwise form has no NEON encoding
                        // with the right shape and signedness, so
                        // it goes through the runtime helper, like
                        // the shuffle.
                        const dst = resolveRegGeneric(instr.dst, reg_map, 0);
                        const a = resolveRegGeneric(instr.src1, reg_map, 14);
                        const b = resolveRegGeneric(instr.src2, reg_map, 15);
                        const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                        try output.append(.{ .kind = .simd_i32x4_dot_i8x16_s_helper, .rd = dst, .rn = a, .rm = b, .mem_offset = ctx_slot });
                    } else if (instr.alignment == IrOtherTag.simd_i32x4_dot_i8x16_u) {
                        if (instr.arg_len == 0) {
                            // The add form is meaningless without
                            // its accumulator operand; refuse by
                            // name rather than invent one.
                            try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
                        } else {
                            const dst = resolveRegGeneric(instr.dst, reg_map, 0);
                            const a = resolveRegGeneric(instr.src1, reg_map, 14);
                            const b = resolveRegGeneric(instr.src2, reg_map, 15);
                            const acc = resolveRegGeneric(.{ .vreg = cfg.extra_args.items[instr.arg_start] }, reg_map, 13);
                            const ctx_slot: i32 = -@as(i32, @intCast((num_locals + 1) * 8));
                            try output.append(.{ .kind = .simd_i32x4_dot_i8x16_u_helper, .rd = dst, .rn = a, .rm = b, .op_size = acc, .has_index = true, .mem_offset = ctx_slot });
                        }
                    } else {
                        try output.append(.{ .kind = .deopt_trap, .jump_target = instr.wasm_pc, .imm = @intCast(num_locals) });
                    }
                },
                else => {
                    try output.append(.{
                        .kind = .deopt_trap,
                        .jump_target = instr.wasm_pc,
                        .imm = @intCast(num_locals),
                    });
                },
            }
        }
        const next_idx: u32 = if (order_idx + 1 < total_blocks)
            (if (use_custom_order) cfg.block_layout_order.items[order_idx + 1] else @as(u32, @intCast(order_idx + 1)))
        else
            std.math.maxInt(u32);
        switch (bb.terminator) {
            .jump, .fallthrough => {
                if (bb.successors[0]) |target| {
                    if (target != next_idx) {
                        try output.append(.{
                            .kind = .jmp,
                            .jump_target = target,
                        });
                    }
                }
            },
            .branch => {
                if (bb.successors[1]) |target_false| {
                    if (target_false != next_idx) {
                        try output.append(.{
                            .kind = .jmp,
                            .jump_target = target_false,
                        });
                    }
                }
            },
            else => {},
        }
    }
    return output;
}
