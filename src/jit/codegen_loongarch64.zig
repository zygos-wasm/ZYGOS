const std = @import("std");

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

    // LSX (128-bit) SIMD Encoders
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

test "LoongArch64Encoder basic LA64 & LSX SIMD encoding" {
    const allocator = std.testing.allocator;
    var enc = LoongArch64Encoder.init(allocator);
    defer enc.deinit();

    try enc.add_d(.a0, .a1, .a2);
    try enc.sub_d(.t0, .t1, .t2);
    try enc.addi_d(.sp, .sp, -32);
    try enc.vadd_w(1, 2, 3);

    try std.testing.expectEqual(@as(usize, 16), enc.code.items.len); // 4 * 4 bytes = 16 bytes
}
