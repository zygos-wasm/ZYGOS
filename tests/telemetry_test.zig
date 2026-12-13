const std = @import("std");
const zygos = @import("zygos");
const telemetry = zygos.telemetry;

// Static callbacks to observe host hook invocations
threadlocal var hook_instance_created: bool = false;
threadlocal var hook_instance_destroyed: bool = false;
threadlocal var hook_trap_triggered: bool = false;
threadlocal var hook_memory_peak_reported: bool = false;

fn onInstanceCreateHook(instance_id: usize, module_name: [*]const u8) callconv(.c) void {
    _ = instance_id;
    _ = module_name;
    hook_instance_created = true;
}

fn onInstanceDestroyHook(instance_id: usize) callconv(.c) void {
    _ = instance_id;
    hook_instance_destroyed = true;
}

fn onTrapHook(instance_id: usize, pc: u64, error_msg: [*]const u8) callconv(.c) void {
    _ = instance_id;
    _ = pc;
    _ = error_msg;
    hook_trap_triggered = true;
}

fn onMemoryPeakHook(instance_id: usize, allocated_bytes: usize) callconv(.c) void {
    _ = instance_id;
    _ = allocated_bytes;
    hook_memory_peak_reported = true;
}

test "Observability - OpenTelemetry Spans & W3C Traceparent" {
    const allocator = std.testing.allocator;

    const valid_tp = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";
    const parsed_ctx = try telemetry.TraceContext.parseTraceparent(valid_tp);
    var formatted_buf: [55]u8 = undefined;
    try std.testing.expectEqualStrings(valid_tp, parsed_ctx.formatTraceparent(&formatted_buf));

    try std.testing.expectError(error.InvalidTraceparent, telemetry.TraceContext.parseTraceparent("00-00000000000000000000000000000000-00f067aa0ba902b7-01"));
    try std.testing.expectError(error.InvalidTraceparent, telemetry.TraceContext.parseTraceparent("00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01"));
    try std.testing.expectError(error.UnsupportedTraceVersion, telemetry.TraceContext.parseTraceparent("ff-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"));
    try std.testing.expectError(error.InvalidTraceparent, telemetry.TraceContext.parseTraceparent("invalid"));

    const manager = try telemetry.TelemetryManager.init(allocator);
    defer manager.deinit();

    var span1 = try manager.startSpanFromTraceparent("span_1", valid_tp);
    var span1_tp: [55]u8 = undefined;
    const tp1 = span1.toTraceparent(&span1_tp);
    try std.testing.expect(std.mem.startsWith(u8, tp1, "00-4bf92f3577b34da6a3ce929d0e0e4736-"));
    try std.testing.expect(!std.mem.eql(u8, tp1, valid_tp));
    manager.endSpan(&span1);

    var span2 = manager.startSpan("span_2");
    manager.endSpan(&span2);

    var out_list = std.ArrayListUnmanaged(u8).empty;
    defer out_list.deinit(allocator);

    try manager.exportTracesJson(&out_list);

    const json = out_list.items;
    try std.testing.expect(std.mem.indexOf(u8, json, "\"service.name\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"span_1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"span_2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"traceId\": \"4bf92f3577b34da6a3ce929d0e0e4736\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"parentSpanId\": \"00f067aa0ba902b7\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"zygos.span.duration_ns\"") != null);
}

test "Observability - Host Hooks & Structured Trap JSON" {
    const allocator = std.testing.allocator;

    const manager = try telemetry.TelemetryManager.init(allocator);
    defer manager.deinit();

    hook_instance_created = false;
    hook_instance_destroyed = false;
    hook_trap_triggered = false;
    hook_memory_peak_reported = false;

    manager.setHooks(.{
        .on_instance_create = onInstanceCreateHook,
        .on_instance_destroy = onInstanceDestroyHook,
        .on_trap = onTrapHook,
        .on_memory_peak = onMemoryPeakHook,
    });

    manager.logInstanceCreate(42, "test_module");
    try std.testing.expect(hook_instance_created);

    manager.logInstanceDestroy(42);
    try std.testing.expect(hook_instance_destroyed);

    manager.logTrapStructured(42, 1024, "MemoryOutOfBounds");
    try std.testing.expect(hook_trap_triggered);
    try std.testing.expectEqual(@as(u64, 1), manager.traps_total.load(.acquire));

    const ctx = try telemetry.TraceContext.parseTraceparent("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01");
    manager.setActiveTraceContext(ctx);
    defer manager.clearActiveTraceContext();

    var trap_writer = std.Io.Writer.Allocating.init(allocator);
    defer trap_writer.deinit();
    try manager.formatTrapJson(&trap_writer.writer, 0x120, 7, "trap\"with\\quotes\nand\x01ctrl");

    const trap_json = trap_writer.written();
    const TrapPayload = struct {
        evt: []const u8,
        timestamp_ns: u64,
        instance_id: usize,
        pc: usize,
        code: u32,
        name: []const u8,
        traceparent: []const u8,
    };
    var parsed = try std.json.parseFromSlice(TrapPayload, allocator, trap_json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("trap", parsed.value.evt);
    try std.testing.expectEqual(@as(usize, 42), parsed.value.instance_id);
    try std.testing.expectEqual(@as(usize, 0x120), parsed.value.pc);
    try std.testing.expectEqual(@as(u32, 7), parsed.value.code);
    try std.testing.expectEqualStrings("trap\"with\\quotes\nand\x01ctrl", parsed.value.name);
    try std.testing.expectEqualStrings("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01", parsed.value.traceparent);

    manager.recordHeapAlloc(2048);
    try std.testing.expect(hook_memory_peak_reported);
}

test "Observability - Global Atomic performance counters" {
    telemetry.global_decoding_time_ns.store(0, .monotonic);
    telemetry.global_validation_time_ns.store(0, .monotonic);
    telemetry.global_jit_compilation_time_ns.store(0, .monotonic);

    _ = telemetry.global_decoding_time_ns.fetchAdd(500, .monotonic);
    _ = telemetry.global_validation_time_ns.fetchAdd(1000, .monotonic);
    _ = telemetry.global_jit_compilation_time_ns.fetchAdd(1500, .monotonic);

    try std.testing.expectEqual(@as(usize, 500), telemetry.global_decoding_time_ns.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1000), telemetry.global_validation_time_ns.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1500), telemetry.global_jit_compilation_time_ns.load(.monotonic));
}

test "Observability - Histogram and Prometheus /metrics Formatter" {
    const allocator = std.testing.allocator;

    const manager = try telemetry.TelemetryManager.init(allocator);
    defer manager.deinit();

    // Record samples across distinct latency buckets:
    // Bucket 0: <= 10 us (10_000 ns) -> 5_000 ns
    // Bucket 4: <= 1 ms (1_000_000 ns) -> 800_000 ns
    // Overflow bucket: > 100 ms (100_000_000 ns) -> 150_000_000 ns
    manager.recordDecodingTime(5_000);
    manager.recordDecodingTime(800_000);
    manager.recordDecodingTime(150_000_000);

    try std.testing.expectEqual(@as(u64, 3), manager.decoding_hist.count);
    try std.testing.expectEqual(@as(u64, 150_805_000), manager.decoding_hist.sum);

    try std.testing.expectEqual(@as(u64, 1), manager.decoding_hist.buckets[0]);
    try std.testing.expectEqual(@as(u64, 1), manager.decoding_hist.buckets[4]);
    try std.testing.expectEqual(@as(u64, 1), manager.decoding_hist.buckets[telemetry.LATENCY_BUCKETS.len]);

    telemetry.global_instantiation_time_ns.store(0, .monotonic);
    manager.recordInstantiationTime(25_000);
    try std.testing.expectEqual(@as(u64, 1), manager.instantiation_hist.count);
    try std.testing.expectEqual(@as(u64, 25_000), manager.instantiation_hist.sum);
    try std.testing.expectEqual(@as(usize, 25_000), telemetry.global_instantiation_time_ns.load(.monotonic));

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    try manager.exportToOtlp(&aw.writer);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "zygos.instantiation_time_ns") != null);

    manager.recordHeapAlloc(4096);
    manager.recordLinearMem(65536);

    var prom_aw = std.Io.Writer.Allocating.init(allocator);
    defer prom_aw.deinit();
    try manager.exportPrometheusMetrics(&prom_aw.writer);
    const prom = prom_aw.written();

    try std.testing.expect(std.mem.indexOf(u8, prom, "# TYPE zygos_telemetry_decoding_duration_ns histogram") != null);
    try std.testing.expect(std.mem.indexOf(u8, prom, "zygos_telemetry_decoding_duration_ns_bucket{le=\"10000\"} 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, prom, "zygos_telemetry_decoding_duration_ns_bucket{le=\"1000000\"} 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, prom, "zygos_telemetry_decoding_duration_ns_bucket{le=\"+Inf\"} 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, prom, "zygos_telemetry_decoding_duration_ns_sum 150805000") != null);
    try std.testing.expect(std.mem.indexOf(u8, prom, "zygos_telemetry_heap_peak_bytes 4096") != null);
    try std.testing.expect(std.mem.indexOf(u8, prom, "zygos_telemetry_linear_memory_bytes 65536") != null);

    const http_resp = try manager.formatHttpMetricsResponse(allocator);
    defer allocator.free(http_resp);
    try std.testing.expect(std.mem.startsWith(u8, http_resp, "HTTP/1.1 200 OK\r\nContent-Type: text/plain; version=0.0.4; charset=utf-8\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, http_resp, "\r\n\r\n# HELP ") != null);
}
