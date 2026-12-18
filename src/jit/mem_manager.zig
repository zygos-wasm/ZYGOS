const std = @import("std");
const builtin = @import("builtin");
const module_pkg = @import("../module.zig");
const traps = @import("../vm/traps.zig");
const UnwindRegistration = @import("unwind.zig").UnwindRegistration;

// JIT Memory Manager (W^X)

const use_apple_silicon_jit = (builtin.os.tag == .macos and builtin.cpu.arch == .aarch64);

inline fn enableWriteAccess() void {
    if (comptime use_apple_silicon_jit) {
        const c = struct {
            extern "c" fn pthread_jit_write_protect_np(value: c_int) void;
        };
        c.pthread_jit_write_protect_np(0);
    }
}

inline fn disableWriteAccess() void {
    if (comptime use_apple_silicon_jit) {
        const c = struct {
            extern "c" fn pthread_jit_write_protect_np(value: c_int) void;
        };
        c.pthread_jit_write_protect_np(1);
    }
}

fn protectRange(ptr: [*]u8, size: usize, writable: bool) !void {
    if (size == 0) return;
    if (comptime use_apple_silicon_jit) {
        if (writable) {
            enableWriteAccess();
        } else {
            disableWriteAccess();
        }
        return;
    }
    if (builtin.os.tag == .windows) {
        const kernel32 = struct {
            pub extern "kernel32" fn VirtualProtect(
                lpAddress: *anyopaque,
                dwSize: usize,
                flNewProtect: u32,
                lpflOldProtect: *u32,
            ) callconv(.winapi) i32;
        };
        const PAGE_READWRITE: u32 = 0x04;
        const PAGE_EXECUTE_READ: u32 = 0x20;
        var old: u32 = 0;
        const new_prot = if (writable) PAGE_READWRITE else PAGE_EXECUTE_READ;
        if (kernel32.VirtualProtect(@ptrCast(ptr), size, new_prot, &old) == 0) {
            return error.PermissionDenied;
        }
    } else if (comptime !builtin.cpu.arch.isWasm()) {
        const c = struct {
            pub extern "c" fn mprotect(addr: ?*anyopaque, len: usize, prot: c_int) c_int;
        };
        const prot_val = if (writable)
            std.posix.PROT{ .READ = true, .WRITE = true }
        else
            std.posix.PROT{ .READ = true, .EXEC = true };
        if (c.mprotect(@as(?*anyopaque, @ptrCast(ptr)), size, @bitCast(prot_val)) < 0) {
            const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
            if (err == .ACCES or err == .PERM) {
                return error.AccessDenied;
            }
            return error.PermissionDenied;
        }
    }
}

pub const JitMemory = struct {
    /// Pointer to mapped memory region
    ptr: [*]u8,
    /// Total allocated size (page-aligned)
    size: usize,
    /// Write cursor (next free offset)
    write_offset: usize = 0,
    /// Current protection state
    state: ProtectionState = .writable,
    /// Dynamic unwind registration
    unwind_reg: ?UnwindRegistration = null,
    allocator: std.mem.Allocator,
    interpreter_fallback: bool = false,
    mutex: module_pkg.BlockingMutex = .{},

    pub const ProtectionState = enum {
        writable, // RW - writable code region
        executable, // RX - executable, not writable
        freed, // Memory freed
    };

    /// Allocates a new JIT memory region with RW permissions (or MAP_JIT on Apple Silicon).
    pub fn alloc(allocator: std.mem.Allocator, requested_size: usize) !JitMemory {
        // Security validation: cap maximum size at 256 MB
        const max_jit_size = 256 * 1024 * 1024;
        if (requested_size > max_jit_size) return error.JitAllocationTooLarge;
        if (requested_size == 0) return error.JitAllocationZeroSize;

        const page_size = getPageSize();
        const aligned_size = std.mem.alignForward(usize, requested_size, page_size);

        if (builtin.os.tag == .windows) {
            const kernel32 = struct {
                pub extern "kernel32" fn VirtualAlloc(
                    lpAddress: ?*anyopaque,
                    dwSize: usize,
                    flAllocationType: u32,
                    flProtect: u32,
                ) callconv(.winapi) ?*anyopaque;
            };
            const MEM_COMMIT = 0x1000;
            const MEM_RESERVE = 0x2000;
            const PAGE_READWRITE = 0x04;

            const res = kernel32.VirtualAlloc(
                null,
                aligned_size,
                MEM_COMMIT | MEM_RESERVE,
                PAGE_READWRITE,
            ) orelse return error.OutOfMemory;

            return JitMemory{
                .ptr = @ptrCast(res),
                .size = aligned_size,
                .allocator = allocator,
            };
        } else if (comptime builtin.cpu.arch.isWasm()) {
            return error.Unsupported;
        } else {
            const posix = std.posix;
            const flags = if (comptime use_apple_silicon_jit)
                std.posix.MAP{ .TYPE = .PRIVATE, .ANONYMOUS = true, .JIT = true }
            else
                std.posix.MAP{ .TYPE = .PRIVATE, .ANONYMOUS = true };
            const prot = if (comptime use_apple_silicon_jit)
                std.posix.PROT{ .READ = true, .WRITE = true, .EXEC = true }
            else
                std.posix.PROT{ .READ = true, .WRITE = true };
            const mapped = posix.mmap(
                null,
                aligned_size,
                prot,
                flags,
                -1,
                0,
            ) catch |err| {
                if (comptime use_apple_silicon_jit) {
                    if (err == error.AccessDenied or err == error.PermissionDenied) {
                        const rw_mapped = try posix.mmap(
                            null,
                            aligned_size,
                            std.posix.PROT{ .READ = true, .WRITE = true },
                            std.posix.MAP{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                            -1,
                            0,
                        );
                        return JitMemory{
                            .ptr = rw_mapped.ptr,
                            .size = aligned_size,
                            .allocator = allocator,
                            .interpreter_fallback = true,
                        };
                    }
                }
                return err;
            };
            if (comptime use_apple_silicon_jit) {
                disableWriteAccess(); // Initialize in secure state (executable)
            }
            return JitMemory{
                .ptr = mapped.ptr,
                .size = aligned_size,
                .allocator = allocator,
            };
        }
    }

    /// Writes machine code into JIT region.
    /// Fails if memory is not in writable state.
    pub fn writeCode(self: *JitMemory, code: []const u8) !usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.state != .writable) return error.JitMemoryNotWritable;
        if (code.len > self.size or self.write_offset > self.size - code.len) return error.JitCodeOverflow;

        enableWriteAccess();
        defer disableWriteAccess();

        const offset = self.write_offset;
        @memcpy(self.ptr[offset .. offset + code.len], code);
        self.write_offset += code.len;
        return offset;
    }

    /// Transitions memory from RW to RX (W^X enforcement) using a custom protection primitive.
    /// Signals `interpreter_fallback = true` without leaking memory when W^X/RX is denied.
    pub fn protectAndFlushWith(
        self: *JitMemory,
        protect_fn: *const fn ([*]u8, usize, bool) anyerror!void,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.state != .writable) return error.JitMemoryAlreadyProtected;

        // I-Cache invalidation BEFORE transition to RX
        flushInstructionCache(self.ptr, self.write_offset);

        // Transition to RX
        if (comptime builtin.cpu.arch.isWasm()) {
            return error.Unsupported;
        } else if (!self.interpreter_fallback) {
            protect_fn(self.ptr, self.size, false) catch |err| {
                if (err == error.AccessDenied or err == error.PermissionDenied) {
                    self.interpreter_fallback = true;
                    self.state = .executable;
                    return;
                }
                return err;
            };
        }

        self.state = .executable;
        traps.registerJitCodeRegion(@intFromPtr(self.ptr), self.size);
    }

    /// Transitions memory from RW to RX (W^X enforcement).
    /// Also performs I-Cache invalidation.
    pub fn protectAndFlush(self: *JitMemory) !void {
        return self.protectAndFlushWith(protectRange);
    }

    /// Transitions executable state back to RW for patching / slab appends.
    pub fn makeWritable(self: *JitMemory) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.state == .freed) return error.JitMemoryNotWritable;
        if (self.state == .writable) return;

        if (comptime use_apple_silicon_jit) {
            enableWriteAccess();
        } else if (comptime !builtin.cpu.arch.isWasm()) {
            protectRange(self.ptr, self.size, true) catch return error.PermissionDenied;
        }
        self.state = .writable;
    }

    fn patchInstructionWord(self: *JitMemory, comptime T: type, offset: usize, new_word: T) !void {
        const word_bytes = @sizeOf(T);
        if (offset > self.size or word_bytes > self.size - offset) return error.JitCodeOverflow;
        if (offset % word_bytes != 0) return error.MemoryAddressNotAligned;

        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.state == .freed) return error.JitMemoryNotWritable;

        if (self.state == .writable or comptime use_apple_silicon_jit) {
            enableWriteAccess();
            defer disableWriteAccess();
            const ptr: *volatile T = @ptrCast(@alignCast(self.ptr + offset));
            @atomicStore(T, ptr, new_word, .release);
            flushInstructionCache(self.ptr + offset, word_bytes);
            return;
        }

        if (comptime builtin.cpu.arch.isWasm()) return error.Unsupported;

        const page_size = getPageSize();
        const page_addr = @intFromPtr(self.ptr + offset) & ~(page_size - 1);
        const page_ptr: [*]u8 = @ptrFromInt(page_addr);

        protectRange(page_ptr, page_size, true) catch return error.PermissionDenied;
        errdefer protectRange(page_ptr, page_size, false) catch {};

        const ptr: *volatile T = @ptrCast(@alignCast(self.ptr + offset));
        @atomicStore(T, ptr, new_word, .release);
        flushInstructionCache(self.ptr + offset, word_bytes);
        protectRange(page_ptr, page_size, false) catch return error.PermissionDenied;
    }

    pub fn patchInstructionWord32(self: *JitMemory, offset: usize, new_word: u32) !void {
        return self.patchInstructionWord(u32, offset, new_word);
    }

    pub fn patchInstructionWord64(self: *JitMemory, offset: usize, new_word: u64) !void {
        return self.patchInstructionWord(u64, offset, new_word);
    }

    /// Frees mapped memory.
    pub fn deinit(self: *JitMemory) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.state == .freed) return;
        traps.unregisterJitCodeRegion(@intFromPtr(self.ptr));

        // Unregister unwind info first
        if (self.unwind_reg) |*reg| {
            reg.deinit();
        }

        if (builtin.os.tag == .windows) {
            const kernel32 = struct {
                pub extern "kernel32" fn VirtualFree(
                    lpAddress: *anyopaque,
                    dwSize: usize,
                    dwFreeType: u32,
                ) callconv(.winapi) i32;
            };
            const MEM_RELEASE = 0x8000;
            _ = kernel32.VirtualFree(self.ptr, 0, MEM_RELEASE);
        } else if (comptime builtin.cpu.arch.isWasm()) {
            // No-op
        } else {
            std.posix.munmap(@alignCast(self.ptr[0..self.size]));
        }

        self.state = .freed;
    }

    /// Returns pointer to start of executable code.
    pub fn getExecutablePtr(self: *const JitMemory) [*]const u8 {
        return self.ptr;
    }

    /// Gets real OS page size at runtime.
    pub fn getPageSize() usize {
        if (comptime builtin.cpu.arch.isWasm()) {
            return 65536;
        } else if (comptime builtin.os.tag == .freestanding) {
            return std.heap.page_size_min;
        } else {
            return std.heap.pageSize();
        }
    }
};

// I-Cache Invalidation

pub fn flushInstructionCache(ptr: [*]u8, size: usize) void {
    if (size == 0) return;

    if (builtin.os.tag == .windows) {
        const kernel32 = struct {
            pub extern "kernel32" fn FlushInstructionCache(
                hProcess: ?*anyopaque,
                lpBaseAddress: *anyopaque,
                dwSize: usize,
            ) callconv(.winapi) i32;
            pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) ?*anyopaque;
        };
        _ = kernel32.FlushInstructionCache(
            kernel32.GetCurrentProcess(),
            ptr,
            size,
        );
    } else if (comptime builtin.cpu.arch == .riscv64) {
        if (comptime builtin.os.tag == .linux) {
            const start = @intFromPtr(ptr);
            const end = start + size;
            _ = std.os.linux.syscall3(.riscv_flush_icache, start, end, 0);
        }
        asm volatile ("fence.i" ::: .{ .memory = true });
    } else if (comptime builtin.os.tag != .freestanding) {
        const compiler_rt = struct {
            pub extern "c" fn __clear_cache(begin: ?*anyopaque, end: ?*anyopaque) void;
        };
        compiler_rt.__clear_cache(ptr, @ptrCast(ptr + size));
    } else if (comptime builtin.cpu.arch.isAARCH64()) {
        var dstart = @intFromPtr(ptr);
        const dend = dstart + size;
        var istart = @intFromPtr(ptr);
        const iend = istart + size;
        asm volatile (
            \\1:
            \\  dc cvau, %[daddr]
            \\  add %[daddr], %[daddr], #64
            \\  cmp %[daddr], %[dend]
            \\  b.lo 1b
            \\  dsb ish
            \\2:
            \\  ic ivau, %[iaddr]
            \\  add %[iaddr], %[iaddr], #64
            \\  cmp %[iaddr], %[iend]
            \\  b.lo 2b
            \\  dsb ish
            \\  isb
            : [daddr] "+r" (dstart),
              [iaddr] "+r" (istart),
            : [dend] "r" (dend),
              [iend] "r" (iend),
            : .{ .memory = true });
    }
}

// JIT Slab Allocator & Dead Code Sweeper

pub const SlabAllocation = struct {
    slab_idx: usize,
    offset: usize,
    size: usize,
    ptr: [*]u8,
    page_start: usize,
    range_len: usize,
};

pub const JitSlabAllocator = struct {
    allocator: std.mem.Allocator,
    slabs: std.ArrayList(JitMemory),
    default_slab_size: usize = 2 * 1024 * 1024, // 2MB per executable slab
    mutex: module_pkg.BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator) JitSlabAllocator {
        return .{
            .allocator = allocator,
            .slabs = .empty,
        };
    }

    pub fn deinit(self: *JitSlabAllocator) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.slabs.items) |*slab| {
            slab.deinit();
        }
        self.slabs.deinit(self.allocator);
    }

    /// Reserves writable space inside a slab without changing permissions of live RX pages.
    /// Call `publishCode` after emitting machine code into `alloc.ptr[0..alloc.size]`.
    pub fn reserveCode(self: *JitSlabAllocator, size: usize) !SlabAllocation {
        const alloc_size = @max(size, 1);
        const page_size = JitMemory.getPageSize();

        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.slabs.items, 0..) |*slab, idx| {
            slab.mutex.lock();
            var slab_state = slab.state;
            const cur_off = slab.write_offset;
            const slab_size = slab.size;
            slab.mutex.unlock();

            if (slab_state == .freed or cur_off > slab_size) continue;

            if (slab_state == .writable and cur_off > 0) {
                try slab.protectAndFlush();
                slab_state = .executable;
            }

            if (slab_state == .writable) {
                if (alloc_size <= slab_size) {
                    const page_end = @min(std.mem.alignForward(usize, alloc_size, page_size), slab_size);
                    slab.mutex.lock();
                    slab.write_offset = alloc_size;
                    if (comptime use_apple_silicon_jit) {
                        enableWriteAccess();
                    } else {
                        slab.state = .executable;
                    }
                    slab.mutex.unlock();
                    return .{
                        .slab_idx = idx,
                        .offset = 0,
                        .size = alloc_size,
                        .ptr = slab.ptr,
                        .page_start = 0,
                        .range_len = page_end,
                    };
                }
                continue;
            }

            if (comptime use_apple_silicon_jit) {
                if (alloc_size <= slab_size - cur_off) {
                    slab.mutex.lock();
                    enableWriteAccess();
                    slab.write_offset = cur_off + alloc_size;
                    slab.mutex.unlock();
                    return .{
                        .slab_idx = idx,
                        .offset = cur_off,
                        .size = alloc_size,
                        .ptr = slab.ptr + cur_off,
                        .page_start = cur_off,
                        .range_len = alloc_size,
                    };
                }
                continue;
            }

            const page_start = std.mem.alignForward(usize, cur_off, page_size);
            if (page_start <= slab_size and alloc_size <= slab_size - page_start) {
                const page_end = @min(std.mem.alignForward(usize, page_start + alloc_size, page_size), slab_size);
                const range_len = page_end - page_start;
                slab.mutex.lock();
                errdefer slab.mutex.unlock();
                if (range_len > 0) {
                    try protectRange(slab.ptr + page_start, range_len, true);
                }
                slab.write_offset = page_start + alloc_size;
                slab.mutex.unlock();
                return .{
                    .slab_idx = idx,
                    .offset = page_start,
                    .size = alloc_size,
                    .ptr = slab.ptr + page_start,
                    .page_start = page_start,
                    .range_len = range_len,
                };
            }
        }

        const slab_size = std.mem.alignForward(usize, @max(self.default_slab_size, alloc_size), page_size);
        var new_slab = try JitMemory.alloc(self.allocator, slab_size);
        errdefer new_slab.deinit();
        if (comptime use_apple_silicon_jit) {
            enableWriteAccess();
        }
        new_slab.state = .executable;
        new_slab.write_offset = alloc_size;
        const page_end = @min(std.mem.alignForward(usize, alloc_size, page_size), slab_size);
        const slab_idx = self.slabs.items.len;
        try self.slabs.append(self.allocator, new_slab);
        return .{
            .slab_idx = slab_idx,
            .offset = 0,
            .size = alloc_size,
            .ptr = new_slab.ptr,
            .page_start = 0,
            .range_len = page_end,
        };
    }

    /// Flushes instruction cache and restores RX protection on a reserved slab allocation.
    pub fn publishCode(self: *JitSlabAllocator, alloc: SlabAllocation, actual_len: usize) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (alloc.slab_idx >= self.slabs.items.len) return error.JitCodeOverflow;

        var slab = &self.slabs.items[alloc.slab_idx];
        slab.mutex.lock();
        defer slab.mutex.unlock();
        if (slab.state == .freed) return error.JitMemoryNotWritable;

        const flush_len = @min(actual_len, alloc.size);
        if (comptime use_apple_silicon_jit) {
            disableWriteAccess();
            flushInstructionCache(alloc.ptr, flush_len);
            slab.state = .executable;
        } else if (comptime !builtin.cpu.arch.isWasm()) {
            flushInstructionCache(alloc.ptr, flush_len);
            if (alloc.range_len > 0) {
                protectRange(slab.ptr + alloc.page_start, alloc.range_len, false) catch |err| {
                    if (err == error.AccessDenied or err == error.PermissionDenied) {
                        slab.interpreter_fallback = true;
                        slab.state = .executable;
                        return;
                    }
                    return err;
                };
            }
            slab.state = .executable;
        }
    }

    /// Allocates executable space for a JIT code block inside existing slabs
    /// without stripping EXEC permission from previously published pages.
    pub fn allocateCode(self: *JitSlabAllocator, code: []const u8) ![*]const u8 {
        const required_size = code.len;
        const page_size = JitMemory.getPageSize();

        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.slabs.items) |*slab| {
            slab.mutex.lock();
            const slab_state = slab.state;
            const cur_off = slab.write_offset;
            const slab_size = slab.size;
            slab.mutex.unlock();

            if (slab_state == .freed or cur_off > slab_size) continue;

            if (slab_state == .writable) {
                if (required_size <= slab_size - cur_off) {
                    const offset = try slab.writeCode(code);
                    try slab.protectAndFlush();
                    return slab.ptr + offset;
                }
                continue;
            }

            if (comptime use_apple_silicon_jit) {
                if (required_size <= slab_size - cur_off) {
                    slab.mutex.lock();
                    defer slab.mutex.unlock();
                    enableWriteAccess();
                    defer disableWriteAccess();
                    @memcpy(slab.ptr[cur_off .. cur_off + required_size], code);
                    slab.write_offset = cur_off + required_size;
                    flushInstructionCache(slab.ptr + cur_off, required_size);
                    return slab.ptr + cur_off;
                }
                continue;
            }

            // On mprotect/VirtualProtect targets, align to the next untouched page so live RX pages keep EXEC.
            const page_start = std.mem.alignForward(usize, cur_off, page_size);
            if (page_start <= slab_size and required_size <= slab_size - page_start) {
                const page_end = std.mem.alignForward(usize, page_start + required_size, page_size);
                const range_len = page_end - page_start;
                slab.mutex.lock();
                defer slab.mutex.unlock();
                if (range_len > 0) {
                    try protectRange(slab.ptr + page_start, range_len, true);
                    errdefer protectRange(slab.ptr + page_start, range_len, false) catch {};
                    @memcpy(slab.ptr[page_start .. page_start + required_size], code);
                    flushInstructionCache(slab.ptr + page_start, required_size);
                    protectRange(slab.ptr + page_start, range_len, false) catch |err| {
                        if (err == error.AccessDenied or err == error.PermissionDenied) {
                            slab.interpreter_fallback = true;
                        }
                        return err;
                    };
                }
                slab.write_offset = page_start + required_size;
                return slab.ptr + page_start;
            }
        }

        const slab_size = @max(self.default_slab_size, required_size);
        var new_slab = try JitMemory.alloc(self.allocator, slab_size);
        errdefer new_slab.deinit();
        const offset = try new_slab.writeCode(code);
        try new_slab.protectAndFlush();
        try self.slabs.append(self.allocator, new_slab);
        return new_slab.ptr + offset;
    }

    /// JIT unused / dead code sweeper returning reclaimed byte count.
    /// Inspects which slabs have no active pointers and safely frees or recycles them.
    pub fn sweepDeadCodeBytes(self: *JitSlabAllocator, active_ptrs: []const [*]const u8) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var freed_bytes: usize = 0;
        var i: usize = 0;
        while (i < self.slabs.items.len) {
            var slab = &self.slabs.items[i];
            const slab_start = @intFromPtr(slab.ptr);
            const slab_end = slab_start + slab.size;

            var is_active = false;
            for (active_ptrs) |ptr| {
                const p = @intFromPtr(ptr);
                if (p >= slab_start and p < slab_end) {
                    is_active = true;
                    break;
                }
            }

            if (!is_active) {
                if (self.slabs.items.len > 1) {
                    freed_bytes += slab.size;
                    slab.deinit();
                    _ = self.slabs.orderedRemove(i);
                    continue;
                } else if (slab.write_offset > 0) {
                    const prev_used = slab.write_offset;
                    if (slab.makeWritable()) |_| {
                        traps.notifyCodeRetired(@intFromPtr(slab.ptr), prev_used);
                        slab.write_offset = 0;
                        freed_bytes += prev_used;
                    } else |_| {}
                }
            }
            i += 1;
        }
        return freed_bytes;
    }

    /// JIT unused / dead code sweeper.
    /// Inspects which slabs have no active pointers and recycles them.
    pub fn sweepDeadCode(self: *JitSlabAllocator, active_ptrs: []const [*]const u8) void {
        _ = self.sweepDeadCodeBytes(active_ptrs);
    }

    /// JIT Code Defragmentation and compaction.
    pub fn compactJitSlabs(self: *JitSlabAllocator, active_ptrs: []const [*]const u8) !usize {
        _ = self.sweepDeadCodeBytes(active_ptrs);
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.slabs.items.len;
    }
};
