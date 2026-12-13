const std = @import("std");
const builtin = @import("builtin");
const jit = @import("../jit_impl.zig");
const ArrayList = jit.ArrayList;
const MachInstr = jit.MachInstr;

/// RISC-V 64-bit General-Purpose Registers (x0 - x31)
pub const RiscvReg = enum(u5) {
    zero = 0, // x0: Hard-wired zero
    ra = 1, // x1: Return address
    sp = 2, // x2: Stack pointer
    gp = 3, // x3: Global pointer
    tp = 4, // x4: Thread pointer
    t0 = 5, // x5: Temporary / Alternate link register
    t1 = 6, // x6: Temporary
    t2 = 7, // x7: Temporary
    s0 = 8, // x8: Saved register / Frame pointer
    s1 = 9, // x9: Saved register
    a0 = 10, // x10: Function argument / Return value 0
    a1 = 11, // x11: Function argument / Return value 1
    a2 = 12, // x12: Function argument
    a3 = 13, // x13: Function argument
    a4 = 14, // x14: Function argument
    a5 = 15, // x15: Function argument
    a6 = 16, // x16: Function argument
    a7 = 17, // x17: Function argument
    s2 = 18, // x18: Callee-saved
    s3 = 19, // x19: Callee-saved
    s4 = 20, // x20: Callee-saved
    s5 = 21, // x21: Callee-saved
    s6 = 22, // x22: Callee-saved
    s7 = 23, // x23: Callee-saved
    s8 = 24, // x24: Callee-saved
    s9 = 25, // x25: Callee-saved
    s10 = 26, // x26: Callee-saved
    s11 = 27, // x27: Callee-saved
    t3 = 28, // x28: Temporary
    t4 = 29, // x29: Temporary
    t5 = 30, // x30: Temporary
    t6 = 31, // x31: Temporary
};

/// Floating-Point Registers (f0 - f31)
pub const RiscvFReg = enum(u5) {
    ft0 = 0,
    ft1 = 1,
    ft2 = 2,
    ft3 = 3,
    ft4 = 4,
    ft5 = 5,
    ft6 = 6,
    ft7 = 7,
    fs0 = 8,
    fs1 = 9,
    fa0 = 10,
    fa1 = 11,
    fa2 = 12,
    fa3 = 13,
    fa4 = 14,
    fa5 = 15,
    fa6 = 16,
    fa7 = 17,
    fs2 = 18,
    fs3 = 19,
    fs4 = 20,
    fs5 = 21,
    fs6 = 22,
    fs7 = 23,
    fs8 = 24,
    fs9 = 25,
    fs10 = 26,
    fs11 = 27,
    ft8 = 28,
    ft9 = 29,
    ft10 = 30,
    ft11 = 31,
};

/// RV64IMAFDC + RVV 1.0 Industrial Native Instruction Assembler & Encoder
pub const Riscv64Encoder = struct {
    code: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Riscv64Encoder {
        return .{
            .code = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Riscv64Encoder) void {
        self.code.deinit(self.allocator);
    }

    fn emit32(self: *Riscv64Encoder, inst: u32) !void {
        try self.code.appendSlice(self.allocator, std.mem.asBytes(&inst));
    }

    // R-type: funct7 | rs2 | rs1 | funct3 | rd | opcode
    pub fn emitR(self: *Riscv64Encoder, opcode: u7, funct3: u3, funct7: u7, rd: RiscvReg, rs1: RiscvReg, rs2: RiscvReg) !void {
        const inst: u32 = @as(u32, opcode) |
            (@as(u32, @backingInt(rd)) << 7) |
            (@as(u32, funct3) << 12) |
            (@as(u32, @backingInt(rs1)) << 15) |
            (@as(u32, @backingInt(rs2)) << 20) |
            (@as(u32, funct7) << 25);
        try self.emit32(inst);
    }

    // I-type: imm[11:0] | rs1 | funct3 | rd | opcode
    pub fn emitI(self: *Riscv64Encoder, opcode: u7, funct3: u3, rd: RiscvReg, rs1: RiscvReg, imm: i12) !void {
        const uimm: u12 = @bitCast(imm);
        const inst: u32 = @as(u32, opcode) |
            (@as(u32, @backingInt(rd)) << 7) |
            (@as(u32, funct3) << 12) |
            (@as(u32, @backingInt(rs1)) << 15) |
            (@as(u32, uimm) << 20);
        try self.emit32(inst);
    }

    // S-type: imm[11:5] | rs2 | rs1 | funct3 | imm[4:0] | opcode
    pub fn emitS(self: *Riscv64Encoder, opcode: u7, funct3: u3, rs1: RiscvReg, rs2: RiscvReg, imm: i12) !void {
        const uimm: u12 = @bitCast(imm);
        const imm_4_0 = uimm & 0x1F;
        const imm_11_5 = (uimm >> 5) & 0x7F;
        const inst: u32 = @as(u32, opcode) |
            (@as(u32, imm_4_0) << 7) |
            (@as(u32, funct3) << 12) |
            (@as(u32, @backingInt(rs1)) << 15) |
            (@as(u32, @backingInt(rs2)) << 20) |
            (@as(u32, imm_11_5) << 25);
        try self.emit32(inst);
    }

    // B-type: imm[12|10:5] | rs2 | rs1 | funct3 | imm[4:1|11] | opcode
    pub fn emitB(self: *Riscv64Encoder, opcode: u7, funct3: u3, rs1: RiscvReg, rs2: RiscvReg, imm: i13) !void {
        const uimm: u13 = @bitCast(imm);
        const imm_11 = (uimm >> 11) & 0x1;
        const imm_4_1 = (uimm >> 1) & 0xF;
        const imm_10_5 = (uimm >> 5) & 0x3F;
        const imm_12 = (uimm >> 12) & 0x1;

        const inst: u32 = @as(u32, opcode) |
            (@as(u32, imm_11) << 7) |
            (@as(u32, imm_4_1) << 8) |
            (@as(u32, funct3) << 12) |
            (@as(u32, @backingInt(rs1)) << 15) |
            (@as(u32, @backingInt(rs2)) << 20) |
            (@as(u32, imm_10_5) << 25) |
            (@as(u32, imm_12) << 31);
        try self.emit32(inst);
    }

    // U-type: imm[31:12] | rd | opcode
    pub fn emitU(self: *Riscv64Encoder, opcode: u7, rd: RiscvReg, imm20: i20) !void {
        const uimm: u20 = @bitCast(imm20);
        const inst: u32 = @as(u32, opcode) |
            (@as(u32, @backingInt(rd)) << 7) |
            (@as(u32, uimm) << 12);
        try self.emit32(inst);
    }

    // Integer Arithmetic
    pub fn add(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, rs2: RiscvReg) !void {
        try self.emitR(0x33, 0x0, 0x00, rd, rs1, rs2);
    }
    pub fn sub(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, rs2: RiscvReg) !void {
        try self.emitR(0x33, 0x0, 0x20, rd, rs1, rs2);
    }
    pub fn andOp(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, rs2: RiscvReg) !void {
        try self.emitR(0x33, 0x7, 0x00, rd, rs1, rs2);
    }
    pub fn orOp(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, rs2: RiscvReg) !void {
        try self.emitR(0x33, 0x6, 0x00, rd, rs1, rs2);
    }
    pub fn xorOp(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, rs2: RiscvReg) !void {
        try self.emitR(0x33, 0x4, 0x00, rd, rs1, rs2);
    }
    pub fn sll(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, rs2: RiscvReg) !void {
        try self.emitR(0x33, 0x1, 0x00, rd, rs1, rs2);
    }
    pub fn srl(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, rs2: RiscvReg) !void {
        try self.emitR(0x33, 0x5, 0x00, rd, rs1, rs2);
    }
    pub fn sra(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, rs2: RiscvReg) !void {
        try self.emitR(0x33, 0x5, 0x20, rd, rs1, rs2);
    }

    pub fn addi(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, imm: i12) !void {
        try self.emitI(0x13, 0x0, rd, rs1, imm);
    }
    pub fn andi(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, imm: i12) !void {
        try self.emitI(0x13, 0x7, rd, rs1, imm);
    }
    pub fn ori(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, imm: i12) !void {
        try self.emitI(0x13, 0x6, rd, rs1, imm);
    }
    pub fn xori(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, imm: i12) !void {
        try self.emitI(0x13, 0x4, rd, rs1, imm);
    }

    pub fn lui(self: *Riscv64Encoder, rd: RiscvReg, imm20: i20) !void {
        try self.emitU(0x37, rd, imm20);
    }
    pub fn auipc(self: *Riscv64Encoder, rd: RiscvReg, imm20: i20) !void {
        try self.emitU(0x17, rd, imm20);
    }

    // Load & Store
    pub fn lb(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, offset: i12) !void {
        try self.emitI(0x03, 0x0, rd, rs1, offset);
    }
    pub fn lh(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, offset: i12) !void {
        try self.emitI(0x03, 0x1, rd, rs1, offset);
    }
    pub fn lw(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, offset: i12) !void {
        try self.emitI(0x03, 0x2, rd, rs1, offset);
    }
    pub fn ld(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, offset: i12) !void {
        try self.emitI(0x03, 0x3, rd, rs1, offset);
    }

    pub fn sb(self: *Riscv64Encoder, rs2: RiscvReg, rs1: RiscvReg, offset: i12) !void {
        try self.emitS(0x23, 0x0, rs1, rs2, offset);
    }
    pub fn sh(self: *Riscv64Encoder, rs2: RiscvReg, rs1: RiscvReg, offset: i12) !void {
        try self.emitS(0x23, 0x1, rs1, rs2, offset);
    }
    pub fn sw(self: *Riscv64Encoder, rs2: RiscvReg, rs1: RiscvReg, offset: i12) !void {
        try self.emitS(0x23, 0x2, rs1, rs2, offset);
    }
    pub fn sd(self: *Riscv64Encoder, rs2: RiscvReg, rs1: RiscvReg, offset: i12) !void {
        try self.emitS(0x23, 0x3, rs1, rs2, offset);
    }

    // Floating-Point (F & D)
    pub fn fld(self: *Riscv64Encoder, rd: RiscvFReg, rs1: RiscvReg, offset: i12) !void {
        const uimm: u12 = @bitCast(offset);
        const inst: u32 = 0x07 | (@as(u32, @backingInt(rd)) << 7) | (0x3 << 12) | (@as(u32, @backingInt(rs1)) << 15) | (@as(u32, uimm) << 20);
        try self.emit32(inst);
    }

    pub fn fsd(self: *Riscv64Encoder, rs2: RiscvFReg, rs1: RiscvReg, offset: i12) !void {
        const uimm: u12 = @bitCast(offset);
        const imm_4_0 = uimm & 0x1F;
        const imm_11_5 = (uimm >> 5) & 0x7F;
        const inst: u32 = 0x27 | (@as(u32, imm_4_0) << 7) | (0x3 << 12) | (@as(u32, @backingInt(rs1)) << 15) | (@as(u32, @backingInt(rs2)) << 20) | (@as(u32, imm_11_5) << 25);
        try self.emit32(inst);
    }

    // Branching & Jumping
    pub fn beq(self: *Riscv64Encoder, rs1: RiscvReg, rs2: RiscvReg, offset: i13) !void {
        try self.emitB(0x63, 0x0, rs1, rs2, offset);
    }
    pub fn bne(self: *Riscv64Encoder, rs1: RiscvReg, rs2: RiscvReg, offset: i13) !void {
        try self.emitB(0x63, 0x1, rs1, rs2, offset);
    }
    pub fn blt(self: *Riscv64Encoder, rs1: RiscvReg, rs2: RiscvReg, offset: i13) !void {
        try self.emitB(0x63, 0x4, rs1, rs2, offset);
    }
    pub fn bge(self: *Riscv64Encoder, rs1: RiscvReg, rs2: RiscvReg, offset: i13) !void {
        try self.emitB(0x63, 0x5, rs1, rs2, offset);
    }
    pub fn jalr(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, offset: i12) !void {
        try self.emitI(0x67, 0x0, rd, rs1, offset);
    }

    // RVV 1.0 Vector Extension Encoder
    pub fn vsetvli(self: *Riscv64Encoder, rd: RiscvReg, rs1: RiscvReg, vtype: u11) !void {
        const inst: u32 = 0x57 | (@as(u32, @backingInt(rd)) << 7) | (0x7 << 12) | (@as(u32, @backingInt(rs1)) << 15) | (@as(u32, vtype) << 20) | (0 << 31);
        try self.emit32(inst);
    }

    pub fn vle32_v(self: *Riscv64Encoder, vd: u5, rs1: RiscvReg) !void {
        const inst: u32 = 0x07 | (@as(u32, vd) << 7) | (0x6 << 12) | (@as(u32, @backingInt(rs1)) << 15) | (1 << 25);
        try self.emit32(inst);
    }

    pub fn vse32_v(self: *Riscv64Encoder, vs3: u5, rs1: RiscvReg) !void {
        const inst: u32 = 0x27 | (@as(u32, vs3) << 7) | (0x6 << 12) | (@as(u32, @backingInt(rs1)) << 15) | (1 << 25);
        try self.emit32(inst);
    }

    pub fn vadd_vv(self: *Riscv64Encoder, vd: u5, vs2: u5, vs1: u5) !void {
        const inst: u32 = 0x57 | (@as(u32, vd) << 7) | (0x0 << 12) | (@as(u32, vs1) << 15) | (@as(u32, vs2) << 20) | (1 << 25) | (0x00 << 26);
        try self.emit32(inst);
    }

    pub fn vsub_vv(self: *Riscv64Encoder, vd: u5, vs2: u5, vs1: u5) !void {
        const inst: u32 = 0x57 | (@as(u32, vd) << 7) | (0x0 << 12) | (@as(u32, vs1) << 15) | (@as(u32, vs2) << 20) | (1 << 25) | (0x02 << 26);
        try self.emit32(inst);
    }

    pub fn vmul_vv(self: *Riscv64Encoder, vd: u5, vs2: u5, vs1: u5) !void {
        const inst: u32 = 0x57 | (@as(u32, vd) << 7) | (0x2 << 12) | (@as(u32, vs1) << 15) | (@as(u32, vs2) << 20) | (1 << 25) | (0x25 << 26);
        try self.emit32(inst);
    }

    /// System V RISC-V C ABI Call Trampoline Prologue
    pub fn emitPrologue(self: *Riscv64Encoder, frame_size: i12) !void {
        if (frame_size < 40 or @mod(@as(i32, frame_size), 16) != 0) {
            return error.InvalidFrameSize;
        }
        try self.addi(.sp, .sp, -frame_size);
        try self.sd(.ra, .sp, frame_size - 8);
        try self.sd(.s0, .sp, frame_size - 16);
        try self.sd(.s1, .sp, frame_size - 24);
        try self.fsd(.fs0, .sp, frame_size - 32);
        try self.fsd(.fs1, .sp, frame_size - 40);
        try self.addi(.s0, .sp, frame_size);
    }

    /// System V RISC-V C ABI Call Trampoline Epilogue
    pub fn emitEpilogue(self: *Riscv64Encoder, frame_size: i12) !void {
        if (frame_size < 40 or @mod(@as(i32, frame_size), 16) != 0) {
            return error.InvalidFrameSize;
        }
        try self.ld(.ra, .sp, frame_size - 8);
        try self.ld(.s0, .sp, frame_size - 16);
        try self.ld(.s1, .sp, frame_size - 24);
        try self.fld(.fs0, .sp, frame_size - 32);
        try self.fld(.fs1, .sp, frame_size - 40);
        try self.addi(.sp, .sp, frame_size);
        try self.jalr(.zero, .ra, 0);
    }
};

/// RISC-V Hardware Fault & Guard Page Trap Handler
pub const RiscvTrapHandler = struct {
    pub const Cause = enum(u64) {
        InstructionPageFault = 12,
        LoadPageFault = 13,
        StorePageFault = 15,
        EnvironmentCall = 8,
    };

    pub fn handleSignal(scause: u64, stval: usize, memory_base: usize, memory_size: usize) !void {
        const cause = std.enums.fromInt(Cause, scause) orelse return;
        if (cause == .LoadPageFault or cause == .StorePageFault) {
            const mem_end = std.math.add(usize, memory_base, memory_size) catch return error.MemoryOutOfBounds;
            if (stval < memory_base or stval >= mem_end) {
                return error.MemoryOutOfBounds;
            }
        }
    }
};

test "Riscv64Encoder basic instruction and RVV 1.0 encoding" {
    const allocator = std.testing.allocator;
    var enc = Riscv64Encoder.init(allocator);
    defer enc.deinit();

    try enc.add(.a0, .a1, .a2);
    try enc.sub(.t0, .t1, .t2);
    try enc.addi(.sp, .sp, -32);
    try enc.vsetvli(.t0, .a0, 0x88);
    try enc.vadd_vv(1, 2, 3);

    try std.testing.expect(enc.code.items.len == 20); // 5 * 4 bytes = 20 bytes
}

pub const RiscV64Encoder = @import("riscv64/encoder.zig").RiscV64Encoder;
