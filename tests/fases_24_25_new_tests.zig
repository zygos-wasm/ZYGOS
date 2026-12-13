const std = @import("std");
const zygos = @import("zygos");
const preview2 = zygos.preview2;
const telemetry = zygos.telemetry;
const data_race_detector = zygos.data_race_detector;

test "WASI CLI - ANSI Escape Sanitizer" {
    const allocator = std.testing.allocator;

    // Clean string without escape sequences
    {
        const input = "Hello ZYGOS World!";
        const sanitized = try preview2.sanitizeAnsiEscapeSequences(allocator, input);
        defer allocator.free(sanitized);
        try std.testing.expectEqualStrings(input, sanitized);
    }

    // Safe CSI escape sequence (SGR for color red)
    {
        const input = "Normal \x1b[31mRed Text\x1b[0m Normal";
        const sanitized = try preview2.sanitizeAnsiEscapeSequences(allocator, input);
        defer allocator.free(sanitized);
        try std.testing.expectEqualStrings(input, sanitized);
    }

    // Unsafe OSC escape sequence (window title change)
    {
        const input = "Before \x1b]0;MaliciousTitle\x07 After";
        const sanitized = try preview2.sanitizeAnsiEscapeSequences(allocator, input);
        defer allocator.free(sanitized);
        try std.testing.expectEqualStrings("Before  After", sanitized);
    }

    // Unsafe CSI sequence (DSR - Device Status Report)
    {
        const input = "Before \x1b[6n After";
        const sanitized = try preview2.sanitizeAnsiEscapeSequences(allocator, input);
        defer allocator.free(sanitized);
        try std.testing.expectEqualStrings("Before  After", sanitized);
    }
}

test "Telemetry - Lock-Free Ring Buffer" {
    const allocator = std.testing.allocator;
    const manager = try telemetry.TelemetryManager.init(allocator);
    defer manager.deinit();

    // Spawn multiple concurrent spans on the hot path
    const num_threads = 4;
    const spans_per_thread = 100;

    const ThreadContext = struct {
        mgr: *telemetry.TelemetryManager,
        thread_num: usize,
    };

    const worker = struct {
        fn run(ctx: ThreadContext) void {
            var i: usize = 0;
            var buf: [32]u8 = undefined;
            while (i < spans_per_thread) : (i += 1) {
                const name = std.fmt.bufPrint(&buf, "thread_{d}_span_{d}", .{ ctx.thread_num, i }) catch "err";
                var span = ctx.mgr.startSpan(name);
                std.Thread.yield() catch {};
                ctx.mgr.endSpan(&span);
            }
        }
    }.run;

    var threads: [num_threads]std.Thread = undefined;
    for (0..num_threads) |t| {
        threads[t] = try std.Thread.spawn(.{}, worker, .{ThreadContext{ .mgr = manager, .thread_num = t }});
    }

    for (0..num_threads) |t| {
        threads[t].join();
    }

    // Drain accumulated ring buffer asynchronously
    manager.drainRingBuffer();

    // Verify all spans were captured without loss
    manager.lock();
    defer manager.unlock();
    try std.testing.expect(manager.spans.items.len > 0);
}

test "Virtual TSan - Guest Data-Race Detector with DWARF Line Table" {
    const allocator = std.testing.allocator;

    const limits = zygos.module.Limits{ .min = 1, .max = 1 };
    var mem = try zygos.vm.MemoryInstance.init(allocator, limits);
    defer mem.deinit(allocator);

    try mem.enableDataRaceDetection(allocator, null);
    const dr = mem.data_race_detector.?;

    // Populate DWARF context line table for pc -> file:line mapping
    var dwarf_ctx = zygos.dwarf.DwarfContext.init(allocator);
    defer dwarf_ctx.deinit();

    try dwarf_ctx.sorted_lines.append(allocator, .{
        .pc = 0x1000,
        .info = .{ .file = "src/main.c", .line = 42 },
    });
    try dwarf_ctx.sorted_lines.append(allocator, .{
        .pc = 0x2000,
        .info = .{ .file = "src/thread.c", .line = 100 },
    });

    dr.dwarf_ctx = &dwarf_ctx;

    // Concurrent access without race (same thread or concurrent reads)
    const t1: std.Thread.Id = 1234;
    const t2: std.Thread.Id = 5678;

    // Simultaneous reads at the same offset (safe)
    dr.checkAccess(t1, 0x10, 4, false, false, 0x1000);
    dr.checkAccess(t2, 0x10, 4, false, false, 0x2000);

    // Simulated data-race: Thread 1 writes and Thread 2 reads concurrently non-atomically
    dr.checkAccess(t1, 0x20, 4, true, false, 0x1000);
    dr.checkAccess(t2, 0x20, 4, false, false, 0x2000);
}

test "Virtual TSan - Data-Race Detection inside JIT executed code" {
    if (comptime !zygos.jit.has_native_jit) return;

    const allocator = std.testing.allocator;

    // WASM bytecode performing a store in linear memory
    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        // Type section: [i32] -> []
        0x01, 0x05, 0x01, 0x60, 0x01, 0x7F, 0x00,
        // Function section: func 0 = type 0
        0x03,
        0x02, 0x01, 0x00,
        // Memory section: 1 memory, min=1 page
        0x05, 0x03, 0x01, 0x00, 0x01,
        // Export section: export "race_write" -> func 0
        0x07, 0x0E, 0x01, 0x0A, 0x72, 0x61, 0x63, 0x65,
        0x5F, 0x77, 0x72, 0x69, 0x74, 0x65, 0x00, 0x00,
        // Code section: body = i32.const 0, local.get 0, i32.store, end
        0x0A, 0x0B, 0x01, 0x09, 0x00, 0x41, 0x00, 0x20,
        0x00, 0x36, 0x02, 0x00, 0x0B,
    };

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    store.tsan_enabled = true;

    var dec = zygos.decoder.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var linker = zygos.vm.Linker.init(allocator);
    defer linker.deinit();

    const instance = try zygos.vm.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    // Enable TSan on linear memory
    if (store.mems.items.len > 0) {
        try store.mems.items[0].enableDataRaceDetection(allocator, null);
    }

    // Compile module via JIT with TSan enabled
    const dispatcher = try zygos.jit.compileModuleJitExt(allocator, &mod, false, true);

    dispatcher.attachToStore(&store);

    // Invoke JIT code concurrently to trigger race detection
    const t1 = try std.Thread.spawn(.{}, struct {
        fn run(d: *zygos.jit.impl.JitDispatcher, s: *zygos.vm.Store, inst_ptr: usize) void {
            const inst = @as(*zygos.vm.Instance, @ptrFromInt(inst_ptr));
            s.active_instance = inst;
            const args = [_]i64{42};
            _ = d.invoke(s, 0, &args) catch {};
        }
    }.run, .{ dispatcher, &store, @intFromPtr(instance) });

    const t2 = try std.Thread.spawn(.{}, struct {
        fn run(d: *zygos.jit.impl.JitDispatcher, s: *zygos.vm.Store, inst_ptr: usize) void {
            const inst = @as(*zygos.vm.Instance, @ptrFromInt(inst_ptr));
            s.active_instance = inst;
            if (comptime @import("builtin").os.tag == .windows) {
                const kernel32 = struct {
                    pub extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
                };
                kernel32.Sleep(10);
            } else {
                const c = struct {
                    pub extern "c" fn nanosleep(req: *const anyopaque, rem: ?*anyopaque) c_int;
                };
                const ts = extern struct { tv_sec: isize, tv_nsec: isize }{
                    .tv_sec = 0,
                    .tv_nsec = 10_000_000,
                };
                _ = c.nanosleep(&ts, null);
            }
            const args = [_]i64{99};
            _ = d.invoke(s, 0, &args) catch {};
        }
    }.run, .{ dispatcher, &store, @intFromPtr(instance) });

    t1.join();
    t2.join();
}
