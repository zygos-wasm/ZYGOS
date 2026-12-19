const builtin = @import("builtin");
const std = @import("std");
const jit = @import("../../jit_impl.zig");
const MachInstr = jit.MachInstr;
const X64Reg = jit.X64Reg;
const X64Encoder = @import("encoder.zig").X64Encoder;
const emitFloatGpMove = @import("registers.zig").emitFloatGpMove;

pub fn emitPgoBranchInstrumentation(self: *X64Encoder, instr: MachInstr) !void {
    const pgo = self.pgo_profiler orelse return;
    const pgo_mod = @import("../pgo_profiler.zig");
    comptime {
        if (@offsetOf(pgo_mod.PgoBranchCounter, "true_count") != 0 or
            @offsetOf(pgo_mod.PgoBranchCounter, "false_count") != 8)
        {
            @compileError("PgoBranchCounter layout mismatch for inline PGO emission");
        }
    }

    const block_id: u32 = @bitCast(instr.mem_offset);
    var branch_wasm_pc: u32 = std.math.maxInt(u32);
    if (self.cfg) |cfg_ptr| {
        for (cfg_ptr.blocks.items) |bb_item| {
            if (bb_item.id == block_id) {
                if (bb_item.instructions.items.len > 0) {
                    branch_wasm_pc = bb_item.instructions.items[bb_item.instructions.items.len - 1].wasm_pc;
                }
                break;
            }
        }
    }

    const pair = try pgo.ensureBranchPair(self.func_idx, block_id, branch_wasm_pc);
    const blk_addr: u64 = @intFromPtr(pair.blk);
    const pc_addr: ?u64 = if (pair.pc) |pc_c| @intFromPtr(pc_c) else null;

    const r10 = @backingInt(X64Reg.r10);
    const r11 = @backingInt(X64Reg.r11);

    // Preserve r10, r11, and EFLAGS cleanly with zero C-ABI calls or mutex contention
    try self.emit(0x9C); // pushfq
    try self.emitSlice(&[_]u8{ 0x41, 0x52, 0x41, 0x53 }); // push r10, r11

    // mov r10d, 0; set<eff_cc> r10b (neither instruction alters EFLAGS)
    try self.emitSlice(&[_]u8{ 0x41, 0xBA, 0x00, 0x00, 0x00, 0x00 });
    const raw_cc: u8 = @intCast(instr.imm & 0x0F);
    const eff_cc: u8 = @as(u8, 0x90) | (raw_cc ^ @as(u8, if (instr.scale != 0) 1 else 0));
    try self.emitSlice(&[_]u8{ 0x41, 0x0F, eff_cc, 0xC2 });
    try self.emitSlice(&[_]u8{ 0x41, 0xC1, 0xE2, 0x03 }); // shl r10d, 3
    try self.emitSlice(&[_]u8{ 0x41, 0x83, 0xF2, 0x08 }); // xor r10d, 8 -> 0 if taken else 8

    if (!self.pgo_pc_only) {
        try self.emitMovImm(r11, @bitCast(blk_addr), 64);
        try self.emitSlice(&[_]u8{ 0xF0, 0x4B, 0x83, 0x04, 0x13, 0x01 }); // lock add qword [r11+r10], 1
    }
    if (pc_addr) |pa| {
        try self.emitMovImm(r11, @bitCast(pa), 64);
        try self.emitSlice(&[_]u8{ 0xF0, 0x4B, 0x83, 0x04, 0x13, 0x01 }); // lock add qword [r11+r10], 1
    } else if (self.pgo_pc_only) {
        try self.emitMovImm(r11, @bitCast(blk_addr), 64);
        try self.emitSlice(&[_]u8{ 0xF0, 0x4B, 0x83, 0x04, 0x13, 0x01 });
    }
    _ = r10;

    try self.emitSlice(&[_]u8{ 0x41, 0x5B, 0x41, 0x5A }); // pop r11, r10
    try self.emit(0x9D); // popfq
}

/// Emits the block-entry increment for JIT coverage at a block label:
/// a fixed 21-byte sequence (pushfq, push r11, load the counter
/// address, one locked add, pop r11, popfq) that preserves every
/// register and the flags, mirroring the PGO branch instrumentation.
/// With no coverage generator wired, or for a label that names no
/// registered block (internal labels share the label namespace),
/// nothing is emitted, so the code is unchanged.
pub fn emitCoverageBlockEntry(self: *X64Encoder, block_id: u32) !void {
    const cov = self.coverage_generator orelse return;
    const cov_mod = @import("../coverage.zig");
    comptime {
        if (@offsetOf(cov_mod.BlockHitCounter, "hits") != 0 or
            @offsetOf(std.atomic.Value(u64), "raw") != 0)
        {
            @compileError("BlockHitCounter layout mismatch for inline coverage emission");
        }
    }
    const counter = cov.counterFor(self.func_idx, block_id) orelse return;
    const addr: u64 = @intFromPtr(counter);
    const r11 = @backingInt(X64Reg.r11);

    try self.emit(0x9C); // pushfq
    try self.emitSlice(&[_]u8{ 0x41, 0x53 }); // push r11
    try self.emitMovImm(r11, @bitCast(addr), 64);
    try self.emitSlice(&[_]u8{ 0xF0, 0x49, 0x83, 0x03, 0x01 }); // lock add qword [r11], 1
    try self.emitSlice(&[_]u8{ 0x41, 0x5B }); // pop r11
    try self.emit(0x9D); // popfq
}

pub fn emitConvOp(self: *X64Encoder, instr: MachInstr) !void {
    const r10 = @backingInt(X64Reg.r10);
    const r11 = @backingInt(X64Reg.r11);
    switch (instr.imm) {
        0 => try self.emitMovRegReg(instr.rd, instr.rn, 32),
        1 => {
            try self.emit(0xF3);
            try self.emitRex(false, 0, 0, instr.rn);
            try self.emitSlice(&[_]u8{ 0x0F, 0x2A });
            try self.emitModRM(3, 0, @intCast(instr.rn & 7));
            try emitFloatGpMove(self, instr.rd, 0, false, false);
        },
        2 => {
            try self.emitMovRegReg(r10, instr.rn, 32);
            try self.emitSlice(&[_]u8{ 0xF3, 0x49, 0x0F, 0x2A, 0xC2 });
            try emitFloatGpMove(self, instr.rd, 0, false, false);
        },
        3 => {
            try self.emit(0xF2);
            try self.emitRex(false, 0, 0, instr.rn);
            try self.emitSlice(&[_]u8{ 0x0F, 0x2A });
            try self.emitModRM(3, 0, @intCast(instr.rn & 7));
            try emitFloatGpMove(self, instr.rd, 0, true, false);
        },
        4 => {
            try self.emitMovRegReg(r10, instr.rn, 32);
            try self.emitSlice(&[_]u8{ 0xF2, 0x49, 0x0F, 0x2A, 0xC2 });
            try emitFloatGpMove(self, instr.rd, 0, true, false);
        },
        5 => {
            try self.emit(0xF3);
            try self.emitRex(true, 0, 0, instr.rn);
            try self.emitSlice(&[_]u8{ 0x0F, 0x2A });
            try self.emitModRM(3, 0, @intCast(instr.rn & 7));
            try emitFloatGpMove(self, instr.rd, 0, false, false);
        },
        7 => {
            try self.emit(0xF2);
            try self.emitRex(true, 0, 0, instr.rn);
            try self.emitSlice(&[_]u8{ 0x0F, 0x2A });
            try self.emitModRM(3, 0, @intCast(instr.rn & 7));
            try emitFloatGpMove(self, instr.rd, 0, true, false);
        },
        9 => {
            try emitFloatGpMove(self, instr.rn, 0, false, true);
            try self.emitSlice(&[_]u8{ 0xF3, 0x0F, 0x5A, 0xC0 });
            try emitFloatGpMove(self, instr.rd, 0, true, false);
        },
        10 => {
            try emitFloatGpMove(self, instr.rn, 0, true, true);
            try self.emitSlice(&[_]u8{ 0xF2, 0x0F, 0x5A, 0xC0 });
            try emitFloatGpMove(self, instr.rd, 0, false, false);
        },
        11, 13 => {
            const is64 = (instr.imm == 13);
            try emitFloatGpMove(self, instr.rn, 0, is64, true);
            try self.emitSlice(&[_]u8{ if (is64) 0xF2 else 0xF3, 0x44, 0x0F, 0x2C, 0xD0 });
            try self.emitSlice(&[_]u8{ 0x41, 0x81, 0xFA, 0x00, 0x00, 0x00, 0x80 });
            try self.emitSlice(&[_]u8{ 0x75, 0x00 });
            const jnz_ok = self.code.items.len - 1;
            const lo_bits: i64 = if (is64) @bitCast(@as(u64, 0xC1E00000_00200000)) else @as(i64, @as(u32, 0xCF000000));
            try self.emitMovImm(r11, lo_bits, if (is64) 64 else 32);
            try emitFloatGpMove(self, r11, 1, is64, true);
            if (is64) try self.emit(0x66);
            try self.emitSlice(&[_]u8{ 0x0F, 0x2E, 0xC1 });
            try self.emitSlice(&[_]u8{ if (is64) 0x77 else 0x73, 0x00 });
            const j_hi = self.code.items.len - 1;
            const trap_start = self.code.items.len;
            if (builtin.os.tag == .windows) try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, 0x20 });
            try self.emitMovImm(r11, @intCast(@intFromPtr(&jit.triggerIntOverflowTrap)), 64);
            try self.emitSlice(&[_]u8{ 0x41, 0xFF, 0xD3 });
            const check_hi_pos = self.code.items.len;
            self.code.items[j_hi] = @intCast(check_hi_pos - (j_hi + 1));
            const hi_bits: i64 = if (is64) @bitCast(@as(u64, 0x41E00000_00000000)) else @as(i64, @as(u32, 0x4F000000));
            try self.emitMovImm(r11, hi_bits, if (is64) 64 else 32);
            try emitFloatGpMove(self, r11, 1, is64, true);
            if (is64) try self.emit(0x66);
            try self.emitSlice(&[_]u8{ 0x0F, 0x2E, 0xC1 });
            const back_rel: i8 = @intCast(@as(isize, @intCast(trap_start)) - @as(isize, @intCast(self.code.items.len + 2)));
            try self.emitSlice(&[_]u8{ 0x73, @bitCast(back_rel) });
            self.code.items[jnz_ok] = @intCast(self.code.items.len - (jnz_ok + 1));
            try self.emitMovRegReg(instr.rd, r10, 32);
        },
        else => return error.UnsupportedInstruction,
    }
}
