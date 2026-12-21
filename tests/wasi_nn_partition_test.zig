const std = @import("std");
const zygos = @import("zygos");
const accel = zygos.wasi_nn_accel;
const partition = zygos.wasi_nn_partition;

const Ops = accel.MultidimensionalTensorOps;
const PartOps = partition.PartitionedTensorOps;

// WASI-NN row-partitioned kernel tests.
// The partitioned kernels must reproduce the sequential kernels bit for
// bit on every shape (the 527 ruler: max_diff = 0), and the partition
// must really execute slices on more than one thread.

fn fillDeterministic(buf: []f32, seed: u64) void {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    for (buf) |*v| v.* = r.float(f32) * 4.0 - 2.0;
}

fn expectBitEqual(expected: []const f32, actual: []const f32) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual, 0..) |e, a, idx| {
        const eb: u32 = @bitCast(e);
        const ab: u32 = @bitCast(a);
        if (eb != ab) {
            std.debug.print("bit mismatch at {d}: expected {d} (0x{x:0>8}), got {d} (0x{x:0>8})\n", .{ idx, e, eb, a, ab });
            return error.BitMismatch;
        }
    }
}

const GemmShape = struct {
    m: usize,
    n: usize,
    k: usize,
    partitions: usize,
    bias: bool,
};

fn runGemmShape(shape: GemmShape) !void {
    const allocator = std.testing.allocator;
    const a = try allocator.alloc(f32, shape.m * shape.k);
    defer allocator.free(a);
    const b = try allocator.alloc(f32, shape.k * shape.n);
    defer allocator.free(b);
    const bias_buf: ?[]f32 = if (shape.bias) try allocator.alloc(f32, shape.n) else null;
    defer if (bias_buf) |bs| allocator.free(bs);
    const c_seq = try allocator.alloc(f32, shape.m * shape.n);
    defer allocator.free(c_seq);
    const c_part = try allocator.alloc(f32, shape.m * shape.n);
    defer allocator.free(c_part);

    fillDeterministic(a, 0x529_0001 + shape.m * 131 + shape.n * 17 + shape.k);
    fillDeterministic(b, 0x529_0002 + shape.k * 131 + shape.n);
    if (bias_buf) |bs| fillDeterministic(bs, 0x529_0003 + shape.n);
    @memset(c_seq, -777.0);
    @memset(c_part, -777.0);

    const bias: ?[]align(1) const f32 = bias_buf;
    Ops.gemm(shape.m, shape.n, shape.k, a, b, c_seq, bias);
    PartOps.gemm(shape.m, shape.n, shape.k, a, b, c_part, bias, shape.partitions, null);
    try expectBitEqual(c_seq, c_part);
}

test "partitioned gemm matches sequential gemm bit for bit on hostile shapes" {
    const shapes = [_]GemmShape{
        // Odd row count, scalar tail in n (11 = 8 + 3), odd k.
        .{ .m = 13, .n = 11, .k = 7, .partitions = 4, .bias = true },
        // A single row requested on four partitions.
        .{ .m = 1, .n = 8, .k = 5, .partitions = 4, .bias = false },
        // More partitions than rows; n below the vector width.
        .{ .m = 3, .n = 5, .k = 4, .partitions = 8, .bias = true },
        // Clean power-of-two shape.
        .{ .m = 16, .n = 16, .k = 16, .partitions = 4, .bias = true },
        // Degenerate n = 1, k = 1.
        .{ .m = 7, .n = 1, .k = 1, .partitions = 3, .bias = false },
        // k = 0: the output is the bias broadcast.
        .{ .m = 5, .n = 6, .k = 0, .partitions = 2, .bias = true },
        // Far more partitions than rows, n exactly one vector wide.
        .{ .m = 9, .n = 8, .k = 3, .partitions = 16, .bias = false },
        // One partition: the sequential path through the partitioner.
        .{ .m = 64, .n = 24, .k = 9, .partitions = 1, .bias = true },
    };
    for (shapes) |s| try runGemmShape(s);
}

fn runFusedShape(shape: GemmShape, activation: Ops.Activation) !void {
    const allocator = std.testing.allocator;
    const a = try allocator.alloc(f32, shape.m * shape.k);
    defer allocator.free(a);
    const b = try allocator.alloc(f32, shape.k * shape.n);
    defer allocator.free(b);
    const bias_buf: ?[]f32 = if (shape.bias) try allocator.alloc(f32, shape.n) else null;
    defer if (bias_buf) |bs| allocator.free(bs);
    const out_seq = try allocator.alloc(f32, shape.m * shape.n);
    defer allocator.free(out_seq);
    const out_part = try allocator.alloc(f32, shape.m * shape.n);
    defer allocator.free(out_part);

    fillDeterministic(a, 0x529_0011 + shape.m * 131 + shape.n * 17 + shape.k);
    fillDeterministic(b, 0x529_0012 + shape.k * 131 + shape.n);
    if (bias_buf) |bs| fillDeterministic(bs, 0x529_0013 + shape.n);
    @memset(out_seq, -777.0);
    @memset(out_part, -777.0);

    const bias: ?[]align(1) const f32 = bias_buf;
    Ops.fuseGemm(shape.m, shape.n, shape.k, a, b, bias, activation, out_seq);
    PartOps.fuseGemm(shape.m, shape.n, shape.k, a, b, bias, activation, out_part, shape.partitions, null);
    try expectBitEqual(out_seq, out_part);
}

test "partitioned fuseGemm matches sequential fuseGemm bit for bit on hostile shapes" {
    const shapes = [_]GemmShape{
        .{ .m = 13, .n = 11, .k = 7, .partitions = 4, .bias = true },
        .{ .m = 3, .n = 5, .k = 4, .partitions = 8, .bias = true },
        .{ .m = 16, .n = 16, .k = 16, .partitions = 4, .bias = false },
        .{ .m = 7, .n = 1, .k = 1, .partitions = 3, .bias = true },
        .{ .m = 5, .n = 6, .k = 0, .partitions = 2, .bias = true },
    };
    const activations = [_]Ops.Activation{ .none, .silu, .relu };
    for (shapes) |s| {
        for (activations) |act| try runFusedShape(s, act);
    }
}

test "partitioned fuseGemm counts exactly one dispatch per accepted call" {
    const allocator = std.testing.allocator;
    const m: usize = 6;
    const n: usize = 4;
    const k: usize = 3;
    const a = try allocator.alloc(f32, m * k);
    defer allocator.free(a);
    const b = try allocator.alloc(f32, k * n);
    defer allocator.free(b);
    const out = try allocator.alloc(f32, m * n);
    defer allocator.free(out);
    fillDeterministic(a, 0x529_0021);
    fillDeterministic(b, 0x529_0022);

    const before = Ops.fused_gemm_dispatches.load(.monotonic);
    PartOps.fuseGemm(m, n, k, a, b, null, .none, out, 3, null);
    const after = Ops.fused_gemm_dispatches.load(.monotonic);
    try std.testing.expectEqual(@as(u64, 1), after - before);

    // A rejected call (output one element short) must not count.
    const short_out = try allocator.alloc(f32, m * n - 1);
    defer allocator.free(short_out);
    @memset(short_out, -555.0);
    const before_reject = Ops.fused_gemm_dispatches.load(.monotonic);
    PartOps.fuseGemm(m, n, k, a, b, null, .none, short_out, 3, null);
    const after_reject = Ops.fused_gemm_dispatches.load(.monotonic);
    try std.testing.expectEqual(before_reject, after_reject);
    for (short_out) |v| try std.testing.expectEqual(@as(f32, -555.0), v);
}

const SoftmaxShape = struct {
    rows: usize,
    cols: usize,
    partitions: usize,
    inject_nan: bool,
};

fn runSoftmaxShape(shape: SoftmaxShape) !void {
    const allocator = std.testing.allocator;
    const total = shape.rows * shape.cols;
    const data_seq = try allocator.alloc(f32, total);
    defer allocator.free(data_seq);
    const data_part = try allocator.alloc(f32, total);
    defer allocator.free(data_part);

    fillDeterministic(data_seq, 0x529_0031 + shape.rows * 131 + shape.cols);
    if (shape.inject_nan) {
        // One NaN inside a row, and one row that is entirely NaN.
        data_seq[1] = std.math.nan(f32);
        for (data_seq[shape.cols .. 2 * shape.cols]) |*v| v.* = std.math.nan(f32);
    }
    @memcpy(data_part, data_seq);

    Ops.softmax(data_seq, shape.rows, shape.cols);
    PartOps.softmax(data_part, shape.rows, shape.cols, shape.partitions, null);
    try expectBitEqual(data_seq, data_part);
}

test "partitioned softmax matches sequential softmax bit for bit on hostile shapes" {
    const shapes = [_]SoftmaxShape{
        .{ .rows = 7, .cols = 5, .partitions = 3, .inject_nan = false },
        // Single element, more partitions than rows.
        .{ .rows = 1, .cols = 1, .partitions = 4, .inject_nan = false },
        // Rows of one element.
        .{ .rows = 4, .cols = 1, .partitions = 2, .inject_nan = false },
        // NaN element and an all-NaN row.
        .{ .rows = 3, .cols = 6, .partitions = 2, .inject_nan = true },
        .{ .rows = 33, .cols = 17, .partitions = 5, .inject_nan = false },
    };
    for (shapes) |s| try runSoftmaxShape(s);
}

test "partitioned kernels execute slices on more than one thread" {
    const allocator = std.testing.allocator;

    // GEMM large enough that every slice carries real work.
    const m: usize = 256;
    const n: usize = 64;
    const k: usize = 32;
    const a = try allocator.alloc(f32, m * k);
    defer allocator.free(a);
    const b = try allocator.alloc(f32, k * n);
    defer allocator.free(b);
    const c_seq = try allocator.alloc(f32, m * n);
    defer allocator.free(c_seq);
    const c_part = try allocator.alloc(f32, m * n);
    defer allocator.free(c_part);
    fillDeterministic(a, 0x529_0041);
    fillDeterministic(b, 0x529_0042);
    @memset(c_seq, -777.0);
    @memset(c_part, -777.0);

    // The expectations below follow the path PartOps.gemm actually
    // takes, decided by the same capability check the engine consults:
    // with the AMX hardware path usable, the partitioned GEMM delegates
    // to the sequential hardware call and records the single slice it
    // runs on this thread; otherwise it runs the requested slices.
    const amx_usable = accel.IntelAmxEngine.hardwarePathUsable();

    var gemm_rec = partition.Participation{};
    Ops.gemm(m, n, k, a, b, c_seq, null);
    PartOps.gemm(m, n, k, a, b, c_part, null, 4, &gemm_rec);
    try expectBitEqual(c_seq, c_part);
    try std.testing.expectEqual(@as(usize, if (amx_usable) 1 else 4), gemm_rec.slice_count);
    if (amx_usable) {
        try std.testing.expectEqual(@as(usize, 1), gemm_rec.distinctThreadCount());
    } else {
        try std.testing.expect(gemm_rec.distinctThreadCount() >= 2);
    }

    // Softmax over many rows.
    const rows: usize = 128;
    const cols: usize = 32;
    const s_seq = try allocator.alloc(f32, rows * cols);
    defer allocator.free(s_seq);
    const s_part = try allocator.alloc(f32, rows * cols);
    defer allocator.free(s_part);
    fillDeterministic(s_seq, 0x529_0043);
    @memcpy(s_part, s_seq);
    var softmax_rec = partition.Participation{};
    Ops.softmax(s_seq, rows, cols);
    PartOps.softmax(s_part, rows, cols, 4, &softmax_rec);
    try expectBitEqual(s_seq, s_part);
    try std.testing.expectEqual(@as(usize, 4), softmax_rec.slice_count);
    try std.testing.expect(softmax_rec.distinctThreadCount() >= 2);

    // More partitions requested than rows: one slice per row.
    var capped_rec = partition.Participation{};
    PartOps.gemm(3, 5, 4, a[0..12], b[0..20], c_part[0..15], null, 8, &capped_rec);
    try std.testing.expectEqual(@as(usize, if (amx_usable) 1 else 3), capped_rec.slice_count);

    // A single partition runs on the calling thread alone.
    var single_rec = partition.Participation{};
    PartOps.gemm(8, 8, 8, a[0..64], b[0..64], c_part[0..64], null, 1, &single_rec);
    try std.testing.expectEqual(@as(usize, 1), single_rec.slice_count);
    try std.testing.expectEqual(@as(usize, 1), single_rec.distinctThreadCount());
}

test "partitioned kernels reject invalid buffers without writing" {
    const allocator = std.testing.allocator;
    const m: usize = 4;
    const n: usize = 4;
    const k: usize = 4;
    const a = try allocator.alloc(f32, m * k);
    defer allocator.free(a);
    const b = try allocator.alloc(f32, k * n);
    defer allocator.free(b);
    fillDeterministic(a, 0x529_0051);
    fillDeterministic(b, 0x529_0052);

    // Output one element short: neither kernel may write anything.
    const short_seq = try allocator.alloc(f32, m * n - 1);
    defer allocator.free(short_seq);
    const short_part = try allocator.alloc(f32, m * n - 1);
    defer allocator.free(short_part);
    @memset(short_seq, -555.0);
    @memset(short_part, -555.0);
    Ops.gemm(m, n, k, a, b, short_seq, null);
    PartOps.gemm(m, n, k, a, b, short_part, null, 3, null);
    for (short_seq) |v| try std.testing.expectEqual(@as(f32, -555.0), v);
    for (short_part) |v| try std.testing.expectEqual(@as(f32, -555.0), v);

    // m = 0 is rejected by the shared validation.
    const c = try allocator.alloc(f32, 16);
    defer allocator.free(c);
    @memset(c, -555.0);
    PartOps.gemm(0, n, k, a, b, c, null, 3, null);
    for (c) |v| try std.testing.expectEqual(@as(f32, -555.0), v);

    // Softmax with fewer elements than rows * cols: no write.
    const data = try allocator.alloc(f32, 10);
    defer allocator.free(data);
    @memset(data, -555.0);
    PartOps.softmax(data, 4, 4, 2, null);
    for (data) |v| try std.testing.expectEqual(@as(f32, -555.0), v);
}
