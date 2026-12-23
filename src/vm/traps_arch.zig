//! Architecture-specific classification of hardware faults that reach the
//! production signal handler outside every registered memory window.
//!
//! riscv64 and loongarch64 keep a pure trap classifier next to their
//! encoders. This module synthesizes the architecture cause code from the
//! POSIX signal and runs that classifier under the contract the handler
//! has always applied to the riscv64 branch: a classifier error means the
//! fault is a wasm trap, so the fault address is recorded and control
//! longjmps to the recovery point from here; success means the fault is
//! not a memory trap of ours and the caller falls through to the generic
//! signal cases and, failing those, the fatal path.

const std = @import("std");
const builtin = @import("builtin");
const traps = @import("traps.zig");

/// Runs the architecture trap classifier for the current target.
/// Returns true when a classifier claimed the signal and returned without
/// an error. Returns false on targets without a classifier branch. On a
/// classifier error this function does not return: it records the fault
/// address and longjmps into the active recovery point.
pub fn classifySignal(sig: i32, fault_addr: usize) bool {
    if (comptime builtin.cpu.arch == .riscv64) {
        const RiscvTrapHandler = @import("../jit/codegen_riscv64.zig").RiscvTrapHandler;
        const scause: u64 = if (sig == @backingInt(std.posix.SIG.SEGV) or sig == @backingInt(std.posix.SIG.BUS)) 13 else 12;
        RiscvTrapHandler.handleSignal(scause, fault_addr, traps.active_memory_base, 8 * 1024 * 1024 * 1024) catch {
            traps.trap_fault_address = fault_addr;
            traps.zygosLongJmp(&traps.active_jmp_buf, 1);
        };
        return true;
    } else if (comptime builtin.cpu.arch == .loongarch64) {
        const LoongArchTrapHandler = @import("../jit/codegen_loongarch64.zig").LoongArchTrapHandler;
        // ESTAT ecode synthesis, mirroring the riscv64 scause choice: a
        // memory-access signal maps to the load page fault class (every
        // memory class shares the classifier's bounds path), anything
        // else to the fetch page fault class, which the classifier lets
        // through.
        const ecode: u32 = if (sig == @backingInt(std.posix.SIG.SEGV) or sig == @backingInt(std.posix.SIG.BUS)) 2 else 5;
        LoongArchTrapHandler.handleSignal(ecode, fault_addr, traps.active_memory_base, 8 * 1024 * 1024 * 1024) catch {
            traps.trap_fault_address = fault_addr;
            traps.zygosLongJmp(&traps.active_jmp_buf, 1);
        };
        return true;
    } else {
        return false;
    }
}
