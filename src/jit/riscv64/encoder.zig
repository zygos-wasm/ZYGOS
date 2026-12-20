const std = @import("std");
const builtin = @import("builtin");
const jit = @import("../../jit_impl.zig");
const gc_sp = @import("../gc_statepoints.zig");
const coverage = @import("../coverage.zig");
const emit_ops = @import("emit_ops.zig");

const ArrayList = jit.ArrayList;
const ControlFlowGraph = jit.ControlFlowGraph;
const MachInstr = jit.MachInstr;

pub const RV_RA: u5 = 1;
pub const RV_SP: u5 = 2;
pub const RV_T0: u5 = 5;
pub const RV_T1: u5 = 6;
pub const RV_T2: u5 = 7;
pub const RV_FP: u5 = 8;
pub const RV_A0: u5 = 10;
pub const RV_A1: u5 = 11;
pub const RV_A2: u5 = 12;
pub const RV_A3: u5 = 13;
pub const RV_A4: u5 = 14;
pub const RV_T5: u5 = 30;
pub const RV_T6: u5 = 31;
pub const RV_FT8: u5 = 28;
pub const RV_FT9: u5 = 29;

const default_has_zbb: bool = builtin.cpu.arch == .riscv64 and std.Target.riscv.featureSetHas(builtin.cpu.features, .zbb);
const default_has_rvc: bool = builtin.cpu.arch == .riscv64 and std.Target.riscv.featureSetHas(builtin.cpu.features, .c);
const default_has_rvv: bool = builtin.cpu.arch == .riscv64 and std.Target.riscv.featureSetHas(builtin.cpu.features, .v);

/// Native RISC-V 64-bit (RV64IMAFDC + optional Zbb/RVC/RVV) encoder with OSR and PIC jumps.
pub const RiscV64Encoder = struct {
    allocator: std.mem.Allocator,
    code: ArrayList(u8),
    label_offsets: std.AutoHashMap(u32, usize),
    jump_patches: ArrayList(JumpPatch),
    call_patches: ArrayList(jit.CallPatch),
    deopt_metadata: ArrayList(jit.DeoptMetadata),
    reg_map: []const u8 = &.{},
    cfg: ?*const ControlFlowGraph = null,
    func_idx: u32 = 0,
    /// JIT block coverage generator (359a). Set only for baseline
    /// compiles with coverage on; the .label case emits one entry
    /// increment per basic block. Optimizing tiers encode an SSA
    /// graph whose blocks are a different namespace, so they leave
    /// this null.
    coverage_generator: ?*coverage.JitCodeCoverageGenerator = null,
    last_cmp_is_64: bool = true,
    last_cmp_is_float: bool = false,
    enable_zbb: bool = default_has_zbb,
    enable_rvc: bool = default_has_rvc,
    enable_rvv: bool = default_has_rvv,
    /// GC statepoint sites emitted while encoding this function, and
    /// how many root locations they share (zero disables emission).
    /// The fields land with the shared call-bridge wiring of GC
    /// Phase 3.3; the riscv64 emission itself is the phase's second
    /// unit, so the list stays empty until then.
    gc_statepoints: ArrayList(gc_sp.GcStatepointSite),
    gc_root_count: u32 = 0,
    /// Frame-pointer offset of the *JitContext slot, recorded by the
    /// prologue; the single source the GC emission sequences read
    /// the context pointer through (GC Phase 3.3).
    ctx_stack_offset: i32 = 0,

    pub const JumpPatch = struct {
        patch_pos: usize,
        target_label: u32,
        kind: PatchKind,
    };

    pub const PatchKind = enum { jal, branch };

    pub fn init(allocator: std.mem.Allocator) RiscV64Encoder {
        return .{
            .allocator = allocator,
            .code = ArrayList(u8).init(allocator),
            .label_offsets = std.AutoHashMap(u32, usize).init(allocator),
            .jump_patches = ArrayList(JumpPatch).init(allocator),
            .call_patches = ArrayList(jit.CallPatch).init(allocator),
            .deopt_metadata = ArrayList(jit.DeoptMetadata).init(allocator),
            .gc_statepoints = ArrayList(gc_sp.GcStatepointSite).init(allocator),
        };
    }

    pub fn deinit(self: *RiscV64Encoder) void {
        self.code.deinit();
        self.label_offsets.deinit();
        self.jump_patches.deinit();
        self.call_patches.deinit();
        jit.freeDeoptMetadata(&self.deopt_metadata);
        self.gc_statepoints.deinit();
    }

    pub fn emitHalf(self: *RiscV64Encoder, half: u16) !void {
        var buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf, half, .little);
        try self.code.appendSlice(&buf);
    }

    pub fn emitWord(self: *RiscV64Encoder, word: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, word, .little);
        try self.code.appendSlice(&buf);
    }

    pub fn emitR(self: *RiscV64Encoder, opcode: u7, rd: u5, funct3: u3, rs1: u5, rs2: u5, funct7: u7) !void {
        const word = @as(u32, opcode) |
            (@as(u32, rd) << 7) |
            (@as(u32, funct3) << 12) |
            (@as(u32, rs1) << 15) |
            (@as(u32, rs2) << 20) |
            (@as(u32, funct7) << 25);
        try self.emitWord(word);
    }

    pub fn emitI(self: *RiscV64Encoder, opcode: u7, rd: u5, funct3: u3, rs1: u5, imm12: u12) !void {
        const word = @as(u32, opcode) |
            (@as(u32, rd) << 7) |
            (@as(u32, funct3) << 12) |
            (@as(u32, rs1) << 15) |
            (@as(u32, imm12) << 20);
        try self.emitWord(word);
    }

    pub fn emitS(self: *RiscV64Encoder, opcode: u7, funct3: u3, rs1: u5, rs2: u5, imm12: i12) !void {
        const uimm: u12 = @bitCast(imm12);
        const imm4_0: u32 = uimm & 0x1F;
        const imm11_5: u32 = (uimm >> 5) & 0x7F;
        const word = @as(u32, opcode) |
            (imm4_0 << 7) |
            (@as(u32, funct3) << 12) |
            (@as(u32, rs1) << 15) |
            (@as(u32, rs2) << 20) |
            (imm11_5 << 25);
        try self.emitWord(word);
    }

    pub fn encodeB(opcode: u7, funct3: u3, rs1: u5, rs2: u5, imm_bytes: i13) u32 {
        const uimm: u13 = @bitCast(imm_bytes);
        const imm11: u32 = (uimm >> 11) & 1;
        const imm4_1: u32 = (uimm >> 1) & 0xF;
        const imm10_5: u32 = (uimm >> 5) & 0x3F;
        const imm12: u32 = (uimm >> 12) & 1;
        return @as(u32, opcode) |
            (imm11 << 7) |
            (imm4_1 << 8) |
            (@as(u32, funct3) << 12) |
            (@as(u32, rs1) << 15) |
            (@as(u32, rs2) << 20) |
            (imm10_5 << 25) |
            (imm12 << 31);
    }

    pub fn emitB(self: *RiscV64Encoder, opcode: u7, funct3: u3, rs1: u5, rs2: u5, imm_bytes: i13) !void {
        try self.emitWord(encodeB(opcode, funct3, rs1, rs2, imm_bytes));
    }

    pub fn emitLui(self: *RiscV64Encoder, rd: u5, imm20: u20) !void {
        try self.emitWord(0x37 | (@as(u32, rd) << 7) | (@as(u32, imm20) << 12));
    }

    pub fn emitAdd(self: *RiscV64Encoder, rd: u5, rs1: u5, rs2: u5) !void {
        if (self.enable_rvc and rd != 0 and rs1 == 0 and rs2 != 0) {
            try self.emitHalf(@as(u16, 0x8002) | (@as(u16, rs2) << 2) | (@as(u16, rd) << 7));
            return;
        }
        if (self.enable_rvc and rd != 0 and rs1 == rd and rs2 != 0) {
            try self.emitHalf(@as(u16, 0x9002) | (@as(u16, rs2) << 2) | (@as(u16, rd) << 7));
            return;
        }
        try self.emitR(0x33, rd, 0, rs1, rs2, 0x00);
    }

    pub fn emitAddw(self: *RiscV64Encoder, rd: u5, rs1: u5, rs2: u5) !void {
        try self.emitR(0x3B, rd, 0, rs1, rs2, 0x00);
    }

    pub fn emitSub(self: *RiscV64Encoder, rd: u5, rs1: u5, rs2: u5) !void {
        try self.emitR(0x33, rd, 0, rs1, rs2, 0x20);
    }

    pub fn emitSubw(self: *RiscV64Encoder, rd: u5, rs1: u5, rs2: u5) !void {
        try self.emitR(0x3B, rd, 0, rs1, rs2, 0x20);
    }

    pub fn emitMul(self: *RiscV64Encoder, rd: u5, rs1: u5, rs2: u5) !void {
        try self.emitR(0x33, rd, 0, rs1, rs2, 0x01);
    }

    pub fn emitMulw(self: *RiscV64Encoder, rd: u5, rs1: u5, rs2: u5) !void {
        try self.emitR(0x3B, rd, 0, rs1, rs2, 0x01);
    }

    pub fn emitAddi(self: *RiscV64Encoder, rd: u5, rs1: u5, imm12: u12) !void {
        const simm: i12 = @bitCast(imm12);
        if (self.enable_rvc) {
            if (rd == 0 and rs1 == 0 and simm == 0) {
                try self.emitHalf(0x0001); // c.nop
                return;
            }
            if (rd != 0 and simm >= -32 and simm <= 31) {
                const u6v: u6 = @bitCast(@as(i6, @intCast(simm)));
                const lo5: u16 = u6v & 0x1F;
                const b5: u16 = (u6v >> 5) & 1;
                if (rs1 == 0) {
                    try self.emitHalf(@as(u16, 0x4001) | (lo5 << 2) | (@as(u16, rd) << 7) | (b5 << 12)); // c.li
                    return;
                }
                if (rs1 == rd and simm != 0) {
                    try self.emitHalf(@as(u16, 0x0001) | (lo5 << 2) | (@as(u16, rd) << 7) | (b5 << 12)); // c.addi
                    return;
                }
            }
            if (rd != 0 and rs1 != 0 and simm == 0) {
                try self.emitHalf(@as(u16, 0x8002) | (@as(u16, rs1) << 2) | (@as(u16, rd) << 7)); // c.mv
                return;
            }
        }
        try self.emitI(0x13, rd, 0, rs1, imm12);
    }

    pub fn emitAddiw(self: *RiscV64Encoder, rd: u5, rs1: u5, imm12: u12) !void {
        const simm: i12 = @bitCast(imm12);
        if (self.enable_rvc and rd != 0 and rs1 == rd and simm >= -32 and simm <= 31) {
            const u6v: u6 = @bitCast(@as(i6, @intCast(simm)));
            try self.emitHalf(@as(u16, 0x2001) | (@as(u16, u6v & 0x1F) << 2) | (@as(u16, rd) << 7) | (@as(u16, (u6v >> 5) & 1) << 12));
            return;
        }
        try self.emitI(0x1B, rd, 0, rs1, imm12);
    }

    pub fn emitJalr(self: *RiscV64Encoder, rd: u5, rs1: u5, imm12: u12) !void {
        if (self.enable_rvc and imm12 == 0 and rs1 != 0) {
            if (rd == 0) {
                try self.emitHalf(@as(u16, 0x8002) | (@as(u16, rs1) << 7)); // c.jr
                return;
            }
            if (rd == 1) {
                try self.emitHalf(@as(u16, 0x9002) | (@as(u16, rs1) << 7)); // c.jalr
                return;
            }
        }
        try self.emitI(0x67, rd, 0, rs1, imm12);
    }

    pub fn emitLw(self: *RiscV64Encoder, rd: u5, rs1: u5, imm12: u12) !void {
        try self.emitI(0x03, rd, 2, rs1, imm12);
    }

    pub fn emitSlli(self: *RiscV64Encoder, rd: u5, rs1: u5, shamt: u6) !void {
        if (self.enable_rvc and rd != 0 and rs1 == rd and shamt != 0) {
            try self.emitHalf(@as(u16, 0x0002) | (@as(u16, shamt & 0x1F) << 2) | (@as(u16, rd) << 7) | (@as(u16, (shamt >> 5) & 1) << 12));
            return;
        }
        try self.emitI(0x13, rd, 1, rs1, @as(u12, shamt));
    }

    pub fn emitSrli(self: *RiscV64Encoder, rd: u5, rs1: u5, shamt: u6) !void {
        try self.emitI(0x13, rd, 5, rs1, @as(u12, shamt));
    }

    pub fn emitSrai(self: *RiscV64Encoder, rd: u5, rs1: u5, shamt: u6) !void {
        try self.emitI(0x13, rd, 5, rs1, 0x400 | @as(u12, shamt));
    }

    pub fn emitSlliw(self: *RiscV64Encoder, rd: u5, rs1: u5, shamt: u5) !void {
        try self.emitI(0x1B, rd, 1, rs1, @as(u12, shamt));
    }

    pub fn emitSrliw(self: *RiscV64Encoder, rd: u5, rs1: u5, shamt: u5) !void {
        try self.emitI(0x1B, rd, 5, rs1, @as(u12, shamt));
    }

    pub fn emitSraiw(self: *RiscV64Encoder, rd: u5, rs1: u5, shamt: u5) !void {
        try self.emitI(0x1B, rd, 5, rs1, 0x400 | @as(u12, shamt));
    }

    /// Materializes an arbitrary signed 64-bit immediate into `rd`.
    /// Emits the coverage entry increment for one basic block: an
    /// AMOADD.D.AQRL of +1 on the block's heap counter, the same
    /// atomic add the call-ref PIC path uses for its hit counters.
    /// The address is materialized in T6 with the general immediate
    /// loader (which writes only its destination), the +1 in T0 and
    /// the discarded old value lands in T1; T0, T1 and T6 are all
    /// reserved encoder scratch, outside the allocator pools
    /// (a0-a7, t3-t4, s1-s11). The length varies with the address
    /// because the immediate loader does.
    pub fn emitCoverageBlockEntry(self: *RiscV64Encoder, bb_idx: u32) !void {
        const gen = self.coverage_generator orelse return;
        const counter = gen.counterFor(self.func_idx, bb_idx) orelse return;
        const addr: i64 = @intCast(@intFromPtr(&counter.hits));
        try self.emitLoadImm(RV_T6, addr);
        try self.emitI(0x13, RV_T0, 0b000, 0, 1);
        try self.emitR(0x2F, RV_T1, 0b011, RV_T6, RV_T0, 0x03);
    }

    pub fn emitLoadImm(self: *RiscV64Encoder, rd: u5, imm: i64) !void {
        if (rd == 0) return;
        if (imm >= -2048 and imm <= 2047) {
            const imm12: u12 = @bitCast(@as(i12, @intCast(imm)));
            try self.emitAddi(rd, 0, imm12);
            return;
        }
        const lo_u12: u12 = @truncate(@as(u64, @bitCast(imm)));
        const lo_i12: i12 = @bitCast(lo_u12);
        const hi_shifted_i128 = (@as(i128, imm) - @as(i128, lo_i12)) >> 12;
        if (hi_shifted_i128 >= -0x80000 and hi_shifted_i128 <= 0x7FFFF) {
            const upper_i32: i32 = @intCast(hi_shifted_i128);
            const upper_u20: u20 = @truncate(@as(u32, @bitCast(upper_i32)));
            try self.emitLui(rd, upper_u20);
            if (lo_i12 != 0) try self.emitAddiw(rd, rd, lo_u12);
            return;
        }
        const next_imm: i64 = @intCast(hi_shifted_i128);
        try self.emitLoadImm(rd, next_imm);
        try self.emitSlli(rd, rd, 12);
        if (lo_i12 != 0) try self.emitAddi(rd, rd, lo_u12);
    }

    fn isRvcReg(r: u5) bool {
        return r >= 8 and r <= 15;
    }

    /// Loads from `offset(base)` using `funct3` (0=lb,1=lh,2=lw,3=ld,4=lbu,5=lhu,6=lwu).
    pub fn emitLoadSignedOffset(self: *RiscV64Encoder, rd: u5, base: u5, offset: i64, scratch: u5, funct3: u3) !void {
        if (self.enable_rvc and offset >= 0 and rd != 0) {
            const uoff: u64 = @intCast(offset);
            if (base == RV_SP) {
                if (funct3 == 3 and uoff <= 504 and (uoff & 7) == 0) {
                    const inst: u16 = 0x6002 |
                        (@as(u16, @truncate((uoff >> 5) & 1)) << 12) |
                        (@as(u16, rd) << 7) |
                        (@as(u16, @truncate((uoff >> 3) & 3)) << 5) |
                        (@as(u16, @truncate((uoff >> 6) & 7)) << 2);
                    try self.emitHalf(inst); // c.ldsp
                    return;
                }
                if (funct3 == 2 and uoff <= 252 and (uoff & 3) == 0) {
                    const inst: u16 = 0x4002 |
                        (@as(u16, @truncate((uoff >> 5) & 1)) << 12) |
                        (@as(u16, rd) << 7) |
                        (@as(u16, @truncate((uoff >> 2) & 7)) << 4) |
                        (@as(u16, @truncate((uoff >> 6) & 3)) << 2);
                    try self.emitHalf(inst); // c.lwsp
                    return;
                }
            }
            if (isRvcReg(rd) and isRvcReg(base)) {
                const rdp = @as(u16, rd - 8);
                const rs1p = @as(u16, base - 8);
                if (funct3 == 3 and uoff <= 248 and (uoff & 7) == 0) {
                    const inst: u16 = 0x6000 |
                        (@as(u16, @truncate((uoff >> 3) & 7)) << 10) |
                        (rs1p << 7) |
                        (@as(u16, @truncate((uoff >> 6) & 3)) << 5) |
                        (rdp << 2);
                    try self.emitHalf(inst); // c.ld
                    return;
                }
                if (funct3 == 2 and uoff <= 124 and (uoff & 3) == 0) {
                    const inst: u16 = 0x4000 |
                        (@as(u16, @truncate((uoff >> 3) & 7)) << 10) |
                        (rs1p << 7) |
                        (@as(u16, @truncate((uoff >> 2) & 1)) << 6) |
                        (@as(u16, @truncate((uoff >> 6) & 1)) << 5) |
                        (rdp << 2);
                    try self.emitHalf(inst); // c.lw
                    return;
                }
            }
        }
        if (offset >= -2048 and offset <= 2047) {
            const imm12: u12 = @bitCast(@as(i12, @intCast(offset)));
            try self.emitI(0x03, rd, funct3, base, imm12);
        } else {
            const tmp: u5 = if (scratch != base) scratch else (if (base == RV_T0) RV_T1 else RV_T0);
            try self.emitLoadImm(tmp, offset);
            try self.emitAdd(tmp, base, tmp);
            try self.emitI(0x03, rd, funct3, tmp, 0);
        }
    }

    /// Stores `rs2` to `offset(base)` using `funct3` (0=sb,1=sh,2=sw,3=sd).
    pub fn emitStoreSignedOffset(self: *RiscV64Encoder, rs2: u5, base: u5, offset: i64, scratch: u5, funct3: u3) !void {
        if (self.enable_rvc and offset >= 0) {
            const uoff: u64 = @intCast(offset);
            if (base == RV_SP) {
                if (funct3 == 3 and uoff <= 504 and (uoff & 7) == 0) {
                    const inst: u16 = 0xE002 |
                        (@as(u16, @truncate((uoff >> 3) & 7)) << 10) |
                        (@as(u16, @truncate((uoff >> 6) & 7)) << 7) |
                        (@as(u16, rs2) << 2);
                    try self.emitHalf(inst); // c.sdsp
                    return;
                }
                if (funct3 == 2 and uoff <= 252 and (uoff & 3) == 0) {
                    const inst: u16 = 0xC002 |
                        (@as(u16, @truncate((uoff >> 2) & 0xF)) << 9) |
                        (@as(u16, @truncate((uoff >> 6) & 3)) << 7) |
                        (@as(u16, rs2) << 2);
                    try self.emitHalf(inst); // c.swsp
                    return;
                }
            }
            if (isRvcReg(rs2) and isRvcReg(base)) {
                const rs2p = @as(u16, rs2 - 8);
                const rs1p = @as(u16, base - 8);
                if (funct3 == 3 and uoff <= 248 and (uoff & 7) == 0) {
                    const inst: u16 = 0xE000 |
                        (@as(u16, @truncate((uoff >> 3) & 7)) << 10) |
                        (rs1p << 7) |
                        (@as(u16, @truncate((uoff >> 6) & 3)) << 5) |
                        (rs2p << 2);
                    try self.emitHalf(inst); // c.sd
                    return;
                }
                if (funct3 == 2 and uoff <= 124 and (uoff & 3) == 0) {
                    const inst: u16 = 0xC000 |
                        (@as(u16, @truncate((uoff >> 3) & 7)) << 10) |
                        (rs1p << 7) |
                        (@as(u16, @truncate((uoff >> 2) & 1)) << 6) |
                        (@as(u16, @truncate((uoff >> 6) & 1)) << 5) |
                        (rs2p << 2);
                    try self.emitHalf(inst); // c.sw
                    return;
                }
            }
        }
        if (offset >= -2048 and offset <= 2047) {
            try self.emitS(0x23, funct3, base, rs2, @intCast(offset));
        } else {
            const tmp: u5 = if (scratch != base and scratch != rs2) scratch else RV_T2;
            try self.emitLoadImm(tmp, offset);
            try self.emitAdd(tmp, base, tmp);
            try self.emitS(0x23, funct3, tmp, rs2, 0);
        }
    }

    pub fn emitFld(self: *RiscV64Encoder, fd: u5, base: u5, offset: i64, scratch: u5) !void {
        try self.emitFpLoadSigned(fd, base, offset, scratch, 3);
    }

    pub fn emitFsd(self: *RiscV64Encoder, fs: u5, base: u5, offset: i64, scratch: u5) !void {
        try self.emitFpStoreSigned(fs, base, offset, scratch, 3);
    }

    pub fn emitFpLoadSigned(self: *RiscV64Encoder, fd: u5, base: u5, offset: i64, scratch: u5, funct3: u3) !void {
        // Note: on RV64C only double-precision (funct3==3) compresses; funct3==2 opcodes are c.ld/c.sd.
        if (self.enable_rvc and funct3 == 3 and offset >= 0) {
            const uoff: u64 = @intCast(offset);
            if (uoff & 7 == 0) {
                if (base == RV_SP and uoff <= 504) {
                    const inst: u16 = 0x2002 |
                        (@as(u16, @truncate((uoff >> 5) & 1)) << 12) |
                        (@as(u16, fd) << 7) |
                        (@as(u16, @truncate((uoff >> 3) & 3)) << 5) |
                        (@as(u16, @truncate((uoff >> 6) & 7)) << 2);
                    try self.emitHalf(inst); // c.fldsp
                    return;
                }
                if (isRvcReg(fd) and isRvcReg(base) and uoff <= 248) {
                    const inst: u16 = 0x2000 |
                        (@as(u16, @truncate((uoff >> 3) & 7)) << 10) |
                        (@as(u16, base - 8) << 7) |
                        (@as(u16, @truncate((uoff >> 6) & 3)) << 5) |
                        (@as(u16, fd - 8) << 2);
                    try self.emitHalf(inst); // c.fld
                    return;
                }
            }
        }
        if (offset >= -2048 and offset <= 2047) {
            const imm12: u12 = @bitCast(@as(i12, @intCast(offset)));
            try self.emitI(0x07, fd, funct3, base, imm12);
        } else {
            const tmp: u5 = if (scratch != base) scratch else RV_T1;
            try self.emitLoadImm(tmp, offset);
            try self.emitAdd(tmp, base, tmp);
            try self.emitI(0x07, fd, funct3, tmp, 0);
        }
    }

    pub fn emitFpStoreSigned(self: *RiscV64Encoder, fs: u5, base: u5, offset: i64, scratch: u5, funct3: u3) !void {
        if (self.enable_rvc and funct3 == 3 and offset >= 0) {
            const uoff: u64 = @intCast(offset);
            if (uoff & 7 == 0) {
                if (base == RV_SP and uoff <= 504) {
                    const inst: u16 = 0xA002 |
                        (@as(u16, @truncate((uoff >> 3) & 7)) << 10) |
                        (@as(u16, @truncate((uoff >> 6) & 7)) << 7) |
                        (@as(u16, fs) << 2);
                    try self.emitHalf(inst); // c.fsdsp
                    return;
                }
                if (isRvcReg(fs) and isRvcReg(base) and uoff <= 248) {
                    const inst: u16 = 0xA000 |
                        (@as(u16, @truncate((uoff >> 3) & 7)) << 10) |
                        (@as(u16, base - 8) << 7) |
                        (@as(u16, @truncate((uoff >> 6) & 3)) << 5) |
                        (@as(u16, fs - 8) << 2);
                    try self.emitHalf(inst); // c.fsd
                    return;
                }
            }
        }
        if (offset >= -2048 and offset <= 2047) {
            try self.emitS(0x27, funct3, base, fs, @intCast(offset));
        } else {
            const tmp: u5 = if (scratch != base) scratch else RV_T1;
            try self.emitLoadImm(tmp, offset);
            try self.emitAdd(tmp, base, tmp);
            try self.emitS(0x27, funct3, tmp, fs, 0);
        }
    }

    pub fn emitFenceRwRw(self: *RiscV64Encoder) !void {
        try self.emitWord(0x0330000F);
    }

    pub fn emitRet(self: *RiscV64Encoder) !void {
        try self.emitJalr(0, RV_RA, 0);
    }

    pub fn emitNop(self: *RiscV64Encoder) !void {
        try self.emitAddi(0, 0, 0);
    }

    pub fn emitJmp(self: *RiscV64Encoder, target_label: u32) !void {
        try self.jump_patches.append(.{
            .patch_pos = self.code.items.len,
            .target_label = target_label,
            .kind = .jal,
        });
        try self.emitWord(0x0000006F);
    }

    pub fn emitCondJumpInverted(self: *RiscV64Encoder, inv_funct3: u3, rs1: u5, rs2: u5, target_label: u32) !void {
        try self.emitB(0x63, inv_funct3, rs1, rs2, 8);
        try self.emitJmp(target_label);
    }

    pub fn encode(self: *RiscV64Encoder, instr: MachInstr) !void {
        try emit_ops.encodeRiscV64Op(self, instr);
    }

    pub fn resolveJumps(self: *RiscV64Encoder) !void {
        for (self.jump_patches.items) |patch| {
            const target_offset = self.label_offsets.get(patch.target_label) orelse continue;
            const offset = @as(i64, @intCast(target_offset)) - @as(i64, @intCast(patch.patch_pos));

            var word = std.mem.readInt(u32, self.code.items[patch.patch_pos..][0..4], .little);
            if (patch.kind == .jal) {
                if (@mod(offset, 2) != 0) return error.UnalignedJumpTarget;
                if (offset < -1048576 or offset > 1048574) return error.JumpOffsetOutOfRange;
                const offset_u = @as(u32, @bitCast(@as(i32, @intCast(offset))));
                const imm20 = (offset_u >> 20) & 1;
                const imm10_1 = (offset_u >> 1) & 0x3FF;
                const imm11 = (offset_u >> 11) & 1;
                const imm19_12 = (offset_u >> 12) & 0xFF;

                const jal_imm = (imm20 << 31) | (imm10_1 << 21) | (imm11 << 20) | (imm19_12 << 12);
                word = (word & 0x00000FFF) | jal_imm;
            } else {
                if (@mod(offset, 2) != 0) return error.UnalignedJumpTarget;
                if (offset < -4096 or offset > 4094) return error.JumpOffsetOutOfRange;
                const funct3: u3 = @truncate((word >> 12) & 7);
                const rs1: u5 = @truncate((word >> 15) & 31);
                const rs2: u5 = @truncate((word >> 20) & 31);
                word = encodeB(@truncate(word & 0x7F), funct3, rs1, rs2, @intCast(offset));
            }
            var buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &buf, word, .little);
            @memcpy(self.code.items[patch.patch_pos .. patch.patch_pos + 4], &buf);
        }
    }

    pub fn getCode(self: *RiscV64Encoder) []const u8 {
        return self.code.items;
    }
};
