//! Row-partitioned variants of the WASI-NN tensor kernels in
//! `wasi_nn_accel.zig`, plus the dedicated executor they run on. The
//! engine in `wasi_nn.zig` routes its native CPU kernels through the
//! partitioned variants behind its opt-in switch and computes the
//! independent inputs of one task through `runIndexParallel`; with the
//! switch off, nothing in this module is called.
//!
//! Each output row of `gemm`, `fuseGemm` and `softmax` depends only on
//! that row of the inputs, and the reduction over k inside one element
//! keeps its sequential order, so splitting the row range across threads
//! reproduces the sequential kernels bit for bit. Partitioning the k
//! reduction itself would reorder the sums and is deliberately not
//! offered.
//!
//! Slices run on threads spawned for the call and joined before return.
//! The partitioner never submits work to the engine task queue in
//! `wasi_nn.zig`: a task waiting on sub-tasks queued behind itself could
//! starve the engine workers, so the executor here is dedicated.

const std = @import("std");
const accel = @import("wasi_nn_accel.zig");

const Ops = accel.MultidimensionalTensorOps;

/// Records which thread executed each row slice of one partitioned call,
/// so tests can prove the work really left the calling thread. Slot `i`
/// holds the id of the thread that ran slice `i`; each slot is written
/// by that slice's own thread before it starts and read only after every
/// slice has joined.
pub const Participation = struct {
    pub const max_partitions: usize = 64;

    thread_ids: [max_partitions]std.Thread.Id = undefined,
    slice_count: usize = 0,

    /// Number of distinct thread ids across the recorded slices.
    pub fn distinctThreadCount(self: *const Participation) usize {
        var distinct: usize = 0;
        var i: usize = 0;
        while (i < self.slice_count) : (i += 1) {
            var seen = false;
            var j: usize = 0;
            while (j < i) : (j += 1) {
                if (self.thread_ids[j] == self.thread_ids[i]) {
                    seen = true;
                    break;
                }
            }
            if (!seen) distinct += 1;
        }
        return distinct;
    }
};

const RowRange = struct { start: usize, end: usize };

/// Splits `rows` into `parts` contiguous ranges. The first `rows % parts`
/// ranges hold one extra row, so every row lands in exactly one range
/// and range lengths differ by at most one.
fn rowRange(rows: usize, parts: usize, idx: usize) RowRange {
    const base = rows / parts;
    const extra = rows % parts;
    const start = idx * base + @min(idx, extra);
    const len = base + @as(usize, @intFromBool(idx < extra));
    return .{ .start = start, .end = start + len };
}

fn effectivePartitions(rows: usize, requested: usize) usize {
    if (rows == 0 or requested <= 1) return 1;
    return @min(@min(requested, rows), Participation.max_partitions);
}

/// Runs `runSlice(ctx, start, end)` over the row range split into
/// partitions. Slices 1.. run on spawned threads held behind a start
/// gate until every spawn has been attempted, so all workers are alive
/// at once when they record their thread ids. A slice whose spawn fails
/// runs on the calling thread instead; the result is the same either
/// way, only the participation record shows it.
fn SliceRunner(comptime Ctx: type, comptime runSlice: fn (Ctx, usize, usize) void) type {
    return struct {
        const Shared = struct {
            ctx: Ctx,
            rows: usize,
            parts: usize,
            participation: ?*Participation,
            gate: std.atomic.Value(u32) = .init(0),
        };

        fn worker(shared: *Shared, slice_idx: usize) void {
            while (shared.gate.load(.acquire) == 0) {
                std.atomic.spinLoopHint();
            }
            if (shared.participation) |rec| {
                rec.thread_ids[slice_idx] = std.Thread.getCurrentId();
            }
            const range = rowRange(shared.rows, shared.parts, slice_idx);
            runSlice(shared.ctx, range.start, range.end);
        }

        fn run(rows: usize, partitions: usize, participation: ?*Participation, ctx: Ctx) void {
            const parts = effectivePartitions(rows, partitions);
            if (participation) |rec| rec.slice_count = parts;
            if (parts <= 1) {
                if (participation) |rec| rec.thread_ids[0] = std.Thread.getCurrentId();
                runSlice(ctx, 0, rows);
                return;
            }

            var shared = Shared{
                .ctx = ctx,
                .rows = rows,
                .parts = parts,
                .participation = participation,
            };
            var handles: [Participation.max_partitions]?std.Thread = undefined;
            for (&handles) |*h| h.* = null;
            var inline_slices: [Participation.max_partitions]usize = undefined;
            var inline_count: usize = 0;

            var idx: usize = 1;
            while (idx < parts) : (idx += 1) {
                handles[idx] = std.Thread.spawn(.{}, worker, .{ &shared, idx }) catch null;
                if (handles[idx] == null) {
                    inline_slices[inline_count] = idx;
                    inline_count += 1;
                }
            }
            shared.gate.store(1, .release);

            if (participation) |rec| rec.thread_ids[0] = std.Thread.getCurrentId();
            const first = rowRange(rows, parts, 0);
            runSlice(ctx, first.start, first.end);
            for (inline_slices[0..inline_count]) |s| {
                if (participation) |rec| rec.thread_ids[s] = std.Thread.getCurrentId();
                const r = rowRange(rows, parts, s);
                runSlice(ctx, r.start, r.end);
            }

            idx = 1;
            while (idx < parts) : (idx += 1) {
                if (handles[idx]) |h| h.join();
            }
        }
    };
}

/// Maximum number of threads one `runIndexParallel` call spawns.
pub const max_index_workers: usize = 8;

/// Runs `work(ctx, index)` exactly once for every index in
/// `0..count`, on the same dedicated executor as the row slices:
/// threads spawned for the call, held behind a start gate until every
/// spawn has been attempted, and joined before return. The calling
/// thread runs index 0, then any index whose spawn failed, then any
/// index past the spawn cap. Nothing is submitted to the engine task
/// queue, for the reason given at the top of this module.
///
/// When `thread_ids` is given it must hold at least `count` slots;
/// slot `i` receives the id of the thread that ran index `i`, written
/// by that thread before it starts and read by the caller only after
/// every spawned thread has joined.
pub fn runIndexParallel(
    comptime Ctx: type,
    comptime work: fn (Ctx, usize) void,
    ctx: Ctx,
    count: usize,
    thread_ids: ?[]std.Thread.Id,
) void {
    if (count == 0) return;
    const spawned = @min(count - 1, max_index_workers);
    if (spawned == 0) {
        for (0..count) |i| {
            if (thread_ids) |ids| ids[i] = std.Thread.getCurrentId();
            work(ctx, i);
        }
        return;
    }

    const Shared = struct {
        ctx: Ctx,
        gate: std.atomic.Value(u32) = .init(0),

        fn worker(shared: *@This(), index: usize, ids: ?[]std.Thread.Id) void {
            while (shared.gate.load(.acquire) == 0) {
                std.atomic.spinLoopHint();
            }
            if (ids) |t| t[index] = std.Thread.getCurrentId();
            work(shared.ctx, index);
        }
    };

    var shared = Shared{ .ctx = ctx };
    var handles: [max_index_workers]?std.Thread = @splat(null);
    var inline_indices: [max_index_workers]usize = undefined;
    var inline_count: usize = 0;

    for (1..spawned + 1) |i| {
        handles[i - 1] = std.Thread.spawn(.{}, Shared.worker, .{ &shared, i, thread_ids }) catch null;
        if (handles[i - 1] == null) {
            inline_indices[inline_count] = i;
            inline_count += 1;
        }
    }
    shared.gate.store(1, .release);

    if (thread_ids) |ids| ids[0] = std.Thread.getCurrentId();
    work(ctx, 0);
    for (inline_indices[0..inline_count]) |i| {
        if (thread_ids) |ids| ids[i] = std.Thread.getCurrentId();
        work(ctx, i);
    }
    for (handles) |h| {
        if (h) |th| th.join();
    }
    for (spawned + 1..count) |i| {
        if (thread_ids) |ids| ids[i] = std.Thread.getCurrentId();
        work(ctx, i);
    }
}

/// Mirrors the buffer validation `gemm` and `fuseGemm` share in
/// `wasi_nn_accel.zig`. That predicate is private to the AMX engine, so
/// the partitioned entries repeat it here to accept and reject exactly
/// the same shapes; the parity is pinned by the invalid-buffer tests.
fn gemmBuffersValid(
    m: usize,
    n: usize,
    k: usize,
    a: []align(1) const f32,
    b: []align(1) const f32,
    c: []align(1) const f32,
    bias: ?[]align(1) const f32,
) bool {
    if (m == 0 or n == 0) return false;
    const a_need = std.math.mul(usize, m, k) catch return false;
    const b_need = std.math.mul(usize, k, n) catch return false;
    const c_need = std.math.mul(usize, m, n) catch return false;
    if (a.len < a_need or b.len < b_need or c.len < c_need) return false;
    if (bias) |bs| {
        if (bs.len < n) return false;
    }
    return true;
}

const GemmCtx = struct {
    n: usize,
    k: usize,
    a: []align(1) const f32,
    b: []align(1) const f32,
    c: []align(1) f32,
    bias: ?[]align(1) const f32,
};

/// The row loop of `MultidimensionalTensorOps.gemm` (non-AMX path)
/// restricted to rows [row_start, row_end).
fn gemmRows(ctx: GemmCtx, row_start: usize, row_end: usize) void {
    var i: usize = row_start;
    while (i < row_end) : (i += 1) {
        var j: usize = 0;
        while (j + 8 <= ctx.n) : (j += 8) {
            var acc: @Vector(8, f32) = if (ctx.bias) |bs| blk: {
                var bv: [8]f32 = undefined;
                inline for (0..8) |lane| bv[lane] = bs[j + lane];
                break :blk bv;
            } else @splat(0.0);
            var p: usize = 0;
            while (p < ctx.k) : (p += 1) {
                const av: @Vector(8, f32) = @splat(ctx.a[i * ctx.k + p]);
                var bv: [8]f32 = undefined;
                inline for (0..8) |lane| bv[lane] = ctx.b[p * ctx.n + j + lane];
                acc += av * @as(@Vector(8, f32), bv);
            }
            const res: [8]f32 = acc;
            inline for (0..8) |lane| ctx.c[i * ctx.n + j + lane] = res[lane];
        }
        while (j < ctx.n) : (j += 1) {
            var sum: f32 = if (ctx.bias) |bs| bs[j] else 0.0;
            var p: usize = 0;
            while (p < ctx.k) : (p += 1) {
                sum += ctx.a[i * ctx.k + p] * ctx.b[p * ctx.n + j];
            }
            ctx.c[i * ctx.n + j] = sum;
        }
    }
}

const FusedGemmCtx = struct {
    n: usize,
    k: usize,
    a: []align(1) const f32,
    b: []align(1) const f32,
    bias: ?[]align(1) const f32,
    activation: Ops.Activation,
    out: []align(1) f32,
};

/// The row loop of `MultidimensionalTensorOps.fuseGemm` restricted to
/// rows [row_start, row_end).
fn fuseGemmRows(ctx: FusedGemmCtx, row_start: usize, row_end: usize) void {
    var i: usize = row_start;
    while (i < row_end) : (i += 1) {
        var j: usize = 0;
        while (j < ctx.n) : (j += 1) {
            var acc: f32 = if (ctx.bias) |bs| bs[j] else 0.0;
            var p: usize = 0;
            while (p < ctx.k) : (p += 1) {
                acc += ctx.a[i * ctx.k + p] * ctx.b[p * ctx.n + j];
            }
            ctx.out[i * ctx.n + j] = switch (ctx.activation) {
                .none => acc,
                .silu => acc * (1.0 / (1.0 + std.math.exp(-acc))),
                .relu => if (acc > 0) acc else 0,
            };
        }
    }
}

const SoftmaxCtx = struct {
    data: []align(1) f32,
    cols: usize,
};

/// The per-row body of `MultidimensionalTensorOps.softmax` restricted
/// to rows [row_start, row_end).
fn softmaxRows(ctx: SoftmaxCtx, row_start: usize, row_end: usize) void {
    var r: usize = row_start;
    while (r < row_end) : (r += 1) {
        const slice = ctx.data[r * ctx.cols .. (r + 1) * ctx.cols];
        var max_val: f32 = slice[0];
        for (slice[1..]) |v| {
            if (!std.math.isNan(v) and (std.math.isNan(max_val) or v > max_val)) {
                max_val = v;
            }
        }
        if (std.math.isNan(max_val)) {
            @memset(slice, 0.0);
            continue;
        }
        var sum: f32 = 0.0;
        for (slice) |*v| {
            if (std.math.isNan(v.*)) {
                v.* = 0.0;
            } else {
                v.* = std.math.exp(v.* - max_val);
                sum += v.*;
            }
        }
        if (sum > 0.0 and std.math.isFinite(sum)) {
            for (slice) |*v| {
                v.* /= sum;
            }
        }
    }
}

/// Row-partitioned counterparts of `MultidimensionalTensorOps`. Each
/// entry validates exactly like its sequential counterpart and, given
/// the same inputs, writes bit-identical output.
pub const PartitionedTensorOps = struct {
    /// `gemm` with the row range split across up to `partitions` threads.
    pub fn gemm(
        m: usize,
        n: usize,
        k: usize,
        a: []align(1) const f32,
        b: []align(1) const f32,
        c: []align(1) f32,
        bias: ?[]align(1) const f32,
        partitions: usize,
        participation: ?*Participation,
    ) void {
        if (!gemmBuffersValid(m, n, k, a, b, c, bias)) return;
        if (accel.IntelAmxEngine.hardwarePathUsable()) {
            // The AMX path is one tiled call, not row loops; keep the
            // sequential entry so its behavior is preserved exactly, and
            // record the single slice it runs on this thread.
            if (participation) |rec| {
                rec.slice_count = 1;
                rec.thread_ids[0] = std.Thread.getCurrentId();
            }
            Ops.gemm(m, n, k, a, b, c, bias);
            return;
        }
        const ctx = GemmCtx{ .n = n, .k = k, .a = a, .b = b, .c = c, .bias = bias };
        SliceRunner(GemmCtx, gemmRows).run(m, partitions, participation, ctx);
    }

    /// `fuseGemm` with the row range split across up to `partitions`
    /// threads. Counts one dispatch per accepted call, like the
    /// sequential entry.
    pub fn fuseGemm(
        m: usize,
        n: usize,
        k: usize,
        a: []align(1) const f32,
        b: []align(1) const f32,
        bias: ?[]align(1) const f32,
        activation: Ops.Activation,
        out: []align(1) f32,
        partitions: usize,
        participation: ?*Participation,
    ) void {
        if (!gemmBuffersValid(m, n, k, a, b, out, bias)) return;
        _ = Ops.fused_gemm_dispatches.fetchAdd(1, .monotonic);
        const ctx = FusedGemmCtx{
            .n = n,
            .k = k,
            .a = a,
            .b = b,
            .bias = bias,
            .activation = activation,
            .out = out,
        };
        SliceRunner(FusedGemmCtx, fuseGemmRows).run(m, partitions, participation, ctx);
    }

    /// `softmax` with the row range split across up to `partitions`
    /// threads.
    pub fn softmax(
        data: []align(1) f32,
        rows: usize,
        cols: usize,
        partitions: usize,
        participation: ?*Participation,
    ) void {
        if (rows == 0 or cols == 0) return;
        const total = std.math.mul(usize, rows, cols) catch return;
        if (data.len < total) return;
        const ctx = SoftmaxCtx{ .data = data, .cols = cols };
        SliceRunner(SoftmaxCtx, softmaxRows).run(rows, partitions, participation, ctx);
    }
};
