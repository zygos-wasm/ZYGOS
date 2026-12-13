const std = @import("std");
const builtin = @import("builtin");
const module = @import("../module.zig");
const types = @import("../types.zig");
const errors = @import("../errors.zig");
const disp = @import("dispatcher.zig");
const mem_manager = @import("mem_manager.zig");
const bg_artifacts = @import("dispatcher/bg_artifacts.zig");
const osr_mod = @import("osr.zig");
const gc_mod = @import("../gc.zig");
const gc_sp = @import("gc_statepoints.zig");

pub const ExecutableMemory = @import("../aot/memory.zig").ExecutableMemory;

fn patchLazyCall(code: []u8, code_base: usize, patch: disp.CallPatch, target_addr: usize) bool {
    if (patch.patch_pos + 4 > code.len) return false;
    if (comptime builtin.cpu.arch == .aarch64) {
        const diff = @as(i128, @intCast(target_addr)) - @as(i128, @intCast(code_base + patch.patch_pos));
        const word_off = diff >> 2;
        if (word_off < -(1 << 25) or word_off >= (1 << 25)) return false;
        const imm26: u32 = @bitCast(@as(i32, @intCast(word_off)));
        const orig_word = std.mem.readInt(u32, code[patch.patch_pos..][0..4], .little);
        const bl_word: u32 = (orig_word & 0xFC000000) | (imm26 & 0x03FFFFFF);
        std.mem.writeInt(u32, code[patch.patch_pos..][0..4], bl_word, .little);
    } else if (comptime builtin.cpu.arch == .riscv64) {
        const diff = @as(i128, @intCast(target_addr)) - @as(i128, @intCast(code_base + patch.patch_pos));
        if (@mod(diff, 2) != 0 or diff < -(1 << 20) or diff >= (1 << 20)) return false;
        const uimm: u32 = @bitCast(@as(i32, @intCast(diff)));
        const orig_word = std.mem.readInt(u32, code[patch.patch_pos..][0..4], .little);
        const jal_word: u32 = (((uimm >> 20) & 1) << 31) |
            (((uimm >> 1) & 0x3FF) << 21) |
            (((uimm >> 11) & 1) << 20) |
            (((uimm >> 12) & 0xFF) << 12) |
            (orig_word & 0x00000FFF);
        std.mem.writeInt(u32, code[patch.patch_pos..][0..4], jal_word, .little);
    } else {
        const next_pc = code_base + patch.patch_pos + 4;
        const diff = @as(i128, @intCast(target_addr)) - @as(i128, @intCast(next_pc));
        if (diff < std.math.minInt(i32) or diff > std.math.maxInt(i32)) return false;
        std.mem.writeInt(i32, code[patch.patch_pos..][0..4], @intCast(diff), .little);
    }
    return true;
}

/// Callback invoked by per-function lazy JIT trampolines on first call.
pub fn lazyCompileStubTrampoline(dispatcher: *disp.JitDispatcher, func_idx: u32) callconv(.c) usize {
    const ptr = dispatcher.compileLazyFunction(func_idx) catch |err| {
        @import("../vm/traps.zig").pending_trap_error = err;
        disp.triggerOobTrap();
    };
    return @intFromPtr(ptr);
}

/// Encodes an x86_64 lazy trampoline stub into `buf`, preserving all GP and XMM argument
/// registers across `lazyCompileStubTrampoline`, and returns the emitted byte length.
pub fn emitLazyTrampolineStubBytesX64(
    buf: []u8,
    stub_addr: u64,
    slot_addr: u64,
    disp_addr: u64,
    cb_addr: u64,
    func_idx: u32,
) usize {
    var pos: usize = 0;
    const emitBytes = struct {
        fn push(b: []u8, p: *usize, data: []const u8) void {
            @memcpy(b[p.* .. p.* + data.len], data);
            p.* += data.len;
        }
        fn push64(b: []u8, p: *usize, val: u64) void {
            std.mem.writeInt(u64, b[p.*..][0..8], val, .little);
            p.* += 8;
        }
        fn push32(b: []u8, p: *usize, val: u32) void {
            std.mem.writeInt(u32, b[p.*..][0..4], val, .little);
            p.* += 4;
        }
    };

    // endbr64
    emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x1E, 0xFA });
    // mov r10, slot_addr
    emitBytes.push(buf, &pos, &.{ 0x49, 0xBA });
    emitBytes.push64(buf, &pos, slot_addr);
    // mov r10, [r10]
    emitBytes.push(buf, &pos, &.{ 0x4D, 0x8B, 0x12 });
    // mov r11, stub_addr
    emitBytes.push(buf, &pos, &.{ 0x49, 0xBB });
    emitBytes.push64(buf, &pos, stub_addr);
    // cmp r10, r11
    emitBytes.push(buf, &pos, &.{ 0x4D, 0x39, 0xDA });
    // je slow_path (rel8 = 3 bytes over jmp r10)
    emitBytes.push(buf, &pos, &.{ 0x74, 0x03 });
    // jmp r10
    emitBytes.push(buf, &pos, &.{ 0x41, 0xFF, 0xE2 });

    // slow_path:
    if (comptime builtin.os.tag == .windows) {
        // Save GP arg regs (rcx, rdx, r8, r9 = 32B) -> rsp = 16k + 8.
        emitBytes.push(buf, &pos, &.{ 0x51, 0x52, 0x41, 0x50, 0x41, 0x51 });
        // Allocate 32B shadow space + 64B XMM0..XMM3 save area + 8B alignment (104 = 0x68).
        emitBytes.push(buf, &pos, &.{ 0x48, 0x83, 0xEC, 0x68 });
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x7F, 0x44, 0x24, 0x20 }); // movdqu [rsp+32], xmm0
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x7F, 0x4C, 0x24, 0x30 }); // movdqu [rsp+48], xmm1
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x7F, 0x54, 0x24, 0x40 }); // movdqu [rsp+64], xmm2
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x7F, 0x5C, 0x24, 0x50 }); // movdqu [rsp+80], xmm3
        // mov rcx, disp_addr; mov edx, func_idx
        emitBytes.push(buf, &pos, &.{ 0x48, 0xB9 });
        emitBytes.push64(buf, &pos, disp_addr);
        emitBytes.push(buf, &pos, &.{0xBA});
        emitBytes.push32(buf, &pos, func_idx);
        // mov rax, cb_addr; call rax
        emitBytes.push(buf, &pos, &.{ 0x48, 0xB8 });
        emitBytes.push64(buf, &pos, cb_addr);
        emitBytes.push(buf, &pos, &.{ 0xFF, 0xD0 });
        // mov r10, rax
        emitBytes.push(buf, &pos, &.{ 0x49, 0x89, 0xC2 });
        // Restore XMM0..XMM3, release 104B frame, pop GP arg regs
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x6F, 0x44, 0x24, 0x20 }); // movdqu xmm0, [rsp+32]
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x6F, 0x4C, 0x24, 0x30 }); // movdqu xmm1, [rsp+48]
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x6F, 0x54, 0x24, 0x40 }); // movdqu xmm2, [rsp+64]
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x6F, 0x5C, 0x24, 0x50 }); // movdqu xmm3, [rsp+80]
        emitBytes.push(buf, &pos, &.{ 0x48, 0x83, 0xC4, 0x68 });
        emitBytes.push(buf, &pos, &.{ 0x41, 0x59, 0x41, 0x58, 0x5A, 0x59 });
    } else {
        // Save SysV GP arg regs (rdi, rsi, rdx, rcx, r8, r9 = 48B) -> rsp = 16k + 8.
        emitBytes.push(buf, &pos, &.{ 0x57, 0x56, 0x52, 0x51, 0x41, 0x50, 0x41, 0x51 });
        // Allocate 128B XMM0..XMM7 save area + 8B alignment (136 = 0x88).
        emitBytes.push(buf, &pos, &.{ 0x48, 0x81, 0xEC, 0x88, 0x00, 0x00, 0x00 });
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x7F, 0x04, 0x24 }); // movdqu [rsp+0], xmm0
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x7F, 0x4C, 0x24, 0x10 }); // movdqu [rsp+16], xmm1
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x7F, 0x54, 0x24, 0x20 }); // movdqu [rsp+32], xmm2
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x7F, 0x5C, 0x24, 0x30 }); // movdqu [rsp+48], xmm3
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x7F, 0x64, 0x24, 0x40 }); // movdqu [rsp+64], xmm4
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x7F, 0x6C, 0x24, 0x50 }); // movdqu [rsp+80], xmm5
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x7F, 0x74, 0x24, 0x60 }); // movdqu [rsp+96], xmm6
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x7F, 0x7C, 0x24, 0x70 }); // movdqu [rsp+112], xmm7
        // mov rdi, disp_addr; mov esi, func_idx
        emitBytes.push(buf, &pos, &.{ 0x48, 0xBF });
        emitBytes.push64(buf, &pos, disp_addr);
        emitBytes.push(buf, &pos, &.{0xBE});
        emitBytes.push32(buf, &pos, func_idx);
        // mov rax, cb_addr; call rax
        emitBytes.push(buf, &pos, &.{ 0x48, 0xB8 });
        emitBytes.push64(buf, &pos, cb_addr);
        emitBytes.push(buf, &pos, &.{ 0xFF, 0xD0 });
        // mov r10, rax
        emitBytes.push(buf, &pos, &.{ 0x49, 0x89, 0xC2 });
        // Restore XMM0..XMM7, release 136B frame, pop GP arg regs
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x6F, 0x04, 0x24 });
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x6F, 0x4C, 0x24, 0x10 });
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x6F, 0x54, 0x24, 0x20 });
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x6F, 0x5C, 0x24, 0x30 });
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x6F, 0x64, 0x24, 0x40 });
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x6F, 0x6C, 0x24, 0x50 });
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x6F, 0x74, 0x24, 0x60 });
        emitBytes.push(buf, &pos, &.{ 0xF3, 0x0F, 0x6F, 0x7C, 0x24, 0x70 });
        emitBytes.push(buf, &pos, &.{ 0x48, 0x81, 0xC4, 0x88, 0x00, 0x00, 0x00 });
        emitBytes.push(buf, &pos, &.{ 0x41, 0x59, 0x41, 0x58, 0x59, 0x5A, 0x5E, 0x5F });
    }
    // jmp r10
    emitBytes.push(buf, &pos, &.{ 0x41, 0xFF, 0xE2 });
    return pos;
}

/// Encodes an AArch64 (ARM64) lazy trampoline stub into `buf`, preserving `x0..x7`, `x29`,
/// `x30`, and `q0..q7` (covering `d0..d7`) across `lazyCompileStubTrampoline`, and returns byte length.
pub fn emitLazyTrampolineStubBytesArm64(
    buf: []u8,
    stub_addr: u64,
    slot_addr: u64,
    disp_addr: u64,
    cb_addr: u64,
    func_idx: u32,
) usize {
    var pos: usize = 0;
    const arm = struct {
        fn word(b: []u8, p: *usize, w: u32) void {
            std.mem.writeInt(u32, b[p.*..][0..4], w, .little);
            p.* += 4;
        }
        fn movImm64(b: []u8, p: *usize, rd: u5, val: u64) void {
            word(b, p, 0xD2800000 | ((@as(u32, @truncate(val)) & 0xFFFF) << 5) | rd); // MOVZ Xd, imm16, LSL #0
            word(b, p, 0xF2A00000 | ((@as(u32, @truncate(val >> 16)) & 0xFFFF) << 5) | rd); // MOVK LSL #16
            word(b, p, 0xF2C00000 | ((@as(u32, @truncate(val >> 32)) & 0xFFFF) << 5) | rd); // MOVK LSL #32
            word(b, p, 0xF2E00000 | ((@as(u32, @truncate(val >> 48)) & 0xFFFF) << 5) | rd); // MOVK LSL #48
        }
        fn movImm32(b: []u8, p: *usize, rd: u5, val: u32) void {
            word(b, p, 0x52800000 | ((val & 0xFFFF) << 5) | rd); // MOVZ Wd, imm16, LSL #0
            word(b, p, 0x72A00000 | (((val >> 16) & 0xFFFF) << 5) | rd); // MOVK Wd, imm16, LSL #16
        }
        fn stpXPre(b: []u8, p: *usize, rt1: u5, rt2: u5, rn: u5, imm7: i7) void {
            const off: u32 = @as(u32, @bitCast(@as(i32, imm7))) & 0x7F;
            word(b, p, 0xA9800000 | (off << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | rt1);
        }
        fn ldpXPost(b: []u8, p: *usize, rt1: u5, rt2: u5, rn: u5, imm7: i7) void {
            const off: u32 = @as(u32, @bitCast(@as(i32, imm7))) & 0x7F;
            word(b, p, 0xA8C00000 | (off << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | rt1);
        }
        fn stpXOff(b: []u8, p: *usize, rt1: u5, rt2: u5, rn: u5, imm7: i7) void {
            const off: u32 = @as(u32, @bitCast(@as(i32, imm7))) & 0x7F;
            word(b, p, 0xA9000000 | (off << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | rt1);
        }
        fn ldpXOff(b: []u8, p: *usize, rt1: u5, rt2: u5, rn: u5, imm7: i7) void {
            const off: u32 = @as(u32, @bitCast(@as(i32, imm7))) & 0x7F;
            word(b, p, 0xA9400000 | (off << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | rt1);
        }
        fn stpQOff(b: []u8, p: *usize, qt1: u5, qt2: u5, rn: u5, imm7: i7) void {
            const off: u32 = @as(u32, @bitCast(@as(i32, imm7))) & 0x7F;
            word(b, p, 0xAD000000 | (off << 15) | (@as(u32, qt2) << 10) | (@as(u32, rn) << 5) | qt1);
        }
        fn ldpQOff(b: []u8, p: *usize, qt1: u5, qt2: u5, rn: u5, imm7: i7) void {
            const off: u32 = @as(u32, @bitCast(@as(i32, imm7))) & 0x7F;
            word(b, p, 0xAD400000 | (off << 15) | (@as(u32, qt2) << 10) | (@as(u32, rn) << 5) | qt1);
        }
    };

    // bti c
    arm.word(buf, &pos, 0xD503245F);
    // mov x16, slot_addr; ldr x16, [x16]
    arm.movImm64(buf, &pos, 16, slot_addr);
    arm.word(buf, &pos, 0xF9400000 | (@as(u32, 16) << 5) | 16);
    // mov x17, stub_addr; cmp x16, x17
    arm.movImm64(buf, &pos, 17, stub_addr);
    arm.word(buf, &pos, 0xEB11021F);
    // b.eq slow_path (+8 bytes past br x16)
    arm.word(buf, &pos, 0x54000040);
    // br x16
    arm.word(buf, &pos, 0xD61F0200);

    // slow_path: save x29, x30, x0..x7, q0..q7 (d0..d7) in a 208-byte 16B-aligned frame.
    arm.stpXPre(buf, &pos, 29, 30, 31, -26);
    arm.stpXOff(buf, &pos, 0, 1, 31, 2);
    arm.stpXOff(buf, &pos, 2, 3, 31, 4);
    arm.stpXOff(buf, &pos, 4, 5, 31, 6);
    arm.stpXOff(buf, &pos, 6, 7, 31, 8);
    arm.stpQOff(buf, &pos, 0, 1, 31, 5);
    arm.stpQOff(buf, &pos, 2, 3, 31, 7);
    arm.stpQOff(buf, &pos, 4, 5, 31, 9);
    arm.stpQOff(buf, &pos, 6, 7, 31, 11);

    // x0 = dispatcher, w1 = func_idx, x16 = lazyCompileStubTrampoline; blr x16
    arm.movImm64(buf, &pos, 0, disp_addr);
    arm.movImm32(buf, &pos, 1, func_idx);
    arm.movImm64(buf, &pos, 16, cb_addr);
    arm.word(buf, &pos, 0xD63F0200); // blr x16
    // mov x16, x0
    arm.word(buf, &pos, 0xAA0003F0);

    // Restore q0..q7, x0..x7, x29, x30 and tail-branch to x16
    arm.ldpQOff(buf, &pos, 6, 7, 31, 11);
    arm.ldpQOff(buf, &pos, 4, 5, 31, 9);
    arm.ldpQOff(buf, &pos, 2, 3, 31, 7);
    arm.ldpQOff(buf, &pos, 0, 1, 31, 5);
    arm.ldpXOff(buf, &pos, 6, 7, 31, 8);
    arm.ldpXOff(buf, &pos, 4, 5, 31, 6);
    arm.ldpXOff(buf, &pos, 2, 3, 31, 4);
    arm.ldpXOff(buf, &pos, 0, 1, 31, 2);
    arm.ldpXPost(buf, &pos, 29, 30, 31, 26);
    arm.word(buf, &pos, 0xD61F0200); // br x16
    return pos;
}

/// Emits a per-function x86_64 or ARM64 trampoline stub inside the dispatcher's slab allocator.
/// Fast path checks `code_ptr_slot` and tail-jumps if already compiled; slow path compiles
/// on demand via `lazyCompileStubTrampoline`, restores all arg registers, and tail-jumps.
pub fn emitLazyTrampolineStub(
    slab_alloc: *mem_manager.JitSlabAllocator,
    dispatcher: *disp.JitDispatcher,
    code_ptr_slot: *std.atomic.Value(usize),
    func_idx: u32,
) ![*]const u8 {
    if (comptime builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) {
        return error.UnsupportedArchitecture;
    }

    const max_stub_bytes: usize = 256;
    const alloc = try slab_alloc.reserveCode(max_stub_bytes);
    const stub_addr: u64 = @intFromPtr(alloc.ptr);
    const slot_addr: u64 = @intFromPtr(code_ptr_slot);
    const disp_addr: u64 = @intFromPtr(dispatcher);
    const cb_addr: u64 = @intFromPtr(&lazyCompileStubTrampoline);
    const buf = alloc.ptr[0..max_stub_bytes];

    const pos: usize = if (comptime builtin.cpu.arch == .aarch64)
        emitLazyTrampolineStubBytesArm64(buf, stub_addr, slot_addr, disp_addr, cb_addr, func_idx)
    else
        emitLazyTrampolineStubBytesX64(buf, stub_addr, slot_addr, disp_addr, cb_addr, func_idx);

    try slab_alloc.publishCode(alloc, pos);
    return alloc.ptr;
}

/// Lazy On-Demand JIT Compiler Engine
pub const LazyJitCompiler = struct {
    allocator: std.mem.Allocator,
    compiled_stubs: std.AutoHashMap(u32, *const anyopaque),
    allocated_memories: std.ArrayList(ExecutableMemory),
    slab_alloc: ?*mem_manager.JitSlabAllocator = null,
    mutex: module.BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator) LazyJitCompiler {
        return .{
            .allocator = allocator,
            .compiled_stubs = std.AutoHashMap(u32, *const anyopaque).init(allocator),
            .allocated_memories = .empty,
        };
    }

    pub fn deinit(self: *LazyJitCompiler) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.allocated_memories.items) |*m| {
            m.deinit();
        }
        self.allocated_memories.deinit(self.allocator);
        self.compiled_stubs.deinit();
    }

    fn installCompiledCode(
        self: *LazyJitCompiler,
        func_idx: u32,
        code: []const u8,
        patches: []const disp.CallPatch,
        dispatcher_table: ?[]?*const anyopaque,
        atomic_ptrs: ?[]std.atomic.Value(usize),
    ) ![*]const u8 {
        if (self.slab_alloc) |slab| {
            const alloc = try slab.reserveCode(code.len);
            const code_slice = alloc.ptr[0..code.len];
            @memcpy(code_slice, code);

            for (patches) |patch| {
                const target_addr: usize = if (patch.target_func_idx == func_idx)
                    @intFromPtr(alloc.ptr)
                else if (self.compiled_stubs.get(patch.target_func_idx)) |stub_ptr|
                    @intFromPtr(stub_ptr)
                else if (atomic_ptrs) |ap| blk: {
                    if (patch.target_func_idx >= ap.len) return error.UnresolvedCallTarget;
                    const addr = ap[patch.target_func_idx].load(.acquire);
                    if (addr == 0) return error.UnresolvedCallTarget;
                    break :blk addr;
                } else if (dispatcher_table) |dt| blk: {
                    if (patch.target_func_idx >= dt.len) return error.UnresolvedCallTarget;
                    const entry_ptr = @atomicLoad(?*const anyopaque, &dt[patch.target_func_idx], .acquire) orelse return error.UnresolvedCallTarget;
                    break :blk @intFromPtr(entry_ptr);
                } else return error.UnresolvedCallTarget;

                if (!patchLazyCall(code_slice, @intFromPtr(alloc.ptr), patch, target_addr)) {
                    try slab.publishCode(alloc, code.len);
                    return error.CallTargetOutOfRange;
                }
            }

            try slab.publishCode(alloc, code.len);
            return alloc.ptr;
        }

        var mem = try ExecutableMemory.init(self.allocator, code.len);
        var mem_owned = true;
        errdefer if (mem_owned) mem.deinit();

        try mem.makeWritable();
        const code_slice = mem.ptr[0..code.len];
        @memcpy(code_slice, code);

        for (patches) |patch| {
            const target_addr: usize = if (patch.target_func_idx == func_idx)
                @intFromPtr(mem.ptr)
            else if (self.compiled_stubs.get(patch.target_func_idx)) |stub_ptr|
                @intFromPtr(stub_ptr)
            else if (atomic_ptrs) |ap| blk: {
                if (patch.target_func_idx >= ap.len) return error.UnresolvedCallTarget;
                const addr = ap[patch.target_func_idx].load(.acquire);
                if (addr == 0) return error.UnresolvedCallTarget;
                break :blk addr;
            } else if (dispatcher_table) |dt| blk: {
                if (patch.target_func_idx >= dt.len) return error.UnresolvedCallTarget;
                const entry_ptr = @atomicLoad(?*const anyopaque, &dt[patch.target_func_idx], .acquire) orelse return error.UnresolvedCallTarget;
                break :blk @intFromPtr(entry_ptr);
            } else return error.UnresolvedCallTarget;

            if (!patchLazyCall(code_slice, @intFromPtr(mem.ptr), patch, target_addr)) {
                return error.CallTargetOutOfRange;
            }
        }

        mem_manager.flushInstructionCache(mem.ptr, code.len);
        try mem.makeExecutable();

        const ptr: [*]const u8 = mem.ptr;
        try self.allocated_memories.append(self.allocator, mem);
        mem_owned = false;
        return ptr;
    }

    /// Compiles a target function lazily on first invocation and patches dispatcher table
    pub fn compileOnDemand(self: *LazyJitCompiler, mod: *const module.Module, func_idx: u32, dispatcher_table: []?*const anyopaque) !*const anyopaque {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.compiled_stubs.get(func_idx)) |ptr| {
            return ptr;
        }

        const spec = try bg_artifacts.resolveModuleFuncSpec(mod, func_idx);
        var compile_res = try disp.compileFunctionJitWithIcOffsetExt(
            self.allocator,
            spec.func_type,
            spec.code,
            spec.imported_funcs,
            func_idx,
            .baseline,
            spec.is_mem64,
            mod,
            false,
            false,
            0,
        );
        defer self.allocator.free(compile_res.code);
        defer disp.freeDeoptMetadata(&compile_res.deopt_metadata);
        defer compile_res.call_patches.deinit();
        defer self.allocator.free(compile_res.exception_table);
        // This path installs code without a dispatcher entry or a
        // store, so its statepoints cannot be registered; the slices
        // are released here (documented Phase 2 limitation).
        defer gc_sp.freeSites(self.allocator, compile_res.gc_statepoints);
        defer self.allocator.free(compile_res.gc_root_locations);
        if (compile_res.code.len == 0) return error.CompilationFailed;

        const code_ptr = try self.installCompiledCode(
            func_idx,
            compile_res.code,
            compile_res.call_patches.items,
            dispatcher_table,
            null,
        );

        const ptr: *const anyopaque = @ptrCast(code_ptr);
        try self.compiled_stubs.put(func_idx, ptr);

        if (func_idx < dispatcher_table.len) {
            @atomicStore(?*const anyopaque, &dispatcher_table[func_idx], ptr, .release);
        }

        return ptr;
    }

    /// Compiles a target function lazily for an active `JitDispatcher`, installing
    /// machine code in its RX slab, registering OSR loop entries, and updating `jit_code_ptrs`.
    pub fn compileForDispatcher(
        self: *LazyJitCompiler,
        dispatcher: *disp.JitDispatcher,
        func_idx: u32,
        constant_time: bool,
        tsan_enabled: bool,
    ) !*const anyopaque {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.compiled_stubs.get(func_idx)) |ptr| {
            return ptr;
        }

        const mod = dispatcher.module orelse return error.InvalidFunctionIndex;
        const spec = try bg_artifacts.resolveModuleFuncSpec(mod, func_idx);

        var ic_offset: u32 = 0;
        dispatcher.lockShared();
        for (dispatcher.compiled_funcs.items) |f| {
            if (f.func_idx == func_idx) {
                ic_offset = f.ic_index_offset;
                break;
            }
        }
        dispatcher.unlockShared();

        var osr_entries: ?[]osr_mod.OsrEntry = null;
        defer if (osr_entries) |oe| bg_artifacts.freeOsrEntriesSlice(self.allocator, oe);

        var compile_res = try disp.call_bridge.compileFunctionJitFull(
            self.allocator,
            spec.func_type,
            spec.code,
            spec.imported_funcs,
            func_idx,
            .baseline,
            spec.is_mem64,
            mod,
            constant_time,
            tsan_enabled,
            ic_offset,
            .{},
            &osr_entries,
        );
        defer self.allocator.free(compile_res.code);
        var deopt_owned = true;
        defer if (deopt_owned) disp.freeDeoptMetadata(&compile_res.deopt_metadata);
        defer compile_res.call_patches.deinit();
        var exc_owned = true;
        defer if (exc_owned) self.allocator.free(compile_res.exception_table);
        var gc_owned = true;
        defer if (gc_owned) {
            gc_sp.freeSites(self.allocator, compile_res.gc_statepoints);
            self.allocator.free(compile_res.gc_root_locations);
        };
        if (compile_res.code.len == 0) return error.CompilationFailed;

        const code_ptr = try self.installCompiledCode(
            func_idx,
            compile_res.code,
            compile_res.call_patches.items,
            null,
            dispatcher.jit_code_ptrs,
        );

        const any_ptr: *const anyopaque = @ptrCast(code_ptr);
        try self.compiled_stubs.put(func_idx, any_ptr);

        dispatcher.lock();
        defer dispatcher.unlock();

        bg_artifacts.installDeoptMetadata(self.allocator, &dispatcher.deopt_metadata, &compile_res.deopt_metadata, func_idx);
        deopt_owned = false;

        if (osr_entries) |oe| {
            if (oe.len > 0) {
                bg_artifacts.installOsrEntries(&dispatcher.osr_entries, oe, code_ptr);
            }
        }

        var updated = false;
        for (dispatcher.compiled_funcs.items) |*f| {
            if (f.func_idx == func_idx) {
                self.allocator.free(f.exception_table);
                gc_sp.freeSites(self.allocator, f.gc_statepoints);
                self.allocator.free(f.gc_root_locations);
                f.exception_table = compile_res.exception_table;
                f.gc_statepoints = compile_res.gc_statepoints;
                f.gc_root_locations = compile_res.gc_root_locations;
                exc_owned = false;
                gc_owned = false;
                f.opt_ptr = @constCast(code_ptr);
                f.code_size = compile_res.code.len;
                f.prolog_size = compile_res.prolog_size;
                f.is_lazy = false;
                updated = true;
                break;
            }
        }
        if (!updated) {
            try dispatcher.compiled_funcs.append(.{
                .code_offset = 0,
                .code_size = compile_res.code.len,
                .prolog_size = compile_res.prolog_size,
                .func_idx = func_idx,
                .num_params = @intCast(spec.func_type.params.len),
                .has_return = spec.func_type.results.len > 0,
                .tier = .baseline,
                .opt_ptr = @constCast(code_ptr),
                .exception_table = compile_res.exception_table,
                .ic_index_offset = ic_offset,
                .is_lazy = false,
                .gc_statepoints = compile_res.gc_statepoints,
                .gc_root_locations = compile_res.gc_root_locations,
            });
            exc_owned = false;
            gc_owned = false;
        }

        if (func_idx < dispatcher.jit_code_ptrs.len) {
            dispatcher.jit_code_ptrs[func_idx].store(@intFromPtr(code_ptr), .release);
            dispatcher.recordPerfMapSymbol(func_idx, @intFromPtr(code_ptr), compile_res.code.len, .baseline);
        }

        for (dispatcher.attached_stores.items) |attached| {
            // One batch per function, as in the eager path: the RLE
            // table is recompressed once (GC Phase 3.1). A lazily
            // compiled function's dispatcher entry keeps code_offset
            // 0, so the raw site offsets are already absolute here.
            gc_mod.jit_registration.registerBatch(&attached.gc_heap, compile_res.gc_statepoints, 0, compile_res.gc_root_locations) catch {};
        }

        return any_ptr;
    }
};

/// Creates a Lazy-JIT `JitDispatcher` whose function slots start as compact
/// x86_64 lazy trampoline stubs that compile and tail-jump on first invocation.
pub fn compileModuleJitLazy(
    allocator: std.mem.Allocator,
    mod: *const module.Module,
    constant_time: bool,
    tsan_enabled: bool,
) !*disp.JitDispatcher {
    var imported_funcs: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) imported_funcs += 1;
    }

    var total_ic_count: u32 = 0;
    for (mod.codes) |code| {
        for (code.code) |b| {
            if (b == 0x11) total_ic_count += 1;
        }
    }

    var jit_mem = try disp.JitMemory.alloc(allocator, 4096);
    var mem_owned = true;
    errdefer if (mem_owned) jit_mem.deinit();
    try jit_mem.protectAndFlush();

    const dispatcher = try allocator.create(disp.JitDispatcher);
    var disp_cleanup = true;
    errdefer if (disp_cleanup) {
        dispatcher.deinit();
        allocator.destroy(dispatcher);
    };

    dispatcher.* = disp.JitDispatcher.init(allocator, jit_mem);
    mem_owned = false;
    dispatcher.module = mod;
    dispatcher.bg_constant_time = constant_time;
    dispatcher.bg_tsan_enabled = tsan_enabled;
    dispatcher.lazy_jit.slab_alloc = &dispatcher.slab_alloc;

    const total_funcs = mod.functions.len + imported_funcs;
    const code_ptrs = try allocator.alloc(std.atomic.Value(usize), total_funcs);
    for (code_ptrs) |*p| p.* = std.atomic.Value(usize).init(0);
    dispatcher.jit_code_ptrs = code_ptrs;

    const telemetry_slots = try allocator.alloc(bg_artifacts.FuncPerfTelemetry, total_funcs);
    for (telemetry_slots) |*slot| slot.* = .{};
    dispatcher.func_telemetry = telemetry_slots;

    const inline_cache_entries = try allocator.alloc(disp.InlineCacheEntry, total_ic_count);
    for (inline_cache_entries) |*entry| entry.* = disp.InlineCacheEntry{};
    dispatcher.inline_cache_entries = inline_cache_entries;

    var cur_ic_offset: u32 = 0;
    for (mod.codes, 0..) |code, i| {
        const func_idx = @as(u32, @intCast(i)) + imported_funcs;
        const spec = try bg_artifacts.resolveModuleFuncSpec(mod, func_idx);
        var local_ic: u32 = 0;
        for (code.code) |b| {
            if (b == 0x11) local_ic += 1;
        }

        const stub_ptr = try emitLazyTrampolineStub(
            &dispatcher.slab_alloc,
            dispatcher,
            &dispatcher.jit_code_ptrs[func_idx],
            func_idx,
        );
        dispatcher.jit_code_ptrs[func_idx].store(@intFromPtr(stub_ptr), .release);

        try dispatcher.compiled_funcs.append(.{
            .code_offset = 0,
            .code_size = 0,
            .prolog_size = 0,
            .func_idx = func_idx,
            .num_params = @intCast(spec.func_type.params.len),
            .has_return = spec.func_type.results.len > 0,
            .tier = .baseline,
            .opt_ptr = @constCast(stub_ptr),
            .exception_table = &.{},
            .ic_index_offset = cur_ic_offset,
            .is_lazy = true,
        });
        cur_ic_offset += local_ic;
    }

    disp_cleanup = false;
    return dispatcher;
}

test "emitLazyTrampolineStubBytesArm64 emits valid BTI, register save/restore, BLR and BR X16" {
    var buf: [256]u8 = @splat(0);
    const len = emitLazyTrampolineStubBytesArm64(
        &buf,
        0x1000_2000_3000_4000,
        0x2000_3000_4000_5000,
        0x3000_4000_5000_6000,
        0x4000_5000_6000_7000,
        7,
    );
    try std.testing.expectEqual(@as(usize, 176), len);
    try std.testing.expectEqual(@as(u32, 0xD503245F), std.mem.readInt(u32, buf[0..4], .little)); // bti c
    try std.testing.expectEqual(@as(u32, 0x54000040), std.mem.readInt(u32, buf[44..48], .little)); // b.eq +8
    try std.testing.expectEqual(@as(u32, 0xD61F0200), std.mem.readInt(u32, buf[48..52], .little)); // br x16 (fast path)
    try std.testing.expectEqual(@as(u32, 0xD61F0200), std.mem.readInt(u32, buf[len - 4 ..][0..4], .little)); // br x16 (slow path)
}

test "LazyJitCompiler preserves XMM/FP args across lazy trampoline compilation" {
    if (comptime builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return;
    if (comptime builtin.os.tag == .freestanding) return;

    const allocator = std.testing.allocator;
    const decoder = @import("../decoder.zig");
    const vm = @import("../vm.zig");

    // func 0: (f64, f64) -> f64 returning a + b; func 1: () -> f64 calling func 0(1.5, 2.25)
    const fp_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0B, 0x02,
        0x60, 0x02, 0x7C, 0x7C, 0x01, 0x7C, // type 0: (f64, f64) -> f64
        0x60, 0x00, 0x01, 0x7C, // type 1: () -> f64
        0x03, 0x03, 0x02, 0x00,
        0x01, 0x0A, 0x20, 0x02,
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0xA0, 0x0B, // func 0: f64.add
        0x16, 0x00, // func 1:
        0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF8, 0x3F, // f64.const 1.5
        0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x40, // f64.const 2.25
        0x10, 0x00, // call 0 (hits func 0's lazy trampoline stub on first call!)
        0x0B,
    };

    var dec = decoder.Decoder.init(&fp_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = vm.Store.init(allocator);
    defer store.deinit();

    const d = try compileModuleJitLazy(allocator, &mod, false, false);
    defer {
        d.deinit();
        allocator.destroy(d);
    }

    const raw_res = try d.invoke(&store, 1, &.{});
    const res_f64: f64 = @bitCast(raw_res);
    try std.testing.expectEqual(@as(f64, 3.75), res_f64);
    try std.testing.expect(!d.compiled_funcs.items[0].is_lazy);
    try std.testing.expect(!d.compiled_funcs.items[1].is_lazy);
}
