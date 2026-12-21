const std = @import("std");
const builtin = @import("builtin");
const telemetry = @import("../debug/telemetry.zig");
const X64Encoder = @import("x86_64/encoder.zig").X64Encoder;
const Arm64Encoder = @import("codegen_arm64.zig").Arm64Encoder;
const stack_switch_fast = @import("stack_switch_fast.zig");

pub const switchFiberContextFast = stack_switch_fast.switchFiberContextFast;

/// CPU Callee-Saved Registers, Floating-Point Control State, and Windows TEB Stack Limits
pub const CpuFiberRegisters = extern struct {
    rsp: u64 = 0, // SP on ARM64
    rip: u64 = 0, // LR / PC on ARM64
    rbx: u64 = 0,
    rbp: u64 = 0,
    r12: u64 = 0,
    r13: u64 = 0,
    r14: u64 = 0,
    r15: u64 = 0,
    rdi: u64 = 0, // Windows x64 extra callee-saved
    rsi: u64 = 0, // Windows x64 extra callee-saved
    r8: u64 = 0,
    r9: u64 = 0,
    r10: u64 = 0,
    r11: u64 = 0,
    fp_regs: [20]u64 = @splat(0), // XMM6..XMM15 (Win64 10x128-bit) / d8..d15 (ARM64)
    mxcsr: u32 = 0x1F80, // IEEE-754 default MXCSR on x86_64
    fp_reserved: u32 = 0,
    fpcr: u64 = 0, // ARM64 Floating-point Control Register
    fpsr: u64 = 0, // ARM64 Floating-point Status Register
    teb_stack_base: u64 = 0, // Win64 TEB gs:[0x08]
    teb_stack_limit: u64 = 0, // Win64 TEB gs:[0x10]
    teb_dealloc_stack: u64 = 0, // Win64 TEB gs:[0x1478]

    comptime {
        if (@offsetOf(CpuFiberRegisters, "rsp") != 0) @compileError("rsp offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "rip") != 8) @compileError("rip offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "rbx") != 16) @compileError("rbx offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "rbp") != 24) @compileError("rbp offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "r12") != 32) @compileError("r12 offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "r13") != 40) @compileError("r13 offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "r14") != 48) @compileError("r14 offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "r15") != 56) @compileError("r15 offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "rdi") != 64) @compileError("rdi offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "rsi") != 72) @compileError("rsi offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "r8") != 80) @compileError("r8 offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "r9") != 88) @compileError("r9 offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "r10") != 96) @compileError("r10 offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "r11") != 104) @compileError("r11 offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "fp_regs") != 112) @compileError("fp_regs offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "mxcsr") != 272) @compileError("mxcsr offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "fpcr") != 280) @compileError("fpcr offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "fpsr") != 288) @compileError("fpsr offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "teb_stack_base") != 296) @compileError("teb_stack_base offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "teb_stack_limit") != 304) @compileError("teb_stack_limit offset mismatch");
        if (@offsetOf(CpuFiberRegisters, "teb_dealloc_stack") != 312) @compileError("teb_dealloc_stack offset mismatch");
    }
};

/// Wasm FX Continuation State Enum
pub const ContinuationState = enum {
    allocated,
    running,
    suspended,
    completed,
};

/// Virtual Continuation Stack Instance
pub const ContinuationStack = struct {
    stack_memory: []u8,
    regs: CpuFiberRegisters = .{},
    state: ContinuationState = .allocated,
    payload_value: u64 = 0,
    parent_regs: ?*CpuFiberRegisters = null,
};

/// Arena-Based Virtual Continuation Stack Allocator
pub const ContinuationArenaAllocator = struct {
    allocator: std.mem.Allocator,
    stack_size: usize,
    arena_memory: []align(16) u8,
    free_stacks: std.ArrayList(*ContinuationStack) = .empty,
    all_stacks: std.ArrayList(*ContinuationStack) = .empty,
    dynamic_memories: std.ArrayList([]align(16) u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, capacity_count: usize, stack_size: usize) !ContinuationArenaAllocator {
        const aligned_stack_size = std.mem.alignForward(usize, @max(stack_size, 4096), 16);
        const total_bytes = capacity_count * aligned_stack_size;
        const arena_memory = try allocator.alignedAlloc(u8, .@"16", total_bytes);
        errdefer allocator.free(arena_memory);
        @memset(arena_memory, 0);

        var free_stacks: std.ArrayList(*ContinuationStack) = .empty;
        errdefer free_stacks.deinit(allocator);

        var all_stacks: std.ArrayList(*ContinuationStack) = .empty;
        errdefer {
            for (all_stacks.items) |stk| {
                allocator.destroy(stk);
            }
            all_stacks.deinit(allocator);
        }

        for (0..capacity_count) |i| {
            const start = i * aligned_stack_size;
            const end = start + aligned_stack_size;
            const stack_obj = try allocator.create(ContinuationStack);
            errdefer allocator.destroy(stack_obj);
            stack_obj.* = .{
                .stack_memory = arena_memory[start..end],
                .state = .allocated,
            };
            try free_stacks.append(allocator, stack_obj);
            try all_stacks.append(allocator, stack_obj);
        }

        return .{
            .allocator = allocator,
            .stack_size = aligned_stack_size,
            .arena_memory = arena_memory,
            .free_stacks = free_stacks,
            .all_stacks = all_stacks,
            .dynamic_memories = .empty,
        };
    }

    pub fn deinit(self: *ContinuationArenaAllocator) void {
        for (self.dynamic_memories.items) |mem| {
            self.allocator.free(mem);
        }
        self.dynamic_memories.deinit(self.allocator);

        for (self.all_stacks.items) |stk| {
            self.allocator.destroy(stk);
        }
        self.all_stacks.deinit(self.allocator);
        self.free_stacks.deinit(self.allocator);
        self.allocator.free(self.arena_memory);
    }

    /// O(1) Allocation of pre-pooled continuation stack
    pub fn allocStack(self: *ContinuationArenaAllocator) !*ContinuationStack {
        if (self.free_stacks.items.len > 0) {
            const stk = self.free_stacks.pop().?;
            stk.state = .allocated;
            stk.payload_value = 0;
            stk.parent_regs = null;
            stk.regs = .{};
            return stk;
        }

        const mem = try self.allocator.alignedAlloc(u8, .@"16", self.stack_size);
        errdefer self.allocator.free(mem);
        @memset(mem, 0);
        try self.dynamic_memories.append(self.allocator, mem);

        const stk = try self.allocator.create(ContinuationStack);
        errdefer self.allocator.destroy(stk);
        stk.* = .{
            .stack_memory = mem,
            .state = .allocated,
        };
        try self.all_stacks.append(self.allocator, stk);
        return stk;
    }

    /// O(1) Recycling of continuation stack back to pool
    pub fn releaseStack(self: *ContinuationArenaAllocator, stack: *ContinuationStack) void {
        stack.state = .completed;
        self.free_stacks.append(self.allocator, stack) catch {};
    }
};

/// High-Performance Assembly Context Switch
pub noinline fn switchFiberContext(from: *CpuFiberRegisters, to: *const CpuFiberRegisters) void {
    if (comptime builtin.cpu.arch == .x86_64) {
        if (comptime builtin.os.tag == .windows) {
            asm volatile (
                \\ movq %%rsp, (%%rcx)
                \\ leaq 1f(%%rip), %%rax
                \\ movq %%rax, 8(%%rcx)
                \\ movq %%rbx, 16(%%rcx)
                \\ movq %%rbp, 24(%%rcx)
                \\ movq %%r12, 32(%%rcx)
                \\ movq %%r13, 40(%%rcx)
                \\ movq %%r14, 48(%%rcx)
                \\ movq %%r15, 56(%%rcx)
                \\ movq %%rdi, 64(%%rcx)
                \\ movq %%rsi, 72(%%rcx)
                \\ movq %%r8, 80(%%rcx)
                \\ movq %%r9, 88(%%rcx)
                \\ movq %%r10, 96(%%rcx)
                \\ movq %%r11, 104(%%rcx)
                \\ movups %%xmm6, 112(%%rcx)
                \\ movups %%xmm7, 128(%%rcx)
                \\ movups %%xmm8, 144(%%rcx)
                \\ movups %%xmm9, 160(%%rcx)
                \\ movups %%xmm10, 176(%%rcx)
                \\ movups %%xmm11, 192(%%rcx)
                \\ movups %%xmm12, 208(%%rcx)
                \\ movups %%xmm13, 224(%%rcx)
                \\ movups %%xmm14, 240(%%rcx)
                \\ movups %%xmm15, 256(%%rcx)
                \\ stmxcsr 272(%%rcx)
                \\ movq %%gs:0x08, %%rax
                \\ movq %%rax, 296(%%rcx)
                \\ movq %%gs:0x10, %%rax
                \\ movq %%rax, 304(%%rcx)
                \\ movq %%gs:0x1478, %%rax
                \\ movq %%rax, 312(%%rcx)
                \\
                \\ movq 296(%%rdx), %%rax
                \\ testq %%rax, %%rax
                \\ jz 2f
                \\ movq %%rax, %%gs:0x08
                \\ movq 304(%%rdx), %%rax
                \\ movq %%rax, %%gs:0x10
                \\ movq 312(%%rdx), %%rax
                \\ movq %%rax, %%gs:0x1478
                \\ 2:
                \\ movq 16(%%rdx), %%rbx
                \\ movq 24(%%rdx), %%rbp
                \\ movq 32(%%rdx), %%r12
                \\ movq 40(%%rdx), %%r13
                \\ movq 48(%%rdx), %%r14
                \\ movq 56(%%rdx), %%r15
                \\ movq 64(%%rdx), %%rdi
                \\ movq 72(%%rdx), %%rsi
                \\ movq 80(%%rdx), %%r8
                \\ movq 88(%%rdx), %%r9
                \\ movq 96(%%rdx), %%r10
                \\ movq 104(%%rdx), %%r11
                \\ movups 112(%%rdx), %%xmm6
                \\ movups 128(%%rdx), %%xmm7
                \\ movups 144(%%rdx), %%xmm8
                \\ movups 160(%%rdx), %%xmm9
                \\ movups 176(%%rdx), %%xmm10
                \\ movups 192(%%rdx), %%xmm11
                \\ movups 208(%%rdx), %%xmm12
                \\ movups 224(%%rdx), %%xmm13
                \\ movups 240(%%rdx), %%xmm14
                \\ movups 256(%%rdx), %%xmm15
                \\ ldmxcsr 272(%%rdx)
                \\ movq (%%rdx), %%rsp
                \\ jmpq *8(%%rdx)
                \\ 1:
                :
                : [from] "{rcx}" (from),
                  [to] "{rdx}" (to),
                : .{ .rax = true, .cc = true, .memory = true });
        } else {
            asm volatile (
                \\ movq %%rsp, (%%rcx)
                \\ leaq 1f(%%rip), %%rax
                \\ movq %%rax, 8(%%rcx)
                \\ movq %%rbx, 16(%%rcx)
                \\ movq %%rbp, 24(%%rcx)
                \\ movq %%r12, 32(%%rcx)
                \\ movq %%r13, 40(%%rcx)
                \\ movq %%r14, 48(%%rcx)
                \\ movq %%r15, 56(%%rcx)
                \\ movq %%rdi, 64(%%rcx)
                \\ movq %%rsi, 72(%%rcx)
                \\ movq %%r8, 80(%%rcx)
                \\ movq %%r9, 88(%%rcx)
                \\ movq %%r10, 96(%%rcx)
                \\ movq %%r11, 104(%%rcx)
                \\ stmxcsr 272(%%rcx)
                \\
                \\ movq 16(%%rdx), %%rbx
                \\ movq 24(%%rdx), %%rbp
                \\ movq 32(%%rdx), %%r12
                \\ movq 40(%%rdx), %%r13
                \\ movq 48(%%rdx), %%r14
                \\ movq 56(%%rdx), %%r15
                \\ movq 64(%%rdx), %%rdi
                \\ movq 72(%%rdx), %%rsi
                \\ movq 80(%%rdx), %%r8
                \\ movq 88(%%rdx), %%r9
                \\ movq 96(%%rdx), %%r10
                \\ movq 104(%%rdx), %%r11
                \\ ldmxcsr 272(%%rdx)
                \\ movq (%%rdx), %%rsp
                \\ jmpq *8(%%rdx)
                \\ 1:
                :
                : [from] "{rcx}" (from),
                  [to] "{rdx}" (to),
                : .{ .rax = true, .cc = true, .memory = true });
        }
    } else if (comptime builtin.cpu.arch == .aarch64) {
        asm volatile (
            \\ mov x9, sp
            \\ str x9, [%[from], #0]
            \\ adr x9, 1f
            \\ str x9, [%[from], #8]
            \\ stp x19, x20, [%[from], #16]
            \\ stp x21, x22, [%[from], #32]
            \\ stp x23, x24, [%[from], #48]
            \\ stp x25, x26, [%[from], #64]
            \\ stp x27, x28, [%[from], #80]
            \\ stp x29, x30, [%[from], #96]
            \\ stp d8, d9, [%[from], #112]
            \\ stp d10, d11, [%[from], #128]
            \\ stp d12, d13, [%[from], #144]
            \\ stp d14, d15, [%[from], #160]
            \\ mrs x9, fpcr
            \\ mrs x10, fpsr
            \\ stp x9, x10, [%[from], #280]
            \\
            \\ ldp x9, x10, [%[to], #280]
            \\ msr fpcr, x9
            \\ msr fpsr, x10
            \\ ldp x19, x20, [%[to], #16]
            \\ ldp x21, x22, [%[to], #32]
            \\ ldp x23, x24, [%[to], #48]
            \\ ldp x25, x26, [%[to], #64]
            \\ ldp x27, x28, [%[to], #80]
            \\ ldp x29, x30, [%[to], #96]
            \\ ldp d8, d9, [%[to], #112]
            \\ ldp d10, d11, [%[to], #128]
            \\ ldp d12, d13, [%[to], #144]
            \\ ldp d14, d15, [%[to], #160]
            \\ ldr x9, [%[to], #0]
            \\ mov sp, x9
            \\ ldr x16, [%[to], #8]
            \\ br x16
            \\ 1:
            :
            : [from] "{x0}" (from),
              [to] "{x1}" (to),
            : .{ .x9 = true, .x10 = true, .x16 = true, .nzcv = true, .memory = true });
    } else {
        @panic("switchFiberContext is not supported on this CPU architecture");
    }
}

/// Wasm FX Stack Switching Engine (Opcodes suspend & resume)
pub const WasmFxStackEngine = struct {
    allocator: std.mem.Allocator,
    arena: ContinuationArenaAllocator,

    pub fn init(allocator: std.mem.Allocator) !WasmFxStackEngine {
        const arena = try ContinuationArenaAllocator.init(allocator, 128, 64 * 1024);
        return .{
            .allocator = allocator,
            .arena = arena,
        };
    }

    pub fn deinit(self: *WasmFxStackEngine) void {
        self.arena.deinit();
    }

    /// Prepares continuation fiber for entry with target function pointer and initial argument
    pub fn createContinuation(self: *WasmFxStackEngine, entry_fn: u64, arg_val: u64) !*ContinuationStack {
        const stk = try self.arena.allocStack();

        const stack_base_low = @intFromPtr(stk.stack_memory.ptr);
        const stack_top = stack_base_low + stk.stack_memory.len;
        const aligned_sp = if (comptime builtin.cpu.arch == .x86_64)
            ((stack_top - 64) & ~@as(usize, 15)) - 8
        else
            (stack_top - 64) & ~@as(usize, 15);

        stk.regs.rsp = aligned_sp;
        stk.regs.rip = entry_fn;
        stk.regs.rdi = arg_val;
        stk.regs.mxcsr = 0x1F80;
        stk.regs.teb_stack_base = stack_top;
        stk.regs.teb_stack_limit = stack_base_low;
        stk.regs.teb_dealloc_stack = stack_base_low;
        stk.payload_value = arg_val;
        stk.state = .allocated;

        return stk;
    }

    /// Wasm FX resume Opcode: Switches control to continuation fiber
    pub noinline fn resumeContinuation(self: *WasmFxStackEngine, continuation: *ContinuationStack, parent_regs: *CpuFiberRegisters) u64 {
        _ = self;
        continuation.state = .running;
        continuation.parent_regs = parent_regs;

        switchFiberContext(parent_regs, &continuation.regs);

        return continuation.payload_value;
    }

    /// Wasm FX resume Opcode passing an explicit resume argument to a suspended continuation
    pub noinline fn resumeContinuationWithArg(self: *WasmFxStackEngine, continuation: *ContinuationStack, parent_regs: *CpuFiberRegisters, arg_val: u64) u64 {
        _ = self;
        continuation.payload_value = arg_val;
        continuation.state = .running;
        continuation.parent_regs = parent_regs;

        switchFiberContext(parent_regs, &continuation.regs);

        return continuation.payload_value;
    }

    /// Wasm FX suspend Opcode: Yields control back to parent continuation handler
    pub noinline fn suspendContinuation(continuation: *ContinuationStack, yield_value: u64) void {
        if (continuation.state != .completed) {
            continuation.state = .suspended;
        }
        continuation.payload_value = yield_value;

        if (continuation.parent_regs) |parent| {
            switchFiberContext(&continuation.regs, parent);
        }
    }

    /// Completes a continuation fiber and returns control to parent handler
    pub noinline fn completeContinuation(continuation: *ContinuationStack, result_value: u64) void {
        continuation.state = .completed;
        continuation.payload_value = result_value;

        if (continuation.parent_regs) |parent| {
            switchFiberContext(&continuation.regs, parent);
        }
    }
};

/// C-ABI runtime bridge for JIT-emitted `cont.new`
pub export fn zygosWasmFxContNew(engine_ptr: ?*WasmFxStackEngine, entry_fn: u64, arg_val: u64) callconv(.c) u64 {
    const engine = engine_ptr orelse return 0;
    const stk = engine.createContinuation(entry_fn, arg_val) catch return 0;
    return @intFromPtr(stk);
}

/// C-ABI runtime bridge for JIT-emitted `resume`
pub export fn zygosWasmFxResume(engine_ptr: *WasmFxStackEngine, cont_ptr_val: u64, parent_regs_ptr: *CpuFiberRegisters) callconv(.c) u64 {
    if (cont_ptr_val == 0) return 0;
    const stk: *ContinuationStack = @ptrFromInt(cont_ptr_val);
    return engine_ptr.resumeContinuation(stk, parent_regs_ptr);
}

/// C-ABI runtime bridge for JIT-emitted `suspend`
pub export fn zygosWasmFxSuspend(cont_ptr_val: u64, yield_val: u64) callconv(.c) u64 {
    if (cont_ptr_val == 0) return 0;
    const stk: *ContinuationStack = @ptrFromInt(cont_ptr_val);
    WasmFxStackEngine.suspendContinuation(stk, yield_val);
    return stk.payload_value;
}

/// C-ABI runtime bridge for JIT-emitted continuation completion
pub export fn zygosWasmFxComplete(cont_ptr_val: u64, result_val: u64) callconv(.c) void {
    if (cont_ptr_val == 0) return;
    const stk: *ContinuationStack = @ptrFromInt(cont_ptr_val);
    WasmFxStackEngine.completeContinuation(stk, result_val);
}

/// C-ABI runtime bridge for releasing a completed continuation back to `ContinuationArenaAllocator`
pub export fn zygosWasmFxRelease(engine_ptr: *WasmFxStackEngine, cont_ptr_val: u64) callconv(.c) void {
    if (cont_ptr_val == 0) return;
    const stk: *ContinuationStack = @ptrFromInt(cont_ptr_val);
    engine_ptr.arena.releaseStack(stk);
}

threadlocal var tls_wasmfx_engine: ?WasmFxStackEngine = null;
threadlocal var tls_wasmfx_host_regs: CpuFiberRegisters = .{};
threadlocal var tls_wasmfx_current_cont: u64 = 0;

/// Returns the thread-local WasmFX engine, initializing it on first use.
/// An initialization failure propagates to the caller and leaves the slot
/// empty, so a later call retries instead of reusing a partial engine.
pub fn getOrInitWasmFxEngine(allocator: std.mem.Allocator) !*WasmFxStackEngine {
    if (tls_wasmfx_engine == null) {
        tls_wasmfx_engine = try WasmFxStackEngine.init(allocator);
    }
    return &tls_wasmfx_engine.?;
}

/// C-ABI bridge for JIT-emitted code that needs the thread-local engine.
/// A null return reports that the engine could not be initialized (the
/// host allocator failed); the bridges consuming the result treat a null
/// engine the same way they treat a null continuation handle.
pub export fn zygosWasmFxGetOrInitEngine() callconv(.c) ?*WasmFxStackEngine {
    return getOrInitWasmFxEngine(std.heap.page_allocator) catch null;
}

pub export fn zygosWasmFxJitContBind(cont_ptr_val: u64, bound_val: u64) callconv(.c) u64 {
    if (cont_ptr_val == 0) return 0;
    const stk: *ContinuationStack = @ptrFromInt(cont_ptr_val);
    stk.payload_value = bound_val;
    return cont_ptr_val;
}

pub export fn zygosWasmFxJitResumeWithTls(cont_ptr_val: u64) callconv(.c) u64 {
    if (cont_ptr_val == 0) return 0;
    const eng = zygosWasmFxGetOrInitEngine() orelse return 0;
    const prev = tls_wasmfx_current_cont;
    tls_wasmfx_current_cont = cont_ptr_val;
    defer tls_wasmfx_current_cont = prev;
    return zygosWasmFxResume(eng, cont_ptr_val, &tls_wasmfx_host_regs);
}

pub export fn zygosWasmFxJitSuspendTls(yield_val: u64) callconv(.c) u64 {
    const cur = tls_wasmfx_current_cont;
    if (cur == 0) return yield_val;
    return zygosWasmFxSuspend(cur, yield_val);
}

pub export fn zygosWasmFxJitSwitch(cont_ptr_val: u64, arg_val: u64) callconv(.c) u64 {
    if (cont_ptr_val == 0) return 0;
    const eng = zygosWasmFxGetOrInitEngine() orelse return 0;
    const stk: *ContinuationStack = @ptrFromInt(cont_ptr_val);
    const prev = tls_wasmfx_current_cont;
    tls_wasmfx_current_cont = cont_ptr_val;
    defer tls_wasmfx_current_cont = prev;
    return eng.resumeContinuationWithArg(stk, &tls_wasmfx_host_regs, arg_val);
}

/// Native x86_64 and ARM64 JIT Code Emitter for WasmFX (`cont.new`, `suspend`, `resume`, `complete`)
pub const WasmFxJitEmitter = struct {
    fn emitPushX64(enc: *X64Encoder, reg: u8) !void {
        if (reg >= 8) try enc.emit(0x41);
        try enc.emit(0x50 + (reg & 7));
    }

    fn emitPopX64(enc: *X64Encoder, reg: u8) !void {
        if (reg >= 8) try enc.emit(0x41);
        try enc.emit(0x58 + (reg & 7));
    }

    fn emitCallHelperX64(enc: *X64Encoder, dst_reg: ?u8, fn_addr: usize, args: []const u8) !void {
        // Save frame and establish 16-byte stack alignment independent of incoming RSP
        try emitPushX64(enc, 5); // push rbp
        try enc.emitSlice(&[_]u8{ 0x48, 0x89, 0xE5 }); // mov rbp, rsp
        try enc.emitSlice(&[_]u8{ 0x48, 0x83, 0xE4, 0xF0 }); // and rsp, -16

        // Stage arguments via stack to eliminate register-aliasing hazards
        var i: usize = args.len;
        while (i > 0) {
            i -= 1;
            try emitPushX64(enc, args[i]);
        }
        const abi_regs = if (comptime builtin.os.tag == .windows)
            [_]u8{ 1, 2, 8, 9 } // RCX, RDX, R8, R9
        else
            [_]u8{ 7, 6, 2, 1 }; // RDI, RSI, RDX, RCX
        for (0..args.len) |idx| {
            try emitPopX64(enc, abi_regs[idx]);
        }

        if (comptime builtin.os.tag == .windows) {
            try enc.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, 0x20 }); // 32B Win64 shadow space
        }
        try enc.emitMovImm(0, @bitCast(@as(u64, fn_addr)), 64); // mov rax, fn_addr
        try enc.emitSlice(&[_]u8{ 0xFF, 0xD0 }); // call rax
        try enc.emitSlice(&[_]u8{ 0x48, 0x89, 0xEC }); // mov rsp, rbp
        try emitPopX64(enc, 5); // pop rbp
        if (dst_reg) |rd| {
            if (rd != 0) try enc.emitMovRegReg(rd, 0, 64);
        }
    }

    fn emitCallHelperArm64(enc: *Arm64Encoder, dst_reg: ?u5, fn_addr: usize, args: []const u5) !void {
        try enc.emitStpPreIndex(29, 30, 31, -2); // STP X29, X30, [SP, #-16]!
        try enc.emitWord(0x910003FD); // MOV X29, SP
        try enc.emitWord(0xD10083FF); // SUB SP, SP, #32 (16B aligned staging buffer)
        for (args, 0..) |reg, idx| {
            try enc.emitStrOffset(reg, 31, @intCast(idx * 8), true);
        }
        for (0..args.len) |idx| {
            try enc.emitLdrOffset(@intCast(idx), 31, @intCast(idx * 8), true);
        }
        try enc.emitWord(0x910083FF); // ADD SP, SP, #32
        try enc.emitMovImm(17, @bitCast(@as(u64, fn_addr)), true);
        try enc.emitBlr(17);
        try enc.emitWord(0x910003BF); // MOV SP, X29
        try enc.emitLdpPostIndex(29, 30, 31, 2); // LDP X29, X30, [SP], #16
        if (dst_reg) |rd| {
            if (rd != 0) try enc.emitMovReg(rd, 0, true);
        }
    }

    pub fn emitContNewX64(enc: *X64Encoder, dst_reg: u8, engine_reg: u8, entry_reg: u8, arg_reg: u8) !void {
        try emitCallHelperX64(enc, dst_reg, @intFromPtr(&zygosWasmFxContNew), &[_]u8{ engine_reg, entry_reg, arg_reg });
    }

    pub fn emitResumeX64(enc: *X64Encoder, dst_reg: u8, engine_reg: u8, cont_reg: u8, parent_regs_reg: u8) !void {
        try emitCallHelperX64(enc, dst_reg, @intFromPtr(&zygosWasmFxResume), &[_]u8{ engine_reg, cont_reg, parent_regs_reg });
    }

    pub fn emitSuspendX64(enc: *X64Encoder, dst_reg: u8, cont_reg: u8, yield_reg: u8) !void {
        try emitCallHelperX64(enc, dst_reg, @intFromPtr(&zygosWasmFxSuspend), &[_]u8{ cont_reg, yield_reg });
    }

    pub fn emitCompleteX64(enc: *X64Encoder, cont_reg: u8, result_reg: u8) !void {
        try emitCallHelperX64(enc, null, @intFromPtr(&zygosWasmFxComplete), &[_]u8{ cont_reg, result_reg });
    }

    pub fn emitContNewArm64(enc: *Arm64Encoder, dst_reg: u5, engine_reg: u5, entry_reg: u5, arg_reg: u5) !void {
        try emitCallHelperArm64(enc, dst_reg, @intFromPtr(&zygosWasmFxContNew), &[_]u5{ engine_reg, entry_reg, arg_reg });
    }

    pub fn emitResumeArm64(enc: *Arm64Encoder, dst_reg: u5, engine_reg: u5, cont_reg: u5, parent_regs_reg: u5) !void {
        try emitCallHelperArm64(enc, dst_reg, @intFromPtr(&zygosWasmFxResume), &[_]u5{ engine_reg, cont_reg, parent_regs_reg });
    }

    pub fn emitSuspendArm64(enc: *Arm64Encoder, dst_reg: u5, cont_reg: u5, yield_reg: u5) !void {
        try emitCallHelperArm64(enc, dst_reg, @intFromPtr(&zygosWasmFxSuspend), &[_]u5{ cont_reg, yield_reg });
    }

    pub fn emitCompleteArm64(enc: *Arm64Encoder, cont_reg: u5, result_reg: u5) !void {
        try emitCallHelperArm64(enc, null, @intFromPtr(&zygosWasmFxComplete), &[_]u5{ cont_reg, result_reg });
    }
};

/// Fiber Context Switch Performance Benchmarking
pub const FiberSwitchBenchmark = struct {
    var bench_host_regs: CpuFiberRegisters = .{};
    var bench_fiber_regs: CpuFiberRegisters = .{};
    var fiber_stack: [16384]u8 align(16) = undefined;

    fn benchmarkFiberLoop() callconv(.c) void {
        while (true) {
            switchFiberContext(&bench_fiber_regs, &bench_host_regs);
        }
    }

    noinline fn noopSwitchStub(from: *CpuFiberRegisters, to: *const CpuFiberRegisters) void {
        if (comptime builtin.cpu.arch == .x86_64) {
            asm volatile (""
                :
                : [from] "{rcx}" (from),
                  [to] "{rdx}" (to),
                : .{ .memory = true });
        } else if (comptime builtin.cpu.arch == .aarch64) {
            asm volatile (""
                :
                : [from] "{x0}" (from),
                  [to] "{x1}" (to),
                : .{ .memory = true });
        } else {
            std.mem.doNotOptimizeAway(from);
            std.mem.doNotOptimizeAway(to);
        }
    }

    pub inline fn readHardwareCounter() u64 {
        if (comptime builtin.cpu.arch == .x86_64) {
            var low: u32 = undefined;
            var high: u32 = undefined;
            asm volatile (
                \\ lfence
                \\ rdtsc
                : [eax] "={eax}" (low),
                  [edx] "={edx}" (high),
            );
            return (@as(u64, high) << 32) | @as(u64, low);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            return asm volatile (
                \\ isb
                \\ mrs %[ret], cntvct_el0
                : [ret] "=r" (-> u64),
            );
        } else if (comptime builtin.cpu.arch == .riscv64) {
            return asm volatile (
                \\ fence rw, rw
                \\ rdtime %[ret]
                : [ret] "=r" (-> u64),
            );
        } else {
            return @as(u64, @intCast(telemetry.getNsTimestamp()));
        }
    }

    pub inline fn counterFrequencyHz() u64 {
        if (comptime builtin.cpu.arch == .aarch64) {
            return asm volatile ("mrs %[ret], cntfrq_el0"
                : [ret] "=r" (-> u64),
            );
        }
        return 0;
    }

    pub const BenchmarkResult = struct {
        cycles_per_switch: u64,
        raw_cycles_per_switch: u64,
        overhead_cycles_per_switch: u64,
        ns_per_switch: f64,
    };

    /// Measures single context switch latency with serialized hardware counters and call/loop calibration.
    pub fn measureSwitchLatencyDetailed() BenchmarkResult {
        const iterations: u64 = 100_000;
        const warmup_iterations: u64 = 2_000;
        const total_switches = iterations * 2;

        const stack_low = @intFromPtr(&fiber_stack);
        const stack_top = stack_low + fiber_stack.len;
        const aligned_sp = if (comptime builtin.cpu.arch == .x86_64)
            ((stack_top - 64) & ~@as(usize, 15)) - 8
        else
            (stack_top - 64) & ~@as(usize, 15);

        bench_fiber_regs = .{
            .rsp = aligned_sp,
            .rip = @intFromPtr(&benchmarkFiberLoop),
            .teb_stack_base = stack_top,
            .teb_stack_limit = stack_low,
            .teb_dealloc_stack = stack_low,
        };
        bench_host_regs = .{};

        var w: u64 = 0;
        while (w < warmup_iterations) : (w += 1) {
            noopSwitchStub(&bench_host_regs, &bench_fiber_regs);
            noopSwitchStub(&bench_fiber_regs, &bench_host_regs);
        }
        w = 0;
        while (w < warmup_iterations) : (w += 1) {
            switchFiberContext(&bench_host_regs, &bench_fiber_regs);
        }

        const cal_c_start = readHardwareCounter();
        var i: u64 = 0;
        while (i < iterations) : (i += 1) {
            noopSwitchStub(&bench_host_regs, &bench_fiber_regs);
            noopSwitchStub(&bench_fiber_regs, &bench_host_regs);
        }
        const cal_c_end = readHardwareCounter();
        const cal_cycles = if (cal_c_end > cal_c_start) cal_c_end - cal_c_start else 0;

        const c_start = readHardwareCounter();
        i = 0;
        while (i < iterations) : (i += 1) {
            switchFiberContext(&bench_host_regs, &bench_fiber_regs);
        }
        const c_end = readHardwareCounter();
        const raw_cycles = if (c_end > c_start) c_end - c_start else 1;

        const net_cycles = if (raw_cycles > cal_cycles) raw_cycles - cal_cycles else raw_cycles;

        const cal_t_start = telemetry.getNsTimestamp();
        i = 0;
        while (i < iterations) : (i += 1) {
            noopSwitchStub(&bench_host_regs, &bench_fiber_regs);
            noopSwitchStub(&bench_fiber_regs, &bench_host_regs);
        }
        const cal_t_end = telemetry.getNsTimestamp();
        const cal_ns = if (cal_t_end > cal_t_start) cal_t_end - cal_t_start else 0;

        const t_start = telemetry.getNsTimestamp();
        i = 0;
        while (i < iterations) : (i += 1) {
            switchFiberContext(&bench_host_regs, &bench_fiber_regs);
        }
        const t_end = telemetry.getNsTimestamp();
        const raw_ns = if (t_end > t_start) t_end - t_start else 1;

        const net_ns = if (raw_ns > cal_ns) raw_ns - cal_ns else raw_ns;

        return .{
            .cycles_per_switch = @max(1, net_cycles / total_switches),
            .raw_cycles_per_switch = @max(1, raw_cycles / total_switches),
            .overhead_cycles_per_switch = cal_cycles / total_switches,
            .ns_per_switch = @as(f64, @floatFromInt(net_ns)) / @as(f64, @floatFromInt(total_switches)),
        };
    }

    /// Measures single context switch latency in calibrated hardware counter ticks/cycles and nanoseconds
    pub fn measureSwitchLatencyCycles() struct { cycles_per_switch: u64, ns_per_switch: f64 } {
        const res = measureSwitchLatencyDetailed();
        return .{
            .cycles_per_switch = res.cycles_per_switch,
            .ns_per_switch = res.ns_per_switch,
        };
    }

    /// Measures cooperative JIT-to-JIT fast fiber switch latency with serialized hardware counters and noop calibration.
    pub fn measureFastJitSwitchLatency() BenchmarkResult {
        return stack_switch_fast.measureFastJitSwitchLatency(&bench_host_regs, &bench_fiber_regs, &fiber_stack);
    }
};
