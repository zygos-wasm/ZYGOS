const std = @import("std");
const jit = @import("../../jit_impl.zig");
const gc_sp = @import("../gc_statepoints.zig");
const coverage = @import("../coverage.zig");
const traps = @import("../../vm/traps.zig");

const ArrayList = jit.ArrayList;
const ControlFlowGraph = jit.ControlFlowGraph;
const MachInstr = jit.MachInstr;

pub const LA_ZERO: u8 = 0;
pub const LA_RA: u8 = 1;
pub const LA_SP: u8 = 3;
pub const LA_A0: u8 = 4;
pub const LA_A1: u8 = 5;
pub const LA_FP: u8 = 22;
/// Encoder- and selector-private scratch registers. r21 is
/// reserved by the LP64D ABI and never allocated. r20 is left
/// out of the allocator bank in reg_alloc.zig for this backend,
/// which makes it the second scratch; no compiled sequence lets
/// a value live in either register across two instructions.
/// FP temporaries are f30/f31, likewise left out of both FP
/// banks (see reg_alloc.zig).
pub const LA_SCRATCH: u8 = 21;
pub const LA_SCRATCH2: u8 = 20;
pub const LA_FT0: u8 = 30;
pub const LA_FT1: u8 = 31;

/// Native LoongArch 64-bit (LA64, LP64D) Mach encoder: the third
/// backend on the shared Mach pipeline, next to the aarch64 and
/// riscv64 encoders. The encode entry point dispatches each Mach
/// kind to the emit module that owns it (emit_core for the
/// scalar core, emit_fp for floating point and conversions,
/// emit_ops for memory, emit_simd for the SIMD kinds, emit_calls
/// for calls and helpers) and refuses every remaining kind by
/// name.
pub const LoongArch64MachEncoder = struct {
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
    /// compiles with coverage on; the .label case emits the
    /// coverage entry increment through emitCoverageBlockEntry.
    coverage_generator: ?*coverage.JitCodeCoverageGenerator = null,
    gc_statepoints: ArrayList(gc_sp.GcStatepointSite),
    gc_root_count: u32 = 0,
    /// Frame-pointer offset of the *JitContext slot, recorded by
    /// the prologue, mirroring the other backends.
    ctx_stack_offset: i32 = 0,
    /// The comparison recorded by the most recent cmp_reg /
    /// cmp_imm, consumed by the setcc kinds, jcc and csel. A
    /// cmp_imm with a non-zero immediate is recorded in the
    /// normalized form the consumers expand inline.
    cmp_rn: u8 = 0,
    cmp_rm: u8 = 0,
    cmp_imm_val: i64 = 0,
    cmp_is_imm: bool = false,
    cmp_size: u8 = 64,
    cmp_valid: bool = false,

    pub const JumpPatch = struct {
        patch_pos: usize,
        target_label: u32,
    };

    pub fn init(allocator: std.mem.Allocator) LoongArch64MachEncoder {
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

    pub fn deinit(self: *LoongArch64MachEncoder) void {
        self.code.deinit();
        self.label_offsets.deinit();
        self.jump_patches.deinit();
        self.call_patches.deinit();
        jit.freeDeoptMetadata(&self.deopt_metadata);
        self.gc_statepoints.deinit();
    }

    pub fn emitWord(self: *LoongArch64MachEncoder, word: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, word, .little);
        try self.code.appendSlice(&buf);
    }

    pub fn emit3R(self: *LoongArch64MachEncoder, op: u17, rd: u8, rj: u8, rk: u8) !void {
        const word: u32 = @as(u32, rd) |
            (@as(u32, rj) << 5) |
            (@as(u32, rk) << 10) |
            (@as(u32, op) << 15);
        try self.emitWord(word);
    }

    pub fn emit2RI12(self: *LoongArch64MachEncoder, op: u10, rd: u8, rj: u8, imm12: i32) !void {
        const uimm: u32 = @bitCast(imm12);
        const word: u32 = @as(u32, rd) |
            (@as(u32, rj) << 5) |
            ((uimm & 0xFFF) << 10) |
            (@as(u32, op) << 22);
        try self.emitWord(word);
    }

    /// Two-register format (op22 | rj | rd): the unary operations,
    /// register moves between the GP and FP banks, float
    /// conversions and the FCSR moves.
    pub fn emit2R(self: *LoongArch64MachEncoder, op22: u32, rd: u8, rj: u8) !void {
        const word: u32 = @as(u32, rd) |
            (@as(u32, rj) << 5) |
            (op22 << 10);
        try self.emitWord(word);
    }

    fn emit1RI20(self: *LoongArch64MachEncoder, op: u7, rd: u8, imm20: u32) !void {
        const word: u32 = @as(u32, rd) |
            ((imm20 & 0xFFFFF) << 5) |
            (@as(u32, op) << 25);
        try self.emitWord(word);
    }

    pub fn emitBranch16(self: *LoongArch64MachEncoder, op: u6, rj: u8, rd: u8, byte_offset: i32) !void {
        if (@rem(byte_offset, 4) != 0) return error.UnalignedLoongArchBranch;
        const word_off: i32 = @divExact(byte_offset, 4);
        if (word_off < -32768 or word_off > 32767) return error.LoongArchBranchOutOfRange;
        const uimm: u32 = @bitCast(word_off);
        const word: u32 = @as(u32, rd) |
            (@as(u32, rj) << 5) |
            ((uimm & 0xFFFF) << 10) |
            (@as(u32, op) << 26);
        try self.emitWord(word);
    }

    /// ll/sc pair: the offset is a signed word offset in the
    /// instruction (byte offset divided by 4, 14 bits).
    pub fn emitLlD(self: *LoongArch64MachEncoder, rd: u8, rj: u8, offset: i32) !void {
        try self.emitLlSc(0x22, rd, rj, offset);
    }

    pub fn emitScD(self: *LoongArch64MachEncoder, rd: u8, rj: u8, offset: i32) !void {
        try self.emitLlSc(0x23, rd, rj, offset);
    }

    pub fn emitLlW(self: *LoongArch64MachEncoder, rd: u8, rj: u8, offset: i32) !void {
        try self.emitLlSc(0x20, rd, rj, offset);
    }

    pub fn emitScW(self: *LoongArch64MachEncoder, rd: u8, rj: u8, offset: i32) !void {
        try self.emitLlSc(0x21, rd, rj, offset);
    }

    fn emitLlSc(self: *LoongArch64MachEncoder, op: u8, rd: u8, rj: u8, offset: i32) !void {
        if (@rem(offset, 4) != 0) return error.UnalignedLoongArchLlSc;
        const word_off: i32 = @divExact(offset, 4);
        if (word_off < -8192 or word_off > 8191) return error.LoongArchLlScOutOfRange;
        const uimm: u32 = @bitCast(word_off);
        try self.emitWord((@as(u32, op) << 24) |
            ((uimm & 0x3FFF) << 10) |
            (@as(u32, rj) << 5) |
            @as(u32, rd));
    }

    pub fn emitAddD(self: *LoongArch64MachEncoder, rd: u8, rj: u8, rk: u8) !void {
        try self.emit3R(0x00021, rd, rj, rk);
    }

    pub fn emitAddW(self: *LoongArch64MachEncoder, rd: u8, rj: u8, rk: u8) !void {
        try self.emit3R(0x00020, rd, rj, rk);
    }

    pub fn emitSubD(self: *LoongArch64MachEncoder, rd: u8, rj: u8, rk: u8) !void {
        try self.emit3R(0x00023, rd, rj, rk);
    }

    pub fn emitSubW(self: *LoongArch64MachEncoder, rd: u8, rj: u8, rk: u8) !void {
        try self.emit3R(0x00022, rd, rj, rk);
    }

    pub fn emitAddiD(self: *LoongArch64MachEncoder, rd: u8, rj: u8, imm12: i32) !void {
        try self.emit2RI12(0x00B, rd, rj, imm12);
    }

    pub fn emitAddiW(self: *LoongArch64MachEncoder, rd: u8, rj: u8, imm12: i32) !void {
        try self.emit2RI12(0x00A, rd, rj, imm12);
    }

    pub fn emitOri(self: *LoongArch64MachEncoder, rd: u8, rj: u8, imm12: u32) !void {
        try self.emit2RI12(0x00E, rd, rj, @bitCast(imm12 & 0xFFF));
    }

    pub fn emitLu12iW(self: *LoongArch64MachEncoder, rd: u8, imm20: u32) !void {
        try self.emit1RI20(0x0A, rd, imm20);
    }

    pub fn emitLu32iD(self: *LoongArch64MachEncoder, rd: u8, imm20: u32) !void {
        try self.emit1RI20(0x0B, rd, imm20);
    }

    pub fn emitLu52iD(self: *LoongArch64MachEncoder, rd: u8, rj: u8, imm12: u32) !void {
        try self.emit2RI12(0x00C, rd, rj, @bitCast(imm12 & 0xFFF));
    }

    pub fn emitLdD(self: *LoongArch64MachEncoder, rd: u8, rj: u8, offset: i32) !void {
        try self.emit2RI12(0x0A3, rd, rj, offset);
    }

    pub fn emitLdW(self: *LoongArch64MachEncoder, rd: u8, rj: u8, offset: i32) !void {
        try self.emit2RI12(0x0A2, rd, rj, offset);
    }

    pub fn emitStD(self: *LoongArch64MachEncoder, rs: u8, rj: u8, offset: i32) !void {
        try self.emit2RI12(0x0A7, rs, rj, offset);
    }

    pub fn emitStW(self: *LoongArch64MachEncoder, rs: u8, rj: u8, offset: i32) !void {
        try self.emit2RI12(0x0A6, rs, rj, offset);
    }

    pub fn emitFldD(self: *LoongArch64MachEncoder, fd: u8, rj: u8, offset: i32) !void {
        try self.emit2RI12(0x0AE, fd, rj, offset);
    }

    pub fn emitFstD(self: *LoongArch64MachEncoder, fs: u8, rj: u8, offset: i32) !void {
        try self.emit2RI12(0x0AF, fs, rj, offset);
    }

    pub fn emitJirl(self: *LoongArch64MachEncoder, rd: u8, rj: u8, byte_offset: i32) !void {
        if (@rem(byte_offset, 4) != 0) return error.UnalignedLoongArchBranch;
        const word_off: i32 = @divExact(byte_offset, 4);
        if (word_off < -32768 or word_off > 32767) return error.LoongArchBranchOutOfRange;
        const uimm: u32 = @bitCast(word_off);
        const word: u32 = @as(u32, rd) |
            (@as(u32, rj) << 5) |
            ((uimm & 0xFFFF) << 10) |
            (@as(u32, 0x13) << 26);
        try self.emitWord(word);
    }

    pub fn emitBgeu(self: *LoongArch64MachEncoder, rj: u8, rd: u8, byte_offset: i32) !void {
        try self.emitBranch16(0x1B, rj, rd, byte_offset);
    }

    /// Rewrites the imm16 field of a conditional branch already
    /// emitted at byte position `pos`, preserving opcode and
    /// registers. Used by the prologue to close the stack-limit
    /// check once the trap path length is known.
    pub fn patchBranch16At(self: *LoongArch64MachEncoder, pos: usize, byte_offset: i32) !void {
        if (@rem(byte_offset, 4) != 0) return error.UnalignedLoongArchBranch;
        const word_off: i32 = @divExact(byte_offset, 4);
        if (word_off < -32768 or word_off > 32767) return error.LoongArchBranchOutOfRange;
        const uimm: u32 = @bitCast(word_off);
        var word = std.mem.readInt(u32, self.code.items[pos..][0..4], .little);
        word = (word & ~@as(u32, 0x03FFFC00)) | ((uimm & 0xFFFF) << 10);
        std.mem.writeInt(u32, self.code.items[pos..][0..4], word, .little);
    }

    /// Rewrites the imm26 field of a `b`/`bl` word already emitted
    /// at byte position `pos` with the given byte offset,
    /// preserving the opcode bits.
    pub fn patchBAt(self: *LoongArch64MachEncoder, pos: usize, byte_offset: i64) !void {
        if (@rem(byte_offset, 4) != 0) return error.UnalignedLoongArchBranch;
        const word_off: i64 = @divExact(byte_offset, 4);
        if (word_off < -(1 << 25) or word_off >= (1 << 25)) return error.LoongArchBranchOutOfRange;
        const uimm: u64 = @bitCast(word_off);
        var word = std.mem.readInt(u32, self.code.items[pos..][0..4], .little);
        word = (word & 0xFC000000) |
            ((@as(u32, @truncate(uimm)) & 0xFFFF) << 10) |
            ((@as(u32, @truncate(uimm >> 16)) & 0x3FF));
        std.mem.writeInt(u32, self.code.items[pos..][0..4], word, .little);
    }

    pub fn emitRet(self: *LoongArch64MachEncoder) !void {
        try self.emitJirl(LA_ZERO, LA_RA, 0);
    }

    /// slli.d rd, rj, imm6 (op 0x41 at bit 16, count at bit 10).
    pub fn emitSlliD(self: *LoongArch64MachEncoder, rd: u8, rj: u8, imm6: u8) !void {
        const word: u32 = @as(u32, rd) |
            (@as(u32, rj) << 5) |
            (@as(u32, imm6 & 0x3F) << 10) |
            (@as(u32, 0x41) << 16);
        try self.emitWord(word);
    }

    /// srli.d rd, rj, imm6 (op 0x45 at bit 16, count at bit 10).
    pub fn emitSraiD(self: *LoongArch64MachEncoder, rd: u8, rj: u8, imm6: u8) !void {
        const word: u32 = @as(u32, rd) |
            (@as(u32, rj) << 5) |
            (@as(u32, imm6 & 0x3F) << 10) |
            (@as(u32, 0x49) << 16);
        try self.emitWord(word);
    }

    pub fn emitSrliD(self: *LoongArch64MachEncoder, rd: u8, rj: u8, imm6: u8) !void {
        const word: u32 = @as(u32, rd) |
            (@as(u32, rj) << 5) |
            (@as(u32, imm6 & 0x3F) << 10) |
            (@as(u32, 0x45) << 16);
        try self.emitWord(word);
    }

    /// Calls a host function whose address is known at encode
    /// time: the address is materialized in LA_SCRATCH and called
    /// with jirl ra. LA_SCRATCH holds no live value at any call
    /// site by the backend's register convention.
    pub fn emitCallFn(self: *LoongArch64MachEncoder, addr: usize) !void {
        try self.emitLoadImm(LA_SCRATCH, @bitCast(@as(i64, @intCast(addr))));
        try self.emitJirl(LA_RA, LA_SCRATCH, 0);
    }

    /// Transfers control to a host function and never returns
    /// (the trap handlers): same shape as emitCallFn with the
    /// link register discarded.
    pub fn emitJumpFn(self: *LoongArch64MachEncoder, addr: usize) !void {
        try self.emitLoadImm(LA_SCRATCH, @bitCast(@as(i64, @intCast(addr))));
        try self.emitJirl(LA_ZERO, LA_SCRATCH, 0);
    }

    /// Emits the coverage entry increment for one basic block: an
    /// amadd.d of +1 on the block's heap counter, the LoongArch
    /// form of the atomic add the other backends emit. The
    /// address is materialized in LA_SCRATCH2, the +1 in
    /// LA_SCRATCH and the discarded old value lands in LA_RA,
    /// which is dead at every block entry.
    pub fn emitCoverageBlockEntry(self: *LoongArch64MachEncoder, bb_idx: u32) !void {
        const gen = self.coverage_generator orelse return;
        const counter = gen.counterFor(self.func_idx, bb_idx) orelse return;
        const addr: i64 = @intCast(@intFromPtr(&counter.hits));
        try self.emitLoadImm(LA_SCRATCH2, addr);
        try self.emitAddiD(LA_SCRATCH, LA_ZERO, 1);
        // Increment through an ll.d/sc.d retry loop: the AMO
        // forms fault under the user-mode emulator this code is
        // proven on, while ll/sc executes there and on hardware.
        const loop_pos = self.code.items.len;
        try self.emitLlD(LA_RA, LA_SCRATCH2, 0);
        try self.emitAddD(LA_RA, LA_RA, LA_SCRATCH);
        try self.emitScD(LA_RA, LA_SCRATCH2, 0);
        try self.emitBranch16(0x16, LA_RA, LA_ZERO, @intCast(@as(i64, @intCast(loop_pos)) - @as(i64, @intCast(self.code.items.len)))); // beq flag, zero, retry
    }

    /// Materializes any 64-bit immediate in rd. The sequence is
    /// the canonical LA64 one: lu12i.w covers bits [31:12] and
    /// sign-extends bit 31, ori fills bits [11:0], and lu32i.d /
    /// lu52i.d repair the upper bits only when they differ from
    /// that sign extension.
    pub fn emitLoadImm(self: *LoongArch64MachEncoder, rd: u8, value: i64) !void {
        if (value >= -2048 and value <= 2047) {
            try self.emitAddiD(rd, LA_ZERO, @intCast(value));
            return;
        }
        const u: u64 = @bitCast(value);
        try self.emitLu12iW(rd, @truncate(u >> 12));
        try self.emitOri(rd, rd, @truncate(u));
        const sign_hi: u64 = if (u & 0x8000_0000 != 0) 0xFFFF_FFFF_0000_0000 else 0;
        if ((u & 0xFFFF_FFFF_0000_0000) == sign_hi) return;
        try self.emitLu32iD(rd, @truncate(u >> 32));
        const sign_top: u64 = if (u & 0x0008_0000_0000_0000 != 0) 0xFFF0_0000_0000_0000 else 0;
        if ((u & 0xFFF0_0000_0000_0000) == sign_top) return;
        try self.emitLu52iD(rd, rd, @truncate(u >> 52));
    }

    /// Loads `size` bytes (4 = ld.w, sign-extended; 8 = ld.d) from
    /// base + offset into rd. Out-of-range offsets are materialized
    /// in scratch first; scratch may equal rd, because the address
    /// is fully consumed by the load itself.
    pub fn emitLoadSignedOffset(self: *LoongArch64MachEncoder, rd: u8, base: u8, offset: i64, scratch: u8, size: u8) !void {
        if (offset >= -2048 and offset <= 2047) {
            if (size == 8) {
                try self.emitLdD(rd, base, @intCast(offset));
            } else {
                try self.emitLdW(rd, base, @intCast(offset));
            }
            return;
        }
        try self.emitLoadImm(scratch, offset);
        try self.emitAddD(scratch, base, scratch);
        if (size == 8) {
            try self.emitLdD(rd, scratch, 0);
        } else {
            try self.emitLdW(rd, scratch, 0);
        }
    }

    /// Stores the low `size` bytes (4 = st.w; 8 = st.d) of rs at
    /// base + offset. Out-of-range offsets are materialized in
    /// scratch, which must differ from rs: the offset sequence
    /// would destroy the stored value otherwise.
    pub fn emitStoreSignedOffset(self: *LoongArch64MachEncoder, rs: u8, base: u8, offset: i64, scratch: u8, size: u8) !void {
        if (offset >= -2048 and offset <= 2047) {
            if (size == 8) {
                try self.emitStD(rs, base, @intCast(offset));
            } else {
                try self.emitStW(rs, base, @intCast(offset));
            }
            return;
        }
        try self.emitLoadImm(scratch, offset);
        try self.emitAddD(scratch, base, scratch);
        if (size == 8) {
            try self.emitStD(rs, scratch, 0);
        } else {
            try self.emitStW(rs, scratch, 0);
        }
    }

    /// Doubleword floating-point load with the same offset handling
    /// as emitLoadSignedOffset; fd is the raw FPR number (0-31).
    pub fn emitFLoadSignedOffset(self: *LoongArch64MachEncoder, fd: u8, base: u8, offset: i64, scratch: u8) !void {
        if (offset >= -2048 and offset <= 2047) {
            try self.emitFldD(fd, base, @intCast(offset));
            return;
        }
        try self.emitLoadImm(scratch, offset);
        try self.emitAddD(scratch, base, scratch);
        try self.emitFldD(fd, scratch, 0);
    }

    /// Doubleword floating-point store; scratch must differ from
    /// the base register for the same reason as in
    /// emitStoreSignedOffset (the stored register here is an FPR,
    /// so a GPR scratch never aliases it).
    pub fn emitFStoreSignedOffset(self: *LoongArch64MachEncoder, fs: u8, base: u8, offset: i64, scratch: u8) !void {
        if (offset >= -2048 and offset <= 2047) {
            try self.emitFstD(fs, base, @intCast(offset));
            return;
        }
        try self.emitLoadImm(scratch, offset);
        try self.emitAddD(scratch, base, scratch);
        try self.emitFstD(fs, scratch, 0);
    }

    pub fn encode(self: *LoongArch64MachEncoder, instr: MachInstr) !void {
        switch (instr.kind) {
            .label => {
                try self.label_offsets.put(instr.jump_target, self.code.items.len);
                if (self.coverage_generator != null and instr.jump_target < 100000) {
                    try self.emitCoverageBlockEntry(instr.jump_target);
                }
                return;
            },
            .epoch_check => {
                // Epoch interruption touch, as on the other
                // backends, with the GC stop-the-world poll
                // riding on it (see emit_calls.emitGcPollLoongArch64).
                if (traps.getOrInitHardwareSafepointPage()) |page| {
                    try self.emitLoadImm(LA_SCRATCH, @bitCast(@intFromPtr(page)));
                    try self.emitLdW(LA_ZERO, LA_SCRATCH, 0);
                }
                try @import("emit_calls.zig").emitGcPollLoongArch64(self);
                return;
            },
            else => {},
        }
        if (try @import("emit_core.zig").encodeLoongArch64Core(self, instr)) return;
        if (try @import("emit_fp.zig").encodeLoongArch64Fp(self, instr)) return;
        if (try @import("emit_ops.zig").encodeLoongArch64Ops(self, instr)) return;
        if (try @import("emit_simd.zig").encodeLoongArch64Simd(self, instr)) return;
        if (try @import("emit_calls.zig").encodeLoongArch64Calls(self, instr)) return;
        return error.UnsupportedLoongArchInstruction;
    }

    pub fn resolveJumps(self: *LoongArch64MachEncoder) !void {
        for (self.jump_patches.items) |patch| {
            const target = self.label_offsets.get(patch.target_label) orelse
                return error.UnresolvedLoongArchLabel;
            const byte_offset: i64 = @as(i64, @intCast(target)) - @as(i64, @intCast(patch.patch_pos));
            if (@rem(byte_offset, 4) != 0) return error.UnalignedLoongArchBranch;
            const word_off: i64 = @divExact(byte_offset, 4);
            if (word_off < -(1 << 25) or word_off >= (1 << 25)) return error.LoongArchBranchOutOfRange;
            const uimm: u64 = @bitCast(word_off);
            const word: u32 = (@as(u32, 0x14) << 26) |
                ((@as(u32, @truncate(uimm)) & 0xFFFF) << 10) |
                (@as(u32, @truncate(uimm >> 16)) & 0x3FF);
            std.mem.writeInt(u32, self.code.items[patch.patch_pos..][0..4], word, .little);
        }
    }
};
