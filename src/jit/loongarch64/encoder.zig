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
/// Encoder- and selector-private scratch register. The LoongArch
/// allocator bank covers every caller-saved register (r4-r20), so no
/// bank register is safe to clobber the way the riscv64 encoder
/// clobbers t5/t6. r21 is reserved by the LP64D ABI, is never
/// allocated, is not part of the frame convention, and no compiled
/// sequence lets a value live in it across two instructions, which
/// makes it the one sound scratch register for this backend.
pub const LA_SCRATCH: u8 = 21;
/// Second scratch, used only where LA_SCRATCH itself carries the
/// value being stored. r20 is inside the allocator bank, so callers
/// may pass it only at points where no virtual register is live yet
/// (frame setup) or where the stored value is known to sit in
/// LA_SCRATCH; the encode cases below pick between the two by the
/// value register, never by assumption.
pub const LA_SCRATCH2: u8 = 20;

/// Native LoongArch 64-bit (LA64, LP64D) Mach encoder: the third
/// backend on the shared Mach pipeline, next to the aarch64 and
/// riscv64 encoders. It encodes the founding subset selected by
/// selector/loongarch64.zig and refuses every other Mach kind by
/// name; widening the kind set is the job of the follow-up units
/// that widen the selector.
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
    /// compiles with coverage on. The coverage entry sequence is
    /// not emitted by this backend yet, so a compile that asks for
    /// it is refused by name at the first label instead of silently
    /// producing code that never counts.
    coverage_generator: ?*coverage.JitCodeCoverageGenerator = null,
    gc_statepoints: ArrayList(gc_sp.GcStatepointSite),
    gc_root_count: u32 = 0,
    /// Frame-pointer offset of the *JitContext slot, recorded by
    /// the prologue, mirroring the other backends.
    ctx_stack_offset: i32 = 0,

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

    fn emit3R(self: *LoongArch64MachEncoder, op: u17, rd: u8, rj: u8, rk: u8) !void {
        const word: u32 = @as(u32, rd) |
            (@as(u32, rj) << 5) |
            (@as(u32, rk) << 10) |
            (@as(u32, op) << 15);
        try self.emitWord(word);
    }

    fn emit2RI12(self: *LoongArch64MachEncoder, op: u10, rd: u8, rj: u8, imm12: i32) !void {
        const uimm: u32 = @bitCast(imm12);
        const word: u32 = @as(u32, rd) |
            (@as(u32, rj) << 5) |
            ((uimm & 0xFFF) << 10) |
            (@as(u32, op) << 22);
        try self.emitWord(word);
    }

    fn emit1RI20(self: *LoongArch64MachEncoder, op: u7, rd: u8, imm20: u32) !void {
        const word: u32 = @as(u32, rd) |
            ((imm20 & 0xFFFFF) << 5) |
            (@as(u32, op) << 25);
        try self.emitWord(word);
    }

    fn emitBranch16(self: *LoongArch64MachEncoder, op: u6, rj: u8, rd: u8, byte_offset: i32) !void {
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

    pub fn emitRet(self: *LoongArch64MachEncoder) !void {
        try self.emitJirl(LA_ZERO, LA_RA, 0);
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
                if (instr.jump_target < 100000 and self.coverage_generator != null) {
                    return error.UnsupportedLoongArchInstruction;
                }
                try self.label_offsets.put(instr.jump_target, self.code.items.len);
            },
            .epoch_check => {
                // Epoch interruption touch, as on the other
                // backends. The GC stop-the-world poll that rides
                // on this kind on riscv64 is not emitted yet: the
                // functions this unit compiles are straight-line
                // (the selector refuses every control-flow kind),
                // so no loop header exists that would need the
                // poll, and the poll sequence belongs to the unit
                // that wires the GC surface for this backend.
                if (traps.getOrInitHardwareSafepointPage()) |page| {
                    try self.emitLoadImm(LA_SCRATCH, @bitCast(@intFromPtr(page)));
                    try self.emitLdW(LA_ZERO, LA_SCRATCH, 0);
                }
            },
            .mov_imm, .mov_imm64 => try self.emitLoadImm(instr.rd, instr.imm),
            .mov_reg => {
                // The 32-bit form zero-extends on the other
                // backends; LoongArch has no single-instruction
                // zero-extension in the founding set, so the kind
                // is refused by name instead of approximated with
                // a sign-extending addi.w. The selector of this
                // unit only emits the 64-bit form.
                if (instr.op_size != 64) return error.UnsupportedLoongArchInstruction;
                try self.emitAddiD(instr.rd, instr.rn, 0);
            },
            .add_reg => {
                if (instr.op_size == 64) {
                    try self.emitAddD(instr.rd, instr.rn, instr.rm);
                } else {
                    try self.emitAddW(instr.rd, instr.rn, instr.rm);
                }
            },
            .sub_reg => {
                if (instr.op_size == 64) {
                    try self.emitSubD(instr.rd, instr.rn, instr.rm);
                } else {
                    try self.emitSubW(instr.rd, instr.rn, instr.rm);
                }
            },
            .load_mem => {
                // Founding subset: frame-relative accesses only
                // (base is the frame pointer), so the offset
                // scratch never aliases the base.
                if (instr.has_index) return error.UnsupportedLoongArchInstruction;
                try self.emitLoadSignedOffset(instr.rd, instr.rn, instr.mem_offset, LA_SCRATCH, instr.op_size);
            },
            .store_mem => {
                if (instr.has_index) return error.UnsupportedLoongArchInstruction;
                const scratch: u8 = if (instr.rd == LA_SCRATCH) LA_SCRATCH2 else LA_SCRATCH;
                try self.emitStoreSignedOffset(instr.rd, instr.rn, instr.mem_offset, scratch, instr.op_size);
            },
            .jmp => {
                try self.jump_patches.append(.{
                    .patch_pos = self.code.items.len,
                    .target_label = instr.jump_target,
                });
                try self.emitWord(0);
            },
            .ret => try self.emitRet(),
            .nop => try self.emitWord(0x03400000),
            .ud2 => try self.emitWord(0x002A0000),
            else => return error.UnsupportedLoongArchInstruction,
        }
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
