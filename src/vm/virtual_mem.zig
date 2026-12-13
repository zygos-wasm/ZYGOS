const std = @import("std");
const builtin = @import("builtin");

extern "kernel32" fn VirtualAlloc(
    lpAddress: ?*anyopaque,
    dwSize: usize,
    flAllocationType: u32,
    flProtect: u32,
) callconv(.winapi) ?*anyopaque;

extern "kernel32" fn VirtualFree(
    lpAddress: *anyopaque,
    dwSize: usize,
    dwFreeType: u32,
) callconv(.winapi) i32;

extern "kernel32" fn CreateFileMappingA(
    hFile: ?*anyopaque,
    lpFileMappingAttributes: ?*anyopaque,
    flProtect: u32,
    dwMaximumSizeHigh: u32,
    dwMaximumSizeLow: u32,
    lpName: ?[*:0]const u8,
) callconv(.winapi) ?*anyopaque;

extern "kernel32" fn MapViewOfFileEx(
    hFileMappingObject: *anyopaque,
    dwDesiredAccess: u32,
    dwFileOffsetHigh: u32,
    dwFileOffsetLow: u32,
    dwNumberOfBytesToMap: usize,
    lpBaseAddress: ?*anyopaque,
) callconv(.winapi) ?*anyopaque;

extern "kernel32" fn UnmapViewOfFile(
    lpBaseAddress: *anyopaque,
) callconv(.winapi) i32;

extern "kernel32" fn CloseHandle(
    hObject: *anyopaque,
) callconv(.winapi) i32;

extern "kernel32" fn VirtualLock(
    lpAddress: *anyopaque,
    dwSize: usize,
) callconv(.winapi) i32;

extern "kernel32" fn VirtualUnlock(
    lpAddress: *anyopaque,
    dwSize: usize,
) callconv(.winapi) i32;

const FILE_MAP_WRITE = 0x0002;
const FILE_MAP_COPY = 0x0001;
const MEM_RESERVE = 0x00002000;
const MEM_COMMIT = 0x00001000;
const MEM_RELEASE = 0x00008000;
const PAGE_NOACCESS = 0x01;
const PAGE_READWRITE = 0x04;

/// How many memories have fallen back to keyless protection because
/// protection-key allocation failed at init (Linux only). The fallback in
/// VirtualMemory.init is deliberate but must stay observable — see
/// VirtualMemory.keyless_fallback.
pub var keyless_fallback_count = std.atomic.Value(u32).init(0);

/// OS Native Virtual Memory Manager.
/// Allows massive virtual address reservation (e.g. 8GB) with Guard Pages for OOB detection via hardware.
pub const VirtualMemory = struct {
    base_ptr: [*]u8,
    reserved_size: usize,
    committed_size: usize,
    allocator: std.mem.Allocator,
    backing_handle: ?*anyopaque = null,
    owns_backing_handle: bool = false,
    sandbox: ?@import("hardware_sandbox.zig").HardwareSandbox = null,
    /// True when this memory runs without a hardware protection key because
    /// key allocation failed at init (Linux only; see init). The memory is
    /// still guarded by MMU page protections, but the downgrade is named
    /// and queryable instead of silent.
    keyless_fallback: bool = false,
    is_pinned: bool = false,
    registered_rings: [16]i32 = @splat(-1),
    mutex: std.atomic.Mutex = .unlocked,
    win_has_mapped_view: bool = false,

    fn closeBackingHandle(handle: *anyopaque) void {
        if (@intFromPtr(handle) == std.math.maxInt(usize)) return;
        if (builtin.os.tag == .windows) {
            _ = CloseHandle(handle);
        } else {
            const fd: c_int = @intCast(@intFromPtr(handle));
            if (comptime builtin.link_libc) {
                const c = struct {
                    extern "c" fn close(c_int) c_int;
                };
                _ = c.close(fd);
            } else if (comptime builtin.os.tag == .linux) {
                _ = std.os.linux.close(fd);
            }
        }
    }

    fn lock(self: *VirtualMemory) void {
        while (!self.mutex.tryLock()) {
            if (comptime builtin.single_threaded or builtin.os.tag == .freestanding) {
                std.atomic.spinLoopHint();
            } else {
                std.Thread.yield() catch {};
            }
        }
    }

    fn unlock(self: *VirtualMemory) void {
        self.mutex.unlock();
    }

    const PAGE_SIZE = 4096;
    const WASM_PAGE_SIZE = 65536;
    // Guaranteed 8GB reservation to capture any 32-bit WASM offset (4GB + max displacement)
    pub const RESERVATION_SIZE = 8 * 1024 * 1024 * 1024;

    pub fn init(allocator: std.mem.Allocator) !VirtualMemory {
        var base: [*]u8 = undefined;

        if (builtin.os.tag == .windows) {
            // On Windows: reserve 8GB virtual address space with PROT_NONE
            const res = VirtualAlloc(
                null,
                RESERVATION_SIZE,
                MEM_RESERVE,
                PAGE_NOACCESS,
            );
            if (res == null) return error.SystemResources;
            base = @as([*]u8, @ptrCast(res));
        } else {
            const posix = std.posix;
            // 2MB alignment for Linux Huge Pages
            const huge_page_size = 2 * 1024 * 1024;
            const res = try posix.mmap(
                null,
                RESERVATION_SIZE + huge_page_size,
                .{},
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            );
            const raw_base = @as(usize, @intFromPtr(res.ptr));
            const aligned_base = std.mem.alignForward(usize, raw_base, huge_page_size);
            const prefix_size = aligned_base - raw_base;
            const suffix_size = huge_page_size - prefix_size;

            if (prefix_size > 0) {
                posix.munmap(res[0..prefix_size]);
            }
            if (suffix_size > 0) {
                const suffix_ptr = @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(aligned_base + RESERVATION_SIZE));
                posix.munmap(suffix_ptr[0..suffix_size]);
            }

            base = @as([*]u8, @ptrFromInt(aligned_base));
        }

        var sandbox = @import("hardware_sandbox.zig").HardwareSandbox.init(allocator);
        var keyless_fallback = false;
        if (builtin.os.tag == .linux) {
            if (comptime builtin.cpu.arch == .aarch64) {
                sandbox.enableMte() catch {};
            }
            sandbox.allocateKey() catch {
                // Named fallback: without a protection key this memory is
                // guarded by MMU page protections only. The downgrade is
                // deliberate (allocation can fail on keyless hardware or
                // on pool exhaustion) but never silent: it is recorded on
                // the returned memory (`keyless_fallback`) and counted in
                // `keyless_fallback_count`. The fallback semantics are
                // unchanged — the memory is still created.
                keyless_fallback = true;
                _ = keyless_fallback_count.fetchAdd(1, .monotonic);
            };
        }

        @import("traps.zig").registerMemoryRegion(@intFromPtr(base), RESERVATION_SIZE);

        return .{
            .base_ptr = base,
            .reserved_size = RESERVATION_SIZE,
            .committed_size = 0,
            .allocator = allocator,
            .sandbox = sandbox,
            .keyless_fallback = keyless_fallback,
            .is_pinned = false,
            .registered_rings = @splat(-1),
            .win_has_mapped_view = false,
        };
    }

    pub fn deinit(self: *VirtualMemory) void {
        self.lock();
        defer self.unlock();

        @import("traps.zig").unregisterMemoryRegion(@intFromPtr(self.base_ptr));

        for (self.registered_rings) |fd| {
            if (fd != -1) {
                self.unregisterIoUringBufferInternal(fd);
            }
        }
        if (self.is_pinned) {
            self.unpinPagesInternal();
        }
        if (self.sandbox) |*sb| {
            sb.freeKey();
        }
        if (builtin.os.tag == .windows) {
            if (self.win_has_mapped_view) {
                _ = UnmapViewOfFile(@as(*anyopaque, @ptrCast(self.base_ptr)));
            } else {
                _ = VirtualFree(
                    @as(*anyopaque, @ptrCast(self.base_ptr)),
                    0,
                    MEM_RELEASE,
                );
            }
        } else {
            std.posix.munmap(@as([*]align(std.heap.page_size_min) u8, @alignCast(self.base_ptr))[0..self.reserved_size]);
        }
        if (self.owns_backing_handle) {
            if (self.backing_handle) |bh| {
                closeBackingHandle(bh);
                self.backing_handle = null;
                self.owns_backing_handle = false;
            }
        }
    }

    pub fn grow(self: *VirtualMemory, new_size: usize) !void {
        self.lock();
        defer self.unlock();

        if (new_size <= self.committed_size) return;
        if (new_size > self.reserved_size) return error.OutOfMemory;

        const old_committed_size = self.committed_size;
        const aligned_size = std.mem.alignForward(usize, new_size, PAGE_SIZE);

        if (builtin.os.tag == .windows) {
            // Commit requested physical memory with READWRITE permission
            const res = VirtualAlloc(
                @as(*anyopaque, @ptrCast(self.base_ptr)),
                aligned_size,
                MEM_COMMIT,
                PAGE_READWRITE,
            );
            if (res == null) return error.OutOfMemory;
        } else {
            const aligned_ptr = @as([*]align(std.heap.page_size_min) u8, @alignCast(self.base_ptr));
            if (self.sandbox) |sb| {
                if (sb.pkey >= 0) {
                    const PROT_READ: u32 = 0x1;
                    const PROT_WRITE: u32 = 0x2;
                    const prot: u32 = PROT_READ | PROT_WRITE;
                    const sys_id: std.os.linux.SYS = @fromBackingInt(@intCast(@import("hardware_sandbox.zig").sys_pkey_mprotect));
                    const rc = std.os.linux.syscall4(sys_id, @intFromPtr(self.base_ptr), aligned_size, prot, @bitCast(@as(isize, sb.pkey)));
                    if (std.os.linux.errno(rc) != .SUCCESS) return error.OutOfMemory;
                } else {
                    try std.process.protectMemory(aligned_ptr[0..aligned_size], .{ .read = true, .write = true });
                }
            } else {
                try std.process.protectMemory(aligned_ptr[0..aligned_size], .{ .read = true, .write = true });
            }
        }

        if (self.sandbox) |sb| {
            if (sb.mte_active) {
                // Mark physical granules with tag 1 (guest memory tag)
                @import("hardware_sandbox.zig").HardwareSandbox.tagMemory(self.base_ptr, aligned_size, 1);
            }
        }

        const old_pinned = self.is_pinned;
        var active_rings: [16]i32 = undefined;
        @memcpy(&active_rings, &self.registered_rings);

        for (active_rings) |fd| {
            if (fd != -1) {
                self.unregisterIoUringBufferInternal(fd);
            }
        }

        if (comptime builtin.os.tag == .linux) {
            const aligned_ptr = @as([*]align(std.heap.page_size_min) u8, @alignCast(self.base_ptr));
            std.posix.madvise(aligned_ptr, aligned_size, std.posix.MADV.HUGEPAGE) catch {};
        }

        self.committed_size = aligned_size;

        var success = false;
        defer {
            if (!success) {
                // Decommit extra memory in case of failure to prevent leaks
                if (self.is_pinned) {
                    self.unpinPagesInternal();
                }

                if (builtin.os.tag == .windows) {
                    _ = VirtualFree(
                        @as(*anyopaque, @ptrCast(self.base_ptr + old_committed_size)),
                        aligned_size - old_committed_size,
                        0x4000, // MEM_DECOMMIT
                    );
                } else {
                    const aligned_ptr = @as([*]align(std.heap.page_size_min) u8, @alignCast(self.base_ptr));
                    const chunk = @as([]align(std.heap.page_size_min) u8, @alignCast(aligned_ptr[old_committed_size..aligned_size]));
                    std.process.protectMemory(chunk, .{ .read = false, .write = false }) catch {};
                }

                self.committed_size = old_committed_size;

                if (old_pinned) {
                    self.pinPagesInternal() catch {};
                }

                for (active_rings) |fd| {
                    if (fd != -1) {
                        _ = self.registerIoUringBufferInternal(fd) catch {};
                    }
                }
            }
        }

        if (old_pinned) {
            try self.pinPagesInternal();
        }

        for (active_rings) |fd| {
            if (fd != -1) {
                try self.registerIoUringBufferInternal(fd);
            }
        }

        success = true;
    }

    pub fn reset_pages(self: *VirtualMemory) !void {
        self.lock();
        defer self.unlock();
        if (builtin.os.tag == .windows) {
            if (self.committed_size > 0) {
                if (self.win_has_mapped_view) {
                    if (self.backing_handle) |bh| {
                        _ = UnmapViewOfFile(@as(*anyopaque, @ptrCast(self.base_ptr)));
                        const view = MapViewOfFileEx(bh, FILE_MAP_COPY, 0, 0, self.committed_size, @as(*anyopaque, @ptrCast(self.base_ptr)));
                        if (view == null) return error.SystemResources;
                    }
                } else {
                    const ok = VirtualFree(
                        @as(*anyopaque, @ptrCast(self.base_ptr)),
                        self.committed_size,
                        0x00004000, // MEM_DECOMMIT
                    );
                    if (ok == 0) return error.SystemResources;

                    const res = VirtualAlloc(
                        @as(*anyopaque, @ptrCast(self.base_ptr)),
                        self.committed_size,
                        MEM_COMMIT,
                        PAGE_READWRITE,
                    );
                    if (res == null) return error.SystemResources;
                }
            }
        } else {
            const aligned_ptr = @as([*]align(std.heap.page_size_min) u8, @alignCast(self.base_ptr));
            std.posix.madvise(aligned_ptr, self.committed_size, std.posix.MADV.DONTNEED) catch {};
        }
    }

    /// Fast RAM Memory Reclamation returning unmodified pages directly to the OS kernel.
    pub fn discardUnmodifiedPagesOs(self: *VirtualMemory) void {
        if (self.committed_size == 0) return;
        self.lock();
        defer self.unlock();

        if (builtin.os.tag == .windows) {
            const win = struct {
                const OfferPriority = enum(u32) {
                    very_low = 1,
                    low = 2,
                    below_normal = 3,
                    normal = 4,
                };
                extern "kernel32" fn GetModuleHandleA(lpModuleName: ?[*:0]const u8) callconv(.winapi) ?*anyopaque;
                extern "kernel32" fn GetProcAddress(hModule: *anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
            };
            const DiscardVirtualMemoryFn = *const fn (?*anyopaque, usize) callconv(.winapi) u32;
            const OfferVirtualMemoryFn = *const fn (?*anyopaque, usize, win.OfferPriority) callconv(.winapi) u32;

            const ptr: *anyopaque = @ptrCast(self.base_ptr);
            if (win.GetModuleHandleA("kernel32.dll")) |k32| {
                if (win.GetProcAddress(k32, "DiscardVirtualMemory")) |proc| {
                    const discard_fn: DiscardVirtualMemoryFn = @ptrCast(@alignCast(proc));
                    if (discard_fn(ptr, self.committed_size) == 0) return;
                }
                if (win.GetProcAddress(k32, "OfferVirtualMemory")) |proc| {
                    const offer_fn: OfferVirtualMemoryFn = @ptrCast(@alignCast(proc));
                    if (offer_fn(ptr, self.committed_size, .below_normal) == 0) return;
                }
            }

            const MEM_RESET: u32 = 0x00080000;
            _ = VirtualAlloc(ptr, self.committed_size, MEM_RESET, PAGE_READWRITE);
        } else if (builtin.os.tag == .linux or builtin.os.tag == .macos) {
            const aligned_ptr = @as([*]align(std.heap.page_size_min) u8, @alignCast(self.base_ptr));
            if (comptime builtin.os.tag == .linux) {
                std.posix.madvise(aligned_ptr, self.committed_size, std.posix.MADV.DONTNEED) catch {};
            } else if (comptime @hasDecl(std.posix.MADV, "FREE")) {
                std.posix.madvise(aligned_ptr, self.committed_size, std.posix.MADV.FREE) catch {
                    std.posix.madvise(aligned_ptr, self.committed_size, std.posix.MADV.DONTNEED) catch {};
                };
            } else {
                std.posix.madvise(aligned_ptr, self.committed_size, std.posix.MADV.DONTNEED) catch {};
            }
        }
    }

    pub fn get_cow_backing(self: *VirtualMemory) !*anyopaque {
        self.lock();
        defer self.unlock();
        if (builtin.os.tag == .windows) {
            if (self.committed_size == 0) {
                return @as(*anyopaque, @ptrFromInt(0xffffffffffffffff)); // INVALID_HANDLE_VALUE placeholder
            }
            const handle = CreateFileMappingA(
                @as(*anyopaque, @ptrFromInt(0xffffffffffffffff)), // INVALID_HANDLE_VALUE
                null,
                PAGE_READWRITE | 0x08000000, // SEC_COMMIT
                @intCast(self.committed_size >> 32),
                @intCast(self.committed_size & 0xffffffff),
                null,
            );
            if (handle == null) return error.SystemResources;

            // Map it once to copy data
            const view = MapViewOfFileEx(handle.?, FILE_MAP_WRITE, 0, 0, self.committed_size, null);
            if (view == null) {
                _ = CloseHandle(handle.?);
                return error.SystemResources;
            }
            @memcpy(@as([*]u8, @ptrCast(view))[0..self.committed_size], self.base_ptr[0..self.committed_size]);
            _ = UnmapViewOfFile(view.?);

            return handle.?;
        } else {
            const posix = std.posix;
            const seed: u64 = @import("../debug/telemetry.zig").getNsTimestamp();
            var prng = std.Random.DefaultPrng.init(seed);
            const rand_val = prng.random().int(u64);
            var name_buf: [64]u8 = undefined;
            const path = try std.fmt.bufPrintSentinel(&name_buf, "/tmp/zygos_cow_{x}", .{rand_val}, 0);

            const fd = try posix.openat(
                posix.AT.FDCWD,
                path,
                .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true },
                0o600,
            );
            errdefer {
                if (comptime builtin.link_libc) {
                    const c = struct {
                        extern "c" fn close(c_int) c_int;
                    };
                    _ = c.close(fd);
                } else {
                    _ = std.os.linux.close(fd);
                }
            }

            if (comptime builtin.link_libc) {
                const c = struct {
                    extern "c" fn unlink([*:0]const u8) c_int;
                };
                _ = c.unlink(path);
            } else {
                _ = std.os.linux.unlink(path);
            }

            if (comptime builtin.link_libc) {
                const c_api = struct {
                    extern "c" fn ftruncate(f: c_int, len: isize) c_int;
                };
                if (c_api.ftruncate(fd, @intCast(self.committed_size)) != 0) {
                    return error.SystemResources;
                }
            } else {
                const ftruncate_sym = if (posix.lfs64_abi) posix.system.ftruncate64 else posix.system.ftruncate;
                switch (posix.errno(ftruncate_sym(fd, @intCast(self.committed_size)))) {
                    .SUCCESS => {},
                    else => return error.SystemResources,
                }
            }

            var written: usize = 0;
            while (written < self.committed_size) {
                const chunk = self.base_ptr[written..self.committed_size];
                const rc = if (comptime builtin.link_libc) blk: {
                    const c = struct {
                        extern "c" fn write(c_int, ?*const anyopaque, usize) isize;
                    };
                    break :blk c.write(fd, chunk.ptr, chunk.len);
                } else blk: {
                    break :blk @as(isize, @bitCast(std.os.linux.write(fd, chunk.ptr, chunk.len)));
                };
                if (rc <= 0) return error.SystemResources;
                written += @intCast(rc);
            }

            return @as(*anyopaque, @ptrFromInt(@as(usize, @intCast(fd))));
        }
    }

    pub fn map_from_handle(self: *VirtualMemory, handle: *anyopaque) !void {
        self.lock();
        defer self.unlock();
        if (self.owns_backing_handle) {
            if (self.backing_handle) |old_bh| {
                if (old_bh != handle) {
                    closeBackingHandle(old_bh);
                }
            }
            self.owns_backing_handle = false;
        }
        self.backing_handle = handle;
        if (builtin.os.tag == .windows) {
            if (self.committed_size == 0) return;

            // Release existing reservation/view to allow MapViewOfFileEx override
            if (self.win_has_mapped_view) {
                _ = UnmapViewOfFile(@as(*anyopaque, @ptrCast(self.base_ptr)));
            } else {
                _ = VirtualFree(@as(*anyopaque, @ptrCast(self.base_ptr)), 0, MEM_RELEASE);
                self.win_has_mapped_view = true;
            }

            // Map directly on the same base pointer (real CoW)
            const view = MapViewOfFileEx(handle, FILE_MAP_COPY, 0, 0, self.committed_size, @as(*anyopaque, @ptrCast(self.base_ptr)));
            if (view == null) {
                // Fallback in case of collision or failure: restore clean reservation, commit pages, and copy manually
                const old_base = self.base_ptr;
                self.win_has_mapped_view = false;
                const res = VirtualAlloc(
                    @as(*anyopaque, @ptrCast(self.base_ptr)),
                    self.reserved_size,
                    MEM_RESERVE,
                    PAGE_NOACCESS,
                ) orelse VirtualAlloc(null, self.reserved_size, MEM_RESERVE, PAGE_NOACCESS) orelse return error.SystemResources;
                self.base_ptr = @as([*]u8, @ptrCast(res));
                if (old_base != self.base_ptr) {
                    const traps = @import("traps.zig");
                    traps.unregisterMemoryRegion(@intFromPtr(old_base));
                    traps.registerMemoryRegion(@intFromPtr(self.base_ptr), self.reserved_size);
                }
                if (VirtualAlloc(res, self.committed_size, MEM_COMMIT, PAGE_READWRITE) == null) {
                    return error.SystemResources;
                }

                const temp_view = MapViewOfFileEx(handle, FILE_MAP_COPY, 0, 0, self.committed_size, null);
                if (temp_view == null) return error.SystemResources;
                defer _ = UnmapViewOfFile(temp_view.?);
                @memcpy(self.base_ptr[0..self.committed_size], @as([*]const u8, @ptrCast(temp_view))[0..self.committed_size]);
            }
        } else {
            if (self.committed_size == 0) return;
            const fd: std.posix.fd_t = @intCast(@intFromPtr(handle));
            const res = try std.posix.mmap(
                @as([*]align(std.heap.page_size_min) u8, @alignCast(self.base_ptr)),
                self.committed_size,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .FIXED = true },
                fd,
                0,
            );
            _ = res;
        }
    }

    pub fn slice(self: *VirtualMemory) []u8 {
        return self.base_ptr[0..self.committed_size];
    }

    fn pinPagesInternal(self: *VirtualMemory) !void {
        if (self.committed_size == 0) return;
        if (comptime builtin.os.tag == .linux) {
            // Dynamically attempt to elevate host RLIMIT_MEMLOCK bound
            const limit = std.posix.rlimit{
                .cur = self.committed_size,
                .max = self.committed_size,
            };
            std.posix.setrlimit(.MEMLOCK, limit) catch {};
        }

        if (comptime builtin.os.tag == .windows) {
            const rc = VirtualLock(@as(*anyopaque, @ptrCast(self.base_ptr)), self.committed_size);
            if (rc == 0) return error.SystemResources;
        } else {
            const aligned_ptr = @as([*]align(std.heap.page_size_min) u8, @alignCast(self.base_ptr));
            if (comptime @hasDecl(std.posix, "mlock")) {
                try std.posix.mlock(aligned_ptr[0..self.committed_size]);
            }
        }
        self.is_pinned = true;
    }

    fn unpinPagesInternal(self: *VirtualMemory) void {
        if (self.committed_size == 0) return;
        if (comptime builtin.os.tag == .windows) {
            _ = VirtualUnlock(@as(*anyopaque, @ptrCast(self.base_ptr)), self.committed_size);
        } else {
            const aligned_ptr = @as([*]align(std.heap.page_size_min) u8, @alignCast(self.base_ptr));
            if (comptime @hasDecl(std.posix, "munlock")) {
                std.posix.munlock(aligned_ptr[0..self.committed_size]) catch {};
            }
        }
        self.is_pinned = false;
    }

    pub fn pinPages(self: *VirtualMemory) !void {
        self.lock();
        defer self.unlock();
        try self.pinPagesInternal();
    }

    pub fn unpinPages(self: *VirtualMemory) void {
        self.lock();
        defer self.unlock();
        self.unpinPagesInternal();
    }

    const registerIoUringBufferInternal = if (builtin.os.tag == .linux)
        struct {
            fn register(self: *VirtualMemory, ring_fd: i32) !void {
                if (self.committed_size == 0) return;

                var existing_slot: ?usize = null;
                var free_slot: ?usize = null;
                for (self.registered_rings, 0..) |fd, i| {
                    if (fd == ring_fd) {
                        existing_slot = i;
                    } else if (fd == -1 and free_slot == null) {
                        free_slot = i;
                    }
                }
                if (existing_slot != null) return;
                const slot = free_slot orelse return error.SystemResources;

                const iovec = extern struct {
                    iov_base: ?*anyopaque,
                    iov_len: usize,
                };
                var iov = iovec{
                    .iov_base = @as(*anyopaque, @ptrCast(self.base_ptr)),
                    .iov_len = self.committed_size,
                };
                const IORING_REGISTER_BUFFERS = 0;
                const sys_io_uring_register = std.os.linux.SYS.io_uring_register;
                const rc = std.os.linux.syscall4(
                    sys_io_uring_register,
                    @intCast(ring_fd),
                    IORING_REGISTER_BUFFERS,
                    @intFromPtr(&iov),
                    1,
                );
                if (std.os.linux.errno(rc) != .SUCCESS) {
                    return error.SystemResources;
                }
                self.registered_rings[slot] = ring_fd;
            }
        }.register
    else
        struct {
            fn register(self: *VirtualMemory, ring_fd: i32) !void {
                _ = self;
                _ = ring_fd;
                return error.Unsupported;
            }
        }.register;

    const unregisterIoUringBufferInternal = if (builtin.os.tag == .linux)
        struct {
            fn unregister(self: *VirtualMemory, ring_fd: i32) void {
                if (self.committed_size == 0) return;

                var slot: ?usize = null;
                for (self.registered_rings, 0..) |fd, i| {
                    if (fd == ring_fd) {
                        slot = i;
                        break;
                    }
                }
                const s = slot orelse return;

                const IORING_UNREGISTER_BUFFERS = 1;
                const sys_io_uring_register = std.os.linux.SYS.io_uring_register;
                _ = std.os.linux.syscall4(
                    sys_io_uring_register,
                    @intCast(ring_fd),
                    IORING_UNREGISTER_BUFFERS,
                    0,
                    0,
                );
                self.registered_rings[s] = -1;
            }
        }.unregister
    else
        struct {
            fn unregister(self: *VirtualMemory, ring_fd: i32) void {
                _ = self;
                _ = ring_fd;
            }
        }.unregister;

    pub fn registerIoUringBuffer(self: *VirtualMemory, ring_fd: i32) !void {
        self.lock();
        defer self.unlock();
        try self.registerIoUringBufferInternal(ring_fd);
    }

    pub fn unregisterIoUringBuffer(self: *VirtualMemory, ring_fd: i32) void {
        self.lock();
        defer self.unlock();
        self.unregisterIoUringBufferInternal(ring_fd);
    }

    /// Shared Physical Page Mapping between distinct memory instances
    pub fn createSharedPhysicalMapping(self: *VirtualMemory, other: *VirtualMemory, shared_size: usize) !void {
        const handle = try self.get_cow_backing();
        errdefer closeBackingHandle(handle);
        try other.map_from_handle(handle);
        other.owns_backing_handle = true;
        other.committed_size = @min(shared_size, self.committed_size);
    }

    /// Contiguous virtual space allocation fallback for Multi-Memory
    pub fn fallbackVirtualMemoryAllocation(allocator: std.mem.Allocator) !VirtualMemory {
        return try VirtualMemory.init(allocator);
    }
};
