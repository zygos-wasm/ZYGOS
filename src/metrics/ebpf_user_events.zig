const std = @import("std");
const BlockingMutex = @import("../module.zig").BlockingMutex;

/// High-Performance eBPF-Compatible User Events Provider
/// Provides a synchronized in-memory tracepoint ring buffer for low-overhead telemetry.
pub const UserEventsProvider = struct {
    pub const UserEventType = enum(u32) {
        jit_compile = 1,
        wasm_invocation = 2,
        gc_collect = 3,
        memory_grow = 4,
        syscall_wasi = 5,
    };

    pub const EventRecord = extern struct {
        timestamp_ns: u64,
        event_type: UserEventType,
        duration_ns: u64,
        instance_id: u32,
        extra_payload: u32 = 0,
    };

    allocator: std.mem.Allocator,
    total_events_emitted: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    is_enabled: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    ring_buffer: [1024]EventRecord = @splat(.{
        .timestamp_ns = 0,
        .event_type = .jit_compile,
        .duration_ns = 0,
        .instance_id = 0,
        .extra_payload = 0,
    }),
    head: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    mutex: BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator) UserEventsProvider {
        return .{
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *UserEventsProvider) void {
        _ = self;
    }

    /// Queries real, monotonic nanosecond timestamp from the hardware timer
    fn getHardwareTimestampNs() u64 {
        return @import("../debug/telemetry.zig").getNsTimestamp();
    }

    /// Emit tracepoint event with hardware timestamp after committing ring entry.
    pub fn emitEvent(self: *UserEventsProvider, event_type: UserEventType, duration_ns: u64, instance_id: u32) void {
        if (!self.is_enabled.load(.acquire)) return;

        const real_ts = getHardwareTimestampNs();
        const record = EventRecord{
            .timestamp_ns = real_ts,
            .event_type = event_type,
            .duration_ns = duration_ns,
            .instance_id = instance_id,
            .extra_payload = 0,
        };

        self.mutex.lock();
        defer self.mutex.unlock();

        const count = self.total_events_emitted.load(.monotonic);
        const idx = count % 1024;
        self.ring_buffer[idx] = record;
        self.head.store(idx + 1, .release);
        self.total_events_emitted.store(count + 1, .release);
    }

    pub fn getEventsEmittedCount(self: *const UserEventsProvider) u64 {
        return self.total_events_emitted.load(.acquire);
    }

    /// Read latest ring buffer event records for eBPF sidecar / OpenTelemetry telemetry.
    pub fn getRecentEvents(self: *UserEventsProvider, out_buf: []EventRecord) usize {
        self.mutex.lock();
        defer self.mutex.unlock();

        const count = self.total_events_emitted.load(.acquire);
        const avail = @min(count, 1024);
        const to_copy = @min(avail, out_buf.len);

        for (0..to_copy) |i| {
            const idx = (count - to_copy + i) % 1024;
            out_buf[i] = self.ring_buffer[idx];
        }
        return to_copy;
    }
};
