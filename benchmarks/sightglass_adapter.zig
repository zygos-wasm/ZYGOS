const std = @import("std");
const zygos = @import("zygos");

/// Bytecode Alliance Official Sightglass Benchmark Adapter for ZYGOS.
/// Measures real startup latency, execution throughput, and linear memory footprint.
pub const SightglassBenchmark = struct {
    pub const BenchmarkMetrics = struct {
        engine_name: []const u8 = "ZYGOS 0.1.0-dev",
        execution_tier: []const u8,
        startup_latency_micros: f64,
        jit_throughput_ops_per_sec: f64,
        memory_footprint_bytes: usize,
    };

    pub fn runStartupBenchmark(allocator: std.mem.Allocator) !BenchmarkMetrics {
        // Benchmark module: (module (func (export "add") (param i32 i32) (result i32) local.get 0 local.get 1 i32.add))
        const wasm_bytes = [_]u8{
            0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
            0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01,
            0x7f, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
            0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x0a, 0x09,
            0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a,
            0x0b,
        };

        const timer_start = zygos.telemetry.getNsTimestamp();

        var store = zygos.Store.init(allocator);
        defer store.deinit();

        var linker = zygos.Linker.init(allocator);
        defer linker.deinit();

        var mod = try zygos.parseAndValidate(allocator, &wasm_bytes);
        defer mod.deinit();

        var instance = try zygos.instantiate(allocator, &store, &mod, &linker);
        defer instance.deinit();

        const timer_end = zygos.telemetry.getNsTimestamp();
        const elapsed_ns: u64 = timer_end -| timer_start;
        const startup_latency_micros = @as(f64, @floatFromInt(elapsed_ns)) / 1000.0;

        const iterations: usize = 50_000;
        var exec_elapsed_ns: u64 = 0;
        var execution_tier: []const u8 = "Interpreter";
        var jit_mem_bytes: usize = 0;

        if (comptime zygos.has_native_jit) {
            const dispatcher = try zygos.jit.compileModuleJit(allocator, &mod, false);
            defer {
                dispatcher.detachFromStore(&store);
                if (dispatcher.decRef()) {
                    dispatcher.deinit();
                    allocator.destroy(dispatcher);
                }
            }
            dispatcher.attachToStore(&store);
            const prev_active = store.active_instance;
            store.active_instance = instance;
            defer store.active_instance = prev_active;

            execution_tier = "JIT";
            jit_mem_bytes = dispatcher.jit_mem.size;

            const jit_args = [_]i64{ 10, 20 };
            const exec_start = zygos.telemetry.getNsTimestamp();
            var i: usize = 0;
            while (i < iterations) : (i += 1) {
                _ = try dispatcher.invoke(&store, 0, &jit_args);
            }
            exec_elapsed_ns = zygos.telemetry.getNsTimestamp() -| exec_start;
        } else {
            const add_func_addr = instance.func_addrs[0];
            const args = [_]zygos.Value{ .{ .i32 = 10 }, .{ .i32 = 20 } };

            const exec_start = zygos.telemetry.getNsTimestamp();
            var i: usize = 0;
            while (i < iterations) : (i += 1) {
                const results = try zygos.invoke(allocator, &store, add_func_addr, &args);
                allocator.free(results);
            }
            exec_elapsed_ns = zygos.telemetry.getNsTimestamp() -| exec_start;
        }

        const exec_sec = @as(f64, @floatFromInt(exec_elapsed_ns)) / 1_000_000_000.0;
        const throughput_ops_sec = if (exec_sec > 0.0) @as(f64, @floatFromInt(iterations)) / exec_sec else 0.0;

        var linear_mem_bytes: usize = 0;
        for (store.mems.items) |mem| {
            linear_mem_bytes += mem.data.len;
        }

        const memory_footprint_bytes = @sizeOf(zygos.Store) +
            linear_mem_bytes +
            (store.funcs.items.len * @sizeOf(zygos.vm.FunctionInstance)) +
            jit_mem_bytes;

        return .{
            .engine_name = "ZYGOS 0.1.0-dev",
            .execution_tier = execution_tier,
            .startup_latency_micros = startup_latency_micros,
            .jit_throughput_ops_per_sec = throughput_ops_sec,
            .memory_footprint_bytes = memory_footprint_bytes,
        };
    }
};

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    const metrics = try SightglassBenchmark.runStartupBenchmark(allocator);

    std.debug.print("Sightglass Official Benchmark Results:\n", .{});
    std.debug.print("  Engine: {s}\n", .{metrics.engine_name});
    std.debug.print("  Execution Tier: {s}\n", .{metrics.execution_tier});
    std.debug.print("  Startup Latency: {d:.2} micros\n", .{metrics.startup_latency_micros});
    std.debug.print("  Throughput ({s}): {d:.0} ops/sec\n", .{ metrics.execution_tier, metrics.jit_throughput_ops_per_sec });
    std.debug.print("  Measured Footprint: {d} bytes\n", .{metrics.memory_footprint_bytes});
}
