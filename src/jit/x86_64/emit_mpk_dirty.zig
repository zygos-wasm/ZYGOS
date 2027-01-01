const std = @import("std");
const vm = @import("../../vm.zig");
const Store = vm.Store;
const jit = @import("../../jit_impl.zig");
const MachInstr = jit.MachInstr;
const X64Reg = jit.X64Reg;
const JitContext = jit.JitContext;
const X64Encoder = @import("encoder.zig").X64Encoder;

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

pub fn emitWrpkruBody(self: *X64Encoder, pkru_val: u32, preserve_regs: bool) !void {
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

pub fn emitMarkDirtyPage(self: *X64Encoder, instr: MachInstr) !void {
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
