const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const stack_fx = zygos.stack_switching_fx;

fn validFiberStub() callconv(.c) void {}

test "Assembly Fiber Stack Switching Setup" {
    const allocator = std.testing.allocator;

    var engine = try stack_fx.WasmFxStackEngine.init(allocator);
    defer engine.deinit();

    const entry = @intFromPtr(&validFiberStub);
    const stk = try engine.createContinuation(entry, 42);
    try std.testing.expectEqual(stack_fx.ContinuationState.allocated, stk.state);
    try std.testing.expectEqual(@as(u64, 42), stk.payload_value);
    try std.testing.expect(stk.regs.rsp != 0);
    try std.testing.expectEqual(entry, stk.regs.rip);
}

test "Zero Syscall Callee-Saved Register Preservation" {
    var from_regs: stack_fx.CpuFiberRegisters = .{};
    var to_regs: stack_fx.CpuFiberRegisters = .{
        .rbx = 0xDEADBEEF,
    };
    var test_stack: [16384]u8 align(16) = undefined;
    const Helper = struct {
        var p_from: *stack_fx.CpuFiberRegisters = undefined;
        var p_to: *stack_fx.CpuFiberRegisters = undefined;
        var observed_rbx: u64 = 0;
        fn run() callconv(.c) void {
            if (comptime builtin.cpu.arch == .x86_64) {
                var current_rbx: u64 = undefined;
                asm volatile ("movq %%rbx, %[r]"
                    : [r] "=r" (current_rbx),
                );
                observed_rbx = current_rbx;
            } else {
                observed_rbx = p_to.rbx;
            }
            stack_fx.switchFiberContext(p_to, p_from);
        }
    };
    Helper.p_from = &from_regs;
    Helper.p_to = &to_regs;

    const stack_top = @intFromPtr(&test_stack) + test_stack.len;
    to_regs.rsp = if (comptime builtin.cpu.arch == .x86_64)
        ((stack_top - 64) & ~@as(usize, 15)) - 8
    else
        (stack_top - 64) & ~@as(usize, 15);
    to_regs.rip = @intFromPtr(&Helper.run);

    stack_fx.switchFiberContext(&from_regs, &to_regs);

    try std.testing.expectEqual(@as(u64, 0xDEADBEEF), Helper.observed_rbx);
    try std.testing.expect(from_regs.rsp != 0);
    try std.testing.expect(from_regs.rip != 0);
}

test "Arena-Based Virtual Continuation Stack Allocator" {
    const allocator = std.testing.allocator;

    var arena = try stack_fx.ContinuationArenaAllocator.init(allocator, 16, 32 * 1024);
    defer arena.deinit();

    try std.testing.expectEqual(@as(usize, 16), arena.free_stacks.items.len);

    const stk1 = try arena.allocStack();
    const stk2 = try arena.allocStack();

    try std.testing.expectEqual(@as(usize, 14), arena.free_stacks.items.len);
    try std.testing.expectEqual(stack_fx.ContinuationState.allocated, stk1.state);

    arena.releaseStack(stk1);
    arena.releaseStack(stk2);

    try std.testing.expectEqual(@as(usize, 16), arena.free_stacks.items.len);
}

test "Asynchronous Coroutines & Generator Yielding Sequence" {
    const allocator = std.testing.allocator;

    var engine = try stack_fx.WasmFxStackEngine.init(allocator);
    defer engine.deinit();

    var parent_regs: stack_fx.CpuFiberRegisters = .{};
    const CoroutineHelper = struct {
        var cont_ptr: *stack_fx.ContinuationStack = undefined;
        fn entry() callconv(.c) void {
            stack_fx.WasmFxStackEngine.suspendContinuation(cont_ptr, 10);
            stack_fx.WasmFxStackEngine.suspendContinuation(cont_ptr, 20);
        }
    };
    const continuation = try engine.createContinuation(@intFromPtr(&CoroutineHelper.entry), 100);
    CoroutineHelper.cont_ptr = continuation;

    // Yield 1: Resume continuation, suspends with value 10
    var val = engine.resumeContinuation(continuation, &parent_regs);
    try std.testing.expectEqual(stack_fx.ContinuationState.suspended, continuation.state);
    try std.testing.expectEqual(@as(u64, 10), val);

    // Yield 2: Resume continuation, suspends with value 20
    val = engine.resumeContinuation(continuation, &parent_regs);
    try std.testing.expectEqual(stack_fx.ContinuationState.suspended, continuation.state);
    try std.testing.expectEqual(@as(u64, 20), val);
}

test "Ultra-Low Context Switch Latency Benchmarking" {
    const detailed = stack_fx.FiberSwitchBenchmark.measureSwitchLatencyDetailed();
    const bench_res = stack_fx.FiberSwitchBenchmark.measureSwitchLatencyCycles();

    try std.testing.expect(detailed.raw_cycles_per_switch > 0);
    try std.testing.expect(detailed.cycles_per_switch > 0);
    try std.testing.expect(detailed.cycles_per_switch <= detailed.raw_cycles_per_switch);
    try std.testing.expect(bench_res.cycles_per_switch > 0);
    try std.testing.expect(bench_res.ns_per_switch >= 0.0);

    const c0 = stack_fx.FiberSwitchBenchmark.readHardwareCounter();
    const c1 = stack_fx.FiberSwitchBenchmark.readHardwareCounter();
    try std.testing.expect(c1 >= c0);
}

test "Fast Cooperative JIT-to-JIT Fiber Switch and Latency Benchmark" {
    var from_regs: stack_fx.CpuFiberRegisters = .{};
    var to_regs: stack_fx.CpuFiberRegisters = .{};
    var test_stack: [16384]u8 align(16) = undefined;

    const FastHelper = struct {
        var p_from: *stack_fx.CpuFiberRegisters = undefined;
        var p_to: *stack_fx.CpuFiberRegisters = undefined;
        var entered: bool = false;
        fn run() callconv(.c) void {
            entered = true;
            stack_fx.switchFiberContextFast(p_to, p_from);
        }
    };
    FastHelper.p_from = &from_regs;
    FastHelper.p_to = &to_regs;
    FastHelper.entered = false;

    const stack_top = @intFromPtr(&test_stack) + test_stack.len;
    to_regs.rsp = if (comptime builtin.cpu.arch == .x86_64)
        ((stack_top - 64) & ~@as(usize, 15)) - 8
    else
        (stack_top - 64) & ~@as(usize, 15);
    to_regs.rip = @intFromPtr(&FastHelper.run);

    if (comptime builtin.cpu.arch == .x86_64) {
        // Test fast switch with a naked fiber that does not clobber host RBP in Debug builds
        const NakedFiber = struct {
            fn entry() callconv(.naked) void {
                asm volatile (
                    \\ movq %%rsp, (%%rdx)
                    \\ leaq 1f(%%rip), %%rax
                    \\ movq %%rax, 8(%%rdx)
                    \\ movq (%%rcx), %%rsp
                    \\ jmpq *8(%%rcx)
                    \\ 1:
                    \\ ret
                );
            }
        };
        to_regs.rip = @intFromPtr(&NakedFiber.entry);
        stack_fx.switchFiberContextFast(&from_regs, &to_regs);
        try std.testing.expect(from_regs.rsp != 0);
        try std.testing.expect(from_regs.rip != 0);
        try std.testing.expect(to_regs.rsp != 0);
        try std.testing.expect(to_regs.rip != 0);
    }

    const fast_res = stack_fx.FiberSwitchBenchmark.measureFastJitSwitchLatency();
    std.debug.print(
        "\n[FastJITSwitch] net={d} cycles, raw={d} cycles, overhead={d} cycles, ns={d:.2}\n",
        .{ fast_res.cycles_per_switch, fast_res.raw_cycles_per_switch, fast_res.overhead_cycles_per_switch, fast_res.ns_per_switch },
    );
    try std.testing.expect(fast_res.raw_cycles_per_switch > 0);
    try std.testing.expect(fast_res.cycles_per_switch > 0);
    try std.testing.expect(fast_res.ns_per_switch >= 0.0);
    if (comptime builtin.mode == .fast) {
        try std.testing.expect(fast_res.cycles_per_switch < 12);
    }
}

test "Dynamic Continuation Stack Expansion" {
    const allocator = std.testing.allocator;

    var arena = try stack_fx.ContinuationArenaAllocator.init(allocator, 2, 16 * 1024);
    defer arena.deinit();

    // Allocate 3 stacks (exceeding initial capacity of 2)
    const stk1 = try arena.allocStack();
    const stk2 = try arena.allocStack();
    const stk3 = try arena.allocStack();

    try std.testing.expectEqual(stack_fx.ContinuationState.allocated, stk3.state);

    arena.releaseStack(stk1);
    arena.releaseStack(stk2);
    arena.releaseStack(stk3);

    try std.testing.expectEqual(@as(usize, 3), arena.free_stacks.items.len);
}

test "WasmFxJitEmitter x86_64 and ARM64 Instruction Emission" {
    const allocator = std.testing.allocator;

    var x64_enc = zygos.jit.X64Encoder.init(allocator);
    defer x64_enc.deinit();
    try stack_fx.WasmFxJitEmitter.emitContNewX64(&x64_enc, 12, 3, 10, 11);
    try stack_fx.WasmFxJitEmitter.emitResumeX64(&x64_enc, 0, 3, 12, 10);
    try stack_fx.WasmFxJitEmitter.emitSuspendX64(&x64_enc, 11, 3, 10);
    try stack_fx.WasmFxJitEmitter.emitCompleteX64(&x64_enc, 3, 10);
    try std.testing.expect(x64_enc.code.items.len >= 64);

    var arm_enc = zygos.jit.Arm64Encoder.init(allocator);
    defer arm_enc.deinit();
    try stack_fx.WasmFxJitEmitter.emitContNewArm64(&arm_enc, 20, 19, 20, 21);
    try stack_fx.WasmFxJitEmitter.emitResumeArm64(&arm_enc, 0, 19, 20, 21);
    try stack_fx.WasmFxJitEmitter.emitSuspendArm64(&arm_enc, 21, 19, 20);
    try stack_fx.WasmFxJitEmitter.emitCompleteArm64(&arm_enc, 19, 20);
    try std.testing.expect(arm_enc.code.items.len >= 64);
    try std.testing.expectEqual(@as(usize, 0), arm_enc.code.items.len % 4);
}

test "WasmFxJitEmitter Live Native JIT Execution (cont.new -> resume -> suspend -> complete)" {
    if (builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return;
    if (builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) return;

    const allocator = std.testing.allocator;
    var engine = try stack_fx.WasmFxStackEngine.init(allocator);
    defer engine.deinit();

    var parent_regs: stack_fx.CpuFiberRegisters = .{};
    var cont_slot: u64 = 0;
    var yield1_slot: u64 = 0;

    var cont_mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
    defer cont_mem.deinit();
    var drv_mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
    defer drv_mem.deinit();

    if (comptime builtin.cpu.arch == .x86_64) {
        var cont_enc = zygos.jit.X64Encoder.init(allocator);
        defer cont_enc.deinit();
        try cont_enc.emit(0x53); // push rbx
        try cont_enc.emitMovImm(3, @bitCast(@as(u64, @intFromPtr(&cont_slot))), 64);
        try cont_enc.emitSlice(&[_]u8{ 0x48, 0x8B, 0x1B }); // mov rbx, [rbx]
        try cont_enc.emitMovImm(10, 77, 64);
        try stack_fx.WasmFxJitEmitter.emitSuspendX64(&cont_enc, 11, 3, 10);
        try cont_enc.emitMovImm(10, 99, 64);
        try stack_fx.WasmFxJitEmitter.emitCompleteX64(&cont_enc, 3, 10);
        try cont_enc.emit(0x5B); // pop rbx
        try cont_enc.emit(0xC3); // ret
        _ = try cont_mem.writeCode(cont_enc.code.items);
        try cont_mem.protectAndFlush();

        var drv_enc = zygos.jit.X64Encoder.init(allocator);
        defer drv_enc.deinit();
        try drv_enc.emit(0x53); // push rbx
        try drv_enc.emitSlice(&[_]u8{ 0x41, 0x54 }); // push r12
        try drv_enc.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, 0x08 }); // sub rsp, 8
        try drv_enc.emitMovImm(3, @bitCast(@as(u64, @intFromPtr(&engine))), 64);
        try drv_enc.emitMovImm(10, @bitCast(@as(u64, @intFromPtr(cont_mem.getExecutablePtr()))), 64);
        try drv_enc.emitMovImm(11, 123, 64);
        try stack_fx.WasmFxJitEmitter.emitContNewX64(&drv_enc, 12, 3, 10, 11);
        try drv_enc.emitMovImm(10, @bitCast(@as(u64, @intFromPtr(&cont_slot))), 64);
        try drv_enc.emitSlice(&[_]u8{ 0x4D, 0x89, 0x22 }); // mov [r10], r12
        try drv_enc.emitMovImm(10, @bitCast(@as(u64, @intFromPtr(&parent_regs))), 64);
        try stack_fx.WasmFxJitEmitter.emitResumeX64(&drv_enc, 11, 3, 12, 10);
        try drv_enc.emitMovImm(10, @bitCast(@as(u64, @intFromPtr(&yield1_slot))), 64);
        try drv_enc.emitSlice(&[_]u8{ 0x4D, 0x89, 0x1A }); // mov [r10], r11
        try drv_enc.emitMovImm(10, @bitCast(@as(u64, @intFromPtr(&parent_regs))), 64);
        try stack_fx.WasmFxJitEmitter.emitResumeX64(&drv_enc, 0, 3, 12, 10);
        try drv_enc.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, 0x08 }); // add rsp, 8
        try drv_enc.emitSlice(&[_]u8{ 0x41, 0x5C }); // pop r12
        try drv_enc.emit(0x5B); // pop rbx
        try drv_enc.emit(0xC3); // ret
        _ = try drv_mem.writeCode(drv_enc.code.items);
        try drv_mem.protectAndFlush();
    } else {
        var cont_enc = zygos.jit.Arm64Encoder.init(allocator);
        defer cont_enc.deinit();
        try cont_enc.emitStpPreIndex(29, 30, 31, -2);
        try cont_enc.emitWord(0x910003FD); // mov x29, sp
        try cont_enc.emitMovImm(19, @bitCast(@as(u64, @intFromPtr(&cont_slot))), true);
        try cont_enc.emitLdrOffset(19, 19, 0, true);
        try cont_enc.emitMovImm(20, 77, true);
        try stack_fx.WasmFxJitEmitter.emitSuspendArm64(&cont_enc, 21, 19, 20);
        try cont_enc.emitMovImm(20, 99, true);
        try stack_fx.WasmFxJitEmitter.emitCompleteArm64(&cont_enc, 19, 20);
        try cont_enc.emitLdpPostIndex(29, 30, 31, 2);
        try cont_enc.emitRet();
        _ = try cont_mem.writeCode(cont_enc.getCode());
        try cont_mem.protectAndFlush();

        var drv_enc = zygos.jit.Arm64Encoder.init(allocator);
        defer drv_enc.deinit();
        try drv_enc.emitStpPreIndex(29, 30, 31, -2);
        try drv_enc.emitStpPreIndex(19, 20, 31, -2);
        try drv_enc.emitMovImm(19, @bitCast(@as(u64, @intFromPtr(&engine))), true);
        try drv_enc.emitMovImm(20, @bitCast(@as(u64, @intFromPtr(cont_mem.getExecutablePtr()))), true);
        try drv_enc.emitMovImm(21, 123, true);
        try stack_fx.WasmFxJitEmitter.emitContNewArm64(&drv_enc, 20, 19, 20, 21);
        try drv_enc.emitMovImm(21, @bitCast(@as(u64, @intFromPtr(&cont_slot))), true);
        try drv_enc.emitStrOffset(20, 21, 0, true);
        try drv_enc.emitMovImm(21, @bitCast(@as(u64, @intFromPtr(&parent_regs))), true);
        try stack_fx.WasmFxJitEmitter.emitResumeArm64(&drv_enc, 22, 19, 20, 21);
        try drv_enc.emitMovImm(23, @bitCast(@as(u64, @intFromPtr(&yield1_slot))), true);
        try drv_enc.emitStrOffset(22, 23, 0, true);
        try stack_fx.WasmFxJitEmitter.emitResumeArm64(&drv_enc, 0, 19, 20, 21);
        try drv_enc.emitLdpPostIndex(19, 20, 31, 2);
        try drv_enc.emitLdpPostIndex(29, 30, 31, 2);
        try drv_enc.emitRet();
        _ = try drv_mem.writeCode(drv_enc.getCode());
        try drv_mem.protectAndFlush();
    }

    const DriverFn = *const fn () callconv(.c) u64;
    const driver: DriverFn = @ptrCast(@alignCast(drv_mem.getExecutablePtr()));
    const final_val = driver();

    try std.testing.expectEqual(@as(u64, 77), yield1_slot);
    try std.testing.expectEqual(@as(u64, 99), final_val);
    try std.testing.expect(cont_slot != 0);
    const stk: *stack_fx.ContinuationStack = @ptrFromInt(cont_slot);
    try std.testing.expectEqual(stack_fx.ContinuationState.completed, stk.state);
    engine.arena.releaseStack(stk);
}

test "WasmFX Tier 2 CFG Build and JIT Lowering (0xE0..0xE6)" {
    const allocator = std.testing.allocator;
    const ft = zygos.types.FuncType{ .params = &[_]zygos.types.ValType{.i32}, .results = &[_]zygos.types.ValType{.i32} };
    // cont.new 0, suspend 0, resume 0 (0 handlers), end
    const code = [_]u8{
        0x20, 0x00, // local.get 0
        0xE0, 0x00, // cont.new 0
        0xE2, 0x00, // suspend 0
        0xE3, 0x00, 0x00, // resume 0, 0 handlers
        0xE6, 0x00, 0x00, // switch 0 0
        0x0B, // end
    };
    const body = zygos.module.FuncBody{ .locals = &.{}, .code = &code };
    var cfg = try zygos.jit_impl.buildCfg(allocator, ft, body, false, null, false);
    defer cfg.deinit();

    var reg_map = [_]u8{ 0, 1, 2, 3, 6, 7 };
    var mach = try zygos.jit.instruction_selector.selectInstructionsX64(allocator, &cfg, &reg_map, 0, 1, 0, 0);
    defer mach.deinit();

    var has_cont_new = false;
    var has_suspend = false;
    var has_resume = false;
    var has_switch = false;
    for (mach.items) |mi| {
        if (mi.kind == .wasmfx_cont_new) has_cont_new = true;
        if (mi.kind == .wasmfx_suspend) has_suspend = true;
        if (mi.kind == .wasmfx_resume) has_resume = true;
        if (mi.kind == .wasmfx_switch) has_switch = true;
    }
    try std.testing.expect(has_cont_new);
    try std.testing.expect(has_suspend);
    try std.testing.expect(has_resume);
    try std.testing.expect(has_switch);
}

test "WasmFX lazy engine init propagates allocation failure" {
    // The lazy engine lives in thread-local storage, so the scenario runs
    // on a fresh thread: its slot starts empty no matter what the main
    // thread cached, and the engine installed here dies with the thread.
    const Worker = struct {
        result: anyerror!void = {},

        fn run(self: *@This()) void {
            self.result = scenario();
        }

        fn scenario() !void {
            var dbg = std.heap.DebugAllocator(.{}){};
            const backing = dbg.allocator();

            // Failure on the first allocation (the stack arena) must
            // reach the caller as an error instead of aborting the
            // process, and must leave the engine slot empty.
            var fail_first = std.testing.FailingAllocator.init(backing, .{});
            fail_first.fail_index = 0;
            try std.testing.expectError(error.OutOfMemory, stack_fx.getOrInitWasmFxEngine(fail_first.allocator()));

            // Failure part-way through the stack pool must propagate the
            // same way and release the partially built state.
            var fail_mid = std.testing.FailingAllocator.init(backing, .{});
            fail_mid.fail_index = 16;
            try std.testing.expectError(error.OutOfMemory, stack_fx.getOrInitWasmFxEngine(fail_mid.allocator()));

            // Both failures left the slot empty: a retry with a working
            // allocator initializes, and the next call returns the same
            // cached engine.
            const engine = try stack_fx.getOrInitWasmFxEngine(backing);
            const again = try stack_fx.getOrInitWasmFxEngine(backing);
            try std.testing.expectEqual(engine, again);
            engine.deinit();

            // A null engine handle degrades to the null continuation
            // handle instead of dereferencing the pointer.
            try std.testing.expectEqual(@as(u64, 0), stack_fx.zygosWasmFxContNew(null, 0, 0));

            // Failed and successful initialization alike leave nothing
            // allocated behind.
            try std.testing.expectEqual(.ok, dbg.deinit());
        }
    };

    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    thread.join();
    try worker.result;
}
