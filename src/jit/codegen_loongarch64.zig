const std = @import("std");
const types = @import("../types.zig");
const module_pkg = @import("../module.zig");
const ir = @import("ir.zig");
const cfg_builder = @import("cfg_builder.zig");
const LinearScanAllocator = @import("reg_alloc.zig").LinearScanAllocator;
const IrOtherTag = @import("selector/mach.zig").IrOtherTag;

/// LoongArch64 (LA64) Register Definitions
pub const LoongArchReg = enum(u5) {
    zero = 0, // r0: Hard-wired zero
    ra = 1, // r1: Return address
    tp = 2, // r2: Thread pointer
    sp = 3, // r3: Stack pointer
    a0 = 4, // r4: Argument / Return 0
    a1 = 5, // r5: Argument / Return 1
    a2 = 6, // r6: Argument
    a3 = 7, // r7: Argument
    a4 = 8, // r8: Argument
    a5 = 9, // r9: Argument
    a6 = 10, // r10: Argument
    a7 = 11, // r11: Argument
    t0 = 12, // r12: Temporary
    t1 = 13, // r13: Temporary
    t2 = 14, // r14: Temporary
    t3 = 15, // r15: Temporary
    t4 = 16, // r16: Temporary
    t5 = 17, // r17: Temporary
    t6 = 18, // r18: Temporary
    t7 = 19, // r19: Temporary
    t8 = 20, // r20: Temporary
    fp = 22, // r22: Frame pointer / s0
    s0 = 23, // r23: Callee-saved
    s1 = 24, // r24: Callee-saved
    s2 = 25, // r25: Callee-saved
    s3 = 26, // r26: Callee-saved
    s4 = 27, // r27: Callee-saved
    s5 = 28, // r28: Callee-saved
    s6 = 29, // r29: Callee-saved
    s7 = 30, // r30: Callee-saved
    s8 = 31, // r31: Callee-saved
};

/// Floating-Point / LSX / LASX SIMD Registers (f0-f31 / v0-v31 / x0-x31)
pub const LoongArchFReg = enum(u5) {
    fa0 = 0,
    fa1 = 1,
    fa2 = 2,
    fa3 = 3,
    fa4 = 4,
    fa5 = 5,
    fa6 = 6,
    fa7 = 7,
    ft0 = 8,
    ft1 = 9,
    ft2 = 10,
    ft3 = 11,
    ft4 = 12,
    ft5 = 13,
    ft6 = 14,
    ft7 = 15,
    ft8 = 16,
    ft9 = 17,
    ft10 = 18,
    ft11 = 19,
    ft12 = 20,
    ft13 = 21,
    ft14 = 22,
    ft15 = 23,
    fs0 = 24,
    fs1 = 25,
    fs2 = 26,
    fs3 = 27,
    fs4 = 28,
    fs5 = 29,
    fs6 = 30,
    fs7 = 31,
};

/// LoongArch64 (LA64) Native Instruction Assembler & Encoder
pub const LoongArch64Encoder = struct {
    code: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) LoongArch64Encoder {
        return .{
            .code = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *LoongArch64Encoder) void {
        self.code.deinit(self.allocator);
    }

    fn emit32(self: *LoongArch64Encoder, inst: u32) !void {
        try self.code.appendSlice(self.allocator, std.mem.asBytes(&inst));
    }

    // 3R-format: opcode[31:15] | rk[14:10] | rj[9:5] | rd[4:0]
    pub fn emit3R(self: *LoongArch64Encoder, opcode: u17, rd: LoongArchReg, rj: LoongArchReg, rk: LoongArchReg) !void {
        const inst: u32 = @as(u32, @backingInt(rd)) |
            (@as(u32, @backingInt(rj)) << 5) |
            (@as(u32, @backingInt(rk)) << 10) |
            (@as(u32, opcode) << 15);
        try self.emit32(inst);
    }

    // 2RI12-format: opcode[31:22] | imm12[21:10] | rj[9:5] | rd[4:0]
    pub fn emit2RI12(self: *LoongArch64Encoder, opcode: u10, rd: LoongArchReg, rj: LoongArchReg, imm12: i12) !void {
        const uimm: u12 = @bitCast(imm12);
        const inst: u32 = @as(u32, @backingInt(rd)) |
            (@as(u32, @backingInt(rj)) << 5) |
            (@as(u32, uimm) << 10) |
            (@as(u32, opcode) << 22);
        try self.emit32(inst);
    }

    // Base Integer Operations
    pub fn add_w(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, rk: LoongArchReg) !void {
        try self.emit3R(0x00020, rd, rj, rk);
    }
    pub fn add_d(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, rk: LoongArchReg) !void {
        try self.emit3R(0x00021, rd, rj, rk);
    }
    pub fn sub_w(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, rk: LoongArchReg) !void {
        try self.emit3R(0x00022, rd, rj, rk);
    }
    pub fn sub_d(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, rk: LoongArchReg) !void {
        try self.emit3R(0x00023, rd, rj, rk);
    }
    pub fn and_op(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, rk: LoongArchReg) !void {
        try self.emit3R(0x00029, rd, rj, rk);
    }
    pub fn or_op(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, rk: LoongArchReg) !void {
        try self.emit3R(0x0002A, rd, rj, rk);
    }
    pub fn xor_op(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, rk: LoongArchReg) !void {
        try self.emit3R(0x0002B, rd, rj, rk);
    }

    pub fn ori(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, ui12: u12) !void {
        const inst: u32 = @as(u32, @backingInt(rd)) | (@as(u32, @backingInt(rj)) << 5) | (@as(u32, ui12) << 10) | (0x00E << 22);
        try self.emit32(inst);
    }
    pub fn lu12i_w(self: *LoongArch64Encoder, rd: LoongArchReg, si20: i20) !void {
        const uimm: u20 = @bitCast(si20);
        const inst: u32 = @as(u32, @backingInt(rd)) | (@as(u32, uimm) << 5) | (0x0A << 25);
        try self.emit32(inst);
    }
    pub fn fadd_d(self: *LoongArch64Encoder, fd: LoongArchFReg, fj: LoongArchFReg, fk: LoongArchFReg) !void {
        const inst: u32 = @as(u32, @backingInt(fd)) | (@as(u32, @backingInt(fj)) << 5) | (@as(u32, @backingInt(fk)) << 10) | (@as(u32, 0x00202) << 15);
        try self.emit32(inst);
    }
    pub fn fsub_d(self: *LoongArch64Encoder, fd: LoongArchFReg, fj: LoongArchFReg, fk: LoongArchFReg) !void {
        const inst: u32 = @as(u32, @backingInt(fd)) | (@as(u32, @backingInt(fj)) << 5) | (@as(u32, @backingInt(fk)) << 10) | (@as(u32, 0x00206) << 15);
        try self.emit32(inst);
    }
    pub fn movgr2fr_d(self: *LoongArch64Encoder, fd: LoongArchFReg, rj: LoongArchReg) !void {
        const inst: u32 = 0x0114A400 | (@as(u32, @backingInt(rj)) << 5) | @as(u32, @backingInt(fd));
        try self.emit32(inst);
    }
    pub fn movfr2gr_d(self: *LoongArch64Encoder, rd: LoongArchReg, fj: LoongArchFReg) !void {
        const inst: u32 = 0x0114B400 | (@as(u32, @backingInt(fj)) << 5) | @as(u32, @backingInt(rd));
        try self.emit32(inst);
    }
    pub fn loadImm32(self: *LoongArch64Encoder, rd: LoongArchReg, val: i32) !void {
        if (val >= -2048 and val <= 2047) {
            try self.addi_w(rd, .zero, @intCast(val));
        } else {
            const uval: u32 = @bitCast(val);
            const hi20: u20 = @truncate(uval >> 12);
            const lo12: u12 = @truncate(uval & 0xFFF);
            try self.lu12i_w(rd, @bitCast(hi20));
            if (lo12 != 0) try self.ori(rd, rd, lo12);
        }
    }

    pub fn addi_w(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, imm12: i12) !void {
        try self.emit2RI12(0x00A, rd, rj, imm12);
    }
    pub fn addi_d(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, imm12: i12) !void {
        try self.emit2RI12(0x00B, rd, rj, imm12);
    }

    // Memory Load/Store
    pub fn ld_b(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, offset: i12) !void {
        try self.emit2RI12(0x0A0, rd, rj, offset);
    }
    pub fn ld_h(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, offset: i12) !void {
        try self.emit2RI12(0x0A1, rd, rj, offset);
    }
    pub fn ld_w(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, offset: i12) !void {
        try self.emit2RI12(0x0A2, rd, rj, offset);
    }
    pub fn ld_d(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, offset: i12) !void {
        try self.emit2RI12(0x0A3, rd, rj, offset);
    }

    pub fn st_b(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, offset: i12) !void {
        try self.emit2RI12(0x0A4, rd, rj, offset);
    }
    pub fn st_h(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, offset: i12) !void {
        try self.emit2RI12(0x0A5, rd, rj, offset);
    }
    pub fn st_w(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, offset: i12) !void {
        try self.emit2RI12(0x0A6, rd, rj, offset);
    }
    pub fn st_d(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, offset: i12) !void {
        try self.emit2RI12(0x0A7, rd, rj, offset);
    }

    // Floating-Point Load/Store
    pub fn fld_d(self: *LoongArch64Encoder, rd: LoongArchFReg, rj: LoongArchReg, offset: i12) !void {
        const uimm: u12 = @bitCast(offset);
        const inst: u32 = @as(u32, @backingInt(rd)) | (@as(u32, @backingInt(rj)) << 5) | (@as(u32, uimm) << 10) | (0x0AE << 22);
        try self.emit32(inst);
    }

    pub fn fst_d(self: *LoongArch64Encoder, rd: LoongArchFReg, rj: LoongArchReg, offset: i12) !void {
        const uimm: u12 = @bitCast(offset);
        const inst: u32 = @as(u32, @backingInt(rd)) | (@as(u32, @backingInt(rj)) << 5) | (@as(u32, uimm) << 10) | (0x0AF << 22);
        try self.emit32(inst);
    }

    // Branching & Jumping (byte offsets must be 4-byte aligned)
    pub fn beq(self: *LoongArch64Encoder, rj: LoongArchReg, rd: LoongArchReg, offset: i18) !void {
        if (@rem(offset, 4) != 0) return error.UnalignedJumpTarget;
        const word_off: i16 = @intCast(@divExact(offset, 4));
        const uimm: u16 = @bitCast(word_off);
        const inst: u32 = @as(u32, @backingInt(rd)) | (@as(u32, @backingInt(rj)) << 5) | (@as(u32, uimm) << 10) | (0x16 << 26);
        try self.emit32(inst);
    }

    pub fn bne(self: *LoongArch64Encoder, rj: LoongArchReg, rd: LoongArchReg, offset: i18) !void {
        if (@rem(offset, 4) != 0) return error.UnalignedJumpTarget;
        const word_off: i16 = @intCast(@divExact(offset, 4));
        const uimm: u16 = @bitCast(word_off);
        const inst: u32 = @as(u32, @backingInt(rd)) | (@as(u32, @backingInt(rj)) << 5) | (@as(u32, uimm) << 10) | (0x17 << 26);
        try self.emit32(inst);
    }

    pub fn bl(self: *LoongArch64Encoder, offset: i28) !void {
        if (@rem(offset, 4) != 0) return error.UnalignedJumpTarget;
        const word_off: i26 = @intCast(@divExact(offset, 4));
        const uimm: u26 = @bitCast(word_off);
        const lo16: u32 = uimm & 0xFFFF;
        const hi10: u32 = (uimm >> 16) & 0x3FF;
        const inst: u32 = (0x15 << 26) | (lo16 << 10) | hi10;
        try self.emit32(inst);
    }

    pub fn jirl(self: *LoongArch64Encoder, rd: LoongArchReg, rj: LoongArchReg, offset: i18) !void {
        if (@rem(offset, 4) != 0) return error.UnalignedJumpTarget;
        const word_off: i16 = @intCast(@divExact(offset, 4));
        const uimm: u16 = @bitCast(word_off);
        const inst: u32 = @as(u32, @backingInt(rd)) | (@as(u32, @backingInt(rj)) << 5) | (@as(u32, uimm) << 10) | (0x13 << 26);
        try self.emit32(inst);
    }

    // LSX (128-bit) & LASX (256-bit) SIMD Encoders
    pub fn emit3V(self: *LoongArch64Encoder, opcode: u17, vd: u5, vj: u5, vk: u5) !void {
        const inst: u32 = @as(u32, vd) |
            (@as(u32, vj) << 5) |
            (@as(u32, vk) << 10) |
            (@as(u32, opcode) << 15);
        try self.emit32(inst);
    }

    pub fn pcaddi(self: *LoongArch64Encoder, rd: LoongArchReg, imm20: i20) !void {
        const uimm: u20 = @bitCast(imm20);
        const inst: u32 = @as(u32, @backingInt(rd)) | (@as(u32, uimm) << 5) | (0x0C << 25);
        try self.emit32(inst);
    }

    pub fn vadd_b(self: *LoongArch64Encoder, vd: u5, vj: u5, vk: u5) !void {
        try self.emit3V(0x0E014, vd, vj, vk);
    }
    pub fn vadd_h(self: *LoongArch64Encoder, vd: u5, vj: u5, vk: u5) !void {
        try self.emit3V(0x0E015, vd, vj, vk);
    }
    pub fn vadd_w(self: *LoongArch64Encoder, vd: u5, vj: u5, vk: u5) !void {
        try self.emit3V(0x0E016, vd, vj, vk);
    }
    pub fn vadd_d(self: *LoongArch64Encoder, vd: u5, vj: u5, vk: u5) !void {
        try self.emit3V(0x0E017, vd, vj, vk);
    }

    pub fn vsub_b(self: *LoongArch64Encoder, vd: u5, vj: u5, vk: u5) !void {
        try self.emit3V(0x0E018, vd, vj, vk);
    }
    pub fn vsub_h(self: *LoongArch64Encoder, vd: u5, vj: u5, vk: u5) !void {
        try self.emit3V(0x0E019, vd, vj, vk);
    }
    pub fn vsub_w(self: *LoongArch64Encoder, vd: u5, vj: u5, vk: u5) !void {
        try self.emit3V(0x0E01A, vd, vj, vk);
    }
    pub fn vsub_d(self: *LoongArch64Encoder, vd: u5, vj: u5, vk: u5) !void {
        try self.emit3V(0x0E01B, vd, vj, vk);
    }

    pub fn vmul_w(self: *LoongArch64Encoder, vd: u5, vj: u5, vk: u5) !void {
        try self.emit3V(0x0E10A, vd, vj, vk);
    }

    pub fn vand_v(self: *LoongArch64Encoder, vd: u5, vj: u5, vk: u5) !void {
        try self.emit3V(0x0E24C, vd, vj, vk);
    }
    pub fn vor_v(self: *LoongArch64Encoder, vd: u5, vj: u5, vk: u5) !void {
        try self.emit3V(0x0E24D, vd, vj, vk);
    }
    pub fn vxor_v(self: *LoongArch64Encoder, vd: u5, vj: u5, vk: u5) !void {
        try self.emit3V(0x0E24E, vd, vj, vk);
    }
    pub fn vnor_v(self: *LoongArch64Encoder, vd: u5, vj: u5, vk: u5) !void {
        try self.emit3V(0x0E24F, vd, vj, vk);
    }

    pub fn vld(self: *LoongArch64Encoder, vd: u5, rj: LoongArchReg, offset: i12) !void {
        const uimm: u12 = @bitCast(offset);
        const inst: u32 = @as(u32, vd) | (@as(u32, @backingInt(rj)) << 5) | (@as(u32, uimm) << 10) | (0x0B0 << 22);
        try self.emit32(inst);
    }

    pub fn vst(self: *LoongArch64Encoder, vd: u5, rj: LoongArchReg, offset: i12) !void {
        const uimm: u12 = @bitCast(offset);
        const inst: u32 = @as(u32, vd) | (@as(u32, @backingInt(rj)) << 5) | (@as(u32, uimm) << 10) | (0x0B1 << 22);
        try self.emit32(inst);
    }

    pub fn xvadd_b(self: *LoongArch64Encoder, xd: u5, xj: u5, xk: u5) !void {
        try self.emit3V(0x0E814, xd, xj, xk);
    }
    pub fn xvadd_h(self: *LoongArch64Encoder, xd: u5, xj: u5, xk: u5) !void {
        try self.emit3V(0x0E815, xd, xj, xk);
    }
    pub fn xvadd_w(self: *LoongArch64Encoder, xd: u5, xj: u5, xk: u5) !void {
        try self.emit3V(0x0E816, xd, xj, xk);
    }
    pub fn xvadd_d(self: *LoongArch64Encoder, xd: u5, xj: u5, xk: u5) !void {
        try self.emit3V(0x0E817, xd, xj, xk);
    }

    pub fn xvsub_b(self: *LoongArch64Encoder, xd: u5, xj: u5, xk: u5) !void {
        try self.emit3V(0x0E818, xd, xj, xk);
    }
    pub fn xvsub_h(self: *LoongArch64Encoder, xd: u5, xj: u5, xk: u5) !void {
        try self.emit3V(0x0E819, xd, xj, xk);
    }
    pub fn xvsub_w(self: *LoongArch64Encoder, xd: u5, xj: u5, xk: u5) !void {
        try self.emit3V(0x0E81A, xd, xj, xk);
    }
    pub fn xvsub_d(self: *LoongArch64Encoder, xd: u5, xj: u5, xk: u5) !void {
        try self.emit3V(0x0E81B, xd, xj, xk);
    }

    pub fn xvmul_w(self: *LoongArch64Encoder, xd: u5, xj: u5, xk: u5) !void {
        try self.emit3V(0x0E90A, xd, xj, xk);
    }

    pub fn xvand_v(self: *LoongArch64Encoder, xd: u5, xj: u5, xk: u5) !void {
        try self.emit3V(0x0EA4C, xd, xj, xk);
    }
    pub fn xvor_v(self: *LoongArch64Encoder, xd: u5, xj: u5, xk: u5) !void {
        try self.emit3V(0x0EA4D, xd, xj, xk);
    }
    pub fn xvxor_v(self: *LoongArch64Encoder, xd: u5, xj: u5, xk: u5) !void {
        try self.emit3V(0x0EA4E, xd, xj, xk);
    }
    pub fn xvnor_v(self: *LoongArch64Encoder, xd: u5, xj: u5, xk: u5) !void {
        try self.emit3V(0x0EA4F, xd, xj, xk);
    }

    pub fn xvld(self: *LoongArch64Encoder, xd: u5, rj: LoongArchReg, offset: i12) !void {
        const uimm: u12 = @bitCast(offset);
        const inst: u32 = @as(u32, xd) | (@as(u32, @backingInt(rj)) << 5) | (@as(u32, uimm) << 10) | (0x0B2 << 22);
        try self.emit32(inst);
    }

    pub fn xvst(self: *LoongArch64Encoder, xd: u5, rj: LoongArchReg, offset: i12) !void {
        const uimm: u12 = @bitCast(offset);
        const inst: u32 = @as(u32, xd) | (@as(u32, @backingInt(rj)) << 5) | (@as(u32, uimm) << 10) | (0x0B3 << 22);
        try self.emit32(inst);
    }

    /// LoongArch ABI Call Trampoline Prologue
    pub fn emitPrologue(self: *LoongArch64Encoder, frame_size: i12) !void {
        if (frame_size < 48 or @mod(frame_size, 16) != 0) return error.InvalidFrameSize;
        try self.addi_d(.sp, .sp, -frame_size);
        try self.st_d(.ra, .sp, frame_size - 8);
        try self.st_d(.fp, .sp, frame_size - 16);
        try self.st_d(.s0, .sp, frame_size - 24);
        try self.st_d(.s1, .sp, frame_size - 32);
        try self.fst_d(.fs0, .sp, frame_size - 40);
        try self.fst_d(.fs1, .sp, frame_size - 48);
        try self.addi_d(.fp, .sp, frame_size);
    }

    /// LoongArch ABI Call Trampoline Epilogue
    pub fn emitEpilogue(self: *LoongArch64Encoder, frame_size: i12) !void {
        if (frame_size < 48 or @mod(frame_size, 16) != 0) return error.InvalidFrameSize;
        try self.ld_d(.ra, .sp, frame_size - 8);
        try self.ld_d(.fp, .sp, frame_size - 16);
        try self.ld_d(.s0, .sp, frame_size - 24);
        try self.ld_d(.s1, .sp, frame_size - 32);
        try self.fld_d(.fs0, .sp, frame_size - 40);
        try self.fld_d(.fs1, .sp, frame_size - 48);
        try self.addi_d(.sp, .sp, frame_size);
        try self.jirl(.zero, .ra, 0);
    }

    const abi_callee_gprs = [_]LoongArchReg{ .ra, .fp, .s0, .s1, .s2, .s3, .s4, .s5, .s6, .s7, .s8 };
    const abi_callee_fprs = [_]LoongArchFReg{ .fs0, .fs1, .fs2, .fs3, .fs4, .fs5, .fs6, .fs7 };

    /// Full LP64D ABI Trampoline Prologue saving all callee-saved GPRs (ra, fp, s0-s8) and FPRs (f24-f31)
    pub fn emitAbiTrampolinePrologue(self: *LoongArch64Encoder, frame_size: i12) !void {
        if (frame_size < 160 or @mod(frame_size, 16) != 0) return error.InvalidFrameSize;
        try self.addi_d(.sp, .sp, -frame_size);
        var slot: i12 = 8;
        for (abi_callee_gprs) |r| {
            try self.st_d(r, .sp, frame_size - slot);
            slot += 8;
        }
        for (abi_callee_fprs) |fr| {
            try self.fst_d(fr, .sp, frame_size - slot);
            slot += 8;
        }
        try self.addi_d(.fp, .sp, frame_size);
    }

    /// Full LP64D ABI Trampoline Epilogue restoring all callee-saved GPRs (ra, fp, s0-s8) and FPRs (f24-f31)
    pub fn emitAbiTrampolineEpilogue(self: *LoongArch64Encoder, frame_size: i12) !void {
        if (frame_size < 160 or @mod(frame_size, 16) != 0) return error.InvalidFrameSize;
        var slot: i12 = 8;
        for (abi_callee_gprs) |r| {
            try self.ld_d(r, .sp, frame_size - slot);
            slot += 8;
        }
        for (abi_callee_fprs) |fr| {
            try self.fld_d(fr, .sp, frame_size - slot);
            slot += 8;
        }
        try self.addi_d(.sp, .sp, frame_size);
        try self.jirl(.zero, .ra, 0);
    }
};

/// LoongArch Hardware Fault & Guard Page Trap Handler
pub const LoongArchTrapHandler = struct {
    pub const ExceptionCode = enum(u32) {
        AddressError = 1,
        LoadPageFault = 2,
        StorePageFault = 3,
        PageModifyFault = 4,
        FetchPageFault = 5,
        AddressAlignment = 9,
        BoundsCheck = 10,
        Syscall = 11,
        Breakpoint = 12,
    };

    pub fn handleSignal(ecode: u32, badv: usize, memory_base: usize, memory_size: usize) !void {
        const code = std.enums.fromInt(ExceptionCode, ecode) orelse return;
        switch (code) {
            .LoadPageFault, .StorePageFault, .PageModifyFault, .AddressError => {
                const mem_end = std.math.add(usize, memory_base, memory_size) catch return error.MemoryOutOfBounds;
                if (badv < memory_base or badv >= mem_end) {
                    return error.MemoryOutOfBounds;
                }
            },
            .AddressAlignment => return error.UnalignedMemoryAccess,
            .BoundsCheck => return error.MemoryOutOfBounds,
            .Breakpoint => return error.BreakpointTrap,
            .FetchPageFault, .Syscall => {},
        }
    }
};

pub const LoongArchSimdWidth = enum {
    lsx_128,
    lasx_256,
};

const SimdConstPatch = struct {
    pcaddi_pos: usize,
    const_idx: usize,
};

fn resolveLaVecReg(op: ir.IrOperand, reg_map: []const u8) u5 {
    return switch (op) {
        .vreg => |v| if (v < reg_map.len) @intCast(reg_map[v] & 15) else @intCast(v & 15),
        else => 0,
    };
}

pub fn resolveLaGprReg(op: ir.IrOperand, reg_map: []const u8) LoongArchReg {
    if (op == .vreg and op.vreg < reg_map.len) {
        const phys = reg_map[op.vreg];
        if ((phys >= 4 and phys <= 20) or (phys >= 23 and phys <= 31)) {
            return @fromBackingInt(@intCast(phys));
        }
        return @fromBackingInt(@intCast(4 + (phys & 7)));
    }
    return .a0;
}

pub fn resolveLaFpReg(op: ir.IrOperand, reg_map: []const u8) LoongArchFReg {
    if (op == .vreg and op.vreg < reg_map.len) {
        const phys = reg_map[op.vreg];
        if (phys >= LinearScanAllocator.LA64_FP_BASE and phys < LinearScanAllocator.LA64_SPILL_BASE) {
            return @fromBackingInt(@intCast((phys - LinearScanAllocator.LA64_FP_BASE) & 31));
        }
    }
    return .fa0;
}

fn emitLaSimdOp3V(enc: *LoongArch64Encoder, width: LoongArchSimdWidth, lsx_op: u17, vd: u5, vj: u5, vk: u5) !void {
    const eff_op: u17 = if (width == .lasx_256) lsx_op + 0x00800 else lsx_op;
    try enc.emit3V(eff_op, vd, vj, vk);
}

fn emitLaSimdLoad(enc: *LoongArch64Encoder, width: LoongArchSimdWidth, vd: u5, base: LoongArchReg, offset: i12) !void {
    if (width == .lasx_256) {
        try enc.xvld(vd, base, offset);
    } else {
        try enc.vld(vd, base, offset);
    }
}

fn selectSimdBlockInstrs(
    enc: *LoongArch64Encoder,
    cfg: *const ir.ControlFlowGraph,
    reg_map: []const u8,
    func_type_opt: ?types.FuncType,
    width: LoongArchSimdWidth,
    const_patches: ?*std.ArrayList(SimdConstPatch),
    allocator: ?std.mem.Allocator,
) !usize {
    var emitted_simd: usize = 0;
    for (cfg.blocks.items) |bb| {
        for (bb.instructions.items) |instr| {
            switch (instr.op) {
                .load_local => {
                    const local_idx = instr.src1.local;
                    const is_v128_param = if (func_type_opt) |ft|
                        (local_idx < ft.params.len and ft.params[local_idx] == .v128)
                    else
                        false;
                    if (is_v128_param) {
                        const dst_v = resolveLaVecReg(instr.dst, reg_map);
                        const src_v: u5 = @intCast(local_idx & 7);
                        if (dst_v != src_v) {
                            try emitLaSimdOp3V(enc, width, 0x0E24D, dst_v, src_v, src_v);
                        }
                    } else {
                        const dst_g = resolveLaGprReg(instr.dst, reg_map);
                        const src_g: LoongArchReg = @fromBackingInt(@intCast(4 + @as(u5, @intCast(local_idx & 7))));
                        if (dst_g != src_g) {
                            try enc.add_d(dst_g, src_g, .zero);
                        }
                    }
                },
                .simd_v128_load => {
                    const dst_v = resolveLaVecReg(instr.dst, reg_map);
                    const base_g = if (instr.src1 == .vreg) resolveLaGprReg(instr.src1, reg_map) else LoongArchReg.a0;
                    const off: i64 = @intCast(instr.extra);
                    if (off >= -2048 and off <= 2047) {
                        try emitLaSimdLoad(enc, width, dst_v, base_g, @intCast(off));
                    } else {
                        try enc.addi_d(.t0, base_g, @truncate(off));
                        try emitLaSimdLoad(enc, width, dst_v, .t0, 0);
                    }
                    emitted_simd += 1;
                },
                .simd_v128_const => {
                    const dst_v = resolveLaVecReg(instr.dst, reg_map);
                    const pcaddi_pos = enc.code.items.len;
                    try enc.pcaddi(.t0, 0);
                    try emitLaSimdLoad(enc, width, dst_v, .t0, 0);
                    if (const_patches) |patches| {
                        try patches.append(allocator.?, .{
                            .pcaddi_pos = pcaddi_pos,
                            .const_idx = @intCast(instr.extra),
                        });
                    }
                    emitted_simd += 1;
                },
                .simd_i8x16_add, .simd_v128_and, .simd_v128_or, .simd_v128_xor => {
                    const lsx_op: u17 = switch (instr.op) {
                        .simd_i8x16_add => 0x0E014,
                        .simd_v128_and => 0x0E24C,
                        .simd_v128_or => 0x0E24D,
                        .simd_v128_xor => 0x0E24E,
                        else => unreachable,
                    };
                    const dst_v = resolveLaVecReg(instr.dst, reg_map);
                    const lhs_v = resolveLaVecReg(instr.src1, reg_map);
                    const rhs_v = resolveLaVecReg(instr.src2, reg_map);
                    try emitLaSimdOp3V(enc, width, lsx_op, dst_v, lhs_v, rhs_v);
                    emitted_simd += 1;
                },
                .simd_v128_not => {
                    const dst_v = resolveLaVecReg(instr.dst, reg_map);
                    const src_v = resolveLaVecReg(instr.src1, reg_map);
                    try emitLaSimdOp3V(enc, width, 0x0E24F, dst_v, src_v, src_v);
                    emitted_simd += 1;
                },
                .other => {
                    const lsx_op_opt: ?u17 = switch (instr.alignment) {
                        IrOtherTag.simd_i16x8_add => 0x0E015,
                        IrOtherTag.simd_i32x4_add => 0x0E016,
                        IrOtherTag.simd_i64x2_add => 0x0E017,
                        IrOtherTag.simd_i16x8_sub => 0x0E019,
                        IrOtherTag.simd_i32x4_sub => 0x0E01A,
                        IrOtherTag.simd_i64x2_sub => 0x0E01B,
                        else => null,
                    };
                    if (lsx_op_opt) |lsx_op| {
                        const dst_v = resolveLaVecReg(instr.dst, reg_map);
                        const lhs_v = resolveLaVecReg(instr.src1, reg_map);
                        const rhs_v = resolveLaVecReg(instr.src2, reg_map);
                        try emitLaSimdOp3V(enc, width, lsx_op, dst_v, lhs_v, rhs_v);
                        emitted_simd += 1;
                    }
                },
                .ret => {
                    if (instr.src1 == .vreg) {
                        const src_v = resolveLaVecReg(instr.src1, reg_map);
                        if (src_v != 0) {
                            try emitLaSimdOp3V(enc, width, 0x0E24D, 0, src_v, src_v);
                        }
                    }
                },
                else => {},
            }
        }
    }
    return emitted_simd;
}

/// Lowers an IR ControlFlowGraph containing v128 SIMD instructions into LoongArch64 LSX (128-bit)
/// or LASX (256-bit) native machine code via `LoongArch64Encoder`.
pub fn selectAndEmitLoongArchSimd(
    enc: *LoongArch64Encoder,
    cfg: *const ir.ControlFlowGraph,
    reg_map: []const u8,
    width: LoongArchSimdWidth,
) !usize {
    return selectSimdBlockInstrs(enc, cfg, reg_map, null, width, null, null);
}

/// End-to-end WASM v128 function compiler targeting LoongArch64 LA64 + LSX/LASX machine code.
pub fn compileFunctionSimd(
    allocator: std.mem.Allocator,
    func_type: types.FuncType,
    body: module_pkg.FuncBody,
    width: LoongArchSimdWidth,
) ![]u8 {
    var cfg = try cfg_builder.buildCfg(allocator, func_type, body, false, null, false);
    defer cfg.deinit();

    var reg_alloc = LinearScanAllocator.init(allocator);
    defer reg_alloc.deinit();
    const reg_map = try reg_alloc.allocateForArch(.loongarch64, &cfg);

    var enc = LoongArch64Encoder.init(allocator);
    defer enc.deinit();

    var const_patches: std.ArrayList(SimdConstPatch) = .empty;
    defer const_patches.deinit(allocator);

    try enc.emitPrologue(48);
    _ = try selectSimdBlockInstrs(&enc, &cfg, reg_map, func_type, width, &const_patches, allocator);
    try enc.emitEpilogue(48);

    if (const_patches.items.len > 0) {
        const align_bytes: usize = if (width == .lasx_256) 32 else 16;
        while (enc.code.items.len % align_bytes != 0) {
            try enc.emit32(0x03400000); // LA64 NOP (andi $zero, $zero, 0)
        }
        for (const_patches.items) |patch| {
            const pool_pos = enc.code.items.len;
            const val: u128 = if (patch.const_idx < cfg.simd_consts.items.len)
                cfg.simd_consts.items[patch.const_idx]
            else
                0;
            try enc.code.appendSlice(allocator, std.mem.asBytes(&val));
            if (width == .lasx_256) {
                try enc.code.appendSlice(allocator, std.mem.asBytes(&val));
            }
            const byte_delta: i64 = @as(i64, @intCast(pool_pos)) - @as(i64, @intCast(patch.pcaddi_pos));
            const word_delta: i20 = @intCast(@divExact(byte_delta, 4));
            const uimm: u20 = @bitCast(word_delta);
            const patched_inst: u32 = @as(u32, @backingInt(LoongArchReg.t0)) | (@as(u32, uimm) << 5) | (0x0C << 25);
            std.mem.writeInt(u32, enc.code.items[patch.pcaddi_pos..][0..4], patched_inst, .little);
        }
    }

    return allocator.dupe(u8, enc.code.items);
}

pub const selectAndEmitLoongArch64 = @import("loongarch64_pipeline.zig").selectAndEmitLoongArch64;
pub const compileFunctionLa64 = @import("loongarch64_pipeline.zig").compileFunctionLa64;

test "LoongArch64Encoder basic LA64 & LSX/LASX SIMD encoding" {
    const allocator = std.testing.allocator;
    var enc = LoongArch64Encoder.init(allocator);
    defer enc.deinit();

    try enc.add_d(.a0, .a1, .a2);
    try enc.sub_d(.t0, .t1, .t2);
    try enc.addi_d(.sp, .sp, -32);
    try enc.vadd_w(1, 2, 3);
    try enc.xvadd_w(4, 5, 6);

    try std.testing.expectEqual(@as(usize, 20), enc.code.items.len); // 5 * 4 bytes = 20 bytes
}
