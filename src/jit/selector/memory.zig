const builtin = @import("builtin");
const bounds_check = @import("../../vm/bounds_check.zig");
const jit = @import("../../jit_impl.zig");
const ArrayList = jit.ArrayList;
const IrInstr = jit.IrInstr;
const ControlFlowGraph = jit.ControlFlowGraph;

const scalar = @import("scalar.zig");
const x64_mem = @import("x64_mem.zig");
const X64Reg = scalar.X64Reg;
const MachInstr = scalar.MachInstr;
const MachInstrKind = scalar.MachInstrKind;
const resolveReg = scalar.resolveReg;

pub const SibAddrOverride = struct {
    base_reg: ?u8 = null,
    index_reg: u8,
    scale: u2 = 0,
    imm_disp: i32 = 0,
};

pub fn selectMemoryX64(
    instr: IrInstr,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    num_locals: u32,
    offset_rcx: i32,
    func_idx: u32,
    temp_label_counter: *u32,
    output: *ArrayList(MachInstr),
) !bool {
    // A spilled address operand resolves to r9 (the destination
    // scratch) inside the body; load its slot before anything else
    // can stage values there. The stored value and the destination
    // are handled inside the body and below, in that order: the
    // bounds machinery uses r9 as scratch, so the store value is
    // loaded late, and a load's destination leaves in r9.
    try x64_mem.loadSpilledInto(output, instr.src1, reg_map, num_locals, x64_mem.DST_SCRATCH);
    const handled = try selectMemoryX64WithSib(instr, cfg, reg_map, num_locals, offset_rcx, func_idx, temp_label_counter, null, output);
    if (handled) {
        try x64_mem.storeIfSpilledX64(output, instr.dst, reg_map, num_locals, x64_mem.DST_SCRATCH);
    }
    return handled;
}

pub fn selectMemoryX64WithSib(
    instr: IrInstr,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    num_locals: u32,
    offset_rcx: i32,
    func_idx: u32,
    temp_label_counter: *u32,
    sib_override: ?SibAddrOverride,
    output: *ArrayList(MachInstr),
) !bool {
    switch (instr.op) {
        .i32_load,
        .i64_load,
        .f32_load,
        .f64_load,
        .i32_load8_s,
        .i32_load8_u,
        .i32_load16_s,
        .i32_load16_u,
        .i64_load8_s,
        .i64_load8_u,
        .i64_load16_s,
        .i64_load16_u,
        .i64_load32_s,
        .i64_load32_u,
        .i32_store,
        .i64_store,
        .f32_store,
        .f64_store,
        .i32_store8,
        .i32_store16,
        .i64_store8,
        .i64_store16,
        .i64_store32,
        .atomic_load,
        .atomic_load8_u,
        .atomic_load16_u,
        .atomic_load32_u,
        .atomic_store,
        .atomic_store8,
        .atomic_store16,
        .atomic_store32,
        .atomic_rmw_add,
        .atomic_rmw8_add_u,
        .atomic_rmw16_add_u,
        .atomic_rmw32_add_u,
        => {
            const is_load = switch (instr.op) {
                .i32_load,
                .i64_load,
                .f32_load,
                .f64_load,
                .i32_load8_s,
                .i32_load8_u,
                .i32_load16_s,
                .i32_load16_u,
                .i64_load8_s,
                .i64_load8_u,
                .i64_load16_s,
                .i64_load16_u,
                .i64_load32_s,
                .i64_load32_u,
                .atomic_load,
                .atomic_load8_u,
                .atomic_load16_u,
                .atomic_load32_u,
                => true,
                else => false,
            };

            const is_rmw = switch (instr.op) {
                .atomic_rmw_add, .atomic_rmw8_add_u, .atomic_rmw16_add_u, .atomic_rmw32_add_u => true,
                else => false,
            };

            const atomic_bytes: u32 = switch (instr.alignment) {
                1, 2, 4, 8 => @intCast(instr.alignment),
                16, 32, 64 => @intCast(instr.alignment / 8),
                else => 4,
            };

            const is_imm_addr = (instr.src1 != .vreg);
            if (is_imm_addr) {
                const imm_val: i64 = switch (instr.src1) {
                    .imm_i32 => |v| v,
                    .imm_i64 => |v| v,
                    else => 0,
                };
                try output.append(.{
                    .kind = if (cfg.is_mem64) .mov_imm64 else .mov_imm,
                    .rd = @backingInt(X64Reg.r10),
                    .imm = imm_val,
                    .op_size = if (cfg.is_mem64) 64 else 32,
                });
            }

            const is_imm_val = (!is_load and !is_rmw and instr.src2 != .vreg);
            const target_reg = if (is_load or is_rmw)
                resolveReg(instr.dst, reg_map)
            else if (is_imm_val)
                @backingInt(X64Reg.r10)
            else
                resolveReg(instr.src2, reg_map);

            const mem_offs = @import("mach.zig").memoryContextOffsets(instr.mem_idx) orelse return false;

            const index_reg = if (is_imm_addr) @backingInt(X64Reg.r10) else resolveReg(instr.src1, reg_map);
            const fold_imm_disp: bool = if (sib_override) |ov|
                (ov.base_reg == null and ov.imm_disp > 0 and instr.skip_bounds_check and (instr.extra +| @as(u64, @intCast(ov.imm_disp))) <= 0x7FFFFFFF)
            else
                false;
            const offset: u64 = if (fold_imm_disp) instr.extra + @as(u64, @intCast(sib_override.?.imm_disp)) else instr.extra;

            const tsan_op_size: u32 = switch (instr.op) {
                .i64_load, .i64_store, .f64_load, .f64_store => 8,
                .atomic_load, .atomic_store, .atomic_rmw_add => atomic_bytes,
                .atomic_load8_u, .atomic_store8, .atomic_rmw8_add_u => 1,
                .atomic_load16_u, .atomic_store16, .atomic_rmw16_add_u => 2,
                .atomic_load32_u, .atomic_store32, .atomic_rmw32_add_u => 4,
                .i32_load8_s, .i32_load8_u, .i64_load8_s, .i64_load8_u, .i32_store8, .i64_store8 => 1,
                .i32_load16_s, .i32_load16_u, .i64_load16_s, .i64_load16_u, .i32_store16, .i64_store16 => 2,
                .i64_load32_s, .i64_load32_u, .i64_store32 => 4,
                else => 4,
            };

            if (cfg.tsan_enabled) {
                try @import("memory_tsan.zig").emitTsanCheckX64(output, instr, index_reg, is_load, tsan_op_size, func_idx, offset, offset_rcx);
            }

            const op_size_bytes: u32 = switch (instr.op) {
                .i64_load, .i64_store, .f64_load, .f64_store => 8,
                .atomic_load, .atomic_store, .atomic_rmw_add => atomic_bytes,
                .atomic_load8_u, .atomic_store8, .atomic_rmw8_add_u => 1,
                .atomic_load16_u, .atomic_store16, .atomic_rmw16_add_u => 2,
                .atomic_load32_u, .atomic_store32, .atomic_rmw32_add_u => 4,
                .i32_load8_s, .i32_load8_u, .i64_load8_s, .i64_load8_u, .i32_store8, .i64_store8 => 1,
                .i32_load16_s, .i32_load16_u, .i64_load16_s, .i64_load16_u, .i32_store16, .i64_store16 => 2,
                .i64_load32_s, .i64_load32_u, .i64_store32 => 4,
                else => 4,
            };

            const total_constant_opt = @import("std").math.add(u64, offset, op_size_bytes) catch null;
            const force_software_check = (total_constant_opt == null) or (total_constant_opt.? > 2 * 1024 * 1024 * 1024) or cfg.is_mem64;
            const need_sw_bounds_block = !instr.skip_bounds_check and (bounds_check.getMode() == .software_explicit or force_software_check or cfg.spectre_mitigation);
            const need_sw_bounds_r11 = need_sw_bounds_block and total_constant_opt != null and total_constant_opt.? <= @import("std").math.maxInt(i64);
            const need_spectre_r11 = !instr.skip_bounds_check and (cfg.spectre_mitigation or cfg.is_mem64);

            var r11_has_ctx = false;
            if (need_sw_bounds_r11 or need_spectre_r11) {
                try output.append(.{
                    .kind = .load_mem,
                    .rd = @backingInt(X64Reg.r11),
                    .rn = @backingInt(X64Reg.rbp),
                    .mem_offset = offset_rcx,
                    .op_size = 64,
                });
                r11_has_ctx = true;
            }

            const is_scalar_store = switch (instr.op) {
                .i32_store, .i64_store, .f32_store, .f64_store, .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32 => true,
                else => false,
            };

            const can_direct_vreg_sib = (sib_override != null and
                sib_override.?.base_reg == null and
                (sib_override.?.imm_disp == 0 or fold_imm_disp) and
                cfg.is_mem64 and
                instr.skip_bounds_check and
                !cfg.tsan_enabled and
                !is_rmw and
                offset <= 0x7FFFFFFF and
                sib_override.?.index_reg != @backingInt(X64Reg.rsp) and
                sib_override.?.index_reg != @backingInt(X64Reg.r10) and
                sib_override.?.index_reg != @backingInt(X64Reg.r11));

            // Copy or materialize effective WASM address into dedicated R10 (or keep direct vreg for mem64)
            var effective_index: u8 = @backingInt(X64Reg.r10);
            var active_sib_scale: u2 = instr.sib_scale;
            if (can_direct_vreg_sib) {
                effective_index = sib_override.?.index_reg;
                active_sib_scale = sib_override.?.scale;
            } else if (sib_override) |ov| {
                if (ov.base_reg) |b_reg| {
                    try output.append(.{
                        .kind = .lea,
                        .rd = effective_index,
                        .rn = b_reg,
                        .rm = ov.index_reg,
                        .has_index = true,
                        .scale = ov.scale,
                        .mem_offset = ov.imm_disp,
                        .op_size = if (cfg.is_mem64) 64 else 32,
                    });
                    active_sib_scale = 0;
                } else if (ov.imm_disp != 0 and !fold_imm_disp) {
                    if (ov.scale > 0) {
                        if (ov.index_reg != effective_index) {
                            try output.append(.{
                                .kind = .mov_reg,
                                .rd = effective_index,
                                .rn = ov.index_reg,
                                .op_size = if (cfg.is_mem64) 64 else 32,
                            });
                        } else if (!cfg.is_mem64) {
                            try output.append(.{
                                .kind = .mov_reg,
                                .rd = effective_index,
                                .rn = effective_index,
                                .op_size = 32,
                            });
                        }
                        var sc: u2 = 0;
                        while (sc < ov.scale) : (sc += 1) {
                            try output.append(.{
                                .kind = .add_reg,
                                .rd = effective_index,
                                .rm = effective_index,
                                .op_size = if (cfg.is_mem64) 64 else 32,
                            });
                        }
                        try output.append(.{
                            .kind = .lea,
                            .rd = effective_index,
                            .rn = effective_index,
                            .mem_offset = ov.imm_disp,
                            .op_size = if (cfg.is_mem64) 64 else 32,
                        });
                    } else {
                        try output.append(.{
                            .kind = .lea,
                            .rd = effective_index,
                            .rn = ov.index_reg,
                            .mem_offset = ov.imm_disp,
                            .op_size = if (cfg.is_mem64) 64 else 32,
                        });
                    }
                    active_sib_scale = 0;
                } else {
                    if (ov.index_reg != effective_index) {
                        try output.append(.{
                            .kind = .mov_reg,
                            .rd = effective_index,
                            .rn = ov.index_reg,
                            .op_size = if (cfg.is_mem64) 64 else 32,
                        });
                    } else if (!cfg.is_mem64) {
                        try output.append(.{
                            .kind = .mov_reg,
                            .rd = effective_index,
                            .rn = effective_index,
                            .op_size = 32,
                        });
                    }
                    active_sib_scale = ov.scale;
                }
            } else if (index_reg != effective_index) {
                try output.append(.{
                    .kind = .mov_reg,
                    .rd = effective_index,
                    .rn = index_reg,
                    .op_size = if (cfg.is_mem64) 64 else 32,
                });
            } else if (!cfg.is_mem64) {
                try output.append(.{
                    .kind = .mov_reg,
                    .rd = effective_index,
                    .rn = effective_index,
                    .op_size = 32,
                });
            }

            if (!instr.skip_bounds_check) {
                if (need_sw_bounds_block) {
                    const oob_label = temp_label_counter.*;
                    temp_label_counter.* += 1;
                    const done_label = temp_label_counter.*;
                    temp_label_counter.* += 1;

                    if (total_constant_opt == null or total_constant_opt.? > @import("std").math.maxInt(i64)) {
                        try output.append(.{
                            .kind = .jmp,
                            .jump_target = oob_label,
                        });
                    } else {
                        const total_constant = total_constant_opt.?;
                        try output.append(.{
                            .kind = .load_mem,
                            .rd = @backingInt(X64Reg.r9),
                            .rn = @backingInt(X64Reg.r11),
                            .mem_offset = mem_offs.size_off,
                            .op_size = 64,
                        });

                        try output.append(.{
                            .kind = .cmp_imm,
                            .rd = @backingInt(X64Reg.r9),
                            .imm = @intCast(total_constant),
                            .op_size = 64,
                        });

                        try output.append(.{
                            .kind = .jcc,
                            .jump_target = oob_label,
                            .imm = 0x82, // JB: trap unconditionally if memory_size < offset + size
                        });

                        try output.append(.{
                            .kind = .sub_imm,
                            .rd = @backingInt(X64Reg.r9),
                            .imm = @intCast(total_constant),
                            .op_size = 64,
                        });

                        var cmp_index_reg = effective_index;
                        if (active_sib_scale != 0) {
                            const r11 = @backingInt(X64Reg.r11);
                            try output.append(.{ .kind = .mov_reg, .rd = r11, .rn = effective_index, .op_size = if (cfg.is_mem64) 64 else 32 });
                            var s: u2 = 0;
                            while (s < active_sib_scale) : (s += 1) {
                                try output.append(.{ .kind = .add_reg, .rd = r11, .rm = r11, .op_size = if (cfg.is_mem64) 64 else 32 });
                            }
                            cmp_index_reg = r11;
                            r11_has_ctx = false;
                        }

                        try output.append(.{
                            .kind = .cmp_reg,
                            .rd = cmp_index_reg,
                            .rm = @backingInt(X64Reg.r9),
                            .op_size = 64,
                        });

                        try output.append(.{
                            .kind = .jcc,
                            .jump_target = oob_label,
                            .imm = 0x87, // JA: trap if index > memory_size - (offset + size)
                        });

                        try output.append(.{
                            .kind = .jmp,
                            .jump_target = done_label,
                        });
                    }

                    try output.append(.{
                        .kind = .label,
                        .jump_target = oob_label,
                    });

                    try output.append(.{
                        .kind = .oob_trap,
                    });

                    try output.append(.{
                        .kind = .label,
                        .jump_target = done_label,
                    });
                }

                // Spectre v1 / Memory64 mitigation: branchlessly mask effective_index against memory_size - (offset + op_size - 1)
                if (need_spectre_r11) {
                    if (!r11_has_ctx) {
                        try output.append(.{
                            .kind = .load_mem,
                            .rd = @backingInt(X64Reg.r11),
                            .rn = @backingInt(X64Reg.rbp),
                            .mem_offset = offset_rcx,
                            .op_size = 64,
                        });
                        r11_has_ctx = true;
                    }
                    try output.append(.{
                        .kind = .load_mem,
                        .rd = @backingInt(X64Reg.r9),
                        .rn = @backingInt(X64Reg.r11),
                        .mem_offset = mem_offs.size_off,
                        .op_size = 64,
                    });
                    if (total_constant_opt) |tc| {
                        if (tc > 1 and tc - 1 <= @import("std").math.maxInt(i32)) {
                            try output.append(.{
                                .kind = .sub_imm,
                                .rd = @backingInt(X64Reg.r9),
                                .imm = @intCast(tc - 1),
                                .op_size = 64,
                            });
                        }
                    }
                    var spectre_cmp_reg = effective_index;
                    if (active_sib_scale != 0) {
                        const r11 = @backingInt(X64Reg.r11);
                        try output.append(.{ .kind = .mov_reg, .rd = r11, .rn = effective_index, .op_size = if (cfg.is_mem64) 64 else 32 });
                        var s: u2 = 0;
                        while (s < active_sib_scale) : (s += 1) {
                            try output.append(.{ .kind = .add_reg, .rd = r11, .rm = r11, .op_size = if (cfg.is_mem64) 64 else 32 });
                        }
                        spectre_cmp_reg = r11;
                        r11_has_ctx = false;
                    }
                    try output.append(.{
                        .kind = .cmp_reg,
                        .rd = spectre_cmp_reg,
                        .rm = @backingInt(X64Reg.r9),
                        .op_size = 64,
                    });
                    try output.append(.{
                        .kind = .sbb_reg,
                        .rd = @backingInt(X64Reg.r9),
                        .rm = @backingInt(X64Reg.r9),
                        .op_size = 64,
                    });
                    try output.append(.{
                        .kind = .and_reg,
                        .rd = effective_index,
                        .rm = @backingInt(X64Reg.r9),
                        .op_size = 64,
                    });

                    try output.append(.{ .kind = .lfence });
                }
            }

            if (!r11_has_ctx) {
                try output.append(.{
                    .kind = .load_mem,
                    .rd = @backingInt(X64Reg.r11),
                    .rn = @backingInt(X64Reg.rbp),
                    .mem_offset = offset_rcx,
                    .op_size = 64,
                });
            }
            try output.append(.{
                .kind = .load_mem,
                .rd = @backingInt(X64Reg.r11),
                .rn = @backingInt(X64Reg.r11),
                .mem_offset = mem_offs.base_off,
                .op_size = 64,
            });

            const mach_kind: MachInstrKind = if (is_load) switch (instr.op) {
                .i32_load => .load_mem,
                .i64_load => .load_mem,
                .atomic_load => .atomic_load_mem,
                .atomic_load8_u => .atomic_load_mem8_u,
                .atomic_load16_u => .atomic_load_mem16_u,
                .atomic_load32_u => .atomic_load_mem32_u,
                .f32_load => .f_load,
                .f64_load => .f_load,
                .i32_load8_s => .load_mem8_s,
                .i32_load8_u => .load_mem8_u,
                .i32_load16_s => .load_mem16_s,
                .i32_load16_u => .load_mem16_u,
                .i64_load8_s => .load_mem8_s,
                .i64_load8_u => .load_mem8_u,
                .i64_load16_s => .load_mem16_s,
                .i64_load16_u => .load_mem16_u,
                .i64_load32_s => .load_mem32_s,
                .i64_load32_u => .load_mem32_u,
                else => unreachable,
            } else if (is_rmw) switch (instr.op) {
                .atomic_rmw_add => .atomic_rmw_add_mem,
                .atomic_rmw8_add_u => .atomic_rmw8_add_u_mem,
                .atomic_rmw16_add_u => .atomic_rmw16_add_u_mem,
                .atomic_rmw32_add_u => .atomic_rmw32_add_u_mem,
                else => unreachable,
            } else switch (instr.op) {
                .i32_store => .store_mem,
                .i64_store => .store_mem,
                .atomic_store => .atomic_store_mem,
                .atomic_store8 => .atomic_store_mem8,
                .atomic_store16 => .atomic_store_mem16,
                .atomic_store32 => .atomic_store_mem32,
                .f32_store => .f_store,
                .f64_store => .f_store,
                .i32_store8 => .store_mem8,
                .i32_store16 => .store_mem16,
                .i64_store8 => .store_mem8,
                .i64_store16 => .store_mem16,
                .i64_store32 => .store_mem32,
                else => unreachable,
            };

            const op_size: u8 = switch (instr.op) {
                .i64_load, .i64_store, .f64_load, .f64_store => 64,
                .atomic_load, .atomic_store, .atomic_rmw_add => @intCast(atomic_bytes * 8),
                .atomic_load8_u, .atomic_store8, .atomic_rmw8_add_u => 8,
                .atomic_load16_u, .atomic_store16, .atomic_rmw16_add_u => 16,
                .atomic_load32_u, .atomic_store32, .atomic_rmw32_add_u => 32,
                else => 32,
            };

            var final_index_reg = effective_index;
            var final_scale = active_sib_scale;
            if (offset > 0x7FFFFFFF) {
                var s: u2 = 0;
                while (s < active_sib_scale) : (s += 1) {
                    try output.append(.{
                        .kind = .add_reg,
                        .rd = effective_index,
                        .rm = effective_index,
                        .op_size = if (cfg.is_mem64) 64 else 32,
                    });
                }
                final_scale = 0;
                try output.append(.{
                    .kind = .mov_imm64,
                    .rd = @backingInt(X64Reg.r9),
                    .imm = @bitCast(offset),
                    .op_size = 64,
                });
                try output.append(.{
                    .kind = .add_reg,
                    .rd = @backingInt(X64Reg.r9),
                    .rm = effective_index,
                    .op_size = 64,
                });
                final_index_reg = @backingInt(X64Reg.r9);
            }

            const disp32: i32 = if (offset > 0x7FFFFFFF) 0 else @intCast(offset);

            if (is_imm_val) {
                const imm_val: i64 = switch (instr.src2) {
                    .imm_i32 => |v| v,
                    .imm_i64 => |v| v,
                    .imm_f32 => |f| @as(i64, @as(u32, @bitCast(f))),
                    .imm_f64 => |f| @bitCast(f),
                    else => 0,
                };
                // Use R9 if final_index_reg is R10, otherwise R10
                const store_val_reg = if (final_index_reg == @backingInt(X64Reg.r10)) @backingInt(X64Reg.r9) else @backingInt(X64Reg.r10);
                try output.append(.{
                    .kind = if (op_size == 64) .mov_imm64 else .mov_imm,
                    .rd = store_val_reg,
                    .imm = imm_val,
                    .op_size = if (op_size == 64) 64 else 32,
                });
                try output.append(.{
                    .kind = mach_kind,
                    .rd = store_val_reg,
                    .rn = @backingInt(X64Reg.r11),
                    .rm = final_index_reg,
                    .has_index = true,
                    .scale = final_scale,
                    .mem_offset = disp32,
                    .op_size = op_size,
                });
                if (is_scalar_store) {
                    try output.append(.{
                        .kind = .mark_dirty_page,
                        .rn = final_index_reg,
                        .scale = final_scale,
                        .mem_offset = disp32,
                        .op_size = @intCast(op_size_bytes),
                        .imm = instr.mem_idx,
                    });
                }
                return true;
            }

            const rmw_spilled = is_rmw and (x64_mem.operandSpilled(instr.dst, reg_map) or x64_mem.operandSpilled(instr.src2, reg_map));
            if (is_rmw) {
                if (rmw_spilled) {
                    // r9 carries the addend (loaded below) and the
                    // destination, so the final index moves to r10:
                    // fold the scale into the effective index and
                    // copy it over.
                    if (final_index_reg != @backingInt(X64Reg.r10)) {
                        var s: u2 = 0;
                        while (s < final_scale) : (s += 1) {
                            try output.append(.{
                                .kind = .add_reg,
                                .rd = final_index_reg,
                                .rm = final_index_reg,
                                .op_size = if (cfg.is_mem64) 64 else 32,
                            });
                        }
                        final_scale = 0;
                        try output.append(.{
                            .kind = .mov_reg,
                            .rd = @backingInt(X64Reg.r10),
                            .rn = final_index_reg,
                            .op_size = 64,
                        });
                        final_index_reg = @backingInt(X64Reg.r10);
                    }
                } else if (final_index_reg != @backingInt(X64Reg.r9)) {
                    var s: u2 = 0;
                    while (s < final_scale) : (s += 1) {
                        try output.append(.{
                            .kind = .add_reg,
                            .rd = final_index_reg,
                            .rm = final_index_reg,
                            .op_size = if (cfg.is_mem64) 64 else 32,
                        });
                    }
                    final_scale = 0;
                    try output.append(.{
                        .kind = .mov_reg,
                        .rd = @backingInt(X64Reg.r9),
                        .rn = final_index_reg,
                        .op_size = 64,
                    });
                    final_index_reg = @backingInt(X64Reg.r9);
                }
                var rmw_val = if (instr.src2 == .vreg) resolveReg(instr.src2, reg_map) else @backingInt(X64Reg.r10);
                if (rmw_spilled and instr.src2 != .vreg) {
                    // The immediate addend cannot share r10 with the
                    // staged index; stage it in r9 instead.
                    rmw_val = @backingInt(X64Reg.r9);
                }
                if (instr.src2 != .vreg) {
                    const imm_val: i64 = switch (instr.src2) {
                        .imm_i32 => |v| v,
                        .imm_i64 => |v| v,
                        else => 0,
                    };
                    try output.append(.{ .kind = .mov_imm64, .rd = rmw_val, .imm = imm_val, .op_size = 64 });
                }
                if (x64_mem.operandSpilled(instr.src2, reg_map)) {
                    try x64_mem.loadSpilledInto(output, instr.src2, reg_map, num_locals, x64_mem.DST_SCRATCH);
                }
                try output.append(.{
                    .kind = .mov_reg,
                    .rd = target_reg,
                    .rn = rmw_val,
                    .op_size = if (op_size == 64) 64 else 32,
                });
            }

            var access_rd = target_reg;
            if (!is_load and !is_rmw and x64_mem.operandSpilled(instr.src2, reg_map)) {
                access_rd = if (final_index_reg == @backingInt(X64Reg.r9))
                    @backingInt(X64Reg.r10)
                else
                    @backingInt(X64Reg.r9);
                try x64_mem.loadSpilledInto(output, instr.src2, reg_map, num_locals, access_rd);
            }

            try output.append(.{
                .kind = mach_kind,
                .rd = access_rd,
                .rn = @backingInt(X64Reg.r11),
                .rm = final_index_reg,
                .has_index = true,
                .scale = final_scale,
                .mem_offset = disp32,
                .op_size = op_size,
            });
            if (is_scalar_store) {
                try output.append(.{
                    .kind = .mark_dirty_page,
                    .rn = final_index_reg,
                    .scale = final_scale,
                    .mem_offset = disp32,
                    .op_size = @intCast(op_size_bytes),
                    .imm = instr.mem_idx,
                });
            }
            return true;
        },
        .memory_copy => {
            if (instr.extra <= @import("std").math.maxInt(u16)) {
                try x64_mem.loadSpilledVregInto(output, @intCast(instr.extra), reg_map, num_locals, x64_mem.DST_SCRATCH);
            }
            const dst_addr = scalar.resolveSrc1Reg(instr.src1, reg_map);
            const src_addr = scalar.resolveSrc2Reg(instr.src2, reg_map);
            const len = resolveReg(.{ .vreg = @intCast(instr.extra) }, reg_map);
            try output.append(.{
                .kind = .memory_copy_helper,
                .rd = dst_addr,
                .rn = src_addr,
                .rm = len,
            });
            return true;
        },
        .memory_fill => {
            if (instr.extra <= @import("std").math.maxInt(u16)) {
                try x64_mem.loadSpilledVregInto(output, @intCast(instr.extra), reg_map, num_locals, x64_mem.DST_SCRATCH);
            }
            const dst_addr = scalar.resolveSrc1Reg(instr.src1, reg_map);
            const val = scalar.resolveSrc2Reg(instr.src2, reg_map);
            const len = resolveReg(.{ .vreg = @intCast(instr.extra) }, reg_map);
            try output.append(.{
                .kind = .memory_fill_helper,
                .rd = dst_addr,
                .rn = val,
                .rm = len,
            });
            return true;
        },
        .atomic_fence => {
            // Wasm atomic.fence is sequentially consistent (including StoreLoad),
            // which x86-TSO does not enforce without an explicit full barrier.
            try output.append(.{ .kind = .mfence });
            return true;
        },
        else => return false,
    }
}
