//! cdp.zig - Chrome DevTools Protocol (CDP) Subsystem Facade
const std = @import("std");

pub const transport = @import("cdp/transport.zig");
pub const bridge = @import("cdp/bridge.zig");

// Re-exports preserving 100% public API compatibility
pub const SocketHandle = transport.SocketHandle;
pub const INVALID_HANDLE = transport.INVALID_HANDLE;
pub const CdpBridge = bridge.CdpBridge;

test {
    @import("std").testing.refAllDecls(@This());
}
