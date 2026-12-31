const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const module = @import("module.zig");
const errors = @import("errors.zig");
const validator = @import("validator.zig");
const vm = @import("vm.zig");
const jit = @import("jit.zig");
const traps = @import("vm/traps.zig");

pub const MAX_CALL_STACK_DEPTH: u64 = 1024;

pub threadlocal var is_trap_jmp_armed: bool = false;

const RetiredMemoryNode = struct {
    ptr: [*]u8,
    size: usize,
    next: ?*RetiredMemoryNode,
};

pub const VmContext = extern struct {
    memory_base: ?[*]u8,
    memory_size: usize,
    globals: ?[*]i64,
    epoch_ptr: ?*align(8) const volatile u64,
    epoch_deadline: u64,
    stack_depth: usize,
    imported_funcs: ?[*]const *const anyopaque,
    trap_oob_ptr: *const fn (?*anyopaque) callconv(.c) void,
    trap_epoch_ptr: *const fn (?*anyopaque) callconv(.c) void,
    trap_stack_ptr: *const fn (?*anyopaque) callconv(.c) void,
    memory_grow_ptr: ?*const fn (*VmContext, u32) callconv(.c) i32 = null,
    memory_max_pages: u32 = 65536,
    memory_mutex: u32 = 0,
    retired_allocs: ?*anyopaque = null,
    owns_current_memory: u32 = 0,
    tls_base_ptr: ?*const fn (*VmContext) callconv(.c) u64 = null,
    tls_store: ?*anyopaque = null,
    tls_instance: ?*anyopaque = null,
};

fn lockVmctxMemoryMutex(mutex_ptr: *u32) void {
    if (comptime builtin.os.tag == .linux) {
        if (@cmpxchgStrong(u32, mutex_ptr, 0, 1, .acquire, .monotonic) == null) return;
        while (@atomicRmw(u32, mutex_ptr, .Xchg, 2, .acquire) != 0) {
            _ = @import("sync/futex_linux.zig").wait(mutex_ptr, 2, null);
        }
    } else if (comptime builtin.os.tag == .windows) {
        if (@cmpxchgStrong(u32, mutex_ptr, 0, 1, .acquire, .monotonic) == null) return;
        while (@atomicRmw(u32, mutex_ptr, .Xchg, 2, .acquire) != 0) {
            const expected: u32 = 2;
            _ = std.os.windows.ntdll.RtlWaitOnAddress(mutex_ptr, &expected, @sizeOf(u32), null);
        }
    } else {
        while (@cmpxchgWeak(u32, mutex_ptr, 0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }
}

fn unlockVmctxMemoryMutex(mutex_ptr: *u32) void {
    if (comptime builtin.os.tag == .linux) {
        if (@atomicRmw(u32, mutex_ptr, .Xchg, 0, .release) == 2) {
            _ = @import("sync/futex_linux.zig").wake(mutex_ptr, 1);
        }
    } else if (comptime builtin.os.tag == .windows) {
        if (@atomicRmw(u32, mutex_ptr, .Xchg, 0, .release) == 2) {
            std.os.windows.ntdll.RtlWakeAddressSingle(mutex_ptr);
        }
    } else {
        @atomicStore(u32, mutex_ptr, 0, .release);
    }
}

fn releaseOsMemory(ptr: [*]u8, size: usize) void {
    if (comptime builtin.os.tag == .windows) {
        const MEM_RELEASE = 0x8000;
        _ = windows_VirtualFree(ptr, 0, MEM_RELEASE);
    } else if (size > 0) {
        std.posix.munmap(@as([*]align(std.heap.page_size_min) u8, @alignCast(ptr))[0..size]);
    }
}

pub fn freeVmContextMemory(vmctx: *VmContext) void {
    lockVmctxMemoryMutex(&vmctx.memory_mutex);
    defer unlockVmctxMemoryMutex(&vmctx.memory_mutex);

    const base_opt = @atomicLoad(?[*]u8, &vmctx.memory_base, .acquire);
    const size = @atomicLoad(usize, &vmctx.memory_size, .acquire);
    const owned = vmctx.owns_current_memory != 0;
    @atomicStore(?[*]u8, &vmctx.memory_base, null, .release);
    @atomicStore(usize, &vmctx.memory_size, 0, .release);
    vmctx.owns_current_memory = 0;

    if (owned) {
        if (base_opt) |base| {
            releaseOsMemory(base, size);
        }
    }

    var cur: ?*RetiredMemoryNode = @ptrCast(@alignCast(vmctx.retired_allocs));
    vmctx.retired_allocs = null;
    while (cur) |node| {
        const next = node.next;
        releaseOsMemory(node.ptr, node.size);
        std.heap.page_allocator.destroy(node);
        cur = next;
    }
}

pub fn trapOobHandler(_: ?*anyopaque) callconv(.c) void {
    if (is_trap_jmp_armed) {
        traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    }
    @trap();
}

pub fn trapEpochHandler(_: ?*anyopaque) callconv(.c) void {
    if (is_trap_jmp_armed) {
        traps.zygosLongJmp(&traps.active_jmp_buf, 3);
    }
    @trap();
}

pub fn trapStackHandler(_: ?*anyopaque) callconv(.c) void {
    if (is_trap_jmp_armed) {
        traps.zygosLongJmp(&traps.active_jmp_buf, 4);
    }
    @trap();
}

pub fn dummyTrapHandler(vmctx: ?*anyopaque) callconv(.c) void {
    trapOobHandler(vmctx);
}

pub fn aotMemoryGrowRuntimeHelper(vmctx: *VmContext, delta_pages: u32) callconv(.c) i32 {
    const page_size: usize = 65536;
    lockVmctxMemoryMutex(&vmctx.memory_mutex);
    defer unlockVmctxMemoryMutex(&vmctx.memory_mutex);

    const old_bytes = @atomicLoad(usize, &vmctx.memory_size, .acquire);
    const old_base_opt = @atomicLoad(?[*]u8, &vmctx.memory_base, .acquire);
    const current_pages = old_bytes / page_size;
    if (delta_pages == 0) {
        return std.math.cast(i32, current_pages) orelse -1;
    }
    const target_pages = std.math.add(usize, current_pages, delta_pages) catch return -1;
    if (target_pages > vmctx.memory_max_pages or target_pages > 65536) {
        return -1;
    }
    const target_bytes = std.math.mul(usize, target_pages, page_size) catch return -1;

    var retire_node: ?*RetiredMemoryNode = null;
    if (old_base_opt != null and vmctx.owns_current_memory != 0) {
        retire_node = std.heap.page_allocator.create(RetiredMemoryNode) catch return -1;
    }

    var new_base: [*]u8 = undefined;
    if (comptime builtin.os.tag == .windows) {
        const MEM_COMMIT = 0x1000;
        const MEM_RESERVE = 0x2000;
        const PAGE_READWRITE = 0x04;
        const ptr = windows_VirtualAlloc(null, target_bytes, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
        if (ptr == null) {
            if (retire_node) |n| std.heap.page_allocator.destroy(n);
            return -1;
        }
        new_base = @ptrCast(ptr.?);
    } else {
        const ptr = std.posix.mmap(
            null,
            target_bytes,
            std.posix.PROT{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        ) catch {
            if (retire_node) |n| std.heap.page_allocator.destroy(n);
            return -1;
        };
        new_base = ptr.ptr;
    }

    if (old_base_opt) |old_base| {
        const copy_bytes = @min(old_bytes, target_bytes);
        if (copy_bytes > 0) {
            @memcpy(new_base[0..copy_bytes], old_base[0..copy_bytes]);
        }
        if (target_bytes > copy_bytes) {
            @memset(new_base[copy_bytes..target_bytes], 0);
        }
        @atomicStore(?[*]u8, &vmctx.memory_base, new_base, .release);
        @atomicStore(usize, &vmctx.memory_size, target_bytes, .release);

        // Retire old OS buffer lazily until freeVmContextMemory so concurrent readers never hit UAF.
        if (retire_node) |node| {
            node.* = .{
                .ptr = old_base,
                .size = old_bytes,
                .next = @ptrCast(@alignCast(vmctx.retired_allocs)),
            };
            vmctx.retired_allocs = node;
        }
    } else {
        @memset(new_base[0..target_bytes], 0);
        @atomicStore(?[*]u8, &vmctx.memory_base, new_base, .release);
        @atomicStore(usize, &vmctx.memory_size, target_bytes, .release);
    }

    vmctx.owns_current_memory = 1;
    return std.math.cast(i32, current_pages) orelse -1;
}

/// Guest TLS base for the calling thread (thread.tls_base, 0xFE 0x51):
/// the block the thread manager registered for this thread on the
/// instance bound into the context, or the static base when the
/// calling thread owns no block (the main context). The calling
/// thread is identified through the interpreter running on this OS
/// thread, the same channel the interpreter's own tls_base arm reads
/// its thread id from; with no interpreter on the thread the read is
/// the main context's. A context with no bound store and instance
/// has no registry and no declaration to read, and yields 0 -- the
/// same value a bound instance without a usable declaration yields.
/// Mirrors the interpreter arm in vm/instructions/atomic.zig.
pub fn aotTlsBaseRuntimeHelper(vmctx: *VmContext) callconv(.c) u64 {
    const store_opaque = vmctx.tls_store orelse return 0;
    const instance_opaque = vmctx.tls_instance orelse return 0;
    const store: *vm.Store = @ptrCast(@alignCast(store_opaque));
    const instance: *vm.Instance = @ptrCast(@alignCast(instance_opaque));
    const interp_mod = @import("vm/interpreter.zig");
    const tid: i32 = if (interp_mod.active_interpreter) |interp| interp.thread_id else 0;
    return store.thread_manager.tlsBaseFor(tid, instance) orelse
        @import("vm/guest_tls.zig").staticBase(store, instance);
}

pub const ExecutableMemory = @import("aot/memory.zig").ExecutableMemory;
pub const binary_image = @import("aot/binary_image.zig");
pub const standalone_packager = @import("aot/standalone_packager.zig");

const windows_VirtualAlloc = if (builtin.os.tag == .windows) struct {
    pub extern "kernel32" fn VirtualAlloc(
        lpAddress: ?*anyopaque,
        dwSize: usize,
        flAllocationType: u32,
        flProtect: u32,
    ) callconv(.winapi) ?*anyopaque;
}.VirtualAlloc else struct {
    pub fn dummy(_: ?*anyopaque, _: usize, _: u32, _: u32) ?*anyopaque {
        return null;
    }
}.dummy;

const windows_VirtualFree = if (builtin.os.tag == .windows) struct {
    pub extern "kernel32" fn VirtualFree(
        lpAddress: *anyopaque,
        dwSize: usize,
        dwFreeType: u32,
    ) callconv(.winapi) i32;
}.VirtualFree else struct {
    pub fn dummy(_: *anyopaque, _: usize, _: u32) i32 {
        return 0;
    }
}.dummy;

pub const dist_cache = @import("aot/dist_cache.zig");
pub const compilation_cache = @import("aot/compilation_cache.zig");
pub const CompilationCache = compilation_cache.CompilationCache;
pub const AotInstance = @import("aot/instance.zig").AotInstance;

pub const compiler = @import("aot/compiler.zig");
pub const AotCompiler = compiler.AotCompiler;
pub const ensureSingleMemory = compiler.AotCompiler.ensureSingleMemory;
pub const emit_arm64 = @import("aot/emit_arm64.zig");

pub fn compileModule(allocator: std.mem.Allocator, mod: *const module.Module) !AotInstance {
    var val = validator.Validator.init(allocator, mod);
    try val.validate();
    return compileModuleUnchecked(allocator, mod);
}

/// Compiles a module that the caller has already validated.
///
/// This is the internal route for callers that ran the validator on
/// the same module themselves and must not pay for a second
/// validation. Compiling an unvalidated module can emit code for
/// programs the specification rejects.
pub fn compileModuleUnchecked(allocator: std.mem.Allocator, mod: *const module.Module) !AotInstance {
    try ensureSingleMemory(mod);
    var comp = AotCompiler.init(allocator);
    return try comp.compile(mod);
}

pub const LlvmTier3Engine = @import("aot/llvm_tier3.zig").LlvmTier3Engine;
pub const LlvmTier3Config = @import("aot/llvm_tier3.zig").LlvmTier3Config;
pub const LlvmJitMemoryManager = @import("aot/llvm_tier3.zig").LlvmJitMemoryManager;
pub const PgoExecutionStats = @import("aot/llvm_tier3.zig").PgoExecutionStats;
pub const canonicalizeNanFma = @import("aot/llvm_tier3.zig").canonicalizeNanFma;
