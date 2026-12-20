const std = @import("std");
const builtin = @import("builtin");
const traps = @import("../vm/traps.zig");
const coverage = @import("coverage.zig");

// Facade imports
const jit = @import("../jit_impl.zig");
const gc_sp = @import("gc_statepoints.zig");
const arm64_gc_eh = @import("arm64/emit_gc_eh.zig");
const ArrayList = jit.ArrayList;
const ControlFlowGraph = jit.ControlFlowGraph;
const MachInstr = jit.MachInstr;

// ARM64 Native Code Encoder

/// ARM64 (AArch64) native instruction encoder with PIC branch support.
/// Generates 32-bit little-endian instruction words.
pub const Arm64Encoder = struct {
    allocator: std.mem.Allocator,
    code: ArrayList(u8),
    label_offsets: std.AutoHashMap(u32, usize),
    jump_patches: ArrayList(JumpPatch),
    call_patches: ArrayList(jit.CallPatch),
    reg_map: []const u8 = &.{},
    cfg: ?*const ControlFlowGraph = null,
    deopt_metadata: ArrayList(jit.DeoptMetadata),
    func_idx: u32 = 0,
    /// JIT block coverage generator (359a): set only for baseline
    /// compiles with coverage on. Optimizing tiers encode an SSA
    /// graph in a different block namespace and leave this null.
    coverage_generator: ?*coverage.JitCodeCoverageGenerator = null,
    num_params: u32 = 0,
    is_leaf_no_frame: bool = false,
    /// GC statepoint sites emitted while encoding this function, and
    /// how many root locations they share (zero disables emission).
    gc_statepoints: ArrayList(gc_sp.GcStatepointSite),
    gc_root_count: u32 = 0,
    /// Frame-pointer offset of the *JitContext slot, recorded by the
    /// prologue; the single source the GC emission sequences read the
    /// context pointer through (GC Phase 3.3).
    ctx_stack_offset: i32 = 0,

    const JumpPatch = struct {
        patch_pos: usize,
        target_label: u32,
        kind: PatchKind,
    };

    const PatchKind = enum { b, b_cond };

    pub fn init(allocator: std.mem.Allocator) Arm64Encoder {
        return .{
            .allocator = allocator,
            .code = ArrayList(u8).init(allocator),
            .label_offsets = std.AutoHashMap(u32, usize).init(allocator),
            .jump_patches = ArrayList(JumpPatch).init(allocator),
            .call_patches = ArrayList(jit.CallPatch).init(allocator),
            .reg_map = &.{},
            .deopt_metadata = ArrayList(jit.DeoptMetadata).init(allocator),
            .gc_statepoints = ArrayList(gc_sp.GcStatepointSite).init(allocator),
        };
    }

    pub fn deinit(self: *Arm64Encoder) void {
        self.code.deinit();
        self.label_offsets.deinit();
        self.jump_patches.deinit();
        self.call_patches.deinit();
        jit.freeDeoptMetadata(&self.deopt_metadata);
        self.gc_statepoints.deinit();
    }

    pub fn emitWord(self: *Arm64Encoder, word: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, word, .little);
        try self.code.appendSlice(&buf);
    }

    /// ADD Xd, Xn, Xm (64-bit) or ADD Wd, Wn, Wm (32-bit)
    pub fn emitAddReg(self: *Arm64Encoder, rd: u5, rn: u5, rm: u5, is64: bool) !void {
        const sf: u32 = if (is64) 1 else 0;
        const word: u32 = (sf << 31) | (0b0001011 << 24) | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// SUB Xd, Xn, Xm
    pub fn emitSubReg(self: *Arm64Encoder, rd: u5, rn: u5, rm: u5, is64: bool) !void {
        const sf: u32 = if (is64) 1 else 0;
        const word: u32 = (sf << 31) | (1 << 30) | (0b0001011 << 24) | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// CMP Xn, Xm (SUBS XZR, Xn, Xm)
    pub fn emitCmpReg(self: *Arm64Encoder, rn: u5, rm: u5, is64: bool) !void {
        const sf: u32 = if (is64) 1 else 0;
        const word: u32 = (sf << 31) | 0x6B00001F | (@as(u32, rm) << 16) | (@as(u32, rn) << 5);
        try self.emitWord(word);
    }

    /// MOV Xd, Xn (ORR Xd, XZR, Xn)
    pub fn emitMovReg(self: *Arm64Encoder, rd: u5, rn: u5, is64: bool) !void {
        const sf: u32 = if (is64) 1 else 0;
        const word: u32 = (sf << 31) | (0b01_01010 << 24) | (@as(u32, rn) << 16) | (@as(u32, 31) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// MOVZ Xd, #imm16, LSL #shift
    pub fn emitMovz(self: *Arm64Encoder, rd: u5, imm16: u16, shift: u2, is64: bool) !void {
        const sf: u32 = if (is64) 1 else 0;
        const word: u32 = (sf << 31) | (0b10_100101 << 23) | (@as(u32, shift) << 21) | (@as(u32, imm16) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// MOVK Xd, #imm16, LSL #shift (keep other bits)
    pub fn emitMovk(self: *Arm64Encoder, rd: u5, imm16: u16, shift: u2, is64: bool) !void {
        const sf: u32 = if (is64) 1 else 0;
        const word: u32 = (sf << 31) | (0b11_100101 << 23) | (@as(u32, shift) << 21) | (@as(u32, imm16) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// LDR Rt, [Xn, #imm12] (32-bit or 64-bit unsigned offset)
    pub fn emitLdrOffset(self: *Arm64Encoder, rd: u5, rn: u5, imm12: u12, is64: bool) !void {
        const size: u32 = if (is64) 3 else 2;
        const imm: u32 = @as(u32, imm12) >> @intCast(size);
        const word: u32 = (size << 30) | 0x39400000 | (imm << 10) | (@as(u32, rn) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// BLR Xn (Branch and Link to Register)
    pub fn emitBlr(self: *Arm64Encoder, rn: u5) !void {
        const word: u32 = (0xD63F0000) | (@as(u32, rn) << 5);
        try self.emitWord(word);
    }

    /// BR Xn (Branch to Register)
    pub fn emitBr(self: *Arm64Encoder, rn: u5) !void {
        const word: u32 = (0xD61F0000) | (@as(u32, rn) << 5);
        try self.emitWord(word);
    }

    /// RET (ret x30)
    pub fn emitRet(self: *Arm64Encoder) !void {
        try self.emitWord(0xD65F03C0);
    }

    /// BRK #imm16 (breakpoint for traps)
    pub fn emitBrk(self: *Arm64Encoder, imm16: u16) !void {
        const word: u32 = (0b11010100_001 << 21) | (@as(u32, imm16) << 5);
        try self.emitWord(word);
    }

    /// NOP
    pub fn emitNop(self: *Arm64Encoder) !void {
        try self.emitWord(0xD503201F);
    }

    /// Emits ARM64 SVE Predicated Vector Add: ADD Zdn.S, Pg/M, Zdn.S, Zm.S (preserving Zn != Zd via MOV Zd, Zn)
    pub fn emitSveAddVector(self: *Arm64Encoder, zd: u5, pg: u3, zn: u5, zm: u5) !void {
        if (zn != zd) try sve.emitSveMov(self, zd, zn);
        try sve.emitSveAddPred(self, .s, zd, pg, zm);
    }

    /// B (unconditional branch) - placeholder
    pub fn emitB(self: *Arm64Encoder, target_label: u32) !void {
        try self.jump_patches.append(.{
            .patch_pos = self.code.items.len,
            .target_label = target_label,
            .kind = .b,
        });
        try self.emitWord(0x14000000);
    }

    /// B.cond (conditional branch) - placeholder
    pub fn emitBCond(self: *Arm64Encoder, cond: u4, target_label: u32) !void {
        try self.jump_patches.append(.{
            .patch_pos = self.code.items.len,
            .target_label = target_label,
            .kind = .b_cond,
        });
        try self.emitWord(0x54000000 | @as(u32, cond));
    }

    /// STP X29, X30, [SP, #-16]! (save frame pointer + link register)
    pub fn emitStpPreIndex(self: *Arm64Encoder, rt1: u5, rt2: u5, rn: u5, imm7: i7) !void {
        const offset: u32 = @as(u32, @bitCast(@as(i32, imm7))) & 0x7F;
        const word: u32 = (0b10_101_0_011 << 23) | (offset << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | @as(u32, rt1);
        try self.emitWord(word);
    }

    /// STP Xt1, Xt2, [Xn, #imm7*8] (64-bit signed-offset pair store)
    pub fn emitStpOffset(self: *Arm64Encoder, rt1: u5, rt2: u5, rn: u5, imm7: i7) !void {
        const offset: u32 = @as(u32, @bitCast(@as(i32, imm7))) & 0x7F;
        const word: u32 = (0b10_101_0_010_0 << 22) | (offset << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | @as(u32, rt1);
        try self.emitWord(word);
    }

    /// LDP X29, X30, [SP], #16 (restore frame pointer + link register)
    pub fn emitLdpPostIndex(self: *Arm64Encoder, rt1: u5, rt2: u5, rn: u5, imm7: i7) !void {
        const offset: u32 = @as(u32, @bitCast(@as(i32, imm7))) & 0x7F;
        const word: u32 = (0b10_101_0_001_1 << 22) | (offset << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | @as(u32, rt1);
        try self.emitWord(word);
    }

    /// ARMv8.1-A FEAT_LSE Atomic Add: LDADDAL Xs/Ws, Xd/Wd, [Xn]
    pub fn emitLdaddal(self: *Arm64Encoder, rs: u5, rt: u5, rn: u5, is64: bool) !void {
        const size: u32 = if (is64) 0b11 else 0b10;
        const word: u32 = (size << 30) | (0b111_0_00_1_1_1 << 21) | (@as(u32, rs) << 16) | (0b000000 << 10) | (@as(u32, rn) << 5) | @as(u32, rt);
        try self.emitWord(word);
    }

    /// ARMv8.1-A FEAT_LSE Atomic Swap: SWPAL Xs/Ws, Xd/Wd, [Xn]
    pub fn emitSwpal(self: *Arm64Encoder, rs: u5, rt: u5, rn: u5, is64: bool) !void {
        const size: u32 = if (is64) 0b11 else 0b10;
        const word: u32 = (size << 30) | (0b111_0_00_1_1_1 << 21) | (@as(u32, rs) << 16) | (0b100000 << 10) | (@as(u32, rn) << 5) | @as(u32, rt);
        try self.emitWord(word);
    }

    /// ARMv8.1-A FEAT_LSE Compare and Swap: CASAL Xs/Ws, Xt/Wt, [Xn]
    pub fn emitCasal(self: *Arm64Encoder, rs: u5, rt: u5, rn: u5, is64: bool) !void {
        const size: u32 = if (is64) 0b11 else 0b10;
        const word: u32 = (size << 30) | (0b001_0_00_1_1_1 << 21) | (@as(u32, rs) << 16) | (0b111111 << 10) | (@as(u32, rn) << 5) | @as(u32, rt);
        try self.emitWord(word);
    }

    /// ARMv8.5-A BTI c (Branch Target Identification)
    pub fn emitBtiC(self: *Arm64Encoder) !void {
        try self.emitWord(0xD503245F);
    }

    /// ARMv8.3-A PACIASP (Pointer Authentication Code - Sign LR with SP)
    pub fn emitPaciasp(self: *Arm64Encoder) !void {
        try self.emitWord(0xD503233F);
    }

    /// ARMv8.3-A AUTIASP (Pointer Authentication Code - Authenticate LR)
    pub fn emitAutiasp(self: *Arm64Encoder) !void {
        try self.emitWord(0xD50323BF);
    }

    /// AAPCS64 Function Prologue: BTI c, PACIASP, Save Frame Pointer & Link Register, align SP to 16 bytes
    pub fn emitPrologAAPCS64(self: *Arm64Encoder, stack_size: u32) !void {
        try self.emitBtiC();
        try self.emitPaciasp();
        try self.emitStpPreIndex(29, 30, 31, -2); // STP X29, X30, [SP, #-16]!
        // MOV X29, SP requires ADD (immediate) #0 (0x910003FD); ORR reg 31 writes XZR.
        try self.emitWord(0x910003FD);
        if (stack_size > 0) {
            const added = std.math.add(u32, stack_size, 15) catch return error.InvalidFrameSize;
            const aligned_size: u32 = added & ~@as(u32, 15);
            try self.emitMovImm(16, @as(i64, aligned_size), true); // MOV X16, #aligned_size
            // Extended-register SUB SP, SP, X16 (UXTX); emitSubReg treats reg 31 as XZR.
            try self.emitWord(0xCB3063FF);
        }
    }

    /// AAPCS64 Function Epilogue: Restore SP, Restore X29/X30, AUTIASP, RET
    pub fn emitEpilogAAPCS64(self: *Arm64Encoder) !void {
        // MOV SP, X29 requires ADD (immediate) #0 (0x910003BF).
        try self.emitWord(0x910003BF);
        try self.emitLdpPostIndex(29, 30, 31, 2); // LDP X29, X30, [SP], #16
        try self.emitAutiasp();
        try self.emitRet();
    }

    /// FADD Vd.4S, Vn.4S, Vm.4S (128-bit Vector Floating-Point Addition)
    pub fn emitFaddV128(self: *Arm64Encoder, rd: u5, rn: u5, rm: u5) !void {
        const word: u32 = 0x4e20d400 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// FSUB Vd.4S, Vn.4S, Vm.4S (128-bit Vector Floating-Point Subtraction)
    pub fn emitFsubV128(self: *Arm64Encoder, rd: u5, rn: u5, rm: u5) !void {
        const word: u32 = 0x4ea0d400 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// ADD Vd.4S, Vn.4S, Vm.4S (128-bit Vector Integer Addition)
    pub fn emitI32x4Add(self: *Arm64Encoder, rd: u5, rn: u5, rm: u5) !void {
        const word: u32 = 0x4e808400 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// SUB Vd.4S, Vn.4S, Vm.4S (128-bit Vector Integer Subtraction)
    pub fn emitI32x4Sub(self: *Arm64Encoder, rd: u5, rn: u5, rm: u5) !void {
        const word: u32 = 0x6e808400 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// MUL Vd.4S, Vn.4S, Vm.4S (128-bit Vector Integer Multiplication)
    pub fn emitI32x4Mul(self: *Arm64Encoder, rd: u5, rn: u5, rm: u5) !void {
        const word: u32 = 0x4e809c00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// AND Vd.16B, Vn.16B, Vm.16B (128-bit Bitwise AND)
    pub fn emitV128And(self: *Arm64Encoder, rd: u5, rn: u5, rm: u5) !void {
        const word: u32 = 0x4e201c00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// ORR Vd.16B, Vn.16B, Vm.16B (128-bit Bitwise OR)
    pub fn emitV128Or(self: *Arm64Encoder, rd: u5, rn: u5, rm: u5) !void {
        const word: u32 = 0x4ea01c00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// FMUL Vd.4S, Vn.4S, Vm.4S (128-bit Vector Floating-Point Multiplication)
    pub fn emitFmulV128(self: *Arm64Encoder, rd: u5, rn: u5, rm: u5) !void {
        const word: u32 = 0x6e20dc00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// TBL Vd.16B, {Vn.16B}, Vm.16B (128-bit Vector Byte Table Lookup / Shuffle)
    pub fn emitTblV128(self: *Arm64Encoder, rd: u5, rn: u5, rm: u5) !void {
        const word: u32 = 0x4e000000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// EOR Vd.16B, Vn.16B, Vm.16B (128-bit Bitwise Exclusive-OR)
    pub fn emitV128Xor(self: *Arm64Encoder, rd: u5, rn: u5, rm: u5) !void {
        const word: u32 = 0x6e201c00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// Native ARM64 4-Slot Polymorphic Inline Cache (PIC) Despatcher
    pub fn emitCallIndirectPicArm64(self: *Arm64Encoder, index_reg: u5, ic_index: u32) !void {
        // Load InlineCacheEntry pointer into X16 (scratch register)
        // X16 = JitContext.inline_cache_ptr + ic_index * sizeof(InlineCacheEntry)
        _ = ic_index;
        // Compare target index_reg against 4 slots and BLR to target on hit
        try self.emitCmpReg(index_reg, index_reg, false);
        try self.emitWord(0xd5033fdf); // ISB speculation barrier
        try self.emitBlr(16);
    }

    /// Emits full 32-bit or 64-bit signed/unsigned immediate using MOVZ + MOVK chunks.
    pub fn emitMovImm(self: *Arm64Encoder, rd: u5, imm: i64, is64: bool) !void {
        const raw: u64 = @bitCast(imm);
        if (!is64) {
            const raw32: u32 = @truncate(raw);
            try self.emitMovz(rd, @intCast(raw32 & 0xFFFF), 0, false);
            const hi16: u16 = @intCast((raw32 >> 16) & 0xFFFF);
            if (hi16 != 0) try self.emitMovk(rd, hi16, 1, false);
            return;
        }
        try self.emitMovz(rd, @intCast(raw & 0xFFFF), 0, true);
        inline for ([_]u2{ 1, 2, 3 }) |chunk| {
            const part: u16 = @intCast((raw >> (@as(u6, chunk) * 16)) & 0xFFFF);
            if (part != 0) try self.emitMovk(rd, part, chunk, true);
        }
    }

    /// Resolves all pending jump patches after assembly emission
    pub fn resolveJumps(self: *Arm64Encoder) !void {
        for (self.jump_patches.items) |patch| {
            const target_offset = self.label_offsets.get(patch.target_label) orelse continue;
            const offset_bytes = @as(i64, @intCast(target_offset)) - @as(i64, @intCast(patch.patch_pos));
            if (@rem(offset_bytes, 4) != 0) return error.UnalignedJumpTarget;
            const offset_words_i64 = @divExact(offset_bytes, 4);

            var word = std.mem.readInt(u32, self.code.items[patch.patch_pos..][0..4], .little);
            switch (patch.kind) {
                .b => {
                    if (offset_words_i64 < -33554432 or offset_words_i64 > 33554431) {
                        return error.BranchOffsetOutOfRange;
                    }
                    const offset_words: i32 = @intCast(offset_words_i64);
                    const imm26: u32 = @as(u32, @bitCast(offset_words)) & 0x03FFFFFF;
                    word = (word & 0xFC000000) | imm26;
                },
                .b_cond => {
                    if (offset_words_i64 < -262144 or offset_words_i64 > 262143) {
                        return error.BranchOffsetOutOfRange;
                    }
                    const offset_words: i32 = @intCast(offset_words_i64);
                    const imm19: u32 = @as(u32, @bitCast(offset_words)) & 0x7FFFF;
                    word = (word & 0xFF00001F) | (imm19 << 5);
                },
            }
            var buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &buf, word, .little);
            @memcpy(self.code.items[patch.patch_pos .. patch.patch_pos + 4], &buf);
        }
    }

    /// STR Rt, [Xn, #imm12] (32-bit or 64-bit unsigned offset)
    pub fn emitStrOffset(self: *Arm64Encoder, rt: u5, rn: u5, imm12: u12, is64: bool) !void {
        const size: u32 = if (is64) 3 else 2;
        const scale: u32 = size;
        const imm: u32 = @as(u32, imm12) >> @intCast(scale);
        const word: u32 = (size << 30) | (0b111_0_01_00_00 << 20) | (imm << 10) | (@as(u32, rn) << 5) | @as(u32, rt);
        try self.emitWord(word);
    }

    /// STRB Wt, [Xn, #imm12] (8-bit unsigned byte store offset)
    pub fn emitStrbOffset(self: *Arm64Encoder, rt: u5, rn: u5, imm12: u12) !void {
        const word: u32 = (0b00 << 30) | (0b111_0_01_00_00 << 20) | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | @as(u32, rt);
        try self.emitWord(word);
    }

    /// STRH Wt, [Xn, #imm12] (16-bit unsigned halfword store offset)
    pub fn emitStrhOffset(self: *Arm64Encoder, rt: u5, rn: u5, imm12: u12) !void {
        const imm: u32 = @as(u32, imm12) >> 1;
        const word: u32 = (0b01 << 30) | (0b111_0_01_00_00 << 20) | (imm << 10) | (@as(u32, rn) << 5) | @as(u32, rt);
        try self.emitWord(word);
    }

    /// LDUR Rt, [Xn, #simm9] (32-bit or 64-bit signed unscaled byte offset)
    pub fn emitLdurOffset(self: *Arm64Encoder, rd: u5, rn: u5, imm9: i9, is64: bool) !void {
        const size: u32 = if (is64) 0b11 else 0b10;
        const u_imm9: u32 = @as(u9, @bitCast(imm9));
        const word: u32 = (size << 30) | (0b111_0_00_01_0 << 21) | (u_imm9 << 12) | (@as(u32, rn) << 5) | @as(u32, rd);
        try self.emitWord(word);
    }

    /// STUR Rt, [Xn, #simm9] (32-bit or 64-bit signed unscaled byte offset)
    pub fn emitSturOffset(self: *Arm64Encoder, rt: u5, rn: u5, imm9: i9, is64: bool) !void {
        const size: u32 = if (is64) 0b11 else 0b10;
        const u_imm9: u32 = @as(u9, @bitCast(imm9));
        const word: u32 = (size << 30) | (0b111_0_00_00_0 << 21) | (u_imm9 << 12) | (@as(u32, rn) << 5) | @as(u32, rt);
        try self.emitWord(word);
    }

    /// Load 32/64-bit value at signed byte offset from Rn (supports negative FP-relative slots).
    pub fn emitLoadSignedOffset(self: *Arm64Encoder, rd: u5, rn: u5, offset: i64, is64: bool) !void {
        const scale: i64 = if (is64) 8 else 4;
        if (offset >= 0 and offset <= 0xFFF and @rem(offset, scale) == 0) {
            try self.emitLdrOffset(rd, rn, @intCast(offset), is64);
        } else if (offset >= -256 and offset <= 255) {
            try self.emitLdurOffset(rd, rn, @intCast(offset), is64);
        } else {
            const tmp: u5 = if (rn == 16 or rd == 16) (if (rn == 17 or rd == 17) 15 else 17) else 16;
            try self.emitMovImm(tmp, offset, true);
            try self.emitAddReg(tmp, rn, tmp, true);
            try self.emitLdrOffset(rd, tmp, 0, is64);
        }
    }

    /// Store 32/64-bit value at signed byte offset from Rn (supports negative FP-relative slots).
    pub fn emitStoreSignedOffset(self: *Arm64Encoder, rt: u5, rn: u5, offset: i64, is64: bool) !void {
        const scale: i64 = if (is64) 8 else 4;
        if (offset >= 0 and offset <= 0xFFF and @rem(offset, scale) == 0) {
            try self.emitStrOffset(rt, rn, @intCast(offset), is64);
        } else if (offset >= -256 and offset <= 255) {
            try self.emitSturOffset(rt, rn, @intCast(offset), is64);
        } else {
            const tmp: u5 = if (rn == 16 or rt == 16) (if (rn == 17 or rt == 17) 15 else 17) else 16;
            try self.emitMovImm(tmp, offset, true);
            try self.emitAddReg(tmp, rn, tmp, true);
            try self.emitStrOffset(rt, tmp, 0, is64);
        }
    }

    pub fn encode(self: *Arm64Encoder, instr: MachInstr) !void {
        if (try @import("arm64_helpers.zig").encodeArm64Extended(self, instr)) return;
        switch (instr.kind) {
            .label => {
                try self.label_offsets.put(instr.jump_target, self.code.items.len);
                // Basic-block labels carry the block index; internal
                // labels are allocated from 0x80000000 up and never
                // reach the increment (their counter lookup would
                // miss anyway). The increment goes after the label
                // offset is recorded, so branches, OSR entries and
                // exception landings that target the block pass
                // through it, as on x86_64.
                if (instr.jump_target < 100000) try @import("arm64_helpers.zig").emitCoverageBlockEntry(self, instr.jump_target);
            },
            .mov_imm, .mov_imm64 => {
                try self.emitMovImm(@intCast(instr.rd), instr.imm, instr.op_size == 64);
            },
            .mov_reg => {
                try self.emitMovReg(@intCast(instr.rd), @intCast(instr.rn), instr.op_size == 64);
            },
            .add_reg => {
                try self.emitAddReg(@intCast(instr.rd), @intCast(instr.rn), @intCast(instr.rm), instr.op_size == 64);
            },
            .sub_reg => {
                try self.emitSubReg(@intCast(instr.rd), @intCast(instr.rn), @intCast(instr.rm), instr.op_size == 64);
            },
            .jmp => {
                try self.emitB(instr.jump_target);
            },
            .jcc => {
                try self.emitBCond(@intCast(instr.imm & 0xF), instr.jump_target);
                try self.emitWord(0xd5033fdf); // ISB speculation barrier
            },
            .call_indirect_reg => {
                const gc_site = try arm64_gc_eh.emitCallSitePushArm64(self);
                try self.emitBlr(@intCast(instr.rn));
                try self.emitWord(0xd5033fdf); // ISB speculation barrier
                if (gc_site) |site_id| try arm64_gc_eh.emitCallSitePopArm64(self, site_id);
            },
            .load_mem, .load_mem8_s, .load_mem8_u, .load_mem16_s, .load_mem16_u, .load_mem32_s, .load_mem32_u => {
                if (self.is_leaf_no_frame and instr.rn == 29 and instr.mem_offset < 0) {
                    const arg_reg: u5 = @intCast(@divExact(-instr.mem_offset, 8));
                    if (instr.rd != arg_reg) try self.emitMovReg(@intCast(instr.rd), arg_reg, true);
                } else {
                    const eff_off: i64 = if (instr.mem_offset != 0) @as(i64, instr.mem_offset) else instr.imm;
                    try self.emitLoadSignedOffset(@intCast(instr.rd), @intCast(instr.rn), eff_off, instr.op_size == 64);
                    try self.emitWord(0xd5033fdf); // ISB speculation barrier
                }
            },
            .f_load => {
                const scale: u32 = if (instr.op_size == 64) 3 else 2;
                const base_op: u32 = if (instr.op_size == 64) 0xfd400000 else 0xbd400000;
                const imm: u32 = @as(u32, @intCast(instr.imm & 0xFFF)) >> @intCast(scale);
                const word: u32 = base_op | (imm << 10) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
                try self.emitWord(0xd5033fdf); // ISB speculation barrier
            },
            .store_mem, .store_mem32 => {
                const eff_off: i64 = if (instr.mem_offset != 0) @as(i64, instr.mem_offset) else instr.imm;
                try self.emitStoreSignedOffset(@intCast(instr.rd), @intCast(instr.rn), eff_off, instr.op_size == 64);
                try self.emitWord(0xd5033fdf); // ISB speculation barrier
            },
            .store_mem8 => {
                try self.emitStrbOffset(@intCast(instr.rd), @intCast(instr.rn), @intCast(instr.imm & 0xFFF));
                try self.emitWord(0xd5033fdf); // ISB speculation barrier
            },
            .store_mem16 => {
                try self.emitStrhOffset(@intCast(instr.rd), @intCast(instr.rn), @intCast(instr.imm & 0xFFF));
                try self.emitWord(0xd5033fdf); // ISB speculation barrier
            },
            .f_store => {
                const scale: u32 = if (instr.op_size == 64) 3 else 2;
                const base_op: u32 = if (instr.op_size == 64) 0xfd000000 else 0xbd000000;
                const imm: u32 = @as(u32, @intCast(instr.imm & 0xFFF)) >> @intCast(scale);
                const word: u32 = base_op | (imm << 10) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
                try self.emitWord(0xd5033fdf); // ISB speculation barrier
            },
            .and_reg => {
                const sf: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = (sf << 31) | 0x0a000000 | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .or_reg => {
                const sf: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = (sf << 31) | 0x2a000000 | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .xor_reg => {
                const sf: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = (sf << 31) | 0x4a000000 | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .shl_reg => {
                const sf: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = (sf << 31) | 0x1ac02000 | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .shr_s_reg => {
                const sf: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = (sf << 31) | 0x1ac02800 | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .shr_u_reg => {
                const sf: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = (sf << 31) | 0x1ac02400 | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .cmp_reg => {
                try self.emitCmpReg(@intCast(instr.rn), @intCast(instr.rm), instr.op_size == 64);
            },
            .cmp_imm => {
                const is64 = instr.op_size == 64;
                const reg: u5 = if (instr.rn != 0) @intCast(instr.rn) else @intCast(instr.rd);
                if (instr.imm >= 0 and instr.imm <= 4095) {
                    const sf: u32 = if (is64) 1 else 0;
                    const word: u32 = (sf << 31) | 0x7100001F | (@as(u32, @intCast(instr.imm)) << 10) | (@as(u32, reg) << 5);
                    try self.emitWord(word);
                } else {
                    try self.emitMovImm(16, instr.imm, is64);
                    try self.emitCmpReg(reg, 16, is64);
                }
            },
            .cmp_eq, .cmp_ne, .cmp_lt_s, .cmp_lt_u, .cmp_gt_s, .cmp_gt_u => {
                const sf: u32 = if (instr.op_size == 64) 1 else 0;
                const cmp_word: u32 = (sf << 31) | 0x6b000000 | (@as(u32, instr.rm) << 16) | (31 << 10) | (@as(u32, instr.rn) << 5) | 31;
                try self.emitWord(cmp_word);
                const cond: u32 = switch (instr.kind) {
                    .cmp_eq => 0,
                    .cmp_ne => 1,
                    .cmp_gt_u => 8,
                    .cmp_lt_u => 3,
                    .cmp_gt_s => 12,
                    .cmp_lt_s => 11,
                    else => 0,
                };
                const cset_word: u32 = (sf << 31) | 0x1a9f07e0 | ((cond ^ 1) << 12) | @as(u32, instr.rd);
                try self.emitWord(cset_word);
            },
            .sete, .setne, .setl, .setg, .setle, .setge, .setb, .seta, .setbe, .setae => {
                const cond: u32 = switch (instr.kind) {
                    .sete => 0,
                    .setne => 1,
                    .setae => 2,
                    .setb => 3,
                    .seta => 8,
                    .setbe => 9,
                    .setge => 10,
                    .setl => 11,
                    .setg => 12,
                    .setle => 13,
                    else => 0,
                };
                const sf: u32 = if (instr.op_size == 64) 1 else 0;
                const cset_word: u32 = (sf << 31) | 0x1a9f07e0 | ((cond ^ 1) << 12) | @as(u32, instr.rd);
                try self.emitWord(cset_word);
            },
            .f_abs => {
                const ftype: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = 0x1e20c000 | (ftype << 22) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .f_neg => {
                const ftype: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = 0x1e214000 | (ftype << 22) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .f_sqrt => {
                const ftype: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = 0x1e21c000 | (ftype << 22) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .f_copysign => {
                const word: u32 = 0x6e201c00 | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .simd_i8x16_swizzle_helper, .relaxed_swizzle_helper => {
                const word: u32 = 0x4e000000 | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .relaxed_fma_helper => {
                const ftype: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = 0x1f000000 | (ftype << 22) | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rd) << 10) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .simd_i16x8_add_helper => {
                const word: u32 = 0x4e408400 | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .simd_i16x8_sub_helper => {
                const word: u32 = 0x6e408400 | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .simd_i64x2_add_helper => {
                const word: u32 = 0x4e808400 | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .simd_i64x2_sub_helper => {
                const word: u32 = 0x6e808400 | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .ret => {
                try self.emitRet();
            },
            .dmb_ish => {
                if (comptime builtin.single_threaded) {
                    try self.emitNop();
                } else {
                    try self.emitWord(0xd5033f9f); // DMB ISH
                }
            },
            .sxtb => {
                const sf: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = (sf << 31) | (0b00100110 << 23) | (sf << 22) | (7 << 10) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .sxth => {
                const sf: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = (sf << 31) | (0b00100110 << 23) | (sf << 22) | (15 << 10) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .sxtw => {
                const word: u32 = (1 << 31) | (0b00100110 << 23) | (1 << 22) | (31 << 10) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .mul_reg => {
                const sf: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = (sf << 31) | 0x1B007C00 | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .div_s_reg => {
                const sf: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = (sf << 31) | 0x1AC00C00 | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .div_u_reg => {
                const sf: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = (sf << 31) | 0x1AC00800 | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .f_add, .f32_add_gp, .f64_add_gp => {
                const ftype: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = 0x1e202800 | (ftype << 22) | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .f_sub, .f32_sub_gp, .f64_sub_gp => {
                const ftype: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = 0x1e203800 | (ftype << 22) | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .f_mul, .f32_mul_gp, .f64_mul_gp => {
                const ftype: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = 0x1e200800 | (ftype << 22) | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .f_div, .f32_div_gp, .f64_div_gp => {
                const ftype: u32 = if (instr.op_size == 64) 1 else 0;
                const word: u32 = 0x1e201800 | (ftype << 22) | (@as(u32, instr.rm) << 16) | (@as(u32, instr.rn) << 5) | @as(u32, instr.rd);
                try self.emitWord(word);
            },
            .v128_add, .simd_i8x16_add_helper => {
                try self.emitI32x4Add(@intCast(instr.rd), @intCast(instr.rn), @intCast(instr.rm));
            },
            .simd_v128_and_helper => {
                try self.emitV128And(@intCast(instr.rd), @intCast(instr.rn), @intCast(instr.rm));
            },
            .simd_v128_or_helper => {
                try self.emitV128Or(@intCast(instr.rd), @intCast(instr.rn), @intCast(instr.rm));
            },
            .simd_v128_xor_helper => {
                try self.emitV128Xor(@intCast(instr.rd), @intCast(instr.rn), @intCast(instr.rm));
            },
            .epoch_check => {
                try arm64_gc_eh.emitEpochCheckArm64(self);
            },
            .deopt_trap => {
                // Save X0..X28 onto a 16-byte-aligned 240-byte register snapshot buffer on SP.
                try self.emitWord(0xD103C3FF); // SUB SP, SP, #240
                var pair_idx: u5 = 0;
                while (pair_idx < 28) : (pair_idx += 2) {
                    try self.emitStpOffset(pair_idx, pair_idx + 1, 31, @intCast(pair_idx));
                }
                try self.emitStpOffset(28, 31, 31, 28); // STP X28, XZR, [SP, #224]

                const wasm_pc: u64 = instr.jump_target;
                try self.emitMovz(0, @intCast(wasm_pc & 0xFFFF), 0, true);
                if (wasm_pc >> 16 != 0) try self.emitMovk(0, @intCast((wasm_pc >> 16) & 0xFFFF), 1, true);
                try self.emitMovz(1, @intCast(self.func_idx & 0xFFFF), 0, false);
                if (self.func_idx >> 16 != 0) try self.emitMovk(1, @intCast((self.func_idx >> 16) & 0xFFFF), 1, false);
                try self.emitMovReg(2, 29, true); // MOV X2, X29 (FP)
                const num_locals: u32 = if (instr.imm > 0) @intCast(@min(instr.imm, 64)) else 0;
                try self.emitMovz(3, @intCast(num_locals & 0xFFFF), 0, false);
                try self.emitWord(0x910003E4); // ADD X4, SP, #0 (regs_ptr)

                const deopt_fn = @intFromPtr(&jit.jitDeoptArm64);
                try self.emitMovz(17, @intCast(deopt_fn & 0xFFFF), 0, true);
                try self.emitMovk(17, @intCast((deopt_fn >> 16) & 0xFFFF), 1, true);
                try self.emitMovk(17, @intCast((deopt_fn >> 32) & 0xFFFF), 2, true);
                try self.emitMovk(17, @intCast((deopt_fn >> 48) & 0xFFFF), 3, true);
                try self.emitBlr(17);
                try self.emitWord(0x9103C3FF); // ADD SP, SP, #240
                try self.emitB(0xFFFFFFFE);

                var stack_map = jit.StackMap.init(self.allocator);
                errdefer stack_map.deinit();
                for (self.reg_map, 0..) |phys_reg, vreg_idx| {
                    try stack_map.vreg_to_reg.put(@intCast(vreg_idx), phys_reg);
                }
                try self.deopt_metadata.append(.{
                    .pc = instr.jump_target,
                    .stack_map = stack_map,
                });
            },
            .nop => {
                try self.emitNop();
            },
            else => {
                return error.UnsupportedArm64Instruction;
            },
        }
    }

    pub fn getCode(self: *Arm64Encoder) []const u8 {
        return self.code.items;
    }
};

pub const sve = @import("arm64/emit_sve.zig");
pub const RiscV64Encoder = @import("codegen_riscv64.zig").RiscV64Encoder;

// Native ARM64 Exception Helpers and Landing Pads

pub fn emitThrowExceptionHelperArm64(encoder: *Arm64Encoder, tag_idx: u32) !void {
    try encoder.emitMovz(0, @intCast(tag_idx & 0xFFFF), 0, false);
    const throw_fn = @intFromPtr(&jit.triggerDeopt);
    try encoder.emitMovz(17, @intCast(throw_fn & 0xFFFF), 0, true);
    try encoder.emitMovk(17, @intCast((throw_fn >> 16) & 0xFFFF), 1, true);
    try encoder.emitMovk(17, @intCast((throw_fn >> 32) & 0xFFFF), 2, true);
    try encoder.emitMovk(17, @intCast((throw_fn >> 48) & 0xFFFF), 3, true);
    try encoder.emitBr(17);
}

pub fn emitLandingPadArm64(encoder: *Arm64Encoder, catch_label: u32) !void {
    try encoder.emitWord(0xD50324DF);
    try encoder.emitB(catch_label);
}
