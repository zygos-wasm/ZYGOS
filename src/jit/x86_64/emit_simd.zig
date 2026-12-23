const std = @import("std");
const builtin = @import("builtin");
const jit = @import("../../jit_impl.zig");
const cpu = @import("../../vm/cpu.zig");
const MachInstr = jit.MachInstr;
const X64Reg = jit.X64Reg;
const JitContext = jit.JitContext;
const jit_notify = jit.jit_notify;
const jit_wait32 = jit.jit_wait32;
const jit_memory_copy = jit.jit_memory_copy;
const jit_memory_fill = jit.jit_memory_fill;
const jit_throw_exception = jit.jit_throw_exception;
const X64Encoder = @import("encoder.zig").X64Encoder;
const registers = @import("registers.zig");
const TruncSatKind = @import("../selector/mach.zig").TruncSatKind;

const Avx512SubFeatures = packed struct(u8) {
    initialized: bool = false,
    avx512bw: bool = false,
    avx512vl: bool = false,
    avx512vnni: bool = false,
    avx512vpopcntdq: bool = false,
    avx_vnni: bool = false,
    avx10_1: bool = false,
    avx10_2: bool = false,
};

var cached_avx512_sub: std.atomic.Value(u8) = std.atomic.Value(u8).init(0);

pub fn queryAvx512SubFeatures() Avx512SubFeatures {
    const raw = cached_avx512_sub.load(.acquire);
    if (raw != 0) return @bitCast(raw);
    var res = Avx512SubFeatures{ .initialized = true };
    if (builtin.cpu.arch == .x86_64 and cpu.hasFeature(.avx512f)) {
        var eax: u32 = undefined;
        var ebx: u32 = undefined;
        var ecx: u32 = undefined;
        var edx: u32 = undefined;
        asm volatile (
            \\push %%rbx
            \\cpuid
            \\mov %%ebx, %%esi
            \\pop %%rbx
            : [eax] "={eax}" (eax),
              [ebx] "={esi}" (ebx),
              [ecx] "={ecx}" (ecx),
              [edx] "={edx}" (edx),
            : [leaf] "{eax}" (@as(u32, 7)),
              [sub] "{ecx}" (@as(u32, 0)),
        );
        res.avx512bw = (ebx & (1 << 30)) != 0;
        res.avx512vl = (ebx & (1 << 31)) != 0;
        res.avx512vnni = (ecx & (1 << 11)) != 0;
        res.avx512vpopcntdq = (ecx & (1 << 14)) != 0;
        if (eax >= 1) {
            var eax1: u32 = undefined;
            var ebx1: u32 = undefined;
            var ecx1: u32 = undefined;
            var edx1: u32 = undefined;
            asm volatile (
                \\push %%rbx
                \\cpuid
                \\mov %%ebx, %%esi
                \\pop %%rbx
                : [eax] "={eax}" (eax1),
                  [ebx] "={esi}" (ebx1),
                  [ecx] "={ecx}" (ecx1),
                  [edx] "={edx}" (edx1),
                : [leaf] "{eax}" (@as(u32, 7)),
                  [sub] "{ecx}" (@as(u32, 1)),
            );
            res.avx_vnni = cpu.hasFeature(.avx2) and (eax1 & (1 << 4)) != 0;
        }
    } else if (builtin.cpu.arch == .x86_64 and cpu.hasFeature(.avx2)) {
        var max7: u32 = undefined;
        var ebx0: u32 = undefined;
        var ecx0: u32 = undefined;
        var edx0: u32 = undefined;
        asm volatile (
            \\push %%rbx
            \\cpuid
            \\mov %%ebx, %%esi
            \\pop %%rbx
            : [eax] "={eax}" (max7),
              [ebx] "={esi}" (ebx0),
              [ecx] "={ecx}" (ecx0),
              [edx] "={edx}" (edx0),
            : [leaf] "{eax}" (@as(u32, 7)),
              [sub] "{ecx}" (@as(u32, 0)),
        );
        if (max7 >= 1) {
            var eax1: u32 = undefined;
            var ebx1: u32 = undefined;
            var ecx1: u32 = undefined;
            var edx1: u32 = undefined;
            asm volatile (
                \\push %%rbx
                \\cpuid
                \\mov %%ebx, %%esi
                \\pop %%rbx
                : [eax] "={eax}" (eax1),
                  [ebx] "={esi}" (ebx1),
                  [ecx] "={ecx}" (ecx1),
                  [edx] "={edx}" (edx1),
                : [leaf] "{eax}" (@as(u32, 7)),
                  [sub] "{ecx}" (@as(u32, 1)),
            );
            res.avx_vnni = (eax1 & (1 << 4)) != 0;
        }
        const avx10_ver = cpu.avx10Version();
        res.avx10_1 = avx10_ver >= 1;
        res.avx10_2 = avx10_ver >= 2;
    }
    cached_avx512_sub.store(@bitCast(res), .release);
    return res;
}

pub fn emitAllocSimdPoolSlot(self: *X64Encoder) !void {
    try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), self.contextBaseReg(), self.contextOffset(), true);

    const simd_idx_off: i32 = @intCast(@offsetOf(JitContext, "simd_index"));
    const simd_pool_off: i32 = @intCast(@offsetOf(JitContext, "simd_pool"));

    try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rax), @backingInt(X64Reg.r11), simd_idx_off, true);
    try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xC0, 0x01 });
    try self.emitSlice(&[_]u8{ 0x48, 0x25, 0xFF, 0x03, 0x00, 0x00 });
    try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.rax), @backingInt(X64Reg.r11), simd_idx_off, true);
    try self.emitSlice(&[_]u8{ 0x48, 0xC1, 0xE0, 0x04 });
    try self.emitSlice(&[_]u8{ 0x49, 0x03, 0xC3 });
    try self.emitSlice(&[_]u8{ 0x48, 0x05 });
    try self.emitImm32(simd_pool_off);
}

fn emitCallR11(self: *X64Encoder, target_ptr: usize) !void {
    const is_win = (builtin.os.tag == .windows);
    if (is_win) {
        try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, 0x20 });
    }
    try self.emitMovImm(@backingInt(X64Reg.r11), @intCast(target_ptr), 64);
    try self.emitRex(false, 0, 0, @backingInt(X64Reg.r11));
    try self.emit(0xFF);
    try self.emitModRM(3, 2, @backingInt(X64Reg.r11) & 7);
    if (is_win) {
        try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, 0x20 });
    }
}

fn emitPushReg(self: *X64Encoder, reg: u8) !void {
    if (reg >= 8) try self.emit(0x41);
    try self.emit(0x50 + @as(u8, reg & 7));
}

fn emitPopReg(self: *X64Encoder, reg: u8) !void {
    if (reg >= 8) try self.emit(0x41);
    try self.emit(0x58 + @as(u8, reg & 7));
}

fn emitMemBulkHelper(self: *X64Encoder, instr: MachInstr, target_fn: usize) !void {
    const is_win = (builtin.os.tag == .windows);
    const arg1 = if (is_win) @backingInt(X64Reg.rcx) else @backingInt(X64Reg.rdi);
    const arg2 = if (is_win) @backingInt(X64Reg.rdx) else @backingInt(X64Reg.rsi);
    const arg3 = if (is_win) @backingInt(X64Reg.r8) else @backingInt(X64Reg.rdx);
    const arg4 = if (is_win) @backingInt(X64Reg.r9) else @backingInt(X64Reg.rcx);

    try emitPushReg(self, instr.rd);
    try emitPushReg(self, instr.rn);
    try emitPushReg(self, instr.rm);
    try emitPopReg(self, arg4);
    try emitPopReg(self, arg3);
    try emitPopReg(self, arg2);

    try self.emitMemOp(&[_]u8{0x8B}, arg1, @backingInt(X64Reg.rbp), self.contextOffset(), true);

    try emitCallR11(self, target_fn);
}

pub fn emitVex128Mem(self: *X64Encoder, opcode: u8, xmm: u3, base: u8) !void {
    const low3: u3 = @intCast(base & 7);
    if (base >= 8) {
        try self.emitSlice(&[_]u8{ 0xC4, 0xC1, 0x7A, opcode });
    } else {
        try self.emitSlice(&[_]u8{ 0xC5, 0xFA, opcode });
    }
    if (low3 == 4) {
        try self.emitModRM(0, xmm, 4);
        try self.emit(0x24);
    } else if (low3 == 5) {
        try self.emitModRM(1, xmm, 5);
        try self.emit(0x00);
    } else {
        try self.emitModRM(0, xmm, low3);
    }
}

pub fn encodeSimdOrRuntimeHelper(self: *X64Encoder, instr: MachInstr) !bool {
    switch (instr.kind) {
        .simd_v128_load_helper => {
            try self.emitMovRegReg(@backingInt(X64Reg.r9), instr.rn, 64);
            try emitAllocSimdPoolSlot(self);

            const mem_base_off = (@import("../selector/mach.zig").memoryContextOffsets(@intCast(instr.op_size)) orelse return error.UnsupportedInstruction).base_off;
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.r11), mem_base_off, true);

            try self.emitMovRegReg(@backingInt(X64Reg.r11), @backingInt(X64Reg.r9), 64);
            const is_mem64 = if (self.cfg) |c| c.is_mem64 else false;
            if (!is_mem64) {
                try self.emitMovRegReg(@backingInt(X64Reg.r11), @backingInt(X64Reg.r11), 32);
            }
            try self.emitSlice(&[_]u8{ 0x4D, 0x03, 0xD3 });

            if (instr.imm > 0) {
                try self.emitSlice(&[_]u8{ 0x49, 0x81, 0xC2 });
                try self.emitImm32(@intCast(instr.imm));
            }

            if (cpu.hasFeature(.avx)) {
                try emitVex128Mem(self, 0x6F, 0, @backingInt(X64Reg.r10));
                try emitVex128Mem(self, 0x7F, 0, @backingInt(X64Reg.rax));
            } else {
                try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 0, @backingInt(X64Reg.r10), 0, false);
                try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x7F }, 0, @backingInt(X64Reg.rax), 0, false);
            }

            if (instr.rd != @backingInt(X64Reg.rax)) {
                try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
            }
        },
        .simd_v128_const_helper => {
            try emitAllocSimdPoolSlot(self);

            const val = self.cfg.?.simd_consts.items[@intCast(instr.imm)];
            const low: u64 = @truncate(val);
            const high: u64 = @truncate(val >> 64);

            try self.emitMovImm(@backingInt(X64Reg.r10), @bitCast(low), 64);
            try self.emitMovImm(@backingInt(X64Reg.r11), @bitCast(high), 64);

            try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rax), 0, true);
            try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r11), @backingInt(X64Reg.rax), 8, true);

            if (instr.rd != @backingInt(X64Reg.rax)) {
                try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
            }
        },
        .simd_i8x16_add_helper,
        .simd_i16x8_add_helper,
        .simd_i32x4_add_helper,
        .simd_i64x2_add_helper,
        .simd_i16x8_sub_helper,
        .simd_i32x4_sub_helper,
        .simd_i64x2_sub_helper,
        .simd_v128_and_helper,
        .simd_v128_or_helper,
        .simd_v128_xor_helper,
        => {
            const use_avx = cpu.hasFeature(.avx);
            if (use_avx) {
                try emitVex128Mem(self, 0x6F, 0, instr.rn);
                try emitVex128Mem(self, 0x6F, 1, instr.rm);
            } else {
                try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 0, instr.rn, 0, false);
                try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 1, instr.rm, 0, false);
            }
            try emitAllocSimdPoolSlot(self);
            const op2: u8 = switch (instr.kind) {
                .simd_i8x16_add_helper => 0xFC,
                .simd_i16x8_add_helper => 0xFD,
                .simd_i32x4_add_helper => 0xFE,
                .simd_i64x2_add_helper => 0xD4,
                .simd_i16x8_sub_helper => 0xF9,
                .simd_i32x4_sub_helper => 0xFA,
                .simd_i64x2_sub_helper => 0xFB,
                .simd_v128_and_helper => 0xDB,
                .simd_v128_or_helper => 0xEB,
                .simd_v128_xor_helper => 0xEF,
                else => unreachable,
            };
            if (use_avx) {
                try self.emitSlice(&[_]u8{ 0xC5, 0xF9, op2, 0xC1 });
                try emitVex128Mem(self, 0x7F, 0, @backingInt(X64Reg.rax));
            } else {
                try self.emitSlice(&[_]u8{ 0x66, 0x0F, op2, 0xC1 });
                try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x7F }, 0, @backingInt(X64Reg.rax), 0, false);
            }
            if (instr.rd != @backingInt(X64Reg.rax)) try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
        },
        .simd_v128_not_helper => {
            const sub = queryAvx512SubFeatures();
            const use_avx = cpu.hasFeature(.avx);
            if (use_avx) {
                try emitVex128Mem(self, 0x6F, 0, instr.rn);
            } else {
                try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 0, instr.rn, 0, false);
            }
            try emitAllocSimdPoolSlot(self);

            if (cpu.hasFeature(.avx512f) and sub.avx512vl) {
                try self.emitEvexVpternlogd(0, 0, 0, 0x55, 0); // vpternlogd xmm0, xmm0, xmm0, ~A
                try emitVex128Mem(self, 0x7F, 0, @backingInt(X64Reg.rax));
            } else if (use_avx) {
                try self.emitSlice(&[_]u8{ 0xC5, 0xF1, 0x76, 0xC9 }); // vpcmpeqd xmm1, xmm1, xmm1
                try self.emitSlice(&[_]u8{ 0xC5, 0xF9, 0xEF, 0xC1 }); // vpxor xmm0, xmm0, xmm1
                try emitVex128Mem(self, 0x7F, 0, @backingInt(X64Reg.rax));
            } else {
                try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x76, 0xC9 });
                try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xDF, 0xC1 });
                try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x7F }, 0, @backingInt(X64Reg.rax), 0, false);
            }

            if (instr.rd != @backingInt(X64Reg.rax)) {
                try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
            }
        },
        .avx512_vpternlogd_helper => try emitVpternlogdHelper(self, instr),
        .avx512_vpopcntdq_helper => try emitVpopcntdqHelper(self, instr),
        .avx512_vpmaddwd_helper => try emitVpmaddwdHelper(self, instr),
        .avx512_vpdpbusd_helper => try emitVpdpbusdHelper(self, instr),
        .relaxed_fma_helper => try emitRelaxedFmaHelper(self, instr),
        .trunc_sat_op => try emitTruncSatOp(self, instr),
        .v128_load_xmm => {
            if (cpu.hasFeature(.avx)) {
                try emitVex128Mem(self, 0x6F, @intCast(instr.rd & 7), instr.rn);
            } else {
                try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, instr.rd & 7, instr.rn, 0, false);
            }
        },
        .v128_store_pool_xmm => {
            try emitAllocSimdPoolSlot(self);
            if (cpu.hasFeature(.avx)) {
                try emitVex128Mem(self, 0x7F, @intCast(instr.rn & 7), @backingInt(X64Reg.rax));
            } else {
                try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x7F }, instr.rn & 7, @backingInt(X64Reg.rax), 0, false);
            }
            if (instr.rd != @backingInt(X64Reg.rax)) try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
        },
        .v128_add, .v128_sub, .v128_and_xmm, .v128_or_xmm, .v128_xor_xmm => {
            const op2: u8 = switch (instr.kind) {
                .v128_add => switch (instr.op_size) {
                    16 => 0xFD,
                    32 => 0xFE,
                    64 => 0xD4,
                    else => 0xFC,
                },
                .v128_sub => switch (instr.op_size) {
                    8 => 0xF8,
                    16 => 0xF9,
                    64 => 0xFB,
                    else => 0xFA,
                },
                .v128_and_xmm => 0xDB,
                .v128_or_xmm => 0xEB,
                .v128_xor_xmm => 0xEF,
                else => unreachable,
            };
            try self.emit(0x66);
            try self.emitRex(false, instr.rd, 0, instr.rn);
            try self.emitSlice(&[_]u8{ 0x0F, op2 });
            try self.emitModRM(3, @intCast(instr.rd & 7), @intCast(instr.rn & 7));
        },
        .atomic_notify_helper => {
            const is_win = (builtin.os.tag == .windows);
            const arg1 = if (is_win) @backingInt(X64Reg.rcx) else @backingInt(X64Reg.rdi);
            const arg2 = if (is_win) @backingInt(X64Reg.rdx) else @backingInt(X64Reg.rsi);
            const arg3 = if (is_win) @backingInt(X64Reg.r8) else @backingInt(X64Reg.rdx);
            const arg4 = if (is_win) @backingInt(X64Reg.r9) else @backingInt(X64Reg.rcx);

            try self.emitMovRegReg(@backingInt(X64Reg.r9), instr.rn, 64);
            try self.emitMovRegReg(@backingInt(X64Reg.r10), instr.rm, 64);

            try self.emitMovRegReg(arg2, @backingInt(X64Reg.r9), 64);
            try self.emitMovRegReg(arg4, @backingInt(X64Reg.r10), 64);
            try self.emitMovImm(arg3, @intCast(instr.imm), 32);
            try self.emitMemOp(&[_]u8{0x8B}, arg1, @backingInt(X64Reg.rbp), self.contextOffset(), true);

            try emitCallR11(self, @intFromPtr(&jit_notify));
            try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
        },
        .atomic_wait32_helper => {
            const is_win = (builtin.os.tag == .windows);
            const arg1 = if (is_win) @backingInt(X64Reg.rcx) else @backingInt(X64Reg.rdi);
            const arg2 = if (is_win) @backingInt(X64Reg.rdx) else @backingInt(X64Reg.rsi);
            const arg3 = if (is_win) @backingInt(X64Reg.r8) else @backingInt(X64Reg.rdx);
            const arg4 = if (is_win) @backingInt(X64Reg.r9) else @backingInt(X64Reg.rcx);

            try self.emitMovRegReg(@backingInt(X64Reg.r9), instr.rn, 64);
            try self.emitMovRegReg(@backingInt(X64Reg.r10), instr.rm, 64);
            try self.emitMovRegReg(@backingInt(X64Reg.r11), instr.op_size, 64);

            try self.emitMovRegReg(arg2, @backingInt(X64Reg.r9), 64);
            if (is_win) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, 0x30 });
                try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r11), @backingInt(X64Reg.rsp), 32, true);
            } else {
                try self.emitMovRegReg(@backingInt(X64Reg.r8), @backingInt(X64Reg.r11), 64);
            }
            try self.emitMovRegReg(arg4, @backingInt(X64Reg.r10), 64);
            try self.emitMovImm(arg3, @intCast(instr.imm), 32);

            try self.emitMemOp(&[_]u8{0x8B}, arg1, @backingInt(X64Reg.rbp), self.contextOffset(), true);

            try self.emitMovImm(@backingInt(X64Reg.r11), @intCast(@intFromPtr(&jit_wait32)), 64);
            try self.emitRex(false, 0, 0, @backingInt(X64Reg.r11));
            try self.emit(0xFF);
            try self.emitModRM(3, 2, @backingInt(X64Reg.r11) & 7);

            if (is_win) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, 0x30 });
            }

            try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
        },
        .memory_copy_helper => {
            try emitMemBulkHelper(self, instr, @intFromPtr(&jit_memory_copy));
        },
        .memory_fill_helper => {
            try emitMemBulkHelper(self, instr, @intFromPtr(&jit_memory_fill));
        },
        .load_exception_param_helper => {
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.rbp), self.contextOffset(), true);
            const base_offset = @offsetOf(JitContext, "caught_exception_vals");
            const offset = @as(i32, @intCast(base_offset + instr.imm * 8));
            try self.emitMemOp(&[_]u8{0x8B}, instr.rd, @backingInt(X64Reg.r11), offset, true);
        },
        .store_exception_param_helper => {
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.rbp), self.contextOffset(), true);
            const base_offset = @offsetOf(JitContext, "caught_exception_vals");
            const offset = @as(i32, @intCast(base_offset + instr.imm * 8));
            try self.emitMemOp(&[_]u8{0x89}, instr.rn, @backingInt(X64Reg.r11), offset, true);
        },
        else => return false,
    }
    return true;
}

fn emitVpternlogdHelper(self: *X64Encoder, instr: MachInstr) !void {
    const sub = queryAvx512SubFeatures();
    const use_avx = cpu.hasFeature(.avx);
    const imm8: u8 = @truncate(@as(u64, @bitCast(instr.imm)));
    if (use_avx) {
        try emitVex128Mem(self, 0x6F, 0, instr.rn);
        try emitVex128Mem(self, 0x6F, 1, instr.rm);
        if (instr.has_index) {
            try emitVex128Mem(self, 0x6F, 2, instr.op_size);
        } else {
            try self.emitSlice(&[_]u8{ 0xC5, 0xE9, 0x76, 0xD2 }); // vpcmpeqd xmm2, xmm2, xmm2
        }
    } else {
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 0, instr.rn, 0, false);
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 1, instr.rm, 0, false);
        if (instr.has_index) {
            try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 2, instr.op_size, 0, false);
        } else {
            try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x76, 0xD2 }); // pcmpeqd xmm2, xmm2
        }
    }

    if (cpu.hasFeature(.avx512f)) {
        const vec_len: u2 = if (sub.avx512vl) 0 else 2;
        try self.emitEvexVpternlogd(0, 1, 2, imm8, vec_len);
    } else if (imm8 == 0xCA) {
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6F, 0xD8 }); // movdqa xmm3, xmm0
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xDB, 0xC1 }); // pand xmm0, xmm1
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xDF, 0xDA }); // pandn xmm3, xmm2
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xEB, 0xC3 }); // por xmm0, xmm3
    } else {
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x76, 0xE4 }); // pcmpeqd xmm4, xmm4 (all ones)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xEF, 0xDB }); // pxor xmm3, xmm3 (acc)
        var m: u4 = 0;
        while (m < 8) : (m += 1) {
            if (((imm8 >> @intCast(m)) & 1) == 0) continue;
            try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6F, 0xEC }); // movdqa xmm5, xmm4
            inline for (.{ .{ 2, 0 }, .{ 1, 1 }, .{ 0, 2 } }) |pair| {
                const bit = (m >> pair[0]) & 1;
                const src_xmm: u8 = pair[1];
                if (bit == 1) {
                    try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xDB, 0xE8 | src_xmm }); // pand xmm5, xmm_i
                } else {
                    try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6F, 0xF0 | src_xmm }); // movdqa xmm6, xmm_i
                    try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xDF, 0xF5 }); // pandn xmm6, xmm5
                    try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6F, 0xEE }); // movdqa xmm5, xmm6
                }
            }
            try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xEB, 0xDD }); // por xmm3, xmm5
        }
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6F, 0xC3 }); // movdqa xmm0, xmm3
    }

    try emitAllocSimdPoolSlot(self);
    if (use_avx) {
        try emitVex128Mem(self, 0x7F, 0, @backingInt(X64Reg.rax));
    } else {
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x7F }, 0, @backingInt(X64Reg.rax), 0, false);
    }
    if (instr.rd != @backingInt(X64Reg.rax)) {
        try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
    }
}

fn emitVpopcntdqHelper(self: *X64Encoder, instr: MachInstr) !void {
    const sub = queryAvx512SubFeatures();
    if (instr.op_size == 128) {
        if (cpu.hasFeature(.avx512f) and sub.avx512vpopcntdq) {
            const vec_len: u2 = if (sub.avx512vl) 0 else 2;
            try emitVex128Mem(self, 0x6F, 1, instr.rn);
            if (instr.imm == 64) {
                try self.emitEvexVpopcntq(0, 1, vec_len);
            } else {
                try self.emitEvexVpopcntd(0, 1, vec_len);
            }
            try emitAllocSimdPoolSlot(self);
            try emitVex128Mem(self, 0x7F, 0, @backingInt(X64Reg.rax));
        } else {
            try self.emitMovRegReg(@backingInt(X64Reg.r9), instr.rn, 64);
            try emitAllocSimdPoolSlot(self);
            const r9 = @backingInt(X64Reg.r9);
            const r10 = @backingInt(X64Reg.r10);
            const rax = @backingInt(X64Reg.rax);
            if (instr.imm == 64) {
                inline for (.{ 0, 8 }) |off| {
                    try self.emitMemOp(&[_]u8{0x8B}, r10, r9, off, true);
                    try self.emitSlice(&[_]u8{ 0xF3, 0x4D, 0x0F, 0xB8, 0xD2 }); // popcnt r10, r10
                    try self.emitMemOp(&[_]u8{0x89}, r10, rax, off, true);
                }
            } else {
                inline for (.{ 0, 4, 8, 12 }) |off| {
                    try self.emitMemOp(&[_]u8{0x8B}, r10, r9, off, false);
                    try self.emitSlice(&[_]u8{ 0xF3, 0x45, 0x0F, 0xB8, 0xD2 }); // popcnt r10d, r10d
                    try self.emitMemOp(&[_]u8{0x89}, r10, rax, off, false);
                }
            }
        }
        if (instr.rd != @backingInt(X64Reg.rax)) {
            try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
        }
        return;
    }

    const is64 = (instr.op_size == 64);
    if (cpu.hasFeature(.avx512f) and sub.avx512vpopcntdq) {
        const vec_len: u2 = if (sub.avx512vl) 0 else 2;
        try registers.emitFloatGpMove(self, instr.rn, 1, is64, true);
        if (is64) {
            try self.emitEvexVpopcntq(0, 1, vec_len);
        } else {
            try self.emitEvexVpopcntd(0, 1, vec_len);
        }
        try registers.emitFloatGpMove(self, instr.rd, 0, is64, false);
    } else {
        try self.emit(0xF3);
        try self.emitRex(is64, instr.rd, 0, instr.rn);
        try self.emitSlice(&[_]u8{ 0x0F, 0xB8 });
        try self.emitModRM(3, @intCast(instr.rd & 7), @intCast(instr.rn & 7));
    }
}

fn emitVpmaddwdHelper(self: *X64Encoder, instr: MachInstr) !void {
    const sub = queryAvx512SubFeatures();
    const use_avx = cpu.hasFeature(.avx);
    if (use_avx) {
        try emitVex128Mem(self, 0x6F, 0, instr.rn);
        try emitVex128Mem(self, 0x6F, 1, instr.rm);
    } else {
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 0, instr.rn, 0, false);
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 1, instr.rm, 0, false);
    }
    if (cpu.hasFeature(.avx512f) and sub.avx512bw) {
        try self.emitEvexVpmaddwd(0, 0, 1, if (sub.avx512vl) 0 else 2);
    } else if (cpu.hasFeature(.avx2)) {
        try self.emitSlice(&[_]u8{ 0xC5, 0xF9, 0xF5, 0xC1 }); // vpmaddwd xmm0, xmm0, xmm1
    } else {
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xF5, 0xC1 }); // pmaddwd xmm0, xmm1
    }
    try emitAllocSimdPoolSlot(self);
    if (use_avx) {
        try emitVex128Mem(self, 0x7F, 0, @backingInt(X64Reg.rax));
    } else {
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x7F }, 0, @backingInt(X64Reg.rax), 0, false);
    }
    if (instr.rd != @backingInt(X64Reg.rax)) {
        try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
    }
}

fn emitVpdpbusdHelper(self: *X64Encoder, instr: MachInstr) !void {
    const sub = queryAvx512SubFeatures();
    const use_avx = cpu.hasFeature(.avx);
    if (use_avx) {
        try emitVex128Mem(self, 0x6F, 1, instr.rn);
        try emitVex128Mem(self, 0x6F, 2, instr.rm);
        if (instr.has_index) {
            try emitVex128Mem(self, 0x6F, 0, instr.op_size);
        } else {
            try self.emitSlice(&[_]u8{ 0xC5, 0xF9, 0xEF, 0xC0 }); // vpxor xmm0, xmm0, xmm0
        }
    } else {
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 1, instr.rn, 0, false);
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 2, instr.rm, 0, false);
        if (instr.has_index) {
            try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 0, instr.op_size, 0, false);
        } else {
            try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xEF, 0xC0 }); // pxor xmm0, xmm0
        }
    }

    if (cpu.hasFeature(.avx512f) and sub.avx512vnni) {
        try self.emitEvexVpdpbusd(0, 1, 2, if (sub.avx512vl) 0 else 2);
    } else if (sub.avx_vnni) {
        try self.emitSlice(&[_]u8{ 0xC4, 0xE2, 0x71, 0x50, 0xC2 }); // vpdpbusd xmm0, xmm1, xmm2 (VEX.128)
    } else if (cpu.hasFeature(.sse4_1)) {
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x30, 0xD9 }); // pmovzxbw xmm3, xmm1
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x20, 0xE2 }); // pmovsxbw xmm4, xmm2
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xF5, 0xDC }); // pmaddwd xmm3, xmm4
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x73, 0xD9, 0x08 }); // psrldq xmm1, 8
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x73, 0xDA, 0x08 }); // psrldq xmm2, 8
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x30, 0xE1 }); // pmovzxbw xmm4, xmm1
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x20, 0xEA }); // pmovsxbw xmm5, xmm2
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xF5, 0xE5 }); // pmaddwd xmm4, xmm5
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x38, 0x02, 0xDC }); // phaddd xmm3, xmm4
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xFE, 0xC3 }); // paddd xmm0, xmm3
    } else {
        // Pure SSE2 fallback (no SSSE3/SSE4.1)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xEF, 0xED }); // pxor xmm5, xmm5 (0)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6F, 0xD9 }); // movdqa xmm3, xmm1
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x60, 0xDD }); // punpcklbw xmm3, xmm5 (u8->i16 lo)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xEF, 0xE4 }); // pxor xmm4, xmm4
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x64, 0xE2 }); // pcmpgtb xmm4, xmm2 (sign mask)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6F, 0xF2 }); // movdqa xmm6, xmm2
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x60, 0xF4 }); // punpcklbw xmm6, xmm4 (i8->i16 lo)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xF5, 0xDE }); // pmaddwd xmm3, xmm6 (lo pairs)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x68, 0xCD }); // punpckhbw xmm1, xmm5 (u8->i16 hi)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x68, 0xD4 }); // punpckhbw xmm2, xmm4 (i8->i16 hi)
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xF5, 0xCA }); // pmaddwd xmm1, xmm2 (hi pairs)
        // Horizontal pairwise add of xmm3=[p0,p1,p2,p3] and xmm1=[p4,p5,p6,p7]
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x70, 0xE3, 0x88 }); // pshufd xmm4, xmm3, [0,2,0,2]
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x70, 0xDB, 0xDD }); // pshufd xmm3, xmm3, [1,3,1,3]
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xFE, 0xDC }); // paddd xmm3, xmm4 -> [d0,d1,d0,d1]
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x70, 0xE1, 0x88 }); // pshufd xmm4, xmm1, [0,2,0,2]
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x70, 0xC9, 0xDD }); // pshufd xmm1, xmm1, [1,3,1,3]
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xFE, 0xCC }); // paddd xmm1, xmm4 -> [d2,d3,d2,d3]
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0x6C, 0xD9 }); // punpcklqdq xmm3, xmm1 -> [d0,d1,d2,d3]
        try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xFE, 0xC3 }); // paddd xmm0, xmm3
    }

    try emitAllocSimdPoolSlot(self);
    if (use_avx) {
        try emitVex128Mem(self, 0x7F, 0, @backingInt(X64Reg.rax));
    } else {
        try self.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x7F }, 0, @backingInt(X64Reg.rax), 0, false);
    }
    if (instr.rd != @backingInt(X64Reg.rax)) {
        try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
    }
}

fn emitSse128Mem(self: *X64Encoder, opcode: u8, xmm: u3, base: u8) !void {
    try self.emit(0xF3);
    try self.emitRex(false, xmm, 0, base);
    try self.emitSlice(&[_]u8{ 0x0F, opcode });
    const low3: u3 = @intCast(base & 7);
    if (low3 == 4) {
        try self.emitModRM(0, xmm, 4);
        try self.emit(0x24);
    } else if (low3 == 5) {
        try self.emitModRM(1, xmm, 5);
        try self.emit(0x00);
    } else {
        try self.emitModRM(0, xmm, low3);
    }
}

fn emitRelaxedFmaHelper(self: *X64Encoder, instr: MachInstr) !void {
    const use_avx = cpu.hasFeature(.avx);
    const use_fma = cpu.hasFeature(.fma);
    const has_c = instr.has_index or instr.imm != 0;
    const rc: u8 = @intCast(@as(u64, @bitCast(instr.imm)) & 0xF);

    if (use_avx) {
        try emitVex128Mem(self, 0x6F, 1, instr.rn);
        try emitVex128Mem(self, 0x6F, 2, instr.rm);
        if (has_c) {
            try emitVex128Mem(self, 0x6F, 0, rc);
        } else {
            try self.emitSlice(&[_]u8{ 0xC5, 0xF9, 0xEF, 0xC0 }); // vpxor xmm0, xmm0, xmm0
        }
    } else {
        try emitSse128Mem(self, 0x6F, 1, instr.rn);
        try emitSse128Mem(self, 0x6F, 2, instr.rm);
        if (has_c) {
            try emitSse128Mem(self, 0x6F, 0, rc);
        } else {
            try self.emitSlice(&[_]u8{ 0x66, 0x0F, 0xEF, 0xC0 }); // pxor xmm0, xmm0
        }
    }

    if (use_fma) {
        // VFMADD231PS xmm0, xmm1, xmm2: xmm0 = xmm1 * xmm2 + xmm0 (VEX.128.66.0F38.W0 B8 /r)
        try self.emitSlice(&[_]u8{ 0xC4, 0xE2, 0x71, 0xB8, 0xC2 });
    } else if (use_avx) {
        try self.emitSlice(&[_]u8{ 0xC5, 0xF0, 0x59, 0xCA }); // vmulps xmm1, xmm1, xmm2
        try self.emitSlice(&[_]u8{ 0xC5, 0xF8, 0x58, 0xC1 }); // vaddps xmm0, xmm0, xmm1
    } else {
        try self.emitSlice(&[_]u8{ 0x0F, 0x59, 0xCA }); // mulps xmm1, xmm2
        try self.emitSlice(&[_]u8{ 0x0F, 0x58, 0xC1 }); // addps xmm0, xmm1
    }

    try emitAllocSimdPoolSlot(self);
    if (use_avx) {
        try emitVex128Mem(self, 0x7F, 0, @backingInt(X64Reg.rax));
    } else {
        try emitSse128Mem(self, 0x7F, 0, @backingInt(X64Reg.rax));
    }
    if (instr.rd != @backingInt(X64Reg.rax)) {
        try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
    }
}

fn emitTruncSatOp(self: *X64Encoder, instr: MachInstr) !void {
    const kind: TruncSatKind = @fromBackingInt(@intCast(@as(u8, @intCast(instr.imm & 7))));
    const src_f64 = switch (kind) {
        .i32_trunc_sat_f64_s, .i32_trunc_sat_f64_u, .i64_trunc_sat_f64_s, .i64_trunc_sat_f64_u => true,
        else => false,
    };
    const dst_i64 = switch (kind) {
        .i64_trunc_sat_f32_s, .i64_trunc_sat_f32_u, .i64_trunc_sat_f64_s, .i64_trunc_sat_f64_u => true,
        else => false,
    };
    const is_signed = switch (kind) {
        .i32_trunc_sat_f32_s, .i32_trunc_sat_f64_s, .i64_trunc_sat_f32_s, .i64_trunc_sat_f64_s => true,
        else => false,
    };
    const r9 = @backingInt(X64Reg.r9);
    const r10 = @backingInt(X64Reg.r10);
    const r11 = @backingInt(X64Reg.r11);
    const sse_pfx: u8 = if (src_f64) 0xF2 else 0xF3;

    try registers.emitFloatGpMove(self, instr.rn, 0, src_f64, true);

    if (is_signed) {
        try self.emitSlice(&[_]u8{ sse_pfx, if (dst_i64) 0x4C else 0x44, 0x0F, 0x2C, 0xD0 }); // cvttss2si/cvttsd2si r10, xmm0
        try self.emitSlice(&[_]u8{ 0x0F, 0x57, 0xC9 }); // xorps xmm1, xmm1
        if (src_f64) try self.emit(0x66);
        try self.emitSlice(&[_]u8{ 0x0F, 0x2E, 0xC1 }); // ucomis* xmm0, xmm1
        if (dst_i64) {
            try self.emitMovImm(r11, std.math.minInt(i64), 64);
            try self.emitMovImm(r9, std.math.maxInt(i64), 64);
            try self.emitSlice(&[_]u8{ 0x4D, 0x0F, 0x47, 0xD9 }); // cmova r11, r9
            try self.emitSlice(&[_]u8{ 0x41, 0xB9, 0x00, 0x00, 0x00, 0x00 }); // mov r9d, 0 (preserves EFLAGS)
            try self.emitSlice(&[_]u8{ 0x4D, 0x0F, 0x4A, 0xD9 }); // cmovp r11, r9
            try self.emitMovImm(r9, std.math.minInt(i64), 64);
            try self.emitSlice(&[_]u8{ 0x4D, 0x39, 0xCA }); // cmp r10, r9
            try self.emitSlice(&[_]u8{ 0x4D, 0x0F, 0x44, 0xD3 }); // cmove r10, r11
        } else {
            try self.emitMovImm(r11, @as(i64, @as(u32, 0x80000000)), 32);
            try self.emitMovImm(r9, 0x7FFFFFFF, 32);
            try self.emitSlice(&[_]u8{ 0x45, 0x0F, 0x47, 0xD9 }); // cmova r11d, r9d
            try self.emitSlice(&[_]u8{ 0x41, 0xB9, 0x00, 0x00, 0x00, 0x00 }); // mov r9d, 0 (preserves EFLAGS)
            try self.emitSlice(&[_]u8{ 0x45, 0x0F, 0x4A, 0xD9 }); // cmovp r11d, r9d
            try self.emitSlice(&[_]u8{ 0x41, 0x81, 0xFA, 0x00, 0x00, 0x00, 0x80 }); // cmp r10d, 0x80000000
            try self.emitSlice(&[_]u8{ 0x45, 0x0F, 0x44, 0xD3 }); // cmove r10d, r11d
        }
        try self.emitMovRegReg(instr.rd, r10, if (dst_i64) 64 else 32);
    } else if (!dst_i64) {
        try self.emitSlice(&[_]u8{ sse_pfx, 0x4C, 0x0F, 0x2C, 0xD0 }); // cvtt*2si r10, xmm0 (64-bit)
        try self.emitSlice(&[_]u8{ 0x45, 0x31, 0xC9 }); // xor r9d, r9d
        try self.emitSlice(&[_]u8{ 0x4D, 0x85, 0xD2 }); // test r10, r10
        try self.emitSlice(&[_]u8{ 0x4D, 0x0F, 0x48, 0xD1 }); // cmovs r10, r9
        const limit_bits: i64 = if (src_f64) @bitCast(@as(u64, 0x41F00000_00000000)) else @as(i64, @as(u32, 0x4F800000));
        try self.emitMovImm(r11, limit_bits, if (src_f64) 64 else 32);
        try registers.emitFloatGpMove(self, r11, 1, src_f64, true);
        try self.emitMovImm(r11, 0xFFFFFFFF, 32);
        if (src_f64) try self.emit(0x66);
        try self.emitSlice(&[_]u8{ 0x0F, 0x2E, 0xC1 }); // ucomis* xmm0, xmm1
        try self.emitSlice(&[_]u8{ 0x45, 0x0F, 0x43, 0xD3 }); // cmovae r10d, r11d
        try self.emitMovRegReg(instr.rd, r10, 32);
    } else {
        try self.emitSlice(&[_]u8{ sse_pfx, 0x4C, 0x0F, 0x2C, 0xD0 }); // cvtt*2si r10, xmm0
        try self.emitSlice(&[_]u8{ 0x45, 0x31, 0xC9 }); // xor r9d, r9d
        try self.emitSlice(&[_]u8{ 0x4D, 0x85, 0xD2 }); // test r10, r10
        try self.emitSlice(&[_]u8{ 0x4D, 0x0F, 0x48, 0xD1 }); // cmovs r10, r9
        const pow2_63_bits: i64 = if (src_f64) @bitCast(@as(u64, 0x43E00000_00000000)) else @as(i64, @as(u32, 0x5F000000));
        try self.emitMovImm(r11, pow2_63_bits, if (src_f64) 64 else 32);
        try registers.emitFloatGpMove(self, r11, 1, src_f64, true);
        try self.emitSlice(&[_]u8{ 0x0F, 0x28, 0xD0 }); // movaps xmm2, xmm0
        try self.emitSlice(&[_]u8{ sse_pfx, 0x0F, 0x5C, 0xD1 }); // subss/subsd xmm2, xmm1
        try self.emitSlice(&[_]u8{ sse_pfx, 0x4C, 0x0F, 0x2C, 0xDA }); // cvtt*2si r11, xmm2
        try self.emitSlice(&[_]u8{ 0x49, 0x0F, 0xBA, 0xFB, 0x3F }); // btc r11, 63
        if (src_f64) try self.emit(0x66);
        try self.emitSlice(&[_]u8{ 0x0F, 0x2E, 0xC1 }); // ucomis* xmm0, xmm1
        try self.emitSlice(&[_]u8{ 0x4D, 0x0F, 0x43, 0xD3 }); // cmovae r10, r11
        const pow2_64_bits: i64 = if (src_f64) @bitCast(@as(u64, 0x43F00000_00000000)) else @as(i64, @as(u32, 0x5F800000));
        try self.emitMovImm(r11, pow2_64_bits, if (src_f64) 64 else 32);
        try registers.emitFloatGpMove(self, r11, 1, src_f64, true);
        try self.emitMovImm(r9, -1, 64);
        if (src_f64) try self.emit(0x66);
        try self.emitSlice(&[_]u8{ 0x0F, 0x2E, 0xC1 }); // ucomis* xmm0, xmm1
        try self.emitSlice(&[_]u8{ 0x4D, 0x0F, 0x43, 0xD1 }); // cmovae r10, r9
        try self.emitMovRegReg(instr.rd, r10, 64);
    }
}
