//! tenant_quota.zig — Multi-tenant in-process resource quotas and atomic accounting
//!
//! Enforces aggregate limits per tenant across all memories, tables, instances,
//! file descriptors, sockets, streams, and fibers, with zero TOCTOU windows.

const std = @import("std");
const builtin = @import("builtin");

fn AtomicU64(comptime T: type) type {
    if (comptime builtin.cpu.arch.isWasm() and builtin.os.tag == .freestanding) {
        return struct {
            raw: T,
            pub fn init(v: T) @This() {
                return .{ .raw = v };
            }
            pub inline fn load(self: *const @This(), _: std.builtin.AtomicOrder) T {
                return self.raw;
            }
            pub inline fn store(self: *@This(), v: T, _: std.builtin.AtomicOrder) void {
                self.raw = v;
            }
            pub inline fn cmpxchgWeak(self: *@This(), expected: T, new_val: T, _: std.builtin.AtomicOrder, _: std.builtin.AtomicOrder) ?T {
                if (self.raw == expected) {
                    self.raw = new_val;
                    return null;
                }
                return self.raw;
            }
        };
    }
    return std.atomic.Value(T);
}

pub const TenantLimits = struct {
    max_memory_bytes: u64 = std.math.maxInt(u64),
    max_table_elements: u64 = std.math.maxInt(u64),
    max_instances: u64 = std.math.maxInt(u64),
    max_wasi_fds: u64 = std.math.maxInt(u64),
    max_sockets: u64 = std.math.maxInt(u64),
    max_streams_futures: u64 = std.math.maxInt(u64),
    max_http_connections: u64 = std.math.maxInt(u64),
    max_http_streams: u64 = std.math.maxInt(u64),
    max_wasmfx_fibers: u64 = std.math.maxInt(u64),
    max_stream_buffer_bytes: u64 = std.math.maxInt(u64),
};

pub const TenantQuota = struct {
    allocator: std.mem.Allocator,
    id: [64]u8 = undefined,
    id_len: usize = 0,
    limits: TenantLimits,

    // Atomic accounting counters
    allocated_memory_bytes: AtomicU64(u64) = AtomicU64(u64).init(0),
    allocated_table_elements: AtomicU64(u64) = AtomicU64(u64).init(0),
    active_instances: AtomicU64(u64) = AtomicU64(u64).init(0),
    active_wasi_fds: AtomicU64(u64) = AtomicU64(u64).init(0),
    active_sockets: AtomicU64(u64) = AtomicU64(u64).init(0),
    active_streams_futures: AtomicU64(u64) = AtomicU64(u64).init(0),
    active_http_connections: AtomicU64(u64) = AtomicU64(u64).init(0),
    active_http_streams: AtomicU64(u64) = AtomicU64(u64).init(0),
    active_wasmfx_fibers: AtomicU64(u64) = AtomicU64(u64).init(0),
    stream_buffer_bytes: AtomicU64(u64) = AtomicU64(u64).init(0),

    ref_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),

    pub fn create(allocator: std.mem.Allocator, tenant_id: []const u8, limits: TenantLimits) !*TenantQuota {
        const self = try allocator.create(TenantQuota);
        errdefer allocator.destroy(self);

        const copy_len = @min(tenant_id.len, 64);
        var id_buf: [64]u8 = undefined;
        @memcpy(id_buf[0..copy_len], tenant_id[0..copy_len]);

        self.* = TenantQuota{
            .allocator = allocator,
            .id = id_buf,
            .id_len = copy_len,
            .limits = limits,
        };
        return self;
    }

    pub fn ref(self: *TenantQuota) *TenantQuota {
        _ = self.ref_count.fetchAdd(1, .acquire);
        return self;
    }

    pub fn unref(self: *TenantQuota) void {
        const prev = self.ref_count.fetchSub(1, .acq_rel);
        if (prev == 1) {
            const alloc = self.allocator;
            alloc.destroy(self);
        }
    }

    pub fn getId(self: *const TenantQuota) []const u8 {
        return self.id[0..self.id_len];
    }

    // --- Memory Accounting ---
    pub fn reserveMemory(self: *TenantQuota, delta_bytes: u64) bool {
        if (delta_bytes == 0) return true;
        var current = self.allocated_memory_bytes.load(.acquire);
        while (true) {
            const sum = std.math.add(u64, current, delta_bytes) catch return false;
            if (sum > self.limits.max_memory_bytes) return false;
            current = self.allocated_memory_bytes.cmpxchgWeak(current, sum, .release, .acquire) orelse return true;
        }
    }

    pub fn releaseMemory(self: *TenantQuota, delta_bytes: u64) void {
        if (delta_bytes == 0) return;
        var current = self.allocated_memory_bytes.load(.acquire);
        while (true) {
            const sub = if (current >= delta_bytes) current - delta_bytes else 0;
            current = self.allocated_memory_bytes.cmpxchgWeak(current, sub, .release, .acquire) orelse break;
        }
    }

    // --- Table Elements Accounting ---
    pub fn reserveTableElements(self: *TenantQuota, delta: u64) bool {
        if (delta == 0) return true;
        var current = self.allocated_table_elements.load(.acquire);
        while (true) {
            const sum = std.math.add(u64, current, delta) catch return false;
            if (sum > self.limits.max_table_elements) return false;
            current = self.allocated_table_elements.cmpxchgWeak(current, sum, .release, .acquire) orelse return true;
        }
    }

    pub fn releaseTableElements(self: *TenantQuota, delta: u64) void {
        if (delta == 0) return;
        var current = self.allocated_table_elements.load(.acquire);
        while (true) {
            const sub = if (current >= delta) current - delta else 0;
            current = self.allocated_table_elements.cmpxchgWeak(current, sub, .release, .acquire) orelse break;
        }
    }

    // --- Instance Accounting ---
    pub fn reserveInstance(self: *TenantQuota) bool {
        var current = self.active_instances.load(.acquire);
        while (true) {
            const sum = std.math.add(u64, current, 1) catch return false;
            if (sum > self.limits.max_instances) return false;
            current = self.active_instances.cmpxchgWeak(current, sum, .release, .acquire) orelse return true;
        }
    }

    pub fn releaseInstance(self: *TenantQuota) void {
        var current = self.active_instances.load(.acquire);
        while (true) {
            const sub = if (current >= 1) current - 1 else 0;
            current = self.active_instances.cmpxchgWeak(current, sub, .release, .acquire) orelse break;
        }
    }

    // --- WASI File Descriptors Accounting ---
    pub fn reserveWasiFd(self: *TenantQuota) bool {
        var current = self.active_wasi_fds.load(.acquire);
        while (true) {
            const sum = std.math.add(u64, current, 1) catch return false;
            if (sum > self.limits.max_wasi_fds) return false;
            current = self.active_wasi_fds.cmpxchgWeak(current, sum, .release, .acquire) orelse return true;
        }
    }

    pub fn releaseWasiFd(self: *TenantQuota) void {
        var current = self.active_wasi_fds.load(.acquire);
        while (true) {
            const sub = if (current >= 1) current - 1 else 0;
            current = self.active_wasi_fds.cmpxchgWeak(current, sub, .release, .acquire) orelse break;
        }
    }

    // --- Socket Accounting ---
    pub fn reserveSocket(self: *TenantQuota) bool {
        var current = self.active_sockets.load(.acquire);
        while (true) {
            const sum = std.math.add(u64, current, 1) catch return false;
            if (sum > self.limits.max_sockets) return false;
            current = self.active_sockets.cmpxchgWeak(current, sum, .release, .acquire) orelse return true;
        }
    }

    pub fn releaseSocket(self: *TenantQuota) void {
        var current = self.active_sockets.load(.acquire);
        while (true) {
            const sub = if (current >= 1) current - 1 else 0;
            current = self.active_sockets.cmpxchgWeak(current, sub, .release, .acquire) orelse break;
        }
    }

    // --- Stream / Future Accounting ---
    pub fn reserveStreamFuture(self: *TenantQuota) bool {
        var current = self.active_streams_futures.load(.acquire);
        while (true) {
            const sum = std.math.add(u64, current, 1) catch return false;
            if (sum > self.limits.max_streams_futures) return false;
            current = self.active_streams_futures.cmpxchgWeak(current, sum, .release, .acquire) orelse return true;
        }
    }

    pub fn releaseStreamFuture(self: *TenantQuota) void {
        var current = self.active_streams_futures.load(.acquire);
        while (true) {
            const sub = if (current >= 1) current - 1 else 0;
            current = self.active_streams_futures.cmpxchgWeak(current, sub, .release, .acquire) orelse break;
        }
    }

    // --- HTTP Connection Accounting ---
    pub fn reserveHttpConnection(self: *TenantQuota) bool {
        var current = self.active_http_connections.load(.acquire);
        while (true) {
            const sum = std.math.add(u64, current, 1) catch return false;
            if (sum > self.limits.max_http_connections) return false;
            current = self.active_http_connections.cmpxchgWeak(current, sum, .release, .acquire) orelse return true;
        }
    }

    pub fn releaseHttpConnection(self: *TenantQuota) void {
        var current = self.active_http_connections.load(.acquire);
        while (true) {
            const sub = if (current >= 1) current - 1 else 0;
            current = self.active_http_connections.cmpxchgWeak(current, sub, .release, .acquire) orelse break;
        }
    }

    // --- HTTP Stream Accounting ---
    pub fn reserveHttpStream(self: *TenantQuota) bool {
        var current = self.active_http_streams.load(.acquire);
        while (true) {
            const sum = std.math.add(u64, current, 1) catch return false;
            if (sum > self.limits.max_http_streams) return false;
            current = self.active_http_streams.cmpxchgWeak(current, sum, .release, .acquire) orelse return true;
        }
    }

    pub fn releaseHttpStream(self: *TenantQuota) void {
        var current = self.active_http_streams.load(.acquire);
        while (true) {
            const sub = if (current >= 1) current - 1 else 0;
            current = self.active_http_streams.cmpxchgWeak(current, sub, .release, .acquire) orelse break;
        }
    }

    // --- WasmFX Fiber Accounting ---
    pub fn reserveFiber(self: *TenantQuota) bool {
        var current = self.active_wasmfx_fibers.load(.acquire);
        while (true) {
            const sum = std.math.add(u64, current, 1) catch return false;
            if (sum > self.limits.max_wasmfx_fibers) return false;
            current = self.active_wasmfx_fibers.cmpxchgWeak(current, sum, .release, .acquire) orelse return true;
        }
    }

    pub fn releaseFiber(self: *TenantQuota) void {
        var current = self.active_wasmfx_fibers.load(.acquire);
        while (true) {
            const sub = if (current >= 1) current - 1 else 0;
            current = self.active_wasmfx_fibers.cmpxchgWeak(current, sub, .release, .acquire) orelse break;
        }
    }

    pub const reserveWasmFxFiber = reserveFiber;
    pub const releaseWasmFxFiber = releaseFiber;

    // --- Stream Buffer Bytes Accounting ---
    pub fn reserveStreamBufferBytes(self: *TenantQuota, delta_bytes: u64) bool {
        if (delta_bytes == 0) return true;
        var current = self.stream_buffer_bytes.load(.acquire);
        while (true) {
            const sum = std.math.add(u64, current, delta_bytes) catch return false;
            if (sum > self.limits.max_stream_buffer_bytes) return false;
            current = self.stream_buffer_bytes.cmpxchgWeak(current, sum, .release, .acquire) orelse return true;
        }
    }

    pub fn releaseStreamBufferBytes(self: *TenantQuota, delta_bytes: u64) void {
        if (delta_bytes == 0) return;
        var current = self.stream_buffer_bytes.load(.acquire);
        while (true) {
            const sub = if (current >= delta_bytes) current - delta_bytes else 0;
            current = self.stream_buffer_bytes.cmpxchgWeak(current, sub, .release, .acquire) orelse break;
        }
    }

    // --- Inspection Getters ---
    pub fn getAllocatedMemoryBytes(self: *const TenantQuota) u64 {
        return self.allocated_memory_bytes.load(.acquire);
    }

    pub fn getAllocatedTableElements(self: *const TenantQuota) u64 {
        return self.allocated_table_elements.load(.acquire);
    }

    pub fn getActiveInstances(self: *const TenantQuota) u64 {
        return self.active_instances.load(.acquire);
    }

    pub fn getActiveWasiFds(self: *const TenantQuota) u64 {
        return self.active_wasi_fds.load(.acquire);
    }

    pub fn getActiveSockets(self: *const TenantQuota) u64 {
        return self.active_sockets.load(.acquire);
    }

    pub fn getActiveHttpConnections(self: *const TenantQuota) u64 {
        return self.active_http_connections.load(.acquire);
    }

    pub fn getActiveHttpStreams(self: *const TenantQuota) u64 {
        return self.active_http_streams.load(.acquire);
    }

    pub fn getActiveWasmFxFibers(self: *const TenantQuota) u64 {
        return self.active_wasmfx_fibers.load(.acquire);
    }
};
