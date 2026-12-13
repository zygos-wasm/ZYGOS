const std = @import("std");
const zygos = @import("zygos");

// Automated Fuzzing Bug Regression Replay Suite

test "FuzzRegressionReplay: zero crashes on seed 0x987654321" {
    const allocator = std.testing.allocator;
    const cluster = @import("cluster_fuzz_harness.zig");

    var harness = cluster.ClusterFuzzHarness.init(allocator, 0x987654321);
    try harness.runClusterCycle(1000);
}
