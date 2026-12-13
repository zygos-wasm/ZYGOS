//! x86_64 selection for the wasmfx (stack switching) `.other`
//! family and the operand materialization helper the control/GC
//! selectors share. Extracted from control.zig (section 8 file
//! split); the emitted sequences are unchanged.

const jit = @import("../../jit_impl.zig");
const ArrayList = jit.ArrayList;
const IrInstr = jit.IrInstr;
const ControlFlowGraph = jit.ControlFlowGraph;

const scalar = @import("scalar.zig");
const x64_mem = @import("x64_mem.zig");
const X64Reg = scalar.X64Reg;
const MachInstr = scalar.MachInstr;
const resolveReg = scalar.resolveReg;

/// Materializes an operand for a helper call: a vreg in a
/// register stays, an immediate or a spilled vreg resolves to
/// the scratch of its position (the caller loads the slot there
/// first).
pub fn x64MaterializeReg(op: jit.IrOperand, reg_map: []const u8, is_src1: bool) u8 {
    return switch (op) {
        .vreg => |v| if (v < reg_map.len and !x64_mem.isSpillTag(reg_map[v]))
            reg_map[v]
        else if (is_src1)
            @backingInt(X64Reg.r10)
        else
            @backingInt(X64Reg.r11),
        else => if (is_src1) @backingInt(X64Reg.r10) else @backingInt(X64Reg.r11),
    };
}

pub fn selectWasmfxX64(
    instr: IrInstr,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    output: *ArrayList(MachInstr),
) !bool {
    const IrOtherTag = @import("mach.zig").IrOtherTag;
    if (instr.alignment >= IrOtherTag.wasmfx_cont_new and instr.alignment <= IrOtherTag.wasmfx_switch) {
        if (x64_mem.operandSpilled(instr.dst, reg_map) or
            x64_mem.operandSpilled(instr.src1, reg_map) or
            (instr.arg_len > 0 and instr.arg_start < cfg.extra_args.items.len and
                x64_mem.vregSpilled(cfg.extra_args.items[instr.arg_start], reg_map)))
        {
            return false;
        }
    }
    switch (instr.alignment) {
        IrOtherTag.wasmfx_cont_new => {
            const dst = if (instr.dst == .none) @backingInt(X64Reg.rax) else resolveReg(instr.dst, reg_map);
            const rn = if (instr.src1 != .none) x64MaterializeReg(instr.src1, reg_map, true) else @backingInt(X64Reg.r10);
            try output.append(.{ .kind = .wasmfx_cont_new, .rd = dst, .rn = rn, .imm = @intCast(instr.extra) });
            return true;
        },
        IrOtherTag.wasmfx_cont_bind => {
            const dst = if (instr.dst == .none) @backingInt(X64Reg.rax) else resolveReg(instr.dst, reg_map);
            const rn = if (instr.src1 != .none) x64MaterializeReg(instr.src1, reg_map, true) else @backingInt(X64Reg.r10);
            const bound_reg: u8 = if (instr.arg_len > 0 and instr.arg_start < cfg.extra_args.items.len)
                resolveReg(.{ .vreg = cfg.extra_args.items[instr.arg_start] }, reg_map)
            else
                @backingInt(X64Reg.r11);
            try output.append(.{ .kind = .wasmfx_cont_bind, .rd = dst, .rn = rn, .rm = bound_reg, .imm = @bitCast(instr.extra) });
            return true;
        },
        IrOtherTag.wasmfx_suspend => {
            const dst = if (instr.dst == .none) @backingInt(X64Reg.rax) else resolveReg(instr.dst, reg_map);
            const rn = if (instr.src1 != .none) x64MaterializeReg(instr.src1, reg_map, true) else @backingInt(X64Reg.r10);
            try output.append(.{
                .kind = .wasmfx_suspend,
                .rd = dst,
                .rn = rn,
                .has_index = (instr.src1 != .none),
                .op_size = if (instr.dst != .none) 64 else 0,
                .imm = @intCast(instr.extra),
            });
            return true;
        },
        IrOtherTag.wasmfx_resume, IrOtherTag.wasmfx_resume_throw, IrOtherTag.wasmfx_resume_throw_ref => {
            const dst = if (instr.dst == .none) @backingInt(X64Reg.rax) else resolveReg(instr.dst, reg_map);
            const rn = if (instr.src1 != .none) x64MaterializeReg(instr.src1, reg_map, true) else @backingInt(X64Reg.r10);
            try output.append(.{
                .kind = .wasmfx_resume,
                .rd = dst,
                .rn = rn,
                .op_size = if (instr.dst != .none) 64 else 0,
                .imm = @intCast(instr.extra),
            });
            return true;
        },
        IrOtherTag.wasmfx_switch => {
            const dst = if (instr.dst == .none) @backingInt(X64Reg.rax) else resolveReg(instr.dst, reg_map);
            const rn = if (instr.src1 != .none) x64MaterializeReg(instr.src1, reg_map, true) else @backingInt(X64Reg.r10);
            const arg_reg: u8 = if (instr.arg_len > 0 and instr.arg_start < cfg.extra_args.items.len)
                resolveReg(.{ .vreg = cfg.extra_args.items[instr.arg_start] }, reg_map)
            else
                @backingInt(X64Reg.r11);
            try output.append(.{
                .kind = .wasmfx_switch,
                .rd = dst,
                .rn = rn,
                .rm = arg_reg,
                .op_size = if (instr.dst != .none) 64 else 0,
                .imm = @bitCast(instr.extra),
            });
            return true;
        },
        else => return false,
    }
}
