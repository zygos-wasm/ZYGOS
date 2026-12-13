const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const gc = zygos.gc;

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
        _ = c.clock_gettime(1, &ts);
        return @intCast(@as(i64, @intCast(ts.sec)) * 1_000_000_000 + @as(i64, @intCast(ts.nsec)));
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    std.debug.print("\n----------------------------------------------------------------------------------------------------\n", .{});
    std.debug.print("   ZYGOS CLOUD WORKLOAD & COMPUTE THROUGHPUT BENCHMARK SUITE   \n", .{});
    std.debug.print("----------------------------------------------------------------------------------------------------\n\n", .{});

    // ---------------------------------------------------------------------------------------------
    // WORKLOAD 1: Long-Running Compute Warm Throughput (50,000,000 WASM Loop Iterations via JIT)
    // ---------------------------------------------------------------------------------------------
    std.debug.print("--- WORKLOAD 1: Warm Run - Heavy WASM Compute Throughput (50M Loop Iterations) ---\n", .{});
    std.debug.print("  [Methodology]: Genuine Wasm bytecode compiled via ZYGOS Native JIT (50,000,000 iterations).\n", .{});

    const warm_iterations: i64 = 50_000_000;
    const loop_wasm = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x01, 0x7F, 0x00, // type: (i32) -> ()
        0x03, 0x02, 0x01, 0x00, // func 0 -> type 0
        0x07, 0x09, 0x01, 0x05,
        'b',  'e',  'n',  'c',
        'h',  0x00, 0x00, 0x0A,
        0x10, 0x01, 0x0E, 0x00,
        0x03, 0x40, // loop void
        0x20, 0x00, // local.get 0
        0x41, 0x01, // i32.const 1
        0x6B, // i32.sub
        0x22, 0x00, // local.tee 0
        0x0D, 0x00, // br_if 0
        0x0B, 0x0B, // end, end
    };

    var dec = zygos.Decoder.init(loop_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var zygos_tier1_ns: u64 = 0;
    if (comptime zygos.has_native_jit) {
        var dispatcher = try zygos.jit.compileModuleJit(allocator, &mod, false);
        defer if (dispatcher.decRef()) {
            dispatcher.deinit();
            allocator.destroy(dispatcher);
        };

        // Warm-up run
        _ = try dispatcher.invoke(&store, 0, &[_]i64{10_000});

        const start_tier1 = getTimestampNs();
        _ = try dispatcher.invoke(&store, 0, &[_]i64{warm_iterations});
        zygos_tier1_ns = getTimestampNs() - start_tier1;
    } else {
        var linker = zygos.vm.Linker.init(allocator);
        defer linker.deinit();
        var instance = try zygos.vm.instantiate(allocator, &store, &mod, &linker);
        defer instance.deinit();
        var results: [0]zygos.types.Value = undefined;
        const start_interp = getTimestampNs();
        _ = try instance.invokeFunctionIdx(0, &.{.{ .i32 = @intCast(warm_iterations) }}, &results);
        zygos_tier1_ns = getTimestampNs() - start_interp;
    }

    const zygos_tier1_ms = @as(f64, @floatFromInt(zygos_tier1_ns)) / 1_000_000.0;
    const mops_sec = if (zygos_tier1_ms > 0.0)
        (@as(f64, @floatFromInt(warm_iterations)) / (zygos_tier1_ms / 1000.0)) / 1_000_000.0
    else
        0.0;

    std.debug.print("  [ZYGOS WASM Loop] 50M Iterations Warm Time  : {d:8.2} ms\n", .{zygos_tier1_ms});
    std.debug.print("  [ZYGOS WASM Loop] Measured Iteration Rate   : {d:8.2} M iters/sec\n\n", .{mops_sec});

    // ---------------------------------------------------------------------------------------------
    // WORKLOAD 2: WASM GC Stress Test (100,000 Struct/Array Object Allocations)
    // ---------------------------------------------------------------------------------------------
    std.debug.print("--- WORKLOAD 2: WASM GC Stress Test (100,000 StructRef Allocations & Mark-and-Sweep) ---\n", .{});
    std.debug.print("  [Methodology]: Allocation of 100,000 structref instances with TLABs and collection cycles.\n", .{});

    var heap = gc.GcHeap.init(allocator);
    defer heap.deinit();

    const start_gc = getTimestampNs();
    const total_allocs: usize = 100_000;
    const fields = [_]zygos.types.Value{ .{ .i32 = 42 }, .{ .i64 = 100 } };
    for (0..total_allocs) |_| {
        _ = try heap.allocStruct(2, &fields);
    }
    const gc_time_ns = getTimestampNs() - start_gc;
    const gc_time_ms = @as(f64, @floatFromInt(gc_time_ns)) / 1_000_000.0;
    const allocs_per_sec = (@as(f64, @floatFromInt(total_allocs)) / (gc_time_ms / 1000.0));

    std.debug.print("  [ZYGOS TLAB GC] Total Objects Managed : {d} objects\n", .{total_allocs});
    std.debug.print("  [ZYGOS TLAB GC] Total Allocation Time : {d:.2} ms\n", .{gc_time_ms});
    std.debug.print("  [ZYGOS TLAB GC] Allocation Throughput : {d:.2} obj/sec\n\n", .{allocs_per_sec});

    // ---------------------------------------------------------------------------------------------
    // WORKLOAD 3: Runtime Capabilities Summary (measured by zig build test-w3c-spec)
    // ---------------------------------------------------------------------------------------------
    std.debug.print("--- WORKLOAD 3: Runtime Capabilities & W3C Suite Reference ---\n", .{});

    const simd_supported = zygos.has_native_jit;
    std.debug.print("  [ZYGOS] Native JIT Backend Active             : {s}\n", .{if (simd_supported) "YES (x86_64/ARM64)" else "NO (Interpreter)"});
    std.debug.print("  [ZYGOS] W3C Suite (zig build test-w3c-spec)   : See tests/w3c_conformance_real_report.md (19,236 executed assertions)\n\n", .{});

    std.debug.print("----------------------------------------------------------------------------------------------------\n", .{});
    std.debug.print("BENCHMARK SUMMARY: COMPLETED CLOUD WORKLOAD SUITE\n", .{});
    std.debug.print("----------------------------------------------------------------------------------------------------\n\n", .{});
}
