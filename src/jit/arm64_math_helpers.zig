const std = @import("std");
const jit = @import("../jit_impl.zig");
const MachInstr = jit.MachInstr;

fn emitTrapBranch(encoder: anytype, addr: usize) !void {
    try encoder.emitMovz(17, @intCast(addr & 0xFFFF), 0, true);
    try encoder.emitMovk(17, @intCast((addr >> 16) & 0xFFFF), 1, true);
    try encoder.emitMovk(17, @intCast((addr >> 32) & 0xFFFF), 2, true);
    try encoder.emitMovk(17, @intCast((addr >> 48) & 0xFFFF), 3, true);
    try encoder.emitBr(17);
}

fn emitFmovToFp(encoder: anytype, fp_reg: u5, gp_reg: u5, is64: bool) !void {
    const base: u32 = if (is64) 0x9E670000 else 0x1E270000;
    try encoder.emitWord(base | (@as(u32, gp_reg) << 5) | fp_reg);
}

fn emitFmovFromFp(encoder: anytype, gp_reg: u5, fp_reg: u5, is64: bool) !void {
    const base: u32 = if (is64) 0x9E660000 else 0x1E260000;
    try encoder.emitWord(base | (@as(u32, fp_reg) << 5) | gp_reg);
}

pub fn encodeArm64MathAndAtomics(encoder: anytype, instr: MachInstr) !bool {
    const rd: u5 = @intCast(instr.rd & 31);
    const rn: u5 = @intCast(instr.rn & 31);
    const rm: u5 = @intCast(instr.rm & 31);
    const sf: u32 = if (instr.op_size == 64) 1 else 0;
    const is64 = instr.op_size == 64;

    switch (instr.kind) {
        .div_zero_trap => {
            try emitTrapBranch(encoder, @intFromPtr(&jit.triggerDivZeroTrap));
            return true;
        },
        .int_overflow_trap => {
            try emitTrapBranch(encoder, @intFromPtr(&jit.triggerIntOverflowTrap));
            return true;
        },
        .clz_reg => {
            try encoder.emitWord((sf << 31) | 0x5AC01000 | (@as(u32, rn) << 5) | rd);
            return true;
        },
        .ctz_reg => {
            try encoder.emitWord((sf << 31) | 0x5AC00000 | (@as(u32, rn) << 5) | 16);
            try encoder.emitWord((sf << 31) | 0x5AC01000 | (@as(u32, 16) << 5) | rd);
            return true;
        },
        .rotr_reg => {
            try encoder.emitWord((sf << 31) | 0x1AC02C00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
            return true;
        },
        .rotl_reg => {
            // SUB W16/X16, WZR/XZR, Wm/Xm
            try encoder.emitWord((sf << 31) | 0x4B0003E0 | (@as(u32, rm) << 16) | (31 << 5) | 16);
            try encoder.emitWord((sf << 31) | 0x1AC02C00 | (@as(u32, 16) << 16) | (@as(u32, rn) << 5) | rd);
            return true;
        },
        .popcnt_reg => {
            if (!is64) {
                try encoder.emitWord(0x2A0003F0 | (@as(u32, rn) << 16)); // MOV W16, Wn
                try emitFmovToFp(encoder, 0, 16, true);
            } else {
                try emitFmovToFp(encoder, 0, rn, true);
            }
            try encoder.emitWord(0x0E205800); // CNT V0.8B, V0.8B
            try encoder.emitWord(0x0E31B800); // ADDV B0, V0.8B
            try encoder.emitWord(0x0E013C00 | @as(u32, rd)); // UMOV Wd, V0.B[0]
            return true;
        },
        .msub_reg => {
            const ra: u5 = @intCast(@as(u32, @truncate(@as(u64, @bitCast(instr.imm)))) & 31);
            try encoder.emitWord((sf << 31) | 0x1B008000 | (@as(u32, rm) << 16) | (@as(u32, ra) << 10) | (@as(u32, rn) << 5) | rd);
            return true;
        },
        .f32_add_gp, .f32_sub_gp, .f32_mul_gp, .f32_div_gp, .f64_add_gp, .f64_sub_gp, .f64_mul_gp, .f64_div_gp => {
            const fp64 = switch (instr.kind) {
                .f64_add_gp, .f64_sub_gp, .f64_mul_gp, .f64_div_gp => true,
                else => false,
            };
            const ftype: u32 = if (fp64) 1 else 0;
            try emitFmovToFp(encoder, 0, rn, fp64);
            try emitFmovToFp(encoder, 1, rm, fp64);
            const op_bits: u32 = switch (instr.kind) {
                .f32_add_gp, .f64_add_gp => 0x1E202800,
                .f32_sub_gp, .f64_sub_gp => 0x1E203800,
                .f32_mul_gp, .f64_mul_gp => 0x1E200800,
                .f32_div_gp, .f64_div_gp => 0x1E201800,
                else => unreachable,
            };
            try encoder.emitWord(op_bits | (ftype << 22) | (1 << 16));
            try emitFmovFromFp(encoder, rd, 0, fp64);
            return true;
        },
        .f32_fma_helper, .f64_fma_helper => {
            const fp64 = (instr.kind == .f64_fma_helper);
            const ftype: u32 = if (fp64) 1 else 0;
            const rc: u5 = @intCast(@as(u32, @truncate(@as(u64, @bitCast(instr.imm)))) & 31);
            try emitFmovToFp(encoder, 0, rn, fp64);
            try emitFmovToFp(encoder, 1, rm, fp64);
            try emitFmovToFp(encoder, 2, rc, fp64);
            // Two-rounding FMUL + FADD preserves exact Wasm semantics vs the interpreter.
            try encoder.emitWord(0x1E200800 | (ftype << 22) | (1 << 16)); // FMUL S0/D0, S0/D0, S1/D1
            try encoder.emitWord(0x1E202800 | (ftype << 22) | (2 << 16)); // FADD S0/D0, S0/D0, S2/D2
            try emitFmovFromFp(encoder, rd, 0, fp64);
            return true;
        },
        .f_abs_gp, .f_neg_gp, .f_sqrt_gp => {
            const ftype: u32 = if (is64) 1 else 0;
            try emitFmovToFp(encoder, 0, rn, is64);
            const op_bits: u32 = switch (instr.kind) {
                .f_abs_gp => 0x1E20C000,
                .f_neg_gp => 0x1E214000,
                .f_sqrt_gp => 0x1E21C000,
                else => unreachable,
            };
            try encoder.emitWord(op_bits | (ftype << 22));
            try emitFmovFromFp(encoder, rd, 0, is64);
            return true;
        },
        .fcmp_gp => {
            const ftype: u32 = if (is64) 1 else 0;
            try emitFmovToFp(encoder, 0, rn, is64);
            try emitFmovToFp(encoder, 1, rm, is64);
            try encoder.emitWord(0x1E202000 | (ftype << 22) | (1 << 16));
            return true;
        },
        .atomic_load_mem, .atomic_load_mem8_u, .atomic_load_mem16_u, .atomic_load_mem32_u => {
            try encoder.emitWord(0x8B100110); // ADD X16, X8, X16
            const size_bits: u32 = switch (instr.kind) {
                .atomic_load_mem8_u => 0b00,
                .atomic_load_mem16_u => 0b01,
                .atomic_load_mem32_u => 0b10,
                .atomic_load_mem => if (is64) @as(u32, 0b11) else @as(u32, 0b10),
                else => unreachable,
            };
            try encoder.emitWord((size_bits << 30) | 0x08DFFC00 | (16 << 5) | rd);
            return true;
        },
        .atomic_store_mem, .atomic_store_mem8, .atomic_store_mem16, .atomic_store_mem32 => {
            try encoder.emitWord(0x8B100110); // ADD X16, X8, X16
            const size_bits: u32 = switch (instr.kind) {
                .atomic_store_mem8 => 0b00,
                .atomic_store_mem16 => 0b01,
                .atomic_store_mem32 => 0b10,
                .atomic_store_mem => if (is64) @as(u32, 0b11) else @as(u32, 0b10),
                else => unreachable,
            };
            try encoder.emitWord((size_bits << 30) | 0x089FFC00 | (16 << 5) | rd);
            return true;
        },
        .atomic_rmw_add_mem, .atomic_rmw8_add_u_mem, .atomic_rmw16_add_u_mem, .atomic_rmw32_add_u_mem => {
            try encoder.emitWord(0x8B100110); // ADD X16, X8, X16
            switch (instr.kind) {
                .atomic_rmw8_add_u_mem => {
                    const word: u32 = (0b00 << 30) | (0b111_0_00_1_1_1 << 21) | (@as(u32, rm) << 16) | (0b000000 << 10) | (16 << 5) | rd;
                    try encoder.emitWord(word);
                },
                .atomic_rmw16_add_u_mem => {
                    const word: u32 = (0b01 << 30) | (0b111_0_00_1_1_1 << 21) | (@as(u32, rm) << 16) | (0b000000 << 10) | (16 << 5) | rd;
                    try encoder.emitWord(word);
                },
                .atomic_rmw32_add_u_mem => try encoder.emitLdaddal(rm, rd, 16, false),
                .atomic_rmw_add_mem => try encoder.emitLdaddal(rm, rd, 16, is64),
                else => unreachable,
            }
            return true;
        },
        else => return false,
    }
}
