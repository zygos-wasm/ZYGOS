const std = @import("std");
const windows = std.os.windows;
const builtin = @import("builtin");
pub const traps = @import("traps.zig");

/// Thread-local state for trap management.
pub threadlocal var trap_fault_address: usize = 0;

/// Native exception handler (Vectored Exception Handler) for Windows.
/// Industrial-grade implementation.
pub const WindowsTrapHandler = struct {
    var ref_count = std.atomic.Value(usize).init(0);
    var global_handle: ?windows.PVOID = null;
    var init_mutex = std.atomic.Mutex.unlocked;

    pub fn init(wasm_base: usize, wasm_size: usize) !void {
        _ = wasm_base;
        _ = wasm_size;
        while (!init_mutex.tryLock()) {
            std.Thread.yield() catch {};
        }
        defer init_mutex.unlock();

        const count = ref_count.load(.acquire);
        if (count == 0) {
            const handle = AddVectoredExceptionHandler(1, vehCallback);
            if (handle == null) return error.SystemResources;
            global_handle = handle;
        }
        ref_count.store(count + 1, .release);
    }

    pub fn deinit() void {
        while (!init_mutex.tryLock()) {
            std.Thread.yield() catch {};
        }
        defer init_mutex.unlock();

        const count = ref_count.load(.acquire);
        if (count > 0) {
            if (count == 1) {
                if (global_handle) |handle| {
                    _ = RemoveVectoredExceptionHandler(handle);
                }
                global_handle = null;
            }
            ref_count.store(count - 1, .release);
        }
    }

    const PVECTORED_EXCEPTION_HANDLER = *const fn (*windows.EXCEPTION_POINTERS) callconv(.winapi) windows.LONG;

    extern "kernel32" fn AddVectoredExceptionHandler(
        First: windows.ULONG,
        Handler: PVECTORED_EXCEPTION_HANDLER,
    ) callconv(.winapi) ?windows.PVOID;

    extern "kernel32" fn RemoveVectoredExceptionHandler(
        Handle: windows.PVOID,
    ) callconv(.winapi) windows.ULONG;

    const EXCEPTION_ACCESS_VIOLATION = 0xC0000005;
    const EXCEPTION_CONTINUE_EXECUTION = -1;
    const EXCEPTION_CONTINUE_SEARCH = 0;

    pub fn zygosLongJmpWrapper() callconv(.c) void {
        const traps_pkg = @import("traps.zig");
        traps_pkg.zygosLongJmp(&traps_pkg.active_jmp_buf, 1);
    }

    pub fn zygosIllegalJmpWrapper() callconv(.c) void {
        const traps_pkg = @import("traps.zig");
        traps_pkg.pending_trap_error = error.UnreachableInstruction;
        traps_pkg.zygosLongJmp(&traps_pkg.active_jmp_buf, 1);
    }

    pub fn zygosDivZeroJmpWrapper() callconv(.c) void {
        const traps_pkg = @import("traps.zig");
        traps_pkg.pending_trap_error = error.DivisionByZero;
        traps_pkg.zygosLongJmp(&traps_pkg.active_jmp_buf, 1);
    }

    pub fn zygosOverflowJmpWrapper() callconv(.c) void {
        const traps_pkg = @import("traps.zig");
        traps_pkg.pending_trap_error = error.IntegerOverflow;
        traps_pkg.zygosLongJmp(&traps_pkg.active_jmp_buf, 1);
    }

    pub fn zygosSandboxJmpWrapper() callconv(.c) void {
        const traps_pkg = @import("traps.zig");
        traps_pkg.sandbox_panic_msg = "Hardware exception inside sandbox thread";
        traps_pkg.zygosLongJmp(&traps_pkg.active_jmp_buf, 2);
    }

    pub fn zygosPreemptiveAbortWrapper() callconv(.c) void {
        const traps_pkg = @import("traps.zig");
        traps_pkg.zygosLongJmp(&traps_pkg.active_jmp_buf, 3);
    }

    pub fn zygosStackOverflowJmpWrapper() callconv(.c) void {
        const traps_pkg = @import("traps.zig");
        traps_pkg.sandbox_panic_msg = "Call stack size exceeded (Hardware Stack Overflow)";
        traps_pkg.zygosLongJmp(&traps_pkg.active_jmp_buf, 4);
    }

    pub fn extractTrapPc(exception_info: *const windows.EXCEPTION_POINTERS) usize {
        return getInstructionPointer(exception_info.ContextRecord);
    }

    fn getInstructionPointer(context: *const windows.CONTEXT) usize {
        if (comptime builtin.cpu.arch == .x86_64) {
            return context.Rip;
        } else if (comptime builtin.cpu.arch == .aarch64) {
            return context.Pc;
        } else if (comptime builtin.cpu.arch == .x86) {
            return context.Eip;
        }
        return 0;
    }

    fn tryHandleGdbHardwareException(ExceptionInfo: *windows.EXCEPTION_POINTERS) bool {
        if (comptime @import("build_options").wasm_freestanding_minimal) return false;
        const store_def = @import("store/store_def.zig");
        const store = store_def.threadlocal_active_store orelse return false;
        const gdb_opaque = store.gdb_state orelse return false;

        const gdb_mod = @import("../gdb.zig");
        const gdb = @as(*gdb_mod.GdbState, @ptrCast(@alignCast(gdb_opaque)));
        if (!gdb.running.load(.acquire) or !gdb.has_client.load(.acquire)) return false;

        const record = ExceptionInfo.ExceptionRecord;
        const raw_pc = getInstructionPointer(ExceptionInfo.ContextRecord);
        const addr_int = @intFromPtr(record.ExceptionAddress);
        const fault_addr: u64 = if (addr_int != 0) addr_int else @intCast(raw_pc);

        if (comptime builtin.cpu.arch == .x86_64) {
            const win_ctx: *gdb_mod.registers.HardwareDebugRegisters.WinContextX64 = @ptrCast(@alignCast(ExceptionInfo.ContextRecord));
            if (win_ctx.Dr6 != 0) {
                gdb.mutex.lock();
                gdb.hw_regs.dr6 = win_ctx.Dr6;
                gdb.mutex.unlock();
                win_ctx.Dr6 = 0;
            }
        }

        const interp = @import("interpreter.zig").active_interpreter;
        const pc: u64 = if (interp) |i| @intCast(i.current_pc) else @intCast(raw_pc);
        gdb_mod.native_snapshot.captureWindowsContext(gdb, ExceptionInfo.ContextRecord);
        gdb.handleHardwareException(interp, pc, record.ExceptionCode, false, fault_addr) catch {};

        // The stop is served and the client resumed the thread: write
        // the server's current hardware point state into the exception
        // context, which is the context the thread resumes with
        // (hw_arming.zig). Without this, a point removed during the
        // stop would still be armed in the resumed context and trap
        // again at once.
        if (comptime builtin.cpu.arch == .x86_64) {
            const hw_ctx: *gdb_mod.registers.HardwareDebugRegisters.WinContextX64 = @ptrCast(@alignCast(ExceptionInfo.ContextRecord));
            gdb_mod.hw_arming.syncExceptionContext(gdb, hw_ctx);
        }

        // Consume the planted-breakpoint stop marker. The original bytes are
        // already restored, so the breakpoint byte check below must not skip
        // the instruction; while the thread was parked the marker stayed set
        // for the resume path.
        gdb.native_bp_state.stopped_patch = null;

        if (comptime builtin.cpu.arch == .x86_64) {
            const win_ctx: *gdb_mod.registers.HardwareDebugRegisters.WinContextX64 = @ptrCast(@alignCast(ExceptionInfo.ContextRecord));
            gdb.mutex.lock();
            gdb.hw_regs.dr6 = 0;
            gdb.mutex.unlock();
            if (record.ExceptionCode == gdb_mod.registers.WIN_EXCEPTION_BREAKPOINT and raw_pc != 0) {
                const opcode_ptr: *const u8 = @ptrFromInt(raw_pc);
                if (opcode_ptr.* == gdb_mod.registers.X86_64_INT3) {
                    ExceptionInfo.ContextRecord.Rip = raw_pc + 1;
                }
            }
            if (gdb.single_step.load(.acquire)) {
                win_ctx.EFlags |= 0x100;
            }
        } else if (comptime builtin.cpu.arch == .aarch64) {
            if (record.ExceptionCode == gdb_mod.registers.WIN_EXCEPTION_BREAKPOINT and raw_pc != 0) {
                const instr_ptr: *const [4]u8 = @ptrFromInt(raw_pc);
                if (std.mem.eql(u8, instr_ptr, &gdb_mod.registers.ARM64_BRK0_BYTES)) {
                    ExceptionInfo.ContextRecord.Pc = raw_pc + 4;
                }
            }
        }
        return true;
    }

    fn vehCallback(ExceptionInfo: *windows.EXCEPTION_POINTERS) callconv(.winapi) windows.LONG {
        const record = ExceptionInfo.ExceptionRecord;
        const traps_pkg = @import("traps.zig");

        const EXCEPTION_BREAKPOINT = 0x80000003;
        const EXCEPTION_SINGLE_STEP = 0x80000004;
        const EXCEPTION_ILLEGAL_INSTRUCTION = 0xC000001D;
        const EXCEPTION_INT_DIVIDE_BY_ZERO = 0xC0000094;
        const EXCEPTION_INT_OVERFLOW = 0xC0000095;
        const EXCEPTION_STACK_OVERFLOW = 0xC00000FD;

        if (record.ExceptionCode == EXCEPTION_BREAKPOINT or record.ExceptionCode == EXCEPTION_SINGLE_STEP) {
            if (tryHandleGdbHardwareException(ExceptionInfo)) {
                return EXCEPTION_CONTINUE_EXECUTION;
            }
            return EXCEPTION_CONTINUE_SEARCH;
        }

        const fault_pc = extractTrapPc(ExceptionInfo);

        if (traps_pkg.is_in_sandbox) {
            if (record.ExceptionCode == EXCEPTION_ACCESS_VIOLATION or
                record.ExceptionCode == EXCEPTION_ILLEGAL_INSTRUCTION or
                record.ExceptionCode == EXCEPTION_STACK_OVERFLOW or
                record.ExceptionCode == EXCEPTION_INT_DIVIDE_BY_ZERO)
            {
                const fault_addr: usize = if (record.ExceptionCode == EXCEPTION_ACCESS_VIOLATION)
                    record.ExceptionInformation[1]
                else
                    @intFromPtr(record.ExceptionAddress);
                traps_pkg.recordTrapInfo(fault_pc, fault_addr, @bitCast(record.ExceptionCode));
                setInstructionPointer(ExceptionInfo.ContextRecord, @intFromPtr(&zygosSandboxJmpWrapper));
                return EXCEPTION_CONTINUE_EXECUTION;
            }
            return EXCEPTION_CONTINUE_SEARCH;
        }

        if (record.ExceptionCode == EXCEPTION_STACK_OVERFLOW) {
            if (traps_pkg.is_in_interpreter or traps_pkg.is_in_jit) {
                traps_pkg.recordTrapInfo(fault_pc, @intFromPtr(record.ExceptionAddress), @bitCast(record.ExceptionCode));
                const kernel32 = struct {
                    extern "kernel32" fn GetModuleHandleA(lpModuleName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
                    extern "kernel32" fn GetProcAddress(hModule: *anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
                };
                const crt_names = [_][*:0]const u8{ "msvcrt.dll", "ucrtbase.dll", "api-ms-win-crt-runtime-l1-1-0.dll" };
                for (crt_names) |dll_name| {
                    if (kernel32.GetModuleHandleA(dll_name)) |h_mod| {
                        if (kernel32.GetProcAddress(h_mod, "_resetstkoflw")) |proc| {
                            const resetstkoflw_fn = @as(*const fn () callconv(.c) i32, @ptrCast(proc));
                            _ = resetstkoflw_fn();
                            break;
                        }
                    }
                }
                setInstructionPointer(ExceptionInfo.ContextRecord, @intFromPtr(&zygosStackOverflowJmpWrapper));
                return EXCEPTION_CONTINUE_EXECUTION;
            }
        }

        if (traps_pkg.is_in_interpreter or traps_pkg.is_in_jit) {
            if (record.ExceptionCode == EXCEPTION_ILLEGAL_INSTRUCTION) {
                traps_pkg.recordTrapInfo(fault_pc, @intFromPtr(record.ExceptionAddress), @bitCast(record.ExceptionCode));
                setInstructionPointer(ExceptionInfo.ContextRecord, @intFromPtr(&zygosIllegalJmpWrapper));
                return EXCEPTION_CONTINUE_EXECUTION;
            }
            if (record.ExceptionCode == EXCEPTION_INT_DIVIDE_BY_ZERO) {
                traps_pkg.recordTrapInfo(fault_pc, @intFromPtr(record.ExceptionAddress), @bitCast(record.ExceptionCode));
                setInstructionPointer(ExceptionInfo.ContextRecord, @intFromPtr(&zygosDivZeroJmpWrapper));
                return EXCEPTION_CONTINUE_EXECUTION;
            }
            if (record.ExceptionCode == EXCEPTION_INT_OVERFLOW) {
                traps_pkg.recordTrapInfo(fault_pc, @intFromPtr(record.ExceptionAddress), @bitCast(record.ExceptionCode));
                setInstructionPointer(ExceptionInfo.ContextRecord, @intFromPtr(&zygosOverflowJmpWrapper));
                return EXCEPTION_CONTINUE_EXECUTION;
            }
        }

        if (record.ExceptionCode == EXCEPTION_ACCESS_VIOLATION) {
            const fault_addr = record.ExceptionInformation[1];

            if (@atomicLoad(bool, &traps_pkg.is_in_interpreter, .acquire) or @atomicLoad(bool, &traps_pkg.is_in_jit, .acquire)) {
                if (@atomicLoad(?[*]u8, &traps_pkg.hardware_safepoint_page, .acquire)) |page| {
                    const page_addr = @intFromPtr(page);
                    if (fault_addr >= page_addr and fault_addr < page_addr + 4096) {
                        traps_pkg.recordTrapInfo(fault_pc, fault_addr, @bitCast(record.ExceptionCode));
                        setInstructionPointer(ExceptionInfo.ContextRecord, @intFromPtr(&zygosPreemptiveAbortWrapper));
                        return EXCEPTION_CONTINUE_EXECUTION;
                    }
                }

                const in_registered = traps_pkg.isFaultAddressInRegisteredRegions(fault_addr);
                const in_active_8gb = if (comptime @sizeOf(usize) >= 8)
                    (traps_pkg.active_memory_base != 0 and
                        fault_addr >= traps_pkg.active_memory_base and
                        fault_addr < traps_pkg.active_memory_base + (@as(u64, 8) * 1024 * 1024 * 1024))
                else
                    false;

                if (in_registered or in_active_8gb) {
                    trap_fault_address = fault_addr;
                    traps_pkg.trap_fault_address = fault_addr;
                    traps_pkg.recordTrapInfo(fault_pc, fault_addr, @bitCast(record.ExceptionCode));

                    setInstructionPointer(ExceptionInfo.ContextRecord, @intFromPtr(&zygosLongJmpWrapper));
                    return EXCEPTION_CONTINUE_EXECUTION;
                }
            }
        }
        return EXCEPTION_CONTINUE_SEARCH;
    }
};

pub const jmp_buf_size = 256;

inline fn setInstructionPointer(context: *windows.CONTEXT, pc: usize) void {
    if (comptime builtin.cpu.arch == .x86_64) {
        context.Rsp = (context.Rsp & ~@as(u64, 15)) - 8;
        context.Rip = pc;
    } else if (comptime builtin.cpu.arch == .aarch64) {
        context.Sp = context.Sp & ~@as(u64, 15);
        context.Pc = pc;
    } else if (comptime builtin.cpu.arch == .x86) {
        context.Esp = (context.Esp & ~@as(u32, 15)) - 4;
        context.Eip = pc;
    } else {
        @compileError("Unsupported architecture for Windows VEH");
    }
}
