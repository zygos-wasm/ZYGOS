//! Mapping from a setjmp landing inside an invoke to the error the
//! invoke returns, extracted from invoke.zig for its line budget.
//! The pending-error arms are the invoke-side set, unchanged, plus
//! one: an exception that crossed into the invoke with its object
//! live in the store keeps its name (error.UncaughtException)
//! instead of being renamed to a memory trap. With no exception
//! pending, the mapping is exactly what it was before.

const traps = @import("../traps.zig");

pub fn mapSetjmpTrapError(setjmp_res: i32) @import("../../errors.zig").WasmError {
    const pending = traps.pending_trap_error;
    traps.pending_trap_error = null;
    return switch (setjmp_res) {
        3 => error.EpochDeadlineExceeded,
        4 => error.StackOverflow,
        5 => error.HardwareProtectionViolation,
        6 => error.MemoryAccessTagMismatch,
        else => if (pending) |pe| switch (pe) {
            error.UnreachableInstruction => error.UnreachableInstruction,
            error.DivisionByZero => error.DivisionByZero,
            error.IntegerOverflow => error.IntegerOverflow,
            error.TableOutOfBounds => error.TableOutOfBounds,
            error.UninitializedElement => error.UninitializedElement,
            error.IndirectCallTypeMismatch => error.IndirectCallTypeMismatch,
            error.MemoryOutOfBounds => error.MemoryOutOfBounds,
            error.UncaughtException => error.UncaughtException,
            else => error.MemoryOutOfBounds,
        } else error.MemoryOutOfBounds,
    };
}
