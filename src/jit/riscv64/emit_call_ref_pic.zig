//! Inline PIC check emission for riscv64 call_ref sites: the
//! riscv64 port of the x86_64 check in x86_64/emit_call_ref_pic.zig
//! (346a), including the devirtualized monomorphic guard (346c),
//! mirroring the arm64 port in arm64/emit_call_ref_pic.zig. The
//! shared call arms in emit_gc_eh.zig delegate here; a miss falls
//! through to the slow-path helper sequence the caller emits right
//! after this check.
//!
//! Register contract, fixed by the two call sites: A0 holds the
//! JitContext pointer and T5 the funcref on entry, and both are
//! preserved; T0, T1, T2, T3 and T6 are scratch. On a hit the
//! target pointer is in T1 and control reaches the branch whose
//! position this function returns; the caller patches that branch
//! to land just past its slow-path helper call. On a miss control
//! falls through to the instruction right after this sequence.
//!
//! A slot matches when its stored key equals the callee's store
//! address; slots are keyed by their code pointer (null = empty),
//! so store address 0 caches like any other target -- the x86_64
//! semantics, ported unchanged. The key compare is a full-register
//! compare, and the two sides agree by construction: the funcref
//! register holds the sign-extended i32 store address (-1 for
//! null), and the acquire load below sign-extends the stored u32
//! key identically. Store addresses are non-negative, so they
//! compare equal; the empty-slot sentinel (maxInt u32) sign-
//! extends to -1 and can only "match" a null funcref, whose slot
//! pointer is null and is refused by the pointer guard -- the
//! same two-step the x86_64 check performs.
//!
//! Three emission details are load-bearing:
//! - The key loads are acquire loads. Population stores the
//!   callee pointer first and the key last with release ordering
//!   (updatePicSlot in call_helpers.zig), so an acquire load that
//!   observes a key is guaranteed to observe the pointer stored
//!   before it -- the same protocol the x86_64 check gets from
//!   x86 load ordering, made explicit here because riscv64 loads
//!   are unordered by default and the JIT compiles in the
//!   background. The form is LR.W.AQRL, the acquire load this
//!   backend already emits for its atomic operations
//!   (emit_fp_simd.zig); LR has no offset form, so the caller
//!   materializes the address in a register first. The
//!   reservation an LR sets is never consumed by a matching SC
//!   here; it is architecturally harmless and may be dropped by
//!   any intervening event.
//! - The hit counters use AMOADD.D.AQRL, a single atomic
//!   read-modify-write -- the faithful mirror of the x86_64
//!   lock inc: a plain load/add/store could lose a count when
//!   two threads hit the same site at once. The encoding follows
//!   the backend's existing AMOADD form (emit_dirty_page.zig).
//! - No position is ever assumed: the RVC-enabled encoder mixes
//!   2- and 4-byte instructions, so every patch is computed from
//!   byte positions and every placeholder is a full 4-byte word
//!   replaced in place, the patching discipline of
//!   emitPicLookupSlots in emit_gc_eh.zig. Conditional branches
//!   (B-type, +-4 KB) only ever cross this block (~450 bytes);
//!   the exits that travel further use JAL (+-1 MB).

const std = @import("std");
const jit = @import("../../jit_impl.zig");
const enc_mod = @import("encoder.zig");

const JitContext = jit.JitContext;
const RiscV64Encoder = enc_mod.RiscV64Encoder;
const RV_T0 = enc_mod.RV_T0;
const RV_T1 = enc_mod.RV_T1;
const RV_T2 = enc_mod.RV_T2;
const RV_A0 = enc_mod.RV_A0;
const RV_T3: u5 = 28;
const RV_T5: u5 = 30;
const RV_T6: u5 = 31;

fn patchBranchWord(e: *RiscV64Encoder, patch_pos: usize, funct3: u3, rs1: u5, rs2: u5) void {
    const delta: i64 = @as(i64, @intCast(e.code.items.len)) - @as(i64, @intCast(patch_pos));
    const w = RiscV64Encoder.encodeB(0x63, funct3, rs1, rs2, @intCast(delta));
    std.mem.writeInt(u32, e.code.items[patch_pos..][0..4], w, .little);
}

fn patchJumpWord(e: *RiscV64Encoder, patch_pos: usize) void {
    const diff: i64 = @as(i64, @intCast(e.code.items.len)) - @as(i64, @intCast(patch_pos));
    const uimm: u32 = @bitCast(@as(i32, @intCast(diff)));
    const w: u32 = (((uimm >> 20) & 1) << 31) |
        (((uimm >> 1) & 0x3FF) << 21) |
        (((uimm >> 11) & 1) << 20) |
        (((uimm >> 12) & 0xFF) << 12) | 0x6F;
    std.mem.writeInt(u32, e.code.items[patch_pos..][0..4], w, .little);
}

/// Patches the JAL placeholder at `pos` to jump forward to the
/// current end of the code. The caller patches the hit branch
/// this check returns once it has emitted its slow-path sequence.
pub fn patchPicJump(e: *RiscV64Encoder, pos: usize) void {
    patchJumpWord(e, pos);
}

/// LR.W.AQRL rd, (addr_reg) -- 32-bit acquire load; the address
/// must already be in a register (LR has no offset form).
fn emitLrWAcquire(e: *RiscV64Encoder, rd: u5, addr_reg: u5) !void {
    try e.emitR(0x2F, rd, 0b010, addr_reg, 0, 0x0B);
}

/// Atomically increments the u64 counter named by a JitContext
/// metric pointer field, skipping when the pointer is null -- the
/// mirror of the x86_64 check's test + lock inc pair. Clobbers
/// T0, T3 and T6; preserves A0, T1, T2 and T5.
fn emitCountMetric(e: *RiscV64Encoder, comptime field: []const u8) !void {
    try e.emitLoadSignedOffset(RV_T3, RV_A0, @intCast(@offsetOf(JitContext, field)), RV_T0, 3);
    const skip_pos = e.code.items.len;
    try e.emitWord(0); // beq t3, x0, done
    try e.emitLoadImm(RV_T0, 1);
    // amoadd.d.aqrl t6, t0, (t3) -- t6 receives the old value, unused.
    try e.emitR(0x2F, RV_T6, 0b011, RV_T3, RV_T0, 0x03);
    patchBranchWord(e, skip_pos, 0, RV_T3, 0); // beq t3, x0
}

/// Emits the inline PIC check for one riscv64 call_ref site.
/// Returns the position of the hit branch; the caller patches it
/// with patchPicJump to land just past its slow-path helper call,
/// with the target pointer already in T1.
pub fn emitCallRefPicCheckRiscV(e: *RiscV64Encoder, ic_index: u32) !usize {
    var miss_patches: [7]usize = undefined;
    var miss_count: usize = 0;
    const entry_size: i64 = @intCast(@sizeOf(jit.InlineCacheEntry));
    const slot_size: i64 = @intCast(@sizeOf(jit.InlineCacheTarget));
    const ptr_off: i64 = @intCast(@offsetOf(jit.InlineCacheTarget, "callee_ptr"));
    const devirt_off: i64 = @intCast(@offsetOf(jit.InlineCacheEntry, "devirt_slot"));
    const cache_ptr_off: i64 = @intCast(@offsetOf(JitContext, "inline_cache_ptr"));
    const cache_len_off: i64 = @intCast(@offsetOf(JitContext, "inline_cache_len"));

    // Guards: no cache array, or an index past its end, is a miss
    // (the same two guards, in the same order, as the
    // call_indirect lookup in emitPicLookupSlots).
    try e.emitLoadSignedOffset(RV_T2, RV_A0, cache_ptr_off, RV_T0, 3);
    miss_patches[miss_count] = e.code.items.len;
    miss_count += 1;
    try e.emitWord(0); // beq t2, x0, MISS
    try e.emitLoadSignedOffset(RV_T0, RV_A0, cache_len_off, RV_T1, 3);
    try e.emitLoadImm(RV_T1, @intCast(ic_index));
    miss_patches[miss_count] = e.code.items.len;
    miss_count += 1;
    try e.emitWord(0); // bgeu t1, t0, MISS
    const entry_off: i64 = @as(i64, @intCast(ic_index)) * entry_size;
    if (entry_off != 0) {
        try e.emitLoadImm(RV_T0, entry_off);
        try e.emitAdd(RV_T2, RV_T2, RV_T0);
    }

    // Devirtualized guard (346c): when the slow path has armed
    // devirt_slot, one key compare against that slot replaces the
    // scan below. A guard hit counts one devirt hit and one IC
    // hit and joins the shared hit tail after its IC count; any
    // mismatch falls through to the scan.
    var devirt_to_scan: [2]usize = undefined;
    {
        try e.emitAddi(RV_T3, RV_T2, @bitCast(@as(i12, @intCast(devirt_off))));
        try emitLrWAcquire(e, RV_T0, RV_T3); // lr.w.aqrl t0, (t3) = devirt_slot (acquire)
        try e.emitAddi(RV_T1, 0, @bitCast(@as(i12, -1)));
        devirt_to_scan[0] = e.code.items.len;
        try e.emitWord(0); // beq t0, t1, SCAN (disarmed)
        try e.emitLoadImm(RV_T1, slot_size);
        try e.emitMul(RV_T0, RV_T0, RV_T1);
        try e.emitAdd(RV_T3, RV_T2, RV_T0);
        try emitLrWAcquire(e, RV_T0, RV_T3); // lr.w.aqrl t0, (t3) = slot key (acquire)
        devirt_to_scan[1] = e.code.items.len;
        try e.emitWord(0); // bne t0, t5, SCAN
        try e.emitLoadSignedOffset(RV_T1, RV_T3, ptr_off, RV_T0, 3);
        miss_patches[miss_count] = e.code.items.len;
        miss_count += 1;
        try e.emitWord(0); // beq t1, x0, MISS
        try emitCountMetric(e, "metric_devirt_hits_ptr");
        try emitCountMetric(e, "metric_ic_hits_ptr");
    }
    const devirt_hit_jal = e.code.items.len;
    try e.emitWord(0); // jal x0, HIT_JOIN

    // Polymorphic scan: the first slot whose key matches wins.
    patchBranchWord(e, devirt_to_scan[0], 0, RV_T0, RV_T1); // beq t0, t1
    patchBranchWord(e, devirt_to_scan[1], 1, RV_T0, RV_T5); // bne t0, t5
    var slot_hit_jal: [4]usize = undefined;
    for (0..4) |s| {
        const disp: i64 = @as(i64, @intCast(s)) * slot_size;
        if (s == 0) {
            try emitLrWAcquire(e, RV_T0, RV_T2); // lr.w.aqrl t0, (t2) = slot key (acquire)
        } else {
            try e.emitAddi(RV_T3, RV_T2, @bitCast(@as(i12, @intCast(disp))));
            try emitLrWAcquire(e, RV_T0, RV_T3); // lr.w.aqrl t0, (t3) = slot key (acquire)
        }
        const p_next = e.code.items.len;
        try e.emitWord(0); // bne t0, t5, next slot
        slot_hit_jal[s] = e.code.items.len;
        try e.emitWord(0); // jal x0, slot hit block
        patchBranchWord(e, p_next, 1, RV_T0, RV_T5); // bne t0, t5
    }
    const scan_miss_jal = e.code.items.len;
    try e.emitWord(0); // jal x0, MISS

    // Per-slot hit blocks: load the target, refuse an empty slot,
    // and join the shared IC count.
    var slot_count_jal: [4]usize = undefined;
    for (0..4) |s| {
        patchJumpWord(e, slot_hit_jal[s]);
        const disp: i64 = @as(i64, @intCast(s)) * slot_size;
        if (s == 0) {
            try e.emitLoadSignedOffset(RV_T1, RV_T2, ptr_off, RV_T0, 3);
        } else {
            try e.emitAddi(RV_T3, RV_T2, @bitCast(@as(i12, @intCast(disp))));
            try e.emitLoadSignedOffset(RV_T1, RV_T3, ptr_off, RV_T0, 3);
        }
        miss_patches[miss_count] = e.code.items.len;
        miss_count += 1;
        try e.emitWord(0); // beq t1, x0, MISS
        slot_count_jal[s] = e.code.items.len;
        try e.emitWord(0); // jal x0, COUNT_IC
    }

    // Shared hit tail: count one IC hit, then leave through the
    // branch the caller patches. The devirt guard's branch lands
    // here, past the IC count it already performed itself.
    for (slot_count_jal) |p| patchJumpWord(e, p);
    try emitCountMetric(e, "metric_ic_hits_ptr");
    patchJumpWord(e, devirt_hit_jal);
    const hit_jal = e.code.items.len;
    try e.emitWord(0); // jal x0, HIT (patched by caller)

    // MISS: fall through to the caller's slow-path sequence.
    patchJumpWord(e, scan_miss_jal);
    patchBranchWord(e, miss_patches[0], 0, RV_T2, 0); // beq t2, x0
    patchBranchWord(e, miss_patches[1], 7, RV_T1, RV_T0); // bgeu t1, t0
    for (miss_patches[2..miss_count]) |p| patchBranchWord(e, p, 0, RV_T1, 0); // beq t1, x0
    return hit_jal;
}
