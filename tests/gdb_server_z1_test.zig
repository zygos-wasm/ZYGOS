const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const gdb = zygos.gdb;
const harness = @import("gdb_test_harness.zig");
const closeSocket = harness.closeSocket;
const sendRawBytes = harness.sendRawBytes;
const recvByte = harness.recvByte;
const recvGdbPacketWithState = harness.recvGdbPacketWithState;
const sendGdbPacket = harness.sendGdbPacket;
const recvGdbPacket = harness.recvGdbPacket;
const setRecvTimeout = harness.setRecvTimeout;
const connectLoopbackGdbClient = harness.connectLoopbackGdbClient;

test "Hardware points planted through the server arm the executing thread and fire (189)" {
    // The production self-sync executes on Windows x86_64 only; on the
    // other platforms arming through this caller is a named ceiling and
    // this test does not run.
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag != .windows or comptime builtin.single_threaded) return;
    if (!zygos.jit.has_native_jit) return;
    const allocator = std.testing.allocator;

    // func 0(v: i32) -> i32: mem[64..68] = v (little endian); return v
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00,
        0x01, 0x07, 0x0B, 0x02, 0x01, 0x66, 0x00, 0x00,
        0x03, 0x6D, 0x65, 0x6D, 0x02, 0x00, 0x0A, 0x0E,
        0x01, 0x0C, 0x00, 0x41, 0xC0, 0x00, 0x20, 0x00,
        0x36, 0x02, 0x00, 0x20, 0x00, 0x0B,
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

    // Compile func 0 before any point exists.
    for (0..6) |_| {
        try std.testing.expectEqual(@as(i64, 0), try disp.invoke(&store, 0, &.{0}));
    }
    disp.waitUntilNoActiveCompilations();
    try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);
    disp.hotness_profiler.thresholds.optimizing = std.math.maxInt(u32);
    disp.hotness_profiler.thresholds.tier3 = std.math.maxInt(u32);

    const native_addr = disp.jit_code_ptrs[0].load(.acquire);
    try std.testing.expect(native_addr != 0);
    // The host address the compiled store writes through: the same
    // pointer the dispatcher loads into the JIT context.
    const mem_base = store.mems.items[inst.mem_addrs[0]].data.ptr;
    const watched_addr: u64 = @intFromPtr(mem_base) + 0x40;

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
        arg: i64,
        result: i64 = 0,
        failed: bool = false,
        completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            zygos.vm.setActiveStore(self.store);
            defer zygos.vm.setActiveStore(null);
            if (self.disp.invoke(self.store, 0, &.{self.arg})) |res| {
                self.result = res;
            } else |_| {
                self.failed = true;
            }
            self.completed.store(true, .release);
        }
    };

    var cmd_buf: [96]u8 = undefined;

    // Phase A: a hardware breakpoint on the compiled entry, planted
    // through the packet path. On the base tree the packet is answered
    // OK but no production caller ever arms the executing thread, so
    // the invocation completes with no stop.
    const z1_cmd = try std.fmt.bufPrint(&cmd_buf, "Z1,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z1_cmd);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));

    var worker1 = InvokeWorker{ .disp = &disp, .store = &store, .arg = 0x0B0B0B0B };
    const t1 = try std.Thread.spawn(.{}, InvokeWorker.run, .{&worker1});
    var joined1 = false;
    var stop1: ?[]const u8 = null;
    defer if (!joined1) {
        if (stop1 != null) {
            sendGdbPacket(client_fd, "c") catch {};
            _ = recvByte(client_fd) catch {};
        }
        t1.join();
    };
    setRecvTimeout(client_fd, 200);
    var poll_slices: usize = 0;
    while (poll_slices < 50) : (poll_slices += 1) {
        if (recvGdbPacket(client_fd, &pkt_buf, false)) |pkt| {
            stop1 = pkt;
            break;
        } else |_| {}
        if (worker1.completed.load(.acquire)) break;
    }
    setRecvTimeout(client_fd, 10000);
    try std.testing.expect(stop1 != null);
    try std.testing.expect(std.mem.startsWith(u8, stop1.?, "T05"));
    try std.testing.expect(std.mem.indexOf(u8, stop1.?, "watch:") == null);
    try std.testing.expect(!worker1.completed.load(.acquire));

    // Removing the point while the thread is parked disarms it: the
    // resume path re-syncs the parked thread before guest code runs
    // again, so the invocation completes with no second stop.
    const z1_rm = try std.fmt.bufPrint(&cmd_buf, "z1,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z1_rm);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
    t1.join();
    joined1 = true;
    try std.testing.expect(worker1.completed.load(.acquire));
    try std.testing.expect(!worker1.failed);
    try std.testing.expectEqual(@as(i64, 0x0B0B0B0B), worker1.result);

    // Phase B: a write watchpoint on the guest word, planted the same
    // way. The data trap fires after the store lands, so the word
    // already holds the written value while the thread is parked.
    const z2_cmd = try std.fmt.bufPrint(&cmd_buf, "Z2,{x},4", .{watched_addr});
    try sendGdbPacket(client_fd, z2_cmd);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));

    var worker2 = InvokeWorker{ .disp = &disp, .store = &store, .arg = 0x11223344 };
    const t2 = try std.Thread.spawn(.{}, InvokeWorker.run, .{&worker2});
    var joined2 = false;
    var stop2: ?[]const u8 = null;
    defer if (!joined2) {
        if (stop2 != null) {
            sendGdbPacket(client_fd, "c") catch {};
            _ = recvByte(client_fd) catch {};
        }
        t2.join();
    };
    setRecvTimeout(client_fd, 200);
    poll_slices = 0;
    while (poll_slices < 50) : (poll_slices += 1) {
        if (recvGdbPacket(client_fd, &pkt_buf, false)) |pkt| {
            stop2 = pkt;
            break;
        } else |_| {}
        if (worker2.completed.load(.acquire)) break;
    }
    setRecvTimeout(client_fd, 10000);
    try std.testing.expect(stop2 != null);
    var watch_prefix: [32]u8 = undefined;
    const watch_prefix_str = try std.fmt.bufPrint(&watch_prefix, "T05watch:{x};", .{watched_addr});
    try std.testing.expect(std.mem.startsWith(u8, stop2.?, watch_prefix_str));
    try std.testing.expectEqual(@as(u32, 0x11223344), std.mem.readInt(u32, mem_base[0x40..0x44], .little));

    const z2_rm = try std.fmt.bufPrint(&cmd_buf, "z2,{x},4", .{watched_addr});
    try sendGdbPacket(client_fd, z2_rm);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
    t2.join();
    joined2 = true;
    try std.testing.expect(worker2.completed.load(.acquire));
    try std.testing.expect(!worker2.failed);
    try std.testing.expectEqual(@as(i64, 0x11223344), worker2.result);

    // Phase C: with both points removed, a fresh invocation runs to
    // completion with no stop at all: the removals disarmed the
    // executing threads, not just the server state.
    var worker3 = InvokeWorker{ .disp = &disp, .store = &store, .arg = 0x55667788 };
    const t3 = try std.Thread.spawn(.{}, InvokeWorker.run, .{&worker3});
    var joined3 = false;
    defer if (!joined3) {
        if (!worker3.completed.load(.acquire)) {
            sendGdbPacket(client_fd, "c") catch {};
            _ = recvByte(client_fd) catch {};
        }
        t3.join();
    };
    var spins: usize = 0;
    while (!worker3.completed.load(.acquire) and spins < 500_000) : (spins += 1) {
        std.Thread.yield() catch {};
    }
    try std.testing.expect(worker3.completed.load(.acquire));
    t3.join();
    joined3 = true;
    try std.testing.expect(!worker3.failed);
    try std.testing.expectEqual(@as(i64, 0x55667788), worker3.result);
    try std.testing.expectEqual(@as(u32, 0x55667788), std.mem.readInt(u32, mem_base[0x40..0x44], .little));
    setRecvTimeout(client_fd, 300);
    try std.testing.expectError(error.RecvFailed, recvByte(client_fd));

    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
}

test "Hardware arming is per thread: a stale executing thread keeps the software watchpoint check (189)" {
    // The per-thread generation only moves on the Windows x86_64
    // self-sync; elsewhere this test does not run.
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag != .windows or comptime builtin.single_threaded) return;
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    const client_fd = try connectLoopbackGdbClient(gdb_server.port);
    defer closeSocket(client_fd);
    var pkt_buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try recvGdbPacketWithState(client_fd, &pkt_buf, false, gdb_server, 30_000));
    setRecvTimeout(client_fd, 10000);

    const Probe = struct {
        gdb_state: *gdb.GdbState,
        gate: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        inside: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        check_inside: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            gdb.hw_arming.enterExecution(self.gdb_state);
            self.inside.store(true, .release);
            while (!self.gate.load(.acquire)) std.Thread.yield() catch {};
            self.check_inside.store(self.gdb_state.needsSoftwareWatchpointCheck(), .release);
            gdb.hw_arming.exitExecution(self.gdb_state);
            self.done.store(true, .release);
        }

        fn waitInside(self: *@This()) void {
            var spins: usize = 0;
            while (!self.inside.load(.acquire) and spins < 500_000) : (spins += 1) {
                std.Thread.yield() catch {};
            }
        }

        fn waitDone(self: *@This()) void {
            var spins: usize = 0;
            while (!self.done.load(.acquire) and spins < 500_000) : (spins += 1) {
                std.Thread.yield() catch {};
            }
        }
    };

    // Thread T enters execution before any point exists and stays in.
    var probe_t = Probe{ .gdb_state = gdb_server };
    const tt = try std.Thread.spawn(.{}, Probe.run, .{&probe_t});
    probe_t.waitInside();
    try std.testing.expect(probe_t.inside.load(.acquire));

    // Plant a write watchpoint through the packet path.
    try sendGdbPacket(client_fd, "Z2,1000,4");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    // Nobody armed yet: the check is on.
    try std.testing.expect(gdb_server.needsSoftwareWatchpointCheck());

    // Thread W enters after the plant and arms itself at the entry.
    var probe_w = Probe{ .gdb_state = gdb_server };
    const tw = try std.Thread.spawn(.{}, Probe.run, .{&probe_w});
    probe_w.waitInside();
    try std.testing.expect(probe_w.inside.load(.acquire));
    // The global flags now read armed; a caller outside any execution
    // (this main thread) keeps the flag semantics the manual sync was
    // built on, so its check is off.
    try std.testing.expect(!gdb_server.needsSoftwareWatchpointCheck());

    // T never re-synced after the plant: inside its execution the
    // software check stays on even though the global flags read armed.
    probe_t.gate.store(true, .release);
    probe_t.waitDone();
    tt.join();
    try std.testing.expect(probe_t.check_inside.load(.acquire));

    // W synced the current state at its entry: its check is off, the
    // bypass is real on the thread whose registers hold the point.
    probe_w.gate.store(true, .release);
    probe_w.waitDone();
    tw.join();
    try std.testing.expect(!probe_w.check_inside.load(.acquire));

    // Removal leaves no point behind: the check is off everywhere.
    try sendGdbPacket(client_fd, "z2,1000,4");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expect(!gdb_server.needsSoftwareWatchpointCheck());

    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
}

test "T11-U10: a stop produced mid-packet is delivered after the in-flight reply" {
    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    const client_fd = try connectLoopbackGdbClient(gdb_server.port);
    defer closeSocket(client_fd);
    var pkt_buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try recvGdbPacket(client_fd, &pkt_buf, false));

    // A large 'M' packet sent in two halves: after the first half the
    // server's parser sits inside the payload, and the packet is owed
    // a reply (the write route has no paused interpreter, so the
    // reply is the E01 refusal).
    var payload_buf: [4100]u8 = undefined;
    const m_prefix = "M40,7d0:";
    @memcpy(payload_buf[0..m_prefix.len], m_prefix);
    @memset(payload_buf[m_prefix.len .. m_prefix.len + 4000], 'a');
    const payload = payload_buf[0 .. m_prefix.len + 4000];
    var checksum: u8 = 0;
    for (payload) |b| checksum +%= b;
    var packet_buf: [4200]u8 = undefined;
    const packet = try std.fmt.bufPrint(&packet_buf, "${s}#{x:0>2}", .{ payload, checksum });
    const split = packet.len / 2;
    try sendRawBytes(client_fd, packet[0..split]);

    // The stop fires while the packet is half read. The executing
    // thread used to write the stop reply straight to the socket, so
    // it landed ahead of the reply the half-read packet was owed --
    // the interleave that made a real client discard the stop when
    // it arrived in place of an expected ack.
    const Stopper = struct {
        srv: *gdb.GdbState,
        fn run(s: *@This()) void {
            s.srv.triggerStop(null, 0x1000, 5) catch {};
        }
    };
    var stopper = Stopper{ .srv = gdb_server };
    const t_stop = try std.Thread.spawn(.{}, Stopper.run, .{&stopper});
    var spins: usize = 0;
    while (!gdb_server.interp_paused.load(.acquire) and spins < 100000) : (spins += 1) std.Thread.yield() catch {};
    try std.testing.expect(gdb_server.interp_paused.load(.acquire));
    // Give a direct socket send from the stop path time to land
    // before the packet completes; on the corrected server nothing
    // is sent from there at all.
    var settle_spins: usize = 0;
    while (settle_spins < 100_000) : (settle_spins += 1) std.Thread.yield() catch {};

    try sendRawBytes(client_fd, packet[split..]);

    // Read the raw byte stream until both replies have arrived, then
    // judge their order: the in-flight packet's reply first, the
    // held stop reply after it.
    var stream: [256]u8 = undefined;
    var stream_len: usize = 0;
    setRecvTimeout(client_fd, 200);
    var slices: usize = 0;
    while (slices < 50) : (slices += 1) {
        if (std.mem.indexOf(u8, stream[0..stream_len], "$E01#") != null and std.mem.indexOf(u8, stream[0..stream_len], "$T05#") != null) break;
        if (recvByte(client_fd)) |b| {
            stream[stream_len] = b;
            stream_len += 1;
        } else |_| {}
    }
    // Drain whatever is left of the two packets so the cleanup below
    // reads a quiet stream.
    var quiet: usize = 0;
    while (quiet < 3) {
        if (recvByte(client_fd)) |_| {
            quiet = 0;
        } else |_| {
            quiet += 1;
        }
    }
    setRecvTimeout(client_fd, 10000);
    const e01_at = std.mem.indexOf(u8, stream[0..stream_len], "$E01#") orelse return error.TestUnexpectedResult;
    const t05_at = std.mem.indexOf(u8, stream[0..stream_len], "$T05#") orelse return error.TestUnexpectedResult;
    try std.testing.expect(e01_at < t05_at);

    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
    t_stop.join();
    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
}

test "T11-U10: Z1 hardware execution point fires where debug registers cannot self-sync" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding or comptime builtin.single_threaded) return;
    // On platforms with the self-sync (Windows x86_64) the registry
    // entry alone is the plant and the U9 session proof covers it;
    // this test covers the platforms where that route is inert.
    if (gdb.hw_arming.self_sync_supported) return;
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

    // Compile func 0 to the baseline tier before any point exists.
    for (0..6) |_| {
        try std.testing.expectEqual(@as(i64, 37), try disp.invoke(&store, 0, &.{ 5, 2 }));
    }
    disp.waitUntilNoActiveCompilations();
    try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);
    try std.testing.expectEqual(zygos.jit.impl.JitTier.baseline, disp.compiled_funcs.items[0].tier);
    // Pin the tier: no promotion may swap the code under the point.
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

    // Z1 on the native entry address: the registry entry alone was
    // accepted, answered OK and never fired on this platform; the
    // plant must also exist in the software patch map, which is what
    // makes the point fire here.
    var cmd_buf: [64]u8 = undefined;
    const z1_cmd = try std.fmt.bufPrint(&cmd_buf, "Z1,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z1_cmd);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expect(gdb_server.sw_patches.contains(native_addr));

    var worker = InvokeWorker{ .disp = &disp, .store = &store };
    const t1 = try std.Thread.spawn(.{}, InvokeWorker.run, .{&worker});
    var joined = false;
    var stop_pkt: ?[]const u8 = null;
    defer if (!joined) {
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

    // Removal during the stop takes the patch back out.
    const z1_rm = try std.fmt.bufPrint(&cmd_buf, "z1,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z1_rm);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expect(!gdb_server.sw_patches.contains(native_addr));

    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
    t1.join();
    joined = true;
    try std.testing.expect(worker.completed.load(.acquire));
    try std.testing.expect(!worker.failed);
    try std.testing.expectEqual(@as(i64, 37), worker.result);

    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
}
