const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const gdb = zygos.gdb;
const harness = @import("gdb_test_harness.zig");
const closeSocket = harness.closeSocket;
const recvByte = harness.recvByte;
const recvByteWithState = harness.recvByteWithState;
const recvGdbPacketWithState = harness.recvGdbPacketWithState;
const pollGdbPacketUntilWorkerDone = harness.pollGdbPacketUntilWorkerDone;
const sendGdbPacket = harness.sendGdbPacket;
const recvGdbPacket = harness.recvGdbPacket;
const setRecvTimeout = harness.setRecvTimeout;
const parseRegSlot = harness.parseRegSlot;
const parseRegBytes = harness.parseRegBytes;
const connectLoopbackGdbClient = harness.connectLoopbackGdbClient;

test "Native software breakpoint on JIT code stops in the JIT, resumes and removes cleanly (189)" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding or comptime builtin.single_threaded) return;
    if (!zygos.jit.has_native_jit) return;
    const allocator = std.testing.allocator;

    // func 0(a: i32, b: i32) -> i32: a * 7 + b
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x0C, 0x01,
        0x0A, 0x00, 0x20, 0x00, 0x41, 0x07, 0x6C, 0x20,
        0x01, 0x6A, 0x0B,
    };
    var dec = zygos.decoder.Decoder.init(&wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 64);
    jit_mem.protectAndFlush() catch |err| {
        if (err == error.PermissionDenied or err == error.AccessDenied) {
            jit_mem.deinit();
            return;
        }
        return err;
    };
    if (jit_mem.interpreter_fallback) {
        jit_mem.deinit();
        return;
    }

    var disp = zygos.jit.JitDispatcher.init(allocator, jit_mem);
    defer disp.deinit();
    disp.module = &mod;
    disp.interp_baseline_threshold = 4;
    disp.hotness_profiler.thresholds.baseline = 5;
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    // Compile func 0 to the baseline tier before any breakpoint exists.
    for (0..6) |_| {
        try std.testing.expectEqual(@as(i64, 37), try disp.invoke(&store, 0, &.{ 5, 2 }));
    }
    disp.waitUntilNoActiveCompilations();
    try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);
    try std.testing.expectEqual(zygos.jit.impl.JitTier.baseline, disp.compiled_funcs.items[0].tier);
    // Pin the tier: no promotion may swap the code under the breakpoint.
    disp.hotness_profiler.thresholds.optimizing = std.math.maxInt(u32);
    disp.hotness_profiler.thresholds.tier3 = std.math.maxInt(u32);

    const native_addr = disp.jit_code_ptrs[0].load(.acquire);
    try std.testing.expect(native_addr != 0);
    const code_ptr: [*]const u8 = @ptrFromInt(native_addr);
    const orig_byte = code_ptr[0];

    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    const client_fd = try connectLoopbackGdbClient(gdb_server.port);
    defer closeSocket(client_fd);
    var pkt_buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try recvGdbPacketWithState(client_fd, &pkt_buf, false, gdb_server, 30_000));
    setRecvTimeout(client_fd, 10000);

    zygos.traps.initTraps();

    const InvokeWorker = struct {
        disp: *zygos.jit.JitDispatcher,
        store: *zygos.vm.Store,
        result: i64 = 0,
        failed: bool = false,
        completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            zygos.vm.setActiveStore(self.store);
            defer zygos.vm.setActiveStore(null);
            if (self.disp.invoke(self.store, 0, &.{ 5, 2 })) |res| {
                self.result = res;
            } else |_| {
                self.failed = true;
            }
            self.completed.store(true, .release);
        }
    };

    // Z0 on the native entry address takes the native route, not the wasm map.
    var cmd_buf: [64]u8 = undefined;
    const z0_cmd = try std.fmt.bufPrint(&cmd_buf, "Z0,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z0_cmd);
    try std.testing.expectEqualStrings("OK", try recvGdbPacketWithState(client_fd, &pkt_buf, true, gdb_server, 30_000));

    // First hit: wait for the stop packet or for the invocation to finish.
    // On a tree without the native route the worker completes with no stop.
    var worker1 = InvokeWorker{ .disp = &disp, .store = &store };
    const t1 = try std.Thread.spawn(.{}, InvokeWorker.run, .{&worker1});
    var joined1 = false;
    var stop1: ?[]const u8 = null;
    defer if (!joined1) {
        // A failed assertion while the worker is parked at the stop
        // must resume it before joining, or the join waits forever on
        // the parked thread.
        if (stop1 != null) {
            sendGdbPacket(client_fd, "c") catch {};
            _ = recvByteWithState(client_fd, gdb_server, 5_000) catch {};
        }
        t1.join();
    };
    stop1 = try pollGdbPacketUntilWorkerDone(client_fd, &pkt_buf, gdb_server, &worker1.completed, 30_000);
    // True on both trees at this point: the function is compiled, baseline.
    try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);
    try std.testing.expectEqual(zygos.jit.impl.JitTier.baseline, disp.compiled_funcs.items[0].tier);
    // The negative of the interpreter escape: it stopped as JIT code.
    try std.testing.expect(stop1 != null);
    try std.testing.expect(std.mem.startsWith(u8, stop1.?, "T05"));
    // The native address never entered the wasm breakpoint map.
    try std.testing.expect(!gdb_server.breakpoints.contains(native_addr));
    // While parked at the breakpoint its original byte is already restored.
    try std.testing.expectEqual(orig_byte, code_ptr[0]);
    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByteWithState(client_fd, gdb_server, 30_000));
    t1.join();
    joined1 = true;
    try std.testing.expect(worker1.completed.load(.acquire));
    try std.testing.expect(!worker1.failed);
    try std.testing.expectEqual(@as(i64, 37), worker1.result);
    // The resume stepped over the restored instruction and re-armed the patch.
    try std.testing.expectEqual(@as(u8, 0xCC), code_ptr[0]);

    // Second hit: the breakpoint survived the first resume.
    var worker2 = InvokeWorker{ .disp = &disp, .store = &store };
    const t2 = try std.Thread.spawn(.{}, InvokeWorker.run, .{&worker2});
    var joined2 = false;
    var stop2: ?[]const u8 = null;
    defer if (!joined2) {
        // Same resume-before-join cleanup as the first hit.
        if (stop2 != null) {
            sendGdbPacket(client_fd, "c") catch {};
            _ = recvByteWithState(client_fd, gdb_server, 5_000) catch {};
        }
        t2.join();
    };
    stop2 = try recvGdbPacketWithState(client_fd, &pkt_buf, false, gdb_server, 30_000);
    try std.testing.expect(std.mem.startsWith(u8, stop2.?, "T05"));
    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByteWithState(client_fd, gdb_server, 30_000));
    t2.join();
    joined2 = true;
    try std.testing.expect(worker2.completed.load(.acquire));
    try std.testing.expect(!worker2.failed);
    try std.testing.expectEqual(@as(i64, 37), worker2.result);

    // z0 restores the original byte; a later invocation runs without a stop.
    const z0_rm = try std.fmt.bufPrint(&cmd_buf, "z0,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z0_rm);
    try std.testing.expectEqualStrings("OK", try recvGdbPacketWithState(client_fd, &pkt_buf, true, gdb_server, 30_000));
    try std.testing.expectEqual(orig_byte, code_ptr[0]);

    var worker3 = InvokeWorker{ .disp = &disp, .store = &store };
    const t3 = try std.Thread.spawn(.{}, InvokeWorker.run, .{&worker3});
    var joined3 = false;
    defer if (!joined3) t3.join();
    const w3_start_ns = zygos.telemetry.getNsTimestamp();
    while (!worker3.completed.load(.acquire) and (zygos.telemetry.getNsTimestamp() -| w3_start_ns) < 30_000_000_000) {
        std.Thread.yield() catch {};
    }
    try std.testing.expect(worker3.completed.load(.acquire));
    t3.join();
    joined3 = true;
    try std.testing.expect(!worker3.failed);
    try std.testing.expectEqual(@as(i64, 37), worker3.result);
    setRecvTimeout(client_fd, 300);
    try std.testing.expectError(error.RecvFailed, recvByte(client_fd));
    setRecvTimeout(client_fd, 10000);

    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacketWithState(client_fd, &pkt_buf, true, gdb_server, 30_000));
}

test "Native breakpoint retires when slab code is discarded and the address is reused (189)" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding or comptime builtin.single_threaded) return;
    if (!zygos.jit.has_native_jit) return;
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 64);
    jit_mem.protectAndFlush() catch |err| {
        if (err == error.PermissionDenied or err == error.AccessDenied) {
            jit_mem.deinit();
            return;
        }
        return err;
    };
    if (jit_mem.interpreter_fallback) {
        jit_mem.deinit();
        return;
    }
    var disp = zygos.jit.JitDispatcher.init(allocator, jit_mem);
    defer disp.deinit();

    const code_a = [_]u8{ 0x55, 0x90, 0x90, 0xC3 };
    const addr_a = try disp.slab_alloc.allocateCode(&code_a);
    const addr_a_int = @intFromPtr(addr_a);
    try gdb_server.installNativeBreakpoint(addr_a_int);
    try std.testing.expectEqual(@as(u8, 0xCC), addr_a[0]);

    // Discarding the slab's contents retires the patch without any write.
    const reclaimed = disp.slab_alloc.sweepDeadCodeBytes(&.{});
    try std.testing.expectEqual(@as(usize, code_a.len), reclaimed);
    try std.testing.expect(!gdb_server.sw_patches.contains(addr_a_int));

    // New code reuses the same address; its first byte differs from the
    // byte the retired patch had saved.
    const code_b = [_]u8{ 0x53, 0x90, 0x90, 0xC3 };
    const addr_b = try disp.slab_alloc.allocateCode(&code_b);
    try std.testing.expectEqual(addr_a_int, @intFromPtr(addr_b));
    try std.testing.expectEqual(@as(u8, 0x53), addr_b[0]);

    // Neither removal nor teardown may write the saved byte over code B.
    try gdb_server.removeNativeBreakpoint(addr_a_int);
    gdb_server.deinit();
    store.gdb_state = null;
    try std.testing.expectEqual(@as(u8, 0x53), addr_b[0]);
}

test "Native breakpoint retires when its code region is unregistered (189)" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding or comptime builtin.single_threaded) return;
    if (!zygos.jit.has_native_jit) return;
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);

    var mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
    const code_a = [_]u8{ 0x55, 0x90, 0x90, 0xC3 };
    _ = try mem.writeCode(&code_a);
    try mem.protectAndFlush();
    const base = @intFromPtr(mem.ptr);
    try gdb_server.installNativeBreakpoint(base);
    try std.testing.expectEqual(@as(u8, 0xCC), mem.ptr[0]);

    // The same unregistration JitMemory.deinit performs retires the patch.
    zygos.vm.traps.unregisterJitCodeRegion(@intFromPtr(mem.ptr));
    try std.testing.expect(!gdb_server.sw_patches.contains(base));

    // Simulate new code reusing the address, then tear the server down.
    try mem.makeWritable();
    mem.ptr[0] = 0x53;
    gdb_server.deinit();
    store.gdb_state = null;
    try std.testing.expectEqual(@as(u8, 0x53), mem.ptr[0]);
    mem.deinit();
}

test "Native stop publishes the stopped thread's real register context (189)" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding or comptime builtin.single_threaded) return;
    if (!zygos.jit.has_native_jit) return;
    const allocator = std.testing.allocator;

    // func 0(a: i32, b: i32) -> i32: a * 7 + b
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x0C, 0x01,
        0x0A, 0x00, 0x20, 0x00, 0x41, 0x07, 0x6C, 0x20,
        0x01, 0x6A, 0x0B,
    };
    var dec = zygos.decoder.Decoder.init(&wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 64);
    jit_mem.protectAndFlush() catch |err| {
        if (err == error.PermissionDenied or err == error.AccessDenied) {
            jit_mem.deinit();
            return;
        }
        return err;
    };
    if (jit_mem.interpreter_fallback) {
        jit_mem.deinit();
        return;
    }

    var disp = zygos.jit.JitDispatcher.init(allocator, jit_mem);
    defer disp.deinit();
    disp.module = &mod;
    disp.interp_baseline_threshold = 4;
    disp.hotness_profiler.thresholds.baseline = 5;
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    for (0..6) |_| {
        try std.testing.expectEqual(@as(i64, 37), try disp.invoke(&store, 0, &.{ 5, 2 }));
    }
    disp.waitUntilNoActiveCompilations();
    try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);
    disp.hotness_profiler.thresholds.optimizing = std.math.maxInt(u32);
    disp.hotness_profiler.thresholds.tier3 = std.math.maxInt(u32);

    const native_addr = disp.jit_code_ptrs[0].load(.acquire);
    try std.testing.expect(native_addr != 0);

    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    const client_fd = try connectLoopbackGdbClient(gdb_server.port);
    defer closeSocket(client_fd);
    var pkt_buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try recvGdbPacketWithState(client_fd, &pkt_buf, false, gdb_server, 30_000));
    setRecvTimeout(client_fd, 10000);

    zygos.traps.initTraps();

    const SnapshotWorker = struct {
        disp: *zygos.jit.JitDispatcher,
        store: *zygos.vm.Store,
        result: i64 = 0,
        failed: bool = false,
        completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        stack_anchor: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

        fn run(self: *@This()) void {
            zygos.vm.setActiveStore(self.store);
            defer zygos.vm.setActiveStore(null);
            var marker: u8 = 0;
            self.stack_anchor.store(@intFromPtr(&marker), .release);
            if (self.disp.invoke(self.store, 0, &.{ 5, 2 })) |res| {
                self.result = res;
            } else |_| {
                self.failed = true;
            }
            self.completed.store(true, .release);
        }
    };

    var cmd_buf: [64]u8 = undefined;
    const z0_cmd = try std.fmt.bufPrint(&cmd_buf, "Z0,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z0_cmd);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));

    var worker = SnapshotWorker{ .disp = &disp, .store = &store };
    const t1 = try std.Thread.spawn(.{}, SnapshotWorker.run, .{&worker});
    var joined = false;
    var stop_pkt: ?[]const u8 = null;
    defer if (!joined) {
        // A failed assertion while the worker is parked at the stop
        // must resume it before joining, or the join waits forever on
        // the parked thread.
        if (stop_pkt != null) {
            sendGdbPacket(client_fd, "c") catch {};
            _ = recvByte(client_fd) catch {};
        }
        t1.join();
    };
    setRecvTimeout(client_fd, 200);
    var poll_slices: usize = 0;
    while (poll_slices < 50) : (poll_slices += 1) {
        if (recvGdbPacket(client_fd, &pkt_buf, false)) |pkt| {
            stop_pkt = pkt;
            break;
        } else |_| {}
        if (worker.completed.load(.acquire)) break;
    }
    setRecvTimeout(client_fd, 10000);
    try std.testing.expect(stop_pkt != null);
    try std.testing.expect(std.mem.startsWith(u8, stop_pkt.?, "T05"));

    // The producer published the stopped thread's real context: both PC
    // slots hold the breakpoint address, and the stack pointer is a
    // live stack address just below the worker's own frame anchor. On
    // the base tree the snapshot stays null at a native stop and `g`
    // falls back to the synthetic file (zero stack slot).
    const snap = gdb_server.jit_reg_snapshot orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 20), snap.len);
    try std.testing.expectEqual(native_addr, snap[0]);
    try std.testing.expectEqual(native_addr, snap[16]);
    const sp = snap[1];
    const anchor = worker.stack_anchor.load(.acquire);
    try std.testing.expect(anchor != 0);
    try std.testing.expect(sp != 0);
    try std.testing.expect(sp < anchor);
    try std.testing.expect(anchor - sp < (1 << 20));
    try std.testing.expect(sp % 8 == 0);
    // x86_64 EFLAGS bit 1 is architecturally always set: a context a
    // producer invented or zeroed cannot satisfy this together with
    // the stack checks above.
    try std.testing.expect(snap[18] & 2 != 0);
    // The word at the top of the stopped stack is the return address
    // the compiled entry was called with: never zero.
    const ret_word: *const u64 = @ptrFromInt(@as(usize, @intCast(sp)));
    try std.testing.expect(ret_word.* != 0);

    // The same values come back over the wire in `g`.
    try sendGdbPacket(client_fd, "g");
    const g_resp = try recvGdbPacket(client_fd, &pkt_buf, true);
    if (comptime builtin.cpu.arch == .x86_64) {
        // Canonical layout: the program counter rides in the rip
        // field, the stack pointer in rsp, and the flags in the
        // 4-byte eflags field (the low half of the internal slot).
        try std.testing.expectEqual(@as(usize, 1120), g_resp.len);
        try std.testing.expectEqual(native_addr, try parseRegBytes(g_resp, 128, 8));
        try std.testing.expectEqual(sp, try parseRegBytes(g_resp, 56, 8));
        try std.testing.expectEqual(@as(u64, @as(u32, @truncate(snap[18]))), try parseRegBytes(g_resp, 136, 4));
    } else {
        try std.testing.expectEqual(@as(usize, 20 * 16), g_resp.len);
        try std.testing.expectEqual(native_addr, parseRegSlot(g_resp, 0));
        try std.testing.expectEqual(native_addr, parseRegSlot(g_resp, 16));
        try std.testing.expectEqual(sp, parseRegSlot(g_resp, 1));
        try std.testing.expectEqual(snap[18], parseRegSlot(g_resp, 18));
    }

    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
    t1.join();
    joined = true;
    try std.testing.expect(worker.completed.load(.acquire));
    try std.testing.expect(!worker.failed);
    try std.testing.expectEqual(@as(i64, 37), worker.result);

    // The resume cleared the publication: no stale context is served
    // once the stop is over.
    try std.testing.expect(gdb_server.jit_reg_snapshot == null);

    const z0_rm = try std.fmt.bufPrint(&cmd_buf, "z0,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z0_rm);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));

    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
}

test "Native m/M route serves JIT code memory and guards the write side (189)" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding or comptime builtin.single_threaded) return;
    if (!zygos.jit.has_native_jit) return;
    const allocator = std.testing.allocator;

    // func 0(a: i32, b: i32) -> i32: a * 7 + b
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x0C, 0x01,
        0x0A, 0x00, 0x20, 0x00, 0x41, 0x07, 0x6C, 0x20,
        0x01, 0x6A, 0x0B,
    };
    var dec = zygos.decoder.Decoder.init(&wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 64);
    jit_mem.protectAndFlush() catch |err| {
        if (err == error.PermissionDenied or err == error.AccessDenied) {
            jit_mem.deinit();
            return;
        }
        return err;
    };
    if (jit_mem.interpreter_fallback) {
        jit_mem.deinit();
        return;
    }

    var disp = zygos.jit.JitDispatcher.init(allocator, jit_mem);
    defer disp.deinit();
    disp.module = &mod;
    disp.interp_baseline_threshold = 4;
    disp.hotness_profiler.thresholds.baseline = 5;
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    for (0..6) |_| {
        try std.testing.expectEqual(@as(i64, 37), try disp.invoke(&store, 0, &.{ 5, 2 }));
    }
    disp.waitUntilNoActiveCompilations();
    try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);
    disp.hotness_profiler.thresholds.optimizing = std.math.maxInt(u32);
    disp.hotness_profiler.thresholds.tier3 = std.math.maxInt(u32);

    const native_addr = disp.jit_code_ptrs[0].load(.acquire);
    try std.testing.expect(native_addr != 0);
    try std.testing.expect(zygos.traps.isPcInCodeRegions(native_addr + 16));
    const code_ptr: [*]const u8 = @ptrFromInt(native_addr);
    const orig_byte = code_ptr[0];
    const orig_byte16 = code_ptr[16];

    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    const client_fd = try connectLoopbackGdbClient(gdb_server.port);
    defer closeSocket(client_fd);
    var pkt_buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try recvGdbPacketWithState(client_fd, &pkt_buf, false, gdb_server, 30_000));
    setRecvTimeout(client_fd, 10000);

    zygos.traps.initTraps();

    var cmd_buf: [96]u8 = undefined;
    const z0_cmd = try std.fmt.bufPrint(&cmd_buf, "Z0,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z0_cmd);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    const z0_cmd16 = try std.fmt.bufPrint(&cmd_buf, "Z0,{x},1", .{native_addr + 16});
    try sendGdbPacket(client_fd, z0_cmd16);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expectEqual(@as(u8, 0xCC), code_ptr[0]);
    try std.testing.expectEqual(@as(u8, 0xCC), code_ptr[16]);

    // The bytes the route must serve: the real code with the original
    // byte in place of each planted trap byte. This expectation holds
    // in both the armed and the stopped state (the declared read
    // semantics); on the base tree the request is refused with E01
    // because the interpreter route cannot serve a native address.
    var expected: [20]u8 = undefined;
    @memcpy(expected[0..20], code_ptr[0..20]);
    expected[0] = orig_byte;
    expected[16] = orig_byte16;
    var exp_hex: [40]u8 = undefined;
    for (expected, 0..) |b, i| {
        _ = try std.fmt.bufPrint(exp_hex[i * 2 ..], "{x:0>2}", .{b});
    }

    const m_cmd = try std.fmt.bufPrint(&cmd_buf, "m{x},14", .{native_addr});
    try sendGdbPacket(client_fd, m_cmd);
    try std.testing.expectEqualStrings(&exp_hex, try recvGdbPacket(client_fd, &pkt_buf, true));

    // A native write with no stop in effect is refused by both routes.
    const m_big = try std.fmt.bufPrint(&cmd_buf, "M{x},1:cc", .{native_addr});
    try sendGdbPacket(client_fd, m_big);
    try std.testing.expectEqualStrings("E01", try recvGdbPacket(client_fd, &pkt_buf, true));

    // An address in neither the JIT regions nor the guest memory is
    // refused on the read side too.
    try sendGdbPacket(client_fd, "m1000,4");
    try std.testing.expectEqualStrings("E01", try recvGdbPacket(client_fd, &pkt_buf, true));

    const InvokeWorker = struct {
        disp: *zygos.jit.JitDispatcher,
        store: *zygos.vm.Store,
        result: i64 = 0,
        failed: bool = false,
        completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            zygos.vm.setActiveStore(self.store);
            defer zygos.vm.setActiveStore(null);
            if (self.disp.invoke(self.store, 0, &.{ 5, 2 })) |res| {
                self.result = res;
            } else |_| {
                self.failed = true;
            }
            self.completed.store(true, .release);
        }
    };

    var worker = InvokeWorker{ .disp = &disp, .store = &store };
    const t1 = try std.Thread.spawn(.{}, InvokeWorker.run, .{&worker});
    var joined = false;
    var stop_pkt: ?[]const u8 = null;
    defer if (!joined) {
        // A failed assertion while the worker is parked at the stop
        // must resume it before joining, or the join waits forever on
        // the parked thread.
        if (stop_pkt != null) {
            sendGdbPacket(client_fd, "c") catch {};
            _ = recvByte(client_fd) catch {};
        }
        t1.join();
    };
    setRecvTimeout(client_fd, 200);
    var poll_slices: usize = 0;
    while (poll_slices < 50) : (poll_slices += 1) {
        if (recvGdbPacket(client_fd, &pkt_buf, false)) |pkt| {
            stop_pkt = pkt;
            break;
        } else |_| {}
        if (worker.completed.load(.acquire)) break;
    }
    setRecvTimeout(client_fd, 10000);
    try std.testing.expect(stop_pkt != null);
    try std.testing.expect(std.mem.startsWith(u8, stop_pkt.?, "T05"));

    // Stopped at the entry patch: its byte is already restored in
    // memory, and the read route serves exactly the same bytes as in
    // the armed state. (The command is rebuilt here: cmd_buf has been
    // reused since the armed read, so the earlier slice is stale.)
    const m_cmd2 = try std.fmt.bufPrint(&cmd_buf, "m{x},14", .{native_addr});
    try sendGdbPacket(client_fd, m_cmd2);
    try std.testing.expectEqualStrings(&exp_hex, try recvGdbPacket(client_fd, &pkt_buf, true));

    // An idempotent write at an unpatched offset inside the region
    // goes through and reads back unchanged.
    const m_w8 = try std.fmt.bufPrint(&cmd_buf, "M{x},1:{x:0>2}", .{ native_addr + 8, expected[8] });
    try sendGdbPacket(client_fd, m_w8);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    const m_r8 = try std.fmt.bufPrint(&cmd_buf, "m{x},1", .{native_addr + 8});
    try sendGdbPacket(client_fd, m_r8);
    var exp8: [2]u8 = undefined;
    _ = try std.fmt.bufPrint(&exp8, "{x:0>2}", .{expected[8]});
    try std.testing.expectEqualStrings(&exp8, try recvGdbPacket(client_fd, &pkt_buf, true));

    // A write at the stopped patch address lands in memory and in the
    // patch's saved original bytes together; restoring the byte by the
    // same route leaves both in the original state.
    const m_w90 = try std.fmt.bufPrint(&cmd_buf, "M{x},1:90", .{native_addr});
    try sendGdbPacket(client_fd, m_w90);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expectEqual(@as(u8, 0x90), code_ptr[0]);
    try std.testing.expectEqual(@as(u8, 0x90), gdb_server.sw_patches.get(native_addr).?.orig_bytes[0]);
    const m_wback = try std.fmt.bufPrint(&cmd_buf, "M{x},1:{x:0>2}", .{ native_addr, orig_byte });
    try sendGdbPacket(client_fd, m_wback);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expectEqual(orig_byte, code_ptr[0]);
    try std.testing.expectEqual(orig_byte, gdb_server.sw_patches.get(native_addr).?.orig_bytes[0]);

    // A write under the still-armed second patch touches only its
    // saved original bytes: the trap byte stays planted in memory.
    const m_w16 = try std.fmt.bufPrint(&cmd_buf, "M{x},1:90", .{native_addr + 16});
    try sendGdbPacket(client_fd, m_w16);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expectEqual(@as(u8, 0xCC), code_ptr[16]);
    try std.testing.expectEqual(@as(u8, 0x90), gdb_server.sw_patches.get(native_addr + 16).?.orig_bytes[0]);
    const m_w16back = try std.fmt.bufPrint(&cmd_buf, "M{x},1:{x:0>2}", .{ native_addr + 16, orig_byte16 });
    try sendGdbPacket(client_fd, m_w16back);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expectEqual(orig_byte16, gdb_server.sw_patches.get(native_addr + 16).?.orig_bytes[0]);

    // A write outside every route is refused even during the stop.
    try sendGdbPacket(client_fd, "M1000,4:00000000");
    try std.testing.expectEqualStrings("E01", try recvGdbPacket(client_fd, &pkt_buf, true));

    // Removing the second patch restores its original byte; the parked
    // invocation then completes with the expected result, and the
    // entry patch is re-armed by the resume's step-over.
    const z0_rm16 = try std.fmt.bufPrint(&cmd_buf, "z0,{x},1", .{native_addr + 16});
    try sendGdbPacket(client_fd, z0_rm16);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expectEqual(orig_byte16, code_ptr[16]);

    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
    t1.join();
    joined = true;
    try std.testing.expect(worker.completed.load(.acquire));
    try std.testing.expect(!worker.failed);
    try std.testing.expectEqual(@as(i64, 37), worker.result);
    try std.testing.expectEqual(@as(u8, 0xCC), code_ptr[0]);

    const z0_rm = try std.fmt.bufPrint(&cmd_buf, "z0,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z0_rm);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expectEqual(orig_byte, code_ptr[0]);

    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
}
