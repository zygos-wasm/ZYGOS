pub const scalar = @import("selector/scalar.zig");
pub const memory = @import("selector/memory.zig");
pub const simd = @import("selector/simd.zig");
pub const control = @import("selector/control.zig");

pub const JIT_SCRATCH_REG_1 = scalar.JIT_SCRATCH_REG_1;
pub const JIT_SCRATCH_REG_2 = scalar.JIT_SCRATCH_REG_2;
pub const X64Reg = scalar.X64Reg;
pub const Arm64Reg = scalar.Arm64Reg;
pub const MachInstr = scalar.MachInstr;
pub const MachInstrKind = scalar.MachInstrKind;
pub const TruncSatKind = @import("selector/mach.zig").TruncSatKind;
pub const IrOtherTag = @import("selector/mach.zig").IrOtherTag;
pub const isSameOperand = scalar.isSameOperand;
pub const resolveReg = scalar.resolveReg;
pub const resolveRegGeneric = scalar.resolveRegGeneric;

pub const selectInstructionsX64 = control.selectInstructionsX64;
pub const selectInstructionsArm64 = control.selectInstructionsArm64;
pub const selectInstructionsRiscV64 = control.selectInstructionsRiscV64;
pub const selectInstructionsLoongArch64 = control.selectInstructionsLoongArch64;
pub const isPurePrimitiveImport = control.isPurePrimitiveImport;

pub const promoteRelaxedSimdToNative = simd.promoteRelaxedSimdToNative;
