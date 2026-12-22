// Guest TLS in the native AOT backend: thread.tls_base (0xFE 0x51)
// compiles to a call through the context's helper pointer, and the
// helper (aotTlsBaseRuntimeHelper) resolves the calling thread's
// registered block through the same registry the interpreter reads,
// so compiled code and the interpreter agree on every context: the
// main context reads the static base, a spawned worker reads its own
// allocated block, a memory64 module keeps the full 64-bit base, and
// a module without a TLS declaration reads 0. A context with no bound
// store and instance reads 0 as well: no registry and no declaration
// are reachable from it. The bound context is the production shape an
// embedder builds: the compiled instance's default context, with the
// instance's memory and the store/instance pair written into the TLS
// fields.
//
// Fixture split: the interpreter-side module A also carries the
// atomic and spawn opcodes its worker and main bodies use, which the
// AOT backend refuses (it has no 0xFE surface beyond this opcode, as
// before this unit). The compiled fixture is therefore the probe
// module A-probe below -- the same declaration, memory and template
// with only the probe function -- compiled on its own and run bound
// to module A's store and instance.
const std = @import("std");
const zygos = @import("zygos");
const module = zygos.module;
const types = zygos.types;
const aot = zygos.aot;

// ---------------------------------------------------------------------------
// AOT harness: parse and instantiate the interpreter-side module,
// parse and compile the AOT-side module, and build the bound context.
// bind() runs on the harness in its final place: the context holds
// the store's address.
// ---------------------------------------------------------------------------

const AotRun = struct {
    store: zygos.Store,
    inst: *zygos.Instance,
    aot_inst: aot.AotInstance,
    vmctx: aot.VmContext,

    fn bind(self: *AotRun) void {
        self.vmctx.tls_store = @ptrCast(&self.store);
        self.vmctx.tls_instance = @ptrCast(self.inst);
    }

    fn deinit(self: *AotRun) void {
        self.aot_inst.deinit();
        self.inst.deinit();
        self.store.deinit();
    }
};

fn aotSetup(
    allocator: std.mem.Allocator,
    interp_wasm: []const u8,
    aot_wasm: []const u8,
    mod_out: *module.Module,
    aot_mod_out: *module.Module,
) !AotRun {
    mod_out.* = try zygos.parseAndValidate(allocator, interp_wasm);
    errdefer mod_out.deinit();
    aot_mod_out.* = try zygos.parseAndValidate(allocator, aot_wasm);
    errdefer aot_mod_out.deinit();
    var store = zygos.Store.init(allocator);
    errdefer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    // Module A imports env.gate; defining it for every module keeps
    // the harness uniform (an unused linker entry is inert).
    const gate_ft = types.FuncType{ .params = &.{}, .results = &.{.i32} };
    const gate_addr = try zygos.vm.createHostFunction(allocator, &store, gate_ft, dummyGate, null);
    try linker.define("env", "gate", .{ .func = gate_addr });
    const inst = try zygos.instantiate(allocator, &store, mod_out, &linker);
    errdefer inst.deinit();
    store.active_instance = inst;
    var aot_inst = try zygos.compileModule(allocator, aot_mod_out);
    errdefer aot_inst.deinit();
    // The probe reads no memory; the memory fields mirror the
    // instance's memory at setup time, as an embedder's context
    // would carry them.
    var vmctx = aot_inst.default_vmctx;
    const mem = &store.mems.items[inst.mem_addrs[0]];
    vmctx.memory_base = mem.data.ptr;
    vmctx.memory_size = mem.data.len;
    return .{ .store = store, .inst = inst, .aot_inst = aot_inst, .vmctx = vmctx };
}

fn dummyGate(
    userdata: ?*anyopaque,
    alloc: std.mem.Allocator,
    store: *zygos.Store,
    args: []const types.Value,
    results: []types.Value,
) zygos.errors.WasmError!void {
    _ = userdata;
    _ = alloc;
    _ = store;
    _ = args;
    results[0] = .{ .i32 = 0 };
}

// ---------------------------------------------------------------------------
// Module A: shared memory (min 1, max 4), the TLS declaration of the
// foundation tests (__tls_size 64, __tls_align 16, __tls_base 1024), a
// template in a data segment, and three defined functions next to the
// imported gate:
//   func 1 "probe"  () -> i32        thread.tls_base
//   func 2 worker   (i32) -> ()      records its interpreted base, then
//                                    the value the host gate returns,
//                                    then a done flag
//   func 3 "main"   () -> i32        records its own base and spawns
//                                    the two workers
// Result slots: interpreted bases at 2048/2052, gate values at
// 2064/2068, done flags at 2080/2084, the main context base at 2096.
// ---------------------------------------------------------------------------
const tls_a_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    // types: () -> i32, (i32) -> ()
    0x01, 0x09, 0x02, 0x60, 0x00, 0x01, 0x7F, 0x60,
    0x01, 0x7F, 0x00,
    // import env.gate : func type 0
    0x02, 0x0C, 0x01, 0x03, 0x65,
    0x6E, 0x76, 0x04, 0x67, 0x61, 0x74, 0x65, 0x00,
    0x00,
    // functions: probe type 0, worker type 1, main type 0
    0x03, 0x04, 0x03, 0x00, 0x01, 0x00,
    // memory: shared, min 1, max 4
    0x05,
    0x04, 0x01, 0x03, 0x01, 0x04,
    // globals: __tls_size 64, __tls_align 16, __tls_base 1024 (i32 imm)
    0x06, 0x12, 0x03,
    0x7F, 0x00, 0x41, 0xC0, 0x00, 0x0B, 0x7F, 0x00,
    0x41, 0x10, 0x0B, 0x7F, 0x00, 0x41, 0x80, 0x08,
    0x0B,
    // exports
    0x07, 0x38, 0x05, 0x05, 0x70, 0x72, 0x6F,
    0x62, 0x65, 0x00, 0x01, 0x04, 0x6D, 0x61, 0x69,
    0x6E, 0x00, 0x03, 0x0A, 0x5F, 0x5F, 0x74, 0x6C,
    0x73, 0x5F, 0x73, 0x69, 0x7A, 0x65, 0x03, 0x00,
    0x0B, 0x5F, 0x5F, 0x74, 0x6C, 0x73, 0x5F, 0x61,
    0x6C, 0x69, 0x67, 0x6E, 0x03, 0x01, 0x0A, 0x5F,
    0x5F, 0x74, 0x6C, 0x73, 0x5F, 0x62, 0x61, 0x73,
    0x65, 0x03, 0x02,
    // code
    0x0A, 0x60, 0x03,
    // probe: thread.tls_base; end
    0x04, 0x00,
    0xFE, 0x51, 0x0B,
    // worker (local i32 tmp at index 1)
    0x39, 0x01, 0x01, 0x7F, 0xFE,
    0x51, 0x21, 0x01, 0x41, 0x80, 0x10, 0x20, 0x00,
    0x41, 0x04, 0x6C, 0x6A, 0x20, 0x01, 0xFE, 0x17,
    0x02, 0x00, 0x10, 0x00, 0x21, 0x01, 0x41, 0x90,
    0x10, 0x20, 0x00, 0x41, 0x04, 0x6C, 0x6A, 0x20,
    0x01, 0xFE, 0x17, 0x02, 0x00, 0x41, 0xA0, 0x10,
    0x20, 0x00, 0x41, 0x04, 0x6C, 0x6A, 0x41, 0x01,
    0xFE, 0x17, 0x02, 0x00, 0x0B,
    // main (local i32 tmp at index 0)
    0x1F, 0x01, 0x01,
    0x7F, 0xFE, 0x51, 0x21, 0x00, 0x41, 0xB0, 0x10,
    0x20, 0x00, 0xFE, 0x17, 0x02, 0x00, 0x41, 0x00,
    0xFE, 0x50, 0x02, 0x1A, 0x41, 0x01, 0xFE, 0x50,
    0x02, 0x1A, 0x41, 0x00, 0x0B,
    // data: template AA BB CC DD at 1024
    0x0B, 0x0B, 0x01,
    0x00, 0x41, 0x80, 0x08, 0x0B, 0x04, 0xAA, 0xBB,
    0xCC, 0xDD,
};

// ---------------------------------------------------------------------------
// Module A-probe: module A's declaration, memory and template with
// only the probe function ("probe" () -> i32 = thread.tls_base at
// index 0). This is the module the AOT backend compiles; it runs
// bound to module A's store and instance.
// ---------------------------------------------------------------------------
const tls_a_probe_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    // type: () -> i32
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F,
    // function: probe type 0
    0x03,
    0x02, 0x01, 0x00,
    // memory: shared, min 1, max 4
    0x05, 0x04, 0x01, 0x03, 0x01,
    0x04,
    // globals: __tls_size 64, __tls_align 16, __tls_base 1024 (i32 imm)
    0x06, 0x12, 0x03, 0x7F, 0x00, 0x41, 0xC0,
    0x00, 0x0B, 0x7F, 0x00, 0x41, 0x10, 0x0B, 0x7F,
    0x00, 0x41, 0x80, 0x08, 0x0B,
    // exports: probe, __tls_size, __tls_align, __tls_base
    0x07, 0x31, 0x04,
    0x05, 0x70, 0x72, 0x6F, 0x62, 0x65, 0x00, 0x00,
    0x0A, 0x5F, 0x5F, 0x74, 0x6C, 0x73, 0x5F, 0x73,
    0x69, 0x7A, 0x65, 0x03, 0x00, 0x0B, 0x5F, 0x5F,
    0x74, 0x6C, 0x73, 0x5F, 0x61, 0x6C, 0x69, 0x67,
    0x6E, 0x03, 0x01, 0x0A, 0x5F, 0x5F, 0x74, 0x6C,
    0x73, 0x5F, 0x62, 0x61, 0x73, 0x65, 0x03, 0x02,
    // code: probe: thread.tls_base; end
    0x0A, 0x06, 0x01, 0x04, 0x00, 0xFE, 0x51, 0x0B,
    // data: template AA BB CC DD at 1024
    0x0B, 0x0B, 0x01, 0x00, 0x41, 0x80, 0x08, 0x0B,
    0x04, 0xAA, 0xBB, 0xCC, 0xDD,
};

// ---------------------------------------------------------------------------
// Module B: memory64 (min 1, max 4), i64 TLS globals with a static base
// above 2^32 (__tls_size 64, __tls_align 16, __tls_base 0x1_0000_0400),
// and "probe" () -> i64 = thread.tls_base.
// ---------------------------------------------------------------------------
const tls_b_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7E, 0x03,
    0x02, 0x01, 0x00, 0x05, 0x04, 0x01, 0x05, 0x01,
    0x04, 0x06, 0x15, 0x03, 0x7E, 0x00, 0x42, 0xC0,
    0x00, 0x0B, 0x7E, 0x00, 0x42, 0x10, 0x0B, 0x7E,
    0x00, 0x42, 0x80, 0x88, 0x80, 0x80, 0x10, 0x0B,
    0x07, 0x31, 0x04, 0x05, 0x70, 0x72, 0x6F, 0x62,
    0x65, 0x00, 0x00, 0x0A, 0x5F, 0x5F, 0x74, 0x6C,
    0x73, 0x5F, 0x73, 0x69, 0x7A, 0x65, 0x03, 0x00,
    0x0B, 0x5F, 0x5F, 0x74, 0x6C, 0x73, 0x5F, 0x61,
    0x6C, 0x69, 0x67, 0x6E, 0x03, 0x01, 0x0A, 0x5F,
    0x5F, 0x74, 0x6C, 0x73, 0x5F, 0x62, 0x61, 0x73,
    0x65, 0x03, 0x02, 0x0A, 0x06, 0x01, 0x04, 0x00,
    0xFE, 0x51, 0x0B,
};

// ---------------------------------------------------------------------------
// Module C: memory (min 1), no TLS declaration, "probe" () -> i32 =
// thread.tls_base. The read compiles and yields 0.
// ---------------------------------------------------------------------------
const tls_c_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
    0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01,
    0x07, 0x09, 0x01, 0x05, 0x70, 0x72, 0x6F, 0x62,
    0x65, 0x00, 0x00, 0x0A, 0x06, 0x01, 0x04, 0x00,
    0xFE, 0x51, 0x0B,
};

test "guest TLS AOT - compiled probe reads the static base in the main context" {
    const allocator = std.testing.allocator;

    var mod: module.Module = undefined;
    var aot_mod: module.Module = undefined;
    var run = try aotSetup(allocator, &tls_a_wasm, &tls_a_probe_wasm, &mod, &aot_mod);
    defer run.deinit();
    defer mod.deinit();
    defer aot_mod.deinit();
    run.bind();

    const via_aot = try run.aot_inst.invokeWithContext(&run.vmctx, 0, &.{});
    try std.testing.expectEqual(@as(i64, 1024), via_aot);

    const via_interp = try run.inst.invokeFunctionName(allocator, &run.store, "probe", &.{});
    defer allocator.free(via_interp);
    try std.testing.expectEqual(@as(i32, 1024), via_interp[0].i32);

    // The static block carries the template the data segment placed.
    const data = run.store.mems.items[run.inst.mem_addrs[0]].data;
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC, 0xDD }, data[1024..1028]);
}

test "guest TLS AOT - unbound contexts read 0" {
    const allocator = std.testing.allocator;

    var mod: module.Module = undefined;
    var aot_mod: module.Module = undefined;
    var run = try aotSetup(allocator, &tls_a_probe_wasm, &tls_a_probe_wasm, &mod, &aot_mod);
    defer run.deinit();
    defer mod.deinit();
    defer aot_mod.deinit();
    // No bind(): the default context carries the helper pointer but
    // no store and instance, so the read has nothing to resolve
    // against and yields the unbound value.
    const via_default = try run.aot_inst.invoke(0, &.{});
    try std.testing.expectEqual(@as(i64, 0), via_default);

    const via_ctx = try run.aot_inst.invokeWithContext(&run.vmctx, 0, &.{});
    try std.testing.expectEqual(@as(i64, 0), via_ctx);

    // A hand-built context that never bound a helper pointer reads
    // the same 0 through the emitter's null branch.
    run.vmctx.tls_base_ptr = null;
    const via_null = try run.aot_inst.invokeWithContext(&run.vmctx, 0, &.{});
    try std.testing.expectEqual(@as(i64, 0), via_null);
}

// The gate is the production shape of an AOT call made from inside a
// running interpreter: a worker thread executes interpreted code,
// calls the imported host function, and the host function invokes the
// compiled probe on the worker's own OS thread. The helper behind the
// compiled probe must resolve the worker's thread, exactly as the
// interpreter's own tls_base read in the same worker does.
const GateCtx = struct {
    aot_inst: *aot.AotInstance,
    vmctx: *const aot.VmContext,

    fn gate(
        userdata: ?*anyopaque,
        alloc: std.mem.Allocator,
        store: *zygos.Store,
        args: []const types.Value,
        results: []types.Value,
    ) zygos.errors.WasmError!void {
        _ = alloc;
        _ = store;
        _ = args;
        const self: *@This() = @ptrCast(@alignCast(userdata.?));
        const value = self.aot_inst.invokeWithContext(self.vmctx, 0, &.{}) catch return error.RuntimePanic;
        results[0] = .{ .i32 = @intCast(value) };
    }
};

fn readWord(data: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, data[offset..][0..4], .little);
}

fn readFlag(data: []const u8, offset: usize) u32 {
    const ptr: *const u32 = @ptrCast(@alignCast(data[offset..].ptr));
    return @atomicLoad(u32, ptr, .acquire);
}

test "guest TLS AOT - spawned workers read their own block through compiled code" {
    const allocator = std.testing.allocator;

    var mod = try zygos.parseAndValidate(allocator, &tls_a_wasm);
    defer mod.deinit();
    var aot_mod = try zygos.parseAndValidate(allocator, &tls_a_probe_wasm);
    defer aot_mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var aot_inst = try zygos.compileModule(allocator, &aot_mod);
    defer aot_inst.deinit();

    var gate_ctx = GateCtx{ .aot_inst = &aot_inst, .vmctx = undefined };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const gate_ft = types.FuncType{ .params = &.{}, .results = &.{.i32} };
    const gate_addr = try zygos.vm.createHostFunction(allocator, &store, gate_ft, GateCtx.gate, &gate_ctx);
    try linker.define("env", "gate", .{ .func = gate_addr });

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    // The bound context, built on the store and instance in their
    // final places; the gate reads it through gate_ctx.
    var vmctx = aot_inst.default_vmctx;
    const mem = &store.mems.items[inst.mem_addrs[0]];
    vmctx.memory_base = mem.data.ptr;
    vmctx.memory_size = mem.data.len;
    vmctx.tls_store = @ptrCast(&store);
    vmctx.tls_instance = @ptrCast(inst);
    gate_ctx.vmctx = &vmctx;

    const main_res = try inst.invokeFunctionName(allocator, &store, "main", &.{});
    defer allocator.free(main_res);
    try std.testing.expectEqual(@as(i32, 0), main_res[0].i32);

    const data = store.mems.items[inst.mem_addrs[0]].data;
    var spins: usize = 0;
    while ((readFlag(data, 2080) == 0 or readFlag(data, 2084) == 0) and spins < 50_000_000) : (spins += 1) {
        std.atomic.spinLoopHint();
    }
    try std.testing.expectEqual(@as(u32, 1), readFlag(data, 2080));
    try std.testing.expectEqual(@as(u32, 1), readFlag(data, 2084));

    // The done flags are the workers' last guest writes, but a
    // worker's exit path (including the release of its TLS block)
    // completes only when the thread manager's active count drains
    // to zero; tearing the store down before that races the exiting
    // threads.
    spins = 0;
    while (store.thread_manager.active_count.load(.acquire) != 0 and spins < 50_000_000) : (spins += 1) {
        std.atomic.spinLoopHint();
    }
    try std.testing.expectEqual(@as(i32, 0), store.thread_manager.active_count.load(.acquire));

    // The arena grew to two pages and both blocks carry the template.
    try std.testing.expectEqual(@as(usize, 131072), data.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC, 0xDD }, data[65536..65540]);
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC, 0xDD }, data[65600..65604]);

    // Main context: the static base. Workers: their own blocks, and
    // the value that arrived through the compiled probe equals the
    // value the interpreter read in the same worker.
    try std.testing.expectEqual(@as(u32, 1024), readWord(data, 2096));
    try std.testing.expectEqual(@as(u32, 65536), readWord(data, 2048));
    try std.testing.expectEqual(@as(u32, 65600), readWord(data, 2052));
    try std.testing.expectEqual(@as(u32, 65536), readWord(data, 2064));
    try std.testing.expectEqual(@as(u32, 65600), readWord(data, 2068));
}

test "guest TLS AOT - memory64 probe returns the full 64-bit static base" {
    const allocator = std.testing.allocator;

    var mod: module.Module = undefined;
    var aot_mod: module.Module = undefined;
    var run = try aotSetup(allocator, &tls_b_wasm, &tls_b_wasm, &mod, &aot_mod);
    defer run.deinit();
    defer mod.deinit();
    defer aot_mod.deinit();
    run.bind();

    const via_aot = try run.aot_inst.invokeWithContext(&run.vmctx, 0, &.{});
    try std.testing.expectEqual(@as(i64, 0x1_0000_0400), via_aot);

    const via_interp = try run.inst.invokeFunctionName(allocator, &run.store, "probe", &.{});
    defer allocator.free(via_interp);
    try std.testing.expectEqual(@as(i64, 0x1_0000_0400), via_interp[0].i64);
}

test "guest TLS AOT - module without a TLS declaration compiles and reads 0" {
    const allocator = std.testing.allocator;

    var mod: module.Module = undefined;
    var aot_mod: module.Module = undefined;
    var run = try aotSetup(allocator, &tls_c_wasm, &tls_c_wasm, &mod, &aot_mod);
    defer run.deinit();
    defer mod.deinit();
    defer aot_mod.deinit();
    run.bind();

    const via_aot = try run.aot_inst.invokeWithContext(&run.vmctx, 0, &.{});
    try std.testing.expectEqual(@as(i64, 0), via_aot);

    const via_interp = try run.inst.invokeFunctionName(allocator, &run.store, "probe", &.{});
    defer allocator.free(via_interp);
    try std.testing.expectEqual(@as(i32, 0), via_interp[0].i32);
}
