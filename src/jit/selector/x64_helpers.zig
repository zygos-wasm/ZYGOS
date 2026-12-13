const std = @import("std");
const builtin = @import("builtin");
const jit = @import("../../jit_impl.zig");
const scalar = @import("scalar.zig");
const x64_mem = @import("x64_mem.zig");
const memory = @import("memory.zig");
const peephole = @import("../peephole_superoptimizer.zig");

const ArrayList = jit.ArrayList;
const IrInstr = jit.IrInstr;
const ControlFlowGraph = jit.ControlFlowGraph;
const X64Reg = scalar.X64Reg;
const MachInstr = scalar.MachInstr;
const resolveReg = scalar.resolveReg;

pub fn computeCalleeSavedRegsX64(
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    has_call_indirect_ic: bool,
    out: *ArrayList(u8),
) !void {
    const callee_saved_regs = if (builtin.os.tag == .windows)
        &[_]u8{
            @backingInt(X64Reg.rbx),
            @backingInt(X64Reg.rsi),
            @backingInt(X64Reg.rdi),
            @backingInt(X64Reg.r12),
            @backingInt(X64Reg.r13),
            @backingInt(X64Reg.r14),
            @backingInt(X64Reg.r15),
        }
    else
        &[_]u8{
            @backingInt(X64Reg.rbx),
            @backingInt(X64Reg.r12),
            @backingInt(X64Reg.r13),
            @backingInt(X64Reg.r14),
            @backingInt(X64Reg.r15),
        };

    for (reg_map) |reg| {
        for (callee_saved_regs) |cs| {
            if (reg == cs) {
                var found = false;
                for (out.items) |existing| {
                    if (existing == cs) {
                        found = true;
                        break;
                    }
                }
                if (!found) try out.append(cs);
                break;
            }
        }
    }

    var needs_ic_saves = has_call_indirect_ic;
    if (!needs_ic_saves) {
        for (cfg.blocks.items) |bb| {
            for (bb.instructions.items) |ins| {
                if (ins.op == .call_indirect) {
                    needs_ic_saves = true;
                    break;
                }
            }
            if (needs_ic_saves) break;
        }
    }

    if (needs_ic_saves) {
        const extra_regs: []const u8 = if (builtin.os.tag == .windows)
            &.{ @backingInt(X64Reg.rbx), @backingInt(X64Reg.rdi), @backingInt(X64Reg.rsi) }
        else
            &.{@backingInt(X64Reg.rbx)};
        for (extra_regs) |cs| {
            var found = false;
            for (out.items) |existing| {
                if (existing == cs) {
                    found = true;
                    break;
                }
            }
            if (!found) try out.append(cs);
        }
    }
}

pub fn tryFuseCiscWindowX64(
    items: []const IrInstr,
    idx: usize,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    num_locals: u32,
    offset_rcx: i32,
    func_idx: u32,
    temp_label_counter: *u32,
    saw_store: *bool,
    output: *ArrayList(MachInstr),
) !?usize {
    const m = peephole.matchCiscWindow(items, idx, cfg.is_mem64) orelse return null;
    switch (m) {
        .sib_mem => |sm| {
            const mem_ins = items[sm.mem_idx];
            if (x64_mem.operandSpilled(mem_ins.dst, reg_map) or
                x64_mem.operandSpilled(mem_ins.src1, reg_map) or
                x64_mem.operandSpilled(mem_ins.src2, reg_map) or
                (sm.base_vreg != null and x64_mem.vregSpilled(sm.base_vreg.?, reg_map)) or
                x64_mem.vregSpilled(sm.idx_vreg, reg_map))
            {
                return null;
            }
        },
        .sib_lea => |sl| {
            if (x64_mem.vregSpilled(sl.dst_vreg, reg_map) or
                x64_mem.vregSpilled(sl.base_vreg, reg_map) or
                x64_mem.vregSpilled(sl.idx_vreg, reg_map))
            {
                return null;
            }
        },
    }
    switch (m) {
        .sib_mem => |sm| {
            const mem_ins = items[sm.mem_idx];
            const is_load = !peephole.isScalarMemStore(mem_ins.op);
            if (sm.local_idx) |loc| {
                const neg_off = -@as(i32, @intCast(try std.math.mul(u32, try std.math.add(u32, loc, 1), 8)));
                try output.append(.{
                    .kind = .load_mem,
                    .rd = @backingInt(X64Reg.r10),
                    .rn = @backingInt(X64Reg.rbp),
                    .mem_offset = neg_off,
                    .op_size = 64,
                });
            }
            if (cfg.spectre_mitigation and saw_store.* and is_load and mem_ins.skip_bounds_check) {
                try output.append(.{ .kind = .lfence });
            }
            const ov = memory.SibAddrOverride{
                .base_reg = if (sm.base_vreg) |bv| resolveReg(.{ .vreg = bv }, reg_map) else null,
                .index_reg = if (sm.local_idx != null) @backingInt(X64Reg.r10) else resolveReg(.{ .vreg = sm.idx_vreg }, reg_map),
                .scale = sm.scale,
                .imm_disp = sm.imm_disp,
            };
            if (try memory.selectMemoryX64WithSib(mem_ins, cfg, reg_map, num_locals, offset_rcx, func_idx, temp_label_counter, ov, output)) {
                if (!is_load) saw_store.* = true;
                return sm.consumed;
            }
            return null;
        },
        .sib_lea => |sl| {
            try output.append(.{
                .kind = .lea,
                .rd = resolveReg(.{ .vreg = sl.dst_vreg }, reg_map),
                .rn = resolveReg(.{ .vreg = sl.base_vreg }, reg_map),
                .rm = resolveReg(.{ .vreg = sl.idx_vreg }, reg_map),
                .has_index = true,
                .scale = sl.scale,
                .op_size = if (sl.is64) 64 else 32,
            });
            return sl.consumed;
        },
    }
}
