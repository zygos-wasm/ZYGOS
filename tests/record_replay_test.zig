const std = @import("std");
const zygos = @import("zygos");
const Value = zygos.types.Value;

test "Deterministic Record & Replay - Clock Time" {
    const allocator = std.testing.allocator;

    // 1. RECORD PHASE
    var store_rec = zygos.vm.Store.init(allocator);
    defer store_rec.deinit();

    var wasi_ctx_rec = try zygos.wasi.WasiContext.init(allocator);
    defer wasi_ctx_rec.deinit();
    store_rec.wasi_ctx = &wasi_ctx_rec;

    const rr_rec = try zygos.vm.record_replay.RecordReplayManager.init(allocator, .record);
    defer rr_rec.deinit();
    store_rec.record_replay = rr_rec;

    // Setup guest memory
    const mem_inst_rec = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store_rec.mems.append(allocator, mem_inst_rec);
    const mock_module_rec = try allocator.create(zygos.vm.Module);
    defer allocator.destroy(mock_module_rec);
    mock_module_rec.* = zygos.vm.Module{ .allocator = allocator };
    defer mock_module_rec.deinit();

    const mock_instance_rec = try allocator.create(zygos.vm.Instance);
    defer allocator.destroy(mock_instance_rec);
    mock_instance_rec.* = .{
        .store = &store_rec,
        .module = mock_module_rec,
        .allocator = allocator,
        .mem_addrs = try allocator.dupe(u32, &.{0}),
    };
    defer allocator.free(mock_instance_rec.mem_addrs);
    store_rec.active_instance = mock_instance_rec;

    // Call wasi_clock_time_get three times in record mode
    const results = try allocator.alloc(Value, 1);
    defer allocator.free(results);

    // time_ptr = 100
    try zygos.wasi.wasi_clock_time_get(null, allocator, &store_rec, &.{ .{ .i32 = 0 }, .{ .i64 = 0 }, .{ .i32 = 100 } }, results);
    const time1 = std.mem.readInt(u64, mem_inst_rec.data[100..108], .little);

    try zygos.wasi.wasi_clock_time_get(null, allocator, &store_rec, &.{ .{ .i32 = 0 }, .{ .i64 = 0 }, .{ .i32 = 100 } }, results);
    const time2 = std.mem.readInt(u64, mem_inst_rec.data[100..108], .little);

    try std.testing.expect(time2 > time1);

    // Save trace
    const trace_path = "zygos_clock_test.trace";
    try rr_rec.saveToFile(trace_path);
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, trace_path) catch {};

    // 2. REPLAY PHASE
    var store_rep = zygos.vm.Store.init(allocator);
    defer store_rep.deinit();

    var wasi_ctx_rep = try zygos.wasi.WasiContext.init(allocator);
    defer wasi_ctx_rep.deinit();
    store_rep.wasi_ctx = &wasi_ctx_rep;

    const rr_rep = try zygos.vm.record_replay.RecordReplayManager.init(allocator, .replay);
    defer rr_rep.deinit();
    try rr_rep.loadFromFile(trace_path);
    store_rep.record_replay = rr_rep;

    const mem_inst_rep = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store_rep.mems.append(allocator, mem_inst_rep);

    const mock_instance_rep = try allocator.create(zygos.vm.Instance);
    defer allocator.destroy(mock_instance_rep);
    mock_instance_rep.* = .{
        .store = &store_rep,
        .module = mock_module_rec,
        .allocator = allocator,
        .mem_addrs = try allocator.dupe(u32, &.{0}),
    };
    defer allocator.free(mock_instance_rep.mem_addrs);
    store_rep.active_instance = mock_instance_rep;

    // Call wasi_clock_time_get three times in replay mode
    try zygos.wasi.wasi_clock_time_get(null, allocator, &store_rep, &.{ .{ .i32 = 0 }, .{ .i64 = 0 }, .{ .i32 = 100 } }, results);
    const replayed_time1 = std.mem.readInt(u64, mem_inst_rep.data[100..108], .little);

    try zygos.wasi.wasi_clock_time_get(null, allocator, &store_rep, &.{ .{ .i32 = 0 }, .{ .i64 = 0 }, .{ .i32 = 100 } }, results);
    const replayed_time2 = std.mem.readInt(u64, mem_inst_rep.data[100..108], .little);

    // Verify clock value deterministic match
    try std.testing.expectEqual(time1, replayed_time1);
    try std.testing.expectEqual(time2, replayed_time2);
}

test "Deterministic Record & Replay - Random Bytes" {
    const allocator = std.testing.allocator;

    // 1. RECORD PHASE
    var store_rec = zygos.vm.Store.init(allocator);
    defer store_rec.deinit();

    var wasi_ctx_rec = try zygos.wasi.WasiContext.init(allocator);
    defer wasi_ctx_rec.deinit();
    store_rec.wasi_ctx = &wasi_ctx_rec;

    const rr_rec = try zygos.vm.record_replay.RecordReplayManager.init(allocator, .record);
    defer rr_rec.deinit();
    store_rec.record_replay = rr_rec;

    // Setup guest memory
    const mem_inst_rec = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store_rec.mems.append(allocator, mem_inst_rec);
    const mock_module_rec = try allocator.create(zygos.vm.Module);
    defer allocator.destroy(mock_module_rec);
    mock_module_rec.* = zygos.vm.Module{ .allocator = allocator };
    defer mock_module_rec.deinit();

    const mock_instance_rec = try allocator.create(zygos.vm.Instance);
    defer allocator.destroy(mock_instance_rec);
    mock_instance_rec.* = .{
        .store = &store_rec,
        .module = mock_module_rec,
        .allocator = allocator,
        .mem_addrs = try allocator.dupe(u32, &.{0}),
    };
    defer allocator.free(mock_instance_rec.mem_addrs);
    store_rec.active_instance = mock_instance_rec;

    const results = try allocator.alloc(Value, 1);
    defer allocator.free(results);

    // Call wasi_random_get in record mode (16 bytes)
    try zygos.wasi.wasi_random_get(null, allocator, &store_rec, &.{ .{ .i32 = 200 }, .{ .i32 = 16 } }, results);
    var rand_rec: [16]u8 = undefined;
    @memcpy(&rand_rec, mem_inst_rec.data[200..216]);

    // Save trace
    const trace_path = "zygos_random_test.trace";
    try rr_rec.saveToFile(trace_path);
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, trace_path) catch {};

    // 2. REPLAY PHASE
    var store_rep = zygos.vm.Store.init(allocator);
    defer store_rep.deinit();

    var wasi_ctx_rep = try zygos.wasi.WasiContext.init(allocator);
    defer wasi_ctx_rep.deinit();
    store_rep.wasi_ctx = &wasi_ctx_rep;

    const rr_rep = try zygos.vm.record_replay.RecordReplayManager.init(allocator, .replay);
    defer rr_rep.deinit();
    try rr_rep.loadFromFile(trace_path);
    store_rep.record_replay = rr_rep;

    const mem_inst_rep = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store_rep.mems.append(allocator, mem_inst_rep);

    const mock_instance_rep = try allocator.create(zygos.vm.Instance);
    defer allocator.destroy(mock_instance_rep);
    mock_instance_rep.* = .{
        .store = &store_rep,
        .module = mock_module_rec,
        .allocator = allocator,
        .mem_addrs = try allocator.dupe(u32, &.{0}),
    };
    defer allocator.free(mock_instance_rep.mem_addrs);
    store_rep.active_instance = mock_instance_rep;

    // Call wasi_random_get in replay mode
    try zygos.wasi.wasi_random_get(null, allocator, &store_rep, &.{ .{ .i32 = 200 }, .{ .i32 = 16 } }, results);
    var rand_rep: [16]u8 = undefined;
    @memcpy(&rand_rep, mem_inst_rep.data[200..216]);

    // Verify random bytes deterministic match
    try std.testing.expectEqualSlices(u8, &rand_rec, &rand_rep);
}

test "Deterministic Record & Replay - File Read I/O" {
    const allocator = std.testing.allocator;

    // 1. RECORD PHASE
    var store_rec = zygos.vm.Store.init(allocator);
    defer store_rec.deinit();

    var wasi_ctx_rec = try zygos.wasi.WasiContext.init(allocator);
    defer wasi_ctx_rec.deinit();
    store_rec.wasi_ctx = &wasi_ctx_rec;

    const rr_rec = try zygos.vm.record_replay.RecordReplayManager.init(allocator, .record);
    defer rr_rec.deinit();
    store_rec.record_replay = rr_rec;

    // Setup mock custom read_fn
    const mock_io = struct {
        fn mockRead(ctx: *anyopaque, fd: i32, buf: []u8) i32 {
            _ = ctx;
            if (fd == 3) {
                @memcpy(buf[0..5], "ZYGOS");
                return 5;
            }
            return -1;
        }
    };
    wasi_ctx_rec.io = .{
        .read_fn = mock_io.mockRead,
        .opaque_ctx = &wasi_ctx_rec,
    };

    // Add a pre-populated fd to let wasi_fd_read succeed
    try wasi_ctx_rec.fds.append(allocator, zygos.wasi.WasiFd{
        .kind = .socket,
        .rights_base = zygos.wasi.RIGHTS_FD_READ,
    });

    const mem_inst_rec = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store_rec.mems.append(allocator, mem_inst_rec);
    const mock_module_rec = try allocator.create(zygos.vm.Module);
    defer allocator.destroy(mock_module_rec);
    mock_module_rec.* = zygos.vm.Module{ .allocator = allocator };
    defer mock_module_rec.deinit();

    const mock_instance_rec = try allocator.create(zygos.vm.Instance);
    defer allocator.destroy(mock_instance_rec);
    mock_instance_rec.* = .{
        .store = &store_rec,
        .module = mock_module_rec,
        .allocator = allocator,
        .mem_addrs = try allocator.dupe(u32, &.{0}),
    };
    defer allocator.free(mock_instance_rec.mem_addrs);
    store_rec.active_instance = mock_instance_rec;

    const results = try allocator.alloc(Value, 1);
    defer allocator.free(results);

    // Setup IOVs in guest memory
    // iovs_ptr = 300
    // buf_ptr = 320, buf_len = 10
    std.mem.writeInt(u32, mem_inst_rec.data[300..304], 320, .little);
    std.mem.writeInt(u32, mem_inst_rec.data[304..308], 10, .little);

    // Call wasi_fd_read(fd=3, iovs_ptr=300, iovs_len=1, nread_ptr=400)
    try zygos.wasi.wasi_fd_read(null, allocator, &store_rec, &.{ .{ .i32 = 3 }, .{ .i32 = 300 }, .{ .i32 = 1 }, .{ .i32 = 400 } }, results);
    const nread = std.mem.readInt(u32, mem_inst_rec.data[400..404], .little);
    try std.testing.expectEqual(@as(u32, 5), nread);
    try std.testing.expectEqualStrings("ZYGOS", mem_inst_rec.data[320..325]);

    // Save trace
    const trace_path = "zygos_read_test.trace";
    try rr_rec.saveToFile(trace_path);
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, trace_path) catch {};

    // 2. REPLAY PHASE
    var store_rep = zygos.vm.Store.init(allocator);
    defer store_rep.deinit();

    var wasi_ctx_rep = try zygos.wasi.WasiContext.init(allocator);
    defer wasi_ctx_rep.deinit();
    store_rep.wasi_ctx = &wasi_ctx_rep;

    const rr_rep = try zygos.vm.record_replay.RecordReplayManager.init(allocator, .replay);
    defer rr_rep.deinit();
    try rr_rep.loadFromFile(trace_path);
    store_rep.record_replay = rr_rep;

    // Do NOT setup mock read_fn in replay phase, proving it reads from trace!
    try wasi_ctx_rep.fds.append(allocator, zygos.wasi.WasiFd{
        .kind = .socket,
        .rights_base = zygos.wasi.RIGHTS_FD_READ,
    });

    const mem_inst_rep = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store_rep.mems.append(allocator, mem_inst_rep);

    const mock_instance_rep = try allocator.create(zygos.vm.Instance);
    defer allocator.destroy(mock_instance_rep);
    mock_instance_rep.* = .{
        .store = &store_rep,
        .module = mock_module_rec,
        .allocator = allocator,
        .mem_addrs = try allocator.dupe(u32, &.{0}),
    };
    defer allocator.free(mock_instance_rep.mem_addrs);
    store_rep.active_instance = mock_instance_rep;

    // Setup same IOVs in guest memory
    std.mem.writeInt(u32, mem_inst_rep.data[300..304], 320, .little);
    std.mem.writeInt(u32, mem_inst_rep.data[304..308], 10, .little);

    // Call wasi_fd_read in replay mode
    try zygos.wasi.wasi_fd_read(null, allocator, &store_rep, &.{ .{ .i32 = 3 }, .{ .i32 = 300 }, .{ .i32 = 1 }, .{ .i32 = 400 } }, results);
    const rep_nread = std.mem.readInt(u32, mem_inst_rep.data[400..404], .little);

    // Verify deterministic replay
    try std.testing.expectEqual(@as(u32, 5), rep_nread);
    try std.testing.expectEqualStrings("ZYGOS", mem_inst_rep.data[320..325]);
}

test "Deterministic Record & Replay - Thread Cooperative Scheduling" {
    const allocator = std.testing.allocator;

    // 1. RECORD PHASE
    var store_rec = zygos.vm.Store.init(allocator);
    defer store_rec.deinit();

    const rr_rec = try zygos.vm.record_replay.RecordReplayManager.init(allocator, .record);
    defer rr_rec.deinit();
    rr_rec.slice_limit = 5; // force frequent switches
    store_rec.record_replay = rr_rec;

    // Setup mock interpreters for Thread 1 and Thread 2
    var interp1 = zygos.vm.Interpreter.init(allocator, &store_rec, 0);
    defer interp1.deinit();
    interp1.thread_id = 1;

    var interp2 = zygos.vm.Interpreter.init(allocator, &store_rec, 0);
    defer interp2.deinit();
    interp2.thread_id = 2;

    // Simulate instructions on threads
    rr_rec.enterInterpreter(&interp1);
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        try rr_rec.onInstruction(&interp1);
    }
    rr_rec.exitInterpreter(&interp1);

    rr_rec.enterInterpreter(&interp2);
    i = 0;
    while (i < 12) : (i += 1) {
        try rr_rec.onInstruction(&interp2);
    }
    rr_rec.exitInterpreter(&interp2);

    // Save trace
    const trace_path = "zygos_thread_test.trace";
    try rr_rec.saveToFile(trace_path);
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, trace_path) catch {};

    // Verify that the record contains thread switch events
    try std.testing.expect(rr_rec.events.items.len >= 2);

    // 2. REPLAY PHASE
    var store_rep = zygos.vm.Store.init(allocator);
    defer store_rep.deinit();

    const rr_rep = try zygos.vm.record_replay.RecordReplayManager.init(allocator, .replay);
    defer rr_rep.deinit();
    try rr_rep.loadFromFile(trace_path);
    store_rep.record_replay = rr_rep;

    var rep_interp1 = zygos.vm.Interpreter.init(allocator, &store_rep, 0);
    defer rep_interp1.deinit();
    rep_interp1.thread_id = 1;

    var rep_interp2 = zygos.vm.Interpreter.init(allocator, &store_rep, 0);
    defer rep_interp2.deinit();
    rep_interp2.thread_id = 2;

    // Run replay concurrently in separate threads to prove scheduling correctness
    const Context = struct {
        rr: *zygos.vm.record_replay.RecordReplayManager,
        interp: *zygos.vm.Interpreter,
        steps: usize,
        pub fn run(ctx: @This()) void {
            ctx.rr.enterInterpreter(ctx.interp);
            var k: usize = 0;
            while (k < ctx.steps) : (k += 1) {
                ctx.rr.onInstruction(ctx.interp) catch return;
            }
            ctx.rr.exitInterpreter(ctx.interp);
        }
    };

    const thread1 = try std.Thread.spawn(.{}, Context.run, .{Context{ .rr = rr_rep, .interp = &rep_interp1, .steps = 8 }});
    const thread2 = try std.Thread.spawn(.{}, Context.run, .{Context{ .rr = rr_rep, .interp = &rep_interp2, .steps = 12 }});

    thread1.join();
    thread2.join();

    try std.testing.expect(rr_rep.replay_completed);
}
