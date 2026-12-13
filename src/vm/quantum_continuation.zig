const std = @import("std");
const builtin = @import("builtin");

/// Saved CPU Register State for Fiber Continuations
pub const CpuRegisterState = extern struct {
    rax: usize = 0,
    rbx: usize = 0,
    rcx: usize = 0,
    rdx: usize = 0,
    rsi: usize = 0,
    rdi: usize = 0,
    rbp: usize = 0,
    rsp: usize = 0,
    r8: usize = 0,
    r9: usize = 0,
    r10: usize = 0,
    r11: usize = 0,
    r12: usize = 0,
    r13: usize = 0,
    r14: usize = 0,
    r15: usize = 0,
    rip: usize = 0,
    xmm: [10][2]u64 = @splat(@splat(0)),
    neon: [8]u64 = @splat(0),
    x19: usize = 0,
    x20: usize = 0,
    x21: usize = 0,
    x22: usize = 0,
    x23: usize = 0,
    x24: usize = 0,
    x25: usize = 0,
    x26: usize = 0,
    x27: usize = 0,
    x28: usize = 0,
    x29: usize = 0,
    x30: usize = 0,
    mxcsr: u32 = 0x1F80,
    fp_reserved: u32 = 0,
    fpcr: u64 = 0,
    fpsr: u64 = 0,
    teb_stack_base: u64 = 0,
    teb_stack_limit: u64 = 0,
    teb_dealloc_stack: u64 = 0,

    comptime {
        if (@sizeOf(usize) == 8) {
            if (@offsetOf(CpuRegisterState, "rsp") != 56) @compileError("CpuRegisterState.rsp offset mismatch");
            if (@offsetOf(CpuRegisterState, "rip") != 128) @compileError("CpuRegisterState.rip offset mismatch");
            if (@offsetOf(CpuRegisterState, "xmm") != 136) @compileError("CpuRegisterState.xmm offset mismatch");
            if (@offsetOf(CpuRegisterState, "neon") != 296) @compileError("CpuRegisterState.neon offset mismatch");
            if (@offsetOf(CpuRegisterState, "x19") != 360) @compileError("CpuRegisterState.x19 offset mismatch");
            if (@offsetOf(CpuRegisterState, "mxcsr") != 456) @compileError("CpuRegisterState.mxcsr offset mismatch");
            if (@offsetOf(CpuRegisterState, "fpcr") != 464) @compileError("CpuRegisterState.fpcr offset mismatch");
            if (@offsetOf(CpuRegisterState, "fpsr") != 472) @compileError("CpuRegisterState.fpsr offset mismatch");
            if (@offsetOf(CpuRegisterState, "teb_stack_base") != 480) @compileError("CpuRegisterState.teb_stack_base offset mismatch");
            if (@offsetOf(CpuRegisterState, "teb_stack_limit") != 488) @compileError("CpuRegisterState.teb_stack_limit offset mismatch");
            if (@offsetOf(CpuRegisterState, "teb_dealloc_stack") != 496) @compileError("CpuRegisterState.teb_dealloc_stack offset mismatch");
        }
    }
};

/// Quantum Stack Continuation Engine:
/// Industrial lock-free coroutine context switching engine with full CPU register state saving
/// (including non-volatile XMM on x86_64 and Neon on ARM64) and 16-byte stack alignment.
pub const QuantumContinuation = struct {
    registers: CpuRegisterState = .{},
    stack_buffer: []align(64) u8,
    allocator: std.mem.Allocator,
    is_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stack_size: usize,

    pub fn init(allocator: std.mem.Allocator, stack_size: usize) !QuantumContinuation {
        const buf = try allocator.allocWithOptions(u8, stack_size, std.mem.Alignment.fromByteUnits(64), null);
        @memset(buf, 0);
        var qc = QuantumContinuation{
            .stack_buffer = buf,
            .allocator = allocator,
            .stack_size = stack_size,
        };
        const base = @intFromPtr(buf.ptr);
        const top = base + stack_size;
        const aligned_sp = (top - 64) & ~@as(usize, 15);
        qc.registers.rsp = aligned_sp;
        qc.registers.rbp = aligned_sp;
        qc.registers.x29 = aligned_sp;
        qc.registers.teb_stack_base = @intCast(top);
        qc.registers.teb_stack_limit = @intCast(base);
        qc.registers.teb_dealloc_stack = @intCast(base);
        return qc;
    }

    pub fn deinit(self: *QuantumContinuation) void {
        self.allocator.free(self.stack_buffer);
    }

    /// Prepares fiber execution stack with entry function and ABI stack alignment
    pub fn setupEntry(self: *QuantumContinuation, entry_fn: *const fn () callconv(.c) void) void {
        const base = @intFromPtr(self.stack_buffer.ptr);
        const top = base + self.stack_size;
        const base_aligned = (top - 64) & ~@as(usize, 15);
        const aligned_sp = if (comptime builtin.cpu.arch == .x86_64) base_aligned - 8 else base_aligned;
        self.registers.rsp = aligned_sp;
        self.registers.rbp = base_aligned;
        self.registers.rip = @intFromPtr(entry_fn);
        self.registers.rcx = @intFromPtr(self);
        self.registers.rdi = @intFromPtr(self);
        self.registers.x29 = base_aligned;
        self.registers.x30 = @intFromPtr(entry_fn);
        self.registers.mxcsr = 0x1F80;
        self.registers.teb_stack_base = @intCast(top);
        self.registers.teb_stack_limit = @intCast(base);
        self.registers.teb_dealloc_stack = @intCast(base);
    }

    extern fn zygosSaveXmmRegs(regs: *CpuRegisterState) callconv(.c) void;
    extern fn zygosRestoreXmmRegs(regs: *const CpuRegisterState) callconv(.c) void;

    /// Lock-free native fiber context swap with authentic register persistence and stack switching
    pub noinline fn swapContextLockFree(self: *QuantumContinuation, target: *QuantumContinuation) void {
        if (target.registers.rip == 0) {
            @panic("QuantumContinuation: attempted switch to uninitialized continuation (rip == 0)");
        }

        while (target.is_active.cmpxchgWeak(false, true, .acq_rel, .acquire) != null) {
            std.Thread.yield() catch {};
        }
        self.is_active.store(false, .release);

        if (comptime builtin.cpu.arch == .x86_64) {
            zygosSaveXmmRegs(&self.registers);
            zygosRestoreXmmRegs(&target.registers);
            var self_regs_reg = @intFromPtr(&self.registers);
            var tgt_regs_reg = @intFromPtr(&target.registers);
            const win_teb_save = if (comptime builtin.os.tag == .windows)
                \\ movq %%gs:0x08, %%rax
                \\ movq %%rax, 480(%%rcx)
                \\ movq %%gs:0x10, %%rax
                \\ movq %%rax, 488(%%rcx)
                \\ movq %%gs:0x1478, %%rax
                \\ movq %%rax, 496(%%rcx)
                \\
            else
                "";
            const win_teb_restore = if (comptime builtin.os.tag == .windows)
                \\ movq 480(%%rdx), %%rax
                \\ testq %%rax, %%rax
                \\ jz 2f
                \\ movq %%rax, %%gs:0x08
                \\ movq 488(%%rdx), %%rax
                \\ movq %%rax, %%gs:0x10
                \\ movq 496(%%rdx), %%rax
                \\ movq %%rax, %%gs:0x1478
                \\ 2:
                \\
            else
                "";
            asm volatile (
                \\ movq %%rsp, 56(%%rcx)
                \\ leaq 1f(%%rip), %%rax
                \\ movq %%rax, 128(%%rcx)
                \\ movq %%rbx, 8(%%rcx)
                \\ movq %%rbp, 48(%%rcx)
                \\ movq %%r8, 64(%%rcx)
                \\ movq %%r9, 72(%%rcx)
                \\ movq %%r10, 80(%%rcx)
                \\ movq %%r11, 88(%%rcx)
                \\ movq %%r12, 96(%%rcx)
                \\ movq %%r13, 104(%%rcx)
                \\ movq %%r14, 112(%%rcx)
                \\ movq %%r15, 120(%%rcx)
                \\ movq %%rdi, 40(%%rcx)
                \\ movq %%rsi, 32(%%rcx)
                \\ stmxcsr 456(%%rcx)
                \\
            ++ win_teb_save ++
                \\
            ++ win_teb_restore ++
                \\ ldmxcsr 456(%%rdx)
                \\ movq 8(%%rdx), %%rbx
                \\ movq 48(%%rdx), %%rbp
                \\ movq 64(%%rdx), %%r8
                \\ movq 72(%%rdx), %%r9
                \\ movq 80(%%rdx), %%r10
                \\ movq 88(%%rdx), %%r11
                \\ movq 96(%%rdx), %%r12
                \\ movq 104(%%rdx), %%r13
                \\ movq 112(%%rdx), %%r14
                \\ movq 120(%%rdx), %%r15
                \\ movq 40(%%rdx), %%rdi
                \\ movq 32(%%rdx), %%rsi
                \\ movq 56(%%rdx), %%rsp
                \\ movq 128(%%rdx), %%rax
                \\ movq 16(%%rdx), %%rcx
                \\ jmpq *%%rax
                \\ 1:
                : [self_out] "={rcx}" (self_regs_reg),
                  [tgt_out] "={rdx}" (tgt_regs_reg),
                : [self_regs] "{rcx}" (self_regs_reg),
                  [tgt_regs] "{rdx}" (tgt_regs_reg),
                : .{ .rax = true, .cc = true, .memory = true });
            zygosRestoreXmmRegs(&self.registers);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            var self_regs_reg = @intFromPtr(&self.registers);
            var tgt_regs_reg = @intFromPtr(&target.registers);
            asm volatile (
                \\mov x9, sp
                \\str x9, [x2, #56]
                \\adr x9, 1f
                \\str x9, [x2, #128]
                \\stp x19, x20, [x2, #360]
                \\stp x21, x22, [x2, #376]
                \\stp x23, x24, [x2, #392]
                \\stp x25, x26, [x2, #408]
                \\stp x27, x28, [x2, #424]
                \\stp x29, x30, [x2, #440]
                \\stp d8, d9, [x2, #296]
                \\stp d10, d11, [x2, #312]
                \\stp d12, d13, [x2, #328]
                \\stp d14, d15, [x2, #344]
                \\mrs x9, fpcr
                \\mrs x10, fpsr
                \\stp x9, x10, [x2, #464]
                \\ldp x9, x10, [x1, #464]
                \\msr fpcr, x9
                \\msr fpsr, x10
                \\ldp x19, x20, [x1, #360]
                \\ldp x21, x22, [x1, #376]
                \\ldp x23, x24, [x1, #392]
                \\ldp x25, x26, [x1, #408]
                \\ldp x27, x28, [x1, #424]
                \\ldp x29, x30, [x1, #440]
                \\ldp d8, d9, [x1, #296]
                \\ldp d10, d11, [x1, #312]
                \\ldp d12, d13, [x1, #328]
                \\ldp d14, d15, [x1, #344]
                \\ldr x0, [x1, #40]
                \\ldr x9, [x1, #56]
                \\mov sp, x9
                \\ldr x9, [x1, #128]
                \\br x9
                \\1:
                : [self_out] "={x2}" (self_regs_reg),
                  [tgt_out] "={x1}" (tgt_regs_reg),
                : [self_regs] "{x2}" (self_regs_reg),
                  [tgt_regs] "{x1}" (tgt_regs_reg),
                : .{ .x0 = true, .x9 = true, .x10 = true, .nzcv = true, .memory = true });
        }
    }
};
