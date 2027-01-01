// Wiring wave 1 tests: one test per connected wire, each one fails without the wire.
const std = @import("std");
const zygos = @import("zygos");
const pq = zygos.crypto_pq;
const vm = zygos.vm;
const module = zygos.module;
const types = zygos.types;

// Minimal valid Wasm module (header + version, no sections).
const common_module = "\x00asm\x01\x00\x00\x00";

test "Wiring wave 1 - Package 1: plain module loads through the gate with the default policy" {
    const allocator = std.testing.allocator;
    var sec_mgr = zygos.SecurityManager.init(allocator);
    defer sec_mgr.deinit();

    var mod = try sec_mgr.loadWithGate(allocator, common_module, .{});
    defer mod.deinit();

    // And it instantiates as it always has, with no extra policy.
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
}

test "Wiring wave 1 - Package 1: valid signed module loads through the gate" {
    const allocator = std.testing.allocator;
    var sec_mgr = zygos.SecurityManager.init(allocator);
    defer sec_mgr.deinit();

    const kp = try pq.HybridSignatureEngine.HybridKeyPair.generate();
    const sk_bytes = kp.secret_key.toBytes();
    const pk_bytes = kp.public_key.toBytes();
    const sig = try pq.HybridSignatureEngine.signHybrid(common_module, &sk_bytes);

    var mod = try sec_mgr.loadWithGate(allocator, common_module, .{
        .signed = .{ .signature = sig, .public_key = &pk_bytes },
    });
    defer mod.deinit();
}

test "Wiring wave 1 - Package 1: invalid signature is blocked at the gate" {
    const allocator = std.testing.allocator;
    var sec_mgr = zygos.SecurityManager.init(allocator);
    defer sec_mgr.deinit();

    const kp = try pq.HybridSignatureEngine.HybridKeyPair.generate();
    const sk_bytes = kp.secret_key.toBytes();
    const pk_bytes = kp.public_key.toBytes();
    // Signs other bytes: the signature does not match the delivered module.
    const sig = try pq.HybridSignatureEngine.signHybrid("other-bytes", &sk_bytes);

    const result = sec_mgr.loadWithGate(allocator, common_module, .{
        .signed = .{ .signature = sig, .public_key = &pk_bytes },
    });
    try std.testing.expectError(error.SignatureVerificationFailed, result);
}

test "Wiring wave 1 - Package 1: authorized hash list blocks and allows" {
    const allocator = std.testing.allocator;
    var sec_mgr = zygos.SecurityManager.init(allocator);
    defer sec_mgr.deinit();

    // Without authorizing the hash, the list policy blocks the plain module.
    const blocked = sec_mgr.loadWithGate(allocator, common_module, .{ .require_allowlist = true });
    try std.testing.expectError(error.UnauthorizedModule, blocked);

    // Authorizing the module hash, the same policy allows the load.
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(common_module, &hash, .{});
    try sec_mgr.authorizeHash(hash);
    var mod = try sec_mgr.loadWithGate(allocator, common_module, .{ .require_allowlist = true });
    defer mod.deinit();
}

test "Wiring wave 1 - Package 2: Store starts with the deadlock detector installed" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    try std.testing.expect(store.deadlock_detector != null);
}

fn sleepMs(ms: u32) void {
    if (@import("builtin").os.tag == .windows) {
        const kernel32 = struct {
            pub extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
        };
        kernel32.Sleep(ms);
    } else {
        // In Zig 0.17.1 std.posix has no nanosleep, and std.c.timespec field names
        // vary across targets (Linux and Darwin use `sec`/`nsec`; other libc targets
        // may use `tv_sec`/`tv_nsec`). Select the layout via @hasField so every
        // POSIX target compiles cleanly.
        const ts: std.c.timespec = if (comptime @hasField(std.c.timespec, "sec"))
            .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) }
        else
            .{ .tv_sec = @intCast(ms / 1000), .tv_nsec = @intCast((ms % 1000) * 1_000_000) };
        _ = std.c.nanosleep(&ts, null);
    }
}

fn funcBody(code: []const u8) module.FuncBody {
    return .{ .locals = &.{}, .code = code };
}

const WaitContext = struct {
    interp: *vm.Interpreter,
    code: []const u8,
    table: std.AutoHashMap(usize, usize),
    result: ?anyerror = null,
    finished: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn enter(ctx: *WaitContext) void {
        ctx.result = if (ctx.interp.run(ctx.code, ctx.table, 0)) |_| null else |err| err;
        ctx.finished.store(true, .release);
    }
};

fn newInterpreter(allocator: std.mem.Allocator, store: *zygos.Store, inst: *zygos.Instance, func_idx: u32, tid: i32) !*vm.Interpreter {
    const interp = try allocator.create(vm.Interpreter);
    interp.* = vm.Interpreter.init(allocator, store, inst.func_addrs[func_idx]);
    interp.thread_id = tid;
    var locals = [_]types.Value{};
    try interp.frame_stack.frames.append(allocator, .{
        .module_instance = inst,
        .locals = &locals,
        .pc = 0,
    });
    return interp;
}

test "Wiring wave 1 - Package 2: real guest deadlock is detected through the interpreter path" {
    const allocator = std.testing.allocator;

    // lock_a: locks address 0 via cmpxchg 0->1 and discards the result.
    const lock_a = [_]u8{ 0x41, 0x00, 0x41, 0x00, 0x41, 0x01, 0xFE, 0x48, 0x02, 0x00, 0x1A, 0x0B };
    // lock_b: locks address 64 via cmpxchg 0->1 and discards the result.
    const lock_b = [_]u8{ 0x41, 0xC0, 0x00, 0x41, 0x00, 0x41, 0x01, 0xFE, 0x48, 0x02, 0x00, 0x1A, 0x0B };
    // wait_b: waits on address 64 (expected value 1, no timeout).
    const wait_b = [_]u8{ 0x41, 0xC0, 0x00, 0x41, 0x01, 0x42, 0x7F, 0xFE, 0x01, 0x02, 0x00, 0x1A, 0x0B };
    // wait_a: waits on address 0 (expected value 1, no timeout).
    const wait_a = [_]u8{ 0x41, 0x00, 0x41, 0x01, 0x42, 0x7F, 0xFE, 0x01, 0x02, 0x00, 0x1A, 0x0B };

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var memories = [_]module.MemoryType{
        .{ .limits = .{ .min = 1, .max = 1, .shared = true } },
    };
    var func_types = [_]types.CompositeType{
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var functions = [_]u32{ 0, 0, 0, 0 };
    var codes = [_]module.FuncBody{
        funcBody(&lock_a),
        funcBody(&lock_b),
        funcBody(&wait_b),
        funcBody(&wait_a),
    };
    var mod = module.Module{
        .allocator = allocator,
        .types = &func_types,
        .memories = &memories,
        .functions = &functions,
        .codes = &codes,
    };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const interp1 = try newInterpreter(allocator, &store, inst, 0, 1);
    defer {
        interp1.deinit();
        allocator.destroy(interp1);
    }
    const interp2 = try newInterpreter(allocator, &store, inst, 1, 2);
    defer {
        interp2.deinit();
        allocator.destroy(interp2);
    }

    // Each interpreter locks its own address, through the real instruction path.
    {
        var table = std.AutoHashMap(usize, usize).init(allocator);
        defer table.deinit();
        try interp1.run(&lock_a, table, 0);
    }
    {
        var table = std.AutoHashMap(usize, usize).init(allocator);
        defer table.deinit();
        try interp2.run(&lock_b, table, 0);
    }
    const graph = store.deadlock_detector.?;
    try std.testing.expectEqual(@as(?i32, 1), graph.holders.get(0));
    try std.testing.expectEqual(@as(?i32, 2), graph.holders.get(64));

    // Thread 1 waits on thread 2's address and really blocks.
    var ctx1 = WaitContext{
        .interp = interp1,
        .code = &wait_b,
        .table = std.AutoHashMap(usize, usize).init(allocator),
    };
    defer ctx1.table.deinit();
    const t1 = try std.Thread.spawn(.{}, WaitContext.enter, .{&ctx1});

    // Wait until thread 1 has registered its wait in the detector
    // graph (or has already exited) instead of assuming a fixed
    // delay is enough for it to get there. The registration is the
    // exact state the detector acts on when thread 2 closes the
    // cycle below; the graph mutex is the same one the detector's
    // own updates take.
    {
        var waited_ms: usize = 0;
        var staged = false;
        while (waited_ms < 5000) : (waited_ms += 5) {
            if (ctx1.finished.load(.acquire)) {
                staged = true;
                break;
            }
            while (!graph.mutex.tryLock()) std.atomic.spinLoopHint();
            const waiting = graph.waiters.get(1);
            graph.mutex.unlock();
            if (waiting != null) {
                staged = true;
                break;
            }
            sleepMs(5);
        }
        if (!staged) {
            std.debug.print("[wiring-wave1] thread 1 registered no wait within 5000 ms (finished={})\n", .{ctx1.finished.load(.acquire)});
        }
        try std.testing.expect(staged);
    }

    // Thread 2 waits on thread 1's address: the cycle closes and the detector reports it.
    var ctx2 = WaitContext{
        .interp = interp2,
        .code = &wait_a,
        .table = std.AutoHashMap(usize, usize).init(allocator),
    };
    defer ctx2.table.deinit();
    const t2 = try std.Thread.spawn(.{}, WaitContext.enter, .{&ctx2});

    // Bounded wait: if the detector does not report, wake everyone and fail the test.
    var waited_ms: usize = 0;
    while (!ctx2.finished.load(.acquire) and waited_ms < 5000) : (waited_ms += 20) {
        sleepMs(20);
    }
    const mem = &store.mems.items[inst.mem_addrs[0]];
    const atomic_ops = vm.interpreter_mod.atomic_ops;
    _ = atomic_ops.notifyMemory(mem, 0, 1) catch {};
    _ = atomic_ops.notifyMemory(mem, 64, 1) catch {};
    t2.join();
    t1.join();

    try std.testing.expectEqual(@as(?anyerror, error.GuestDeadlockDetected), ctx2.result);
}

test "Wiring wave 1 - Package 3: throw captures a trace with the interpreter frames" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var tag_params = [_]types.ValType{.i32};
    var type_defs = [_]types.CompositeType{
        .{ .def = .{ .func = .{ .params = &tag_params, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var tags = [_]module.Tag{
        .{ .type = .{ .attribute = 0, .type_idx = 0 } },
    };
    // Function 0: calls function 1. Function 1: throws the tag 0 exception.
    const caller_code = [_]u8{ 0x10, 0x01, 0x0B };
    const thrower_code = [_]u8{ 0x41, 0x2A, 0x08, 0x00, 0x0B };
    var functions = [_]u32{ 1, 1 };
    var codes = [_]module.FuncBody{
        funcBody(&caller_code),
        funcBody(&thrower_code),
    };
    var mod = module.Module{
        .allocator = allocator,
        .types = &type_defs,
        .functions = &functions,
        .tags = &tags,
        .codes = &codes,
    };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const result = vm.invoke(allocator, &store, 0, &.{});
    if (result) |values| {
        allocator.free(values);
        return error.TestUnexpectedResult;
    } else |_| {}

    // The active exception carries the captured trace: at least the two frames
    // (the thrower and the caller), coming from captureStackTrace.
    const exc = store.active_exception orelse return error.TestUnexpectedResult;
    try std.testing.expect(exc.stack_trace.len >= 2);
}

test "Wiring wave 1 - Package 3: GC heap OOM throws the preallocated exception and the error rises to the host" {
    const allocator = std.testing.allocator;
    // Store with a tiny quota: the GC heap uses the tracked allocator and runs out.
    var store = try vm.Store.initLimited(allocator, 2048);
    defer store.deinit();
    try std.testing.expect(store.preallocated_oom_exception != null);
    try std.testing.expect(store.active_exception == null);

    var fields = [_]types.FieldType{
        .{ .storage = .{ .val = .i32 }, .mutable = true },
    };
    var type_defs = [_]types.CompositeType{
        .{ .def = .{ .struct_type = .{ .fields = &fields } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    // struct.new of type 0 with one i32 field, discards the result.
    const code = [_]u8{ 0x41, 0x07, 0xFB, 0x00, 0x00, 0x1A, 0x0B };
    var functions = [_]u32{1};
    var codes = [_]module.FuncBody{funcBody(&code)};
    var mod = module.Module{
        .allocator = allocator,
        .types = &type_defs,
        .functions = &functions,
        .codes = &codes,
    };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    // Host side: the exhaustion error keeps rising as an error.
    const result = vm.invoke(allocator, &store, 0, &.{});
    if (result) |values| {
        allocator.free(values);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expect(err == error.GcHeapExhausted or err == error.OutOfMemory);
    }
    // Guest side: the active exception is the preallocated OOM exception.
    try std.testing.expect(store.active_exception != null);
}

test "Wiring wave 1 - Package 3: memory starts through the virtual memory contingency path" {
    const allocator = std.testing.allocator;
    const limites = module.Limits{ .min = 1, .max = 1 };
    var mem = try vm.MemoryInstance.init(allocator, limites);
    defer mem.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 65536), mem.data.len);

    // The contingency allocation itself returns usable virtual memory.
    var reserva = try vm.virtual_mem.VirtualMemory.fallbackVirtualMemoryAllocation(allocator);
    defer reserva.deinit();
    try std.testing.expect(@intFromPtr(reserva.base_ptr) != 0);
}

test "Wiring wave 1 - Package 5: telemetry spans start in instantiate and invoke" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    // The manager the CLI creates at bootstrap (cli_hooks.startTelemetry).
    store.telemetry = try zygos.telemetry.TelemetryManager.init(allocator);

    var func_types = [_]types.CompositeType{
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var functions = [_]u32{0};
    const body = [_]u8{0x0B};
    var codes = [_]module.FuncBody{funcBody(&body)};
    var mod = module.Module{
        .allocator = allocator,
        .types = &func_types,
        .functions = &functions,
        .codes = &codes,
    };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const values = try vm.invoke(allocator, &store, 0, &.{});
    allocator.free(values);

    // At least one instantiate span and one invoke span.
    const tel = store.telemetry.?;
    try std.testing.expect(tel.spans_recorded_total.load(.monotonic) >= 2);
}

test "Wiring wave 1 - Package 5: control socket starts and stops through the production API" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var sock = zygos.debug.control_socket.RuntimeControlSocket.init(allocator, &store, "zygos-wiring-wave1-ctrl.sock");
    try sock.start();
    defer sock.stop();
    try std.testing.expect(sock.is_running.load(.acquire));

    var buf: [256]u8 = undefined;
    const len = try sock.handleDiagnosticCommand("STATUS", &buf);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..len], "STATUS OK"));
}

test "Wiring wave 1 - Package 6: tflite graph starts with quantized weights and onnx does not" {
    const allocator = std.testing.allocator;
    var engine = zygos.wasi.WasiNnEngine.init(allocator);
    defer engine.deinit();

    const weights = [_]f32{ 1.0, -2.0, 0.5, 0.0 };
    const id = try engine.load(std.mem.sliceAsBytes(&weights), .tflite, .cpu);
    const g = engine.graphs.get(id).?;
    try std.testing.expect(g.quantized_weights != null);
    const qw = g.quantized_weights.?;
    try std.testing.expectEqual(@as(usize, 4), qw.len);
    // Scale = largest absolute weight / 127 = 2/127.
    try std.testing.expectEqual(@as(i8, 64), qw[0]);
    try std.testing.expectEqual(@as(i8, -127), qw[1]);
    try std.testing.expectEqual(@as(i8, 32), qw[2]);
    try std.testing.expectEqual(@as(i8, 0), qw[3]);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0 / 127.0), g.quant_scale, 0.000001);

    const id2 = try engine.load(std.mem.sliceAsBytes(&weights), .onnx, .cpu);
    try std.testing.expect(engine.graphs.get(id2).?.quantized_weights == null);
}

test "DoubleFree micro-wave - Site 1: uncaught rethrow frees the cloned values exactly once" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var tag_params = [_]types.ValType{.i32};
    var type_defs = [_]types.CompositeType{
        .{ .def = .{ .func = .{ .params = &tag_params, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var tags = [_]module.Tag{
        .{ .type = .{ .attribute = 0, .type_idx = 0 } },
    };
    // try { i32.const 42; throw 0 } catch 0 { drop; rethrow 0 } end
    // The rethrow finds no outer handler, so propagation fails after the
    // cloned values were handed to the store: the store must be the only
    // owner left, and its deinit must free the buffer exactly once.
    const code = [_]u8{ 0x06, 0x40, 0x41, 0x2A, 0x08, 0x00, 0x07, 0x00, 0x1A, 0x09, 0x00, 0x0B, 0x0B };
    var functions = [_]u32{1};
    var codes = [_]module.FuncBody{funcBody(&code)};
    var mod = module.Module{
        .allocator = allocator,
        .types = &type_defs,
        .functions = &functions,
        .tags = &tags,
        .codes = &codes,
    };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const result = vm.invoke(allocator, &store, 0, &.{});
    if (result) |values| {
        allocator.free(values);
        return error.TestUnexpectedResult;
    } else |_| {}

    const exc = store.active_exception orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), exc.values.len);
    try std.testing.expectEqual(@as(i32, 42), exc.values[0].i32);
    // The deferred store.deinit() frees the cloned values; the testing
    // allocator panics if they were already freed by the rethrow handler.
}

test "DoubleFree micro-wave - Site 2: try_table base stack failure frees the clauses exactly once" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var tag_params = [_]types.ValType{.i32};
    var type_defs = [_]types.CompositeType{
        .{ .def = .{ .func = .{ .params = &tag_params, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var tags = [_]module.Tag{
        .{ .type = .{ .attribute = 0, .type_idx = 0 } },
    };
    // try_table (type 0: one i32 param) with one catch clause, entered with
    // an empty operand stack: the clauses buffer is allocated first, then
    // the base stack check (0 - 1 param) fails and the handler returns an
    // error with the buffer still locally owned.
    const code = [_]u8{ 0x1F, 0x00, 0x01, 0x00, 0x00, 0x00, 0x0B, 0x0B };
    var functions = [_]u32{1};
    var codes = [_]module.FuncBody{funcBody(&code)};
    var mod = module.Module{
        .allocator = allocator,
        .types = &type_defs,
        .functions = &functions,
        .tags = &tags,
        .codes = &codes,
    };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    // The module is not valid (the try_table is entered with an
    // empty operand stack), so instantiation takes the internal
    // route; the interpreter error path is the subject of this test.
    const inst = try zygos.vm.instantiateUnchecked(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const result = vm.invoke(allocator, &store, 0, &.{});
    if (result) |values| {
        allocator.free(values);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.ValidationError, err);
    }
    // The testing allocator panics on a double free of the clauses buffer
    // and reports a leak if it is freed zero times.
}

test "DoubleFree micro-wave - Site 3: end of a catch-less try hands the exception to the store exactly once" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var tag_params = [_]types.ValType{.i32};
    var type_defs = [_]types.CompositeType{
        .{ .def = .{ .func = .{ .params = &tag_params, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var tags = [_]module.Tag{
        .{ .type = .{ .attribute = 0, .type_idx = 0 } },
    };
    // try { i32.const 7; throw 0 } end -- no catch clause: propagation parks
    // the exception on the try frame and execution resumes at the end
    // instruction, which hands the exception back to the store and
    // re-propagates; with no outer handler the store stays the only owner.
    const code = [_]u8{ 0x06, 0x40, 0x41, 0x07, 0x08, 0x00, 0x0B, 0x0B };
    var functions = [_]u32{1};
    var codes = [_]module.FuncBody{funcBody(&code)};
    var mod = module.Module{
        .allocator = allocator,
        .types = &type_defs,
        .functions = &functions,
        .tags = &tags,
        .codes = &codes,
    };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const result = vm.invoke(allocator, &store, 0, &.{});
    if (result) |values| {
        allocator.free(values);
        return error.TestUnexpectedResult;
    } else |_| {}

    const exc = store.active_exception orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), exc.values.len);
    try std.testing.expectEqual(@as(i32, 7), exc.values[0].i32);
    // The deferred store.deinit() must free the exception exactly once.
}

fn freeCompilation356b(allocator: std.mem.Allocator, res: anytype) void {
    allocator.free(res.code);
    zygos.jit_impl.freeDeoptMetadata(&res.deopt_metadata);
    res.call_patches.deinit();
    allocator.free(res.exception_table);
}

test "Project 356b: relaxed-SIMD promotion acts on the production path" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const ft_v128 = types.FuncType{ .params = &[_]types.ValType{.v128}, .results = &[_]types.ValType{.v128} };

    // Identity case: v128.and with an all-ones constant. On the promoted
    // stream the pass rewrites the pair (constant, and) into a plain move
    // before selection, so the generated code collapses.
    var and_id = try zygos.jit.compileFunctionJit(allocator, ft_v128, funcBody(&[_]u8{ 0x20, 0x00, 0xFD, 0x0C, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFD, 0x4E, 0x0B }), 0, .baseline, false, null, false);
    defer freeCompilation356b(allocator, &and_id);

    // Identity case: v128.or with a zero constant, same rewrite.
    var or_zero = try zygos.jit.compileFunctionJit(allocator, ft_v128, funcBody(&[_]u8{ 0x20, 0x00, 0xFD, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFD, 0x50, 0x0B }), 0, .baseline, false, null, false);
    defer freeCompilation356b(allocator, &or_zero);

    // Control case: v128.and with a constant that is not an identity
    // (0xFF..FE). The pass cannot rewrite it, so it keeps the long form in
    // both worlds and normalizes this comparison inside a single run:
    // without the wire, the identity cases are just as long as the control.
    var and_ctrl = try zygos.jit.compileFunctionJit(allocator, ft_v128, funcBody(&[_]u8{ 0x20, 0x00, 0xFD, 0x0C, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE, 0xFD, 0x4E, 0x0B }), 0, .baseline, false, null, false);
    defer freeCompilation356b(allocator, &and_ctrl);

    try std.testing.expect(and_id.code.len + 100 < and_ctrl.code.len);
    try std.testing.expect(or_zero.code.len + 100 < and_ctrl.code.len);

    // Regression guard for the latent panic: a non-uniform v128.const must
    // compile through the production path with the pass wired in. The lane
    // scan reaches the full-width lane (16 bytes) for this constant.
    const ft_const = types.FuncType{ .params = &[_]types.ValType{.v128}, .results = &[_]types.ValType{.v128} };
    var const_seq = try zygos.jit.compileFunctionJit(allocator, ft_const, funcBody(&[_]u8{ 0xFD, 0x0C, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x0B }), 0, .baseline, false, null, false);
    defer freeCompilation356b(allocator, &const_seq);
    try std.testing.expect(const_seq.code.len > 0);
}
