const std = @import("std");
const jit = @import("../../jit_impl.zig");
const gc_sp = @import("../gc_statepoints.zig");
const runtime_helpers = @import("../runtime_helpers.zig");
const MachInstr = jit.MachInstr;
const emit_call_ref_pic = @import("emit_call_ref_pic.zig");

fn emitMovReg64(encoder: anytype, rd: u5, rm: u5) !void {
    const word: u32 = 0xAA0003E0 | (@as(u32, rm) << 16) | @as(u32, rd);
    try encoder.emitWord(word);
}

fn emitLdpOffset(encoder: anytype, rt1: u5, rt2: u5, rn: u5, imm7: i7) !void {
    const offset: u32 = @as(u32, @bitCast(@as(i32, imm7))) & 0x7F;
    const word: u32 = (0b10_101_0_010_1 << 22) | (offset << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | @as(u32, rt1);
    try encoder.emitWord(word);
}

fn emitSaveX0To15(encoder: anytype) !void {
    try encoder.emitWord(0xD10203FF); // SUB SP, SP, #128
    var pair: u5 = 0;
    while (pair < 16) : (pair += 2) {
        try encoder.emitStpOffset(pair, pair + 1, 31, @intCast(pair));
    }
}

fn emitRestoreX0To15(encoder: anytype, dst_opt: ?u5) !void {
    try emitMovReg64(encoder, 16, 0);
    var pair: u5 = 0;
    while (pair < 16) : (pair += 2) {
        try emitLdpOffset(encoder, pair, pair + 1, 31, @intCast(pair));
    }
    try encoder.emitWord(0x910203FF); // ADD SP, SP, #128
    if (dst_opt) |rd| {
        try emitMovReg64(encoder, rd, 16);
    }
}

fn emitLoadSavedOrReg(encoder: anytype, dst: u5, raw: u8) !void {
    const r: u5 = @intCast(raw & 31);
    if (r < 16) {
        const idx: u32 = r;
        try encoder.emitWord(0xF94003E0 | (idx << 10) | @as(u32, dst)); // LDR Xdst, [SP, #r*8]
    } else {
        try emitMovReg64(encoder, dst, r);
    }
}

fn emitCallFnPtr(encoder: anytype, fn_addr: usize) !void {
    try encoder.emitMovImm(17, @bitCast(@as(u64, fn_addr)), true);
    try encoder.emitWord(0xD63F0220); // BLR X17
}

fn emitFramePopArm64(encoder: anytype) !void {
    try @import("../unwind.zig").emitArm64RestoreCalleeSaved(encoder);
    try encoder.emitWord(0x910003BF); // MOV SP, X29
    try encoder.emitWord(0xA8C17BFD); // LDP X29, X30, [SP], #16
}

fn emitInlineCardWriteBarrierArm64(encoder: anytype, ctx_off: i64) !void {
    const cbz_addr_pos = encoder.code.items.len;
    try encoder.emitWord(0xB4000000); // CBZ X0, skip

    try encoder.emitLoadSignedOffset(16, 29, ctx_off, true);
    try encoder.emitLoadSignedOffset(17, 16, @intCast(@offsetOf(jit.JitContext, "card_table_cards_ptr")), true);
    const cbz_ptr_pos = encoder.code.items.len;
    try encoder.emitWord(0xB4000011); // CBZ X17, skip

    try encoder.emitLoadSignedOffset(14, 16, @intCast(@offsetOf(jit.JitContext, "card_table_heap_base")), true);
    try encoder.emitCmpReg(0, 14, true);
    const blo_base_pos = encoder.code.items.len;
    try encoder.emitWord(0x54000003); // B.LO skip

    try encoder.emitSubReg(0, 0, 14, true);
    try encoder.emitWord(0xD349FC00); // LSR X0, X0, #9
    try encoder.emitLoadSignedOffset(14, 16, @intCast(@offsetOf(jit.JitContext, "card_table_cards_len")), true);
    try encoder.emitCmpReg(0, 14, true);
    const bhs_len_pos = encoder.code.items.len;
    try encoder.emitWord(0x54000002); // B.HS skip

    try encoder.emitMovz(14, 1, 0, false);
    try encoder.emitWord(0x38206A2E); // STRB W14, [X17, X0]

    const skip_pos = encoder.code.items.len;
    for ([_]usize{ cbz_addr_pos, cbz_ptr_pos, blo_base_pos, bhs_len_pos }) |pos| {
        const imm19: u32 = @intCast((skip_pos - pos) >> 2);
        const orig = std.mem.readInt(u32, encoder.code.items[pos..][0..4], .little);
        std.mem.writeInt(u32, encoder.code.items[pos..][0..4], (orig & 0xFF00001F) | ((imm19 & 0x7FFFF) << 5), .little);
    }
}

/// Patches a B.cond placeholder at `pos` to branch to `target`.
fn patchBCondToArm64(encoder: anytype, pos: usize, target: usize) void {
    const imm19: u32 = @intCast((target - pos) >> 2);
    const orig = std.mem.readInt(u32, encoder.code.items[pos..][0..4], .little);
    std.mem.writeInt(u32, encoder.code.items[pos..][0..4], (orig & 0xFF00001F) | ((imm19 & 0x7FFFF) << 5), .little);
}

/// Saves the scratch registers (X15, X16, X17) the GC publication
/// sequences below use, on a 32-byte stack block; the matching
/// restore is emitGcScratchRestoreArm64. As a pair the two are
/// stack-neutral and preserve every register they touch, so a
/// sequence can wrap any call site, whatever the site holds live
/// in those registers (GC Phase 3.3).
fn emitGcScratchSaveArm64(encoder: anytype) !void {
    try encoder.emitWord(0xD10083FF); // SUB SP, SP, #32
    try encoder.emitStpOffset(16, 17, 31, 0); // STP X16, X17, [SP]
    try encoder.emitWord(0xF9000BEF); // STR X15, [SP, #16]
}

fn emitGcScratchRestoreArm64(encoder: anytype) !void {
    try encoder.emitWord(0xF9400BEF); // LDR X15, [SP, #16]
    try emitLdpOffset(encoder, 16, 17, 31, 0); // LDP X16, X17, [SP]
    try encoder.emitWord(0x910083FF); // ADD SP, SP, #32
}

/// Emits the GC statepoint mailbox stores for an allocation helper
/// call site (GC Phase 3.3, mirroring the x86_64 baseline of GC
/// Phase 2): the JitContext receives this site's statepoint id and
/// the current frame pointer, so the helper can publish the live
/// frame to the collector. The context pointer is already in X0 at
/// this point of the helper call sequence and X16 is scratch; the
/// mailbox is written before X17 receives the helper's address.
/// True leaf functions (no frame) and functions with no heap-typed
/// local emit nothing.
fn emitStatepointMailboxArm64(encoder: anytype) !void {
    if (encoder.is_leaf_no_frame or encoder.gc_root_count == 0) return;
    const id = gc_sp.nextStatepointId();
    try encoder.gc_statepoints.append(.{ .id = id, .code_offset = @intCast(encoder.code.items.len), .roots = &.{} });
    try encoder.emitStoreSignedOffset(29, 0, @intCast(@offsetOf(jit.JitContext, "gc_frame_ptr")), true); // STR X29, [X0, #gc_frame_ptr]
    try encoder.emitMovImm(16, @intCast(id), true);
    try encoder.emitStoreSignedOffset(16, 0, @intCast(@offsetOf(jit.JitContext, "gc_statepoint_id")), true); // STR X16, [X0, #gc_statepoint_id]
}

/// Publishes the current frame on the JitContext frame stack before
/// a call, so a collection fired inside the callee walks this frame
/// as a suspended caller (GC Phase 3.3, mirroring the x86_64
/// publication stack of GC Phase 3.1). Returns the site id for the
/// matching emitCallSitePopArm64, or null when this function
/// publishes nothing (true leaf, or no heap-typed local). The
/// context-relative accesses materialize their addresses explicitly:
/// the encoder's generic offset helpers may use X15/X16/X17 as
/// their own scratch, which are exactly the registers live here.
pub fn emitCallSitePushArm64(encoder: anytype) !?u64 {
    if (encoder.is_leaf_no_frame or encoder.gc_root_count == 0) return null;
    const id = gc_sp.nextStatepointId();
    try encoder.gc_statepoints.append(.{ .id = id, .code_offset = @intCast(encoder.code.items.len), .roots = &.{} });
    const stack_off: i64 = @intCast(@offsetOf(jit.JitContext, "gc_frame_stack"));
    const depth_off: i64 = @intCast(@offsetOf(jit.JitContext, "gc_frame_depth"));
    const stack_cap: u32 = @intCast((@offsetOf(jit.JitContext, "gc_frame_depth") - @offsetOf(jit.JitContext, "gc_frame_stack")) / @sizeOf(gc_sp.GcFrameSlot));
    try emitGcScratchSaveArm64(encoder);
    try encoder.emitLoadSignedOffset(16, 29, encoder.ctx_stack_offset, true); // LDR X16, [X29, #ctx_stack_offset]
    // Load the current depth through an explicit address in X15.
    try encoder.emitMovImm(15, depth_off, true);
    try encoder.emitWord(0x8B0F020F); // ADD X15, X16, X15
    try encoder.emitLdrOffset(17, 15, 0, false); // LDR W17, [X15]
    try encoder.emitWord(0x7100001F | (@as(u32, stack_cap) << 10) | (17 << 5)); // CMP W17, #stack_cap
    const full_pos = encoder.code.items.len;
    try encoder.emitWord(0x54000002); // B.HS done (patched below)
    // Slot address: X15 = ctx + gc_frame_stack + depth * 16.
    try encoder.emitMovImm(15, stack_off, true);
    try encoder.emitWord(0x8B1001EF); // ADD X15, X15, X16
    try encoder.emitWord(0x8B1111EF); // ADD X15, X15, X17, LSL #4
    try encoder.emitStrOffset(29, 15, 8, true); // STR X29, [X15, #8] (frame pointer)
    try encoder.emitWord(0x11000631); // ADD W17, W17, #1
    try encoder.emitStrOffset(17, 31, 24, false); // STR W17, [SP, #24] (park the new depth)
    try encoder.emitMovImm(17, @intCast(id), true);
    try encoder.emitStrOffset(17, 15, 0, true); // STR X17, [X15] (statepoint id)
    try encoder.emitLdrOffset(17, 31, 24, false); // LDR W17, [SP, #24]
    try encoder.emitMovImm(15, depth_off, true);
    try encoder.emitWord(0x8B0F020F); // ADD X15, X16, X15
    try encoder.emitStrOffset(17, 15, 0, false); // STR W17, [X15] (depth)
    const done_pos = encoder.code.items.len;
    patchBCondToArm64(encoder, full_pos, done_pos);
    try emitGcScratchRestoreArm64(encoder);
    return id;
}

/// Removes the frame emitCallSitePushArm64 published for site `id`
/// after the call returns (GC Phase 3.3). The pop only fires when
/// the stack top is exactly this site's pair, mirroring the x86_64
/// baseline: a frame published by an inner call that trapped or
/// longjmp'd past its own pop is left for the next matching pop,
/// never popped by the wrong site. X0 (the call result) is never
/// touched.
pub fn emitCallSitePopArm64(encoder: anytype, id: u64) !void {
    const stack_off: i64 = @intCast(@offsetOf(jit.JitContext, "gc_frame_stack"));
    const depth_off: i64 = @intCast(@offsetOf(jit.JitContext, "gc_frame_depth"));
    try emitGcScratchSaveArm64(encoder);
    try encoder.emitLoadSignedOffset(16, 29, encoder.ctx_stack_offset, true); // LDR X16, [X29, #ctx_stack_offset]
    try encoder.emitMovImm(15, depth_off, true);
    try encoder.emitWord(0x8B0F020F); // ADD X15, X16, X15
    try encoder.emitLdrOffset(17, 15, 0, false); // LDR W17, [X15] (depth)
    try encoder.emitWord(0x7100023F); // CMP W17, #0
    const empty_pos = encoder.code.items.len;
    try encoder.emitWord(0x54000000); // B.EQ done (patched below)
    try encoder.emitWord(0x51000631); // SUB W17, W17, #1 (top index)
    // Slot address: X15 = ctx + gc_frame_stack + top * 16.
    try encoder.emitMovImm(15, stack_off, true);
    try encoder.emitWord(0x8B1001EF); // ADD X15, X15, X16
    try encoder.emitWord(0x8B1111EF); // ADD X15, X15, X17, LSL #4
    try encoder.emitLdrOffset(17, 15, 8, true); // LDR X17, [X15, #8] (published frame pointer)
    try encoder.emitCmpReg(17, 29, true); // CMP X17, X29
    const fp_pos = encoder.code.items.len;
    try encoder.emitWord(0x54000001); // B.NE done (patched below)
    try encoder.emitLdrOffset(17, 15, 0, true); // LDR X17, [X15] (published statepoint id)
    try encoder.emitMovImm(15, @intCast(id), true);
    try encoder.emitCmpReg(17, 15, true); // CMP X17, X15
    const id_pos = encoder.code.items.len;
    try encoder.emitWord(0x54000001); // B.NE done (patched below)
    // Top matches: depth -= 1, through an explicit address again.
    try encoder.emitMovImm(15, depth_off, true);
    try encoder.emitWord(0x8B0F020F); // ADD X15, X16, X15
    try encoder.emitLdrOffset(17, 15, 0, false); // LDR W17, [X15]
    try encoder.emitWord(0x51000631); // SUB W17, W17, #1
    try encoder.emitStrOffset(17, 15, 0, false); // STR W17, [X15]
    const done_pos = encoder.code.items.len;
    patchBCondToArm64(encoder, empty_pos, done_pos);
    patchBCondToArm64(encoder, fp_pos, done_pos);
    patchBCondToArm64(encoder, id_pos, done_pos);
    try emitGcScratchRestoreArm64(encoder);
}

/// Emits the GC safepoint poll (GC Phase 3.3). The selector places
/// an epoch_check at every function entry and loop header; this
/// check rides on it, as on x86_64 (GC Phase 3.2). The fast path
/// reads the heap's stop-the-world pause word through the context
/// in X16, the epoch check's own scratch register. When the word
/// is set, the argument registers are saved, jit_gc_safepoint_poll
/// is called with the context (it parks this thread until the
/// collection resumes the world) and the registers are restored.
/// True leaf functions have no context slot and emit nothing: they
/// make no call and no allocation, and return to a caller whose
/// own checks observe the pause.
pub fn emitGcPollCheckArm64(encoder: anytype) !void {
    if (encoder.is_leaf_no_frame) return;
    const JitContext = jit.JitContext;
    const StoreT = @typeInfo(@FieldType(JitContext, "store")).pointer.child;
    const HeapT = @FieldType(StoreT, "gc_heap");
    const StwT = @FieldType(HeapT, "stw_sync");
    const pause_off: i64 = @intCast(@offsetOf(StoreT, "gc_heap") + @offsetOf(HeapT, "stw_sync") + @offsetOf(StwT, "pause_word"));
    try encoder.emitLoadSignedOffset(16, 29, encoder.ctx_stack_offset, true); // LDR X16, [X29, #ctx_stack_offset]
    try encoder.emitLoadSignedOffset(16, 16, @intCast(@offsetOf(JitContext, "store")), true); // LDR X16, [X16] (the Store)
    try encoder.emitLoadSignedOffset(16, 16, pause_off, false); // LDR W16, [X16, #pause_word]
    try encoder.emitWord(0x7100021F); // CMP W16, #0
    const zero_pos = encoder.code.items.len;
    try encoder.emitWord(0x54000000); // B.EQ done (patched below)
    // Slow path: park this thread until the collection finishes.
    try emitSaveX0To15(encoder);
    try encoder.emitLoadSignedOffset(0, 29, encoder.ctx_stack_offset, true); // LDR X0, [X29, #ctx_stack_offset]
    try emitCallFnPtr(encoder, @intFromPtr(&runtime_helpers.jit_gc_safepoint_poll));
    try emitRestoreX0To15(encoder, null);
    const done_pos = encoder.code.items.len;
    patchBCondToArm64(encoder, zero_pos, done_pos);
}

/// Emits the ARM64 epoch check: hardware safepoint page probe (when mapped),
/// GC safepoint poll, and software epoch comparison fallback (`*store.epoch_ptr >= store.epoch_deadline -> triggerEpochDeadline`),
/// mirroring x86_64's `emit_control.zig` so loops remain preemptible even without a hardware safepoint page.
pub fn emitEpochCheckArm64(encoder: anytype) !void {
    const traps = @import("../../vm/traps.zig");
    if (traps.getOrInitHardwareSafepointPage()) |page| {
        const page_addr = @intFromPtr(page);
        try encoder.emitMovz(16, @intCast(page_addr & 0xFFFF), 0, true);
        try encoder.emitMovk(16, @intCast((page_addr >> 16) & 0xFFFF), 1, true);
        try encoder.emitMovk(16, @intCast((page_addr >> 32) & 0xFFFF), 2, true);
        try encoder.emitMovk(16, @intCast((page_addr >> 48) & 0xFFFF), 3, true);
        try encoder.emitWord(0xB9400210); // LDR W16, [X16]
    }
    try emitGcPollCheckArm64(encoder);
    try emitSoftwareEpochCheckArm64(encoder);
}

pub fn emitSoftwareEpochCheckArm64(encoder: anytype) !void {
    if (encoder.is_leaf_no_frame) return;
    const JitContext = jit.JitContext;
    const StoreT = @typeInfo(@FieldType(JitContext, "store")).pointer.child;
    const epoch_ptr_off: i64 = @intCast(@offsetOf(StoreT, "epoch_ptr"));
    const deadline_off: i64 = @intCast(@offsetOf(StoreT, "epoch_deadline"));

    try encoder.emitLoadSignedOffset(16, 29, encoder.ctx_stack_offset, true); // LDR X16, [X29, #ctx_stack_offset]
    try encoder.emitLoadSignedOffset(16, 16, @intCast(@offsetOf(JitContext, "store")), true); // LDR X16, [X16] (Store*)
    try encoder.emitLoadSignedOffset(17, 16, epoch_ptr_off, true); // LDR X17, [X16, #epoch_ptr]
    const cbz_pos = encoder.code.items.len;
    try encoder.emitWord(0xB4000011); // CBZ X17, done (patched below)
    try encoder.emitWord(0xF940022F); // LDR X15, [X17] (*epoch_ptr; X15, not X17: the deadline load below uses X17 as its large-offset scratch)
    try encoder.emitLoadSignedOffset(16, 16, deadline_off, true); // LDR X16, [X16, #epoch_deadline]
    try encoder.emitWord(0xEB1001FF); // CMP X15, X16
    const blo_pos = encoder.code.items.len;
    try encoder.emitWord(0x54000003); // B.LO done (patched below)
    const trig_addr = @intFromPtr(&jit.triggerEpochDeadline);
    try encoder.emitMovz(17, @intCast(trig_addr & 0xFFFF), 0, true);
    try encoder.emitMovk(17, @intCast((trig_addr >> 16) & 0xFFFF), 1, true);
    try encoder.emitMovk(17, @intCast((trig_addr >> 32) & 0xFFFF), 2, true);
    try encoder.emitMovk(17, @intCast((trig_addr >> 48) & 0xFFFF), 3, true);
    try encoder.emitWord(0xD61F0220); // BR X17
    const done_pos = encoder.code.items.len;
    patchBCondToArm64(encoder, cbz_pos, done_pos);
    patchBCondToArm64(encoder, blo_pos, done_pos);
}

test "emitSoftwareEpochCheckArm64 emits compare and triggerEpochDeadline branch" {
    const Arm64Encoder = @import("../codegen_arm64.zig").Arm64Encoder;
    var enc = Arm64Encoder.init(std.testing.allocator);
    defer enc.deinit();
    enc.ctx_stack_offset = -8;
    try emitSoftwareEpochCheckArm64(&enc);
    const code = enc.getCode();
    try std.testing.expect(code.len >= 40);
    // Verify key instructions: LDR X15, [X17] (0xF940022F), CMP X15, X16 (0xEB1001FF), BR X17 (0xD61F0220).
    // The epoch value must land in X15, not X17: the deadline load's large-offset
    // path uses X17 as its scratch register, so a value held in X17 across that
    // load is destroyed before the compare. The two X17 forms are the defect
    // this test pins against: LDR X17, [X17] (0xF9400231) and CMP X17, X16 (0xEB10023F).
    var saw_ldr = false;
    var saw_cmp = false;
    var saw_br = false;
    var saw_bad_ldr = false;
    var saw_bad_cmp = false;
    var off: usize = 0;
    while (off + 4 <= code.len) : (off += 4) {
        const w = std.mem.readInt(u32, code[off..][0..4], .little);
        if (w == 0xF940022F) saw_ldr = true;
        if (w == 0xEB1001FF) saw_cmp = true;
        if (w == 0xD61F0220) saw_br = true;
        if (w == 0xF9400231) saw_bad_ldr = true;
        if (w == 0xEB10023F) saw_bad_cmp = true;
    }
    try std.testing.expect(saw_ldr);
    try std.testing.expect(saw_cmp);
    try std.testing.expect(saw_br);
    try std.testing.expect(!saw_bad_ldr);
    try std.testing.expect(!saw_bad_cmp);
}

pub fn encodeArm64GcEh(encoder: anytype, instr: MachInstr) !bool {
    switch (instr.kind) {
        .tail_call_direct => {
            const param_count = instr.imm;
            // Spill arg0/arg1 around extra_call_args loads: emitLoadSignedOffset uses X16/X17
            // as scratch because JitContext.extra_call_args sits past the 16 KiB simd_pool.
            if (param_count >= 1) {
                try encoder.emitWord(0xD10043FF); // SUB SP, SP, #16
                try encoder.emitStpOffset(@intCast(instr.rn & 31), @intCast(instr.rm & 31), 31, 0);
            }
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            if (param_count > 2) {
                const max_p = @min(@as(usize, @intCast(param_count)), 6);
                var pi: usize = 2;
                while (pi < max_p) : (pi += 1) {
                    const off: i64 = @intCast(@offsetOf(jit.JitContext, "extra_call_args") + pi * 8);
                    try encoder.emitLoadSignedOffset(@intCast(1 + pi), 0, off, true);
                }
            }
            if (param_count >= 1) {
                if (param_count >= 2) {
                    try emitLdpOffset(encoder, 1, 2, 31, 0);
                } else {
                    try encoder.emitLdrOffset(1, 31, 0, true);
                }
                try encoder.emitWord(0x910043FF); // ADD SP, SP, #16
            }
            try emitFramePopArm64(encoder);
            try encoder.call_patches.append(.{
                .patch_pos = encoder.code.items.len,
                .target_func_idx = instr.jump_target,
            });
            try encoder.emitWord(0x14000000); // B #0 (patched by linker)
            return true;
        },
        .tail_call_indirect_ic, .tail_call_ref_helper => {
            const is_ic = (instr.kind == .tail_call_indirect_ic);
            const gc_site = try emitCallSitePushArm64(encoder);
            try emitMovReg64(encoder, 16, @intCast(instr.rn & 31));
            if (instr.has_index) try emitMovReg64(encoder, 17, @intCast(instr.rm & 31));
            // Spill the pair before the context load and the indirect_arg0
            // store: both go through the encoder's generic offset helpers,
            // whose large-offset scratch register is X16 -- the register
            // holding rn's value (the table index / the funcref) here. The
            // store's offset (indirect_arg0, past the 16 KiB simd_pool)
            // always takes that scratch path, so without the spill the
            // consumers below (MOV W2, W16 / MOV X2, X16 and the PIC
            // check's key compare against W16) read the materialized
            // address instead of rn. Same spill shape as tail_call_direct.
            if (instr.has_index) {
                try encoder.emitWord(0xD10043FF); // SUB SP, SP, #16
                try encoder.emitStpOffset(16, 17, 31, 0); // STP X16, X17, [SP]
            }
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            if (instr.has_index) {
                try encoder.emitStoreSignedOffset(17, 0, @intCast(@offsetOf(jit.JitContext, "indirect_arg0")), true);
                try emitLdpOffset(encoder, 16, 17, 31, 0); // LDP X16, X17, [SP]
                try encoder.emitWord(0x910043FF); // ADD SP, SP, #16
            }
            var pic_hit_patch: ?usize = null;
            if (is_ic) {
                const expected_type: u32 = @truncate(@as(u64, @bitCast(instr.imm)));
                const type_and_ic = (@as(u64, expected_type) << 32) | instr.jump_target;
                try encoder.emitMovImm(1, @bitCast(type_and_ic), true);
                try encoder.emitWord(0x2A1003E2); // MOV W2, W16
                try encoder.emitMovImm(3, 0, true);
                try emitCallFnPtr(encoder, @intFromPtr(&jit.jitCallIndirectSlowPathHelper));
            } else {
                pic_hit_patch = try emit_call_ref_pic.emitCallRefPicCheckArm64(encoder, instr.jump_target);
                const pic_type: u32 = @truncate(@as(u64, @bitCast(instr.imm)));
                const pic_type_and_ic = (@as(u64, pic_type) << 32) | instr.jump_target;
                try encoder.emitMovImm(1, @bitCast(pic_type_and_ic), true);
                try emitMovReg64(encoder, 2, 16);
                try emitCallFnPtr(encoder, @intFromPtr(&jit.jitCallRefSlowPathHelperIc));
            }
            try emitMovReg64(encoder, 17, 0);
            if (pic_hit_patch) |p| emit_call_ref_pic.patchPicBranch(encoder, p, encoder.code.items.len);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            if (instr.has_index) {
                try encoder.emitLoadSignedOffset(1, 0, @intCast(@offsetOf(jit.JitContext, "indirect_arg0")), true);
                var si: usize = 1;
                while (si <= instr.scale) : (si += 1) {
                    const off: i64 = @intCast(@offsetOf(jit.JitContext, "extra_call_args") + si * 8);
                    try encoder.emitLoadSignedOffset(@intCast(1 + si), 0, off, true);
                }
            }
            if (gc_site) |site_id| try emitCallSitePopArm64(encoder, site_id);
            try emitFramePopArm64(encoder);
            try encoder.emitWord(0xD61F0220); // BR X17
            return true;
        },
        .call_ref_helper => {
            const gc_site = try emitCallSitePushArm64(encoder);
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            if (instr.has_index) {
                try emitLoadSavedOrReg(encoder, 16, instr.rm);
                try encoder.emitStoreSignedOffset(16, 0, @intCast(@offsetOf(jit.JitContext, "indirect_arg0")), true);
            }
            try emitLoadSavedOrReg(encoder, 16, instr.rn);
            const pic_hit_patch = try emit_call_ref_pic.emitCallRefPicCheckArm64(encoder, instr.jump_target);
            const pic_type: u32 = @truncate(@as(u64, @bitCast(instr.imm)));
            const pic_type_and_ic = (@as(u64, pic_type) << 32) | instr.jump_target;
            try encoder.emitMovImm(1, @bitCast(pic_type_and_ic), true);
            try emitLoadSavedOrReg(encoder, 2, instr.rn);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jitCallRefSlowPathHelperIc));
            try emitMovReg64(encoder, 17, 0);
            emit_call_ref_pic.patchPicBranch(encoder, pic_hit_patch, encoder.code.items.len);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            if (instr.has_index) {
                try emitLoadSavedOrReg(encoder, 1, instr.rm);
                var si: usize = 1;
                while (si <= instr.scale) : (si += 1) {
                    const off: i64 = @intCast(@offsetOf(jit.JitContext, "extra_call_args") + si * 8);
                    try encoder.emitLoadSignedOffset(@intCast(1 + si), 0, off, true);
                }
            }
            try encoder.emitWord(0xD63F0220); // BLR X17
            if (gc_site) |site_id| try emitCallSitePopArm64(encoder, site_id);
            try emitRestoreX0To15(encoder, if (instr.op_size == 1) @as(u5, @intCast(instr.rd & 31)) else null);
            return true;
        },
        .throw_exception_helper => {
            if (instr.jump_target != 0) {
                try encoder.emitLoadSignedOffset(16, 29, instr.mem_offset, true);
                try encoder.emitMovImm(17, instr.imm, true);
                try encoder.emitStoreSignedOffset(17, 16, @intCast(@offsetOf(jit.JitContext, "active_exception_tag")), true);
                try encoder.emitB(instr.jump_target - 1);
            } else {
                try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
                try encoder.emitMovImm(1, instr.imm, true);
                try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_throw_exception));
                try encoder.emitB(0xFFFFFFFE);
            }
            return true;
        },
        .rethrow_exception_helper => {
            if (instr.jump_target != 0) {
                try encoder.emitLoadSignedOffset(16, 29, instr.mem_offset, true);
                try encoder.emitMovImm(17, 1, true);
                try encoder.emitStoreSignedOffset(17, 16, @intCast(@offsetOf(jit.JitContext, "exception_pending")), true);
                try encoder.emitB(instr.jump_target - 1);
            } else {
                try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
                try encoder.emitLoadSignedOffset(1, 0, @intCast(@offsetOf(jit.JitContext, "active_exception_tag")), true);
                try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_throw_exception));
                try encoder.emitB(0xFFFFFFFE);
            }
            return true;
        },
        .load_exception_param_helper => {
            const off: i64 = @intCast(@offsetOf(jit.JitContext, "caught_exception_vals") + @as(usize, @intCast(instr.imm)) * 8);
            try encoder.emitLoadSignedOffset(16, 29, instr.mem_offset, true);
            try encoder.emitLoadSignedOffset(@intCast(instr.rd & 31), 16, off, true);
            return true;
        },
        .store_exception_param_helper => {
            const off: i64 = @intCast(@offsetOf(jit.JitContext, "caught_exception_vals") + @as(usize, @intCast(instr.imm)) * 8);
            try encoder.emitLoadSignedOffset(16, 29, instr.mem_offset, true);
            try encoder.emitStoreSignedOffset(@intCast(instr.rn & 31), 16, off, true);
            return true;
        },
        .try_begin_helper, .try_end_helper => {
            try encoder.emitLoadSignedOffset(16, 29, instr.mem_offset, true);
            const off: i64 = @intCast(@offsetOf(jit.JitContext, "try_depth"));
            try encoder.emitLoadSignedOffset(17, 16, off, false);
            if (instr.kind == .try_begin_helper) {
                try encoder.emitWord(0x11000631); // ADD W17, W17, #1
            } else {
                try encoder.emitWord(0x51000631); // SUB W17, W17, #1
            }
            try encoder.emitStoreSignedOffset(17, 16, off, false);
            return true;
        },
        .clear_exception_helper => {
            try encoder.emitLoadSignedOffset(16, 29, instr.mem_offset, true);
            try encoder.emitStoreSignedOffset(31, 16, @intCast(@offsetOf(jit.JitContext, "exception_pending")), true);
            return true;
        },
        .check_exception_tag_helper => {
            try encoder.emitLoadSignedOffset(16, 29, instr.mem_offset, true);
            try encoder.emitLoadSignedOffset(16, 16, @intCast(@offsetOf(jit.JitContext, "active_exception_tag")), true);
            try encoder.emitMovImm(17, instr.imm, true);
            try encoder.emitCmpReg(16, 17, true);
            // CSET Xd, EQ (cond 0 ^ 1 = 1)
            try encoder.emitWord(0x9A9F17E0 | @as(u32, @as(u5, @intCast(instr.rd & 31))));
            return true;
        },
        .check_exception_unwind_helper => {
            try encoder.emitLoadSignedOffset(16, 29, instr.mem_offset, true);
            try encoder.emitLoadSignedOffset(16, 16, @intCast(@offsetOf(jit.JitContext, "exception_pending")), true);
            // CMP X16, #0 (SUBS XZR, X16, #0)
            try encoder.emitWord(0xF100021F);
            try encoder.emitBCond(1, instr.jump_target); // B.NE
            return true;
        },
        .gc_struct_new_helper, .gc_struct_new_many_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try emitStatepointMailboxArm64(encoder);
            try encoder.emitMovImm(1, instr.imm, true);
            if (instr.has_index) try emitLoadSavedOrReg(encoder, 2, instr.rn) else try encoder.emitMovImm(2, 0, true);
            if (instr.op_size >= 2) try emitLoadSavedOrReg(encoder, 3, instr.rm) else try encoder.emitMovImm(3, 0, true);
            const fn_addr: usize = if (instr.kind == .gc_struct_new_many_helper) @intFromPtr(&jit.jit_gc_struct_new_many) else @intFromPtr(&jit.jit_gc_struct_new);
            try emitCallFnPtr(encoder, fn_addr);
            try emitRestoreX0To15(encoder, @intCast(instr.rd & 31));
            return true;
        },
        .gc_struct_get_helper, .gc_ref_test_helper, .gc_ref_cast_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try encoder.emitMovImm(1, instr.imm, true);
            try emitLoadSavedOrReg(encoder, 2, instr.rn);
            const fn_addr: usize = switch (instr.kind) {
                .gc_struct_get_helper => @intFromPtr(&jit.jit_gc_struct_get),
                .gc_ref_test_helper => @intFromPtr(&jit.jit_gc_ref_test),
                .gc_ref_cast_helper => @intFromPtr(&jit.jit_gc_ref_cast),
                else => unreachable,
            };
            try emitCallFnPtr(encoder, fn_addr);
            try emitRestoreX0To15(encoder, @intCast(instr.rd & 31));
            return true;
        },
        .gc_struct_set_helper, .gc_array_get_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try encoder.emitMovImm(1, instr.imm, true);
            try emitLoadSavedOrReg(encoder, 2, instr.rn);
            try emitLoadSavedOrReg(encoder, 3, instr.rm);
            const fn_addr: usize = if (instr.kind == .gc_struct_set_helper) @intFromPtr(&jit.jit_gc_struct_set) else @intFromPtr(&jit.jit_gc_array_get);
            try emitCallFnPtr(encoder, fn_addr);
            if (instr.kind == .gc_struct_set_helper) {
                try emitInlineCardWriteBarrierArm64(encoder, instr.mem_offset);
            }
            try emitRestoreX0To15(encoder, if (instr.kind == .gc_array_get_helper) @as(u5, @intCast(instr.rd & 31)) else null);
            return true;
        },
        .gc_array_new_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try emitStatepointMailboxArm64(encoder);
            try encoder.emitMovImm(1, instr.imm, true);
            if (instr.has_index) try emitLoadSavedOrReg(encoder, 2, instr.rn) else try encoder.emitMovImm(2, 0, true);
            try emitLoadSavedOrReg(encoder, 3, instr.rm);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_gc_array_new));
            try emitRestoreX0To15(encoder, @intCast(instr.rd & 31));
            return true;
        },
        .gc_array_set_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try encoder.emitMovImm(1, @intCast(instr.jump_target), true);
            try emitLoadSavedOrReg(encoder, 2, instr.rn);
            try emitLoadSavedOrReg(encoder, 3, instr.rm);
            try emitLoadSavedOrReg(encoder, 4, instr.rd);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_gc_array_set));
            try emitInlineCardWriteBarrierArm64(encoder, instr.mem_offset);
            try emitRestoreX0To15(encoder, null);
            return true;
        },
        .gc_array_len_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try emitLoadSavedOrReg(encoder, 1, instr.rn);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_gc_array_len));
            try emitRestoreX0To15(encoder, @intCast(instr.rd & 31));
            return true;
        },
        .global_get_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try encoder.emitMovImm(1, instr.imm, true);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_global_get));
            try emitRestoreX0To15(encoder, @intCast(instr.rd & 31));
            return true;
        },
        .tls_base_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_tls_base));
            try emitRestoreX0To15(encoder, @intCast(instr.rd & 31));
            return true;
        },
        .global_set_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try encoder.emitMovImm(1, instr.imm, true);
            try emitLoadSavedOrReg(encoder, 2, instr.rn);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_global_set));
            try emitRestoreX0To15(encoder, null);
            return true;
        },
        .ref_func_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try encoder.emitMovImm(1, instr.imm, true);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_ref_func));
            try emitRestoreX0To15(encoder, @intCast(instr.rd & 31));
            return true;
        },
        .ref_as_non_null_helper => {
            try emitSaveX0To15(encoder);
            try encoder.emitLoadSignedOffset(0, 29, instr.mem_offset, true);
            try emitLoadSavedOrReg(encoder, 1, instr.rn);
            try encoder.emitMovImm(2, instr.imm, true);
            try emitCallFnPtr(encoder, @intFromPtr(&jit.jit_ref_as_non_null));
            try emitRestoreX0To15(encoder, @intCast(instr.rd & 31));
            return true;
        },
        else => return false,
    }
}

test "tail_call_direct preserves arg0/arg1 across extra_call_args loads on ARM64" {
    const Arm64Encoder = @import("../codegen_arm64.zig").Arm64Encoder;
    var enc = Arm64Encoder.init(std.testing.allocator);
    defer enc.deinit();

    try std.testing.expect(try encodeArm64GcEh(&enc, .{
        .kind = .tail_call_direct,
        .rn = 14,
        .rm = 15,
        .imm = 6,
        .mem_offset = -8,
        .jump_target = 0,
    }));

    const code = enc.getCode();
    var saw_spill_sub = false;
    var saw_spill_stp = false;
    var saw_restore_ldp = false;
    var saw_spill_add = false;
    var saw_mov_x1_x16 = false;
    var saw_mov_x2_x17 = false;
    var off: usize = 0;
    while (off + 4 <= code.len) : (off += 4) {
        const w = std.mem.readInt(u32, code[off..][0..4], .little);
        if (w == 0xD10043FF) saw_spill_sub = true;
        if (w == 0xA9003FEE) saw_spill_stp = true; // STP X14, X15, [SP]
        if (w == 0xA9400BE1) saw_restore_ldp = true; // LDP X1, X2, [SP]
        if (w == 0x910043FF) saw_spill_add = true;
        if (w == 0xAA1003E1) saw_mov_x1_x16 = true;
        if (w == 0xAA1103E2) saw_mov_x2_x17 = true;
    }
    try std.testing.expect(saw_spill_sub);
    try std.testing.expect(saw_spill_stp);
    try std.testing.expect(saw_restore_ldp);
    try std.testing.expect(saw_spill_add);
    try std.testing.expect(!saw_mov_x1_x16);
    try std.testing.expect(!saw_mov_x2_x17);
}

test "tail_call_indirect_ic and tail_call_ref_helper preserve rn across the indirect_arg0 store on ARM64" {
    const Arm64Encoder = @import("../codegen_arm64.zig").Arm64Encoder;
    const MachInstrKind = @import("../selector/mach.zig").MachInstrKind;
    // The indirect_arg0 store materializes its large offset in X16, the
    // register holding rn (table index / funcref): the pair is spilled
    // before the store and restored after it, and the words that consume
    // rn (MOV W2, W16 for the IC slow path, MOV X2, X16 for the ref slow
    // path) must sit after the restore.
    const cases = [_]struct { kind: MachInstrKind, consumer: u32 }{
        .{ .kind = .tail_call_indirect_ic, .consumer = 0x2A1003E2 }, // MOV W2, W16
        .{ .kind = .tail_call_ref_helper, .consumer = 0xAA1003E2 }, // MOV X2, X16
    };
    for (cases) |case| {
        var enc = Arm64Encoder.init(std.testing.allocator);
        defer enc.deinit();
        try std.testing.expect(try encodeArm64GcEh(&enc, .{
            .kind = case.kind,
            .rn = 14,
            .rm = 15,
            .has_index = true,
            .scale = 3,
            .imm = 7,
            .mem_offset = -8,
            .jump_target = 0,
        }));
        const code = enc.getCode();
        var spill_sub_pos: ?usize = null;
        var spill_stp_pos: ?usize = null;
        var store_pos: ?usize = null;
        var restore_ldp_pos: ?usize = null;
        var spill_add_pos: ?usize = null;
        var consumer_pos: ?usize = null;
        var off: usize = 0;
        while (off + 4 <= code.len) : (off += 4) {
            const w = std.mem.readInt(u32, code[off..][0..4], .little);
            if (w == 0xD10043FF and spill_sub_pos == null) spill_sub_pos = off; // SUB SP, SP, #16
            if (w == 0xA90047F0 and spill_stp_pos == null) spill_stp_pos = off; // STP X16, X17, [SP]
            if (w == 0xF9000211 and store_pos == null) store_pos = off; // STR X17, [X16]
            if (w == 0xA94047F0 and restore_ldp_pos == null) restore_ldp_pos = off; // LDP X16, X17, [SP]
            if (w == 0x910043FF and spill_add_pos == null) spill_add_pos = off; // ADD SP, SP, #16
            if (w == case.consumer and consumer_pos == null) consumer_pos = off;
        }
        try std.testing.expect(spill_sub_pos != null);
        try std.testing.expect(spill_stp_pos != null);
        try std.testing.expect(store_pos != null);
        try std.testing.expect(restore_ldp_pos != null);
        try std.testing.expect(spill_add_pos != null);
        try std.testing.expect(consumer_pos != null);
        try std.testing.expect(spill_sub_pos.? < spill_stp_pos.?);
        try std.testing.expect(spill_stp_pos.? < store_pos.?);
        try std.testing.expect(store_pos.? < restore_ldp_pos.?);
        try std.testing.expect(restore_ldp_pos.? < spill_add_pos.?);
        try std.testing.expect(restore_ldp_pos.? < consumer_pos.?);
    }
}
