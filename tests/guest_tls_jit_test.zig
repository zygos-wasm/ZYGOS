// Guest TLS in the native JIT tiers: thread.tls_base (0xFE 0x51) is
// selected to a runtime helper (jit_tls_base) instead of falling into the
// default unsupported-opcode path. The helper resolves the calling
// thread's registered block through the same registry the interpreter
// reads, so compiled code and the interpreter agree on every context:
// the main context reads the static base, a spawned worker reads its own
// allocated block, a memory64 module keeps the full 64-bit base, and a
// module without a TLS declaration reads 0.
const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const module = zygos.module;
const types = zygos.types;

const jit = zygos.jit;
const jit_impl = zygos.jit_impl;
const disp_jit = zygos.jit.impl;

// ---------------------------------------------------------------------------
// Dispatcher harness: parse a real wasm binary, instantiate it, compile the
// whole module with compileModuleJit and invoke through the dispatcher.
// ---------------------------------------------------------------------------

const DispRun = struct {
    store: zygos.Store,
    inst: *zygos.Instance,
    disp: *disp_jit.JitDispatcher,

    fn deinit(self: *DispRun, allocator: std.mem.Allocator) void {
        self.disp.detachFromStore(&self.store);
        if (self.disp.decRef()) {
            self.disp.deinit();
            allocator.destroy(self.disp);
        }
        self.inst.deinit();
        self.store.deinit();
    }
};

fn dispatcherSetup(allocator: std.mem.Allocator, wasm: []const u8, mod_out: *module.Module) !DispRun {
    mod_out.* = try zygos.parseAndValidate(allocator, wasm);
    errdefer mod_out.deinit();
    var store = zygos.Store.init(allocator);
    errdefer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    // Module A imports env.gate; defining it for every module keeps the
    // harness uniform (an unused linker entry is inert).
    const gate_ft = types.FuncType{ .params = &.{}, .results = &.{.i32} };
    const gate_addr = try zygos.vm.createHostFunction(allocator, &store, gate_ft, dummyGate, null);
    try linker.define("env", "gate", .{ .func = gate_addr });
    const inst = try zygos.instantiate(allocator, &store, mod_out, &linker);
    errdefer inst.deinit();
    store.active_instance = inst;
    const disp = try disp_jit.compileModuleJit(allocator, mod_out, false);
    errdefer {
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    disp.attachToStore(&store);
    return .{ .store = store, .inst = inst, .disp = disp };
}

/// Whether the dispatcher holds native code for the given function index.
/// Absence means invocations fall back to the interpreter.
fn isCompiled(disp: *disp_jit.JitDispatcher, func_idx: u32) bool {
    for (disp.compiled_funcs.items) |cf| {
        if (cf.func_idx == func_idx) return true;
    }
    return false;
}

fn freeCompilation(allocator: std.mem.Allocator, res: anytype) void {
    allocator.free(res.code);
    jit_impl.freeDeoptMetadata(&res.deopt_metadata);
    res.call_patches.deinit();
    allocator.free(res.exception_table);
}

// ---------------------------------------------------------------------------
// Module A: shared memory (min 1, max 4), the TLS declaration of the
// foundation tests (__tls_size 64, __tls_align 16, __tls_base 1024), a
// template in a data segment, and three defined functions next to the
// imported gate:
//   func 1 "probe"  () -> i32        thread.tls_base
//   func 2 worker   (i32) -> ()      records its interpreted base, then the
//                                    value the host gate returns, then a
//                                    done flag
//   func 3 "main"   () -> i32        records its own base and spawns the
//                                    two workers
// Result slots: interpreted bases at 2048/2052, gate values at 2064/2068,
// done flags at 2080/2084, the main context base at 2096.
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

test "guest TLS JIT - dispatcher runs the compiled probe in the main context" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var mod: module.Module = undefined;
    var run = try dispatcherSetup(allocator, &tls_a_wasm, &mod);
    defer run.deinit(allocator);
    defer mod.deinit();

    // The probe is native code, not an interpreter fallback.
    try std.testing.expect(isCompiled(run.disp, 1));
    const via_jit = try run.disp.invoke(&run.store, 1, &.{});
    try std.testing.expectEqual(@as(i64, 1024), via_jit);

    const via_interp = try run.inst.invokeFunctionName(allocator, &run.store, "probe", &.{});
    defer allocator.free(via_interp);
    try std.testing.expectEqual(@as(i32, 1024), via_interp[0].i32);
}

test "guest TLS JIT - compileFunctionJit tiers carry no deopt metadata for the probe" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var mod = try zygos.parseAndValidate(allocator, &tls_a_wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    // The gate import must resolve for instantiation; the probe never
    // calls it in this test.
    const gate_ft = types.FuncType{ .params = &.{}, .results = &.{.i32} };
    const gate_addr = try zygos.vm.createHostFunction(allocator, &store, gate_ft, dummyGate, null);
    try linker.define("env", "gate", .{ .func = gate_addr });
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const ft = mod.types[0].def.func;
    inline for (.{ .baseline, .optimizing }) |tier| {
        var res = try jit.compileFunctionJit(allocator, ft, mod.codes[0], 1, tier, false, &mod, false);
        defer freeCompilation(allocator, &res);
        try std.testing.expectEqual(@as(usize, 0), res.deopt_metadata.items.len);

        var mem = try jit_impl.JitMemory.alloc(allocator, res.code.len);
        defer mem.deinit();
        _ = try mem.writeCode(res.code);
        try mem.protectAndFlush();
        if (mem.interpreter_fallback) return error.JitInterpreterFallback;

        var ctx = std.mem.zeroes(jit_impl.JitContext);
        ctx.store = &store;
        const fn_ptr: *const fn (*jit_impl.JitContext) callconv(.c) i64 = @ptrCast(@alignCast(mem.ptr));
        try std.testing.expectEqual(@as(i64, 1024), fn_ptr(&ctx));
    }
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

// The gate is the production shape of a JIT call made from inside a
// running interpreter: a worker thread executes interpreted code, calls
// the imported host function, and the host function invokes the compiled
// probe through the dispatcher on the worker's own OS thread. The helper
// behind the compiled probe must resolve the worker's thread, exactly as
// the interpreter's own tls_base read in the same worker does.
//
// With parties > 1 the gate is also a barrier: the first worker to
// arrive waits inside the gate until every party has arrived, so while
// any of them is reading its block through the compiled probe, all of
// them are alive and holding their blocks at the same time. A test that
// wants to assert the workers' blocks are distinct needs that overlap;
// without it, a worker that exits first has its block recycled to the
// next one (the allocator's designed behavior) and any fixed pair of
// addresses is a guess about the schedule, not a fact.
const GateCtx = struct {
    disp: *disp_jit.JitDispatcher,
    parties: u32 = 2,
    arrived: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    barrier_failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn gate(
        userdata: ?*anyopaque,
        alloc: std.mem.Allocator,
        store: *zygos.Store,
        args: []const types.Value,
        results: []types.Value,
    ) zygos.errors.WasmError!void {
        _ = alloc;
        _ = args;
        const self: *@This() = @ptrCast(@alignCast(userdata.?));
        if (self.parties > 1) {
            const seen = self.arrived.fetchAdd(1, .acq_rel) + 1;
            if (seen < self.parties) {
                // Bounded spin, the same shape as the waits in the
                // tests below. Expiry does not deadlock the worker:
                // it records the failure and reads its block anyway,
                // and the host side asserts the barrier held.
                var spins: usize = 0;
                while (self.arrived.load(.acquire) < self.parties and spins < 50_000_000) : (spins += 1) {
                    std.atomic.spinLoopHint();
                }
                if (self.arrived.load(.acquire) < self.parties) {
                    self.barrier_failed.store(true, .release);
                }
            }
        }
        const value = self.disp.invoke(store, 1, &.{}) catch return error.RuntimePanic;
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

test "guest TLS JIT - spawned workers read their own block through compiled code" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var mod = try zygos.parseAndValidate(allocator, &tls_a_wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const disp = try disp_jit.compileModuleJit(allocator, &mod, false);
    defer {
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    try std.testing.expect(isCompiled(disp, 1));

    var gate_ctx = GateCtx{ .disp = disp };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const gate_ft = types.FuncType{ .params = &.{}, .results = &.{.i32} };
    const gate_addr = try zygos.vm.createHostFunction(allocator, &store, gate_ft, GateCtx.gate, &gate_ctx);
    try linker.define("env", "gate", .{ .func = gate_addr });

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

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

    // The done flags are the workers' last guest writes, but a worker's
    // exit path (including the release of its TLS block) completes only
    // when the thread manager's active count drains to zero; tearing
    // the store down before that races the exiting threads.
    spins = 0;
    while (store.thread_manager.active_count.load(.acquire) != 0 and spins < 50_000_000) : (spins += 1) {
        std.atomic.spinLoopHint();
    }
    try std.testing.expectEqual(@as(i32, 0), store.thread_manager.active_count.load(.acquire));

    // The gate barrier held: both workers were inside the gate at the
    // same time, so both blocks were allocated simultaneously.
    try std.testing.expect(!gate_ctx.barrier_failed.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), gate_ctx.arrived.load(.acquire));

    // Main context: the static base.
    try std.testing.expectEqual(@as(u32, 1024), readWord(data, 2096));

    // Per worker: the value that arrived through the compiled probe
    // equals the base the interpreter read in that same worker, and
    // the template is present at that base. No address is presumed:
    // each worker is checked against its own recorded base.
    const base_0 = readWord(data, 2048);
    const base_1 = readWord(data, 2052);
    try std.testing.expectEqual(base_0, readWord(data, 2064));
    try std.testing.expectEqual(base_1, readWord(data, 2068));
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC, 0xDD }, data[base_0..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC, 0xDD }, data[base_1..][0..4]);

    // The blocks are distinct. This is only asserted now, under the
    // barrier: the two workers were alive at the same time, so neither
    // block could have been recycled from the other. Two live blocks
    // of 64 bytes also force the arena to its second page.
    try std.testing.expect(base_0 != base_1);
    try std.testing.expectEqual(@as(usize, 131072), data.len);
}

// ---------------------------------------------------------------------------
// Module A2: module A with a different entry shape. Same memory, TLS
// declaration, template, probe and worker, but "main" has type
// (i32) -> i32 and spawns exactly one worker, with the argument it was
// invoked with. The host can therefore run the two workers strictly
// one after another, draining the thread manager in between: the
// interleaving under which the allocator hands the second worker the
// block the first one released.
// ---------------------------------------------------------------------------
const tls_a2_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x0E, 0x03, 0x60, 0x00, 0x01, 0x7F, 0x60,
    0x01, 0x7F, 0x00, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x02, 0x0C, 0x01, 0x03, 0x65, 0x6E, 0x76, 0x04,
    0x67, 0x61, 0x74, 0x65, 0x00, 0x00, 0x03, 0x04,
    0x03, 0x00, 0x01, 0x02, 0x05, 0x04, 0x01, 0x03,
    0x01, 0x04, 0x06, 0x12, 0x03, 0x7F, 0x00, 0x41,
    0xC0, 0x00, 0x0B, 0x7F, 0x00, 0x41, 0x10, 0x0B,
    0x7F, 0x00, 0x41, 0x80, 0x08, 0x0B, 0x07, 0x38,
    0x05, 0x05, 0x70, 0x72, 0x6F, 0x62, 0x65, 0x00,
    0x01, 0x04, 0x6D, 0x61, 0x69, 0x6E, 0x00, 0x03,
    0x0A, 0x5F, 0x5F, 0x74, 0x6C, 0x73, 0x5F, 0x73,
    0x69, 0x7A, 0x65, 0x03, 0x00, 0x0B, 0x5F, 0x5F,
    0x74, 0x6C, 0x73, 0x5F, 0x61, 0x6C, 0x69, 0x67,
    0x6E, 0x03, 0x01, 0x0A, 0x5F, 0x5F, 0x74, 0x6C,
    0x73, 0x5F, 0x62, 0x61, 0x73, 0x65, 0x03, 0x02,
    0x0A, 0x5A, 0x03, 0x04, 0x00, 0xFE, 0x51, 0x0B,
    0x39, 0x01, 0x01, 0x7F, 0xFE, 0x51, 0x21, 0x01,
    0x41, 0x80, 0x10, 0x20, 0x00, 0x41, 0x04, 0x6C,
    0x6A, 0x20, 0x01, 0xFE, 0x17, 0x02, 0x00, 0x10,
    0x00, 0x21, 0x01, 0x41, 0x90, 0x10, 0x20, 0x00,
    0x41, 0x04, 0x6C, 0x6A, 0x20, 0x01, 0xFE, 0x17,
    0x02, 0x00, 0x41, 0xA0, 0x10, 0x20, 0x00, 0x41,
    0x04, 0x6C, 0x6A, 0x41, 0x01, 0xFE, 0x17, 0x02,
    0x00, 0x0B, 0x19, 0x01, 0x01, 0x7F, 0xFE, 0x51,
    0x21, 0x01, 0x41, 0xB0, 0x10, 0x20, 0x01, 0xFE,
    0x17, 0x02, 0x00, 0x20, 0x00, 0xFE, 0x50, 0x02,
    0x1A, 0x41, 0x00, 0x0B, 0x0B, 0x0B, 0x01, 0x00,
    0x41, 0x80, 0x08, 0x0B, 0x04, 0xAA, 0xBB, 0xCC,
    0xDD,
};

test "guest TLS JIT - workers spawned one at a time read their own block through compiled code" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var mod = try zygos.parseAndValidate(allocator, &tls_a2_wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const disp = try disp_jit.compileModuleJit(allocator, &mod, false);
    defer {
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    try std.testing.expect(isCompiled(disp, 1));

    // One worker in flight at a time: the gate must not wait for a
    // second arrival in this test.
    var gate_ctx = GateCtx{ .disp = disp, .parties = 1 };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const gate_ft = types.FuncType{ .params = &.{}, .results = &.{.i32} };
    const gate_addr = try zygos.vm.createHostFunction(allocator, &store, gate_ft, GateCtx.gate, &gate_ctx);
    try linker.define("env", "gate", .{ .func = gate_addr });

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    // Spawn worker 0 alone and let it exit completely before worker 1
    // is spawned. The allocator is then free to hand worker 1 the
    // block worker 0 released (and does, by design); the assertions
    // only ask that each worker's gate value matches the base that
    // same worker recorded, with the template present at that base.
    // The memory slice is re-read every round: growing the arena can
    // replace the buffer behind it.
    for (0..2) |round| {
        const arg: i32 = @intCast(round);
        const res = try inst.invokeFunctionName(allocator, &store, "main", &.{.{ .i32 = arg }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i32, 0), res[0].i32);

        var spins: usize = 0;
        while (store.thread_manager.active_count.load(.acquire) != 0 and spins < 50_000_000) : (spins += 1) {
            std.atomic.spinLoopHint();
        }
        try std.testing.expectEqual(@as(i32, 0), store.thread_manager.active_count.load(.acquire));

        const data = store.mems.items[inst.mem_addrs[0]].data;
        const base = readWord(data, 2048 + round * 4);
        try std.testing.expect(base != 0);
        try std.testing.expectEqual(@as(u32, 1), readFlag(data, 2080 + round * 4));
        try std.testing.expectEqual(base, readWord(data, 2064 + round * 4));
        try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC, 0xDD }, data[base..][0..4]);
        try std.testing.expectEqual(@as(u32, 1024), readWord(data, 2096));
    }
}

test "guest TLS JIT - memory64 probe returns the full 64-bit static base" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var mod: module.Module = undefined;
    var run = try dispatcherSetup(allocator, &tls_b_wasm, &mod);
    defer run.deinit(allocator);
    defer mod.deinit();

    try std.testing.expect(isCompiled(run.disp, 0));
    const via_jit = try run.disp.invoke(&run.store, 0, &.{});
    try std.testing.expectEqual(@as(i64, 0x1_0000_0400), via_jit);

    const via_interp = try run.inst.invokeFunctionName(allocator, &run.store, "probe", &.{});
    defer allocator.free(via_interp);
    try std.testing.expectEqual(@as(i64, 0x1_0000_0400), via_interp[0].i64);
}

test "guest TLS JIT - module without a TLS declaration compiles and reads 0" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var mod: module.Module = undefined;
    var run = try dispatcherSetup(allocator, &tls_c_wasm, &mod);
    defer run.deinit(allocator);
    defer mod.deinit();

    try std.testing.expect(isCompiled(run.disp, 0));
    const via_jit = try run.disp.invoke(&run.store, 0, &.{});
    try std.testing.expectEqual(@as(i64, 0), via_jit);

    const via_interp = try run.inst.invokeFunctionName(allocator, &run.store, "probe", &.{});
    defer allocator.free(via_interp);
    try std.testing.expectEqual(@as(i32, 0), via_interp[0].i32);
}

test "guest TLS JIT - arm64 and riscv64 selection emits the tls_base helper" {
    const allocator = std.testing.allocator;

    var mod = try zygos.parseAndValidate(allocator, &tls_c_wasm);
    defer mod.deinit();

    const ft = mod.types[0].def.func;
    var cfg = try jit.buildCfg(allocator, ft, mod.codes[0], false, &mod, false);
    defer cfg.deinit();

    const reg_map = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };

    var arm_mach = try jit_impl.selectInstructionsArm64(allocator, &cfg, &reg_map, 0, 0, 0);
    defer arm_mach.deinit();
    var arm_tls: usize = 0;
    var arm_deopt: usize = 0;
    for (arm_mach.items) |mi| {
        switch (mi.kind) {
            .tls_base_helper => arm_tls += 1,
            .deopt_trap => arm_deopt += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), arm_tls);
    try std.testing.expectEqual(@as(usize, 0), arm_deopt);

    var rv_mach = try jit_impl.selectInstructionsRiscV64(allocator, &cfg, &reg_map, 0, 0, 0);
    defer rv_mach.deinit();
    var rv_tls: usize = 0;
    var rv_deopt: usize = 0;
    for (rv_mach.items) |mi| {
        switch (mi.kind) {
            .tls_base_helper => rv_tls += 1,
            .deopt_trap => rv_deopt += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), rv_tls);
    try std.testing.expectEqual(@as(usize, 0), rv_deopt);
}
