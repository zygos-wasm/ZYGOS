const std = @import("std");
const builtin = @import("builtin");
const jit = @import("../jit.zig");
const module_pkg = @import("../module.zig");

const posix_c = if (has_posix_signals) struct {
    pub const sigjmp_buf = [64]u64;
    pub extern "c" fn __sigsetjmp(env: *sigjmp_buf, savemask: c_int) c_int;
    pub extern "c" fn sigsetjmp(env: *sigjmp_buf, savemask: c_int) c_int;
    pub extern "c" fn siglongjmp(env: *sigjmp_buf, val: c_int) noreturn;
} else struct {};

pub const has_native_jmp = (builtin.cpu.arch == .x86_64) and (builtin.os.tag == .windows or builtin.os.tag == .linux or builtin.os.tag == .macos);
pub const has_posix_signals = builtin.os.tag != .windows and !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding;

pub const JmpBuf = if (has_posix_signals)
    posix_c.sigjmp_buf
else if (builtin.os.tag == .windows and builtin.cpu.arch == .x86_64)
    [32]u64
else
    [16]u64;

pub threadlocal var active_jmp_buf: JmpBuf = undefined;
pub threadlocal var is_in_jit: bool = false;
pub threadlocal var is_in_interpreter: bool = false;
pub threadlocal var active_jit_context: ?*jit.JitContext = null;
pub threadlocal var active_memory_base: usize = 0;
pub threadlocal var active_memory_size: usize = 0;
pub threadlocal var trap_fault_address: usize = 0;
pub threadlocal var is_in_sandbox: bool = false;
pub threadlocal var in_trap_handler: bool = false;
pub threadlocal var sandbox_panic_msg: ?[]const u8 = null;
pub threadlocal var pending_trap_error: ?anyerror = null;
pub threadlocal var active_stack_base: usize = 0;

pub const TrapInfo = struct {
    fault_pc: usize = 0,
    fault_addr: usize = 0,
    in_jit_code: bool = false,
    signal: i32 = 0,
};

pub threadlocal var last_trap_info: TrapInfo = .{};

pub fn clearLastTrapInfo() void {
    last_trap_info = .{};
}

pub fn recordTrapInfo(fault_pc: usize, fault_addr: usize, sig: i32) void {
    last_trap_info = .{
        .fault_pc = fault_pc,
        .fault_addr = fault_addr,
        .in_jit_code = isFaultPcInJitCode(fault_pc),
        .signal = sig,
    };
}

const regions_mod = @import("traps_regions.zig");
pub const MemoryRegion = regions_mod.MemoryRegion;
pub const OldBufferNode = regions_mod.OldBufferNode;
const LockFreeRegionTable = regions_mod.LockFreeRegionTable;

var memory_regions: LockFreeRegionTable = .{};
var jit_code_regions: LockFreeRegionTable = .{};

pub fn registerMemoryRegion(base: usize, size: usize) void {
    memory_regions.register(base, size);
}

pub fn unregisterMemoryRegion(base: usize) void {
    memory_regions.unregister(base);
}

pub fn updateMemoryRegion(base: usize, new_size: usize) void {
    memory_regions.update(base, new_size);
}

pub fn isFaultAddressInRegisteredRegions(addr: usize) bool {
    return memory_regions.contains(addr);
}

pub fn registerJitCodeRegion(base: usize, size: usize) void {
    jit_code_regions.register(base, size);
}

pub fn unregisterJitCodeRegion(base: usize) void {
    if (jit_code_regions.sizeOf(base)) |size| notifyCodeRetired(base, size);
    jit_code_regions.unregister(base);
}

/// Invoked synchronously when a registered JIT code region leaves service,
/// either by unregistration or by an in-place discard of its contents. The
/// consumer must only drop bookkeeping for the range and never write into
/// it: the range may already hold different code by the time any later
/// cleanup runs.
pub const CodeRetiredHookFn = *const fn (ctx: ?*anyopaque, base: usize, size: usize) void;

var code_retired_hook_ctx: ?*anyopaque = null;
var code_retired_hook_fn: ?CodeRetiredHookFn = null;
var code_retired_hook_mutex: module_pkg.BlockingMutex = .{};

pub fn setCodeRetiredHook(ctx: ?*anyopaque, hook_fn: ?CodeRetiredHookFn) void {
    code_retired_hook_mutex.lock();
    defer code_retired_hook_mutex.unlock();
    code_retired_hook_ctx = ctx;
    code_retired_hook_fn = hook_fn;
}

pub fn clearCodeRetiredHook(ctx: ?*anyopaque) void {
    code_retired_hook_mutex.lock();
    defer code_retired_hook_mutex.unlock();
    if (code_retired_hook_ctx == ctx) {
        code_retired_hook_ctx = null;
        code_retired_hook_fn = null;
    }
}

pub fn notifyCodeRetired(base: usize, size: usize) void {
    if (size == 0) return;
    code_retired_hook_mutex.lock();
    const ctx = code_retired_hook_ctx;
    const hook_fn = code_retired_hook_fn;
    code_retired_hook_mutex.unlock();
    if (hook_fn) |f| f(ctx, base, size);
}

pub fn isPcInCodeRegions(pc: usize) bool {
    if (pc == 0) return false;
    return jit_code_regions.contains(pc);
}

/// End (exclusive) of the registered JIT code region containing addr,
/// or null when addr is outside every registered region.
pub fn codeRegionEnd(addr: usize) ?usize {
    return jit_code_regions.containingEnd(addr);
}

pub fn isFaultPcInJitCode(pc: usize) bool {
    return isPcInCodeRegions(pc);
}

pub fn extractTrapPc(ctx_ptr: ?*const anyopaque) usize {
    const raw_ctx = ctx_ptr orelse return 0;
    if (comptime builtin.os.tag == .windows) {
        const win_ctx: *const std.os.windows.CONTEXT = @ptrCast(@alignCast(raw_ctx));
        return switch (builtin.cpu.arch) {
            .x86_64 => win_ctx.Rip,
            .aarch64 => win_ctx.Pc,
            .x86 => win_ctx.Eip,
            else => 0,
        };
    } else if (comptime builtin.os.tag == .macos) {
        const DarwinSigaltstack = extern struct {
            ss_sp: ?*anyopaque,
            ss_size: usize,
            ss_flags: c_int,
        };
        const DarwinUcontext = extern struct {
            uc_onstack: c_int,
            uc_sigmask: u32,
            uc_stack: DarwinSigaltstack,
            uc_link: ?*anyopaque,
            uc_mcsize: usize,
            uc_mcontext: ?*const anyopaque,
        };
        const uc: *const DarwinUcontext = @ptrCast(@alignCast(raw_ctx));
        const mc_ptr = uc.uc_mcontext orelse return 0;
        if (comptime builtin.cpu.arch == .x86_64) {
            const MContextX64 = extern struct {
                trapno: u16,
                cpu: u16,
                err: u32,
                faultvaddr: u64,
                gregs: [17]u64,
            };
            const mc: *const MContextX64 = @ptrCast(@alignCast(mc_ptr));
            return @intCast(mc.gregs[16]);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            const MContextArm64 = extern struct {
                far: u64,
                esr: u32,
                exception: u32,
                x: [29]u64,
                fp: u64,
                lr: u64,
                sp: u64,
                pc: u64,
            };
            const mc: *const MContextArm64 = @ptrCast(@alignCast(mc_ptr));
            return @intCast(mc.pc);
        }
        return 0;
    } else if (comptime builtin.os.tag == .linux or builtin.os.tag == .freebsd or builtin.os.tag == .netbsd or builtin.os.tag == .openbsd) {
        if (std.debug.cpu_context.fromPosixSignalContext(raw_ctx)) |cpu_ctx| {
            return cpu_ctx.getPc();
        }
        return 0;
    } else {
        return 0;
    }
}

pub fn deinitTraps() void {
    memory_regions.deinit();
    jit_code_regions.deinit();

    if (@atomicLoad(?[*]u8, &hardware_safepoint_page, .acquire)) |page| {
        if (comptime builtin.os.tag == .windows) {
            const kernel32 = struct {
                pub extern "kernel32" fn VirtualFree(lpAddress: *anyopaque, dwSize: usize, dwFreeType: u32) callconv(.winapi) i32;
            };
            const MEM_RELEASE = 0x8000;
            _ = kernel32.VirtualFree(page, 0, MEM_RELEASE);
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            const c = struct {
                pub extern "c" fn munmap(addr: ?*anyopaque, length: usize) c_int;
            };
            _ = c.munmap(page, 4096);
        }
        @atomicStore(?[*]u8, &hardware_safepoint_page, null, .release);
    }
}

pub fn enforceMonotonicRoundingMode() void {
    if (comptime builtin.os.tag != .freestanding and builtin.link_libc) {
        const c_lib = struct {
            extern "c" fn fesetround(round: c_int) c_int;
        };
        _ = c_lib.fesetround(0); // 0 is FE_TONEAREST
    }
}

fn sigsetAdd(set: *std.posix.sigset_t, sig: i32) void {
    if (sig <= 0) return;
    const sig_usize: usize = @intCast(sig);
    if (comptime @typeInfo(std.posix.sigset_t) == .array) {
        const word_bits = 8 * @sizeOf(c_ulong);
        const sig_idx = (sig_usize - 1) / word_bits;
        if (sig_idx >= set.*.len) return;
        const bit_idx = (sig_usize - 1) % word_bits;
        set.*[sig_idx] |= (@as(c_ulong, 1) << @as(std.math.Log2Int(c_ulong), @intCast(bit_idx)));
    } else if (comptime @typeInfo(std.posix.sigset_t) == .int) {
        if (sig_usize - 1 >= @bitSizeOf(std.posix.sigset_t)) return;
        const sig_bit = @as(std.posix.sigset_t, 1) << @as(std.math.Log2Int(std.posix.sigset_t), @intCast(sig_usize - 1));
        set.* |= sig_bit;
    } else {
        if (comptime @hasField(std.posix.sigset_t, "__val")) {
            const ElemT = @TypeOf(set.*.__val[0]);
            const word_bits = @bitSizeOf(ElemT);
            const sig_idx = (sig_usize - 1) / word_bits;
            if (sig_idx >= set.*.__val.len) return;
            const bit_idx = (sig_usize - 1) % word_bits;
            const sig_bit = @as(ElemT, 1) << @as(std.math.Log2Int(ElemT), @intCast(bit_idx));
            set.*.__val[sig_idx] |= sig_bit;
        } else {
            const ptr = @as([*]u8, @ptrCast(set));
            const sig_idx = (sig_usize - 1) / 8;
            if (sig_idx >= @sizeOf(std.posix.sigset_t)) return;
            const bit_idx = (sig_usize - 1) % 8;
            ptr[sig_idx] |= (@as(u8, 1) << @as(u3, @intCast(bit_idx)));
        }
    }
}

pub inline fn setInJit(val: bool) void {
    asm volatile ("" ::: .{ .memory = true });
    @atomicStore(bool, &is_in_jit, val, .seq_cst);
    asm volatile ("" ::: .{ .memory = true });
}

pub inline fn zygosSetJmp(buf: *JmpBuf) i32 {
    var stack_marker: u8 = 0;
    active_stack_base = @intFromPtr(&stack_marker);
    if (has_posix_signals) {
        const res = if (comptime builtin.os.tag == .linux)
            posix_c.__sigsetjmp(buf, 1)
        else
            posix_c.sigsetjmp(buf, 1);
        if (res != 0) {
            in_trap_handler = false;
            @atomicStore(bool, &is_in_jit, false, .seq_cst);
            unblockSignals();
        }
        return res;
    } else {
        const assembly = struct {
            extern fn zygosSetJmp(buf: *JmpBuf) i32;
        };
        const res = assembly.zygosSetJmp(buf);
        if (res != 0) {
            in_trap_handler = false;
            @atomicStore(bool, &is_in_jit, false, .seq_cst);
        }
        return res;
    }
}

pub inline fn zygosLongJmp(buf: *JmpBuf, val: i32) noreturn {
    if (has_posix_signals) {
        posix_c.siglongjmp(buf, val);
    } else {
        const assembly = struct {
            extern fn zygosLongJmp(buf: *JmpBuf, val: i32) noreturn;
        };
        assembly.zygosLongJmp(buf, val);
    }
}

pub fn unblockSignals() void {
    if (has_posix_signals) {
        var sigset_struct = std.mem.zeroes(std.posix.sigset_t);
        const signals = [_]i32{
            @backingInt(std.posix.SIG.SEGV),
            @backingInt(std.posix.SIG.BUS),
            @backingInt(std.posix.SIG.FPE),
            @backingInt(std.posix.SIG.ILL),
            @backingInt(std.posix.SIG.TRAP),
            @backingInt(std.posix.SIG.USR1),
        };
        for (signals) |sig| {
            sigsetAdd(&sigset_struct, sig);
        }
        const c_lib = struct {
            pub extern "c" fn pthread_sigmask(how: c_int, set: *const std.posix.sigset_t, oldset: ?*std.posix.sigset_t) c_int;
        };
        _ = c_lib.pthread_sigmask(std.posix.SIG.UNBLOCK, &sigset_struct, null);
    }
}

pub fn emergencyCleanupWasi() void {
    const store_def = @import("store/store_def.zig");
    if (store_def.threadlocal_active_store) |store| {
        if (store.wasi_ctx) |ctx_ptr| {
            if (store.wasi_ctx_owned) {
                if (store.wasi_ctx_deinit_fn) |deinit_fn| {
                    deinit_fn(ctx_ptr, store.allocator);
                } else if (store.wasi_version == 2) {
                    const Preview2Context = @import("../wasi/preview2.zig").Preview2Context;
                    const ctx = @as(*Preview2Context, @ptrCast(@alignCast(ctx_ptr)));
                    ctx.deinit();
                    store.allocator.destroy(ctx);
                } else {
                    const WasiContext = @import("../wasi.zig").WasiContext;
                    const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));
                    ctx.deinit();
                    store.allocator.destroy(ctx);
                }
            }
            store.wasi_ctx = null;
        }
    }
}

var old_segv_act: std.posix.Sigaction = undefined;
var old_bus_act: std.posix.Sigaction = undefined;
var old_fpe_act: std.posix.Sigaction = undefined;
var old_ill_act: std.posix.Sigaction = undefined;
var old_trap_act: std.posix.Sigaction = undefined;
var old_usr1_act: std.posix.Sigaction = undefined;

var traps_init_mutex: module_pkg.BlockingMutex = .{};
var traps_sigaction_installed = std.atomic.Value(bool).init(false);

pub fn sigusr1Handler(sig: std.posix.SIG, info: *const std.posix.siginfo_t, ctx_ptr: ?*const anyopaque) callconv(.c) void {
    _ = sig;
    _ = info;
    _ = ctx_ptr;
    if (@atomicLoad(bool, &is_in_jit, .acquire) or @atomicLoad(bool, &is_in_interpreter, .acquire)) {
        @atomicStore(bool, &is_in_jit, false, .seq_cst);
        @atomicStore(bool, &is_in_interpreter, false, .seq_cst);
        zygosLongJmp(&active_jmp_buf, 3);
    } else if (@atomicLoad(bool, &is_in_sandbox, .acquire)) {
        @atomicStore(bool, &is_in_sandbox, false, .seq_cst);
        zygosLongJmp(&active_jmp_buf, 7);
    }
}

/// Restores default dispositions for all trapped synchronous signals and
/// terminates via async-signal-safe _exit so nested faults never re-enter
/// posixSignalHandler (on Darwin arm64, std.process.abort() raises SIGILL/SIGTRAP
/// which otherwise recurses infinitely under SA_NODEFER).
pub fn terminateFatalSignal(sig: i32) noreturn {
    if (comptime has_posix_signals) {
        const dfl_act: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.DFL },
            .mask = std.mem.zeroes(std.posix.sigset_t),
            .flags = 0,
        };
        const trap_sigs = [_]std.posix.SIG{ .SEGV, .BUS, .FPE, .ILL, .TRAP };
        for (trap_sigs) |s| std.posix.sigaction(s, &dfl_act, null);
        if (comptime builtin.link_libc) {
            const c_exit = struct {
                extern "c" fn _exit(status: c_int) noreturn;
            };
            c_exit._exit(128 + @as(c_int, @intCast(sig & 0x7f)));
        }
    }
    std.process.exit(128 + @as(u8, @intCast(sig & 0x7f)));
}

pub fn posixSignalHandler(sig_enum: std.posix.SIG, info: *const std.posix.siginfo_t, ctx_ptr: ?*const anyopaque) callconv(.c) void {
    const sig: i32 = @intCast(@backingInt(sig_enum));
    if (in_trap_handler) {
        if (@atomicLoad(bool, &is_in_sandbox, .acquire) or @atomicLoad(bool, &is_in_jit, .acquire) or @atomicLoad(bool, &is_in_interpreter, .acquire)) {
            in_trap_handler = false;
            sandbox_panic_msg = "Nested hardware trap inside signal handler";
            zygosLongJmp(&active_jmp_buf, 2);
        }
        terminateFatalSignal(sig);
    }
    in_trap_handler = true;
    defer in_trap_handler = false;
    if (has_posix_signals) {
        var sigset_struct = std.mem.zeroes(std.posix.sigset_t);
        sigsetAdd(&sigset_struct, sig);
        const c_lib = struct {
            pub extern "c" fn pthread_sigmask(how: c_int, set: *const std.posix.sigset_t, oldset: ?*std.posix.sigset_t) c_int;
        };
        _ = c_lib.pthread_sigmask(std.posix.SIG.UNBLOCK, &sigset_struct, null);
    }

    if (sig == @backingInt(std.posix.SIG.TRAP)) {
        if (comptime !@import("build_options").wasm_freestanding_minimal) {
            const store_def = @import("store/store_def.zig");
            if (store_def.threadlocal_active_store) |store| {
                if (store.gdb_state) |gdb_opaque| {
                    const gdb_mod = @import("../gdb.zig");
                    const gdb = @as(*gdb_mod.GdbState, @ptrCast(@alignCast(gdb_opaque)));
                    if (gdb.running.load(.acquire) and gdb.has_client.load(.acquire)) {
                        var raw_pc: u64 = 0;
                        var arm64_fault_addr: u64 = 0;
                        if (comptime builtin.os.tag == .linux) {
                            if (ctx_ptr) |raw_ctx| {
                                if (comptime builtin.cpu.arch == .x86_64) {
                                    const LinuxUcontextX64 = extern struct {
                                        flags: usize,
                                        link: ?*anyopaque,
                                        ss_sp: ?*anyopaque,
                                        ss_flags: c_int,
                                        ss_size: usize,
                                        gregs: [23]u64,
                                    };
                                    const uc: *LinuxUcontextX64 = @ptrCast(@alignCast(@constCast(raw_ctx)));
                                    raw_pc = uc.gregs[16];
                                } else if (comptime builtin.cpu.arch == .aarch64) {
                                    const LinuxMcontextArm64 = extern struct {
                                        fault_address: u64,
                                        regs: [31]u64,
                                        sp: u64,
                                        pc: u64,
                                        pstate: u64,
                                        reserved: [256]u128 align(16),
                                    };
                                    const LinuxUcontextArm64 = extern struct {
                                        uc_flags: usize,
                                        uc_link: ?*anyopaque,
                                        ss_sp: ?*anyopaque,
                                        ss_flags: c_int,
                                        ss_size: usize,
                                        uc_sigmask: [16]u64,
                                        mcontext: LinuxMcontextArm64 align(16),
                                    };
                                    const uc: *LinuxUcontextArm64 = @ptrCast(@alignCast(@constCast(raw_ctx)));
                                    raw_pc = uc.mcontext.pc;
                                    arm64_fault_addr = uc.mcontext.fault_address;
                                    if (info.code == gdb_mod.registers.POSIX_TRAP_BRKPT and raw_pc != 0) {
                                        const insn_ptr: *const [4]u8 = @ptrFromInt(@as(usize, @intCast(raw_pc)));
                                        if (std.mem.eql(u8, insn_ptr, &gdb_mod.registers.ARM64_BRK0_BYTES)) {
                                            uc.mcontext.pc = raw_pc + 4;
                                        }
                                    }
                                } else if (comptime builtin.cpu.arch == .riscv64) {
                                    const LinuxUcontextRiscV64 = extern struct {
                                        uc_flags: usize,
                                        uc_link: ?*anyopaque,
                                        ss_sp: ?*anyopaque,
                                        ss_flags: c_int,
                                        ss_size: usize,
                                        uc_sigmask: [16]u64,
                                        gregs: [32]u64,
                                    };
                                    const uc: *LinuxUcontextRiscV64 = @ptrCast(@alignCast(@constCast(raw_ctx)));
                                    raw_pc = uc.gregs[0];
                                }
                            }
                        }
                        const trap_addr: u64 = blk: {
                            const si_addr: u64 = if (comptime builtin.os.tag == .macos)
                                @intFromPtr(info.addr)
                            else
                                @intFromPtr(info.fields.sigfault.addr);
                            if (si_addr != 0) break :blk si_addr;
                            if (arm64_fault_addr != 0) break :blk arm64_fault_addr;
                            break :blk raw_pc;
                        };
                        const interp = @import("interpreter.zig").active_interpreter;
                        const pc: u64 = if (interp) |i| @intCast(i.current_pc) else if (raw_pc != 0) raw_pc else trap_addr;
                        const trap_code: u32 = if (info.code == gdb_mod.registers.POSIX_TRAP_TRACE)
                            gdb_mod.registers.WIN_EXCEPTION_SINGLE_STEP
                        else
                            gdb_mod.registers.SIGTRAP;
                        const is_wp = (info.code == gdb_mod.registers.POSIX_TRAP_HWBKPT) and
                            (gdb.checkWatchpointHit(trap_addr, 1, true) != null or gdb.checkWatchpointHit(trap_addr, 1, false) != null);
                        gdb_mod.native_snapshot.capturePosixContext(gdb, ctx_ptr);
                        if (info.code == 0) {
                            gdb.handleHardwareException(interp, pc, trap_code, is_wp, trap_addr) catch {};
                        } else {
                            gdb.handleHardwareExceptionWithSiCode(interp, pc, trap_code, info.code, is_wp, trap_addr) catch {};
                        }
                        if (gdb.native_bp_state.stopped_patch) |patch_addr| {
                            // The stop was a planted software breakpoint: its
                            // original bytes are already restored, so resume
                            // must re-execute them from the patch address
                            // instead of skipping past the trap encoding.
                            // Consume the marker here; while the thread was
                            // parked it stayed set for the resume path.
                            gdb.native_bp_state.stopped_patch = null;
                            if (ctx_ptr) |raw_ctx| {
                                if (comptime builtin.os.tag == .linux and builtin.cpu.arch == .x86_64) {
                                    const LinuxUcontextX64 = extern struct {
                                        flags: usize,
                                        link: ?*anyopaque,
                                        ss_sp: ?*anyopaque,
                                        ss_flags: c_int,
                                        ss_size: usize,
                                        gregs: [23]u64,
                                    };
                                    const uc: *LinuxUcontextX64 = @ptrCast(@alignCast(@constCast(raw_ctx)));
                                    uc.gregs[16] = @intCast(patch_addr);
                                } else if (comptime builtin.os.tag == .linux and builtin.cpu.arch == .aarch64) {
                                    const LinuxMcontextArm64 = extern struct {
                                        fault_address: u64,
                                        regs: [31]u64,
                                        sp: u64,
                                        pc: u64,
                                        pstate: u64,
                                        reserved: [256]u128 align(16),
                                    };
                                    const LinuxUcontextArm64 = extern struct {
                                        uc_flags: usize,
                                        uc_link: ?*anyopaque,
                                        ss_sp: ?*anyopaque,
                                        ss_flags: c_int,
                                        ss_size: usize,
                                        uc_sigmask: [16]u64,
                                        mcontext: LinuxMcontextArm64 align(16),
                                    };
                                    const uc: *LinuxUcontextArm64 = @ptrCast(@alignCast(@constCast(raw_ctx)));
                                    uc.mcontext.pc = patch_addr;
                                }
                            }
                        }
                        if (comptime builtin.os.tag == .linux and builtin.cpu.arch == .x86_64) {
                            if (ctx_ptr) |raw_ctx| {
                                const LinuxUcontextX64 = extern struct {
                                    flags: usize,
                                    link: ?*anyopaque,
                                    ss_sp: ?*anyopaque,
                                    ss_flags: c_int,
                                    ss_size: usize,
                                    gregs: [23]u64,
                                };
                                const uc: *LinuxUcontextX64 = @ptrCast(@alignCast(@constCast(raw_ctx)));
                                if (gdb.single_step.load(.acquire)) {
                                    uc.gregs[17] |= 0x100;
                                } else {
                                    uc.gregs[17] &= ~@as(u64, 0x100);
                                }
                            }
                        }
                        return;
                    }
                }
            }
        }
        if (has_posix_signals) {
            if (old_trap_act.handler.sigaction) |handler_fn| {
                if (@intFromPtr(handler_fn) != @intFromPtr(std.posix.SIG.DFL) and
                    @intFromPtr(handler_fn) != @intFromPtr(std.posix.SIG.IGN))
                {
                    const ctx_ptr_cast: ?*anyopaque = if (ctx_ptr) |p| @constCast(p) else null;
                    handler_fn(sig_enum, info, ctx_ptr_cast);
                    return;
                }
            }
        }
        return;
    }

    if (is_in_sandbox) {
        recordTrapInfo(extractTrapPc(ctx_ptr), 0, sig);
        sandbox_panic_msg = "Hardware exception inside sandbox thread";
        zygosLongJmp(&active_jmp_buf, 2);
    }

    if (@atomicLoad(bool, &is_in_jit, .acquire) or @atomicLoad(bool, &is_in_interpreter, .acquire)) {
        const fault_addr = if (comptime builtin.os.tag == .macos)
            @intFromPtr(info.addr)
        else
            @intFromPtr(info.fields.sigfault.addr);
        const fault_pc = extractTrapPc(ctx_ptr);
        recordTrapInfo(fault_pc, fault_addr, sig);

        const code = info.code;
        if (code == 9) { // SEGV_PKUERR (PKeys violation)
            sandbox_panic_msg = "Hardware memory key protection violation (Intel MPK / ARM POE)";
            zygosLongJmp(&active_jmp_buf, 5);
        } else if (code == 7 or code == 8) { // SEGV_MTESERR / SEGV_MTEERR (MTE violation)
            sandbox_panic_msg = "ARM64 Memory Tagging Extension mismatch (MTE)";
            zygosLongJmp(&active_jmp_buf, 6);
        }

        if (@atomicLoad(?[*]u8, &hardware_safepoint_page, .acquire)) |page| {
            const page_addr = @intFromPtr(page);
            if (fault_addr >= page_addr and fault_addr < page_addr + 4096) {
                zygosLongJmp(&active_jmp_buf, 3);
            }
        }

        const in_registered = isFaultAddressInRegisteredRegions(fault_addr);
        const in_active_8gb = if (comptime @sizeOf(usize) >= 8)
            (active_memory_base != 0 and
                fault_addr >= active_memory_base and
                fault_addr < active_memory_base + (@as(u64, 8) * 1024 * 1024 * 1024))
        else
            false;

        const current_sp = @intFromPtr(&sig);
        const near_stack_anchor = (active_stack_base != 0 and
            fault_addr <= active_stack_base + 65536 and
            (active_stack_base -| fault_addr) <= 16 * 1024 * 1024);
        const near_current_sp = (fault_addr <= current_sp + 65536 and
            (current_sp -| fault_addr) <= 16 * 1024 * 1024);
        const is_stack_fault = fault_addr >= 0x10000 and (near_stack_anchor or near_current_sp or code == 2);

        if (in_registered or in_active_8gb) {
            trap_fault_address = fault_addr;
            zygosLongJmp(&active_jmp_buf, 1);
        } else if (comptime builtin.cpu.arch == .riscv64) {
            const RiscvTrapHandler = @import("../jit/codegen_riscv64.zig").RiscvTrapHandler;
            const scause: u64 = if (sig == @backingInt(std.posix.SIG.SEGV) or sig == @backingInt(std.posix.SIG.BUS)) 13 else 12;
            RiscvTrapHandler.handleSignal(scause, fault_addr, active_memory_base, 8 * 1024 * 1024 * 1024) catch {
                trap_fault_address = fault_addr;
                zygosLongJmp(&active_jmp_buf, 1);
            };
        } else if (sig == @backingInt(std.posix.SIG.ILL)) {
            pending_trap_error = error.UnreachableInstruction;
            zygosLongJmp(&active_jmp_buf, 1);
        } else if (sig == @backingInt(std.posix.SIG.FPE)) {
            pending_trap_error = error.DivisionByZero;
            zygosLongJmp(&active_jmp_buf, 1);
        } else if ((sig == @backingInt(std.posix.SIG.SEGV) or sig == @backingInt(std.posix.SIG.BUS)) and is_stack_fault) {
            sandbox_panic_msg = "Call stack size exceeded (Hardware Stack Overflow)";
            zygosLongJmp(&active_jmp_buf, 4);
        }
    }

    if (has_posix_signals) {
        const old_act = switch (sig) {
            @backingInt(std.posix.SIG.SEGV) => old_segv_act,
            @backingInt(std.posix.SIG.BUS) => old_bus_act,
            @backingInt(std.posix.SIG.FPE) => old_fpe_act,
            @backingInt(std.posix.SIG.ILL) => old_ill_act,
            @backingInt(std.posix.SIG.TRAP) => old_trap_act,
            else => return,
        };
        if (old_act.handler.sigaction) |handler_fn| {
            if (@intFromPtr(handler_fn) != @intFromPtr(std.posix.SIG.DFL) and
                @intFromPtr(handler_fn) != @intFromPtr(std.posix.SIG.IGN))
            {
                const ctx_ptr_cast: ?*anyopaque = if (ctx_ptr) |p| @constCast(p) else null;
                handler_fn(sig_enum, info, ctx_ptr_cast);
                return;
            }
        }
    }

    terminateFatalSignal(sig);
}

pub noinline fn initTraps() void {
    initHardwareSafepointPage() catch {};
    if (comptime !has_posix_signals and has_native_jmp) {
        const assembly = struct {
            extern fn zygosSetJmp(buf: *[10]u64) i32;
            extern fn zygosLongJmp(buf: *[10]u64, val: i32) noreturn;
        };
        // Prevent compiler/linker from discarding the global asm block by forcing relocations
        const setjmp_ptr = &assembly.zygosSetJmp;
        const longjmp_ptr = &assembly.zygosLongJmp;
        _ = setjmp_ptr;
        _ = longjmp_ptr;
    }
    if (traps_sigaction_installed.load(.acquire)) return;
    traps_init_mutex.lock();
    defer traps_init_mutex.unlock();
    if (traps_sigaction_installed.load(.acquire)) return;

    if (comptime builtin.os.tag == .windows) {
        const traps_windows = @import("traps_windows.zig");
        traps_windows.WindowsTrapHandler.init(0, 0) catch {};
    } else if (comptime has_posix_signals) {
        var act: std.posix.Sigaction = .{
            .handler = .{ .sigaction = &posixSignalHandler },
            .mask = std.mem.zeroes(std.posix.sigset_t),
            .flags = std.posix.SA.SIGINFO | std.posix.SA.NODEFER,
        };
        const wrapSigaction = struct {
            fn call(sig: std.posix.SIG, sig_act: *const std.posix.Sigaction, old_act: *std.posix.Sigaction) void {
                const RT = @typeInfo(@TypeOf(std.posix.sigaction)).@"fn".return_type.?;
                if (comptime @typeInfo(RT) == .error_union) {
                    std.posix.sigaction(sig, sig_act, old_act) catch {};
                } else {
                    std.posix.sigaction(sig, sig_act, old_act);
                }
            }
        }.call;
        wrapSigaction(std.posix.SIG.SEGV, &act, &old_segv_act);
        wrapSigaction(std.posix.SIG.BUS, &act, &old_bus_act);
        wrapSigaction(std.posix.SIG.FPE, &act, &old_fpe_act);
        wrapSigaction(std.posix.SIG.ILL, &act, &old_ill_act);
        wrapSigaction(std.posix.SIG.TRAP, &act, &old_trap_act);

        var act_usr1: std.posix.Sigaction = .{
            .handler = .{ .sigaction = &sigusr1Handler },
            .mask = std.mem.zeroes(std.posix.sigset_t),
            .flags = std.posix.SA.SIGINFO | std.posix.SA.NODEFER,
        };
        wrapSigaction(std.posix.SIG.USR1, &act_usr1, &old_usr1_act);
    }
    traps_sigaction_installed.store(true, .release);
}

// Zero-Cost Hardware Safepoints
pub var hardware_safepoint_page: ?[*]u8 = null;

pub fn initHardwareSafepointPage() !void {
    if (@atomicLoad(?[*]u8, &hardware_safepoint_page, .acquire) != null) return;
    traps_init_mutex.lock();
    defer traps_init_mutex.unlock();
    if (@atomicLoad(?[*]u8, &hardware_safepoint_page, .acquire) != null) return;

    if (comptime builtin.os.tag == .windows) {
        const kernel32 = struct {
            pub extern "kernel32" fn VirtualAlloc(lpAddress: ?*anyopaque, dwSize: usize, flAllocationType: u32, flProtect: u32) callconv(.winapi) ?*anyopaque;
        };
        const MEM_COMMIT = 0x1000;
        const MEM_RESERVE = 0x2000;
        const PAGE_READONLY = 0x02;
        const ptr = kernel32.VirtualAlloc(null, 4096, MEM_COMMIT | MEM_RESERVE, PAGE_READONLY);
        if (ptr) |p| {
            @atomicStore(?[*]u8, &hardware_safepoint_page, @ptrCast(p), .release);
        } else {
            return error.SystemResources;
        }
    } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
        const c = struct {
            pub extern "c" fn mmap(addr: ?*anyopaque, length: usize, prot: c_int, flags: c_int, fd: c_int, offset: isize) ?*anyopaque;
        };
        const PROT_READ = 0x1;
        const MAP_PRIVATE = 0x02;
        // Darwin <sys/mman.h> defines MAP_ANON/MAP_ANONYMOUS as 0x1000 (0x0020 is MAP_RENAME);
        // Linux and other POSIX targets use 0x20.
        const MAP_ANONYMOUS: c_int = if (comptime builtin.os.tag == .macos) 0x1000 else 0x20;
        const ptr = c.mmap(null, 4096, PROT_READ, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (ptr != null and @intFromPtr(ptr) != @as(usize, @bitCast(@as(isize, -1)))) {
            @atomicStore(?[*]u8, &hardware_safepoint_page, @ptrCast(ptr), .release);
        } else {
            return error.SystemResources;
        }
    }
}

pub fn getOrInitHardwareSafepointPage() ?[*]u8 {
    if (@atomicLoad(?[*]u8, &hardware_safepoint_page, .acquire) == null) {
        initHardwareSafepointPage() catch {};
    }
    return @atomicLoad(?[*]u8, &hardware_safepoint_page, .acquire);
}

pub fn triggerHardwareSafepointPageFault(enable_trap: bool) void {
    if (@atomicLoad(?[*]u8, &hardware_safepoint_page, .acquire)) |page| {
        if (builtin.os.tag == .windows) {
            const kernel32 = struct {
                pub extern "kernel32" fn VirtualProtect(lpAddress: *anyopaque, dwSize: usize, flNewProtect: u32, lpflOldProtect: *u32) callconv(.winapi) i32;
            };
            const PAGE_NOACCESS = 0x01;
            const PAGE_READONLY = 0x02;
            var old: u32 = 0;
            _ = kernel32.VirtualProtect(page, 4096, if (enable_trap) PAGE_NOACCESS else PAGE_READONLY, &old);
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            const c = struct {
                pub extern "c" fn mprotect(addr: ?*anyopaque, len: usize, prot: c_int) c_int;
            };
            const prot_noaccess = std.posix.PROT{};
            const prot_readonly = std.posix.PROT{ .READ = true };
            _ = c.mprotect(page, 4096, @bitCast(if (enable_trap) prot_noaccess else prot_readonly));
        }
    }
}
