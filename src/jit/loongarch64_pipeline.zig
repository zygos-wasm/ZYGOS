const std = @import("std");
const types = @import("../types.zig");
const module_pkg = @import("../module.zig");
const ir = @import("ir.zig");
const cfg_builder = @import("cfg_builder.zig");
const LinearScanAllocator = @import("reg_alloc.zig").LinearScanAllocator;
const GraphColoringAllocator = @import("ssa/allocator.zig").GraphColoringAllocator;
const la64 = @import("codegen_loongarch64.zig");
const LoongArch64Encoder = la64.LoongArch64Encoder;
const LoongArchReg = la64.LoongArchReg;

fn isLaSpilled(op: ir.IrOperand, reg_map: []const u8) ?u32 {
    if (op == .vreg and op.vreg < reg_map.len) {
        const phys = reg_map[op.vreg];
        if (phys >= LinearScanAllocator.LA64_SPILL_BASE) {
            return @as(u32, phys - LinearScanAllocator.LA64_SPILL_BASE);
        }
    }
    return null;
}

/// Emits LoongArch64 scalar + FP machine instructions for `cfg` using register assignments in `reg_map`.
pub fn selectAndEmitLoongArch64(
    enc: *LoongArch64Encoder,
    cfg: *const ir.ControlFlowGraph,
    reg_map: []const u8,
) !void {
    const has_call = LinearScanAllocator.cfgContainsCall(cfg);
    const frame_size: i12 = if (has_call) 160 else 48;
    if (has_call) {
        try enc.emitAbiTrampolinePrologue(frame_size);
    } else {
        try enc.emitPrologue(frame_size);
    }

    for (cfg.blocks.items) |bb| {
        for (bb.instructions.items) |instr| {
            switch (instr.op) {
                .const_i32, .const_i64 => {
                    const imm32: i32 = if (instr.op == .const_i32) instr.src1.imm_i32 else @truncate(instr.src1.imm_i64);
                    if (isLaSpilled(instr.dst, reg_map)) |slot| {
                        try enc.loadImm32(.t8, imm32);
                        try enc.st_d(.t8, .sp, @intCast(slot * 8));
                    } else {
                        try enc.loadImm32(la64.resolveLaGprReg(instr.dst, reg_map), imm32);
                    }
                },
                .load_local => {
                    const src_g: LoongArchReg = @fromBackingInt(@intCast(4 + @as(u5, @intCast(instr.src1.local & 7))));
                    if (isLaSpilled(instr.dst, reg_map)) |slot| {
                        try enc.st_d(src_g, .sp, @intCast(slot * 8));
                    } else {
                        const dst_g = la64.resolveLaGprReg(instr.dst, reg_map);
                        if (dst_g != src_g) try enc.add_d(dst_g, src_g, .zero);
                    }
                },
                .i32_add, .i64_add, .i32_sub, .i64_sub => {
                    const lhs = if (isLaSpilled(instr.src1, reg_map)) |s1| blk: {
                        try enc.ld_d(.t6, .sp, @intCast(s1 * 8));
                        break :blk LoongArchReg.t6;
                    } else la64.resolveLaGprReg(instr.src1, reg_map);
                    const rhs = if (isLaSpilled(instr.src2, reg_map)) |s2| blk: {
                        try enc.ld_d(.t7, .sp, @intCast(s2 * 8));
                        break :blk LoongArchReg.t7;
                    } else la64.resolveLaGprReg(instr.src2, reg_map);
                    const dst_spilled = isLaSpilled(instr.dst, reg_map);
                    const dst = if (dst_spilled != null) LoongArchReg.t8 else la64.resolveLaGprReg(instr.dst, reg_map);
                    switch (instr.op) {
                        .i32_add => try enc.add_w(dst, lhs, rhs),
                        .i64_add => try enc.add_d(dst, lhs, rhs),
                        .i32_sub => try enc.sub_w(dst, lhs, rhs),
                        .i64_sub => try enc.sub_d(dst, lhs, rhs),
                        else => unreachable,
                    }
                    if (dst_spilled) |slot| try enc.st_d(dst, .sp, @intCast(slot * 8));
                },
                .f64_add, .f64_sub => {
                    const lhs = la64.resolveLaFpReg(instr.src1, reg_map);
                    const rhs = la64.resolveLaFpReg(instr.src2, reg_map);
                    const dst = la64.resolveLaFpReg(instr.dst, reg_map);
                    if (instr.op == .f64_add) try enc.fadd_d(dst, lhs, rhs) else try enc.fsub_d(dst, lhs, rhs);
                },
                .ret => {
                    if (instr.src1 == .vreg) {
                        const phys = if (instr.src1.vreg < reg_map.len) reg_map[instr.src1.vreg] else 4;
                        if (phys >= LinearScanAllocator.LA64_FP_BASE and phys < LinearScanAllocator.LA64_SPILL_BASE) {
                            const fsrc = la64.resolveLaFpReg(instr.src1, reg_map);
                            try enc.movfr2gr_d(.a0, fsrc);
                        } else if (isLaSpilled(instr.src1, reg_map)) |slot| {
                            try enc.ld_d(.a0, .sp, @intCast(slot * 8));
                        } else {
                            const src_g = la64.resolveLaGprReg(instr.src1, reg_map);
                            if (src_g != .a0) try enc.add_d(.a0, src_g, .zero);
                        }
                    }
                },
                else => {},
            }
        }
    }

    if (has_call) {
        try enc.emitAbiTrampolineEpilogue(frame_size);
    } else {
        try enc.emitEpilogue(frame_size);
    }
}

/// End-to-end LoongArch64 scalar+FP function compiler using LP64D register allocation.
pub fn compileFunctionLa64(
    allocator: std.mem.Allocator,
    func_type: types.FuncType,
    body: module_pkg.FuncBody,
    use_graph_coloring: bool,
) ![]u8 {
    var cfg = try cfg_builder.buildCfg(allocator, func_type, body, false, null, false);
    defer cfg.deinit();

    var ls = LinearScanAllocator.init(allocator);
    defer ls.deinit();
    var gc = GraphColoringAllocator.init(allocator);
    defer gc.deinit();

    const reg_map = if (use_graph_coloring)
        try gc.allocateForArch(.loongarch64, &cfg)
    else
        try ls.allocateForArch(.loongarch64, &cfg);

    var enc = LoongArch64Encoder.init(allocator);
    defer enc.deinit();
    try selectAndEmitLoongArch64(&enc, &cfg, reg_map);
    return allocator.dupe(u8, enc.code.items);
}
