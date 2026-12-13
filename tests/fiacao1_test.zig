// Wiring wave 1 tests: one test per connected wire, each one fails without the wire.
const std = @import("std");
const zygos = @import("zygos");
const pq = zygos.crypto_pq;
const vm = zygos.vm;
const module = zygos.module;
const types = zygos.types;

// Minimal valid Wasm module (header + version, no sections).
const modulo_comum = "\x00asm\x01\x00\x00\x00";

test "Fiacao 1 - Pacote 1: modulo comum carrega pelo portao com politica padrao" {
    const allocator = std.testing.allocator;
    var sec_mgr = zygos.SecurityManager.init(allocator);
    defer sec_mgr.deinit();

    var mod = try sec_mgr.loadWithGate(allocator, modulo_comum, .{});
    defer mod.deinit();

    // And it instantiates as it always has, with no extra policy.
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
}

test "Fiacao 1 - Pacote 1: modulo assinado valido carrega pelo portao" {
    const allocator = std.testing.allocator;
    var sec_mgr = zygos.SecurityManager.init(allocator);
    defer sec_mgr.deinit();

    const kp = try pq.HybridSignatureEngine.HybridKeyPair.generate();
    const sk_bytes = kp.secret_key.toBytes();
    const pk_bytes = kp.public_key.toBytes();
    const sig = try pq.HybridSignatureEngine.signHybrid(modulo_comum, &sk_bytes);

    var mod = try sec_mgr.loadWithGate(allocator, modulo_comum, .{
        .signed = .{ .signature = sig, .public_key = &pk_bytes },
    });
    defer mod.deinit();
}

test "Fiacao 1 - Pacote 1: assinatura invalida e barrada no portao" {
    const allocator = std.testing.allocator;
    var sec_mgr = zygos.SecurityManager.init(allocator);
    defer sec_mgr.deinit();

    const kp = try pq.HybridSignatureEngine.HybridKeyPair.generate();
    const sk_bytes = kp.secret_key.toBytes();
    const pk_bytes = kp.public_key.toBytes();
    // Signs other bytes: the signature does not match the delivered module.
    const sig = try pq.HybridSignatureEngine.signHybrid("outros-bytes", &sk_bytes);

    const resultado = sec_mgr.loadWithGate(allocator, modulo_comum, .{
        .signed = .{ .signature = sig, .public_key = &pk_bytes },
    });
    try std.testing.expectError(error.SignatureVerificationFailed, resultado);
}

test "Fiacao 1 - Pacote 1: lista de hashes autorizados barra e libera" {
    const allocator = std.testing.allocator;
    var sec_mgr = zygos.SecurityManager.init(allocator);
    defer sec_mgr.deinit();

    // Without authorizing the hash, the list policy blocks the plain module.
    const barrado = sec_mgr.loadWithGate(allocator, modulo_comum, .{ .require_allowlist = true });
    try std.testing.expectError(error.UnauthorizedModule, barrado);

    // Authorizing the module hash, the same policy allows the load.
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(modulo_comum, &hash, .{});
    try sec_mgr.authorizeHash(hash);
    var mod = try sec_mgr.loadWithGate(allocator, modulo_comum, .{ .require_allowlist = true });
    defer mod.deinit();
}

test "Fiacao 1 - Pacote 2: Store nasce com o detector de deadlock instalado" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    try std.testing.expect(store.deadlock_detector != null);
}

fn dormirMs(ms: u32) void {
    if (@import("builtin").os.tag == .windows) {
        const kernel32 = struct {
            pub extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
        };
        kernel32.Sleep(ms);
    } else {
        var ts = std.posix.timespec{
            .tv_sec = @intCast(ms / 1000),
            .tv_nsec = @intCast((ms % 1000) * 1_000_000),
        };
        _ = std.posix.nanosleep(&ts, null);
    }
}

fn corpoFunc(codigo: []const u8) module.FuncBody {
    return .{ .locals = &.{}, .code = codigo };
}

const ContextoEspera = struct {
    interp: *vm.Interpreter,
    codigo: []const u8,
    tabela: std.AutoHashMap(usize, usize),
    resultado: ?anyerror = null,
    terminou: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn entrar(ctx: *ContextoEspera) void {
        ctx.resultado = if (ctx.interp.run(ctx.codigo, ctx.tabela, 0)) |_| null else |err| err;
        ctx.terminou.store(true, .release);
    }
};

fn novoInterpretador(allocator: std.mem.Allocator, store: *zygos.Store, inst: *zygos.Instance, func_idx: u32, tid: i32) !*vm.Interpreter {
    const interp = try allocator.create(vm.Interpreter);
    interp.* = vm.Interpreter.init(allocator, store, inst.func_addrs[func_idx]);
    interp.thread_id = tid;
    var locais = [_]types.Value{};
    try interp.frame_stack.frames.append(allocator, .{
        .module_instance = inst,
        .locals = &locais,
        .pc = 0,
    });
    return interp;
}

test "Fiacao 1 - Pacote 2: deadlock de guest real e detectado pelo caminho do interpretador" {
    const allocator = std.testing.allocator;

    // lock_a: trava o endereco 0 via cmpxchg 0->1 e descarta o resultado.
    const lock_a = [_]u8{ 0x41, 0x00, 0x41, 0x00, 0x41, 0x01, 0xFE, 0x48, 0x02, 0x00, 0x1A, 0x0B };
    // lock_b: trava o endereco 64 via cmpxchg 0->1 e descarta o resultado.
    const lock_b = [_]u8{ 0x41, 0xC0, 0x00, 0x41, 0x00, 0x41, 0x01, 0xFE, 0x48, 0x02, 0x00, 0x1A, 0x0B };
    // wait_b: espera no endereco 64 (valor esperado 1, sem timeout).
    const wait_b = [_]u8{ 0x41, 0xC0, 0x00, 0x41, 0x01, 0x42, 0x7F, 0xFE, 0x01, 0x02, 0x00, 0x1A, 0x0B };
    // wait_a: espera no endereco 0 (valor esperado 1, sem timeout).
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
        corpoFunc(&lock_a),
        corpoFunc(&lock_b),
        corpoFunc(&wait_b),
        corpoFunc(&wait_a),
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

    const interp1 = try novoInterpretador(allocator, &store, inst, 0, 1);
    defer {
        interp1.deinit();
        allocator.destroy(interp1);
    }
    const interp2 = try novoInterpretador(allocator, &store, inst, 1, 2);
    defer {
        interp2.deinit();
        allocator.destroy(interp2);
    }

    // Cada interpretador trava o seu endereco, pelo caminho de instrucao real.
    {
        var tabela = std.AutoHashMap(usize, usize).init(allocator);
        defer tabela.deinit();
        try interp1.run(&lock_a, tabela, 0);
    }
    {
        var tabela = std.AutoHashMap(usize, usize).init(allocator);
        defer tabela.deinit();
        try interp2.run(&lock_b, tabela, 0);
    }
    const grafo = store.deadlock_detector.?;
    try std.testing.expectEqual(@as(?i32, 1), grafo.holders.get(0));
    try std.testing.expectEqual(@as(?i32, 2), grafo.holders.get(64));

    // Thread 1 espera pelo endereco da thread 2 e bloqueia de verdade.
    var ctx1 = ContextoEspera{
        .interp = interp1,
        .codigo = &wait_b,
        .tabela = std.AutoHashMap(usize, usize).init(allocator),
    };
    defer ctx1.tabela.deinit();
    const t1 = try std.Thread.spawn(.{}, ContextoEspera.entrar, .{&ctx1});
    dormirMs(300);

    // Thread 2 espera pelo endereco da thread 1: o ciclo fecha e o detector acusa.
    var ctx2 = ContextoEspera{
        .interp = interp2,
        .codigo = &wait_a,
        .tabela = std.AutoHashMap(usize, usize).init(allocator),
    };
    defer ctx2.tabela.deinit();
    const t2 = try std.Thread.spawn(.{}, ContextoEspera.entrar, .{&ctx2});

    // Espera limitada: se o detector nao acusar, acordamos todos e o teste falha.
    var esperou_ms: usize = 0;
    while (!ctx2.terminou.load(.acquire) and esperou_ms < 5000) : (esperou_ms += 20) {
        dormirMs(20);
    }
    const mem = &store.mems.items[inst.mem_addrs[0]];
    const atomic_ops = vm.interpreter_mod.atomic_ops;
    _ = atomic_ops.notifyMemory(mem, 0, 1) catch {};
    _ = atomic_ops.notifyMemory(mem, 64, 1) catch {};
    t2.join();
    t1.join();

    try std.testing.expectEqual(@as(?anyerror, error.GuestDeadlockDetected), ctx2.resultado);
}

test "Fiacao 1 - Pacote 3: throw captura rastro com os quadros do interpretador" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var tag_params = [_]types.ValType{.i32};
    var tipos = [_]types.CompositeType{
        .{ .def = .{ .func = .{ .params = &tag_params, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var tags = [_]module.Tag{
        .{ .type = .{ .attribute = 0, .type_idx = 0 } },
    };
    // Function 0: calls function 1. Function 1: throws the tag 0 exception.
    const codigo_chamador = [_]u8{ 0x10, 0x01, 0x0B };
    const codigo_lancador = [_]u8{ 0x41, 0x2A, 0x08, 0x00, 0x0B };
    var functions = [_]u32{ 1, 1 };
    var codes = [_]module.FuncBody{
        corpoFunc(&codigo_chamador),
        corpoFunc(&codigo_lancador),
    };
    var mod = module.Module{
        .allocator = allocator,
        .types = &tipos,
        .functions = &functions,
        .tags = &tags,
        .codes = &codes,
    };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const resultado = vm.invoke(allocator, &store, 0, &.{});
    if (resultado) |valores| {
        allocator.free(valores);
        return error.TestUnexpectedResult;
    } else |_| {}

    // The active exception carries the captured trace: at least the two frames
    // (the thrower and the caller), coming from captureStackTrace.
    const exc = store.active_exception orelse return error.TestUnexpectedResult;
    try std.testing.expect(exc.stack_trace.len >= 2);
}

test "Fiacao 1 - Pacote 3: OOM do heap GC lanca a excecao pre-alocada e o erro sobe ao host" {
    const allocator = std.testing.allocator;
    // Store with a tiny quota: the GC heap uses the tracked allocator and runs out.
    var store = try vm.Store.initLimited(allocator, 2048);
    defer store.deinit();
    try std.testing.expect(store.preallocated_oom_exception != null);
    try std.testing.expect(store.active_exception == null);

    var campos = [_]types.FieldType{
        .{ .storage = .{ .val = .i32 }, .mutable = true },
    };
    var tipos = [_]types.CompositeType{
        .{ .def = .{ .struct_type = .{ .fields = &campos } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    // struct.new do tipo 0 com um campo i32, descarta o resultado.
    const codigo = [_]u8{ 0x41, 0x07, 0xFB, 0x00, 0x00, 0x1A, 0x0B };
    var functions = [_]u32{1};
    var codes = [_]module.FuncBody{corpoFunc(&codigo)};
    var mod = module.Module{
        .allocator = allocator,
        .types = &tipos,
        .functions = &functions,
        .codes = &codes,
    };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    // Lado do hospedeiro: o erro de esgotamento continua subindo como erro.
    const resultado = vm.invoke(allocator, &store, 0, &.{});
    if (resultado) |valores| {
        allocator.free(valores);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expect(err == error.GcHeapExhausted or err == error.OutOfMemory);
    }
    // Guest side: the active exception is the preallocated OOM exception.
    try std.testing.expect(store.active_exception != null);
}

test "Fiacao 1 - Pacote 3: memoria nasce pelo caminho com contingencia de memoria virtual" {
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

test "Fiacao 1 - Pacote 5: spans de telemetria nascem em instantiate e invoke" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    // O gerente que a CLI cria no bootstrap (cli_hooks.iniciarTelemetria).
    store.telemetry = try zygos.telemetry.TelemetryManager.init(allocator);

    var func_types = [_]types.CompositeType{
        .{ .def = .{ .func = .{ .params = &.{}, .results = &.{} } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var functions = [_]u32{0};
    const corpo = [_]u8{0x0B};
    var codes = [_]module.FuncBody{corpoFunc(&corpo)};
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

    const valores = try vm.invoke(allocator, &store, 0, &.{});
    allocator.free(valores);

    // Um span de instantiate e um de invoke, no minimo.
    const tel = store.telemetry.?;
    try std.testing.expect(tel.spans_recorded_total.load(.monotonic) >= 2);
}

test "Fiacao 1 - Pacote 5: socket de controle sobe e desce pela API de producao" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var sock = zygos.debug.control_socket.RuntimeControlSocket.init(allocator, &store, "zygos-fiacao1-ctrl.sock");
    try sock.start();
    defer sock.stop();
    try std.testing.expect(sock.is_running.load(.acquire));

    var buf: [256]u8 = undefined;
    const len = try sock.handleDiagnosticCommand("STATUS", &buf);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..len], "STATUS OK"));
}

test "Fiacao 1 - Pacote 6: grafo tflite nasce com pesos quantizados e onnx nao" {
    const allocator = std.testing.allocator;
    var engine = zygos.wasi.WasiNnEngine.init(allocator);
    defer engine.deinit();

    const pesos = [_]f32{ 1.0, -2.0, 0.5, 0.0 };
    const id = try engine.load(std.mem.sliceAsBytes(&pesos), .tflite, .cpu);
    const g = engine.graphs.get(id).?;
    try std.testing.expect(g.quantized_weights != null);
    const qw = g.quantized_weights.?;
    try std.testing.expectEqual(@as(usize, 4), qw.len);
    // Escala = maior peso absoluto / 127 = 2/127.
    try std.testing.expectEqual(@as(i8, 64), qw[0]);
    try std.testing.expectEqual(@as(i8, -127), qw[1]);
    try std.testing.expectEqual(@as(i8, 32), qw[2]);
    try std.testing.expectEqual(@as(i8, 0), qw[3]);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0 / 127.0), g.quant_scale, 0.000001);

    const id2 = try engine.load(std.mem.sliceAsBytes(&pesos), .onnx, .cpu);
    try std.testing.expect(engine.graphs.get(id2).?.quantized_weights == null);
}

test "DoubleFree micro-wave - Site 1: uncaught rethrow frees the cloned values exactly once" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var tag_params = [_]types.ValType{.i32};
    var tipos = [_]types.CompositeType{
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
    const codigo = [_]u8{ 0x06, 0x40, 0x41, 0x2A, 0x08, 0x00, 0x07, 0x00, 0x1A, 0x09, 0x00, 0x0B, 0x0B };
    var functions = [_]u32{1};
    var codes = [_]module.FuncBody{corpoFunc(&codigo)};
    var mod = module.Module{
        .allocator = allocator,
        .types = &tipos,
        .functions = &functions,
        .tags = &tags,
        .codes = &codes,
    };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const resultado = vm.invoke(allocator, &store, 0, &.{});
    if (resultado) |valores| {
        allocator.free(valores);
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
    var tipos = [_]types.CompositeType{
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
    const codigo = [_]u8{ 0x1F, 0x00, 0x01, 0x00, 0x00, 0x00, 0x0B, 0x0B };
    var functions = [_]u32{1};
    var codes = [_]module.FuncBody{corpoFunc(&codigo)};
    var mod = module.Module{
        .allocator = allocator,
        .types = &tipos,
        .functions = &functions,
        .tags = &tags,
        .codes = &codes,
    };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const resultado = vm.invoke(allocator, &store, 0, &.{});
    if (resultado) |valores| {
        allocator.free(valores);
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
    var tipos = [_]types.CompositeType{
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
    const codigo = [_]u8{ 0x06, 0x40, 0x41, 0x07, 0x08, 0x00, 0x0B, 0x0B };
    var functions = [_]u32{1};
    var codes = [_]module.FuncBody{corpoFunc(&codigo)};
    var mod = module.Module{
        .allocator = allocator,
        .types = &tipos,
        .functions = &functions,
        .tags = &tags,
        .codes = &codes,
    };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const resultado = vm.invoke(allocator, &store, 0, &.{});
    if (resultado) |valores| {
        allocator.free(valores);
        return error.TestUnexpectedResult;
    } else |_| {}

    const exc = store.active_exception orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), exc.values.len);
    try std.testing.expectEqual(@as(i32, 7), exc.values[0].i32);
    // The deferred store.deinit() must free the exception exactly once.
}

fn liberarCompilacao356b(allocator: std.mem.Allocator, res: anytype) void {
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
    var and_id = try zygos.jit.compileFunctionJit(allocator, ft_v128, corpoFunc(&[_]u8{ 0x20, 0x00, 0xFD, 0x0C, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFD, 0x4E, 0x0B }), 0, .baseline, false, null, false);
    defer liberarCompilacao356b(allocator, &and_id);

    // Identity case: v128.or with a zero constant, same rewrite.
    var or_zero = try zygos.jit.compileFunctionJit(allocator, ft_v128, corpoFunc(&[_]u8{ 0x20, 0x00, 0xFD, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFD, 0x50, 0x0B }), 0, .baseline, false, null, false);
    defer liberarCompilacao356b(allocator, &or_zero);

    // Control case: v128.and with a constant that is not an identity
    // (0xFF..FE). The pass cannot rewrite it, so it keeps the long form in
    // both worlds and normalizes this comparison inside a single run:
    // without the wire, the identity cases are just as long as the control.
    var and_ctrl = try zygos.jit.compileFunctionJit(allocator, ft_v128, corpoFunc(&[_]u8{ 0x20, 0x00, 0xFD, 0x0C, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE, 0xFD, 0x4E, 0x0B }), 0, .baseline, false, null, false);
    defer liberarCompilacao356b(allocator, &and_ctrl);

    try std.testing.expect(and_id.code.len + 100 < and_ctrl.code.len);
    try std.testing.expect(or_zero.code.len + 100 < and_ctrl.code.len);

    // Regression guard for the latent panic: a non-uniform v128.const must
    // compile through the production path with the pass wired in. The lane
    // scan reaches the full-width lane (16 bytes) for this constant.
    const ft_const = types.FuncType{ .params = &[_]types.ValType{.v128}, .results = &[_]types.ValType{.v128} };
    var const_seq = try zygos.jit.compileFunctionJit(allocator, ft_const, corpoFunc(&[_]u8{ 0xFD, 0x0C, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x0B }), 0, .baseline, false, null, false);
    defer liberarCompilacao356b(allocator, &const_seq);
    try std.testing.expect(const_seq.code.len > 0);
}
