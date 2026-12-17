//! gdb/native_snapshot.zig - Producer for the GDB server's JIT register
//! snapshot. When a thread stops on a native trap (a planted breakpoint,
//! a single step, a hardware point), the platform trap handlers capture
//! the thread's real register context here, and the server publishes it
//! as the register file a `g` request answers with while that stop is in
//! effect. Before this producer existed, the snapshot was only ever
//! filled by hand in tests, so `g` at a native stop answered with the
//! synthetic register file instead of the stopped thread's registers.
//!
//! A capture fills jit_reg_storage and raises jit_ctx_pending; the
//! publish step lives in handleHardwareExceptionWithSiCode, which knows
//! the stop address the server reports, and resumeExecution clears the
//! publication. A capture that no reported stop consumes (a silent
//! step-over) never becomes visible to the client.
//!
//! Snapshot layout in the 20-slot register file:
//!   [0] instruction pointer        [16] instruction pointer (alias)
//!   [1] stack pointer              [17] last general register
//!   [2] frame pointer              [18] flags (eflags / pstate)
//!   [3..16] general-purpose registers in architectural order
//!   [19] zero
//! x86_64:  [3..16] = rax rcx rdx rbx rsi rdi r8..r14, [17] = r15.
//! aarch64: [3..16] = x0..x12, [17] = x30 (link register), [2] = x29;
//!          the 20-slot file cannot hold the full bank, so x13..x28
//!          are not carried.
//! riscv64: [3..16] = ra a0..a7 t0..t3, [17] = t4, [2] = s0, [18] = 0;
//!          the s2..s11 bank is not carried.
const std = @import("std");
const builtin = @import("builtin");
const server = @import("server.zig");

const GdbState = server.GdbState;

fn store(gdb_state: *GdbState, regs: *const [20]u64) void {
    gdb_state.jit_reg_storage = regs.*;
    gdb_state.jit_ctx_pending.store(true, .release);
}

/// Consumes the pending-capture flag raised by a trap handler. The stop
/// path calls this on entry so a capture is spent by at most one stop.
pub fn takePending(gdb_state: *GdbState) bool {
    return gdb_state.jit_ctx_pending.swap(false, .acq_rel);
}

/// Publishes the captured context as the register snapshot, with both
/// program-counter slots set to the stop address the server reports
/// (the planted patch address for a breakpoint stop, whose saved PC in
/// the raw context may sit one instruction past the trap encoding).
pub fn publish(gdb_state: *GdbState, stop_pc: u64) void {
    gdb_state.jit_reg_storage[0] = stop_pc;
    gdb_state.jit_reg_storage[16] = stop_pc;
    gdb_state.setJitRegSnapshot(&gdb_state.jit_reg_storage);
}

/// Drops the publication and any unconsumed capture. Runs on every
/// resume, so the snapshot exists exactly while a native stop is in
/// effect.
pub fn clear(gdb_state: *GdbState) void {
    _ = takePending(gdb_state);
    gdb_state.setJitRegSnapshot(null);
}

/// Captures the register context from a Windows exception record's
/// CONTEXT (the VEH path). Called by the trap handler on the faulting
/// thread, before the stop is reported.
pub fn captureWindowsContext(gdb_state: *GdbState, ctx_ptr: *const anyopaque) void {
    if (comptime builtin.os.tag != .windows) return;
    const ctx: *const std.os.windows.CONTEXT = @ptrCast(@alignCast(ctx_ptr));
    var regs: [20]u64 = @splat(0);
    switch (builtin.cpu.arch) {
        .x86_64 => {
            regs[0] = ctx.Rip;
            regs[1] = ctx.Rsp;
            regs[2] = ctx.Rbp;
            regs[3] = ctx.Rax;
            regs[4] = ctx.Rcx;
            regs[5] = ctx.Rdx;
            regs[6] = ctx.Rbx;
            regs[7] = ctx.Rsi;
            regs[8] = ctx.Rdi;
            regs[9] = ctx.R8;
            regs[10] = ctx.R9;
            regs[11] = ctx.R10;
            regs[12] = ctx.R11;
            regs[13] = ctx.R12;
            regs[14] = ctx.R13;
            regs[15] = ctx.R14;
            regs[16] = ctx.Rip;
            regs[17] = ctx.R15;
            regs[18] = ctx.EFlags;
        },
        .aarch64 => {
            const x = &ctx.DUMMYUNIONNAME.X;
            regs[0] = ctx.Pc;
            regs[1] = ctx.Sp;
            regs[2] = x[29];
            for (0..13) |i| regs[3 + i] = x[i];
            regs[16] = ctx.Pc;
            regs[17] = x[30];
            regs[18] = ctx.Cpsr;
        },
        else => return,
    }
    store(gdb_state, &regs);
}

/// Captures the register context from a POSIX signal ucontext (the
/// SIGTRAP path). The layouts mirror the ones the trap handler itself
/// uses to read and rewind the saved program counter. Called by the
/// trap handler on the faulting thread, before the stop is reported.
pub fn capturePosixContext(gdb_state: *GdbState, ctx_ptr: ?*const anyopaque) void {
    const raw_ctx = ctx_ptr orelse return;
    var regs: [20]u64 = @splat(0);
    if (comptime builtin.os.tag == .linux) {
        switch (builtin.cpu.arch) {
            .x86_64 => {
                const LinuxUcontextX64 = extern struct {
                    flags: usize,
                    link: ?*anyopaque,
                    ss_sp: ?*anyopaque,
                    ss_flags: c_int,
                    ss_size: usize,
                    gregs: [23]u64,
                };
                const uc: *const LinuxUcontextX64 = @ptrCast(@alignCast(raw_ctx));
                const g = &uc.gregs;
                // Kernel gregset order: r8..r15, rdi, rsi, rbp, rbx,
                // rdx, rax, rcx, rsp, rip, eflags at indices 0..17.
                regs[0] = g[16];
                regs[1] = g[15];
                regs[2] = g[10];
                regs[3] = g[13];
                regs[4] = g[14];
                regs[5] = g[12];
                regs[6] = g[11];
                regs[7] = g[9];
                regs[8] = g[8];
                regs[9] = g[0];
                regs[10] = g[1];
                regs[11] = g[2];
                regs[12] = g[3];
                regs[13] = g[4];
                regs[14] = g[5];
                regs[15] = g[6];
                regs[16] = g[16];
                regs[17] = g[7];
                regs[18] = g[17];
            },
            .aarch64 => {
                const LinuxMcontextArm64 = extern struct {
                    fault_address: u64,
                    regs: [31]u64,
                    sp: u64,
                    pc: u64,
                    pstate: u64,
                    reserved: [256]u128 align(16),
                };
                const LinuxUcontextArm64 = extern struct {
                    uc_flags: usize,
                    uc_link: ?*anyopaque,
                    ss_sp: ?*anyopaque,
                    ss_flags: c_int,
                    ss_size: usize,
                    uc_sigmask: [16]u64,
                    mcontext: LinuxMcontextArm64 align(16),
                };
                const uc: *const LinuxUcontextArm64 = @ptrCast(@alignCast(raw_ctx));
                const mc = &uc.mcontext;
                regs[0] = mc.pc;
                regs[1] = mc.sp;
                regs[2] = mc.regs[29];
                for (0..13) |i| regs[3 + i] = mc.regs[i];
                regs[16] = mc.pc;
                regs[17] = mc.regs[30];
                regs[18] = mc.pstate;
            },
            .riscv64 => {
                const LinuxUcontextRiscV64 = extern struct {
                    uc_flags: usize,
                    uc_link: ?*anyopaque,
                    ss_sp: ?*anyopaque,
                    ss_flags: c_int,
                    ss_size: usize,
                    uc_sigmask: [16]u64,
                    gregs: [32]u64,
                };
                const uc: *const LinuxUcontextRiscV64 = @ptrCast(@alignCast(raw_ctx));
                const g = &uc.gregs;
                // Kernel gregset order: pc, ra, sp, gp, tp, t0..t2,
                // s0, s1, a0..a7, s2..s11, t3..t6 at indices 0..31.
                regs[0] = g[0];
                regs[1] = g[2];
                regs[2] = g[8];
                regs[3] = g[1];
                for (0..8) |i| regs[4 + i] = g[10 + i];
                regs[12] = g[5];
                regs[13] = g[6];
                regs[14] = g[7];
                regs[15] = g[28];
                regs[16] = g[0];
                regs[17] = g[29];
            },
            else => return,
        }
    } else if (comptime builtin.os.tag == .macos) {
        const DarwinSigaltstack = extern struct {
            ss_sp: ?*anyopaque,
            ss_size: usize,
            ss_flags: c_int,
        };
        const DarwinUcontext = extern struct {
            uc_onstack: c_int,
            uc_sigmask: u32,
            uc_stack: DarwinSigaltstack,
            uc_link: ?*anyopaque,
            uc_mcsize: usize,
            uc_mcontext: ?*const anyopaque,
        };
        const uc: *const DarwinUcontext = @ptrCast(@alignCast(raw_ctx));
        const mc_ptr = uc.uc_mcontext orelse return;
        if (comptime builtin.cpu.arch == .x86_64) {
            const MContextX64 = extern struct {
                trapno: u16,
                cpu: u16,
                err: u32,
                faultvaddr: u64,
                gregs: [21]u64,
            };
            const mc: *const MContextX64 = @ptrCast(@alignCast(mc_ptr));
            const g = &mc.gregs;
            // Thread state order: rax, rbx, rcx, rdx, rdi, rsi, rbp,
            // rsp, r8..r15, rip, rflags at indices 0..17.
            regs[0] = g[16];
            regs[1] = g[7];
            regs[2] = g[6];
            regs[3] = g[0];
            regs[4] = g[2];
            regs[5] = g[3];
            regs[6] = g[1];
            regs[7] = g[5];
            regs[8] = g[4];
            for (0..7) |i| regs[9 + i] = g[8 + i];
            regs[16] = g[16];
            regs[17] = g[15];
            regs[18] = g[17];
        } else if (comptime builtin.cpu.arch == .aarch64) {
            const MContextArm64 = extern struct {
                far: u64,
                esr: u32,
                exception: u32,
                x: [29]u64,
                fp: u64,
                lr: u64,
                sp: u64,
                pc: u64,
                cpsr: u32,
            };
            const mc: *const MContextArm64 = @ptrCast(@alignCast(mc_ptr));
            regs[0] = mc.pc;
            regs[1] = mc.sp;
            regs[2] = mc.fp;
            for (0..13) |i| regs[3 + i] = mc.x[i];
            regs[16] = mc.pc;
            regs[17] = mc.lr;
            regs[18] = mc.cpsr;
        } else return;
    } else return;
    store(gdb_state, &regs);
}
