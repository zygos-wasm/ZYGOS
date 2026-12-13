//! Inline PIC check emission for call_ref sites (346a), including
//! the devirtualized monomorphic guard (346c). Extracted from
//! emit_gc_eh.zig; the shared call arm there delegates here and a
//! miss falls through to the slow-path helper sequence it emits
//! right after this check.

const std = @import("std");
const jit = @import("../../jit_impl.zig");
const JitContext = jit.JitContext;
const X64Reg = jit.X64Reg;
const X64Encoder = @import("encoder.zig").X64Encoder;

fn emitPop(self: *X64Encoder, reg: u8) !void {
    if (reg >= 8) try self.emit(0x41);
    try self.emit(0x58 + @as(u8, reg & 7));
}

/// Emits the inline PIC check for one call_ref site whose operands
/// the caller has just pushed (funcref first, then arg0 when the
/// callee takes arguments). Returns the imm32 position of the hit
/// jump; the caller patches it to land just past its slow-path
/// helper call, with the target pointer in r11.
pub fn emitCallRefPicCheck(self: *X64Encoder, ic_index: u32, has_index: bool, ctx_off: i32) !usize {
    // 346a: inline PIC check for call_ref sites, mirroring the
    // call_indirect check in emit_control.zig. The funcref was
    // just pushed (under the arg0 slot when one is present), so
    // the check reads it back from the stack and does not
    // depend on which register holds it. A slot matches when
    // its stored key equals the callee's store address; slots
    // are keyed by their code pointer (null = empty), so store
    // address 0 caches like any other target. A hit counts one
    // IC hit, stashes arg0 exactly like the slow path below and
    // jumps past the helper call with the target pointer
    // already in r11. A miss falls through to the helper
    // sequence right after this block. Reads are lock-free like
    // the call_indirect check: population stores the pointer
    // first and the key last with release ordering
    // (updatePicSlot), so a visible key always pairs with a
    // visible pointer.
    var pic_slow_patches: [7]usize = undefined;
    var pic_slow_count: usize = 0;
    var pic_hit_patches: [4]usize = undefined;
    var pic_hit_jump: usize = 0;
    var pic_hit_tail_patch: usize = 0;
    const entry_size: i32 = @intCast(@sizeOf(jit.InlineCacheEntry));
    const slot_size: i32 = @intCast(@sizeOf(jit.InlineCacheTarget));
    try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.rbp), ctx_off, true);
    try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.r11), @intCast(@offsetOf(JitContext, "inline_cache_ptr")), true);
    try self.emitSlice(&[_]u8{ 0x4D, 0x85, 0xD2 }); // test r10, r10
    try self.emitSlice(&[_]u8{ 0x0F, 0x84 });
    pic_slow_patches[pic_slow_count] = self.code.items.len;
    pic_slow_count += 1;
    try self.emitImm32(0);
    try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rax), @backingInt(X64Reg.r11), @intCast(@offsetOf(JitContext, "inline_cache_len")), true);
    try self.emitMovImm(@backingInt(X64Reg.r11), @intCast(ic_index), 64);
    try self.emitSlice(&[_]u8{ 0x4C, 0x39, 0xD8 }); // cmp rax, r11
    try self.emitSlice(&[_]u8{ 0x0F, 0x86 });
    pic_slow_patches[pic_slow_count] = self.code.items.len;
    pic_slow_count += 1;
    try self.emitImm32(0);
    if (ic_index > 0) {
        const off: i32 = @as(i32, @intCast(ic_index)) * entry_size;
        if (off <= 127) {
            try self.emitSlice(&[_]u8{ 0x49, 0x83, 0xC2, @intCast(off) }); // add r10, imm8
        } else {
            try self.emitSlice(&[_]u8{ 0x49, 0x81, 0xC2 });
            try self.emitImm32(off);
        }
    }
    const ref_off: i32 = if (has_index) 8 else 0;
    try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rax), @backingInt(X64Reg.rsp), ref_off, false);
    // 346c: devirtualized guard, the monomorphic
    // specialization of the PIC scan below. When the slow
    // path has armed devirt_slot (the site has only ever
    // resolved the target in that slot), one key compare
    // against that slot replaces the 4-slot scan. A guard
    // hit counts one devirt hit and one IC hit -- the guard
    // is the monomorphic form of this same cache -- and
    // joins the shared hit tail just after its IC count.
    // Any mismatch falls through to the scan; the slow
    // path disarms the guard when a second target
    // populates the entry.
    {
        const devirt_off: i32 = @intCast(@offsetOf(jit.InlineCacheEntry, "devirt_slot"));
        var devirt_pic_patches: [3]usize = undefined;
        try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.r10), devirt_off, false);
        try self.emitSlice(&[_]u8{ 0x41, 0x83, 0xFB, 0xFF }); // cmp r11d, -1
        try self.emitSlice(&[_]u8{ 0x0F, 0x84 });
        devirt_pic_patches[0] = self.code.items.len;
        try self.emitImm32(0);
        try self.emitSlice(&[_]u8{ 0x4D, 0x6B, 0xDB, 0x18 }); // imul r11, r11, 24
        try self.emitMemOpSib(&[_]u8{0x39}, @backingInt(X64Reg.rax), @backingInt(X64Reg.r10), @backingInt(X64Reg.r11), 0, 0, false);
        try self.emitSlice(&[_]u8{ 0x0F, 0x85 });
        devirt_pic_patches[1] = self.code.items.len;
        try self.emitImm32(0);
        try self.emitMemOpSib(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.r10), @backingInt(X64Reg.r11), 0, 8, true);
        try self.emitSlice(&[_]u8{ 0x4D, 0x85, 0xDB }); // test r11, r11
        try self.emitSlice(&[_]u8{ 0x0F, 0x84 });
        devirt_pic_patches[2] = self.code.items.len;
        try self.emitImm32(0);
        try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rax), @backingInt(X64Reg.rbp), ctx_off, true);
        try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rax), @backingInt(X64Reg.rax), @intCast(@offsetOf(JitContext, "metric_devirt_hits_ptr")), true);
        try self.emitSlice(&[_]u8{ 0x48, 0x85, 0xC0, 0x74, 0x04, 0xF0, 0x48, 0xFF, 0x00 }); // test rax, rax; jz +4; lock inc qword [rax]
        try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rax), @backingInt(X64Reg.rbp), ctx_off, true);
        try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rax), @backingInt(X64Reg.rax), @intCast(@offsetOf(JitContext, "metric_ic_hits_ptr")), true);
        try self.emitSlice(&[_]u8{ 0x48, 0x85, 0xC0, 0x74, 0x04, 0xF0, 0x48, 0xFF, 0x00 }); // test rax, rax; jz +4; lock inc qword [rax]
        try self.emit(0xE9);
        pic_hit_tail_patch = self.code.items.len;
        try self.emitImm32(0);
        for (devirt_pic_patches) |p| {
            const rel: i32 = @as(i32, @intCast(self.code.items.len)) - @as(i32, @intCast(p + 4));
            std.mem.writeInt(i32, self.code.items[p..][0..4], rel, .little);
        }
    }
    var je_patches: [4]usize = undefined;
    for (0..4) |s| {
        const disp: i32 = @as(i32, @intCast(s)) * slot_size;
        try self.emitMemOp(&[_]u8{0x39}, @backingInt(X64Reg.rax), @backingInt(X64Reg.r10), disp, false);
        try self.emit(0x74);
        je_patches[s] = self.code.items.len;
        try self.emit(0);
    }
    try self.emit(0xE9);
    pic_slow_patches[pic_slow_count] = self.code.items.len;
    pic_slow_count += 1;
    try self.emitImm32(0);
    for (0..4) |s| {
        const disp: i32 = @as(i32, @intCast(s)) * slot_size;
        const rel: i32 = @as(i32, @intCast(self.code.items.len)) - @as(i32, @intCast(je_patches[s] + 1));
        self.code.items[je_patches[s]] = @intCast(rel);
        try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.r10), disp + 8, true);
        try self.emitSlice(&[_]u8{ 0x4D, 0x85, 0xDB }); // test r11, r11
        try self.emitSlice(&[_]u8{ 0x0F, 0x84 });
        pic_slow_patches[pic_slow_count] = self.code.items.len;
        pic_slow_count += 1;
        try self.emitImm32(0);
        try self.emit(0xEB);
        pic_hit_patches[s] = self.code.items.len;
        try self.emit(0);
    }
    for (0..4) |s| {
        const rel: i32 = @as(i32, @intCast(self.code.items.len)) - @as(i32, @intCast(pic_hit_patches[s] + 1));
        self.code.items[pic_hit_patches[s]] = @intCast(rel);
    }
    try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rax), @backingInt(X64Reg.rbp), ctx_off, true);
    try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rax), @backingInt(X64Reg.rax), @intCast(@offsetOf(JitContext, "metric_ic_hits_ptr")), true);
    try self.emitSlice(&[_]u8{ 0x48, 0x85, 0xC0, 0x74, 0x04, 0xF0, 0x48, 0xFF, 0x00 }); // test rax, rax; jz +4; lock inc qword [rax]
    {
        // The devirt guard's hit jump lands here, past
        // the IC count it already performed itself.
        const rel: i32 = @as(i32, @intCast(self.code.items.len)) - @as(i32, @intCast(pic_hit_tail_patch + 4));
        std.mem.writeInt(i32, self.code.items[pic_hit_tail_patch..][0..4], rel, .little);
    }
    if (has_index) {
        try emitPop(self, @backingInt(X64Reg.rax));
        try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rbp), ctx_off, true);
        try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.rax), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "indirect_arg0")), true);
    }
    try emitPop(self, @backingInt(X64Reg.rax));
    try self.emit(0xE9);
    pic_hit_jump = self.code.items.len;
    try self.emitImm32(0);
    for (pic_slow_patches[0..pic_slow_count]) |p| {
        const rel: i32 = @as(i32, @intCast(self.code.items.len)) - @as(i32, @intCast(p + 4));
        std.mem.writeInt(i32, self.code.items[p..][0..4], rel, .little);
    }
    return pic_hit_jump;
}
