const std = @import("std");
const builtin = @import("builtin");

const OS_PAGE_SIZE: usize = 4096;
const WASM_PAGE_SIZE: usize = 65536;
const INCREMENTAL_RESET_THRESHOLD: usize = 16;

const win_api = if (builtin.os.tag == .windows) struct {
    pub const FILE_MAP_COPY: u32 = 0x0001;
    pub const FILE_MAP_WRITE: u32 = 0x0002;
    pub const MEM_COMMIT: u32 = 0x1000;
    pub const MEM_RESERVE: u32 = 0x2000;
    pub const MEM_RELEASE: u32 = 0x8000;
    pub const PAGE_READWRITE: u32 = 0x04;
    pub const PAGE_WRITECOPY: u32 = 0x08;
    pub const SEC_COMMIT: u32 = 0x08000000;
    pub const INVALID_HANDLE_VALUE: *anyopaque = @ptrFromInt(std.math.maxInt(usize));

    pub const MEMORY_BASIC_INFORMATION = extern struct {
        BaseAddress: ?*anyopaque,
        AllocationBase: ?*anyopaque,
        AllocationProtect: u32,
        PartitionId: u16,
        RegionSize: usize,
        State: u32,
        Protect: u32,
        Type: u32,
    };

    pub extern "kernel32" fn CreateFileMappingA(
        hFile: ?*anyopaque,
        lpFileMappingAttributes: ?*anyopaque,
        flProtect: u32,
        dwMaximumSizeHigh: u32,
        dwMaximumSizeLow: u32,
        lpName: ?[*:0]const u8,
    ) callconv(.winapi) ?*anyopaque;

    pub extern "kernel32" fn MapViewOfFileEx(
        hFileMappingObject: *anyopaque,
        dwDesiredAccess: u32,
        dwFileOffsetHigh: u32,
        dwFileOffsetLow: u32,
        dwNumberOfBytesToMap: usize,
        lpBaseAddress: ?*anyopaque,
    ) callconv(.winapi) ?*anyopaque;

    pub extern "kernel32" fn UnmapViewOfFile(lpBaseAddress: *anyopaque) callconv(.winapi) i32;
    pub extern "kernel32" fn CloseHandle(hObject: *anyopaque) callconv(.winapi) i32;
    pub extern "kernel32" fn VirtualAlloc(lpAddress: ?*anyopaque, dwSize: usize, flAllocationType: u32, flProtect: u32) callconv(.winapi) ?[*]u8;
    pub extern "kernel32" fn VirtualFree(lpAddress: *anyopaque, dwSize: usize, dwFreeType: u32) callconv(.winapi) i32;
    pub extern "kernel32" fn VirtualQuery(lpAddress: ?*const anyopaque, lpBuffer: *MEMORY_BASIC_INFORMATION, dwLength: usize) callconv(.winapi) usize;
} else struct {};

pub const CowSnapshot = struct {
    allocator: std.mem.Allocator,
    base_ptr: [*]u8,
    size: usize,
    page_count: usize,
    mapping_handle: ?*anyopaque = null,
    backing_fd: i32 = -1,
    is_replica_view: bool = false,

    pub fn deinit(self: *CowSnapshot) void {
        const total_alloc = self.page_count * WASM_PAGE_SIZE;
        if (total_alloc == 0) return;
        if (builtin.os.tag == .windows) {
            if (self.is_replica_view) {
                _ = win_api.UnmapViewOfFile(self.base_ptr);
            } else if (self.mapping_handle) |mh| {
                _ = win_api.UnmapViewOfFile(self.base_ptr);
                _ = win_api.CloseHandle(mh);
            } else {
                _ = win_api.VirtualFree(self.base_ptr, 0, win_api.MEM_RELEASE);
            }
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            const aligned_ptr: [*]align(std.heap.page_size_min) u8 = @alignCast(self.base_ptr);
            std.posix.munmap(aligned_ptr[0..total_alloc]);
            if (!self.is_replica_view and self.backing_fd >= 0) {
                closePosixFd(self.backing_fd);
                self.backing_fd = -1;
            }
        } else {
            self.allocator.free(self.base_ptr[0..total_alloc]);
        }
    }
};

fn closePosixFd(fd: i32) void {
    if (comptime builtin.link_libc) {
        const c = struct {
            extern "c" fn close(c_int) c_int;
        };
        _ = c.close(fd);
    } else if (comptime builtin.os.tag == .linux) {
        _ = std.os.linux.close(fd);
    }
}

pub const CowReplica = struct {
    allocator: std.mem.Allocator,
    snapshot: *const CowSnapshot,
    base_ptr: [*]u8,
    size: usize,
    fault_count: @import("../sync/atomic64.zig").AtomicU64 = @import("../sync/atomic64.zig").AtomicU64.init(0),
    is_cow_mapped: bool = true,
    os_cow_backed: bool = false,
    dirty_pages: std.AutoHashMap(usize, void),

    pub fn deinit(self: *CowReplica) void {
        self.dirty_pages.deinit();
        const total_alloc = self.snapshot.page_count * WASM_PAGE_SIZE;
        if (total_alloc == 0) return;
        if (builtin.os.tag == .windows) {
            if (self.os_cow_backed) {
                _ = win_api.UnmapViewOfFile(self.base_ptr);
            } else {
                _ = win_api.VirtualFree(self.base_ptr, 0, win_api.MEM_RELEASE);
            }
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            const aligned_ptr: [*]align(std.heap.page_size_min) u8 = @alignCast(self.base_ptr);
            std.posix.munmap(aligned_ptr[0..total_alloc]);
        } else {
            self.allocator.free(self.base_ptr[0..total_alloc]);
        }
    }

    /// Queries the OS virtual memory protection flags for the page at `offset` on Windows.
    pub fn queryPageProtectionWindows(self: *const CowReplica, offset: usize) ?u32 {
        if (builtin.os.tag != .windows or offset >= self.size) return null;
        var mbi: win_api.MEMORY_BASIC_INFORMATION = std.mem.zeroes(win_api.MEMORY_BASIC_INFORMATION);
        if (win_api.VirtualQuery(self.base_ptr + offset, &mbi, @sizeOf(win_api.MEMORY_BASIC_INFORMATION)) == 0) {
            return null;
        }
        return mbi.Protect;
    }

    /// Read byte from CoW replica memory slice.
    pub inline fn readByte(self: *const CowReplica, offset: usize) u8 {
        if (offset >= self.size) return 0;
        if (self.os_cow_backed) {
            return self.base_ptr[offset];
        }
        const page_idx = offset / OS_PAGE_SIZE;
        if (self.dirty_pages.contains(page_idx)) {
            return self.base_ptr[offset];
        }
        return self.snapshot.base_ptr[offset];
    }

    /// Ensure modified 4KB OS page is faulted in and tracked in dirty_pages.
    pub fn ensurePageCoW(self: *CowReplica, offset: usize) void {
        const page_idx = offset / OS_PAGE_SIZE;
        if (!self.dirty_pages.contains(page_idx)) {
            self.dirty_pages.put(page_idx, {}) catch {};
            _ = self.fault_count.fetchAdd(1, .monotonic);
            if (!self.os_cow_backed) {
                const page_offset = page_idx * OS_PAGE_SIZE;
                const block_len = @min(OS_PAGE_SIZE, self.size - page_offset);
                @memcpy(
                    self.base_ptr[page_offset .. page_offset + block_len],
                    self.snapshot.base_ptr[page_offset .. page_offset + block_len],
                );
            }
        }
    }

    /// Write byte to CoW replica memory slice with Copy-on-Write page isolation & dirty page tracking.
    pub inline fn writeByte(self: *CowReplica, offset: usize, val: u8) void {
        if (offset >= self.size) return;
        self.ensurePageCoW(offset);
        self.base_ptr[offset] = val;
    }

    /// Sub-microsecond recycling: reset exclusively modified dirty pages back to pristine snapshot state.
    pub fn resetToSnapshot(self: *CowReplica) void {
        const dirty_count = self.dirty_pages.count();
        if (dirty_count == 0) {
            self.fault_count.store(0, .monotonic);
            return;
        }

        if (!self.os_cow_backed or dirty_count <= INCREMENTAL_RESET_THRESHOLD) {
            var it = self.dirty_pages.iterator();
            while (it.next()) |entry| {
                const page_idx = entry.key_ptr.*;
                const page_offset = page_idx * OS_PAGE_SIZE;
                if (page_offset >= self.size) continue;
                const block_len = @min(OS_PAGE_SIZE, self.size - page_offset);
                @memcpy(
                    self.base_ptr[page_offset .. page_offset + block_len],
                    self.snapshot.base_ptr[page_offset .. page_offset + block_len],
                );
            }
        } else if (builtin.os.tag == .windows) {
            if (self.snapshot.mapping_handle) |mh| {
                const old_base = self.base_ptr;
                _ = win_api.UnmapViewOfFile(old_base);
                const view = win_api.MapViewOfFileEx(mh, win_api.FILE_MAP_COPY, 0, 0, self.size, old_base) orelse
                    win_api.MapViewOfFileEx(mh, win_api.FILE_MAP_COPY, 0, 0, self.size, null);
                if (view) |v| {
                    self.base_ptr = @ptrCast(v);
                } else if (win_api.VirtualAlloc(null, self.size, win_api.MEM_COMMIT | win_api.MEM_RESERVE, win_api.PAGE_READWRITE)) |fallback| {
                    @memcpy(fallback[0..self.size], self.snapshot.base_ptr[0..self.size]);
                    self.base_ptr = fallback;
                    self.os_cow_backed = false;
                }
            }
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            const aligned_ptr: [*]align(std.heap.page_size_min) u8 = @alignCast(self.base_ptr);
            std.posix.madvise(aligned_ptr, self.size, std.posix.MADV.DONTNEED) catch {};
        }

        self.dirty_pages.clearRetainingCapacity();
        self.fault_count.store(0, .monotonic);
    }
};

pub const CowMemoryManager = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) CowMemoryManager {
        return .{ .allocator = allocator };
    }

    /// Create master snapshot state backed by an OS CoW section/memfd when available.
    pub fn createSnapshot(self: *CowMemoryManager, page_count: usize) !CowSnapshot {
        const total_size = std.math.mul(usize, page_count, WASM_PAGE_SIZE) catch return error.OutOfMemory;
        if (total_size == 0) return error.InvalidMemoryAccess;

        if (builtin.os.tag == .windows) {
            const size_u64: u64 = total_size;
            const handle = win_api.CreateFileMappingA(
                win_api.INVALID_HANDLE_VALUE,
                null,
                win_api.PAGE_READWRITE | win_api.SEC_COMMIT,
                @intCast(size_u64 >> 32),
                @intCast(size_u64 & 0xFFFFFFFF),
                null,
            ) orelse return error.OutOfMemory;
            errdefer _ = win_api.CloseHandle(handle);

            const view = win_api.MapViewOfFileEx(handle, win_api.FILE_MAP_WRITE, 0, 0, total_size, null) orelse
                return error.OutOfMemory;

            return .{
                .allocator = self.allocator,
                .base_ptr = @ptrCast(view),
                .size = total_size,
                .page_count = page_count,
                .mapping_handle = handle,
            };
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            const fd = try createPosixBackingFd(total_size);
            errdefer closePosixFd(fd);

            const mapped = try std.posix.mmap(
                null,
                total_size,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .SHARED },
                fd,
                0,
            );
            return .{
                .allocator = self.allocator,
                .base_ptr = mapped.ptr,
                .size = total_size,
                .page_count = page_count,
                .backing_fd = fd,
            };
        } else {
            const slice = try self.allocator.alloc(u8, total_size);
            @memset(slice, 0);
            return .{
                .allocator = self.allocator,
                .base_ptr = slice.ptr,
                .size = total_size,
                .page_count = page_count,
            };
        }
    }

    fn createPosixBackingFd(total_size: usize) !i32 {
        var fd: i32 = -1;
        if (comptime builtin.os.tag == .linux and @hasField(std.os.linux.SYS, "memfd_create")) {
            const name: [*:0]const u8 = "zygos_cow";
            const rc = std.os.linux.syscall2(.memfd_create, @intFromPtr(name), 1); // MFD_CLOEXEC
            if (std.os.linux.errno(rc) == .SUCCESS) {
                fd = @intCast(rc);
            }
        }
        if (fd < 0) {
            const seed: u64 = @import("../debug/telemetry.zig").getNsTimestamp();
            var prng = std.Random.DefaultPrng.init(seed);
            const rand_val = prng.random().int(u64);
            var name_buf: [64]u8 = undefined;
            const path = try std.fmt.bufPrintSentinel(&name_buf, "/tmp/zygos_cow_snap_{x}", .{rand_val}, 0);
            fd = try std.posix.openat(
                std.posix.AT.FDCWD,
                path,
                .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true },
                0o600,
            );
            if (comptime builtin.link_libc) {
                const c = struct {
                    extern "c" fn unlink([*:0]const u8) c_int;
                };
                _ = c.unlink(path);
            } else if (comptime builtin.os.tag == .linux) {
                _ = std.os.linux.unlink(path);
            }
        }
        errdefer closePosixFd(fd);

        if (comptime builtin.link_libc) {
            const c = struct {
                extern "c" fn ftruncate(c_int, isize) c_int;
            };
            if (c.ftruncate(fd, @intCast(total_size)) != 0) return error.SystemResources;
        } else {
            const ftruncate_sym = if (std.posix.lfs64_abi) std.posix.system.ftruncate64 else std.posix.system.ftruncate;
            if (std.posix.errno(ftruncate_sym(fd, @intCast(total_size))) != .SUCCESS) {
                return error.SystemResources;
            }
        }
        return fd;
    }

    /// Instant zero-copy Copy-on-Write micro-cloning via PAGE_WRITECOPY (Windows) / MAP_PRIVATE (POSIX).
    pub fn instantiateReplica(self: *CowMemoryManager, snapshot: *const CowSnapshot) !CowReplica {
        const total_size = snapshot.size;

        if (builtin.os.tag == .windows) {
            if (snapshot.mapping_handle) |mh| {
                const view = win_api.MapViewOfFileEx(mh, win_api.FILE_MAP_COPY, 0, 0, total_size, null) orelse
                    return error.OutOfMemory;
                return .{
                    .allocator = self.allocator,
                    .snapshot = snapshot,
                    .base_ptr = @ptrCast(view),
                    .size = total_size,
                    .is_cow_mapped = true,
                    .os_cow_backed = true,
                    .dirty_pages = std.AutoHashMap(usize, void).init(self.allocator),
                };
            }
            const replica_base = win_api.VirtualAlloc(
                null,
                total_size,
                win_api.MEM_COMMIT | win_api.MEM_RESERVE,
                win_api.PAGE_READWRITE,
            ) orelse return error.OutOfMemory;
            return .{
                .allocator = self.allocator,
                .snapshot = snapshot,
                .base_ptr = replica_base,
                .size = total_size,
                .is_cow_mapped = true,
                .os_cow_backed = false,
                .dirty_pages = std.AutoHashMap(usize, void).init(self.allocator),
            };
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            if (snapshot.backing_fd >= 0) {
                const mapped = try std.posix.mmap(
                    null,
                    total_size,
                    .{ .READ = true, .WRITE = true },
                    .{ .TYPE = .PRIVATE },
                    snapshot.backing_fd,
                    0,
                );
                return .{
                    .allocator = self.allocator,
                    .snapshot = snapshot,
                    .base_ptr = mapped.ptr,
                    .size = total_size,
                    .is_cow_mapped = true,
                    .os_cow_backed = true,
                    .dirty_pages = std.AutoHashMap(usize, void).init(self.allocator),
                };
            }
            const mapped = try std.posix.mmap(
                null,
                total_size,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            );
            return .{
                .allocator = self.allocator,
                .snapshot = snapshot,
                .base_ptr = mapped.ptr,
                .size = total_size,
                .is_cow_mapped = true,
                .os_cow_backed = false,
                .dirty_pages = std.AutoHashMap(usize, void).init(self.allocator),
            };
        } else {
            const slice = try self.allocator.alloc(u8, total_size);
            @memcpy(slice, snapshot.base_ptr[0..total_size]);
            return .{
                .allocator = self.allocator,
                .snapshot = snapshot,
                .base_ptr = slice.ptr,
                .size = total_size,
                .is_cow_mapped = true,
                .os_cow_backed = false,
                .dirty_pages = std.AutoHashMap(usize, void).init(self.allocator),
            };
        }
    }
};
