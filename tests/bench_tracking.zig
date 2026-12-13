const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;

/// Continuous Performance & Regression Tracking Infrastructure
/// Automatically archives execution benchmarks and detects JIT throughput degradations exceeding 2%.
pub const BenchmarkTracker = struct {
    pub const BenchmarkRecord = struct {
        name: []const u8,
        duration_ns: u64,
        throughput_ops_per_sec: f64,
        timestamp: i64,
    };

    allocator: std.mem.Allocator,
    history: std.ArrayList(BenchmarkRecord),
    max_allowed_degradation_pct: f64 = 2.0,

    pub fn init(allocator: std.mem.Allocator) BenchmarkTracker {
        return .{
            .allocator = allocator,
            .history = std.ArrayList(BenchmarkRecord).empty,
        };
    }

    pub fn recordResult(self: *BenchmarkTracker, name: []const u8, duration_ns: u64, total_ops: u64) !bool {
        const ops_per_sec = (@as(f64, @floatFromInt(total_ops)) * 1_000_000_000.0) / @as(f64, @floatFromInt(duration_ns));
        const record = BenchmarkRecord{
            .name = name,
            .duration_ns = duration_ns,
            .throughput_ops_per_sec = ops_per_sec,
            .timestamp = std.Io.Clock.Timestamp.now(std.Options.debug_io, .real).raw.toSeconds(),
        };

        // Compare against previous records with identical name to catch > 2% degradation
        var previous_throughput: ?f64 = null;
        for (self.history.items) |prev| {
            if (std.mem.eql(u8, prev.name, name)) {
                previous_throughput = prev.throughput_ops_per_sec;
            }
        }

        try self.history.append(self.allocator, record);

        if (previous_throughput) |prev_tp| {
            if (prev_tp > 0) {
                const degradation_pct = ((prev_tp - ops_per_sec) / prev_tp) * 100.0;
                if (degradation_pct > self.policy_max_degradation()) {
                    return error.PerformanceDegradationDetected;
                }
            }
        }

        return true;
    }

    fn policy_max_degradation(self: *const BenchmarkTracker) f64 {
        return self.max_allowed_degradation_pct;
    }

    pub fn deinit(self: *BenchmarkTracker) void {
        self.history.deinit(self.allocator);
    }
};

test "BenchmarkTracker: records and verifies throughput" {
    const allocator = std.testing.allocator;

    var tracker = BenchmarkTracker.init(allocator);
    defer tracker.deinit();

    // 1. Initial run: 1,000,000 ops in 10ms (100M ops/sec)
    const ok1 = try tracker.recordResult("fib_28", 10_000_000, 1_000_000);
    try std.testing.expect(ok1);
    try std.testing.expect(tracker.history.items[0].timestamp > 1_500_000_000);

    // 2. Second run: equivalent or improved performance (9ms)
    const ok2 = try tracker.recordResult("fib_28", 9_000_000, 1_000_000);
    try std.testing.expect(ok2);
    try std.testing.expect(tracker.history.items[1].timestamp >= tracker.history.items[0].timestamp);
}
