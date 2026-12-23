const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const jit = zygos.jit.impl;

// LoongArch 64-bit TLS JIT execution tests: the thread.tls_base
// opcode (0xFE 0x51) compiled on this backend, with the
// thread-discriminant proof (a worker thread's compiled probe
// reads its own TLS block, not the main context's). Split from
// loongarch64_jit_exec_test.zig, whose scalar battery outgrew
// the per-file line ceiling; the setup helpers below are the
// shared dispatcher harness the TLS modules need.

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

const tls_c_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
    0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01,
    0x07, 0x09, 0x01, 0x05, 0x70, 0x72, 0x6F, 0x62,
    0x65, 0x00, 0x00, 0x0A, 0x06, 0x01, 0x04, 0x00,
    0xFE, 0x51, 0x0B,
};

// ---------------------------------------------------------------------------
// Guest TLS (thread.tls_base, 0xFE 0x51) on LoongArch: the probe
// compiles to the jit_tls_base helper, so a worker thread running
// interpreted code that calls back into the compiled probe reads
// its own allocated block, exactly as the interpreter reads it in
// the same worker. Ported from tests/guest_tls_jit_test.zig with
// the architecture gate moved to loongarch64; on this backend the
// worker and main functions stay interpreted (atomics and the
// imported gate are outside the unit's selection), and only the
// probe compiles, which is what the assertions key on.
// ---------------------------------------------------------------------------

const zim_module = zygos.module;
const types = zygos.types;

const DispRun = struct {
    store: zygos.Store,
    inst: *zygos.Instance,
    disp: *jit.JitDispatcher,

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

fn dispatcherSetup(allocator: std.mem.Allocator, wasm: []const u8, mod_out: *zim_module.Module) !DispRun {
    mod_out.* = try zygos.parseAndValidate(allocator, wasm);
    errdefer mod_out.deinit();
    var store = zygos.Store.init(allocator);
    errdefer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const gate_ft = types.FuncType{ .params = &.{}, .results = &.{.i32} };
    const gate_addr = try zygos.vm.createHostFunction(allocator, &store, gate_ft, dummyGate, null);
    try linker.define("env", "gate", .{ .func = gate_addr });
    const inst = try zygos.instantiate(allocator, &store, mod_out, &linker);
    errdefer inst.deinit();
    store.active_instance = inst;
    const disp = try jit.compileModuleJit(allocator, mod_out, false);
    errdefer {
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    disp.attachToStore(&store);
    return .{ .store = store, .inst = inst, .disp = disp };
}

fn isCompiled(disp: *jit.JitDispatcher, func_idx: u32) bool {
    for (disp.compiled_funcs.items) |cf| {
        if (cf.func_idx == func_idx) return true;
    }
    return false;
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

const GateCtx = struct {
    disp: *jit.JitDispatcher,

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

test "LoongArch 64 Native JIT Execution: TLS Workers Read Their Own Block Through Compiled Code" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const allocator = std.testing.allocator;

    var mod = try zygos.parseAndValidate(allocator, &tls_a_wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const disp = try jit.compileModuleJit(allocator, &mod, false);
    defer {
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    // Only the probe (func 1) compiles on this backend: the worker
    // and main functions carry atomics and stay interpreted.
    try std.testing.expect(isCompiled(disp, 1));
    try std.testing.expect(!isCompiled(disp, 2));
    try std.testing.expect(!isCompiled(disp, 3));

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

    spins = 0;
    while (store.thread_manager.active_count.load(.acquire) != 0 and spins < 50_000_000) : (spins += 1) {
        std.atomic.spinLoopHint();
    }
    try std.testing.expectEqual(@as(i32, 0), store.thread_manager.active_count.load(.acquire));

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

test "LoongArch 64 Native JIT Execution: TLS Memory64 Probe Returns the Full 64-Bit Base" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const allocator = std.testing.allocator;

    var mod: zim_module.Module = undefined;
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

test "LoongArch 64 Native JIT Execution: TLS Module Without a Declaration Reads 0" {
    if (comptime builtin.cpu.arch != .loongarch64) return;
    const allocator = std.testing.allocator;

    var mod: zim_module.Module = undefined;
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
