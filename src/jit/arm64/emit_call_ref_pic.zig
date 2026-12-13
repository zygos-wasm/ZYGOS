//! Inline PIC check emission for arm64 call_ref sites: the arm64
//! port of the x86_64 check in x86_64/emit_call_ref_pic.zig (346a),
//! including the devirtualized monomorphic guard (346c). The shared
//! call arms in emit_gc_eh.zig delegate here; a miss falls through
//! to the slow-path helper sequence the caller emits right after
//! this check.
//!
//! Register contract, fixed by the two call sites: X0 holds the
//! JitContext pointer and X16 the funcref on entry, and both are
//! preserved; X1, X2, X3 and X17 are scratch. On a hit the target
//! pointer is in X17 and control reaches the branch whose position
//! this function returns; the caller patches that branch to land
//! just past its slow-path helper call. On a miss control falls
//! through to the instruction right after this sequence.
//!
//! A slot matches when its stored key equals the callee's store
//! address; slots are keyed by their code pointer (null = empty),
//! so store address 0 caches like any other target -- the x86_64
//! semantics, ported unchanged.
//!
//! Two emission details are load-bearing:
//! - The key loads are acquire loads (LDAR). Population stores the
//!   callee pointer first and the key last with release ordering
//!   (updatePicSlot in call_helpers.zig), so an acquire load that
//!   observes a key is guaranteed to observe the pointer stored
//!   before it -- the same protocol the x86_64 check gets from
//!   x86 load ordering, made explicit here because arm64 loads
//!   are unordered by default and the JIT compiles in the
//!   background.
//! - The hit counters use an LDAXR/STLXR loop, the faithful
//!   mirror of the x86_64 lock inc: a plain load/add/store could
//!   lose a count when two threads hit the same site at once.
//!
//! Context fields are addressed by materializing the field offset
//! into a scratch register (MOV + ADD + LDR [reg]): the fields sit
//! past the range of the encoder's unsigned-offset loads, and the
//! encoder's generic signed-offset helper picks its own scratch
//! from X15/X16/X17, which would clobber the funcref in X16 (the
//! same reason emitCallSitePushArm64 materializes its addresses
//! by hand).

const std = @import("std");
const jit = @import("../../jit_impl.zig");
const JitContext = jit.JitContext;

/// ADD Xd, Xn, #imm12 (shift 0).
fn emitAddImm12(encoder: anytype, rd: u5, rn: u5, imm12: u12) !void {
    const word: u32 = 0x91000000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | @as(u32, rd);
    try encoder.emitWord(word);
}

/// LDAR Wt, [Xn] -- 32-bit acquire load; the instruction has no
/// offset form, so the caller materializes the address first.
fn emitLdar32(encoder: anytype, rt: u5, rn: u5) !void {
    try encoder.emitWord(0x88DFFC00 | (@as(u32, rn) << 5) | @as(u32, rt));
}

/// Patches a B.cond or CBZ placeholder at `pos` to branch forward
/// to `target` (same imm19 layout for both, as in the patcher in
/// emit_gc_eh.zig).
fn patchCondForward(encoder: anytype, pos: usize, target: usize) void {
    const imm19: u32 = @intCast((target - pos) >> 2);
    const orig = std.mem.readInt(u32, encoder.code.items[pos..][0..4], .little);
    std.mem.writeInt(u32, encoder.code.items[pos..][0..4], (orig & 0xFF00001F) | ((imm19 & 0x7FFFF) << 5), .little);
}

/// Patches the B placeholder at `pos` to branch forward to
/// `target`. The caller patches the hit branch this check returns
/// once it has emitted its slow-path sequence.
pub fn patchPicBranch(encoder: anytype, pos: usize, target: usize) void {
    const imm26: u32 = @intCast((target - pos) >> 2);
    const orig = std.mem.readInt(u32, encoder.code.items[pos..][0..4], .little);
    std.mem.writeInt(u32, encoder.code.items[pos..][0..4], (orig & 0xFC000000) | (imm26 & 0x03FFFFFF), .little);
}

/// Loads a 64-bit JitContext field into rd, materializing the
/// field address in rn first (see the file header). rn may equal
/// rd: the address is consumed by the load itself.
fn emitLoadCtxField(encoder: anytype, rd: u5, rn: u5, comptime field: []const u8) !void {
    try encoder.emitMovImm(rn, @intCast(@offsetOf(JitContext, field)), true);
    try encoder.emitAddReg(rn, 0, rn, true);
    try encoder.emitLdrOffset(rd, rn, 0, true);
}

/// Atomically increments the u64 counter named by a JitContext
/// metric pointer field, skipping when the pointer is null -- the
/// mirror of the x86_64 check's test + lock inc pair. Clobbers
/// X1, X2 and W3; preserves X0, X16 and X17.
fn emitCountMetric(encoder: anytype, comptime field: []const u8) !void {
    try emitLoadCtxField(encoder, 1, 1, field);
    const cbz_pos = encoder.code.items.len;
    try encoder.emitWord(0xB4000000 | @as(u32, 1)); // CBZ X1, done
    const loop_pos = encoder.code.items.len;
    try encoder.emitWord(0xC85FFC00 | (@as(u32, 1) << 5) | 2); // LDAXR X2, [X1]
    try emitAddImm12(encoder, 2, 2, 1); // ADD X2, X2, #1
    try encoder.emitWord(0xC800FC00 | (@as(u32, 3) << 16) | (@as(u32, 1) << 5) | 2); // STLXR W3, X2, [X1]
    // CBNZ W3, loop -- the target is already known, so the offset
    // is encoded directly instead of patched.
    const back: i32 = @as(i32, @intCast(loop_pos)) - @as(i32, @intCast(encoder.code.items.len));
    const imm19: u32 = @as(u32, @bitCast(@divExact(back, 4))) & 0x7FFFF;
    try encoder.emitWord(0x35000000 | (imm19 << 5) | 3); // CBNZ W3, loop
    patchCondForward(encoder, cbz_pos, encoder.code.items.len);
}

/// Emits the inline PIC check for one arm64 call_ref site.
/// Returns the position of the hit branch; the caller patches it
/// with patchPicBranch to land just past its slow-path helper
/// call, with the target pointer already in X17.
pub fn emitCallRefPicCheckArm64(encoder: anytype, ic_index: u32) !usize {
    var miss_patches: [7]usize = undefined;
    var miss_count: usize = 0;
    const entry_size: u32 = @intCast(@sizeOf(jit.InlineCacheEntry));
    const slot_size: u32 = @intCast(@sizeOf(jit.InlineCacheTarget));
    const ptr_off: u12 = @intCast(@offsetOf(jit.InlineCacheTarget, "callee_ptr"));

    // Guards: no cache array, or an index past its end, is a miss.
    try emitLoadCtxField(encoder, 17, 1, "inline_cache_ptr");
    miss_patches[miss_count] = encoder.code.items.len;
    miss_count += 1;
    try encoder.emitWord(0xB4000000 | @as(u32, 17)); // CBZ X17, MISS
    try emitLoadCtxField(encoder, 1, 1, "inline_cache_len");
    try encoder.emitMovImm(2, @intCast(ic_index), true);
    try encoder.emitCmpReg(1, 2, true); // CMP X1, X2
    miss_patches[miss_count] = encoder.code.items.len;
    miss_count += 1;
    try encoder.emitWord(0x54000000 | 0x9); // B.LS MISS (unsigned)
    if (ic_index > 0) {
        try encoder.emitMovImm(1, @intCast(ic_index * entry_size), true);
        try encoder.emitAddReg(17, 17, 1, true); // X17 = entry
    }

    // Devirtualized guard (346c): when the slow path has armed
    // devirt_slot, one key compare against that slot replaces the
    // scan below. A guard hit counts one devirt hit and one IC
    // hit and joins the shared hit tail after its IC count; any
    // mismatch falls through to the scan.
    var devirt_to_scan: [2]usize = undefined;
    {
        const devirt_off: u12 = @intCast(@offsetOf(jit.InlineCacheEntry, "devirt_slot"));
        try emitAddImm12(encoder, 1, 17, devirt_off);
        try emitLdar32(encoder, 1, 1); // W1 = devirt_slot (acquire)
        try encoder.emitWord(0x31000000 | (@as(u32, 1) << 10) | (@as(u32, 1) << 5) | 31); // CMN W1, #1
        devirt_to_scan[0] = encoder.code.items.len;
        try encoder.emitWord(0x54000000 | 0x0); // B.EQ SCAN (disarmed)
        try encoder.emitMovImm(2, @intCast(slot_size), false); // W2 = slot size
        try encoder.emitWord(0x9B007C00 | (@as(u32, 2) << 16) | (@as(u32, 1) << 5) | 2); // MUL X2, X1, X2
        try encoder.emitAddReg(2, 17, 2, true); // X2 = slot base
        try emitLdar32(encoder, 3, 2); // W3 = slot key (acquire)
        try encoder.emitCmpReg(3, 16, false); // CMP W3, W16
        devirt_to_scan[1] = encoder.code.items.len;
        try encoder.emitWord(0x54000000 | 0x1); // B.NE SCAN
        try encoder.emitLdrOffset(17, 2, ptr_off, true); // X17 = callee_ptr
        miss_patches[miss_count] = encoder.code.items.len;
        miss_count += 1;
        try encoder.emitWord(0xB4000000 | @as(u32, 17)); // CBZ X17, MISS
        try emitCountMetric(encoder, "metric_devirt_hits_ptr");
        try emitCountMetric(encoder, "metric_ic_hits_ptr");
    }
    const devirt_hit_b = encoder.code.items.len;
    try encoder.emitWord(0x14000000); // B HIT_TAIL_JOIN

    // Polymorphic scan: the first slot whose key matches wins.
    const scan_pos = encoder.code.items.len;
    for (devirt_to_scan) |p| patchCondForward(encoder, p, scan_pos);
    var slot_hit_b: [4]usize = undefined;
    for (0..4) |s| {
        const disp: u12 = @intCast(s * slot_size);
        if (s == 0) {
            try emitLdar32(encoder, 1, 17); // W1 = slot key (acquire)
        } else {
            try emitAddImm12(encoder, 1, 17, disp);
            try emitLdar32(encoder, 1, 1); // W1 = slot key (acquire)
        }
        try encoder.emitCmpReg(1, 16, false); // CMP W1, W16
        const bne_pos = encoder.code.items.len;
        try encoder.emitWord(0x54000000 | 0x1); // B.NE next slot
        slot_hit_b[s] = encoder.code.items.len;
        try encoder.emitWord(0x14000000); // B slot hit block
        patchCondForward(encoder, bne_pos, encoder.code.items.len);
    }
    const scan_miss_b = encoder.code.items.len;
    try encoder.emitWord(0x14000000); // B MISS

    // Per-slot hit blocks: load the target, refuse an empty slot,
    // and join the shared IC count.
    var slot_count_b: [4]usize = undefined;
    for (0..4) |s| {
        patchPicBranch(encoder, slot_hit_b[s], encoder.code.items.len);
        const disp: u12 = @intCast(s * slot_size);
        if (s == 0) {
            try encoder.emitLdrOffset(17, 17, ptr_off, true);
        } else {
            try emitAddImm12(encoder, 1, 17, disp);
            try encoder.emitLdrOffset(17, 1, ptr_off, true);
        }
        miss_patches[miss_count] = encoder.code.items.len;
        miss_count += 1;
        try encoder.emitWord(0xB4000000 | @as(u32, 17)); // CBZ X17, MISS
        slot_count_b[s] = encoder.code.items.len;
        try encoder.emitWord(0x14000000); // B COUNT_IC
    }

    // Shared hit tail: count one IC hit, then leave through the
    // branch the caller patches. The devirt guard's branch lands
    // here, past the IC count it already performed itself.
    const count_ic_pos = encoder.code.items.len;
    for (slot_count_b) |p| patchPicBranch(encoder, p, count_ic_pos);
    try emitCountMetric(encoder, "metric_ic_hits_ptr");
    patchPicBranch(encoder, devirt_hit_b, encoder.code.items.len);
    const hit_b = encoder.code.items.len;
    try encoder.emitWord(0x14000000); // B HIT (patched by caller)

    // MISS: fall through to the caller's slow-path sequence.
    const miss_pos = encoder.code.items.len;
    patchPicBranch(encoder, scan_miss_b, miss_pos);
    for (miss_patches[0..miss_count]) |p| patchCondForward(encoder, p, miss_pos);
    return hit_b;
}
