//! Software Bounds Checking for No-MMU Embedded and IoT Targets
//!
//! Problem: Phases 21 and 28 rely on hardware memory traps (sigaction/VEH)
//! for zero-cost bounds checking in linear memory. This requires MMU support
//! and the ability to map guard pages with PROT_NONE/PAGE_NOACCESS.
//!
//! On embedded targets (Cortex-M, RISC-V without Sv39, bare-metal WASM),
//! there is no virtual memory and no OS page fault delivery. Execution would
//! silently corrupt host memory on OOB access instead of trapping cleanly.
//!
//! Solution: A transparent `BoundsChecker` that:
//!   1. At runtime, detects whether hardware guard-page traps are available.
//!   2. If hardware traps unavailable (no-MMU), switches to explicit software
//!      bounds checks inserted before every linear memory access.
//!   3. Provides a unified `memAccess` API used by the VM interpreter and JIT
//!      fallback path — the caller never needs to know which mode is active.
//!   4. On no-MMU targets, compiles the interpreter loop with explicit checks
//!      and disables the JIT (no executable memory either).

const std = @import("std");
const builtin = @import("builtin");

/// Detection result for hardware trap availability.
pub const HardwareTrapMode = enum {
    /// Full hardware guard-page traps via OS (sigaction / VEH).
    /// Bounds checking is zero-cost — the MMU does it.
    hardware_mmu,
    /// Software-emulated bounds checks. Used on:
    ///   - Bare-metal embedded (Cortex-M, RISC-V no-MMU)
    ///   - WASM-in-WASM (freestanding target)
    ///   - Environments where mmap(PROT_EXEC) fails (sandboxed runners)
    software_explicit,
};

/// Detect at runtime which bounds-checking mode is available.
/// Cached after first call (atomic store) for hot-path performance.
pub fn detectHardwareTrapMode() HardwareTrapMode {
    // 32-bit address spaces cannot host an 8 GiB virtual guard reservation.
    if (comptime @sizeOf(usize) < 8) return .software_explicit;

    // WASM targets never have MMU access
    if (comptime builtin.cpu.arch.isWasm()) return .software_explicit;

    // Freestanding (bare-metal): no OS, no MMU mapping
    if (comptime builtin.os.tag == .freestanding) return .software_explicit;

    // Try to detect at runtime by probing a small mmap with PROT_NONE guard
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        const page_size: usize = 4096;
        const result = std.posix.mmap(
            null,
            page_size,
            std.posix.PROT{},
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        ) catch return .software_explicit;
        std.posix.munmap(result);
        return .hardware_mmu;
    }

    if (comptime builtin.os.tag == .windows) {
        // Try VirtualAlloc with PAGE_NOACCESS as a probe
        const kernel32 = struct {
            pub extern "kernel32" fn VirtualAlloc(
                lpAddress: ?*anyopaque,
                dwSize: usize,
                flAllocationType: u32,
                flProtect: u32,
            ) callconv(.winapi) ?*anyopaque;
            pub extern "kernel32" fn VirtualFree(
                lpAddress: *anyopaque,
                dwSize: usize,
                dwFreeType: u32,
            ) callconv(.winapi) i32;
        };
        const MEM_COMMIT = 0x1000;
        const MEM_RESERVE = 0x2000;
        const MEM_RELEASE = 0x8000;
        const PAGE_NOACCESS = 0x01;
        const probe = kernel32.VirtualAlloc(null, 4096, MEM_COMMIT | MEM_RESERVE, PAGE_NOACCESS);
        if (probe) |p| {
            _ = kernel32.VirtualFree(p, 0, MEM_RELEASE);
            return .hardware_mmu;
        }
        return .software_explicit;
    }

    // Conservative default: assume software-only for unknown targets
    return .software_explicit;
}

/// Cached runtime detection result (lazily initialized).
var detected_mode: ?HardwareTrapMode = null;
var init_state = std.atomic.Value(u32).init(0);

fn initDetection() void {
    detected_mode = detectHardwareTrapMode();
}

pub fn forceModeForTest(mode: HardwareTrapMode) void {
    detected_mode = mode;
    init_state.store(2, .release);
}

pub fn getMode() HardwareTrapMode {
    if (init_state.load(.acquire) == 2) {
        return detected_mode.?;
    }
    if (init_state.cmpxchgStrong(0, 1, .acquire, .acquire)) |_| {
        while (init_state.load(.acquire) != 2) {
            std.atomic.spinLoopHint();
        }
    } else {
        initDetection();
        init_state.store(2, .release);
    }
    return detected_mode.?;
}

/// Linear memory bounds checker.
/// Provides a unified API for both hardware-MMU and software bounds check modes.
pub const BoundsChecker = struct {
    mode: HardwareTrapMode,
    /// Linear memory base pointer
    mem_base: [*]u8,
    /// Current committed memory size in bytes
    mem_size: usize,

    pub fn init(mem_base: [*]u8, mem_size: usize) BoundsChecker {
        return initWithMode(getMode(), mem_base, mem_size);
    }

    /// Construct a BoundsChecker bound to the actual backing mode of the memory.
    /// Callers without hardware guard pages MUST pass `.software_explicit`.
    pub fn initWithMode(mode: HardwareTrapMode, mem_base: [*]u8, mem_size: usize) BoundsChecker {
        return .{
            .mode = mode,
            .mem_base = mem_base,
            .mem_size = mem_size,
        };
    }

    /// Returns a branchless 64-bit mask that is ~0 if the offset + len is in bounds, and 0 otherwise.
    /// Employs native inline assembly on x86_64 and AArch64 to guarantee the compiler does not
    /// generate speculative branch instructions.
    pub inline fn getSpectreMask(self: *const BoundsChecker, offset: u64, len: usize) u64 {
        const limit: u64 = switch (self.mode) {
            .hardware_mmu => 8 * 1024 * 1024 * 1024,
            .software_explicit => @as(u64, self.mem_size),
        };
        if (comptime builtin.cpu.arch == .x86_64) {
            var mask: u64 = undefined;
            var tmp: u64 = limit;
            var tmp2: u64 = undefined;
            asm volatile (
                \\ sub %[offset], %[tmp]
                \\ sbb %[mask], %[mask]
                \\ cmp %[len], %[tmp]
                \\ sbb %[tmp2], %[tmp2]
                \\ or %[tmp2], %[mask]
                \\ not %[mask]
                : [mask] "=&r" (mask),
                  [tmp] "+r" (tmp),
                  [tmp2] "=&r" (tmp2),
                : [offset] "r" (offset),
                  [len] "r" (@as(u64, len)),
                : .{ .cc = true });
            return mask;
        } else if (comptime builtin.cpu.arch == .aarch64) {
            var mask: u64 = undefined;
            var tmp: u64 = undefined;
            var cond1: u64 = undefined;
            var cond2: u64 = undefined;
            asm volatile (
                \\ subs %[tmp], %[limit], %[offset]
                \\ cset %[cond1], hs
                \\ cmp %[tmp], %[len]
                \\ cset %[cond2], hs
                \\ and %[cond1], %[cond1], %[cond2]
                \\ neg %[mask], %[cond1]
                : [mask] "=r" (mask),
                  [tmp] "=&r" (tmp),
                  [cond1] "=&r" (cond1),
                  [cond2] "=&r" (cond2),
                : [offset] "r" (offset),
                  [limit] "r" (limit),
                  [len] "r" (@as(u64, len)),
                : .{ .nzcv = true });
            return mask;
        } else {
            // Portable branchless fallback for other architectures
            const cond1 = @intFromBool(offset <= limit);
            const diff = limit -% offset;
            const cond2 = @intFromBool(diff >= len);
            const cond = cond1 & cond2;
            return 0 -% @as(u64, cond);
        }
    }

    /// Updates the tracked memory size (after grow_memory).
    pub fn updateSize(self: *BoundsChecker, new_size: usize) void {
        self.mem_size = new_size;
    }

    /// Validates a memory access [offset .. offset + len].
    /// In hardware_mmu mode: no-op — the OS guard page will trap OOB.
    /// In software_explicit mode: explicit range check, returns error on OOB.
    pub inline fn checkAccess(
        self: *const BoundsChecker,
        offset: u64,
        len: usize,
    ) error{MemoryOutOfBounds}!void {
        switch (self.mode) {
            .hardware_mmu => {
                // Hardware handles up to RESERVATION_SIZE (8GB). We must ensure
                // the access is within the 8GB reservation to avoid accessing other mappings.
                if (offset > 8 * 1024 * 1024 * 1024) return error.MemoryOutOfBounds;
                if (8 * 1024 * 1024 * 1024 - offset < len) return error.MemoryOutOfBounds;
            },
            .software_explicit => {
                // Full software bounds check
                if (offset > self.mem_size) return error.MemoryOutOfBounds;
                if (self.mem_size - @as(usize, @intCast(offset)) < len) return error.MemoryOutOfBounds;
            },
        }
    }

    fn UnsignedBits(comptime T: type) type {
        return switch (@bitSizeOf(T)) {
            8 => u8,
            16 => u16,
            32 => u32,
            64 => u64,
            128 => u128,
            else => @compileError("unsupported linear memory element bit width"),
        };
    }

    /// Convert a raw value read from WebAssembly little-endian linear memory
    /// into host byte order for the given `endian`. Zero-cost on little-endian hosts.
    pub inline fn fromLittleEndianFor(comptime endian: std.builtin.Endian, comptime T: type, raw: T) T {
        if (comptime endian == .little or @sizeOf(T) <= 1) return raw;
        const U = UnsignedBits(T);
        return @bitCast(@byteSwap(@as(U, @bitCast(raw))));
    }

    /// Convert a host-order value into WebAssembly little-endian linear memory
    /// byte order for the given `endian`. Zero-cost on little-endian hosts.
    pub inline fn toLittleEndianFor(comptime endian: std.builtin.Endian, comptime T: type, value: T) T {
        if (comptime endian == .little or @sizeOf(T) <= 1) return value;
        const U = UnsignedBits(T);
        return @bitCast(@byteSwap(@as(U, @bitCast(value))));
    }

    /// Read `T` from linear memory at byte `offset` in WebAssembly little-endian order.
    /// Performs bounds checking according to the active mode.
    pub inline fn readUnaligned(
        self: *const BoundsChecker,
        comptime T: type,
        offset: u64,
    ) error{MemoryOutOfBounds}!T {
        try self.checkAccess(offset, @sizeOf(T));
        const mask = self.getSpectreMask(offset, @sizeOf(T));
        const safe_offset = offset & mask;
        const U = UnsignedBits(T);
        const ptr: *align(1) const U = @ptrCast(self.mem_base + @as(usize, @intCast(safe_offset)));
        return @bitCast(fromLittleEndianFor(builtin.cpu.arch.endian(), U, ptr.*));
    }

    /// Write `value: T` to linear memory at byte `offset` in WebAssembly little-endian order.
    pub inline fn writeUnaligned(
        self: *const BoundsChecker,
        comptime T: type,
        offset: u64,
        value: T,
    ) error{MemoryOutOfBounds}!void {
        try self.checkAccess(offset, @sizeOf(T));
        const mask = self.getSpectreMask(offset, @sizeOf(T));
        const safe_offset = offset & mask;
        const U = UnsignedBits(T);
        const ptr: *align(1) U = @ptrCast(self.mem_base + @as(usize, @intCast(safe_offset)));
        ptr.* = toLittleEndianFor(builtin.cpu.arch.endian(), U, @as(U, @bitCast(value)));
    }

    /// Copy `len` bytes from linear memory starting at `src_offset` to `dst`.
    pub fn readSlice(
        self: *const BoundsChecker,
        dst: []u8,
        src_offset: u64,
    ) error{MemoryOutOfBounds}!void {
        try self.checkAccess(src_offset, dst.len);
        const mask = self.getSpectreMask(src_offset, dst.len);
        const safe_src_offset = src_offset & mask;
        @memcpy(dst, self.mem_base[@as(usize, @intCast(safe_src_offset))..][0..dst.len]);
    }

    /// Copy `src` bytes into linear memory starting at `dst_offset`.
    pub fn writeSlice(
        self: *const BoundsChecker,
        dst_offset: u64,
        src: []const u8,
    ) error{MemoryOutOfBounds}!void {
        try self.checkAccess(dst_offset, src.len);
        const mask = self.getSpectreMask(dst_offset, src.len);
        const safe_dst_offset = dst_offset & mask;
        @memcpy(self.mem_base[@as(usize, @intCast(safe_dst_offset))..][0..src.len], src);
    }
};

/// Software-bounds-safe memory page allocator for no-MMU targets.
/// Replaces `mmap`/`VirtualAlloc` with simple heap allocation and
/// provides a tracking structure compatible with the VM's MemoryInstance.
pub const SoftwareMemory = struct {
    data: []u8,
    allocator: std.mem.Allocator,
    max_pages: u32,
    current_pages: u32,

    pub const PAGE_SIZE: usize = 65536;

    /// Allocate initial memory with `initial_pages` pages.
    pub fn alloc(
        allocator: std.mem.Allocator,
        initial_pages: u32,
        max_pages: u32,
    ) !SoftwareMemory {
        const size = @as(usize, initial_pages) * PAGE_SIZE;
        const data = try allocator.alloc(u8, size);
        @memset(data, 0);
        return .{
            .data = data,
            .allocator = allocator,
            .max_pages = max_pages,
            .current_pages = initial_pages,
        };
    }

    /// Grow memory by `delta_pages`. Returns previous page count or -1 on failure.
    pub fn grow(self: *SoftwareMemory, delta_pages: u32) i64 {
        const prev = self.current_pages;
        const new_pages = prev + delta_pages;
        if (new_pages > self.max_pages) return -1;

        const new_size = @as(usize, new_pages) * PAGE_SIZE;
        const old_data = self.data;
        self.data = self.allocator.realloc(self.data, new_size) catch return -1;
        // Zero-fill newly added pages
        @memset(self.data[old_data.len..], 0);
        self.current_pages = new_pages;
        return @intCast(prev);
    }

    pub fn deinit(self: *SoftwareMemory) void {
        self.allocator.free(self.data);
    }

    pub fn boundsChecker(self: *const SoftwareMemory) BoundsChecker {
        return BoundsChecker.initWithMode(.software_explicit, self.data.ptr, self.data.len);
    }
};

test "BoundsChecker - software mode OOB detection" {
    var mem_data: [1024]u8 = @splat(0);
    const checker = BoundsChecker{
        .mode = .software_explicit,
        .mem_base = &mem_data,
        .mem_size = mem_data.len,
    };

    // Valid access
    try checker.checkAccess(0, 4);
    try checker.checkAccess(1020, 4);

    // OOB
    try std.testing.expectError(error.MemoryOutOfBounds, checker.checkAccess(1021, 4));
    try std.testing.expectError(error.MemoryOutOfBounds, checker.checkAccess(2000, 1));
}

test "BoundsChecker - software mode read/write" {
    var mem_data: [256]u8 = @splat(0);
    const checker = BoundsChecker{
        .mode = .software_explicit,
        .mem_base = &mem_data,
        .mem_size = mem_data.len,
    };

    try checker.writeUnaligned(u32, 0, 0xDEADBEEF);
    const val = try checker.readUnaligned(u32, 0);
    try std.testing.expectEqual(@as(u32, 0xDEADBEEF), val);

    // OOB write
    try std.testing.expectError(error.MemoryOutOfBounds, checker.writeUnaligned(u32, 254, 42));
}

test "SoftwareMemory - grow" {
    const alloc = std.testing.allocator;
    var mem = try SoftwareMemory.alloc(alloc, 1, 4);
    defer mem.deinit();

    try std.testing.expectEqual(@as(u32, 1), mem.current_pages);
    const prev = mem.grow(1);
    try std.testing.expectEqual(@as(i64, 1), prev);
    try std.testing.expectEqual(@as(u32, 2), mem.current_pages);

    // Exceed max
    const fail = mem.grow(10);
    try std.testing.expectEqual(@as(i64, -1), fail);
}

test "detectHardwareTrapMode - returns valid mode" {
    const mode = detectHardwareTrapMode();
    // Just verify it returns a valid enum (compile-time check)
    try std.testing.expect(mode == .hardware_mmu or mode == .software_explicit);
}
