//! gdb.zig - GDB Remote Debugging Subsystem Facade
const std = @import("std");

pub const transport = @import("gdb/transport.zig");
pub const registers = @import("gdb/registers.zig");
pub const server = @import("gdb/server.zig");
pub const native_snapshot = @import("gdb/native_snapshot.zig");
pub const hw_arming = @import("gdb/hw_arming.zig");

// Re-exports preserving 100% public API compatibility
pub const SocketHandle = transport.SocketHandle;
pub const INVALID_HANDLE = transport.INVALID_HANDLE;
pub const HardwareDebugRegisters = registers.HardwareDebugRegisters;
pub const SoftwareBreakpointPatch = registers.SoftwareBreakpointPatch;
pub const TrapStopInfo = registers.TrapStopInfo;
pub const TrapKind = registers.TrapKind;
pub const GdbState = server.GdbState;
pub const GdbHandle = server.GdbHandle;

test {
    @import("std").testing.refAllDecls(@This());
}
