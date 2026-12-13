//! ssa.zig - Static Single Assignment (SSA) Subsystem Facade
const std = @import("std");

pub const types = @import("ssa/types.zig");
pub const ir = @import("ssa/ir.zig");
pub const conversion = @import("ssa/conversion.zig");
pub const allocator = @import("ssa/allocator.zig");
pub const scalarize = @import("ssa/scalarize.zig");

// Re-exports preserving 100% public API compatibility
pub const SsaType = types.SsaType;
pub const SsaOpcode = types.SsaOpcode;
pub const CompactIrOperand = types.CompactIrOperand;
pub const toCompact = types.toCompact;
pub const fromCompact = types.fromCompact;
pub const SsaValue = types.SsaValue;
pub const SsaInstruction = types.SsaInstruction;
pub const BasicBlock = types.BasicBlock;
pub const SsaIr = ir.SsaIr;
pub const toSsa = conversion.toSsa;
pub const fromSsa = conversion.fromSsa;
pub const GraphColoringAllocator = allocator.GraphColoringAllocator;

test {
    @import("std").testing.refAllDecls(@This());
}
