const std = @import("std");
const builtin = @import("builtin");
const types = @import("../types.zig");
const vm_module = @import("../vm.zig");
const Value = types.Value;
const WasmError = @import("../errors.zig").WasmError;
const Interpreter = vm_module.Interpreter;

pub const FiberContext = extern struct {
    rsp: u64 = 0,
    rip: u64 = 0,
    rbx: u64 = 0,
    rbp: u64 = 0,
    r12: u64 = 0,
    r13: u64 = 0,
    r14: u64 = 0,
    r15: u64 = 0,
    rdi: u64 = 0,
    rsi: u64 = 0,
    x19: u64 = 0,
    x20: u64 = 0,
    x21: u64 = 0,
    x22: u64 = 0,
    x23: u64 = 0,
    x24: u64 = 0,
    x25: u64 = 0,
    x26: u64 = 0,
    x27: u64 = 0,
    x28: u64 = 0,
    x29: u64 = 0,
    x30: u64 = 0,
    r8: u64 = 0,
    r9: u64 = 0,
    r10: u64 = 0,
    r11: u64 = 0,
    simd: [10]u128 align(16) = @splat(0),
    mxcsr: u32 = 0x1F80,
    fp_reserved: u32 = 0,
    fpcr: u64 = 0,
    fpsr: u64 = 0,
    teb_stack_base: u64 = 0,
    teb_stack_limit: u64 = 0,
    teb_dealloc_stack: u64 = 0,

    comptime {
        if (@offsetOf(FiberContext, "rsp") != 0) @compileError("FiberContext.rsp offset mismatch");
        if (@offsetOf(FiberContext, "rip") != 8) @compileError("FiberContext.rip offset mismatch");
        if (@offsetOf(FiberContext, "rdi") != 64) @compileError("FiberContext.rdi offset mismatch");
        if (@offsetOf(FiberContext, "x19") != 80) @compileError("FiberContext.x19 offset mismatch");
        if (@offsetOf(FiberContext, "r8") != 176) @compileError("FiberContext.r8 offset mismatch");
        if (@offsetOf(FiberContext, "simd") != 208) @compileError("FiberContext.simd offset mismatch");
        if (@offsetOf(FiberContext, "mxcsr") != 368) @compileError("FiberContext.mxcsr offset mismatch");
        if (@offsetOf(FiberContext, "fpcr") != 376) @compileError("FiberContext.fpcr offset mismatch");
        if (@offsetOf(FiberContext, "fpsr") != 384) @compileError("FiberContext.fpsr offset mismatch");
        if (@offsetOf(FiberContext, "teb_stack_base") != 392) @compileError("FiberContext.teb_stack_base offset mismatch");
        if (@offsetOf(FiberContext, "teb_stack_limit") != 400) @compileError("FiberContext.teb_stack_limit offset mismatch");
        if (@offsetOf(FiberContext, "teb_dealloc_stack") != 408) @compileError("FiberContext.teb_dealloc_stack offset mismatch");
    }
};

pub noinline fn switchNativeContext(from: *FiberContext, to: *const FiberContext) void {
    if (comptime builtin.cpu.arch == .x86_64) {
        var from_reg: *FiberContext = from;
        var to_reg: *const FiberContext = to;
        const win_save = if (comptime builtin.os.tag == .windows)
            \\ movdqu %%xmm6, 208(%%rcx)
            \\ movdqu %%xmm7, 224(%%rcx)
            \\ movdqu %%xmm8, 240(%%rcx)
            \\ movdqu %%xmm9, 256(%%rcx)
            \\ movdqu %%xmm10, 272(%%rcx)
            \\ movdqu %%xmm11, 288(%%rcx)
            \\ movdqu %%xmm12, 304(%%rcx)
            \\ movdqu %%xmm13, 320(%%rcx)
            \\ movdqu %%xmm14, 336(%%rcx)
            \\ movdqu %%xmm15, 352(%%rcx)
            \\ movq %%gs:0x08, %%rax
            \\ movq %%rax, 392(%%rcx)
            \\ movq %%gs:0x10, %%rax
            \\ movq %%rax, 400(%%rcx)
            \\ movq %%gs:0x1478, %%rax
            \\ movq %%rax, 408(%%rcx)
            \\
        else
            "";
        const win_restore = if (comptime builtin.os.tag == .windows)
            \\ movq 392(%%rdx), %%rax
            \\ testq %%rax, %%rax
            \\ jz 2f
            \\ movq %%rax, %%gs:0x08
            \\ movq 400(%%rdx), %%rax
            \\ movq %%rax, %%gs:0x10
            \\ movq 408(%%rdx), %%rax
            \\ movq %%rax, %%gs:0x1478
            \\ 2:
            \\ movdqu 208(%%rdx), %%xmm6
            \\ movdqu 224(%%rdx), %%xmm7
            \\ movdqu 240(%%rdx), %%xmm8
            \\ movdqu 256(%%rdx), %%xmm9
            \\ movdqu 272(%%rdx), %%xmm10
            \\ movdqu 288(%%rdx), %%xmm11
            \\ movdqu 304(%%rdx), %%xmm12
            \\ movdqu 320(%%rdx), %%xmm13
            \\ movdqu 336(%%rdx), %%xmm14
            \\ movdqu 352(%%rdx), %%xmm15
            \\
        else
            "";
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
            \\ movq %%r8, 176(%%rcx)
            \\ movq %%r9, 184(%%rcx)
            \\ movq %%r10, 192(%%rcx)
            \\ movq %%r11, 200(%%rcx)
            \\ stmxcsr 368(%%rcx)
            \\
        ++ win_save ++
            \\ movq 16(%%rdx), %%rbx
            \\ movq 24(%%rdx), %%rbp
            \\ movq 32(%%rdx), %%r12
            \\ movq 40(%%rdx), %%r13
            \\ movq 48(%%rdx), %%r14
            \\ movq 56(%%rdx), %%r15
            \\ movq 64(%%rdx), %%rdi
            \\ movq 72(%%rdx), %%rsi
            \\ movq 176(%%rdx), %%r8
            \\ movq 184(%%rdx), %%r9
            \\ movq 192(%%rdx), %%r10
            \\ movq 200(%%rdx), %%r11
            \\ ldmxcsr 368(%%rdx)
            \\
        ++ win_restore ++
            \\ movq (%%rdx), %%rsp
            \\ jmpq *8(%%rdx)
            \\ 1:
            : [from_out] "={rcx}" (from_reg),
              [to_out] "={rdx}" (to_reg),
            : [from] "{rcx}" (from_reg),
              [to] "{rdx}" (to_reg),
            : .{ .rax = true, .cc = true, .memory = true });
    } else if (comptime builtin.cpu.arch == .aarch64) {
        var from_reg: *FiberContext = from;
        var to_reg: *const FiberContext = to;
        asm volatile (
            \\ mov x9, sp
            \\ str x9, [%[from], #0]
            \\ adr x9, 1f
            \\ str x9, [%[from], #8]
            \\ stp x19, x20, [%[from], #80]
            \\ stp x21, x22, [%[from], #96]
            \\ stp x23, x24, [%[from], #112]
            \\ stp x25, x26, [%[from], #128]
            \\ stp x27, x28, [%[from], #144]
            \\ stp x29, x30, [%[from], #160]
            \\ stp d8, d9, [%[from], #208]
            \\ stp d10, d11, [%[from], #224]
            \\ stp d12, d13, [%[from], #240]
            \\ stp d14, d15, [%[from], #256]
            \\ mrs x9, fpcr
            \\ mrs x10, fpsr
            \\ stp x9, x10, [%[from], #376]
            \\
            \\ ldp x9, x10, [%[to], #376]
            \\ msr fpcr, x9
            \\ msr fpsr, x10
            \\ ldp x19, x20, [%[to], #80]
            \\ ldp x21, x22, [%[to], #96]
            \\ ldp x23, x24, [%[to], #112]
            \\ ldp x25, x26, [%[to], #128]
            \\ ldp x27, x28, [%[to], #144]
            \\ ldp x29, x30, [%[to], #160]
            \\ ldp d8, d9, [%[to], #208]
            \\ ldp d10, d11, [%[to], #224]
            \\ ldp d12, d13, [%[to], #240]
            \\ ldp d14, d15, [%[to], #256]
            \\ ldr x0, [%[to], #64]
            \\ ldr x9, [%[to], #0]
            \\ mov sp, x9
            \\ ldr x9, [%[to], #8]
            \\ br x9
            \\ 1:
            : [from_out] "={x2}" (from_reg),
              [to_out] "={x1}" (to_reg),
            : [from] "{x2}" (from_reg),
              [to] "{x1}" (to_reg),
            : .{ .x0 = true, .x9 = true, .x10 = true, .nzcv = true, .memory = true });
    }
}

pub const windows = struct {
    pub extern "kernel32" fn ConvertThreadToFiber(lpParameter: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn CreateFiber(dwStackSize: usize, lpStartAddress: *const fn (?*anyopaque) callconv(.winapi) void, lpParameter: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn SwitchToFiber(lpFiber: *anyopaque) callconv(.winapi) void;
    pub extern "kernel32" fn DeleteFiber(lpFiber: *anyopaque) callconv(.winapi) void;
    pub extern "kernel32" fn IsThreadAFiber() callconv(.winapi) i32;
};

pub fn getCurrentFiber() ?*anyopaque {
    if (comptime builtin.os.tag == .windows) {
        if (comptime builtin.cpu.arch == .x86_64) {
            return @ptrFromInt(asm ("mov %%gs:0x20, %[ret]"
                : [ret] "=r" (-> u64),
            ));
        } else if (comptime builtin.cpu.arch == .aarch64) {
            return @ptrFromInt(asm ("ldr %[ret], [x18, #0x20]"
                : [ret] "=r" (-> u64),
            ));
        }
    }
    return null;
}

pub const ContinuationState = enum {
    created,
    suspended,
    returned,
};

pub const Continuation = struct {
    ct_idx: u32,
    interpreter: *Interpreter,
    state: ContinuationState = .created,
    func_addr: u32,
    bound_count: usize = 0,
    suspend_tag: u32 = 0,
    suspend_values: []Value = &.{},
    is_suspend_values_allocated: bool = false,
    allocator: std.mem.Allocator,
    fiber: ?*anyopaque = null,
    main_fiber: ?*anyopaque = null,
    stack_memory: []u8 = &.{},
    is_stack_allocated: bool = false,
    is_interpreter_allocated: bool = false,
    context: FiberContext = .{},
    parent_context: FiberContext = .{},
    main_context: ?*FiberContext = null,

    pub fn deinit(self: *Continuation) void {
        if (comptime builtin.os.tag == .windows) {
            if (self.fiber) |f| {
                windows.DeleteFiber(f);
            }
        }
        if (self.is_interpreter_allocated) {
            self.interpreter.deinit();
            self.allocator.destroy(self.interpreter);
        }
        if (self.is_stack_allocated and self.stack_memory.len > 0) {
            self.allocator.free(self.stack_memory);
        }
        if (self.is_suspend_values_allocated and self.suspend_values.len > 0) {
            self.allocator.free(self.suspend_values);
        }
    }

    pub fn initPosixFiber(self: *Continuation) !void {
        try self.ensureStackCapacity(1024 * 1024);
        const stack_top = @intFromPtr(self.stack_memory.ptr) + self.stack_memory.len;
        const aligned_sp = if (comptime builtin.cpu.arch == .x86_64)
            ((stack_top - 64) & ~@as(usize, 15)) - 8
        else
            (stack_top - 64) & ~@as(usize, 15);
        self.context = .{
            .rsp = aligned_sp,
            .rip = @intFromPtr(&posixFiberEntryPoint),
            .rbp = 0,
            .rdi = @intFromPtr(self),
            .mxcsr = 0x1F80,
        };
    }

    /// Grows stack allocation if needed to meet required capacity, preserving descending stack frames.
    pub fn ensureStackCapacity(self: *Continuation, required_bytes: usize) !void {
        if (self.stack_memory.len >= required_bytes) return;
        const old_len = self.stack_memory.len;
        const new_size = @max(required_bytes, if (old_len == 0) 4096 else old_len * 2);
        const new_mem = try self.allocator.alloc(u8, new_size);
        @memset(new_mem, 0);
        if (self.is_stack_allocated and old_len > 0) {
            const old_start = @intFromPtr(self.stack_memory.ptr);
            const old_end = old_start + old_len;
            const new_start = @intFromPtr(new_mem.ptr);
            const new_end = new_start + new_size;
            // Host stacks grow downward: preserve active tail at the top of the new buffer.
            @memcpy(new_mem[new_size - old_len .. new_size], self.stack_memory);
            if (self.context.rsp >= old_start and self.context.rsp <= old_end) {
                self.context.rsp = new_end - (old_end - self.context.rsp);
            }
            if (self.context.rbp >= old_start and self.context.rbp <= old_end) {
                self.context.rbp = new_end - (old_end - self.context.rbp);
            }
            if (self.context.x29 >= old_start and self.context.x29 <= old_end) {
                self.context.x29 = new_end - (old_end - self.context.x29);
            }
            self.allocator.free(self.stack_memory);
        } else if (old_len > 0) {
            // Unowned slice replaced by owned allocation.
            @memcpy(new_mem[new_size - old_len .. new_size], self.stack_memory);
        }
        self.stack_memory = new_mem;
        self.is_stack_allocated = true;
    }
};

pub fn fiberEntryPoint(parameter: ?*anyopaque) callconv(.winapi) void {
    const cont: *Continuation = @ptrCast(@alignCast(parameter orelse return));
    const wasm_func = switch (cont.interpreter.store.funcs.items[cont.func_addr]) {
        .wasm => |w| w,
        .host => {
            cont.interpreter.last_error = error.ValidationError;
            cont.state = .returned;
            if (cont.main_fiber) |main| {
                windows.SwitchToFiber(main);
            }
            return;
        },
    };
    const sig = switch (cont.interpreter.frame_stack.frames.items[0].module_instance.types[cont.ct_idx].def) {
        .func => |f| f,
        else => {
            cont.interpreter.last_error = error.ValidationError;
            cont.state = .returned;
            if (cont.main_fiber) |main| {
                windows.SwitchToFiber(main);
            }
            return;
        },
    };
    cont.interpreter.native_stack_base = @frameAddress();
    cont.interpreter.run(wasm_func.code.code, wasm_func.jump_table, sig.results.len) catch |err| {
        cont.interpreter.last_error = err;
    };
    cont.state = .returned;
    if (cont.main_fiber) |main| {
        windows.SwitchToFiber(main);
    }
}

pub fn posixFiberEntryPoint(parameter: ?*anyopaque) callconv(.c) void {
    const cont: *Continuation = @ptrCast(@alignCast(parameter orelse return));
    const wasm_func = switch (cont.interpreter.store.funcs.items[cont.func_addr]) {
        .wasm => |w| w,
        .host => {
            cont.interpreter.last_error = error.ValidationError;
            cont.state = .returned;
            if (cont.main_context) |main_ctx| {
                switchNativeContext(&cont.context, main_ctx);
            }
            return;
        },
    };
    const sig = switch (cont.interpreter.frame_stack.frames.items[0].module_instance.types[cont.ct_idx].def) {
        .func => |f| f,
        else => {
            cont.interpreter.last_error = error.ValidationError;
            cont.state = .returned;
            if (cont.main_context) |main_ctx| {
                switchNativeContext(&cont.context, main_ctx);
            }
            return;
        },
    };
    cont.interpreter.native_stack_base = @frameAddress();
    cont.interpreter.run(wasm_func.code.code, wasm_func.jump_table, sig.results.len) catch |err| {
        cont.interpreter.last_error = err;
    };
    cont.state = .returned;
    if (cont.main_context) |main_ctx| {
        switchNativeContext(&cont.context, main_ctx);
    }
}

pub fn abortAllActiveContinuations(store: anytype) void {
    for (store.continuations.items) |c| {
        c.deinit();
        store.allocator.destroy(c);
    }
    store.continuations.clearRetainingCapacity();
    store.active_continuation = null;
}
