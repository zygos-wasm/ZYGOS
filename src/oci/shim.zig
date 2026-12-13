//! oci/shim.zig - OCI Runtime Subsystem Facade
const std = @import("std");

pub const spec = @import("spec.zig");
pub const isolation = @import("isolation.zig");
pub const manager = @import("manager.zig");
pub const ipc = @import("ipc.zig");
pub const cgroup_v2 = @import("cgroup_v2.zig");
pub const job_object = @import("job_object.zig");
pub const tenant_process = @import("tenant_process.zig");

// Re-exports preserving 100% public API compatibility
pub const active_instances = &spec.active_instances;
pub const cpu_time_ms = &spec.cpu_time_ms;
pub const allocated_bytes = &spec.allocated_bytes;
pub const active_connections = &spec.active_connections;
pub const traps_total = &spec.traps_total;

pub const OciConfig = spec.OciConfig;
pub const ContainerState = spec.ContainerState;
pub const ParsedState = spec.ParsedState;

pub const deinitOci = isolation.deinitOci;
pub const unshareContainerNamespaces = isolation.unshareContainerNamespaces;
pub const registerSignalHandlers = isolation.registerSignalHandlers;
pub const OciLogMultiplexer = isolation.OciLogMultiplexer;
pub const applyCgroupsV2Limits = isolation.applyCgroupsV2Limits;
pub const enforceLinuxNamespaceIsolation = isolation.enforceLinuxNamespaceIsolation;

pub const OciManager = manager.OciManager;
pub const runContainerWorkloadErr = manager.runContainerWorkloadErr;

pub const IpcRequest = ipc.IpcRequest;
pub const IpcResponse = ipc.IpcResponse;
pub const ParsedResponse = ipc.ParsedResponse;
pub const formatMetrics = ipc.formatMetrics;
pub const sleepMs = ipc.sleepMs;

test {
    @import("std").testing.refAllDecls(@This());
}
