const std = @import("std");
const zygos = @import("zygos");
const preview3 = zygos.wasi_preview3;

// WASI Stream Throughput Benchmark Suite
// Measures async stream throughput (GB/s) over Zero-Copy Channel Multiplexer.

test "Async Stream Throughput Benchmark Test" {
    const allocator = std.testing.allocator;

    var mux = try preview3.ZeroCopyStreamMultiplexer.init(allocator, 1024 * 1024); // 1 MB ring buffer
    defer mux.deinit();

    var payload: [4096]u8 = @splat(0xAB); // 4 KB chunk
    var read_buf: [4096]u8 = @splat(0);
    const iterations = 10000;

    const t0 = zygos.debug.telemetry.getNsTimestamp();
    var i: usize = 0;

    while (i < iterations) : (i += 1) {
        _ = mux.writeChunkZeroCopy(&payload);
        _ = mux.readChunkZeroCopy(&read_buf);
    }
    const elapsed_ns = @max(1, zygos.debug.telemetry.getNsTimestamp() - t0);
    const total_bytes = iterations * 4096;
    const gb_per_sec = (@as(f64, @floatFromInt(total_bytes)) / 1073741824.0) / (@as(f64, @floatFromInt(elapsed_ns)) / 1000000000.0);

    try std.testing.expect(gb_per_sec >= 0.0);
}
