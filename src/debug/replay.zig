const std = @import("std");
const BlockingMutex = @import("../module.zig").BlockingMutex;
const instance_store = @import("../vm/store/instance_store.zig");

/// Time-Travel Debugger & Trace Replay Recorder
/// Records host inputs, WASI syscalls, canonicalized float results, and PRNG seeds for deterministic replay.
pub const TraceReplayRecorder = struct {
    pub const TraceEvent = struct {
        pub const EventType = enum { wasi_syscall, host_input, float_operation, prng_seed };

        sequence_id: u64,
        event_type: EventType,
        payload_hash: u64,
    };

    pub const ReplayDiff = struct {
        matched: bool,
        mismatch_index: ?usize = null,
        reason: []const u8 = "ok",
    };

    allocator: std.mem.Allocator,
    events: std.ArrayList(TraceEvent),
    is_recording: bool = true,
    prng_seed: u64 = 0,
    prng: std.Random.DefaultPrng = std.Random.DefaultPrng.init(0),
    mutex: BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator) TraceReplayRecorder {
        return .{
            .allocator = allocator,
            .events = std.ArrayList(TraceEvent).empty,
        };
    }

    pub fn setSeed(self: *TraceReplayRecorder, seed: u64) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.prng_seed = seed;
        self.prng = std.Random.DefaultPrng.init(seed);
        if (self.is_recording) {
            const seq = self.events.items.len;
            try self.events.append(self.allocator, .{
                .sequence_id = seq,
                .event_type = .prng_seed,
                .payload_hash = seed,
            });
        }
    }

    pub fn nextPrngU64(self: *TraceReplayRecorder) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.prng.random().int(u64);
    }

    pub fn recordEvent(self: *TraceReplayRecorder, event_type: TraceEvent.EventType, payload_hash: u64) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (!self.is_recording) return;
        const seq = self.events.items.len;
        try self.events.append(self.allocator, .{
            .sequence_id = seq,
            .event_type = event_type,
            .payload_hash = payload_hash,
        });
    }

    pub fn recordFloatResult32(self: *TraceReplayRecorder, val: f32) !u32 {
        const canonical = instance_store.canonicalizeNaN32(val);
        const bits: u32 = @bitCast(canonical);
        try self.recordEvent(.float_operation, bits);
        return bits;
    }

    pub fn recordFloatResult64(self: *TraceReplayRecorder, val: f64) !u64 {
        const canonical = instance_store.canonicalizeNaN64(val);
        const bits: u64 = @bitCast(canonical);
        try self.recordEvent(.float_operation, bits);
        return bits;
    }

    pub fn recordExecutionDigest(self: *TraceReplayRecorder, event_type: TraceEvent.EventType, bytes: []const u8) !u64 {
        const digest = std.hash.Wyhash.hash(self.prng_seed, bytes);
        try self.recordEvent(event_type, digest);
        return digest;
    }

    pub fn verifyReplayDetailed(self: *TraceReplayRecorder, other: *const TraceReplayRecorder) ReplayDiff {
        if (self == other) return .{ .matched = true };
        const other_mut: *TraceReplayRecorder = @constCast(other);
        if (@intFromPtr(self) < @intFromPtr(other_mut)) {
            self.mutex.lock();
            other_mut.mutex.lock();
        } else {
            other_mut.mutex.lock();
            self.mutex.lock();
        }
        defer {
            self.mutex.unlock();
            other_mut.mutex.unlock();
        }

        if (self.events.items.len != other.events.items.len) {
            return .{
                .matched = false,
                .mismatch_index = @min(self.events.items.len, other.events.items.len),
                .reason = "event_count_mismatch",
            };
        }
        for (self.events.items, other.events.items, 0..) |e1, e2, idx| {
            if (e1.event_type != e2.event_type) {
                return .{ .matched = false, .mismatch_index = idx, .reason = "event_type_mismatch" };
            }
            if (e1.payload_hash != e2.payload_hash) {
                return .{ .matched = false, .mismatch_index = idx, .reason = "payload_hash_mismatch" };
            }
        }
        return .{ .matched = true };
    }

    pub fn verifyReplay(self: *TraceReplayRecorder, other: *const TraceReplayRecorder) bool {
        return self.verifyReplayDetailed(other).matched;
    }

    pub fn deinit(self: *TraceReplayRecorder) void {
        self.events.deinit(self.allocator);
    }
};

test "TraceReplayRecorder: records events and verifies replay equality" {
    const allocator = std.testing.allocator;

    var r1 = TraceReplayRecorder.init(allocator);
    defer r1.deinit();

    var r2 = TraceReplayRecorder.init(allocator);
    defer r2.deinit();

    try r1.setSeed(0xCAFEBABE);
    try r2.setSeed(0xCAFEBABE);

    const bits1 = try r1.recordFloatResult32(@bitCast(@as(u32, 0x7F800001)));
    const bits2 = try r2.recordFloatResult32(@bitCast(@as(u32, 0xFFFFFFFF)));
    try std.testing.expectEqual(@as(u32, 0x7FC00000), bits1);
    try std.testing.expectEqual(bits1, bits2);

    try r1.recordEvent(.wasi_syscall, 0x1234);
    try r2.recordEvent(.wasi_syscall, 0x1234);

    try std.testing.expect(r1.verifyReplay(&r2));
}
