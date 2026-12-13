//! x64_mem.zig - x86_64 spill-slot materialization for the JIT
//! instruction selector.
//!
//! The register allocators mark a spilled virtual register with the
//! tag 0x80|slot in the register map, the same convention the
//! dual-bank architectures (riscv64, loongarch64) already run in
//! production (see riscv64_mem.zig). A spilled value lives in a frame
//! slot at [rbp - (num_locals + 2 + slot) * 8]; the prologue reserves
//! the slots whenever the encoder is told the spill count.
//!
//! The x86_64 selector resolves operands through three scratch
//! registers that sit outside every allocation pool: r9 for a
//! destination, r10 for the first source and r11 for the second
//! source (the same staging registers the selector already uses for
//! immediates). A spilled operand is loaded from its slot into the
//! scratch its position resolves to, and a spilled destination is
//! stored back from r9 after the instruction's own machine
//! instructions run. The store must follow every definition, so at
//! any point between two machine instructions the slot holds the
//! current value; the deopt reader relies on that invariant.
//!
//! v128 values never spill in this version: their home is a pool
//! slot addressed through a general register, a representation the
//! spill formula does not describe. computeV128Vregs over-approximates
//! the set of vregs that may carry a v128 value by propagating from
//! the v128-producing instructions along def/use edges; the selector
//! refuses a function whose allocation spills one of them, exactly
//! the refusal every spilled function met before this support.

const std = @import("std");
const jit = @import("../../jit_impl.zig");
const scalar = @import("scalar.zig");
const mach = @import("mach.zig");

const ArrayList = jit.ArrayList;
const IrOperand = jit.IrOperand;
const IrInstr = jit.IrInstr;
const ControlFlowGraph = jit.ControlFlowGraph;
const MachInstr = scalar.MachInstr;
const X64Reg = scalar.X64Reg;
const IrOtherTag = mach.IrOtherTag;

pub const X64_SPILL_BASE: u8 = 0x80;
pub const DST_SCRATCH: u8 = @backingInt(X64Reg.r9);
pub const SRC1_SCRATCH: u8 = @backingInt(X64Reg.r10);
pub const SRC2_SCRATCH: u8 = @backingInt(X64Reg.r11);

pub fn isSpillTag(phys_reg: u8) bool {
    return phys_reg >= X64_SPILL_BASE;
}

/// Frame offset of a spill slot, mirroring the formula the riscv64
/// prologue, the GC root translation and the deopt reader share.
pub fn spillSlotOffset(num_locals: u32, phys_reg: u8) i32 {
    const slot_idx: u32 = @intCast(phys_reg - X64_SPILL_BASE);
    return -@as(i32, @intCast((num_locals + 2 + slot_idx) * 8));
}

/// The raw register-map entry of a vreg operand, or null when the
/// operand is not a vreg covered by the map.
pub fn rawReg(op: IrOperand, reg_map: []const u8) ?u8 {
    return switch (op) {
        .vreg => |v| if (v < reg_map.len) reg_map[v] else null,
        else => null,
    };
}

pub fn operandSpilled(op: IrOperand, reg_map: []const u8) bool {
    const raw = rawReg(op, reg_map) orelse return false;
    return isSpillTag(raw);
}

pub fn vregSpilled(v: u16, reg_map: []const u8) bool {
    return v < reg_map.len and isSpillTag(reg_map[v]);
}

pub fn anySpilled(reg_map: []const u8) bool {
    for (reg_map) |reg| {
        if (isSpillTag(reg)) return true;
    }
    return false;
}

/// Emits a load of a spilled operand's slot into `scratch`. Emits
/// nothing when the operand is not a spilled vreg.
pub fn loadSpilledInto(
    output: *ArrayList(MachInstr),
    op: IrOperand,
    reg_map: []const u8,
    num_locals: u32,
    scratch: u8,
) !void {
    const raw = rawReg(op, reg_map) orelse return;
    if (!isSpillTag(raw)) return;
    try output.append(.{
        .kind = .load_mem,
        .rd = scratch,
        .rn = @backingInt(X64Reg.rbp),
        .mem_offset = spillSlotOffset(num_locals, raw),
        .op_size = 64,
    });
}

/// Emits a load of a spilled vreg's slot into `scratch`, by vreg id.
pub fn loadSpilledVregInto(
    output: *ArrayList(MachInstr),
    v: u16,
    reg_map: []const u8,
    num_locals: u32,
    scratch: u8,
) !void {
    return loadSpilledInto(output, .{ .vreg = v }, reg_map, num_locals, scratch);
}

/// Stores `written_reg` back into the destination's spill slot when
/// the destination operand is a spilled vreg. Mirrors
/// riscv64_mem.storeIfSpilled with the x86_64 frame pointer.
pub fn storeIfSpilledX64(
    output: *ArrayList(MachInstr),
    dst_op: IrOperand,
    reg_map: []const u8,
    num_locals: u32,
    written_reg: u8,
) !void {
    const raw = rawReg(dst_op, reg_map) orelse return;
    if (!isSpillTag(raw)) return;
    try output.append(.{
        .kind = .store_mem,
        .rd = written_reg,
        .rn = @backingInt(X64Reg.rbp),
        .mem_offset = spillSlotOffset(num_locals, raw),
        .op_size = 64,
    });
}

/// True when the instruction's `extra` field carries one more vreg
/// operand. Mirrors the convention of gc_liveness.zig and of the
/// linear scan allocator, which read the same operand.
fn hasExtraVreg(op: jit.IrOpcode) bool {
    return switch (op) {
        .atomic_wait32, .select, .memory_copy, .memory_fill, .f32_fma, .f64_fma, .array_set, .gc_array_set, .simd_f32x4_fma => true,
        else => false,
    };
}

/// True when the instruction produces a v128 value in its
/// destination. The `.other` SIMD family carries 0xFD-prefixed tags;
/// trunc_sat (0xFC00) is scalar and stays out.
fn producesV128(instr: IrInstr) bool {
    return switch (instr.op) {
        .simd_v128_load,
        .simd_v128_const,
        .simd_i8x16_add,
        .simd_v128_and,
        .simd_v128_or,
        .simd_v128_xor,
        .simd_v128_not,
        .simd_f32x4_fma,
        .avx512_vpternlogd,
        .avx512_vpopcntdq,
        .avx512_vpmaddwd,
        => true,
        .other => (instr.alignment & 0xFF00) == 0xFD00,
        else => false,
    };
}

/// Over-approximating set of the vregs that may carry a v128 value:
/// the destinations of v128-producing instructions, closed under
/// def/use propagation (copies, locals, selects, calls and their
/// argument lists share the value, so they share the set). The
/// caller frees the returned slice.
pub fn computeV128Vregs(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
) ![]bool {
    var max_vreg: usize = cfg.next_vreg;
    for (cfg.blocks.items) |bb| {
        for (bb.instructions.items) |instr| {
            for ([_]IrOperand{ instr.dst, instr.src1, instr.src2 }) |op| {
                if (op == .vreg) max_vreg = @max(max_vreg, @as(usize, op.vreg) + 1);
            }
            if (hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16)) {
                max_vreg = @max(max_vreg, @as(usize, @intCast(instr.extra)) + 1);
            }
            if (instr.arg_len > 0) {
                const end_idx = @min(cfg.extra_args.items.len, instr.arg_start + instr.arg_len);
                if (instr.arg_start < end_idx) {
                    for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
                        max_vreg = @max(max_vreg, @as(usize, ev) + 1);
                    }
                }
            }
        }
    }
    const set = try allocator.alloc(bool, max_vreg);
    @memset(set, false);
    for (cfg.blocks.items) |bb| {
        for (bb.instructions.items) |instr| {
            if (producesV128(instr) and instr.dst == .vreg) {
                set[instr.dst.vreg] = true;
            }
        }
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (cfg.blocks.items) |bb| {
            for (bb.instructions.items) |instr| {
                var any = false;
                for ([_]IrOperand{ instr.dst, instr.src1, instr.src2 }) |op| {
                    if (op == .vreg and set[op.vreg]) any = true;
                }
                if (hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16) and set[@intCast(instr.extra)]) any = true;
                if (instr.arg_len > 0) {
                    const end_idx = @min(cfg.extra_args.items.len, instr.arg_start + instr.arg_len);
                    if (instr.arg_start < end_idx) {
                        for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
                            if (set[ev]) any = true;
                        }
                    }
                }
                if (!any) continue;
                for ([_]IrOperand{ instr.dst, instr.src1, instr.src2 }) |op| {
                    if (op == .vreg and !set[op.vreg]) {
                        set[op.vreg] = true;
                        changed = true;
                    }
                }
                if (hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16) and !set[@intCast(instr.extra)]) {
                    set[@intCast(instr.extra)] = true;
                    changed = true;
                }
                if (instr.arg_len > 0) {
                    const end_idx = @min(cfg.extra_args.items.len, instr.arg_start + instr.arg_len);
                    if (instr.arg_start < end_idx) {
                        for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
                            if (!set[ev]) {
                                set[ev] = true;
                                changed = true;
                            }
                        }
                    }
                }
            }
        }
    }
    return set;
}

/// True when a spilled vreg may carry a v128 value: the function
/// must keep refusing compilation, as every spilled function did
/// before spill support.
pub fn spillsV128Vreg(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
) !bool {
    if (!anySpilled(reg_map)) return false;
    const set = try computeV128Vregs(allocator, cfg);
    defer allocator.free(set);
    for (reg_map, 0..) |reg, v| {
        if (isSpillTag(reg) and v < set.len and set[v]) return true;
    }
    return false;
}
