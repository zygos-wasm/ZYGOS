const builtin = @import("builtin");
const std = @import("std");
const jit = @import("../../jit_impl.zig");
const MachInstr = jit.MachInstr;
const X64Reg = jit.X64Reg;
const X64Encoder = @import("encoder.zig").X64Encoder;
const emit_conv = @import("emit_conv.zig");

var cached_bit_features: std.atomic.Value(u8) = std.atomic.Value(u8).init(0);

fn queryBitFeatures() u8 {
    const prev = cached_bit_features.load(.acquire);
    if (prev != 0) return prev;
    var flags: u8 = 0x80;
    if (builtin.cpu.arch == .x86_64) {
        var eax7: u32 = undefined;
        var ebx7: u32 = undefined;
        var ecx7: u32 = undefined;
        var edx7: u32 = undefined;
        asm volatile ("cpuid"
            : [eax] "={eax}" (eax7),
              [ebx] "={ebx}" (ebx7),
              [ecx] "={ecx}" (ecx7),
              [edx] "={edx}" (edx7),
            : [in_eax] "{eax}" (@as(u32, 7)),
              [in_ecx] "{ecx}" (@as(u32, 0)),
        );
        if ((ebx7 & (1 << 3)) != 0) flags |= 1; // BMI1 (TZCNT)

        var max_ext: u32 = undefined;
        var b_ext: u32 = undefined;
        var c_ext: u32 = undefined;
        var d_ext: u32 = undefined;
        asm volatile ("cpuid"
            : [eax] "={eax}" (max_ext),
              [ebx] "={ebx}" (b_ext),
              [ecx] "={ecx}" (c_ext),
              [edx] "={edx}" (d_ext),
            : [in_eax] "{eax}" (@as(u32, 0x80000000)),
        );
        if (max_ext >= 0x80000001) {
            var e1: u32 = undefined;
            var b1: u32 = undefined;
            var c1: u32 = undefined;
            var d1: u32 = undefined;
            asm volatile ("cpuid"
                : [eax] "={eax}" (e1),
                  [ebx] "={ebx}" (b1),
                  [ecx] "={ecx}" (c1),
                  [edx] "={edx}" (d1),
                : [in_eax] "{eax}" (@as(u32, 0x80000001)),
            );
            if ((c1 & (1 << 5)) != 0) flags |= 2; // ABM / LZCNT
        }
    }
    cached_bit_features.store(flags, .release);
    return flags;
}

pub fn emitSetcc(self: *X64Encoder, cc_opcode: u8, reg: u8) !void {
    try self.emitMap1Prefix(false, 0, reg, reg >= 4, cc_opcode);
    try self.emitModRM(3, 0, @intCast(reg & 7));
    // Zero-extend low byte into 32-bit GPR without modifying EFLAGS
    try self.emitMap1Prefix(false, reg, reg, reg >= 4, 0xB6);
    try self.emitModRM(3, @intCast(reg & 7), @intCast(reg & 7));
}

fn emitAluImm32OrScratch(
    self: *X64Encoder,
    modrm_ext: u3,
    alu_reg_op: u8,
    rd: u8,
    imm: i64,
    op_size: u8,
) !void {
    if (imm >= -2147483648 and imm <= 2147483647) {
        try self.emitRex(op_size == 64, 0, 0, rd);
        if (imm >= -128 and imm <= 127) {
            try self.emit(0x83);
            try self.emitModRM(3, modrm_ext, @intCast(rd & 7));
            try self.emit(@bitCast(@as(i8, @intCast(imm))));
        } else {
            try self.emit(0x81);
            try self.emitModRM(3, modrm_ext, @intCast(rd & 7));
            try self.emitImm32(@intCast(imm));
        }
    } else {
        const scratch: u8 = if (rd != @backingInt(X64Reg.r10)) @backingInt(X64Reg.r10) else @backingInt(X64Reg.r11);
        if (scratch >= 8) try self.emit(0x41);
        try self.emit(0x50 + @as(u8, scratch & 7));
        try self.emitMovImm(scratch, imm, 64);
        try self.emitAluRegReg(alu_reg_op, rd, scratch, op_size);
        if (scratch >= 8) try self.emit(0x41);
        try self.emit(0x58 + @as(u8, scratch & 7));
    }
}

fn emitTrapCall(self: *X64Encoder, trap_fn_addr: u64) !void {
    if (builtin.os.tag == .windows) {
        try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, 0x20 });
    }
    try self.emitSlice(&[_]u8{ 0x49, 0xBA });
    try self.emitImm64(@bitCast(trap_fn_addr));
    try self.emitSlice(&[_]u8{ 0x41, 0xFF, 0xD2 });
}

fn emitDivRemX64(self: *X64Encoder, is_signed: bool, instr: MachInstr) !void {
    const is64 = (instr.op_size == 64);
    const is_rem = instr.has_index;
    const width: u8 = if (is64) 64 else 32;
    const rax = @backingInt(X64Reg.rax);
    const rdx = @backingInt(X64Reg.rdx);
    const r9 = @backingInt(X64Reg.r9);
    const r10 = @backingInt(X64Reg.r10);
    const r11 = @backingInt(X64Reg.r11);

    // Move divisor to R9 and dividend to R11 before checking traps or touching RAX/RDX.
    try self.emitMovRegReg(r9, instr.rm, width);
    try self.emitMovRegReg(r11, instr.rn, width);

    try self.emitRex(is64, r9, 0, r9);
    try self.emit(0x85); // test r9, r9
    try self.emitModRM(3, @intCast(r9 & 7), @intCast(r9 & 7));
    try self.emitSlice(&[_]u8{ 0x75, 0x00 }); // jnz skip_div0
    const jnz_div0_patch = self.code.items.len - 1;
    try emitTrapCall(self, @intFromPtr(&jit.triggerDivZeroTrap));
    self.code.items[jnz_div0_patch] = @intCast(self.code.items.len - (jnz_div0_patch + 1));

    var jmp_rem_done_patch: ?usize = null;
    if (is_signed) {
        try self.emitRex(is64, 0, 0, r9);
        try self.emitSlice(&[_]u8{ 0x83, 0xF9, 0xFF }); // cmp r9, -1
        try self.emitSlice(&[_]u8{ 0x75, 0x00 }); // jnz skip_neg1
        const jnz_neg1_patch = self.code.items.len - 1;
        if (is_rem) {
            try self.emitMovImm(r11, 0, 32);
            try self.emitSlice(&[_]u8{ 0xEB, 0x00 }); // jmp done_mov_rd
            jmp_rem_done_patch = self.code.items.len - 1;
        } else {
            const int_min: i64 = if (is64)
                @bitCast(@as(u64, 0x8000000000000000))
            else
                @bitCast(@as(u64, 0x80000000));
            try self.emitMovImm(r10, int_min, width);
            try self.emitAluRegReg(0x39, r11, r10, width); // cmp r11, INT_MIN
            try self.emitSlice(&[_]u8{ 0x75, 0x00 }); // jnz skip_ovf
            const jnz_ovf_patch = self.code.items.len - 1;
            try emitTrapCall(self, @intFromPtr(&jit.triggerIntOverflowTrap));
            self.code.items[jnz_ovf_patch] = @intCast(self.code.items.len - (jnz_ovf_patch + 1));
        }
        self.code.items[jnz_neg1_patch] = @intCast(self.code.items.len - (jnz_neg1_patch + 1));
    }

    if (instr.rd != rax) try self.emit(0x50); // push rax
    if (instr.rd != rdx) try self.emit(0x52); // push rdx
    try self.emitMovRegReg(rax, r11, width);
    if (is_signed) {
        if (is64) {
            try self.emitSlice(&[_]u8{ 0x48, 0x99 }); // cqo
        } else {
            try self.emit(0x99); // cdq
        }
        try self.emitRex(is64, 0, 0, r9);
        try self.emit(0xF7);
        try self.emitModRM(3, 7, @intCast(r9 & 7)); // idiv r9
    } else {
        try self.emitSlice(&[_]u8{ 0x31, 0xD2 }); // xor edx, edx
        try self.emitRex(is64, 0, 0, r9);
        try self.emit(0xF7);
        try self.emitModRM(3, 6, @intCast(r9 & 7)); // div r9
    }
    try self.emitMovRegReg(r11, if (is_rem) rdx else rax, width);
    if (instr.rd != rdx) try self.emit(0x5A); // pop rdx
    if (instr.rd != rax) try self.emit(0x58); // pop rax

    if (jmp_rem_done_patch) |p| {
        self.code.items[p] = @intCast(self.code.items.len - (p + 1));
    }
    try self.emitMovRegReg(instr.rd, r11, width);
}

fn emitShiftReg(self: *X64Encoder, modrm_ext: u3, instr: MachInstr) !void {
    const is64 = (instr.op_size == 64);
    const rcx = @backingInt(X64Reg.rcx);
    if (instr.rm == rcx) {
        try self.emitRex(is64, 0, 0, instr.rd);
        try self.emit(0xD3);
        try self.emitModRM(3, modrm_ext, @intCast(instr.rd & 7));
    } else if (instr.rd == rcx) {
        // Save R10, move value to shift into R10, load shift count into RCX, shift R10, move result to RCX, restore R10
        const r10 = @backingInt(X64Reg.r10);
        try self.emitSlice(&[_]u8{ 0x41, 0x52 }); // push r10
        try self.emitMovRegReg(r10, rcx, 64);
        try self.emitMovRegReg(rcx, instr.rm, 64);
        try self.emitRex(is64, 0, 0, r10);
        try self.emit(0xD3);
        try self.emitModRM(3, modrm_ext, @intCast(r10 & 7));
        try self.emitMovRegReg(rcx, r10, if (is64) 64 else 32);
        try self.emitSlice(&[_]u8{ 0x41, 0x5A }); // pop r10
    } else {
        try self.emit(0x51); // push rcx
        try self.emitMovRegReg(rcx, instr.rm, 64);
        try self.emitRex(is64, 0, 0, instr.rd);
        try self.emit(0xD3);
        try self.emitModRM(3, modrm_ext, @intCast(instr.rd & 7));
        try self.emit(0x59); // pop rcx
    }
}

pub fn emitFloatGpMove(self: *X64Encoder, gp_reg: u8, xmm_idx: u2, is64: bool, to_xmm: bool) !void {
    try self.emit(0x66);
    const rex_w: bool = is64;
    const rex_b: bool = (gp_reg >= 8);
    if (rex_w or rex_b) {
        const rex: u8 = 0x40 | (if (rex_w) @as(u8, 0x08) else 0) | (if (rex_b) @as(u8, 0x01) else 0);
        try self.emit(rex);
    }
    try self.emit(0x0F);
    try self.emit(if (to_xmm) @as(u8, 0x6E) else @as(u8, 0x7E));
    try self.emitModRM(3, @intCast(xmm_idx), @intCast(gp_reg & 7));
}

pub fn encodeScalarOrMemory(self: *X64Encoder, instr: MachInstr) !bool {
    switch (instr.kind) {
        .label => {
            try self.label_offsets.put(instr.jump_target, self.code.items.len);
            try emit_conv.emitCoverageBlockEntry(self, instr.jump_target);
        },
        .mov_imm => {
            try self.emitMovImm(instr.rd, instr.imm, instr.op_size);
        },
        .mov_imm64 => {
            try self.emitMovImm(instr.rd, instr.imm, 64);
        },
        .const_f32_gp => {
            try self.emitMovImm(instr.rd, instr.imm, 32);
        },
        .const_f64_gp => {
            try self.emitMovImm(instr.rd, instr.imm, 64);
        },
        .mov_reg => {
            try self.emitMovRegReg(instr.rd, instr.rn, if (instr.op_size != 0) instr.op_size else 64);
        },
        .add_reg => {
            try self.emitAluRegReg(0x01, instr.rd, instr.rm, instr.op_size);
        },
        .sub_reg => {
            try self.emitAluRegReg(0x29, instr.rd, instr.rm, instr.op_size);
        },
        .and_reg => {
            try self.emitAluRegReg(0x21, instr.rd, instr.rm, if (instr.op_size != 0) instr.op_size else 64);
        },
        .or_reg => {
            try self.emitAluRegReg(0x09, instr.rd, instr.rm, if (instr.op_size != 0) instr.op_size else 64);
        },
        .xor_reg => {
            try self.emitAluRegReg(0x31, instr.rd, instr.rm, if (instr.op_size != 0) instr.op_size else 64);
        },
        .mul_reg => {
            try self.emitMap1Prefix(instr.op_size == 64, instr.rd, instr.rm, false, 0xAF);
            try self.emitModRM(3, @intCast(instr.rd & 7), @intCast(instr.rm & 7));
        },
        .div_s_reg => try emitDivRemX64(self, true, instr),
        .div_u_reg => try emitDivRemX64(self, false, instr),
        .cmp_reg => {
            try self.emitAluRegReg(0x39, instr.rd, instr.rm, instr.op_size);
        },
        .sbb_reg => {
            try self.emitAluRegReg(0x19, instr.rd, instr.rm, if (instr.op_size != 0) instr.op_size else 64);
        },
        .cmp_imm => try emitAluImm32OrScratch(self, 7, 0x39, instr.rd, instr.imm, instr.op_size),
        .add_imm => try emitAluImm32OrScratch(self, 0, 0x01, instr.rd, instr.imm, instr.op_size),
        .sub_imm => try emitAluImm32OrScratch(self, 5, 0x29, instr.rd, instr.imm, instr.op_size),
        .test_reg => {
            try self.emitRex(instr.op_size == 64, instr.rm, 0, instr.rd);
            try self.emit(0x85);
            try self.emitModRM(3, @intCast(instr.rm & 7), @intCast(instr.rd & 7));
        },
        .ucomiss_reg => {
            const is64 = (instr.op_size == 64);
            try emitFloatGpMove(self, instr.rd, 0, is64, true);
            try emitFloatGpMove(self, instr.rm, 1, is64, true);
            if (is64) try self.emit(0x66);
            try self.emitSlice(&[_]u8{ 0x0F, 0x2E, 0xC1 }); // ucomisd/ucomiss xmm0, xmm1
        },
        .sete => try emitSetcc(self, 0x94, instr.rd),
        .setne => try emitSetcc(self, 0x95, instr.rd),
        .setl => try emitSetcc(self, 0x9C, instr.rd),
        .setg => try emitSetcc(self, 0x9F, instr.rd),
        .setle => try emitSetcc(self, 0x9E, instr.rd),
        .setge => try emitSetcc(self, 0x9D, instr.rd),
        .setb => try emitSetcc(self, 0x92, instr.rd),
        .seta => try emitSetcc(self, 0x97, instr.rd),
        .setbe => try emitSetcc(self, 0x96, instr.rd),
        .setae => try emitSetcc(self, 0x93, instr.rd),
        .setp => try emitSetcc(self, 0x9A, instr.rd),
        .setnp => try emitSetcc(self, 0x9B, instr.rd),
        .load_mem, .atomic_load_mem => {
            if (instr.kind == .load_mem and self.is_leaf_no_frame and !instr.has_index and instr.rn == @backingInt(X64Reg.rbp) and instr.mem_offset < 0 and instr.mem_offset != self.ctx_stack_offset) {
                const param_idx: u32 = @intCast(@divExact(-instr.mem_offset, 8) - 1);
                const arg_reg = @import("../unwind.zig").x64IncomingArgReg(param_idx);
                if (instr.rd != arg_reg) try self.emitMovRegReg(instr.rd, arg_reg, 64);
                return true;
            }
            const use_leaf_ctx = (instr.kind == .load_mem and self.is_leaf_no_frame and !instr.has_index and instr.rn == @backingInt(X64Reg.rbp) and instr.mem_offset == self.ctx_stack_offset);
            const eff_rn = if (use_leaf_ctx) self.contextBaseReg() else instr.rn;
            const eff_off = if (use_leaf_ctx) self.contextOffset() else instr.mem_offset;
            if (instr.has_index) {
                try self.emitMemOpSib(&[_]u8{0x8B}, instr.rd, eff_rn, instr.rm, instr.scale, eff_off, instr.op_size == 64);
            } else {
                try self.emitMemOp(&[_]u8{0x8B}, instr.rd, eff_rn, eff_off, instr.op_size == 64);
            }
        },
        .atomic_load_mem8_u => {
            if (instr.has_index) {
                try self.emitMemOpSib(&[_]u8{ 0x0F, 0xB6 }, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, false);
            } else {
                try self.emitMemOp(&[_]u8{ 0x0F, 0xB6 }, instr.rd, instr.rn, instr.mem_offset, false);
            }
        },
        .atomic_load_mem16_u => {
            if (instr.has_index) {
                try self.emitMemOpSib(&[_]u8{ 0x0F, 0xB7 }, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, false);
            } else {
                try self.emitMemOp(&[_]u8{ 0x0F, 0xB7 }, instr.rd, instr.rn, instr.mem_offset, false);
            }
        },
        .atomic_load_mem32_u => {
            if (instr.has_index) {
                try self.emitMemOpSib(&[_]u8{0x8B}, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, false);
            } else {
                try self.emitMemOp(&[_]u8{0x8B}, instr.rd, instr.rn, instr.mem_offset, false);
            }
        },
        .store_mem => {
            if (instr.has_index) {
                try self.emitMemOpSib(&[_]u8{0x89}, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, instr.op_size == 64);
            } else {
                try self.emitMemOp(&[_]u8{0x89}, instr.rd, instr.rn, instr.mem_offset, instr.op_size == 64);
            }
        },
        .atomic_store_mem => {
            if (instr.has_index) {
                try self.emitMemOpSib(&[_]u8{0x89}, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, instr.op_size == 64);
            } else {
                try self.emitMemOp(&[_]u8{0x89}, instr.rd, instr.rn, instr.mem_offset, instr.op_size == 64);
            }
            try self.emitSlice(&[_]u8{ 0x0F, 0xAE, 0xF0 });
        },
        .atomic_store_mem8 => {
            const need_rex = (instr.rd >= 4 and instr.rd < 8);
            if (instr.has_index) {
                try self.emitMemOpSibEx(&[_]u8{0x88}, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, false, need_rex);
            } else {
                try self.emitMemOpEx(&[_]u8{0x88}, instr.rd, instr.rn, instr.mem_offset, false, need_rex);
            }
            try self.emitSlice(&[_]u8{ 0x0F, 0xAE, 0xF0 });
        },
        .atomic_store_mem16 => {
            try self.emit(0x66);
            if (instr.has_index) {
                try self.emitMemOpSib(&[_]u8{0x89}, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, false);
            } else {
                try self.emitMemOp(&[_]u8{0x89}, instr.rd, instr.rn, instr.mem_offset, false);
            }
            try self.emitSlice(&[_]u8{ 0x0F, 0xAE, 0xF0 });
        },
        .atomic_store_mem32 => {
            if (instr.has_index) {
                try self.emitMemOpSib(&[_]u8{0x89}, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, false);
            } else {
                try self.emitMemOp(&[_]u8{0x89}, instr.rd, instr.rn, instr.mem_offset, false);
            }
            try self.emitSlice(&[_]u8{ 0x0F, 0xAE, 0xF0 });
        },
        .atomic_rmw_add_mem => {
            try self.emit(0xF0);
            if (instr.has_index) {
                try self.emitMemOpSib(&[_]u8{ 0x0F, 0xC1 }, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, instr.op_size == 64);
            } else {
                try self.emitMemOp(&[_]u8{ 0x0F, 0xC1 }, instr.rd, instr.rn, instr.mem_offset, instr.op_size == 64);
            }
        },
        .atomic_rmw8_add_u_mem => {
            try self.emit(0xF0);
            if (instr.has_index) {
                try self.emitMemOpSib(&[_]u8{ 0x0F, 0xC0 }, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, false);
            } else {
                try self.emitMemOp(&[_]u8{ 0x0F, 0xC0 }, instr.rd, instr.rn, instr.mem_offset, false);
            }
        },
        .atomic_rmw16_add_u_mem => {
            try self.emit(0x66);
            try self.emit(0xF0);
            if (instr.has_index) {
                try self.emitMemOpSib(&[_]u8{ 0x0F, 0xC1 }, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, false);
            } else {
                try self.emitMemOp(&[_]u8{ 0x0F, 0xC1 }, instr.rd, instr.rn, instr.mem_offset, false);
            }
        },
        .atomic_rmw32_add_u_mem => {
            try self.emit(0xF0);
            if (instr.has_index) {
                try self.emitMemOpSib(&[_]u8{ 0x0F, 0xC1 }, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, false);
            } else {
                try self.emitMemOp(&[_]u8{ 0x0F, 0xC1 }, instr.rd, instr.rn, instr.mem_offset, false);
            }
        },
        .load_mem8_s => {
            if (instr.has_index) try self.emitMemOpSib(&[_]u8{ 0x0F, 0xBE }, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, true) else try self.emitMemOp(&[_]u8{ 0x0F, 0xBE }, instr.rd, instr.rn, instr.mem_offset, true);
        },
        .load_mem8_u => {
            if (instr.has_index) try self.emitMemOpSib(&[_]u8{ 0x0F, 0xB6 }, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, false) else try self.emitMemOp(&[_]u8{ 0x0F, 0xB6 }, instr.rd, instr.rn, instr.mem_offset, false);
        },
        .load_mem16_s => {
            if (instr.has_index) try self.emitMemOpSib(&[_]u8{ 0x0F, 0xBF }, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, true) else try self.emitMemOp(&[_]u8{ 0x0F, 0xBF }, instr.rd, instr.rn, instr.mem_offset, true);
        },
        .load_mem16_u => {
            if (instr.has_index) try self.emitMemOpSib(&[_]u8{ 0x0F, 0xB7 }, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, false) else try self.emitMemOp(&[_]u8{ 0x0F, 0xB7 }, instr.rd, instr.rn, instr.mem_offset, false);
        },
        .load_mem32_s => {
            if (instr.has_index) try self.emitMemOpSib(&[_]u8{0x63}, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, true) else try self.emitMemOp(&[_]u8{0x63}, instr.rd, instr.rn, instr.mem_offset, true);
        },
        .load_mem32_u => {
            if (instr.has_index) try self.emitMemOpSib(&[_]u8{0x8B}, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, false) else try self.emitMemOp(&[_]u8{0x8B}, instr.rd, instr.rn, instr.mem_offset, false);
        },
        .movsx8 => {
            try self.emitMap1Prefix(instr.op_size == 64, instr.rd, instr.rn, false, 0xBE);
            try self.emitModRM(3, @intCast(instr.rd & 7), @intCast(instr.rn & 7));
        },
        .movsx16 => {
            try self.emitMap1Prefix(instr.op_size == 64, instr.rd, instr.rn, false, 0xBF);
            try self.emitModRM(3, @intCast(instr.rd & 7), @intCast(instr.rn & 7));
        },
        .movsxd => {
            try self.emitRex(true, instr.rd, 0, instr.rn);
            try self.emit(0x63);
            try self.emitModRM(3, @intCast(instr.rd & 7), @intCast(instr.rn & 7));
        },
        .store_mem8 => {
            const need_rex = (instr.rd >= 4 and instr.rd < 8);
            if (instr.has_index) try self.emitMemOpSibEx(&[_]u8{0x88}, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, false, need_rex) else try self.emitMemOpEx(&[_]u8{0x88}, instr.rd, instr.rn, instr.mem_offset, false, need_rex);
        },
        .store_mem16 => {
            try self.emitSlice(&[_]u8{0x66});
            if (instr.has_index) try self.emitMemOpSib(&[_]u8{0x89}, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, false) else try self.emitMemOp(&[_]u8{0x89}, instr.rd, instr.rn, instr.mem_offset, false);
        },
        .store_mem32 => {
            if (instr.has_index) try self.emitMemOpSib(&[_]u8{0x89}, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, false) else try self.emitMemOp(&[_]u8{0x89}, instr.rd, instr.rn, instr.mem_offset, false);
        },
        .lea => {
            if (instr.has_index) {
                try self.emitMemOpSib(&[_]u8{0x8D}, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, instr.op_size == 64);
            } else {
                try self.emitMemOp(&[_]u8{0x8D}, instr.rd, instr.rn, instr.mem_offset, instr.op_size == 64);
            }
        },
        .f_load => {
            // Load raw IEEE-754 float bits into GP register rd (bit-exact NaN preservation)
            if (instr.has_index) {
                try self.emitMemOpSib(&[_]u8{0x8B}, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, instr.op_size == 64);
            } else {
                try self.emitMemOp(&[_]u8{0x8B}, instr.rd, instr.rn, instr.mem_offset, instr.op_size == 64);
            }
        },
        .f_store => {
            if (instr.has_index) {
                try self.emitMemOpSib(&[_]u8{0x89}, instr.rd, instr.rn, instr.rm, instr.scale, instr.mem_offset, instr.op_size == 64);
            } else {
                try self.emitMemOp(&[_]u8{0x89}, instr.rd, instr.rn, instr.mem_offset, instr.op_size == 64);
            }
        },
        .push_reg => {
            if (instr.rd >= 8) try self.emit(0x41);
            try self.emit(0x50 + @as(u8, instr.rd & 7));
        },
        .pop_reg => {
            if (instr.rd >= 8) try self.emit(0x41);
            try self.emit(0x58 + @as(u8, instr.rd & 7));
        },
        .jmp => {
            try self.emit(0xE9);
            try self.jump_patches.append(.{
                .patch_pos = self.code.items.len,
                .target_label = instr.jump_target,
            });
            try self.emitImm32(0);
        },
        .jcc => {
            if (instr.has_index) {
                try emit_conv.emitPgoBranchInstrumentation(self, instr);
            }

            try self.emit(0x0F);
            try self.emit(@as(u8, @intCast(instr.imm & 0xFF)));
            try self.jump_patches.append(.{
                .patch_pos = self.code.items.len,
                .target_label = instr.jump_target,
            });
            try self.emitImm32(0);
        },
        .shl_reg => try emitShiftReg(self, 4, instr),
        .shr_s_reg => try emitShiftReg(self, 7, instr),
        .shr_u_reg => try emitShiftReg(self, 5, instr),
        .rotl_reg => try emitShiftReg(self, 0, instr),
        .rotr_reg => try emitShiftReg(self, 1, instr),
        .clz_reg => {
            const is64 = (instr.op_size == 64);
            if ((queryBitFeatures() & 2) != 0) {
                try self.emit(0xF3);
                try self.emitMap1Prefix(is64, instr.rd, instr.rn, false, 0xBD);
                try self.emitModRM(3, @intCast(instr.rd & 7), @intCast(instr.rn & 7));
            } else {
                const bits_imm: i64 = if (is64) 64 else 32;
                const xor_imm: i8 = if (is64) 63 else 31;
                const r11 = @backingInt(X64Reg.r11);
                try self.emitMovImm(r11, bits_imm, 32);
                try self.emitMap1Prefix(is64, instr.rd, instr.rn, false, 0xBD);
                try self.emitModRM(3, @intCast(instr.rd & 7), @intCast(instr.rn & 7));
                try self.emitRex(is64, 0, 0, instr.rd);
                try self.emitSlice(&[_]u8{0x83});
                try self.emitModRM(3, 6, @intCast(instr.rd & 7));
                try self.emit(@bitCast(xor_imm));
                try self.emitRex(is64, instr.rn, 0, instr.rn);
                try self.emit(0x85);
                try self.emitModRM(3, @intCast(instr.rn & 7), @intCast(instr.rn & 7));
                try self.emitMap1Prefix(is64, instr.rd, r11, false, 0x44);
                try self.emitModRM(3, @intCast(instr.rd & 7), @intCast(r11 & 7));
            }
        },
        .ctz_reg => {
            const is64 = (instr.op_size == 64);
            if ((queryBitFeatures() & 1) != 0) {
                try self.emit(0xF3);
                try self.emitMap1Prefix(is64, instr.rd, instr.rn, false, 0xBC);
                try self.emitModRM(3, @intCast(instr.rd & 7), @intCast(instr.rn & 7));
            } else {
                const bits_imm: i64 = if (is64) 64 else 32;
                const r11 = @backingInt(X64Reg.r11);
                try self.emitMovImm(r11, bits_imm, 32);
                try self.emitMap1Prefix(is64, instr.rd, instr.rn, false, 0xBC);
                try self.emitModRM(3, @intCast(instr.rd & 7), @intCast(instr.rn & 7));
                try self.emitRex(is64, instr.rn, 0, instr.rn);
                try self.emit(0x85);
                try self.emitModRM(3, @intCast(instr.rn & 7), @intCast(instr.rn & 7));
                try self.emitMap1Prefix(is64, instr.rd, r11, false, 0x44);
                try self.emitModRM(3, @intCast(instr.rd & 7), @intCast(r11 & 7));
            }
        },
        .popcnt_reg => {
            try self.emit(0xF3);
            try self.emitMap1Prefix(instr.op_size == 64, instr.rd, instr.rn, false, 0xB8);
            try self.emitModRM(3, @intCast(instr.rd & 7), @intCast(instr.rn & 7));
        },
        .cmov_ne => {
            try self.emitMap1Prefix(true, instr.rd, instr.rn, false, 0x45);
            try self.emitModRM(3, @intCast(instr.rd & 7), @intCast(instr.rn & 7));
        },
        .cmov_e => {
            try self.emitMap1Prefix(true, instr.rd, instr.rn, false, 0x44);
            try self.emitModRM(3, @intCast(instr.rd & 7), @intCast(instr.rn & 7));
        },
        .f32_add_gp, .f32_sub_gp, .f32_mul_gp, .f32_div_gp, .f64_add_gp, .f64_sub_gp, .f64_mul_gp, .f64_div_gp => {
            const is64 = (instr.kind == .f64_add_gp or instr.kind == .f64_sub_gp or
                instr.kind == .f64_mul_gp or instr.kind == .f64_div_gp);
            try emitFloatGpMove(self, instr.rn, 0, is64, true);
            try emitFloatGpMove(self, instr.rm, 1, is64, true);
            const sse_prefix: u8 = if (is64) 0xF2 else 0xF3;
            const sse_op: u8 = switch (instr.kind) {
                .f32_add_gp, .f64_add_gp => 0x58,
                .f32_sub_gp, .f64_sub_gp => 0x5C,
                .f32_mul_gp, .f64_mul_gp => 0x59,
                .f32_div_gp, .f64_div_gp => 0x5E,
                else => unreachable,
            };
            try self.emitSlice(&[_]u8{ sse_prefix, 0x0F, sse_op, 0xC1 });
            if (is64) try self.emit(0x66);
            try self.emitSlice(&[_]u8{ 0x0F, 0x2E, 0xC0 });
            const jp_skip: u8 = if (is64) 0x0F else 0x0B;
            try self.emitSlice(&[_]u8{ 0x7B, jp_skip }); // jnp skip if ordered (not NaN)
            if (is64) {
                try self.emitSlice(&[_]u8{ 0x49, 0xBB });
                try self.emitImm64(@bitCast(@as(u64, 0x7FF8000000000000)));
                try self.emitSlice(&[_]u8{ 0x66, 0x49, 0x0F, 0x6E, 0xC3 }); // movq xmm0, r11
            } else {
                try self.emitSlice(&[_]u8{ 0x41, 0xBB });
                try self.emitImm32(@bitCast(@as(u32, 0x7FC00000)));
                try self.emitSlice(&[_]u8{ 0x66, 0x41, 0x0F, 0x6E, 0xC3 });
            }
            try emitFloatGpMove(self, instr.rd, 0, is64, false);
        },
        .f32_fma_helper, .f64_fma_helper => {
            const is64 = (instr.kind == .f64_fma_helper);
            const rc: u8 = @intCast(instr.imm);
            try emitFloatGpMove(self, instr.rn, 0, is64, true);
            try emitFloatGpMove(self, instr.rm, 1, is64, true);
            try emitFloatGpMove(self, rc, 2, is64, true);
            if (@import("../../vm/cpu.zig").hasFeature(.fma)) {
                // VFMADD213SS / VFMADD213SD xmm0, xmm1, xmm2 (xmm0 = xmm1 * xmm0 + xmm2)
                const byte2: u8 = if (is64) 0xF1 else 0x71;
                try self.emitSlice(&[_]u8{ 0xC4, 0xE2, byte2, 0xA9, 0xC2 });
            } else {
                const sse_prefix: u8 = if (is64) 0xF2 else 0xF3;
                try self.emitSlice(&[_]u8{ sse_prefix, 0x0F, 0x59, 0xC1 }); // mulss/mulsd xmm0, xmm1
                try self.emitSlice(&[_]u8{ sse_prefix, 0x0F, 0x58, 0xC2 }); // addss/addsd xmm0, xmm2
            }
            if (is64) try self.emit(0x66);
            try self.emitSlice(&[_]u8{ 0x0F, 0x2E, 0xC0 }); // ucomisd/ucomiss xmm0, xmm0
            const jp_skip: u8 = if (is64) 0x0F else 0x0B;
            try self.emitSlice(&[_]u8{ 0x7B, jp_skip });
            if (is64) {
                try self.emitSlice(&[_]u8{ 0x49, 0xBB });
                try self.emitImm64(@bitCast(@as(u64, 0x7FF8000000000000)));
                try self.emitSlice(&[_]u8{ 0x66, 0x49, 0x0F, 0x6E, 0xC3 });
            } else {
                try self.emitSlice(&[_]u8{ 0x41, 0xBB });
                try self.emitImm32(@bitCast(@as(u32, 0x7FC00000)));
                try self.emitSlice(&[_]u8{ 0x66, 0x41, 0x0F, 0x6E, 0xC3 });
            }
            try emitFloatGpMove(self, instr.rd, 0, is64, false);
        },
        .f_abs_gp => {
            const is64 = (instr.op_size == 64);
            try self.emitMovRegReg(instr.rd, instr.rn, if (is64) 64 else 32);
            if (is64) {
                try self.emitRex(true, 0, 0, instr.rd);
                try self.emitSlice(&[_]u8{ 0x0F, 0xBA });
                try self.emitModRM(3, 6, @intCast(instr.rd & 7)); // BTR rd, 63
                try self.emit(63);
            } else {
                try self.emitRex(false, 0, 0, instr.rd);
                try self.emit(0x81);
                try self.emitModRM(3, 4, @intCast(instr.rd & 7)); // AND r32, 0x7FFFFFFF
                try self.emitImm32(0x7FFFFFFF);
            }
        },
        .f_neg_gp => {
            const is64 = (instr.op_size == 64);
            try self.emitMovRegReg(instr.rd, instr.rn, if (is64) 64 else 32);
            if (is64) {
                try self.emitRex(true, 0, 0, instr.rd);
                try self.emitSlice(&[_]u8{ 0x0F, 0xBA });
                try self.emitModRM(3, 7, @intCast(instr.rd & 7)); // BTC rd, 63
                try self.emit(63);
            } else {
                try self.emitRex(false, 0, 0, instr.rd);
                try self.emit(0x81);
                try self.emitModRM(3, 6, @intCast(instr.rd & 7)); // XOR r32, 0x80000000
                try self.emitImm32(@bitCast(@as(u32, 0x80000000)));
            }
        },
        .f_sqrt_gp => {
            const is64 = (instr.op_size == 64);
            try emitFloatGpMove(self, instr.rn, 0, is64, true);
            const sse_prefix: u8 = if (is64) 0xF2 else 0xF3;
            try self.emitSlice(&[_]u8{ sse_prefix, 0x0F, 0x51, 0xC0 }); // sqrtsd/sqrtss xmm0, xmm0
            if (is64) try self.emit(0x66);
            try self.emitSlice(&[_]u8{ 0x0F, 0x2E, 0xC0 }); // ucomisd/ucomiss xmm0, xmm0
            const jp_skip: u8 = if (is64) 0x0F else 0x0B;
            try self.emitSlice(&[_]u8{ 0x7B, jp_skip });
            if (is64) {
                try self.emitSlice(&[_]u8{ 0x49, 0xBB });
                try self.emitImm64(@bitCast(@as(u64, 0x7FF8000000000000)));
                try self.emitSlice(&[_]u8{ 0x66, 0x49, 0x0F, 0x6E, 0xC3 });
            } else {
                try self.emitSlice(&[_]u8{ 0x41, 0xBB });
                try self.emitImm32(@bitCast(@as(u32, 0x7FC00000)));
                try self.emitSlice(&[_]u8{ 0x66, 0x41, 0x0F, 0x6E, 0xC3 });
            }
            try emitFloatGpMove(self, instr.rd, 0, is64, false);
        },
        .conv_op => try emit_conv.emitConvOp(self, instr),
        else => return false,
    }
    return true;
}
