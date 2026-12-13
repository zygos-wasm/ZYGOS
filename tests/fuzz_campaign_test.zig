const std = @import("std");
const zygos = @import("zygos");

fn envU64(name: [*:0]const u8, default: u64) u64 {
    const raw = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(u64, std.mem.span(raw), 10) catch default;
}

test "parallel mutation campaign on every core" {
    const iters = envU64("ZYGOS_FUZZ_ITERS", 50_000_000);
    const threads = envU64("ZYGOS_FUZZ_THREADS", 0);
    const use_gpu = envU64("ZYGOS_FUZZ_GPU", 0) != 0;
    const diff_exec = envU64("ZYGOS_FUZZ_EXEC", 1) != 0;
    const default_mask: u64 = if (iters >= 10_000_000) 4095 else 63;
    const exec_mask = envU64("ZYGOS_FUZZ_EXEC_MASK", default_mask);
    const par = zygos.hyperscale_engine.parallel;
    const rep = try par.run(std.heap.page_allocator, .{
        .iterations = iters,
        .threads = @intCast(threads),
        .use_gpu = use_gpu,
        .differential_exec = diff_exec,
        .exec_sample_mask = exec_mask,
    });
    const rate = rep.perSecond();
    std.debug.print(
        "[FUZZ-RESULT] threads={d} iterations={d} elapsed={d} ms rate={d:.0} iter/s decoded={d} validated={d} rejected={d} leak_samples={d} leaks={d} exec_checked={d} exec_fuel={d} exec_mismatches={d}\n",
        .{ rep.threads, rep.stats.iterations, rep.elapsed_ns / 1_000_000, rate, rep.stats.decoded, rep.stats.validated, rep.stats.rejected, rep.stats.leak_samples, rep.stats.leaks, rep.stats.exec_checked, rep.stats.exec_fuel_exhausted, rep.stats.exec_mismatches },
    );
    std.debug.print(
        "[FUZZ-GPU] requested={} state={s} batches={d} gpu_seeds={d} cpu_seeds={d} paused_ms={d} max_hotspot={d}C\n",
        .{ use_gpu, @tagName(rep.gpu.state), rep.gpu.batches, rep.stats.gpu_seeds, rep.stats.cpu_seeds, rep.gpu.paused_ms, rep.gpu.max_hotspot_c },
    );
    try std.testing.expectEqual(iters, rep.stats.iterations);
    try std.testing.expectEqual(@as(u64, 0), rep.stats.leaks);
    try std.testing.expectEqual(@as(u64, 0), rep.stats.exec_mismatches);
}
