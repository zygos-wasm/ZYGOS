const std = @import("std");
const builtin = @import("builtin");
const jit = @import("../../jit_impl.zig");
const MachInstr = jit.MachInstr;
const X64Reg = jit.X64Reg;
const JitContext = jit.JitContext;
const X64Encoder = @import("encoder.zig").X64Encoder;
const emit_call_ref_pic = @import("emit_call_ref_pic.zig");
const stack_fx = @import("../stack_switching_fx.zig");
const gc_sp = @import("../gc_statepoints.zig");
const runtime_helpers = @import("../runtime_helpers.zig");

fn emitCallR11(self: *X64Encoder, target_ptr: usize, extra_stack: u8) !void {
    const is_win = (builtin.os.tag == .windows);
    const alloc: u8 = if (is_win) @max(32, extra_stack) else extra_stack;
    if (alloc > 0) try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, alloc });
    try self.emitMovImm(@backingInt(X64Reg.r11), @intCast(target_ptr), 64);
    try self.emitRex(false, 0, 0, @backingInt(X64Reg.r11));
    try self.emit(0xFF);
    try self.emitModRM(3, 2, @backingInt(X64Reg.r11) & 7);
    if (alloc > 0) try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, alloc });
}

fn emitPush(self: *X64Encoder, reg: u8) !void {
    if (reg >= 8) try self.emit(0x41);
    try self.emit(0x50 + @as(u8, reg & 7));
}

fn emitPop(self: *X64Encoder, reg: u8) !void {
    if (reg >= 8) try self.emit(0x41);
    try self.emit(0x58 + @as(u8, reg & 7));
}

fn emitPopFrame(self: *X64Encoder) !void {
    try self.emitSlice(&[_]u8{ 0x48, 0x89, 0xEC }); // mov rsp, rbp
    var i: usize = self.used_callee_saved.len;
    while (i > 0) {
        i -= 1;
        const reg = self.used_callee_saved[i];
        if (reg >= 8) try self.emit(0x41);
        try self.emit(0x58 + @as(u8, reg & 7));
    }
    try self.emit(0x5D); // pop rbp
}

fn cArgReg(idx: usize) u8 {
    if (builtin.os.tag == .windows) {
        return switch (idx) {
            0 => @backingInt(X64Reg.rcx),
            1 => @backingInt(X64Reg.rdx),
            2 => @backingInt(X64Reg.r8),
            3 => @backingInt(X64Reg.r9),
            else => unreachable,
        };
    }
    return switch (idx) {
        0 => @backingInt(X64Reg.rdi),
        1 => @backingInt(X64Reg.rsi),
        2 => @backingInt(X64Reg.rdx),
        3 => @backingInt(X64Reg.rcx),
        4 => @backingInt(X64Reg.r8),
        else => unreachable,
    };
}

/// Copies the current instruction's per-site root list for a new
/// statepoint site. The list is owned by the liveness map, which
/// is freed at the end of the compilation, so the site takes its
/// own copy; an empty list stays empty, the marker for "use the
/// function's shared root list" at registration time.
fn dupeCurrentRoots(self: *X64Encoder) ![]const gc_sp.GcRootLocation {
    if (self.current_gc_roots.len == 0) return &.{};
    return try self.allocator.dupe(gc_sp.GcRootLocation, self.current_gc_roots);
}

/// Emits the GC safepoint poll (GC Phase 3.2). The selector
/// already places an epoch_check at every function entry and loop
/// header; this check rides on it. Contract: r11 holds the Store
/// on entry and still holds it on exit; the fast path clobbers
/// only r10. When the heap's stop-the-world pause word is set, the
/// volatile allocatable registers are saved, jit_gc_safepoint_poll
/// is called with the context (it parks this thread until the
/// collection resumes the world), the registers are restored and
/// r11 is reloaded. Emitted on every tier: a long-running loop
/// that never allocates or calls had no way to observe a
/// collection request before this check existed.
pub fn emitGcPollCheck(self: *X64Encoder) !void {
    const StoreT = @typeInfo(@FieldType(JitContext, "store")).pointer.child;
    const HeapT = @FieldType(StoreT, "gc_heap");
    const StwT = @FieldType(HeapT, "stw_sync");
    const pause_off: i32 = @intCast(@offsetOf(StoreT, "gc_heap") + @offsetOf(HeapT, "stw_sync") + @offsetOf(StwT, "pause_word"));
    const r10 = @backingInt(X64Reg.r10);
    const r11 = @backingInt(X64Reg.r11);
    try self.emitMemOp(&[_]u8{0x8B}, r10, r11, pause_off, false); // mov r10d, [r11+pause_off]
    try self.emitSlice(&[_]u8{ 0x45, 0x85, 0xD2 }); // test r10d, r10d
    try self.emitSlice(&[_]u8{ 0x0F, 0x84 }); // jz done
    const jz_patch = self.code.items.len;
    try self.emitImm32(0);
    // Slow path: park this thread until the collection finishes.
    try self.emitMemOp(&[_]u8{0x8B}, r10, self.contextBaseReg(), self.contextOffset(), true); // mov r10, [ctxbase+ctxoff]
    const is_win = (builtin.os.tag == .windows);
    const saved = if (is_win) [_]u8{ 0, 1, 2, 8 } else [_]u8{ 0, 1, 2, 6, 7, 8 };
    for (saved) |reg| try emitPush(self, reg);
    try self.emitMovRegReg(cArgReg(0), r10, 64);
    try emitCallR11(self, @intFromPtr(&runtime_helpers.jit_gc_safepoint_poll), 0);
    var i: usize = saved.len;
    while (i > 0) {
        i -= 1;
        try emitPop(self, saved[i]);
    }
    try self.emitMemOp(&[_]u8{0x8B}, r11, self.contextBaseReg(), self.contextOffset(), true); // mov r11, [ctxbase+ctxoff]
    try self.emitMemOp(&[_]u8{0x8B}, r11, r11, @intCast(@offsetOf(JitContext, "store")), true); // mov r11, [r11] (the Store)
    const done = self.code.items.len;
    std.mem.writeInt(i32, self.code.items[jz_patch..][0..4], @intCast(done - (jz_patch + 4)), .little);
}

/// Emits the register capture for an optimized-tier allocation
/// site (GC Phase 3.2): the allocatable register file is stored
/// into the JitContext capture area, indexed by hardware register
/// number, and the capture is marked active. The frame publication
/// rebuilds the register view of the innermost frame from it, so
/// the site's per-site root list may name register locations.
/// This must be emitted BEFORE the helper call sequence shuffles
/// the argument registers: the values the collector needs are the
/// ones live at the site, not the call's arguments. r10 holds the
/// context pointer during the sequence and r11 the active flag;
/// both are scratch at this point of the call sequence (the same
/// assumption the mailbox makes). The baseline tier never sets
/// gc_capture_regs and emits nothing.
fn emitGcRegisterCapture(self: *X64Encoder, ctx_off: i32) !void {
    if (!self.gc_capture_regs or self.is_leaf_no_frame) return;
    const r10 = @backingInt(X64Reg.r10);
    const r11 = @backingInt(X64Reg.r11);
    const rbp = @backingInt(X64Reg.rbp);
    const capture_off: i32 = @intCast(@offsetOf(JitContext, "gc_reg_capture"));
    try self.emitMemOp(&[_]u8{0x8B}, r10, rbp, ctx_off, true); // mov r10, [rbp+ctx_off]
    // The allocatable set of both register allocators; rsp and
    // rbp never hold a value, r9/r10/r11 are call scratch.
    const regs = [_]u8{ 0, 1, 2, 3, 6, 7, 8, 12, 13, 14, 15 };
    for (regs) |reg| {
        try self.emitMemOp(&[_]u8{0x89}, reg, r10, capture_off + @as(i32, reg) * 8, true);
    }
    try self.emitMovImm(r11, 1, 64);
    try self.emitMemOp(&[_]u8{0x89}, r11, r10, @intCast(@offsetOf(JitContext, "gc_capture_active")), true);
}

/// Emits the GC statepoint mailbox stores for an allocation helper
/// call site: the JitContext receives this site's statepoint id and the
/// current frame pointer, so the helper can publish the live frame to
/// the collector. r10 and r11 are dead at this point of the helper call
/// sequence (the context pointer is loaded into the first argument
/// register right after, and the call itself goes through r11 only
/// once it is reloaded by emitCallR11). Functions without a real frame
/// emit nothing; a function with no heap-typed local also emits
/// nothing, unless the current site carries its own root list (an
/// optimized-tier temporary can be a root where no local is).
fn emitStatepointMailbox(self: *X64Encoder, ctx_off: i32) !void {
    if (self.is_leaf_no_frame or (self.gc_root_count == 0 and self.current_gc_roots.len == 0)) return;
    const id = gc_sp.nextStatepointId();
    try self.gc_statepoints.append(.{ .id = id, .code_offset = @intCast(self.code.items.len), .roots = try dupeCurrentRoots(self) });
    const r10 = @backingInt(X64Reg.r10);
    const r11 = @backingInt(X64Reg.r11);
    const rbp = @backingInt(X64Reg.rbp);
    try self.emitMemOp(&[_]u8{0x8B}, r10, rbp, ctx_off, true);
    try self.emitMemOp(&[_]u8{0x89}, rbp, r10, @intCast(@offsetOf(JitContext, "gc_frame_ptr")), true);
    try self.emitMovImm(r11, @intCast(id), 64);
    try self.emitMemOp(&[_]u8{0x89}, r11, r10, @intCast(@offsetOf(JitContext, "gc_statepoint_id")), true);
}

/// Emits the caller-frame publication for one call site (GC Phase
/// 3.1): the generated code pushes this call site's statepoint id and
/// the current frame pointer onto the JitContext publication stack,
/// so a collection fired while the callee runs walks the caller frame
/// too. The call site gets its own statepoint. On the baseline tier
/// it registers with the function's whole root location list (the
/// roots of this JIT are per-function stack slots, so the list is
/// correct at every site of the function, only conservative); on the
/// optimized tiers it registers with the site's own liveness list
/// when the selector computed one (GC Phase 3.2). The sequence saves and restores
/// every register it uses, so it can sit anywhere in the call
/// sequence; it is stack-neutral. Returns the site id, or null when
/// the function publishes nothing (no frame, or no heap-typed local:
/// such a frame holds no root the chain could lose).
pub fn emitCallSitePush(self: *X64Encoder, ctx_off: i32) !?u64 {
    if (self.is_leaf_no_frame or (self.gc_root_count == 0 and self.current_gc_roots.len == 0)) return null;
    const id = gc_sp.nextStatepointId();
    try self.gc_statepoints.append(.{ .id = id, .code_offset = @intCast(self.code.items.len), .roots = try dupeCurrentRoots(self) });
    const rax = @backingInt(X64Reg.rax);
    const rcx = @backingInt(X64Reg.rcx);
    const r10 = @backingInt(X64Reg.r10);
    const r11 = @backingInt(X64Reg.r11);
    const rbp = @backingInt(X64Reg.rbp);
    const stack_off: i32 = @intCast(@offsetOf(JitContext, "gc_frame_stack"));
    const depth_off: i32 = @intCast(@offsetOf(JitContext, "gc_frame_depth"));
    const stack_cap: u8 = @intCast((@offsetOf(JitContext, "gc_frame_depth") - @offsetOf(JitContext, "gc_frame_stack")) / @sizeOf(gc_sp.GcFrameSlot));
    try emitPush(self, rax);
    try emitPush(self, rcx);
    try emitPush(self, r10);
    try emitPush(self, r11);
    try self.emitMemOp(&[_]u8{0x8B}, r10, rbp, ctx_off, true); // mov r10, [rbp+ctx_off]
    try self.emitMemOp(&[_]u8{0x8B}, r11, r10, depth_off, false); // mov r11d, [r10+depth_off]
    try self.emitSlice(&[_]u8{ 0x41, 0x83, 0xFB, stack_cap }); // cmp r11d, stack_cap
    try self.emitSlice(&[_]u8{ 0x0F, 0x83 }); // jae done
    const jae_patch = self.code.items.len;
    try self.emitImm32(0);
    try self.emitMovRegReg(rcx, r11, 64); // mov rcx, r11
    try self.emitSlice(&[_]u8{ 0x48, 0xD1, 0xE1 }); // shl rcx, 1
    try self.emitMemOpSib(&[_]u8{0x89}, rbp, r10, rcx, 3, stack_off + 8, true); // mov [r10+rcx*8+stack_off+8], rbp
    try self.emitMovImm(rax, @intCast(id), 64); // mov rax, id
    try self.emitMemOpSib(&[_]u8{0x89}, rax, r10, rcx, 3, stack_off, true); // mov [r10+rcx*8+stack_off], rax
    try self.emitSlice(&[_]u8{ 0x41, 0x83, 0xC3, 0x01 }); // add r11d, 1
    try self.emitMemOp(&[_]u8{0x89}, r11, r10, depth_off, false); // mov [r10+depth_off], r11d
    const done = self.code.items.len;
    std.mem.writeInt(i32, self.code.items[jae_patch..][0..4], @intCast(done - (jae_patch + 4)), .little);
    try emitPop(self, r11);
    try emitPop(self, r10);
    try emitPop(self, rcx);
    try emitPop(self, rax);
    return id;
}

/// Emits the return half of a call-site publication: pops the
/// publication stack when its top is exactly this call site's pair
/// (same statepoint id, same frame pointer). The check keeps the
/// pairing exact when the push found the stack full (nothing was
/// pushed, so nothing is popped) and when an inner publication is
/// still on the stack above this frame's pair. Like the push, the
/// sequence saves and restores every register it uses -- including
/// rax, which holds the call's result here -- and is stack-neutral.
pub fn emitCallSitePop(self: *X64Encoder, ctx_off: i32, id: u64) !void {
    const rax = @backingInt(X64Reg.rax);
    const rcx = @backingInt(X64Reg.rcx);
    const r10 = @backingInt(X64Reg.r10);
    const r11 = @backingInt(X64Reg.r11);
    const rbp = @backingInt(X64Reg.rbp);
    const stack_off: i32 = @intCast(@offsetOf(JitContext, "gc_frame_stack"));
    const depth_off: i32 = @intCast(@offsetOf(JitContext, "gc_frame_depth"));
    try emitPush(self, rax);
    try emitPush(self, rcx);
    try emitPush(self, r10);
    try emitPush(self, r11);
    try self.emitMemOp(&[_]u8{0x8B}, r10, rbp, ctx_off, true); // mov r10, [rbp+ctx_off]
    try self.emitMemOp(&[_]u8{0x8B}, r11, r10, depth_off, false); // mov r11d, [r10+depth_off]
    try self.emitSlice(&[_]u8{ 0x45, 0x85, 0xDB }); // test r11d, r11d
    try self.emitSlice(&[_]u8{ 0x0F, 0x84 }); // jz done
    const jz_patch = self.code.items.len;
    try self.emitImm32(0);
    try self.emitSlice(&[_]u8{ 0x41, 0x83, 0xEB, 0x01 }); // sub r11d, 1 (top index)
    try self.emitMovRegReg(rcx, r11, 64); // mov rcx, r11
    try self.emitSlice(&[_]u8{ 0x48, 0xD1, 0xE1 }); // shl rcx, 1
    try self.emitMemOpSib(&[_]u8{0x8B}, rax, r10, rcx, 3, stack_off, true); // mov rax, [r10+rcx*8+stack_off]
    try self.emitMovImm(r11, @intCast(id), 64); // mov r11, id
    try self.emitSlice(&[_]u8{ 0x4C, 0x39, 0xD8 }); // cmp rax, r11
    try self.emitSlice(&[_]u8{ 0x0F, 0x85 }); // jne done
    const jne_id_patch = self.code.items.len;
    try self.emitImm32(0);
    try self.emitMemOpSib(&[_]u8{0x8B}, rax, r10, rcx, 3, stack_off + 8, true); // mov rax, [r10+rcx*8+stack_off+8]
    try self.emitSlice(&[_]u8{ 0x48, 0x39, 0xE8 }); // cmp rax, rbp
    try self.emitSlice(&[_]u8{ 0x0F, 0x85 }); // jne done
    const jne_fp_patch = self.code.items.len;
    try self.emitImm32(0);
    try self.emitMemOp(&[_]u8{0x8B}, r11, r10, depth_off, false); // mov r11d, [r10+depth_off]
    try self.emitSlice(&[_]u8{ 0x41, 0x83, 0xEB, 0x01 }); // sub r11d, 1
    try self.emitMemOp(&[_]u8{0x89}, r11, r10, depth_off, false); // mov [r10+depth_off], r11d
    const done = self.code.items.len;
    for ([_]usize{ jz_patch, jne_id_patch, jne_fp_patch }) |patch| {
        std.mem.writeInt(i32, self.code.items[patch..][0..4], @intCast(done - (patch + 4)), .little);
    }
    try emitPop(self, r11);
    try emitPop(self, r10);
    try emitPop(self, rcx);
    try emitPop(self, rax);
}

fn emitJmpLabel(self: *X64Encoder, label_id: u32) !void {
    try self.emit(0xE9);
    try self.jump_patches.append(.{
        .patch_pos = self.code.items.len,
        .target_label = label_id,
    });
    try self.emitImm32(0);
}

fn loadIndirectExtraArgs(self: *X64Encoder, scale: u2, stack_sub_for_win: bool) !void {
    // Expects r10 = JitContext*
    if (scale == 0) return;
    const is_win = (builtin.os.tag == .windows);
    const off1: i32 = @intCast(@offsetOf(JitContext, "extra_call_args") + 8);
    const off2: i32 = @intCast(@offsetOf(JitContext, "extra_call_args") + 16);
    const off3: i32 = @intCast(@offsetOf(JitContext, "extra_call_args") + 24);
    if (is_win) {
        if (scale >= 1) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r8), @backingInt(X64Reg.r10), off1, true);
        if (scale >= 2) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r9), @backingInt(X64Reg.r10), off2, true);
        if (scale >= 3 and stack_sub_for_win) {
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rax), @backingInt(X64Reg.r10), off3, true);
            try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.rax), @backingInt(X64Reg.rsp), 32, true);
        }
    } else {
        if (scale >= 1) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rdx), @backingInt(X64Reg.r10), off1, true);
        if (scale >= 2) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rcx), @backingInt(X64Reg.r10), off2, true);
        if (scale >= 3) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r8), @backingInt(X64Reg.r10), off3, true);
    }
}

fn emitInlineCardWriteBarrierX64(self: *X64Encoder, ctx_off: i32) !void {
    const rax = @backingInt(X64Reg.rax);
    const r10 = @backingInt(X64Reg.r10);
    const r11 = @backingInt(X64Reg.r11);

    try self.emitSlice(&[_]u8{ 0x48, 0x85, 0xC0, 0x74, 0x00 }); // test rax, rax; jz skip
    const jz_addr = self.code.items.len - 1;

    try self.emitMemOp(&[_]u8{0x8B}, r11, self.contextBaseReg(), ctx_off, true);
    try self.emitMemOp(&[_]u8{0x8B}, r10, r11, @intCast(@offsetOf(JitContext, "card_table_cards_ptr")), true);
    try self.emitSlice(&[_]u8{ 0x4D, 0x85, 0xD2, 0x74, 0x00 }); // test r10, r10; jz skip
    const jz_ptr = self.code.items.len - 1;

    try self.emitMemOp(&[_]u8{0x2B}, rax, r11, @intCast(@offsetOf(JitContext, "card_table_heap_base")), true);
    try self.emitSlice(&[_]u8{ 0x72, 0x00 }); // jb skip
    const jb_base = self.code.items.len - 1;

    try self.emitSlice(&[_]u8{ 0x48, 0xC1, 0xE8, 0x09 }); // shr rax, 9
    try self.emitMemOp(&[_]u8{0x3B}, rax, r11, @intCast(@offsetOf(JitContext, "card_table_cards_len")), true);
    try self.emitSlice(&[_]u8{ 0x73, 0x00 }); // jae skip
    const jae_len = self.code.items.len - 1;

    try self.emitSlice(&[_]u8{ 0x41, 0xC6, 0x04, 0x02, 0x01 }); // mov byte ptr [r10 + rax], 1

    const skip = self.code.items.len;
    for ([_]usize{ jz_addr, jz_ptr, jb_base, jae_len }) |p| {
        self.code.items[p] = @intCast(skip - (p + 1));
    }
}

pub fn encodeGcEhOrTailCall(self: *X64Encoder, instr: MachInstr) !bool {
    const is_win = (builtin.os.tag == .windows);
    const ctx_off = self.contextOffset();
    switch (instr.kind) {
        .tail_call_direct => {
            const param_count = instr.imm;
            if (param_count >= 1) try emitPush(self, instr.rn);
            if (param_count >= 2) try emitPush(self, instr.rm);
            if (param_count >= 2) try emitPop(self, cArgReg(2));
            if (param_count >= 1) try emitPop(self, cArgReg(1));
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rbp), ctx_off, true);
            if (is_win and param_count >= 4) {
                if (param_count >= 3) {
                    try self.emitMemOp(&[_]u8{0x8B}, cArgReg(3), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 16), true);
                }
                const stack_alloc: u8 = 64;
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, stack_alloc });
                const max_p: usize = @min(@as(usize, @intCast(param_count)), 6);
                var pi: usize = 3;
                while (pi < max_p) : (pi += 1) {
                    const off: i32 = @intCast(@offsetOf(JitContext, "extra_call_args") + pi * 8);
                    try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.r10), off, true);
                    try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r11), @backingInt(X64Reg.rsp), @intCast(32 + (pi - 3) * 8), true);
                }
                try self.emitMovRegReg(cArgReg(0), @backingInt(X64Reg.r10), 64);
                // This path makes a real call with this frame still
                // live (the frame is only popped after the callee
                // returns), so it publishes the caller frame like any
                // other call site (GC Phase 3.1).
                const gc_site = try emitCallSitePush(self, ctx_off);
                try self.emit(0xE8);
                try self.call_patches.append(.{
                    .patch_pos = self.code.items.len,
                    .target_func_idx = instr.jump_target,
                });
                try self.emitImm32(0);
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, stack_alloc });
                if (gc_site) |site_id| try emitCallSitePop(self, ctx_off, site_id);
                try emitPopFrame(self);
                try self.emit(0xC3);
            } else {
                if (param_count >= 3) {
                    try self.emitMemOp(&[_]u8{0x8B}, cArgReg(3), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 16), true);
                }
                if (!is_win and param_count >= 4) {
                    try self.emitMemOp(&[_]u8{0x8B}, cArgReg(4), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 24), true);
                }
                if (!is_win and param_count >= 5) {
                    try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r9), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 32), true);
                }
                try self.emitMovRegReg(cArgReg(0), @backingInt(X64Reg.r10), 64);
                try emitPopFrame(self);
                try self.emit(0xE9);
                try self.call_patches.append(.{
                    .patch_pos = self.code.items.len,
                    .target_func_idx = instr.jump_target,
                });
                try self.emitImm32(0);
            }
        },
        .tail_call_indirect_ic, .call_ref_helper, .tail_call_ref_helper => {
            const is_tail = (instr.kind != .call_ref_helper) and !(is_win and instr.scale >= 3);
            const is_ic = (instr.kind == .tail_call_indirect_ic);
            // The publication spans the whole sequence (GC Phase
            // 3.1): the slow-path helper below may itself invoke the
            // target through the interpreter when no native code
            // exists for it, and the final call runs native code --
            // this frame is suspended across both.
            const gc_site = try emitCallSitePush(self, ctx_off);
            try emitPush(self, instr.rn);
            if (instr.has_index) try emitPush(self, instr.rm);
            // 346a/346c: inline PIC check for call_ref sites,
            // emitted by emit_call_ref_pic.zig; a miss falls through
            // to the helper sequence right after this call.
            var pic_hit_jump: usize = 0;
            if (!is_ic) {
                pic_hit_jump = try emit_call_ref_pic.emitCallRefPicCheck(self, instr.jump_target, instr.has_index, ctx_off);
            }
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rbp), ctx_off, true);
            if (instr.has_index) {
                try emitPop(self, @backingInt(X64Reg.r11));
                try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r11), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "indirect_arg0")), true);
            }
            try emitPop(self, cArgReg(2));
            if (is_ic) {
                const expected_type: u32 = @truncate(@as(u64, @bitCast(instr.imm)));
                const type_and_ic = (@as(u64, expected_type) << 32) | instr.jump_target;
                try self.emitMovImm(cArgReg(1), @bitCast(type_and_ic), 64);
                try self.emitMovImm(cArgReg(3), 0, 64);
                try self.emitMovRegReg(cArgReg(0), @backingInt(X64Reg.r10), 64);
                try emitCallR11(self, @intFromPtr(&jit.jitCallIndirectSlowPathHelper), 0);
            } else {
                const expected_type: u32 = @truncate(@as(u64, @bitCast(instr.imm)));
                const type_and_ic = (@as(u64, expected_type) << 32) | instr.jump_target;
                try self.emitMovImm(cArgReg(1), @bitCast(type_and_ic), 64);
                try self.emitMovRegReg(cArgReg(0), @backingInt(X64Reg.r10), 64);
                try emitCallR11(self, @intFromPtr(&jit.jitCallRefSlowPathHelperIc), 0);
            }
            try self.emitMovRegReg(@backingInt(X64Reg.r11), @backingInt(X64Reg.rax), 64);
            if (!is_ic) {
                // PIC hit landing pad: the inline check's hit jump
                // lands here with the target pointer already in r11.
                const rel: i32 = @as(i32, @intCast(self.code.items.len)) - @as(i32, @intCast(pic_hit_jump + 4));
                std.mem.writeInt(i32, self.code.items[pic_hit_jump..][0..4], rel, .little);
            }
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rbp), ctx_off, true);
            const stack_alloc: u8 = if (!is_tail and is_win) (if (instr.scale >= 3) 48 else 32) else 0;
            if (stack_alloc > 0) try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, stack_alloc });
            if (instr.has_index) {
                try self.emitMemOp(&[_]u8{0x8B}, cArgReg(1), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "indirect_arg0")), true);
                try loadIndirectExtraArgs(self, instr.scale, !is_tail);
            }
            try self.emitMovRegReg(cArgReg(0), @backingInt(X64Reg.r10), 64);
            try self.emitSlice(&[_]u8{ 0x0F, 0xAE, 0xE8 }); // lfence
            if (is_tail) {
                // The frame is destroyed by the transfer, so the
                // publication ends here; only the helper window above
                // needed it.
                if (gc_site) |site_id| try emitCallSitePop(self, ctx_off, site_id);
                try emitPopFrame(self);
                try self.emitSlice(&[_]u8{ 0x41, 0xFF, 0xE3 }); // jmp r11
            } else {
                try self.emitSlice(&[_]u8{ 0x41, 0xFF, 0xD3 }); // call r11
                if (stack_alloc > 0) try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, stack_alloc });
                if (gc_site) |site_id| try emitCallSitePop(self, ctx_off, site_id);
                if (instr.kind != .call_ref_helper) {
                    try emitPopFrame(self);
                    try self.emit(0xC3);
                } else if (instr.op_size == 1 and instr.rd != @backingInt(X64Reg.rax)) {
                    try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
                }
            }
        },
        .throw_exception_helper => {
            if (instr.jump_target != 0) {
                try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.rbp), ctx_off, true);
                try self.emitMovImm(@backingInt(X64Reg.r10), instr.imm, 64);
                try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r10), @backingInt(X64Reg.r11), @intCast(@offsetOf(JitContext, "active_exception_tag")), true);
                try emitJmpLabel(self, instr.jump_target - 1);
            } else {
                try self.emitMemOp(&[_]u8{0x8B}, cArgReg(0), @backingInt(X64Reg.rbp), ctx_off, true);
                try self.emitMovImm(cArgReg(1), instr.imm, 64);
                try emitCallR11(self, @intFromPtr(&jit.jit_throw_exception), 0);
                try emitJmpLabel(self, 0xFFFFFFFE);
            }
        },
        .rethrow_exception_helper => {
            if (instr.jump_target != 0) {
                try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.rbp), ctx_off, true);
                try self.emitMovImm(@backingInt(X64Reg.r10), 1, 64);
                try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r10), @backingInt(X64Reg.r11), @intCast(@offsetOf(JitContext, "exception_pending")), true);
                try emitJmpLabel(self, instr.jump_target - 1);
            } else {
                try self.emitMemOp(&[_]u8{0x8B}, cArgReg(0), @backingInt(X64Reg.rbp), ctx_off, true);
                try self.emitMemOp(&[_]u8{0x8B}, cArgReg(1), cArgReg(0), @intCast(@offsetOf(JitContext, "active_exception_tag")), true);
                try emitCallR11(self, @intFromPtr(&jit.jit_throw_exception), 0);
                try emitJmpLabel(self, 0xFFFFFFFE);
            }
        },
        .try_begin_helper, .try_end_helper => {
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.rbp), ctx_off, true);
            const off: i32 = @intCast(@offsetOf(JitContext, "try_depth"));
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rax), @backingInt(X64Reg.r11), off, false);
            if (instr.kind == .try_begin_helper) {
                try self.emitSlice(&[_]u8{ 0x83, 0xC0, 0x01 }); // add eax, 1
            } else {
                try self.emitSlice(&[_]u8{ 0x83, 0xE8, 0x01 }); // sub eax, 1
            }
            try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.rax), @backingInt(X64Reg.r11), off, false);
        },
        .clear_exception_helper => {
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.rbp), ctx_off, true);
            try self.emitSlice(&[_]u8{ 0x31, 0xC0 }); // xor eax, eax
            try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.rax), @backingInt(X64Reg.r11), @intCast(@offsetOf(JitContext, "exception_pending")), true);
        },
        .check_exception_tag_helper => {
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.rbp), ctx_off, true);
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.r11), @intCast(@offsetOf(JitContext, "active_exception_tag")), true);
            try self.emitMovImm(@backingInt(X64Reg.rax), instr.imm, 64);
            try self.emitSlice(&[_]u8{ 0x49, 0x39, 0xC2 }); // cmp r10, rax
            try self.emitSlice(&[_]u8{ 0x0F, 0x94, 0xC0 }); // sete al
            try self.emitSlice(&[_]u8{ 0x0F, 0xB6, 0xC0 }); // movzx eax, al
            if (instr.rd != @backingInt(X64Reg.rax)) try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
        },
        .check_exception_unwind_helper => {
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.rbp), ctx_off, true);
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rax), @backingInt(X64Reg.r11), @intCast(@offsetOf(JitContext, "exception_pending")), true);
            try self.emitSlice(&[_]u8{ 0x48, 0x85, 0xC0 }); // test rax, rax
            try self.emitSlice(&[_]u8{ 0x0F, 0x85 }); // jnz rel32
            try self.jump_patches.append(.{
                .patch_pos = self.code.items.len,
                .target_label = instr.jump_target,
            });
            try self.emitImm32(0);
        },
        .gc_struct_new_helper, .gc_struct_new_many_helper => {
            try emitGcRegisterCapture(self, ctx_off);
            if (instr.has_index) try emitPush(self, instr.rn);
            if (instr.op_size >= 2) try emitPush(self, instr.rm);
            if (instr.op_size >= 2) try emitPop(self, cArgReg(3)) else try self.emitMovImm(cArgReg(3), 0, 64);
            if (instr.has_index) try emitPop(self, cArgReg(2)) else try self.emitMovImm(cArgReg(2), 0, 64);
            try self.emitMovImm(cArgReg(1), instr.imm, 64);
            try emitStatepointMailbox(self, ctx_off);
            try self.emitMemOp(&[_]u8{0x8B}, cArgReg(0), @backingInt(X64Reg.rbp), ctx_off, true);
            const fn_addr: usize = if (instr.kind == .gc_struct_new_many_helper) @intFromPtr(&jit.jit_gc_struct_new_many) else @intFromPtr(&jit.jit_gc_struct_new);
            try emitCallR11(self, fn_addr, 0);
            if (instr.rd != @backingInt(X64Reg.rax)) try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
        },
        .gc_struct_get_helper, .gc_ref_test_helper, .gc_ref_cast_helper => {
            try self.emitMovRegReg(@backingInt(X64Reg.r10), instr.rn, 64);
            try self.emitMovRegReg(cArgReg(2), @backingInt(X64Reg.r10), 64);
            try self.emitMovImm(cArgReg(1), instr.imm, 64);
            try self.emitMemOp(&[_]u8{0x8B}, cArgReg(0), @backingInt(X64Reg.rbp), ctx_off, true);
            const fn_addr: usize = switch (instr.kind) {
                .gc_struct_get_helper => @intFromPtr(&jit.jit_gc_struct_get),
                .gc_ref_test_helper => @intFromPtr(&jit.jit_gc_ref_test),
                .gc_ref_cast_helper => @intFromPtr(&jit.jit_gc_ref_cast),
                else => unreachable,
            };
            try emitCallR11(self, fn_addr, 0);
            if (instr.rd != @backingInt(X64Reg.rax)) try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
        },
        .gc_struct_set_helper, .gc_array_get_helper => {
            try emitPush(self, instr.rn);
            try emitPush(self, instr.rm);
            try emitPop(self, cArgReg(3));
            try emitPop(self, cArgReg(2));
            try self.emitMovImm(cArgReg(1), instr.imm, 64);
            try self.emitMemOp(&[_]u8{0x8B}, cArgReg(0), @backingInt(X64Reg.rbp), ctx_off, true);
            const fn_addr: usize = if (instr.kind == .gc_struct_set_helper) @intFromPtr(&jit.jit_gc_struct_set) else @intFromPtr(&jit.jit_gc_array_get);
            try emitCallR11(self, fn_addr, 0);
            if (instr.kind == .gc_struct_set_helper) {
                try emitInlineCardWriteBarrierX64(self, ctx_off);
            } else if (instr.rd != @backingInt(X64Reg.rax)) {
                try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
            }
        },
        .gc_array_new_helper => {
            try emitGcRegisterCapture(self, ctx_off);
            if (instr.has_index) try emitPush(self, instr.rn);
            try emitPush(self, instr.rm);
            try emitPop(self, cArgReg(3));
            if (instr.has_index) try emitPop(self, cArgReg(2)) else try self.emitMovImm(cArgReg(2), 0, 64);
            try self.emitMovImm(cArgReg(1), instr.imm, 64);
            try emitStatepointMailbox(self, ctx_off);
            try self.emitMemOp(&[_]u8{0x8B}, cArgReg(0), @backingInt(X64Reg.rbp), ctx_off, true);
            try emitCallR11(self, @intFromPtr(&jit.jit_gc_array_new), 0);
            if (instr.rd != @backingInt(X64Reg.rax)) try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
        },
        .gc_array_set_helper => {
            try emitPush(self, instr.rd);
            try emitPush(self, instr.rm);
            try emitPush(self, instr.rn);
            try emitPop(self, cArgReg(2));
            try emitPop(self, cArgReg(3));
            try emitPop(self, @backingInt(X64Reg.r10));
            if (is_win) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, 0x30 });
                try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rsp), 32, true);
            } else {
                try self.emitMovRegReg(@backingInt(X64Reg.r8), @backingInt(X64Reg.r10), 64);
            }
            try self.emitMovImm(cArgReg(1), @intCast(instr.jump_target), 64);
            try self.emitMemOp(&[_]u8{0x8B}, cArgReg(0), @backingInt(X64Reg.rbp), ctx_off, true);
            try self.emitMovImm(@backingInt(X64Reg.r11), @intCast(@intFromPtr(&jit.jit_gc_array_set)), 64);
            try self.emitRex(false, 0, 0, @backingInt(X64Reg.r11));
            try self.emit(0xFF);
            try self.emitModRM(3, 2, @backingInt(X64Reg.r11) & 7);
            if (is_win) try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, 0x30 });
            try emitInlineCardWriteBarrierX64(self, ctx_off);
        },
        .gc_array_len_helper => {
            try self.emitMovRegReg(cArgReg(1), instr.rn, 64);
            try self.emitMemOp(&[_]u8{0x8B}, cArgReg(0), self.contextBaseReg(), ctx_off, true);
            try emitCallR11(self, @intFromPtr(&jit.jit_gc_array_len), 0);
            if (instr.rd != @backingInt(X64Reg.rax)) try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
        },
        .global_get_helper => {
            try self.emitMovImm(cArgReg(1), instr.imm, 64);
            try self.emitMemOp(&[_]u8{0x8B}, cArgReg(0), @backingInt(X64Reg.rbp), ctx_off, true);
            try emitCallR11(self, @intFromPtr(&jit.jit_global_get), 0);
            if (instr.rd != @backingInt(X64Reg.rax)) try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
        },
        .tls_base_helper => {
            try self.emitMemOp(&[_]u8{0x8B}, cArgReg(0), @backingInt(X64Reg.rbp), ctx_off, true);
            try emitCallR11(self, @intFromPtr(&jit.jit_tls_base), 0);
            if (instr.rd != @backingInt(X64Reg.rax)) try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
        },
        .global_set_helper => {
            try self.emitMovRegReg(@backingInt(X64Reg.r10), instr.rn, 64);
            try self.emitMovRegReg(cArgReg(2), @backingInt(X64Reg.r10), 64);
            try self.emitMovImm(cArgReg(1), instr.imm, 64);
            try self.emitMemOp(&[_]u8{0x8B}, cArgReg(0), @backingInt(X64Reg.rbp), ctx_off, true);
            try emitCallR11(self, @intFromPtr(&jit.jit_global_set), 0);
        },
        .ref_func_helper => {
            try self.emitMovImm(cArgReg(1), instr.imm, 64);
            try self.emitMemOp(&[_]u8{0x8B}, cArgReg(0), @backingInt(X64Reg.rbp), ctx_off, true);
            try emitCallR11(self, @intFromPtr(&jit.jit_ref_func), 0);
            if (instr.rd != @backingInt(X64Reg.rax)) try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
        },
        .ref_as_non_null_helper => {
            try self.emitMovRegReg(cArgReg(1), instr.rn, 64);
            try self.emitMovImm(cArgReg(2), instr.imm, 64);
            try self.emitMemOp(&[_]u8{0x8B}, cArgReg(0), @backingInt(X64Reg.rbp), ctx_off, true);
            try emitCallR11(self, @intFromPtr(&jit.jit_ref_as_non_null), 0);
            if (instr.rd != @backingInt(X64Reg.rax)) try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
        },
        .wasmfx_cont_new => {
            try emitPush(self, instr.rn);
            try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, 0x08 });
            try emitCallR11(self, @intFromPtr(&stack_fx.zygosWasmFxGetOrInitEngine), 0);
            try self.emitMovRegReg(@backingInt(X64Reg.r10), @backingInt(X64Reg.rax), 64);
            try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, 0x08 });
            try emitPop(self, @backingInt(X64Reg.r11));
            try self.emitMovImm(@backingInt(X64Reg.r9), 0, 64);
            try stack_fx.WasmFxJitEmitter.emitContNewX64(self, instr.rd, @backingInt(X64Reg.r10), @backingInt(X64Reg.r11), @backingInt(X64Reg.r9));
        },
        .wasmfx_cont_bind => {
            try emitPush(self, instr.rm);
            try emitPush(self, instr.rn);
            try emitPop(self, cArgReg(0));
            try emitPop(self, cArgReg(1));
            try emitCallR11(self, @intFromPtr(&stack_fx.zygosWasmFxJitContBind), 0);
            if (instr.rd != @backingInt(X64Reg.rax)) try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
        },
        .wasmfx_suspend => {
            if (instr.has_index) {
                try self.emitMovRegReg(cArgReg(0), instr.rn, 64);
            } else {
                try self.emitMovImm(cArgReg(0), 0, 64);
            }
            try emitCallR11(self, @intFromPtr(&stack_fx.zygosWasmFxJitSuspendTls), 0);
            if (instr.op_size != 0 and instr.rd != @backingInt(X64Reg.rax)) {
                try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
            }
        },
        .wasmfx_resume => {
            try self.emitMovRegReg(cArgReg(0), instr.rn, 64);
            try emitCallR11(self, @intFromPtr(&stack_fx.zygosWasmFxJitResumeWithTls), 0);
            if (instr.op_size != 0 and instr.rd != @backingInt(X64Reg.rax)) {
                try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
            }
        },
        .wasmfx_switch => {
            try emitPush(self, instr.rm);
            try emitPush(self, instr.rn);
            try emitPop(self, cArgReg(0));
            try emitPop(self, cArgReg(1));
            try emitCallR11(self, @intFromPtr(&stack_fx.zygosWasmFxJitSwitch), 0);
            if (instr.op_size != 0 and instr.rd != @backingInt(X64Reg.rax)) {
                try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
            }
        },
        else => return false,
    }
    return true;
}
