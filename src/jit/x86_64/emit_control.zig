const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../../vm.zig");
const Store = vm.Store;
const jit = @import("../../jit_impl.zig");
const MachInstr = jit.MachInstr;
const X64Reg = jit.X64Reg;
const JitContext = jit.JitContext;
const CpuContext = jit.CpuContext;
const StackMap = jit.StackMap;
const triggerEpochDeadline = jit.triggerEpochDeadline;
const jitDeoptInPlace = jit.jitDeoptInPlace;
const triggerOobTrap = jit.triggerOobTrap;
const X64Encoder = @import("encoder.zig").X64Encoder;
const gc_eh = @import("emit_gc_eh.zig");

const STORE_EPOCH_PTR_OFFSET = @offsetOf(Store, "epoch_ptr");
const STORE_EPOCH_DEADLINE_OFFSET = @offsetOf(Store, "epoch_deadline");
const DirtyPageBitset = @import("../../vm/dirty_pages.zig").DirtyPageBitset;
const STORE_DIRTY_WORDS_OFFSET: i32 = @intCast(@offsetOf(Store, "dirty_bitset") + @offsetOf(DirtyPageBitset, "words"));
const STORE_DIRTY_COUNT_OFFSET: i32 = @intCast(@offsetOf(Store, "dirty_bitset") + @offsetOf(DirtyPageBitset, "dirty_word_count"));
const MEM_DIRTY_WORDS_OFFSET: i32 = @intCast(@offsetOf(vm.MemoryInstance, "dirty_bitset") + @offsetOf(DirtyPageBitset, "words"));
const MEM_DIRTY_COUNT_OFFSET: i32 = @intCast(@offsetOf(vm.MemoryInstance, "dirty_bitset") + @offsetOf(DirtyPageBitset, "dirty_word_count"));
const STORE_ACTIVE_INST_OFFSET: i32 = @intCast(@offsetOf(Store, "active_instance"));
const STORE_MEMS_PTR_OFFSET: i32 = @intCast(@offsetOf(Store, "mems") + @offsetOf(@FieldType(Store, "mems"), "items"));
const STORE_MEMS_LEN_OFFSET: i32 = @intCast(@offsetOf(Store, "mems") + @offsetOf(@FieldType(Store, "mems"), "items") + @sizeOf(usize));
const INST_MEM_ADDRS_PTR_OFFSET: i32 = @intCast(@offsetOf(vm.Instance, "mem_addrs"));
const INST_MEM_ADDRS_LEN_OFFSET: i32 = @intCast(@offsetOf(vm.Instance, "mem_addrs") + @sizeOf(usize));

fn emitWrpkruBody(self: *X64Encoder, pkru_val: u32, preserve_regs: bool) !void {
    if (preserve_regs) {
        try self.emit(0x50); // push rax
        try self.emit(0x51); // push rcx
        try self.emit(0x52); // push rdx
    }
    try self.emitMovImm(@backingInt(X64Reg.rax), pkru_val, 32);
    try self.emitSlice(&[_]u8{ 0x31, 0xC9 }); // xor ecx, ecx
    try self.emitSlice(&[_]u8{ 0x31, 0xD2 }); // xor edx, edx
    try self.emitWrpkru();
    if (preserve_regs) {
        try self.emit(0x5A); // pop rdx
        try self.emit(0x59); // pop rcx
        try self.emit(0x58); // pop rax
    }
}

/// Emits WRPKRU sequence (EAX=pkru_val, ECX=0, EDX=0, WRPKRU) when MPK is enabled and supported.
pub fn emitConfiguredWrpkru(self: *X64Encoder, pkru_val: u32, preserve_regs: bool) !void {
    if (!self.enable_mpk) return;
    if (!@import("../../vm/hardware_sandbox.zig").HardwareSandbox.detectMpkSupport()) return;
    try emitWrpkruBody(self, pkru_val, preserve_regs);
}

fn emitAtomicMarkBitset(self: *X64Encoder, base_reg: u8, page_reg: u8, words_off: i32, count_off: i32) !void {
    const rax = @backingInt(X64Reg.rax);
    const rcx = @backingInt(X64Reg.rcx);
    const rdi = @backingInt(X64Reg.rdi);
    try self.emitMovRegReg(rcx, page_reg, 32);
    try self.emitSlice(&[_]u8{ 0x83, 0xE1, 0x3F }); // and ecx, 63
    try self.emitSlice(&[_]u8{ 0xBA, 0x01, 0x00, 0x00, 0x00 }); // mov edx, 1
    try self.emitSlice(&[_]u8{ 0x48, 0xD3, 0xE2 }); // shl rdx, cl (bit_mask)
    try self.emitMovRegReg(rcx, page_reg, 64);
    try self.emitSlice(&[_]u8{ 0x48, 0xC1, 0xE9, 0x06 }); // shr rcx, 6 (word_idx)
    try self.emitMemOpSib(&[_]u8{0x8B}, rax, base_reg, rcx, 3, words_off, true);
    const loop_start = self.code.items.len;
    try self.emitSlice(&[_]u8{ 0x48, 0x85, 0xD0 }); // test rax, rdx
    try self.emitSlice(&[_]u8{ 0x75, 0x00 }); // jnz done
    const jnz_done = self.code.items.len - 1;
    try self.emitMovRegReg(rdi, rax, 64);
    try self.emitSlice(&[_]u8{ 0x48, 0x09, 0xD7 }); // or rdi, rdx
    try self.emit(0xF0); // lock
    try self.emitMemOpSib(&[_]u8{ 0x0F, 0xB1 }, rdi, base_reg, rcx, 3, words_off, true); // lock cmpxchg [base+rcx*8+off], rdi
    const jnz_back: i8 = @intCast(@as(isize, @intCast(loop_start)) - @as(isize, @intCast(self.code.items.len + 2)));
    try self.emitSlice(&[_]u8{ 0x75, @bitCast(jnz_back) });
    try self.emitSlice(&[_]u8{ 0x48, 0x85, 0xC0 }); // test rax, rax (old word == 0?)
    try self.emitSlice(&[_]u8{ 0x75, 0x00 }); // jnz done
    const jnz_cnt = self.code.items.len - 1;
    try self.emit(0xF0); // lock
    try self.emitMemOp(&[_]u8{0x83}, 0, base_reg, count_off, false); // lock add dword ptr [base+count_off], 1
    try self.emit(1);
    const done = self.code.items.len;
    self.code.items[jnz_done] = @intCast(done - (jnz_done + 1));
    self.code.items[jnz_cnt] = @intCast(done - (jnz_cnt + 1));
}

fn emitMarkDirtyPage(self: *X64Encoder, instr: MachInstr) !void {
    const r9 = @backingInt(X64Reg.r9);
    const r10 = @backingInt(X64Reg.r10);
    const r11 = @backingInt(X64Reg.r11);
    const rax = @backingInt(X64Reg.rax);
    const rsi = @backingInt(X64Reg.rsi);
    const rdi = @backingInt(X64Reg.rdi);
    const mem_idx: u32 = @truncate(@as(u64, @bitCast(instr.imm)));
    const store_bytes: i32 = if (instr.op_size > 1) @intCast(instr.op_size) else 1;

    if (instr.rn != r9) try self.emitMovRegReg(r9, instr.rn, 64);
    if (instr.scale > 0) try self.emitSlice(&[_]u8{ 0x49, 0xC1, 0xE1, instr.scale });
    if (instr.mem_offset > 0) {
        try self.emitSlice(&[_]u8{ 0x49, 0x81, 0xC1 });
        try self.emitImm32(instr.mem_offset);
    }
    if (store_bytes > 1) {
        try self.emitMemOp(&[_]u8{0x8D}, r10, r9, store_bytes - 1, true);
        try self.emitSlice(&[_]u8{ 0x49, 0xC1, 0xEA, 16 });
    }
    try self.emitSlice(&[_]u8{ 0x49, 0xC1, 0xE9, 16 }); // shr r9, 16

    try self.emitSlice(&[_]u8{ 0x49, 0x81, 0xF9 }); // cmp r9, 65536
    try self.emitImm32(65536);
    try self.emitSlice(&[_]u8{ 0x0F, 0x83, 0, 0, 0, 0 }); // jae rel32 done_no_pop
    const jae_oob = self.code.items.len - 4;

    try self.emitMemOp(&[_]u8{0x8B}, r11, self.contextBaseReg(), self.contextOffset(), true);
    try self.emitMemOp(&[_]u8{0x8B}, r11, r11, @intCast(@offsetOf(JitContext, "store")), true);
    try self.emitSlice(&[_]u8{ 0x4D, 0x85, 0xDB }); // test r11, r11
    try self.emitSlice(&[_]u8{ 0x0F, 0x84, 0, 0, 0, 0 }); // jz rel32 done_no_pop
    const jz_null = self.code.items.len - 4;

    for ([_]u8{ 0x50, 0x51, 0x52, 0x56, 0x57 }) |p| try self.emit(p); // push rax,rcx,rdx,rsi,rdi
    try emitAtomicMarkBitset(self, r11, r9, STORE_DIRTY_WORDS_OFFSET, STORE_DIRTY_COUNT_OFFSET);
    if (store_bytes > 1) {
        try self.emitSlice(&[_]u8{ 0x4D, 0x39, 0xCA }); // cmp r10, r9
        try self.emitSlice(&[_]u8{ 0x0F, 0x84, 0, 0, 0, 0 });
        const je_s = self.code.items.len - 4;
        try self.emitSlice(&[_]u8{ 0x49, 0x81, 0xFA });
        try self.emitImm32(65536);
        try self.emitSlice(&[_]u8{ 0x0F, 0x83, 0, 0, 0, 0 });
        const jae_s = self.code.items.len - 4;
        try emitAtomicMarkBitset(self, r11, r10, STORE_DIRTY_WORDS_OFFSET, STORE_DIRTY_COUNT_OFFSET);
        const s_done = self.code.items.len;
        std.mem.writeInt(i32, self.code.items[je_s..][0..4], @intCast(s_done - (je_s + 4)), .little);
        std.mem.writeInt(i32, self.code.items[jae_s..][0..4], @intCast(s_done - (jae_s + 4)), .little);
    }

    try self.emitMemOp(&[_]u8{0x8B}, rsi, r11, STORE_ACTIVE_INST_OFFSET, true);
    try self.emitSlice(&[_]u8{ 0x48, 0x85, 0xF6 }); // test rsi, rsi
    try self.emitSlice(&[_]u8{ 0x0F, 0x84, 0, 0, 0, 0 });
    const jz_inst = self.code.items.len - 4;
    try self.emitMemOp(&[_]u8{0x8B}, rax, rsi, INST_MEM_ADDRS_LEN_OFFSET, true);
    try self.emitMovImm(rdi, mem_idx, 64);
    try self.emitSlice(&[_]u8{ 0x48, 0x39, 0xC7 }); // cmp rdi, rax
    try self.emitSlice(&[_]u8{ 0x0F, 0x83, 0, 0, 0, 0 });
    const jae_ma = self.code.items.len - 4;
    try self.emitMemOp(&[_]u8{0x8B}, rsi, rsi, INST_MEM_ADDRS_PTR_OFFSET, true);
    try self.emitSlice(&[_]u8{ 0x8B, 0x84, 0xBE }); // mov eax, [rsi + rdi*4 + 0]
    try self.emitImm32(0);
    try self.emitMemOp(&[_]u8{0x8B}, rdi, r11, STORE_MEMS_LEN_OFFSET, true);
    try self.emitSlice(&[_]u8{ 0x48, 0x39, 0xF8 }); // cmp rax, rdi
    try self.emitSlice(&[_]u8{ 0x0F, 0x83, 0, 0, 0, 0 });
    const jae_ms = self.code.items.len - 4;
    try self.emitMemOp(&[_]u8{0x8B}, rsi, r11, STORE_MEMS_PTR_OFFSET, true);
    try self.emitSlice(&[_]u8{ 0x48, 0x69, 0xF8 }); // imul rdi, rax, @sizeOf(MemoryInstance)
    try self.emitImm32(@intCast(@sizeOf(vm.MemoryInstance)));
    try self.emitSlice(&[_]u8{ 0x48, 0x01, 0xFE }); // add rsi, rdi
    try emitAtomicMarkBitset(self, rsi, r9, MEM_DIRTY_WORDS_OFFSET, MEM_DIRTY_COUNT_OFFSET);
    if (store_bytes > 1) {
        try self.emitSlice(&[_]u8{ 0x4D, 0x39, 0xCA });
        try self.emitSlice(&[_]u8{ 0x0F, 0x84, 0, 0, 0, 0 });
        const je_m = self.code.items.len - 4;
        try self.emitSlice(&[_]u8{ 0x49, 0x81, 0xFA });
        try self.emitImm32(65536);
        try self.emitSlice(&[_]u8{ 0x0F, 0x83, 0, 0, 0, 0 });
        const jae_m = self.code.items.len - 4;
        try emitAtomicMarkBitset(self, rsi, r10, MEM_DIRTY_WORDS_OFFSET, MEM_DIRTY_COUNT_OFFSET);
        const m_done = self.code.items.len;
        std.mem.writeInt(i32, self.code.items[je_m..][0..4], @intCast(m_done - (je_m + 4)), .little);
        std.mem.writeInt(i32, self.code.items[jae_m..][0..4], @intCast(m_done - (jae_m + 4)), .little);
    }

    const pop_pos = self.code.items.len;
    for ([_]usize{ jz_inst, jae_ma, jae_ms }) |p| std.mem.writeInt(i32, self.code.items[p..][0..4], @intCast(pop_pos - (p + 4)), .little);
    for ([_]u8{ 0x5F, 0x5E, 0x5A, 0x59, 0x58 }) |p| try self.emit(p); // pop rdi,rsi,rdx,rcx,rax

    const done_pos = self.code.items.len;
    std.mem.writeInt(i32, self.code.items[jae_oob..][0..4], @intCast(done_pos - (jae_oob + 4)), .little);
    std.mem.writeInt(i32, self.code.items[jz_null..][0..4], @intCast(done_pos - (jz_null + 4)), .little);
}

pub fn encodeControlOrCall(self: *X64Encoder, instr: MachInstr) !bool {
    switch (instr.kind) {
        .store_extra_arg => {
            const offset_rcx = self.contextOffset();
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rbp), offset_rcx, true);
            const off: i32 = @intCast(@offsetOf(JitContext, "extra_call_args") + @as(usize, @intCast(instr.imm)) * 8);
            try self.emitMemOp(&[_]u8{0x89}, instr.rn, @backingInt(X64Reg.r10), off, true);
        },
        .call_direct => {
            const offset_rcx = self.contextOffset();
            const is_win = (builtin.os.tag == .windows);
            const context_reg = if (is_win) @backingInt(X64Reg.rcx) else @backingInt(X64Reg.rdi);
            const arg1_reg = if (is_win) @backingInt(X64Reg.rdx) else @backingInt(X64Reg.rsi);
            const arg2_reg = if (is_win) @backingInt(X64Reg.r8) else @backingInt(X64Reg.rdx);

            const param_count = instr.imm;
            if (param_count >= 2) {
                if (instr.rn == arg2_reg and instr.rm == arg1_reg) {
                    try self.emitMovRegReg(@backingInt(X64Reg.r10), instr.rn, 64);
                    try self.emitMovRegReg(arg2_reg, instr.rm, 64);
                    try self.emitMovRegReg(arg1_reg, @backingInt(X64Reg.r10), 64);
                } else if (instr.rm == arg1_reg) {
                    try self.emitMovRegReg(arg2_reg, instr.rm, 64);
                    try self.emitMovRegReg(arg1_reg, instr.rn, 64);
                } else {
                    try self.emitMovRegReg(arg1_reg, instr.rn, 64);
                    try self.emitMovRegReg(arg2_reg, instr.rm, 64);
                }
            } else if (param_count == 1) {
                try self.emitMovRegReg(arg1_reg, instr.rn, 64);
            }

            const stack_alloc: u8 = if (is_win) (if (param_count > 3) 64 else 32) else (if (param_count > 5) 16 else 0);
            if (stack_alloc > 0) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, stack_alloc });
            }

            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rbp), offset_rcx, true);
            if (param_count > 2) {
                if (is_win) {
                    if (param_count >= 3) {
                        const off2: i32 = @intCast(@offsetOf(JitContext, "extra_call_args") + 16);
                        try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r9), @backingInt(X64Reg.r10), off2, true);
                    }
                    const max_p: usize = @min(@as(usize, @intCast(param_count)), 6);
                    var pi: usize = 3;
                    while (pi < max_p) : (pi += 1) {
                        const off: i32 = @intCast(@offsetOf(JitContext, "extra_call_args") + pi * 8);
                        try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.r10), off, true);
                        try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r11), @backingInt(X64Reg.rsp), @intCast(32 + (pi - 3) * 8), true);
                    }
                } else {
                    if (param_count >= 3) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rcx), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 16), true);
                    if (param_count >= 4) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r8), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 24), true);
                    if (param_count >= 5) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r9), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 32), true);
                    if (param_count >= 6) {
                        try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 40), true);
                        try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r11), @backingInt(X64Reg.rsp), 0, true);
                    }
                }
            }
            try self.emitMovRegReg(context_reg, @backingInt(X64Reg.r10), 64);

            // Publish this frame for the duration of the call
            // (GC Phase 3.1).
            const gc_site = try gc_eh.emitCallSitePush(self, offset_rcx);
            try self.emit(0xE8);
            try self.call_patches.append(.{
                .patch_pos = self.code.items.len,
                .target_func_idx = instr.jump_target,
            });
            try self.emitImm32(0);

            if (stack_alloc > 0) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, stack_alloc });
            }
            if (gc_site) |site_id| try gc_eh.emitCallSitePop(self, offset_rcx, site_id);
        },
        .call_fast_host => {
            const offset_rcx = self.contextOffset();
            const is_win = (builtin.os.tag == .windows);
            const c_arg1 = if (is_win) @backingInt(X64Reg.rcx) else @backingInt(X64Reg.rdi);
            const c_arg2 = if (is_win) @backingInt(X64Reg.rdx) else @backingInt(X64Reg.rsi);
            const c_arg3 = if (is_win) @backingInt(X64Reg.r8) else @backingInt(X64Reg.rdx);
            const c_arg4 = if (is_win) @backingInt(X64Reg.r9) else @backingInt(X64Reg.rcx);

            if (instr.imm >= 2) {
                if (instr.rn == c_arg4 and instr.rm == c_arg3) {
                    try self.emitMovRegReg(@backingInt(X64Reg.rax), instr.rn, 64);
                    try self.emitMovRegReg(c_arg4, instr.rm, 64);
                    try self.emitMovRegReg(c_arg3, @backingInt(X64Reg.rax), 64);
                } else if (instr.rm == c_arg3) {
                    try self.emitMovRegReg(c_arg4, instr.rm, 64);
                    if (instr.rn != c_arg3) try self.emitMovRegReg(c_arg3, instr.rn, 64);
                } else {
                    if (instr.rn != c_arg3) try self.emitMovRegReg(c_arg3, instr.rn, 64);
                    if (instr.rm != c_arg4) try self.emitMovRegReg(c_arg4, instr.rm, 64);
                }
            } else if (instr.imm == 1) {
                if (instr.rn != c_arg3) try self.emitMovRegReg(c_arg3, instr.rn, 64);
            }

            try self.emitMemOp(&[_]u8{0x8B}, c_arg1, @backingInt(X64Reg.rbp), offset_rcx, true);
            try self.emitMovImm(c_arg2, @intCast(instr.jump_target), 64);
            try self.emitMovImm(@backingInt(X64Reg.r11), @intCast(@intFromPtr(&jit.jitCallHostHelper)), 64);

            // The host helper may re-enter the store (a wasm import
            // runs through the bridge), so this frame publishes like
            // at any other call site (GC Phase 3.1).
            const gc_site = try gc_eh.emitCallSitePush(self, offset_rcx);
            if (is_win) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, 0x20 });
            }
            try self.emitSlice(&[_]u8{ 0x41, 0xFF, 0xD3 });
            if (is_win) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, 0x20 });
            }
            if (gc_site) |site_id| try gc_eh.emitCallSitePop(self, offset_rcx, site_id);

            if (instr.rd != 0 and instr.rd != @backingInt(X64Reg.rax)) {
                try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 64);
            }
        },
        .call_indirect_reg => {
            const offset_rcx = self.contextOffset();
            const context_reg = if (builtin.os.tag == .windows) @backingInt(X64Reg.rcx) else @backingInt(X64Reg.rdi);

            // Publish this frame for the duration of the call
            // (GC Phase 3.1); the sequence preserves every register,
            // including the call target in instr.rn.
            const gc_site = try gc_eh.emitCallSitePush(self, offset_rcx);
            var call_reg = instr.rn;
            if (instr.rn == context_reg) {
                try self.emitMovRegReg(@backingInt(X64Reg.r11), instr.rn, 64);
                call_reg = @backingInt(X64Reg.r11);
            }

            try self.emitMemOp(&[_]u8{0x8B}, context_reg, @backingInt(X64Reg.rbp), offset_rcx, true);
            try self.emitSlice(&[_]u8{ 0x0F, 0xAE, 0xE8 });

            if (builtin.os.tag == .windows) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, 0x20 });
            }

            try self.emitRex(false, 0, 0, call_reg);
            try self.emit(0xFF);
            try self.emitModRM(3, 2, @intCast(call_reg & 7));

            if (builtin.os.tag == .windows) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, 0x20 });
            }
            if (gc_site) |site_id| try gc_eh.emitCallSitePop(self, offset_rcx, site_id);
        },
        .call_indirect_ic => {
            const dst_reg = instr.rd;
            const index_reg = instr.rn;
            const expected_type_idx = instr.imm;
            const ic_index = instr.jump_target;
            const wasm_pc = instr.mem_offset;

            const offset_rcx = self.contextOffset();

            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.rbp), offset_rcx, true);

            const cache_ptr_offset = @offsetOf(JitContext, "inline_cache_ptr");
            const cache_len_offset = @offsetOf(JitContext, "inline_cache_len");
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.r11), @intCast(cache_ptr_offset), true);

            try self.emitSlice(&[_]u8{ 0x4D, 0x85, 0xD2 });
            try self.emitSlice(&[_]u8{ 0x0F, 0x84 });
            const jmp_null_cache_patch_pos = self.code.items.len;
            try self.emitImm32(0);

            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rax), @backingInt(X64Reg.r11), @intCast(cache_len_offset), true);
            try self.emitMovImm(@backingInt(X64Reg.r11), ic_index, 64);
            try self.emitSlice(&[_]u8{ 0x4C, 0x39, 0xD8 });
            try self.emitSlice(&[_]u8{ 0x0F, 0x86 });
            const jmp_oob_cache_patch_pos = self.code.items.len;
            try self.emitImm32(0);

            const constant_offset: u64 = @as(u64, ic_index) * @sizeOf(jit.InlineCacheEntry);
            if (constant_offset > 0) {
                if (constant_offset <= std.math.maxInt(i32)) {
                    try self.emitSlice(&[_]u8{ 0x49, 0x81, 0xC2 });
                    try self.emitImm32(@intCast(constant_offset));
                } else {
                    try self.emitMovImm(@backingInt(X64Reg.r11), @bitCast(constant_offset), 64);
                    try self.emitSlice(&[_]u8{ 0x4D, 0x01, 0xDA });
                }
            }

            comptime std.debug.assert(3 * @sizeOf(jit.InlineCacheTarget) <= 127);
            var je_patch_positions: [4]usize = undefined;

            inline for (0..4) |i| {
                const offset = i * @sizeOf(jit.InlineCacheTarget);
                if (offset == 0) {
                    try self.emitRex(false, index_reg, 0, @backingInt(X64Reg.r10));
                    try self.emit(0x39);
                    try self.emitModRM(0, @intCast(index_reg & 7), @intCast(@backingInt(X64Reg.r10) & 7));
                } else {
                    try self.emitRex(false, index_reg, 0, @backingInt(X64Reg.r10));
                    try self.emit(0x39);
                    try self.emitModRM(1, @intCast(index_reg & 7), @intCast(@backingInt(X64Reg.r10) & 7));
                    try self.emit(@intCast(offset));
                }
                try self.emitSlice(&[_]u8{0x74});
                je_patch_positions[i] = self.code.items.len;
                try self.emit(0);
            }

            try self.emitSlice(&[_]u8{0xE9});
            const jmp_slow_patch_pos = self.code.items.len;
            try self.emitImm32(0);

            var hit_jmp_cfi_patches: [4]usize = undefined;
            var null_jz_patches: [4]usize = undefined;

            inline for (0..4) |i| {
                const hit_pos_offset = @as(i8, @intCast(self.code.items.len - (je_patch_positions[i] + 1)));
                self.code.items[je_patch_positions[i]] = @bitCast(hit_pos_offset);

                try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), @backingInt(X64Reg.r10), @intCast(i * @sizeOf(jit.InlineCacheTarget) + 8), true);

                try self.emitSlice(&[_]u8{ 0x4D, 0x85, 0xDB });
                // jz rel32 to the slow path: the rel8 form had an
                // implicit size budget over the whole hit path, which
                // the call-site publication (GC Phase 3.1) exceeds.
                try self.emitSlice(&[_]u8{ 0x0F, 0x84 });
                null_jz_patches[i] = self.code.items.len;
                try self.emitImm32(0);

                try self.emitSlice(&[_]u8{0xEB});
                hit_jmp_cfi_patches[i] = self.code.items.len;
                try self.emit(0);
            }

            const cfi_check_start = self.code.items.len;
            inline for (0..4) |i| {
                const cfi_offset = @as(i8, @intCast(cfi_check_start - (hit_jmp_cfi_patches[i] + 1)));
                self.code.items[hit_jmp_cfi_patches[i]] = @bitCast(cfi_offset);
            }

            try self.emitSlice(&[_]u8{ 0x4D, 0x85, 0xDB });
            try self.emitSlice(&[_]u8{ 0x74, 0x02 });
            try self.emitSlice(&[_]u8{ 0x90, 0x90 });

            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rbp), offset_rcx, true);
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "metric_ic_hits_ptr")), true);
            try self.emitSlice(&[_]u8{ 0x4D, 0x85, 0xD2, 0x74, 0x04, 0xF0, 0x49, 0xFF, 0x02 });

            const arg1_hit = if (builtin.os.tag == .windows) @backingInt(X64Reg.rdx) else @backingInt(X64Reg.rsi);
            if (instr.has_index and instr.rm != arg1_hit) {
                try self.emitMovRegReg(arg1_hit, instr.rm, 64);
            }

            const context_reg_hit = if (builtin.os.tag == .windows) @backingInt(X64Reg.rcx) else @backingInt(X64Reg.rdi);
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rbp), offset_rcx, true);
            const hit_stack: u8 = if (builtin.os.tag == .windows) (if (instr.scale >= 3) 48 else 32) else 0;
            if (hit_stack > 0) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, hit_stack });
            }
            if (instr.has_index and instr.scale > 0) {
                if (builtin.os.tag == .windows) {
                    if (instr.scale >= 1) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r8), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 8), true);
                    if (instr.scale >= 2) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r9), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 16), true);
                    if (instr.scale >= 3) {
                        try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rax), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 24), true);
                        try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.rax), @backingInt(X64Reg.rsp), 32, true);
                    }
                } else {
                    if (instr.scale >= 1) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rdx), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 8), true);
                    if (instr.scale >= 2) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rcx), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 16), true);
                    if (instr.scale >= 3) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r8), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 24), true);
                }
            }
            // Publish this frame for the duration of the hit-path
            // call (GC Phase 3.1).
            const gc_site_hit = try gc_eh.emitCallSitePush(self, offset_rcx);
            try self.emitMovRegReg(context_reg_hit, @backingInt(X64Reg.r10), 64);
            try self.emitSlice(&[_]u8{ 0x0F, 0xAE, 0xE8 });

            try self.emitSlice(&[_]u8{ 0x41, 0xFF, 0xD3 });

            if (hit_stack > 0) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, hit_stack });
            }
            if (gc_site_hit) |site_id| try gc_eh.emitCallSitePop(self, offset_rcx, site_id);

            if (dst_reg != @backingInt(X64Reg.rax)) {
                try self.emitMovRegReg(dst_reg, @backingInt(X64Reg.rax), 64);
            }

            try self.emitSlice(&[_]u8{0xE9});
            const jmp_end_patch_pos = self.code.items.len;
            try self.emitImm32(0);

            const slow_path_start = self.code.items.len;
            inline for (0..4) |i| {
                const offset = @as(i32, @intCast(slow_path_start - (null_jz_patches[i] + 4)));
                std.mem.writeInt(i32, self.code.items[null_jz_patches[i]..][0..4], offset, .little);
            }

            const slow_path_offset = @as(i32, @intCast(self.code.items.len - (jmp_slow_patch_pos + 4)));
            std.mem.writeInt(i32, self.code.items[jmp_slow_patch_pos..][0..4], slow_path_offset, .little);

            const null_cache_offset = @as(i32, @intCast(self.code.items.len - (jmp_null_cache_patch_pos + 4)));
            std.mem.writeInt(i32, self.code.items[jmp_null_cache_patch_pos..][0..4], null_cache_offset, .little);

            const oob_cache_offset = @as(i32, @intCast(self.code.items.len - (jmp_oob_cache_patch_pos + 4)));
            std.mem.writeInt(i32, self.code.items[jmp_oob_cache_patch_pos..][0..4], oob_cache_offset, .little);

            // The slow path publishes for its whole span (GC Phase
            // 3.1): the helper below may invoke the target through
            // the interpreter, and the resolved target is then called
            // natively -- this frame is suspended across both.
            const gc_site_slow = try gc_eh.emitCallSitePush(self, offset_rcx);
            if (instr.has_index) {
                try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), self.contextBaseReg(), self.contextOffset(), true);
                try self.emitMemOp(&[_]u8{0x89}, instr.rm, @backingInt(X64Reg.r11), @intCast(@offsetOf(JitContext, "indirect_arg0")), true);
            }

            try self.emitMovRegReg(@backingInt(X64Reg.r10), index_reg, 64);

            if (builtin.os.tag == .windows) {
                try self.emit(0x51);
                try self.emit(0x52);
                try self.emitSlice(&[_]u8{ 0x41, 0x50 });
                try self.emitSlice(&[_]u8{ 0x41, 0x51 });
            } else {
                try self.emit(0x57);
                try self.emit(0x56);
                try self.emit(0x52);
                try self.emit(0x51);
                try self.emitSlice(&[_]u8{ 0x41, 0x50 });
                try self.emitSlice(&[_]u8{ 0x41, 0x51 });
            }
            try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, 0x08 });
            try self.emit(0x50);

            const arg1 = if (builtin.os.tag == .windows) @backingInt(X64Reg.rcx) else @backingInt(X64Reg.rdi);
            const arg2 = if (builtin.os.tag == .windows) @backingInt(X64Reg.rdx) else @backingInt(X64Reg.rsi);
            const arg3 = if (builtin.os.tag == .windows) @backingInt(X64Reg.r8) else @backingInt(X64Reg.rdx);
            const arg4 = if (builtin.os.tag == .windows) @backingInt(X64Reg.r9) else @backingInt(X64Reg.rcx);

            try self.emitMemOp(&[_]u8{0x8B}, arg1, @backingInt(X64Reg.rbp), self.contextOffset(), true);
            const type_and_ic = (@as(u64, @intCast(expected_type_idx)) << 32) | ic_index;
            try self.emitMovImm(arg2, @bitCast(type_and_ic), 64);
            try self.emitMovRegReg(arg3, @backingInt(X64Reg.r10), 32);
            try self.emitMovImm(arg4, wasm_pc, 64);
            try self.emitMovImm(@backingInt(X64Reg.r11), @intCast(@intFromPtr(&jit.jitCallIndirectSlowPathHelper)), 64);

            if (builtin.os.tag == .windows) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, 0x20 });
            }

            try self.emitRex(false, 0, 0, @backingInt(X64Reg.r11));
            try self.emit(0xFF);
            try self.emitModRM(3, 2, @backingInt(X64Reg.r11) & 7);

            if (builtin.os.tag == .windows) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, 0x20 });
            }

            try self.emitMovRegReg(@backingInt(X64Reg.r11), @backingInt(X64Reg.rax), 64);
            try self.emit(0x58);
            try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, 0x08 });

            if (builtin.os.tag == .windows) {
                try self.emitSlice(&[_]u8{ 0x41, 0x59 });
                try self.emitSlice(&[_]u8{ 0x41, 0x58 });
                try self.emit(0x5A);
                try self.emit(0x59);
            } else {
                try self.emitSlice(&[_]u8{ 0x41, 0x59 });
                try self.emitSlice(&[_]u8{ 0x41, 0x58 });
                try self.emit(0x59);
                try self.emit(0x5A);
                try self.emit(0x5E);
                try self.emit(0x5F);
            }

            const arg1_sp = if (builtin.os.tag == .windows) @backingInt(X64Reg.rdx) else @backingInt(X64Reg.rsi);
            if (instr.has_index and instr.rm != arg1_sp) {
                try self.emitMovRegReg(arg1_sp, instr.rm, 64);
            }

            const context_reg_sp = if (builtin.os.tag == .windows) @backingInt(X64Reg.rcx) else @backingInt(X64Reg.rdi);
            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rbp), self.contextOffset(), true);
            const sp_stack: u8 = if (builtin.os.tag == .windows) (if (instr.scale >= 3) 48 else 32) else 0;
            if (sp_stack > 0) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, sp_stack });
            }
            if (instr.has_index and instr.scale > 0) {
                if (builtin.os.tag == .windows) {
                    if (instr.scale >= 1) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r8), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 8), true);
                    if (instr.scale >= 2) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r9), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 16), true);
                    if (instr.scale >= 3) {
                        try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rax), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 24), true);
                        try self.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.rax), @backingInt(X64Reg.rsp), 32, true);
                    }
                } else {
                    if (instr.scale >= 1) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rdx), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 8), true);
                    if (instr.scale >= 2) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.rcx), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 16), true);
                    if (instr.scale >= 3) try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r8), @backingInt(X64Reg.r10), @intCast(@offsetOf(JitContext, "extra_call_args") + 24), true);
                }
            }
            try self.emitMovRegReg(context_reg_sp, @backingInt(X64Reg.r10), 64);
            try self.emitSlice(&[_]u8{ 0x0F, 0xAE, 0xE8 });

            try self.emitSlice(&[_]u8{ 0x41, 0xFF, 0xD3 });

            if (sp_stack > 0) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, sp_stack });
            }
            if (gc_site_slow) |site_id| try gc_eh.emitCallSitePop(self, offset_rcx, site_id);

            if (dst_reg != @backingInt(X64Reg.rax)) {
                try self.emitMovRegReg(dst_reg, @backingInt(X64Reg.rax), 64);
            }

            const end_call_offset = @as(i32, @intCast(self.code.items.len - (jmp_end_patch_pos + 4)));
            std.mem.writeInt(i32, self.code.items[jmp_end_patch_pos..][0..4], end_call_offset, .little);

            var stack_map = StackMap.init(self.allocator);
            errdefer stack_map.deinit();
            for (self.reg_map, 0..) |phys_reg, vreg_idx| {
                try stack_map.vreg_to_reg.put(@intCast(vreg_idx), phys_reg);
            }
            try self.deopt_metadata.append(.{
                .pc = @intCast(wasm_pc),
                .stack_map = stack_map,
            });
        },
        .epoch_check => {
            if (vm.traps_mod.getOrInitHardwareSafepointPage()) |page| {
                const page_addr = @intFromPtr(page);
                try self.emitSlice(&[_]u8{ 0x49, 0xBB });
                try self.emitImm64(@intCast(page_addr));
                try self.emitSlice(&[_]u8{ 0x41, 0x85, 0x03 });
            }

            try self.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), self.contextBaseReg(), self.contextOffset(), true);

            try self.emitSlice(&[_]u8{ 0x4D, 0x8B, 0x1B });

            // GC Phase 3.2: the GC safepoint poll rides on the
            // epoch check (entries and loop headers). r11 holds
            // the Store here and still holds it afterwards.
            try gc_eh.emitGcPollCheck(self);

            const epoch_ptr_offset: i32 = @intCast(STORE_EPOCH_PTR_OFFSET);
            try self.emitSlice(&[_]u8{ 0x4D, 0x8B, 0x93 });
            try self.emitImm32(epoch_ptr_offset);

            try self.emitSlice(&[_]u8{ 0x4D, 0x85, 0xD2 });
            try self.emitSlice(&[_]u8{ 0x74, 0x19 });
            try self.emitSlice(&[_]u8{ 0x4D, 0x8B, 0x12 });

            const deadline_offset: i32 = @intCast(STORE_EPOCH_DEADLINE_OFFSET);
            try self.emitSlice(&[_]u8{ 0x4D, 0x3B, 0x93 });
            try self.emitImm32(deadline_offset);

            try self.emitSlice(&[_]u8{ 0x72, 0x0D });

            try self.emitSlice(&[_]u8{ 0x49, 0xBA });
            try self.emitImm64(@intCast(@intFromPtr(&triggerEpochDeadline)));
            try self.emitSlice(&[_]u8{ 0x41, 0xFF, 0xE2 });
        },
        .deopt_trap => {
            const offset_rcx = self.contextOffset() + (if (self.is_leaf_no_frame) @as(i32, 8) else 0);

            // Preserve original r11 on stack before using r11 as JitContext*
            try self.emitSlice(&[_]u8{ 0x41, 0x53 }); // push r11
            try self.emitMemOp(&[_]u8{0x8B}, 11, self.contextBaseReg(), offset_rcx, true);

            const offset_deopt_ctx = @offsetOf(JitContext, "deopt_ctx");
            const offset_rax = offset_deopt_ctx + @offsetOf(CpuContext, "rax");
            const offset_rbx = offset_deopt_ctx + @offsetOf(CpuContext, "rbx");
            const offset_rcx_ctx = offset_deopt_ctx + @offsetOf(CpuContext, "rcx");
            const offset_rdx = offset_deopt_ctx + @offsetOf(CpuContext, "rdx");
            const offset_rsi = offset_deopt_ctx + @offsetOf(CpuContext, "rsi");
            const offset_rdi = offset_deopt_ctx + @offsetOf(CpuContext, "rdi");
            const offset_rbp_ctx = offset_deopt_ctx + @offsetOf(CpuContext, "rbp");
            const offset_rsp_ctx = offset_deopt_ctx + @offsetOf(CpuContext, "rsp");
            const offset_r8 = offset_deopt_ctx + @offsetOf(CpuContext, "r8");
            const offset_r9 = offset_deopt_ctx + @offsetOf(CpuContext, "r9");
            const offset_r10 = offset_deopt_ctx + @offsetOf(CpuContext, "r10");
            const offset_r11_ctx = offset_deopt_ctx + @offsetOf(CpuContext, "r11");
            const offset_r12 = offset_deopt_ctx + @offsetOf(CpuContext, "r12");
            const offset_r13 = offset_deopt_ctx + @offsetOf(CpuContext, "r13");
            const offset_r14 = offset_deopt_ctx + @offsetOf(CpuContext, "r14");
            const offset_r15 = offset_deopt_ctx + @offsetOf(CpuContext, "r15");

            try self.emitMemOp(&[_]u8{0x89}, 0, 11, @intCast(offset_rax), true);
            try self.emitMemOp(&[_]u8{0x89}, 3, 11, @intCast(offset_rbx), true);
            try self.emitMemOp(&[_]u8{0x89}, 1, 11, @intCast(offset_rcx_ctx), true);
            try self.emitMemOp(&[_]u8{0x89}, 2, 11, @intCast(offset_rdx), true);
            try self.emitMemOp(&[_]u8{0x89}, 6, 11, @intCast(offset_rsi), true);
            try self.emitMemOp(&[_]u8{0x89}, 7, 11, @intCast(offset_rdi), true);
            try self.emitMemOp(&[_]u8{0x89}, 5, 11, @intCast(offset_rbp_ctx), true);
            try self.emitMemOp(&[_]u8{0x89}, 8, 11, @intCast(offset_r8), true);
            try self.emitMemOp(&[_]u8{0x89}, 9, 11, @intCast(offset_r9), true);
            try self.emitMemOp(&[_]u8{0x89}, 10, 11, @intCast(offset_r10), true);
            try self.emitMemOp(&[_]u8{0x89}, 12, 11, @intCast(offset_r12), true);
            try self.emitMemOp(&[_]u8{0x89}, 13, 11, @intCast(offset_r13), true);
            try self.emitMemOp(&[_]u8{0x89}, 14, 11, @intCast(offset_r14), true);
            try self.emitMemOp(&[_]u8{0x89}, 15, 11, @intCast(offset_r15), true);

            // Capture original rsp (+8 due to pushed r11) and popped original r11 via rax
            try self.emitMemOp(&[_]u8{0x8D}, 0, 4, 8, true); // lea rax, [rsp + 8]
            try self.emitMemOp(&[_]u8{0x89}, 0, 11, @intCast(offset_rsp_ctx), true);
            try self.emit(0x58); // pop rax (original r11)
            try self.emitMemOp(&[_]u8{0x89}, 0, 11, @intCast(offset_r11_ctx), true);

            const offset_deopt_pc = @offsetOf(JitContext, "deopt_pc");
            try self.emitMemOp(&[_]u8{0xC7}, 0, 11, @intCast(offset_deopt_pc), false);
            try self.emitImm32(@bitCast(instr.jump_target));
            try self.emitMemOp(&[_]u8{0xC7}, 0, 11, @intCast(offset_deopt_pc + 4), false);
            try self.emitImm32(0);

            const offset_deopt_func_idx = @offsetOf(JitContext, "deopt_func_idx");
            try self.emitMemOp(&[_]u8{0xC7}, 0, 11, @intCast(offset_deopt_func_idx), false);
            try self.emitImm32(@bitCast(self.func_idx));

            const num_locals: u32 = if (instr.imm > 0) @intCast(@min(instr.imm, 64)) else 0;
            const offset_deopt_locals = @offsetOf(JitContext, "deopt_locals");
            var local_idx: u32 = 0;
            while (local_idx < num_locals) : (local_idx += 1) {
                const offset = -@as(i32, @intCast((local_idx + 1) * 8));
                try self.emitMemOp(&[_]u8{0x8B}, 0, 5, offset, true);
                const disp: i32 = @intCast(offset_deopt_locals + local_idx * 8);
                try self.emitMemOp(&[_]u8{0x89}, 0, 11, disp, true);
            }

            const arg0_reg = if (builtin.os.tag == .windows) @backingInt(X64Reg.rcx) else @backingInt(X64Reg.rdi);
            try self.emitMovRegReg(arg0_reg, @backingInt(X64Reg.r11), 64);

            // Enforce 16-byte stack alignment prior to ABI shadow space / C helper call.
            // Epilogue restores rsp from rbp cleanly after jmp.
            try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xE4, 0xF0 }); // and rsp, -16
            if (builtin.os.tag == .windows) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, 0x20 });
            }
            try self.emitSlice(&[_]u8{ 0x49, 0xBA });
            try self.emitImm64(@intCast(@intFromPtr(&jitDeoptInPlace)));
            try self.emitSlice(&[_]u8{ 0x41, 0xFF, 0xD2 });
            if (builtin.os.tag == .windows) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, 0x20 });
            }
            try self.emit(0xE9);
            try self.jump_patches.append(.{
                .patch_pos = self.code.items.len,
                .target_label = 0xFFFFFFFE,
            });
            try self.emitImm32(0);

            var stack_map = StackMap.init(self.allocator);
            errdefer stack_map.deinit();
            for (self.reg_map, 0..) |phys_reg, vreg_idx| {
                try stack_map.vreg_to_reg.put(@intCast(vreg_idx), phys_reg);
            }
            try self.deopt_metadata.append(.{
                .pc = instr.jump_target,
                .stack_map = stack_map,
            });
        },
        .ret => {
            try self.emit(0xC3);
        },
        .ud2 => {
            try self.emitSlice(&[_]u8{ 0x0F, 0x0B });
        },
        .oob_trap => {
            try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xE4, 0xF0 }); // and rsp, -16
            if (builtin.os.tag == .windows) {
                try self.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, 0x20 });
            }
            try self.emitSlice(&[_]u8{ 0x49, 0xBA });
            try self.emitImm64(@intCast(@intFromPtr(&triggerOobTrap)));
            try self.emitSlice(&[_]u8{ 0x41, 0xFF, 0xD2 });
        },
        .lfence => {
            try self.emitSlice(&[_]u8{ 0x0F, 0xAE, 0xE8 });
        },
        .mfence => {
            try self.emitSlice(&[_]u8{ 0x0F, 0xAE, 0xF0 });
        },
        .mark_dirty_page => {
            try emitMarkDirtyPage(self, instr);
        },
        .wrpkru => {
            const val: u32 = @truncate(@as(u64, @bitCast(instr.imm)));
            if (instr.op_size == 1) {
                try emitWrpkruBody(self, val, instr.has_index);
            } else {
                try emitConfiguredWrpkru(self, val, instr.has_index);
            }
        },
        .rdpkru => {
            const allow = (instr.op_size == 1) or (self.enable_mpk and @import("../../vm/hardware_sandbox.zig").HardwareSandbox.detectMpkSupport());
            if (allow) {
                try self.emitSlice(&[_]u8{ 0x31, 0xC9 }); // xor ecx, ecx
                try self.emitRdpkru();
                if (instr.rd != @backingInt(X64Reg.rax)) {
                    try self.emitMovRegReg(instr.rd, @backingInt(X64Reg.rax), 32);
                }
            }
        },
        .nop => {
            try self.emit(0x90);
        },
        else => return false,
    }
    return true;
}
