const std = @import("std");
const jit = @import("../../jit_impl.zig");
const registers = @import("registers.zig");
const emit_simd = @import("emit_simd.zig");
const emit_simd_shuffle = @import("emit_simd_shuffle.zig");
const emit_simd_dot = @import("emit_simd_dot.zig");
const emit_control = @import("emit_control.zig");
const emit_gc_eh = @import("emit_gc_eh.zig");
const gc_sp = @import("../gc_statepoints.zig");

const ArrayList = jit.ArrayList;
const ControlFlowGraph = jit.ControlFlowGraph;
const MachInstr = jit.MachInstr;
const CallPatch = jit.CallPatch;
const DeoptMetadata = jit.DeoptMetadata;

/// Returns the number of leading legacy prefix bytes in an opcode
/// slice (LOCK/REP, segment override, operand size, address size).
/// Legacy prefixes must be emitted before REX/REX2: a prefix byte
/// encoded after REX is decoded as the opcode itself.
fn legacyPrefixLen(op: []const u8) usize {
    var n: usize = 0;
    while (n < op.len) : (n += 1) {
        switch (op[n]) {
            0xF0, 0xF2, 0xF3, 0x2E, 0x36, 0x3E, 0x26, 0x64, 0x65, 0x66, 0x67 => {},
            else => break,
        }
    }
    return n;
}

/// Native x86_64 instruction encoder with full support for
/// REX prefixes, ModR/M, SIB, and immediate displacements.
pub const X64Encoder = struct {
    allocator: std.mem.Allocator,
    code: ArrayList(u8),
    label_offsets: std.AutoHashMap(u32, usize),
    jump_patches: ArrayList(JumpPatch),
    call_patches: ArrayList(CallPatch),
    reg_map: []const u8 = &.{},
    deopt_metadata: ArrayList(DeoptMetadata),
    callee_saved_count: u32 = 0,
    /// Number of allocator spill slots the prologue must reserve
    /// below the locals (zero for functions without spills, whose
    /// prologue bytes are unchanged).
    num_spill_slots: u32 = 0,
    used_callee_saved: []const u8 = &.{},
    ctx_stack_offset: i32 = 16,
    func_idx: u32 = 0,
    cfg: ?*const ControlFlowGraph = null,
    is_leaf_no_frame: bool = false,
    /// True when the no-frame leaf prologue reserved stack bytes
    /// below the entry rsp (see emitPrologueX64): the context home
    /// then sits at the top of the reserved area instead of at
    /// [rsp - 8], so push/pop traffic in the body cannot reach it.
    leaf_ctx_reserved: bool = false,
    enable_mpk: bool = false,
    mpk_pkru_value: u32 = 0,
    pgo_profiler: ?*@import("../pgo_profiler.zig").PgoProfiler = null,
    pgo_pc_only: bool = false,
    coverage_generator: ?*@import("../coverage.zig").JitCodeCoverageGenerator = null,
    /// GC statepoint sites emitted while encoding this function, and
    /// how many root locations they share (zero disables emission).
    gc_statepoints: ArrayList(gc_sp.GcStatepointSite),
    gc_root_count: u32 = 0,
    /// Per-site root locations of the instruction currently being
    /// encoded (GC Phase 3.2), refreshed from MachInstr.gc_roots
    /// at the top of encode(). Empty on the baseline tier and away
    /// from safepoints.
    current_gc_roots: []const gc_sp.GcRootLocation = &.{},
    /// True on the optimized tiers: allocation sites capture the
    /// allocatable register file into the JitContext before the
    /// helper call, so per-site register locations can be read
    /// back by the frame publication.
    gc_capture_regs: bool = false,

    pub fn contextBaseReg(self: *const X64Encoder) u8 {
        return if (self.is_leaf_no_frame) @backingInt(jit.X64Reg.rsp) else @backingInt(jit.X64Reg.rbp);
    }

    pub fn contextOffset(self: *const X64Encoder) i32 {
        if (self.is_leaf_no_frame) {
            if (@import("builtin").os.tag == .windows) return 8;
            // With the prologue reserve the home keeps its absolute
            // address (entry rsp - 8): rsp was lowered by 48, so the
            // offset from the running rsp is -8 + 48.
            return if (self.leaf_ctx_reserved) 40 else -8;
        }
        return self.ctx_stack_offset;
    }

    pub const JumpPatch = struct {
        patch_pos: usize,
        target_label: u32,
    };

    pub fn init(allocator: std.mem.Allocator) X64Encoder {
        return .{
            .allocator = allocator,
            .code = ArrayList(u8).init(allocator),
            .label_offsets = std.AutoHashMap(u32, usize).init(allocator),
            .jump_patches = ArrayList(JumpPatch).init(allocator),
            .call_patches = ArrayList(CallPatch).init(allocator),
            .reg_map = &.{},
            .deopt_metadata = ArrayList(DeoptMetadata).init(allocator),
            .gc_statepoints = ArrayList(gc_sp.GcStatepointSite).init(allocator),
        };
    }

    pub fn deinit(self: *X64Encoder) void {
        self.code.deinit();
        self.label_offsets.deinit();
        self.jump_patches.deinit();
        self.call_patches.deinit();
        for (self.deopt_metadata.items) |*meta| {
            meta.deinit();
        }
        self.deopt_metadata.deinit();
        self.gc_statepoints.deinit();
    }

    pub fn emit(self: *X64Encoder, byte: u8) !void {
        try self.code.append(byte);
    }

    pub fn emitSlice(self: *X64Encoder, bytes: []const u8) !void {
        try self.code.appendSlice(bytes);
    }

    pub fn emitImm32(self: *X64Encoder, val: i32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(i32, &buf, val, .little);
        try self.emitSlice(&buf);
    }

    pub fn emitImm64(self: *X64Encoder, val: i64) !void {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(i64, &buf, val, .little);
        try self.emitSlice(&buf);
    }

    pub fn emitRex2(self: *X64Encoder, m0: bool, w: bool, r: u5, x: u5, b: u5) !void {
        const payload: u8 = (if (m0) @as(u8, 0x80) else 0) |
            (@as(u8, (r >> 4) & 1) << 6) |
            (@as(u8, (x >> 4) & 1) << 5) |
            (@as(u8, (b >> 4) & 1) << 4) |
            (if (w) @as(u8, 0x08) else 0) |
            (@as(u8, (r >> 3) & 1) << 2) |
            (@as(u8, (x >> 3) & 1) << 1) |
            @as(u8, (b >> 3) & 1);
        try self.emitSlice(&[_]u8{ 0xD5, payload });
    }

    pub fn emitRex(self: *X64Encoder, w: bool, r: u8, x: u8, b: u8) !void {
        if ((r | x | b) >= 16) {
            try self.emitRex2(false, w, @intCast(r & 31), @intCast(x & 31), @intCast(b & 31));
            return;
        }
        var rex: u8 = 0x40;
        if (w) rex |= 0x08;
        if (r >= 8) rex |= 0x04;
        if (x >= 8) rex |= 0x02;
        if (b >= 8) rex |= 0x01;
        if (rex != 0x40 or w) {
            try self.emit(rex);
        }
    }

    /// Emits legacy `REX + 0x0F + opcode2`, or Intel APX `REX2(M0=1) + opcode2` when targeting R16..R31.
    pub fn emitMap1Prefix(self: *X64Encoder, w: bool, reg: u8, rm: u8, force_rex: bool, opcode2: u8) !void {
        if ((reg | rm) >= 16) {
            try self.emitRex2(true, w, @intCast(reg & 31), 0, @intCast(rm & 31));
            try self.emit(opcode2);
        } else {
            if (force_rex) {
                try self.emitRexForce(w, reg, 0, rm);
            } else {
                try self.emitRex(w, reg, 0, rm);
            }
            try self.emitSlice(&[_]u8{ 0x0F, opcode2 });
        }
    }

    pub fn emitEvex(self: *X64Encoder, mm: u2, w: bool, vreg: u5, zmm512: bool, zeroing: bool, p_prefix: u2) !void {
        try self.emitEvexFull(mm, w, 0, 0, 0, vreg, if (zmm512) 2 else 0, zeroing, false, p_prefix, 0);
    }

    /// Emits a full 4-byte EVEX prefix supporting all 32 vector registers (XMM/YMM/ZMM 0..31).
    pub fn emitEvexFull(
        self: *X64Encoder,
        mm: u2,
        w: bool,
        reg: u5,
        index: u5,
        rm: u5,
        vreg: u5,
        vec_len: u2,
        zeroing: bool,
        broadcast: bool,
        p_prefix: u2,
        aaa: u3,
    ) !void {
        try self.emit(0x62);
        const r_inv: u8 = if ((reg & 8) != 0) 0 else 0x80;
        const x_inv: u8 = if ((index & 8) != 0) 0 else 0x40;
        const b_inv: u8 = if ((rm & 8) != 0) 0 else 0x20;
        const rp_inv: u8 = if ((reg & 16) != 0) 0 else 0x10;
        const p0: u8 = r_inv | x_inv | b_inv | rp_inv | (@as(u8, mm) & 0x03);
        const v_inv: u8 = (~@as(u8, vreg)) & 0x0F;
        const p1: u8 = (if (w) @as(u8, 0x80) else 0) | (v_inv << 3) | 0x04 | (@as(u8, p_prefix) & 0x03);
        const vp_inv: u8 = if ((vreg & 16) != 0) 0 else 0x08;
        const p2: u8 = (if (zeroing) @as(u8, 0x80) else 0) |
            (@as(u8, vec_len) << 5) |
            (if (broadcast) @as(u8, 0x10) else 0) |
            vp_inv |
            (@as(u8, aaa) & 0x07);
        try self.emitSlice(&[_]u8{ p0, p1, p2 });
    }

    /// Emits an EVEX register-register instruction where `rm[4]` maps to `~EVEX.X` per Intel SDM.
    pub fn emitEvexRegReg(self: *X64Encoder, mm: u2, w: bool, reg: u5, vreg: u5, rm: u5, vec_len: u2, p_prefix: u2, opcode: u8) !void {
        const index_hi: u5 = if ((rm & 16) != 0) 8 else 0;
        try self.emitEvexFull(mm, w, reg, index_hi, rm, vreg, vec_len, false, false, p_prefix, 0);
        try self.emit(opcode);
        try self.emitModRM(3, @intCast(reg & 7), @intCast(rm & 7));
    }

    pub fn emitEvexVpopcntd(self: *X64Encoder, dst: u5, src: u5, vec_len: u2) !void {
        try self.emitEvexRegReg(2, false, dst, 0, src, vec_len, 1, 0x55);
    }

    pub fn emitEvexVpopcntq(self: *X64Encoder, dst: u5, src: u5, vec_len: u2) !void {
        try self.emitEvexRegReg(2, true, dst, 0, src, vec_len, 1, 0x55);
    }

    pub fn emitEvexVpternlogd(self: *X64Encoder, dst: u5, src1: u5, src2: u5, imm8: u8, vec_len: u2) !void {
        try self.emitEvexRegReg(3, false, dst, src1, src2, vec_len, 1, 0x25);
        try self.emit(imm8);
    }

    pub fn emitEvexVpmaddwd(self: *X64Encoder, dst: u5, src1: u5, src2: u5, vec_len: u2) !void {
        try self.emitEvexRegReg(1, false, dst, src1, src2, vec_len, 1, 0xF5);
    }

    pub fn emitEvexVpdpbusd(self: *X64Encoder, dst: u5, src1: u5, src2: u5, vec_len: u2) !void {
        try self.emitEvexRegReg(2, false, dst, src1, src2, vec_len, 1, 0x50);
    }

    /// Intel AVX10 Signed*Unsigned INT8 Dot Product: `VPDPBSUD zmm/ymm/xmm dst, src1, src2`.
    pub fn emitAvx10Vpdpbsud(self: *X64Encoder, dst: u5, src1: u5, src2: u5, vec_len: u2) !void {
        try self.emitEvexRegReg(2, false, dst, src1, src2, vec_len, 2, 0x50);
    }

    /// Intel AVX10.2 `VMINMAXPS dst, src1, src2, imm8` (`map3`, `pp=1`, `W=0`, opcode `0x52`).
    pub fn emitAvx10Vminmaxps(self: *X64Encoder, dst: u5, src1: u5, src2: u5, imm8: u8, vec_len: u2) !void {
        try self.emitEvexRegReg(3, false, dst, src1, src2, vec_len, 1, 0x52);
        try self.emit(imm8);
    }

    /// Intel APX Extended EVEX (Map 4) supporting R16..R31, 3-operand NDD (`nd=true`), and No-Flags (`nf=true`).
    pub fn emitEvexApxNdd(
        self: *X64Encoder,
        w: bool,
        reg: u5,
        ndd_dst: u5,
        rm: u5,
        nd: bool,
        nf: bool,
        p_prefix: u2,
        opcode: u8,
    ) !void {
        const r3_inv: u8 = if ((reg & 8) != 0) 0 else 0x80;
        const x3_inv: u8 = 0x40;
        const b3_inv: u8 = if ((rm & 8) != 0) 0 else 0x20;
        const r4_inv: u8 = if ((reg & 16) != 0) 0 else 0x10;
        const b4_raw: u8 = if ((rm & 16) != 0) 0x08 else 0;
        const p0: u8 = r3_inv | x3_inv | b3_inv | r4_inv | b4_raw | 0x04;
        const v3_inv: u8 = (~@as(u8, ndd_dst)) & 0x0F;
        const p1: u8 = (if (w) @as(u8, 0x80) else 0) | (v3_inv << 3) | 0x04 | (@as(u8, p_prefix) & 0x03);
        const v4_inv: u8 = if ((ndd_dst & 16) != 0) 0 else 0x08;
        const p2: u8 = (if (nd) @as(u8, 0x10) else 0) | v4_inv | (if (nf) @as(u8, 0x04) else 0);
        try self.emitSlice(&[_]u8{ 0x62, p0, p1, p2, opcode });
        try self.emitModRM(3, @intCast(reg & 7), @intCast(rm & 7));
    }

    pub fn emitApxAddNdd(self: *X64Encoder, dst: u5, src1: u5, src2: u5, is64: bool, nf: bool) !void {
        try self.emitEvexApxNdd(is64, src2, dst, src1, true, nf, 0, 0x01);
    }

    pub fn emitApxSubNdd(self: *X64Encoder, dst: u5, src1: u5, src2: u5, is64: bool, nf: bool) !void {
        try self.emitEvexApxNdd(is64, src2, dst, src1, true, nf, 0, 0x29);
    }

    pub fn emitApxAndNdd(self: *X64Encoder, dst: u5, src1: u5, src2: u5, is64: bool, nf: bool) !void {
        try self.emitEvexApxNdd(is64, src2, dst, src1, true, nf, 0, 0x21);
    }

    pub fn emitApxOrNdd(self: *X64Encoder, dst: u5, src1: u5, src2: u5, is64: bool, nf: bool) !void {
        try self.emitEvexApxNdd(is64, src2, dst, src1, true, nf, 0, 0x09);
    }

    pub fn emitApxXorNdd(self: *X64Encoder, dst: u5, src1: u5, src2: u5, is64: bool, nf: bool) !void {
        try self.emitEvexApxNdd(is64, src2, dst, src1, true, nf, 0, 0x31);
    }

    pub fn emitApxImulNdd(self: *X64Encoder, dst: u5, src1: u5, src2: u5, is64: bool, nf: bool) !void {
        try self.emitEvexApxNdd(is64, src1, dst, src2, true, nf, 0, 0xAF);
    }

    pub fn emitRexForce(self: *X64Encoder, w: bool, r: u8, x: u8, b: u8) !void {
        if ((r | x | b) >= 16) {
            try self.emitRex2(false, w, @intCast(r & 31), @intCast(x & 31), @intCast(b & 31));
            return;
        }
        var rex: u8 = 0x40;
        if (w) rex |= 0x08;
        if (r >= 8) rex |= 0x04;
        if (x >= 8) rex |= 0x02;
        if (b >= 8) rex |= 0x01;
        try self.emit(rex);
    }

    pub fn emitModRM(self: *X64Encoder, mod_val: u2, reg: u3, rm: u3) !void {
        try self.emit(@as(u8, @intCast(@as(u8, mod_val) << 6)) | @as(u8, @intCast(@as(u8, reg) << 3)) | @as(u8, rm));
    }

    pub fn emitMemOp(self: *X64Encoder, op: []const u8, reg: u8, base: u8, disp: i32, w: bool) !void {
        try self.emitMemOpEx(op, reg, base, disp, w, false);
    }

    pub fn emitMemOpEx(self: *X64Encoder, op: []const u8, reg: u8, base: u8, disp: i32, w: bool, force_rex: bool) !void {
        if ((reg | base) >= 16 and op.len >= 2 and op[0] == 0x0F) {
            try self.emitRex2(true, w, @intCast(reg & 31), 0, @intCast(base & 31));
            try self.emitSlice(op[1..]);
        } else {
            const nprefix = legacyPrefixLen(op);
            try self.emitSlice(op[0..nprefix]);
            if (force_rex) {
                try self.emitRexForce(w, reg, 0, base);
            } else {
                try self.emitRex(w, reg, 0, base);
            }
            try self.emitSlice(op[nprefix..]);
        }
        const reg3: u3 = @intCast(reg & 7);
        const base3: u3 = @intCast(base & 7);
        if (disp == 0 and base3 != 5) {
            try self.emitModRM(0, reg3, base3);
            if (base3 == 4) try self.emit(0x24);
        } else if (disp >= -128 and disp <= 127) {
            try self.emitModRM(1, reg3, base3);
            if (base3 == 4) try self.emit(0x24);
            try self.emit(@bitCast(@as(i8, @intCast(disp))));
        } else {
            try self.emitModRM(2, reg3, base3);
            if (base3 == 4) try self.emit(0x24);
            try self.emitImm32(disp);
        }
    }

    pub fn emitMemOpSib(self: *X64Encoder, op: []const u8, reg: u8, base: u8, index: u8, scale: u2, disp: i32, w: bool) !void {
        try self.emitMemOpSibEx(op, reg, base, index, scale, disp, w, false);
    }

    pub fn emitMemOpSibEx(self: *X64Encoder, op: []const u8, reg: u8, base: u8, index: u8, scale: u2, disp: i32, w: bool, force_rex: bool) !void {
        if (index == 4) return error.InvalidSibIndex;
        if ((reg | base | index) >= 16 and op.len >= 2 and op[0] == 0x0F) {
            try self.emitRex2(true, w, @intCast(reg & 31), @intCast(index & 31), @intCast(base & 31));
            try self.emitSlice(op[1..]);
        } else {
            const nprefix = legacyPrefixLen(op);
            try self.emitSlice(op[0..nprefix]);
            if ((reg | base | index) >= 16) {
                try self.emitRex2(false, w, @intCast(reg & 31), @intCast(index & 31), @intCast(base & 31));
            } else {
                const r_bit = @as(u8, if (reg >= 8) 4 else 0);
                const x_bit = @as(u8, if (index >= 8) 2 else 0);
                const b_bit = @as(u8, if (base >= 8) 1 else 0);
                const rex = 0x40 | (if (w) @as(u8, 8) else @as(u8, 0)) | r_bit | x_bit | b_bit;
                if (force_rex or w or reg >= 8 or index >= 8 or base >= 8) {
                    try self.emit(rex);
                }
            }

            try self.emitSlice(op[nprefix..]);
        }

        const reg3: u3 = @intCast(reg & 7);
        const base3: u3 = @intCast(base & 7);
        const index3: u3 = @intCast(index & 7);
        const sib = (@as(u8, scale) << 6) | (@as(u8, index3) << 3) | base3;

        if (disp == 0 and base3 != 5) {
            try self.emitModRM(0, reg3, 4);
            try self.emit(sib);
        } else if (disp >= -128 and disp <= 127) {
            try self.emitModRM(1, reg3, 4);
            try self.emit(sib);
            try self.emit(@bitCast(@as(i8, @intCast(disp))));
        } else {
            try self.emitModRM(2, reg3, 4);
            try self.emit(sib);
            try self.emitImm32(disp);
        }
    }

    pub fn emitMovImm(self: *X64Encoder, reg: u8, imm: i64, op_size: u8) !void {
        if (op_size == 32) {
            if (reg >= 16) {
                try self.emitRex2(false, false, 0, 0, @intCast(reg & 31));
            } else if (reg >= 8) {
                try self.emit(0x41);
            }
            try self.emit(0xB8 + @as(u8, reg & 7));
            try self.emitImm32(@bitCast(@as(u32, @truncate(@as(u64, @bitCast(imm))))));
        } else {
            try self.emitRex(true, 0, 0, reg);
            try self.emit(0xB8 + @as(u8, reg & 7));
            try self.emitImm64(imm);
        }
    }

    pub fn emitAluRegReg(self: *X64Encoder, opcode: u8, dst: u8, src: u8, op_size: u8) !void {
        try self.emitRex(op_size == 64, src, 0, dst);
        try self.emit(opcode);
        try self.emitModRM(3, @intCast(src & 7), @intCast(dst & 7));
    }

    pub fn emitMovRegReg(self: *X64Encoder, dst: u8, src: u8, op_size: u8) !void {
        if (dst == src and op_size != 32) return;
        try self.emitRex(op_size == 64, src, 0, dst);
        try self.emit(0x89);
        try self.emitModRM(3, @intCast(src & 7), @intCast(dst & 7));
    }

    pub fn emitMemory64DynamicMask(self: *X64Encoder, ptr_reg: u8, context_reg: u8) !void {
        const mem_size_offset = @offsetOf(jit.JitContext, "memory_size");
        try self.emitRex(true, ptr_reg, 0, context_reg);
        try self.emit(0x3B);
        try self.emitModRM(2, ptr_reg & 7, context_reg & 7);
        try self.emitImm32(@intCast(mem_size_offset));
    }

    pub fn emitWrpkru(self: *X64Encoder) !void {
        try self.emit(0x0F);
        try self.emit(0x01);
        try self.emit(0xEF);
    }

    pub fn emitRdpkru(self: *X64Encoder) !void {
        try self.emit(0x0F);
        try self.emit(0x01);
        try self.emit(0xEE);
    }

    pub fn encode(self: *X64Encoder, instr: MachInstr) !void {
        self.current_gc_roots = instr.gc_roots;
        if (try registers.encodeScalarOrMemory(self, instr)) return;
        if (try emit_simd_shuffle.encodeShuffleHelper(self, instr)) return;
        if (try emit_simd_dot.encodeRelaxedDotHelpers(self, instr)) return;
        if (try emit_simd.encodeSimdOrRuntimeHelper(self, instr)) return;
        if (try emit_gc_eh.encodeGcEhOrTailCall(self, instr)) return;
        if (try emit_control.encodeControlOrCall(self, instr)) return;
        return error.UnsupportedInstruction;
    }

    pub fn resolveJumps(self: *X64Encoder) !void {
        for (self.jump_patches.items) |patch| {
            const target_offset = self.label_offsets.get(patch.target_label) orelse {
                const end = self.code.items.len;
                const next_pc = patch.patch_pos + 4;
                const rel = @as(i32, @intCast(@as(i64, @intCast(end)) - @as(i64, @intCast(next_pc))));
                var buf: [4]u8 = undefined;
                std.mem.writeInt(i32, &buf, rel, .little);
                @memcpy(self.code.items[patch.patch_pos .. patch.patch_pos + 4], &buf);
                continue;
            };
            const next_pc = patch.patch_pos + 4;
            const rel = @as(i32, @intCast(@as(i64, @intCast(target_offset)) - @as(i64, @intCast(next_pc))));

            var buf: [4]u8 = undefined;
            std.mem.writeInt(i32, &buf, rel, .little);
            @memcpy(self.code.items[patch.patch_pos .. patch.patch_pos + 4], &buf);
        }

        var protected = ArrayList(usize).init(self.allocator);
        defer protected.deinit();
        var lbl_it = self.label_offsets.valueIterator();
        while (lbl_it.next()) |off_ptr| {
            try protected.append(off_ptr.*);
        }
        for (self.jump_patches.items) |jp| {
            var b: usize = 0;
            while (b < 4) : (b += 1) try protected.append(jp.patch_pos + b);
        }
        for (self.call_patches.items) |cp| {
            var b: usize = 0;
            while (b < 4) : (b += 1) try protected.append(cp.patch_pos + b);
        }
        var opt = @import("../peephole_superoptimizer.zig").PeepholeSuperoptimizer.init(self.allocator);
        defer opt.deinit();
        _ = opt.superoptimizeBufferProtected(self.code.items, 0, protected.items);
    }

    pub fn getCode(self: *X64Encoder) []const u8 {
        return self.code.items;
    }

    pub fn emitMitigatedCallIndirect(self: *X64Encoder, table_mask: u32, index_reg: u8, target_call_reg: u8) !void {
        try self.emitRex(false, 0, 0, index_reg);
        try self.emit(0x81);
        try self.emitModRM(3, 4, @intCast(index_reg & 7));
        try self.emitImm32(@bitCast(table_mask));
        try self.emitSlice(&[_]u8{ 0x0F, 0xAE, 0xE8 });
        try self.emitRex(false, 0, 0, target_call_reg);
        try self.emit(0xFF);
        try self.emitModRM(3, 2, @intCast(target_call_reg & 7));
    }
};
