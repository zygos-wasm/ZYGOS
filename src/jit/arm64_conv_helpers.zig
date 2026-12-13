const std = @import("std");
const jit = @import("../jit_impl.zig");
const MachInstr = jit.MachInstr;

pub const ConvKind = enum(u8) {
    wrap_i64 = 0,
    f32_from_i32_s = 1,
    f32_from_i32_u = 2,
    f64_from_i32_s = 3,
    f64_from_i32_u = 4,
    f32_from_i64_s = 5,
    f32_from_i64_u = 6,
    f64_from_i64_s = 7,
    f64_from_i64_u = 8,
    f64_promote_f32 = 9,
    f32_demote_f64 = 10,
    i32_trunc_f32_s = 11,
    i32_trunc_f32_u = 12,
    i32_trunc_f64_s = 13,
    i32_trunc_f64_u = 14,
    i64_trunc_f32_s = 15,
    i64_trunc_f32_u = 16,
    i64_trunc_f64_s = 17,
    i64_trunc_f64_u = 18,
};

fn emitFmovToFp(encoder: anytype, fp_reg: u5, gp_reg: u5, is64: bool) !void {
    const base: u32 = if (is64) 0x9E670000 else 0x1E270000;
    try encoder.emitWord(base | (@as(u32, gp_reg) << 5) | fp_reg);
}

fn emitFmovFromFp(encoder: anytype, gp_reg: u5, fp_reg: u5, is64: bool) !void {
    const base: u32 = if (is64) 0x9E660000 else 0x1E260000;
    try encoder.emitWord(base | (@as(u32, fp_reg) << 5) | gp_reg);
}

pub fn encodeArm64Conv(encoder: anytype, instr: MachInstr) !bool {
    if (instr.kind != .conv_op) return false;
    const rd: u5 = @intCast(instr.rd & 31);
    const rn: u5 = @intCast(instr.rn & 31);
    const kind: ConvKind = @fromBackingInt(@intCast(@as(u8, @intCast(instr.imm & 0xFF))));

    switch (kind) {
        .wrap_i64 => {
            try encoder.emitWord(0x2A0003E0 | (@as(u32, rn) << 16) | rd); // MOV Wd, Wn
        },
        .f32_from_i32_s => {
            try encoder.emitWord(0x1E220000 | (@as(u32, rn) << 5)); // SCVTF S0, Wn
            try emitFmovFromFp(encoder, rd, 0, false);
        },
        .f32_from_i32_u => {
            try encoder.emitWord(0x1E230000 | (@as(u32, rn) << 5)); // UCVTF S0, Wn
            try emitFmovFromFp(encoder, rd, 0, false);
        },
        .f64_from_i32_s => {
            try encoder.emitWord(0x1E620000 | (@as(u32, rn) << 5)); // SCVTF D0, Wn
            try emitFmovFromFp(encoder, rd, 0, true);
        },
        .f64_from_i32_u => {
            try encoder.emitWord(0x1E630000 | (@as(u32, rn) << 5)); // UCVTF D0, Wn
            try emitFmovFromFp(encoder, rd, 0, true);
        },
        .f32_from_i64_s => {
            try encoder.emitWord(0x9E220000 | (@as(u32, rn) << 5)); // SCVTF S0, Xn
            try emitFmovFromFp(encoder, rd, 0, false);
        },
        .f32_from_i64_u => {
            try encoder.emitWord(0x9E230000 | (@as(u32, rn) << 5)); // UCVTF S0, Xn
            try emitFmovFromFp(encoder, rd, 0, false);
        },
        .f64_from_i64_s => {
            try encoder.emitWord(0x9E620000 | (@as(u32, rn) << 5)); // SCVTF D0, Xn
            try emitFmovFromFp(encoder, rd, 0, true);
        },
        .f64_from_i64_u => {
            try encoder.emitWord(0x9E630000 | (@as(u32, rn) << 5)); // UCVTF D0, Xn
            try emitFmovFromFp(encoder, rd, 0, true);
        },
        .f64_promote_f32 => {
            try emitFmovToFp(encoder, 0, rn, false);
            try encoder.emitWord(0x1E22C000); // FCVT D0, S0
            try emitFmovFromFp(encoder, rd, 0, true);
        },
        .f32_demote_f64 => {
            try emitFmovToFp(encoder, 0, rn, true);
            try encoder.emitWord(0x1E624000); // FCVT S0, D0
            try emitFmovFromFp(encoder, rd, 0, false);
        },
        .i32_trunc_f32_s, .i32_trunc_f32_u, .i32_trunc_f64_s, .i32_trunc_f64_u, .i64_trunc_f32_s, .i64_trunc_f32_u, .i64_trunc_f64_s, .i64_trunc_f64_u => {
            const src_f64 = switch (kind) {
                .i32_trunc_f64_s, .i32_trunc_f64_u, .i64_trunc_f64_s, .i64_trunc_f64_u => true,
                else => false,
            };
            const lo_bits: i64 = switch (kind) {
                .i32_trunc_f32_s => @as(i64, @as(u32, 0xCF000000)),
                .i32_trunc_f32_u, .i64_trunc_f32_u => @as(i64, @as(u32, 0xBF800000)),
                .i32_trunc_f64_s => @bitCast(@as(u64, 0xC1E00000_00200000)),
                .i32_trunc_f64_u, .i64_trunc_f64_u => @bitCast(@as(u64, 0xBFF00000_00000000)),
                .i64_trunc_f32_s => @as(i64, @as(u32, 0xDF000000)),
                .i64_trunc_f64_s => @bitCast(@as(u64, 0xC3E00000_00000000)),
                else => unreachable,
            };
            const hi_bits: i64 = switch (kind) {
                .i32_trunc_f32_s => @as(i64, @as(u32, 0x4F000000)),
                .i32_trunc_f32_u => @as(i64, @as(u32, 0x4F800000)),
                .i32_trunc_f64_s => @bitCast(@as(u64, 0x41E00000_00000000)),
                .i32_trunc_f64_u => @bitCast(@as(u64, 0x41F00000_00000000)),
                .i64_trunc_f32_s => @as(i64, @as(u32, 0x5F000000)),
                .i64_trunc_f32_u => @as(i64, @as(u32, 0x5F800000)),
                .i64_trunc_f64_s => @bitCast(@as(u64, 0x43E00000_00000000)),
                .i64_trunc_f64_u => @bitCast(@as(u64, 0x43F00000_00000000)),
                else => unreachable,
            };
            const lo_cond: u32 = switch (kind) {
                .i32_trunc_f32_s, .i64_trunc_f32_s, .i64_trunc_f64_s => 10, // GE (>= min_inclusive; false on NaN)
                else => 12, // GT (> min_exclusive; false on NaN)
            };
            try emitFmovToFp(encoder, 0, rn, src_f64);
            try encoder.emitMovImm(16, lo_bits, src_f64);
            try emitFmovToFp(encoder, 1, 16, src_f64);
            try encoder.emitWord(if (src_f64) 0x1E612000 else 0x1E212000); // FCMP S0/D0, S1/D1
            // B.cond +3 instructions (skip upper-check B + MOV/FCMP/B.MI if lower failed -> trap)
            // Compute branch-to-trap: lower fail -> B.+9_to_trap; upper check -> B.MI +6 over trap
            const trap_addr = @intFromPtr(&jit.triggerIntOverflowTrap);
            try encoder.emitWord(0x54000040 | lo_cond); // B.<lo_cond> +2 (to upper check)
            try encoder.emitWord(0x14000005); // B +5 (to trap block, over 4 upper-check instrs)
            try encoder.emitMovImm(16, hi_bits, src_f64);
            try emitFmovToFp(encoder, 1, 16, src_f64);
            try encoder.emitWord(if (src_f64) 0x1E612000 else 0x1E212000); // FCMP S0/D0, S1/D1
            try encoder.emitWord(0x540000C4); // B.MI +6 instructions (over 5-word trap)
            try encoder.emitMovz(17, @intCast(trap_addr & 0xFFFF), 0, true);
            try encoder.emitMovk(17, @intCast((trap_addr >> 16) & 0xFFFF), 1, true);
            try encoder.emitMovk(17, @intCast((trap_addr >> 32) & 0xFFFF), 2, true);
            try encoder.emitMovk(17, @intCast((trap_addr >> 48) & 0xFFFF), 3, true);
            try encoder.emitBr(17);

            const op: u32 = switch (kind) {
                .i32_trunc_f32_s => 0x1E380000,
                .i32_trunc_f32_u => 0x1E390000,
                .i32_trunc_f64_s => 0x1E780000,
                .i32_trunc_f64_u => 0x1E790000,
                .i64_trunc_f32_s => 0x9E380000,
                .i64_trunc_f32_u => 0x9E390000,
                .i64_trunc_f64_s => 0x9E780000,
                .i64_trunc_f64_u => 0x9E790000,
                else => unreachable,
            };
            try encoder.emitWord(op | @as(u32, rd));
        },
    }
    return true;
}
