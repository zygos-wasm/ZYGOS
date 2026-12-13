const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const vm = zygos.vm;

extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceFrequency(lpFrequency: *i64) callconv(.winapi) i32;

fn getTimestampNs() u64 {
    if (comptime builtin.os.tag == .windows) {
        var ticks: i64 = undefined;
        var freq: i64 = undefined;
        _ = QueryPerformanceCounter(&ticks);
        _ = QueryPerformanceFrequency(&freq);
        if (freq == 0) return 0;
        return @intCast(@divTrunc(@as(i128, ticks) * 1_000_000_000, freq));
    } else {
        const c = struct {
            const Timespec = extern struct {
                sec: isize,
                nsec: isize,
            };
            pub extern "c" fn clock_gettime(clk_id: c_int, tp: *Timespec) c_int;
        };
        var ts: c.Timespec = undefined;
        _ = c.clock_gettime(1, &ts); // CLOCK_MONOTONIC = 1
        return @intCast(@as(i64, @intCast(ts.sec)) * 1_000_000_000 + @as(i64, @intCast(ts.nsec)));
    }
}

/// Pins the current executing thread to a specific CPU core to reduce context switching/scheduling noise.
fn pinCurrentThreadToCpu(cpu_index: usize) !void {
    if (comptime builtin.os.tag == .windows) {
        const win = struct {
            extern "kernel32" fn SetThreadAffinityMask(hThread: ?*anyopaque, dwThreadAffinityMask: usize) callconv(.winapi) usize;
            extern "kernel32" fn GetCurrentThread() callconv(.winapi) ?*anyopaque;
        };
        const mask = @as(usize, 1) << @intCast(cpu_index);
        const thread = win.GetCurrentThread();
        const ret = win.SetThreadAffinityMask(thread, mask);
        if (ret == 0) return error.SetAffinityFailed;
    } else if (comptime builtin.os.tag == .linux) {
        const linux = struct {
            extern "c" fn sched_setaffinity(pid: i32, cpusetsize: usize, mask: *const anyopaque) c_int;
        };
        var mask: [128]u8 = @splat(0);
        const byte_idx = cpu_index / 8;
        const bit_idx = cpu_index % 8;
        if (byte_idx < mask.len) {
            mask[byte_idx] |= (@as(u8, 1) << @intCast(bit_idx));
        }
        const ret = linux.sched_setaffinity(0, mask.len, &mask);
        if (ret != 0) return error.SetAffinityFailed;
    }
}

pub const DEFAULT_WARMUP_MS: u32 = 50;
pub const DEFAULT_COOLDOWN_MS: u32 = 100;

/// Dynamic CPU Clock Stabilization (Warm-Up phase)
/// Ramps up the core frequency and scales P-states/C-states out of low-power mode.
fn stabilizeCpuClockWithMs(warmup_ms: u32) void {
    if (warmup_ms == 0) return;
    var dummy: u64 = 0;
    const target_ns: u64 = @as(u64, warmup_ms) * 1_000_000;
    const start = getTimestampNs();
    while (getTimestampNs() - start < target_ns) {
        dummy +%= 1;
    }
    if (dummy == 0) {}
}

fn stabilizeCpuClock() void {
    stabilizeCpuClockWithMs(DEFAULT_WARMUP_MS);
}

/// Thermal Cool-down period
/// Prevents the host CPU from entering thermal throttling states during high workload.
fn coolDownWithMs(cooldown_ms: u32) void {
    if (cooldown_ms == 0) return;
    if (comptime builtin.os.tag == .windows) {
        const win = struct {
            extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
        };
        win.Sleep(cooldown_ms);
    } else {
        const c = struct {
            const Timespec = extern struct {
                sec: isize,
                nsec: isize,
            };
            pub extern "c" fn nanosleep(req: *const Timespec, rem: ?*Timespec) c_int;
        };
        var req = c.Timespec{
            .sec = @intCast(cooldown_ms / 1000),
            .nsec = @intCast((@as(u64, cooldown_ms) % 1000) * 1_000_000),
        };
        _ = c.nanosleep(&req, null);
    }
}

fn coolDown() void {
    coolDownWithMs(DEFAULT_COOLDOWN_MS);
}

const Stats = struct {
    min: u64,
    max: u64,
    median: u64,
    iqm: u64,
};

/// Computes robust statistics on the benchmarking run times.
/// Discards the outer 25% outliers on both ends to calculate the Interquartile Mean (IQM).
fn calculateStats(runs: []u64) Stats {
    if (runs.len == 0) return .{ .min = 0, .max = 0, .median = 0, .iqm = 0 };
    std.mem.sort(u64, runs, {}, std.sort.asc(u64));
    const n = runs.len;
    const min = runs[0];
    const max = runs[n - 1];
    const median = runs[n / 2];

    const discard = n / 4;
    var sum: u64 = 0;
    const count = n - 2 * discard;
    if (count == 0) return .{ .min = min, .max = max, .median = median, .iqm = median };
    for (runs[discard .. n - discard]) |run| {
        sum += run;
    }
    const iqm = sum / count;

    return .{ .min = min, .max = max, .median = median, .iqm = iqm };
}

const BenchReportEntry = struct {
    name: []const u8,
    supported: bool,
    stats: Stats,
};

const OutputFormat = enum {
    console,
    json,
    markdown,
};

fn nsToMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

fn printBenchmarkResult(label: []const u8, stats: Stats) void {
    std.debug.print("{s:<39} | IQM: {d:6.3}ms | Min: {d:6.3}ms | Med: {d:6.3}ms | Max: {d:6.3}ms\n", .{
        label,
        nsToMs(stats.iqm),
        nsToMs(stats.min),
        nsToMs(stats.median),
        nsToMs(stats.max),
    });
}

fn emitJsonReport(
    allocator: std.mem.Allocator,
    io: std.Io,
    entries: []const BenchReportEntry,
    warmup_ms: u32,
    cooldown_ms: u32,
    runs_count: usize,
) !void {
    const timestamp_s = std.Io.Clock.Timestamp.now(io, .real).raw.toSeconds();
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();

    try aw.writer.print(
        "{{\n  \"timestamp_unix_s\": {d},\n  \"warmup_ms\": {d},\n  \"cooldown_ms\": {d},\n  \"runs_per_bench\": {d},\n  \"benchmarks\": [\n",
        .{ timestamp_s, warmup_ms, cooldown_ms, runs_count },
    );
    for (entries, 0..) |entry, idx| {
        const comma = if (idx + 1 < entries.len) "," else "";
        try aw.writer.print(
            "    {{\"name\": \"{s}\", \"supported\": {s}, \"iqm_ns\": {d}, \"min_ns\": {d}, \"median_ns\": {d}, \"max_ns\": {d}, \"iqm_ms\": {d:.3}, \"min_ms\": {d:.3}, \"median_ms\": {d:.3}, \"max_ms\": {d:.3}}}{s}\n",
            .{
                entry.name,
                if (entry.supported) "true" else "false",
                entry.stats.iqm,
                entry.stats.min,
                entry.stats.median,
                entry.stats.max,
                nsToMs(entry.stats.iqm),
                nsToMs(entry.stats.min),
                nsToMs(entry.stats.median),
                nsToMs(entry.stats.max),
                comma,
            },
        );
    }
    try aw.writer.writeAll("  ]\n}\n");
    try std.Io.File.stdout().writeStreamingAll(io, aw.written());
}

fn emitMarkdownReport(
    allocator: std.mem.Allocator,
    io: std.Io,
    entries: []const BenchReportEntry,
    warmup_ms: u32,
    cooldown_ms: u32,
    runs_count: usize,
) !void {
    const timestamp_s = std.Io.Clock.Timestamp.now(io, .real).raw.toSeconds();
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();

    try aw.writer.print(
        "# ZYGOS Performance Benchmark Report\n\n- Timestamp (Unix s): `{d}`\n- Warm-up: `{d}ms`\n- Thermal Cool-down: `{d}ms`\n- Runs per Benchmark: `{d}`\n\n| Benchmark | Status | IQM (ms) | Min (ms) | Median (ms) | Max (ms) |\n|---|---|---:|---:|---:|---:|\n",
        .{ timestamp_s, warmup_ms, cooldown_ms, runs_count },
    );
    for (entries) |entry| {
        if (entry.supported) {
            try aw.writer.print(
                "| {s} | ok | {d:.3} | {d:.3} | {d:.3} | {d:.3} |\n",
                .{
                    entry.name,
                    nsToMs(entry.stats.iqm),
                    nsToMs(entry.stats.min),
                    nsToMs(entry.stats.median),
                    nsToMs(entry.stats.max),
                },
            );
        } else {
            try aw.writer.print("| {s} | unsupported | - | - | - | - |\n", .{entry.name});
        }
    }
    try std.Io.File.stdout().writeStreamingAll(io, aw.written());
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var output_format: OutputFormat = .console;
    var warmup_ms: u32 = DEFAULT_WARMUP_MS;
    var cooldown_ms: u32 = DEFAULT_COOLDOWN_MS;

    var arg_i: usize = 1;
    while (arg_i < args.len) : (arg_i += 1) {
        const arg = args[arg_i];
        if (std.mem.eql(u8, arg, "--json")) {
            output_format = .json;
        } else if (std.mem.eql(u8, arg, "--md") or std.mem.eql(u8, arg, "--markdown")) {
            output_format = .markdown;
        } else if (std.mem.eql(u8, arg, "--warmup-ms") and arg_i + 1 < args.len) {
            warmup_ms = try std.fmt.parseInt(u32, args[arg_i + 1], 10);
            arg_i += 1;
        } else if (std.mem.eql(u8, arg, "--cooldown-ms") and arg_i + 1 < args.len) {
            cooldown_ms = try std.fmt.parseInt(u32, args[arg_i + 1], 10);
            arg_i += 1;
        }
    }

    if (output_format == .console) {
        std.debug.print("\n=== ZYGOS PERFORMANCE BENCHMARKS (Isolated & Stabilized) ===\n", .{});
    }

    // Pin main execution thread to CPU core 0 to mitigate context switching noise
    pinCurrentThreadToCpu(0) catch |err| {
        if (output_format == .console) {
            std.debug.print("Warning: Could not set CPU affinity: {}\n", .{err});
        }
    };

    // Arithmetic loop bytecode: 1,000,000 iterations
    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x01, 0x7F, 0x00, // type section
        0x03, 0x02, 0x01, 0x00, // func section
        0x07, 0x09, 0x01, 0x05, 'b', 'e', 'n', 'c', 'h', 0x00, 0x00, // export "bench"
        0x0A, 0x10, 0x01, 0x0E, 0x00, // code section
        0x03, 0x40, // loop void
        0x20, 0x00, // local.get 0
        0x41, 0x01, // i32.const 1
        0x6B, // i32.sub
        0x22, 0x00, // local.tee 0
        0x0D, 0x00, // br_if 0
        0x0B, 0x0B, // end, end
    };

    var dec = zygos.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    const iterations = zygos.types.Value{ .i32 = 1_000_000 };
    const runs_count = 15;
    var runs: [runs_count]u64 = undefined;
    var entries: [5]BenchReportEntry = undefined;

    // 1. Benchmark: Pure Interpreter (No Fuel, No Epoch)
    {
        var store = vm.Store.init(allocator);
        defer store.deinit();
        var linker = vm.Linker.init(allocator);
        defer linker.deinit();
        var instance = try vm.instantiate(allocator, &store, &mod, &linker);
        defer instance.deinit();

        var r: usize = 0;
        while (r < runs_count) : (r += 1) {
            stabilizeCpuClockWithMs(warmup_ms);
            const start = getTimestampNs();
            var results: [0]zygos.types.Value = undefined;
            _ = try instance.invokeFunctionIdx(0, &.{iterations}, &results);
            runs[r] = getTimestampNs() - start;
            coolDownWithMs(cooldown_ms);
        }
        entries[0] = .{ .name = "1. Pure Interpreter (No Fuel/Epoch)", .supported = true, .stats = calculateStats(&runs) };
        if (output_format == .console) printBenchmarkResult(entries[0].name, entries[0].stats);
    }

    // 2. Benchmark: Interpreter with Fuel Costing
    {
        var store = vm.Store.init(allocator);
        defer store.deinit();
        var linker = vm.Linker.init(allocator);
        defer linker.deinit();
        var instance = try vm.instantiate(allocator, &store, &mod, &linker);
        defer instance.deinit();

        var r: usize = 0;
        while (r < runs_count) : (r += 1) {
            store.fuel = 6_000_000;
            stabilizeCpuClockWithMs(warmup_ms);
            const start = getTimestampNs();
            var results: [0]zygos.types.Value = undefined;
            _ = try instance.invokeFunctionIdx(0, &.{iterations}, &results);
            runs[r] = getTimestampNs() - start;
            coolDownWithMs(cooldown_ms);
        }
        entries[1] = .{ .name = "2. Interpreter with Fuel Costing", .supported = true, .stats = calculateStats(&runs) };
        if (output_format == .console) printBenchmarkResult(entries[1].name, entries[1].stats);
    }

    // 3. Benchmark: Interpreter with Epoch Manager (10ms check)
    {
        var epoch_mgr = zygos.vm.epoch.EpochManager.init(10);
        try epoch_mgr.start();
        defer epoch_mgr.deinit();

        var store = vm.Store.init(allocator);
        defer store.deinit();
        store.epoch_ptr = epoch_mgr.getEpochPtr();
        var linker = vm.Linker.init(allocator);
        defer linker.deinit();
        var instance = try vm.instantiate(allocator, &store, &mod, &linker);
        defer instance.deinit();

        var r: usize = 0;
        while (r < runs_count) : (r += 1) {
            store.epoch_deadline = store.epoch_ptr.?.* + 1000;
            stabilizeCpuClockWithMs(warmup_ms);
            const start = getTimestampNs();
            var results: [0]zygos.types.Value = undefined;
            _ = try instance.invokeFunctionIdx(0, &.{iterations}, &results);
            runs[r] = getTimestampNs() - start;
            coolDownWithMs(cooldown_ms);
        }
        entries[2] = .{ .name = "3. Interpreter with Epoch Manager", .supported = true, .stats = calculateStats(&runs) };
        if (output_format == .console) printBenchmarkResult(entries[2].name, entries[2].stats);
    }

    // 4. Benchmark: JIT (if available)
    var entry_count: usize = 4;
    if (comptime zygos.has_native_jit) {
        var store = vm.Store.init(allocator);
        defer store.deinit();
        var linker = vm.Linker.init(allocator);
        defer linker.deinit();

        var dispatcher = try zygos.jit.compileModuleJit(allocator, &mod, false);
        defer if (dispatcher.decRef()) {
            dispatcher.deinit();
            allocator.destroy(dispatcher);
        };

        var r: usize = 0;
        while (r < runs_count) : (r += 1) {
            stabilizeCpuClockWithMs(warmup_ms);
            const start = getTimestampNs();
            _ = try dispatcher.invoke(&store, 0, &[_]i64{1_000_000});
            runs[r] = getTimestampNs() - start;
            coolDownWithMs(cooldown_ms);
        }
        entries[3] = .{ .name = "4. JIT (Tier-1 Baseline)", .supported = true, .stats = calculateStats(&runs) };
        if (output_format == .console) printBenchmarkResult(entries[3].name, entries[3].stats);

        try dispatcher.optimizeFunction(&store, 0);
        r = 0;
        while (r < runs_count) : (r += 1) {
            stabilizeCpuClockWithMs(warmup_ms);
            const start = getTimestampNs();
            _ = try dispatcher.invoke(&store, 0, &[_]i64{1_000_000});
            runs[r] = getTimestampNs() - start;
            coolDownWithMs(cooldown_ms);
        }
        entries[4] = .{ .name = "5. JIT (Tier-2 Optimizing)", .supported = true, .stats = calculateStats(&runs) };
        entry_count = 5;
        if (output_format == .console) printBenchmarkResult(entries[4].name, entries[4].stats);
    } else {
        entries[3] = .{ .name = "4. JIT (Tier-1 Baseline)", .supported = false, .stats = .{ .min = 0, .max = 0, .median = 0, .iqm = 0 } };
        if (output_format == .console) std.debug.print("4. JIT (Not supported on this platform)\n", .{});
    }

    switch (output_format) {
        .console => std.debug.print("-------------------------------------------------------------------------\n\n", .{}),
        .json => try emitJsonReport(allocator, init.io, entries[0..entry_count], warmup_ms, cooldown_ms, runs_count),
        .markdown => try emitMarkdownReport(allocator, init.io, entries[0..entry_count], warmup_ms, cooldown_ms, runs_count),
    }
}

test "Interquartile Mean (IQM) Calculation Correctness" {
    var samples = [_]u64{ 100, 10, 20, 30, 40, 50, 60, 70 };
    // Sorted: 10, 20, 30, 40, 50, 60, 70, 100
    // n = 8. discard = 2. Middle 4 samples: 30, 40, 50, 60. Sum = 180. IQM = 45.
    const stats = calculateStats(&samples);
    try std.testing.expectEqual(@as(u64, 10), stats.min);
    try std.testing.expectEqual(@as(u64, 100), stats.max);
    try std.testing.expectEqual(@as(u64, 45), stats.iqm);
}

test "CPU Core Affinity Pinning Isolation" {
    pinCurrentThreadToCpu(0) catch {};
}

test "CPU Frequency Warm-Up and Thermal Cool-Down Timing" {
    const start_warmup = getTimestampNs();
    stabilizeCpuClock();
    const warmup_elapsed = getTimestampNs() - start_warmup;
    try std.testing.expect(warmup_elapsed >= 40_000_000);

    const start_cooldown = getTimestampNs();
    coolDown();
    const cooldown_elapsed = getTimestampNs() - start_cooldown;
    try std.testing.expect(cooldown_elapsed >= 80_000_000);
}
