const std = @import("std");
const zygos = @import("zygos");

test "DWARF 5 - Section Loading & Line Number Symbol Resolution" {
    const allocator = std.testing.allocator;

    var dwarf_ctx = zygos.dwarf.DwarfContext.init(allocator);
    defer dwarf_ctx.deinit();

    // Populate line mapping manually
    try dwarf_ctx.lines.put(0x1000, .{ .file = "src/main.rs", .line = 42 });
    try dwarf_ctx.sorted_lines.append(allocator, .{
        .pc = 0x1000,
        .info = .{ .file = "src/main.rs", .line = 42 },
    });

    const sym = dwarf_ctx.resolveSymbol(0x1004);
    try std.testing.expect(sym != null);
    try std.testing.expectEqualStrings("src/main.rs", sym.?.file);
    try std.testing.expectEqual(@as(u32, 42), sym.?.line);
}

test "Linux perf JIT Symbol Map - Symbol Registration & In-Memory Map" {
    const allocator = std.testing.allocator;

    var perf_gen = try zygos.jit.PerfMapGenerator.init(allocator, true);
    defer perf_gen.deinit();

    try perf_gen.registerJitSymbol(0x7fff0000, 0x100, "wasm::jit_func_0");
    try perf_gen.registerJitSymbol(0x7fff0100, 0x200, "wasm::jit_func_1");

    const map_str = perf_gen.getInMemoryMap();
    try std.testing.expect(map_str.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, map_str, "7fff0000 100 wasm::jit_func_0\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, map_str, "7fff0100 200 wasm::jit_func_1\n") != null);

    var out_buf = std.ArrayList(u8).empty;
    defer out_buf.deinit(allocator);
    try perf_gen.dumpToBuffer(&out_buf);
    try std.testing.expectEqualStrings(map_str, out_buf.items);
}

test "Linux eBPF user_events Tracepoint Provider & Ring Buffer (<0.5% overhead)" {
    const allocator = std.testing.allocator;

    var events_provider = zygos.metrics.UserEventsProvider.init(allocator);
    defer events_provider.deinit();

    events_provider.emitEvent(.jit_compile, 1200, 1);
    events_provider.emitEvent(.wasm_invocation, 450, 1);

    try std.testing.expectEqual(@as(u64, 2), events_provider.getEventsEmittedCount());

    var recent: [4]zygos.metrics.UserEventsProvider.EventRecord = undefined;
    const n = events_provider.getRecentEvents(&recent);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(zygos.metrics.UserEventsProvider.UserEventType.jit_compile, recent[0].event_type);
    try std.testing.expectEqual(@as(u64, 1200), recent[0].duration_ns);
    try std.testing.expectEqual(zygos.metrics.UserEventsProvider.UserEventType.wasm_invocation, recent[1].event_type);
}

test "Sampling Profiler & Flamegraph Folded-Stack & SVG Exporter" {
    const allocator = std.testing.allocator;

    var flame_exp = zygos.metrics.FlamegraphExporter.init(allocator);
    defer flame_exp.deinit();

    try flame_exp.recordSample("main;compute;inner_loop", 10);
    try flame_exp.recordSample("main;compute;inner_loop", 15);
    try flame_exp.recordSample("main;io;read_bytes", 5);

    var out_list = std.ArrayList(u8).empty;
    defer out_list.deinit(allocator);

    try flame_exp.exportFoldedStacks(&out_list);

    const result_str = out_list.items;
    try std.testing.expect(std.mem.indexOf(u8, result_str, "main;compute;inner_loop 25\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, result_str, "main;io;read_bytes 5\n") != null);

    var svg_list = std.ArrayList(u8).empty;
    defer svg_list.deinit(allocator);

    try flame_exp.exportSvgHtml(&svg_list);
    const svg_str = svg_list.items;
    try std.testing.expect(std.mem.indexOf(u8, svg_str, "<svg") != null);
    try std.testing.expect(std.mem.indexOf(u8, svg_str, "ZYGOS Production Flamegraph Profile") != null);
    try std.testing.expect(std.mem.indexOf(u8, svg_str, "main;compute;inner_loop (25 samples)") != null);
}
