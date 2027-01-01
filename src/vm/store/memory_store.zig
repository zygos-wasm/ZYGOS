//! memory_store.zig — WebAssembly linear memory storage, concurrency, and virtual memory

const std = @import("std");
const builtin = @import("builtin");
const types = @import("../../types.zig");
const module = @import("../../module.zig");
const virtual_mem_pkg = @import("../virtual_mem.zig");
const hardware_sandbox = @import("../hardware_sandbox.zig");
const traps_windows = @import("../traps_windows.zig");

const Limits = module.Limits;
pub const QuotaAllocator = @import("../allocator.zig").QuotaAllocator;
pub const PAGE_SIZE: usize = 65536;

pub const threadYield = if (builtin.single_threaded or builtin.os.tag == .freestanding) struct {
    pub fn run() void {
        std.atomic.spinLoopHint();
    }
}.run else struct {
    pub fn run() void {
        std.Thread.yield() catch {};
    }
}.run;

pub const SpinRwLock = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    const WRITER_ACTIVE: u32 = 1 << 31;
    const WRITER_WAITING_MASK: u32 = 0x7FFF0000;
    const READER_MASK: u32 = 0x0000FFFF;

    pub fn lockShared(self: *SpinRwLock) void {
        while (true) {
            const current = self.state.load(.acquire);
            if ((current & (WRITER_ACTIVE | WRITER_WAITING_MASK)) == 0) {
                if (self.state.cmpxchgWeak(current, current + 1, .seq_cst, .monotonic) == null) {
                    break;
                }
            }
            threadYield();
        }
    }

    pub fn unlockShared(self: *SpinRwLock) void {
        _ = self.state.fetchSub(1, .release);
    }

    pub fn lock(self: *SpinRwLock) void {
        _ = self.state.fetchAdd(1 << 16, .seq_cst);
        while (true) {
            const current = self.state.load(.acquire);
            if ((current & (WRITER_ACTIVE | READER_MASK)) == 0) {
                const target = (current - (1 << 16)) | WRITER_ACTIVE;
                if (self.state.cmpxchgWeak(current, target, .seq_cst, .monotonic) == null) {
                    break;
                }
            }
            threadYield();
        }
    }

    pub fn unlock(self: *SpinRwLock) void {
        _ = self.state.fetchAnd(~WRITER_ACTIVE, .release);
    }
};

pub const Waiter = struct {
    address: u64,
    notified: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    next: ?*Waiter = null,
};

pub const MemorySharedState = struct {
    mutex: module.BlockingMutex = .{},
    rwlock: SpinRwLock = .{},
    waiters: ?*Waiter = null,
    atomic64_stripes: @import("../../sync/atomic64.zig").GuestAtomic64Stripes = .{},
    /// Bump cursor of the guest TLS arena (item 331c): the offset just
    /// past the last per-thread TLS block carved from this memory, or 0
    /// before the first block. Guarded by `mutex`.
    tls_cursor: u64 = 0,
    /// Recycled guest TLS blocks of this memory, in release order.
    /// Guarded by `mutex`, like `tls_cursor`.
    tls_free_blocks: [max_tls_free_blocks]TlsFreeBlock = @splat(.{}),
    tls_free_count: usize = 0,

    /// One recycled guest TLS block (item 331c): the base and size of a
    /// block whose owning thread exited, kept for reuse by a later
    /// allocation with the same size and a compatible alignment.
    pub const TlsFreeBlock = struct {
        base: u64 = 0,
        size: u64 = 0,
    };

    /// How many recycled TLS blocks are kept per memory at most. A
    /// block released past this bound is not kept; it stays consumed
    /// until the memory is torn down (named limit, item 331c unit U3).
    pub const max_tls_free_blocks: usize = 64;
};

pub const MemoryInstance = struct {
    data: []u8,
    limits: Limits,
    shared_state: *MemorySharedState,
    virtual_mem: ?virtual_mem_pkg.VirtualMemory = null,
    bounds_checker: @import("../bounds_check.zig").BoundsChecker,
    data_race_detector: ?*@import("../../debug/data_race_detector.zig").DataRaceDetector = null,
    dirty_bitset: @import("../dirty_pages.zig").DirtyPageBitset = .{},
    /// Number of snapshots captured from this memory; the latest capture owns the dirty epoch.
    snapshot_epoch: u64 = 0,
    tenant_quota: ?*@import("../tenant_quota.zig").TenantQuota = null,

    /// Test-only hook to simulate VirtualMemory reservation failure on 64-bit hosts.
    pub var force_virtual_mem_failure_for_test: bool = false;

    pub fn markMemoryWrite(self: *MemoryInstance, offset: usize, len: usize) void {
        self.dirty_bitset.markDirtyByteRange(offset, len);
    }

    pub fn dirtyPageCount(self: *const MemoryInstance) usize {
        if (self.dirty_bitset.dirty_word_count.load(.acquire) == 0) return 0;
        const total_pages = self.data.len / PAGE_SIZE;
        if (total_pages == 0) return 0;
        const max_words = (total_pages + 63) / 64;
        var count: usize = 0;
        var word_idx: usize = 0;
        while (word_idx < max_words) : (word_idx += 1) {
            const w = self.dirty_bitset.words[word_idx].load(.monotonic);
            if (w != 0) {
                count += @popCount(w);
            }
        }
        return count;
    }

    /// Incrementally restores exclusively the dirty WASM pages tracked by dirty_bitset.
    pub fn restoreDirtyPages(self: *MemoryInstance, clean_mem_bytes: []const u8) usize {
        if (self.dirty_bitset.dirty_word_count.load(.acquire) == 0) return 0;
        const total_pages = self.data.len / PAGE_SIZE;
        if (total_pages == 0) {
            self.dirty_bitset.clear();
            return 0;
        }
        const max_words = (total_pages + 63) / 64;
        var restored_pages: usize = 0;

        var word_idx: usize = 0;
        while (word_idx < max_words) : (word_idx += 1) {
            var word = self.dirty_bitset.words[word_idx].swap(0, .acq_rel);
            while (word != 0) {
                const bit: usize = @ctz(word);
                word &= word - 1;
                const page_idx = word_idx * 64 + bit;
                if (page_idx >= total_pages) break;
                const offset = page_idx * PAGE_SIZE;
                const len = @min(PAGE_SIZE, self.data.len - offset);
                if (offset + len <= clean_mem_bytes.len) {
                    @memcpy(self.data[offset .. offset + len], clean_mem_bytes[offset .. offset + len]);
                } else {
                    @memset(self.data[offset .. offset + len], 0);
                }
                restored_pages += 1;
            }
        }
        self.dirty_bitset.dirty_word_count.store(0, .release);
        return restored_pages;
    }

    pub fn enableDataRaceDetection(self: *MemoryInstance, allocator: std.mem.Allocator, instance: anytype) !void {
        if (self.data_race_detector == null) {
            self.data_race_detector = try @import("../../debug/data_race_detector.zig").DataRaceDetector.init(allocator, self.data.len);
        }
        if (instance) |inst| {
            if (self.data_race_detector) |dr| {
                for (inst.func_addrs, 0..) |func_addr, f_idx| {
                    if (func_addr < inst.store.funcs.items.len) {
                        const func_inst = &inst.store.funcs.items[func_addr];
                        switch (func_inst.*) {
                            .wasm => |w| {
                                const start_offset = @intFromPtr(w.code.code.ptr);
                                const end_offset = start_offset + w.code.code.len;
                                var name: ?[]const u8 = null;
                                for (inst.exports) |exp| {
                                    if (exp.value == .func and exp.value.func == func_addr) {
                                        name = exp.name;
                                        break;
                                    }
                                }
                                const final_name = name orelse "wasm_func";
                                try dr.registerFunc(final_name, @intCast(f_idx), start_offset, end_offset);
                            },
                            .host => {},
                        }
                    }
                }
            }
        }
    }

    pub fn init(allocator: std.mem.Allocator, limits: Limits) !MemoryInstance {
        const max_pages: u64 = if (limits.is_64) 0x1000000000000 else 65536;
        if (limits.min > max_pages) return error.MemoryOutOfBounds;
        if (limits.max) |max| {
            if (max > max_pages or max < limits.min) return error.MemoryOutOfBounds;
        }

        const initial_bytes = std.math.mul(usize, @as(usize, @intCast(limits.min)), PAGE_SIZE) catch return error.OutOfMemory;
        var registered_quota: bool = false;

        if (allocator.vtable == &QuotaAllocator.vtable) {
            const qa: *QuotaAllocator = @ptrCast(@alignCast(allocator.ptr));
            var current = qa.allocated_memory.load(.acquire);
            while (true) {
                if (current + initial_bytes > qa.max_memory.load(.acquire)) {
                    return error.OutOfMemory;
                }
                current = qa.allocated_memory.cmpxchgWeak(current, current + initial_bytes, .release, .acquire) orelse break;
            }
            registered_quota = true;
        }

        errdefer {
            if (registered_quota) {
                const qa: *QuotaAllocator = @ptrCast(@alignCast(allocator.ptr));
                _ = qa.allocated_memory.fetchSub(initial_bytes, .monotonic);
            }
        }

        const bounds_check = @import("../bounds_check.zig");
        var data: []u8 = &.{};
        var vmem: ?virtual_mem_pkg.VirtualMemory = null;
        var use_software = (bounds_check.getMode() == .software_explicit);

        if (comptime @sizeOf(usize) >= 8) {
            if (!use_software) {
                // Main virtual memory reservation; if it fails, the contingency
                // allocation steps in before falling back to software mode.
                var tentativa: ?virtual_mem_pkg.VirtualMemory = null;
                const simulate_vmem_fail = comptime builtin.is_test;
                if (!(simulate_vmem_fail and force_virtual_mem_failure_for_test)) {
                    if (virtual_mem_pkg.VirtualMemory.init(allocator)) |v| {
                        tentativa = v;
                    } else |_| {
                        if (virtual_mem_pkg.VirtualMemory.fallbackVirtualMemoryAllocation(allocator)) |v| {
                            tentativa = v;
                        } else |_| {}
                    }
                }
                if (tentativa) |v_res_val| {
                    vmem = v_res_val;
                    if (initial_bytes > 0) {
                        if (vmem.?.grow(initial_bytes)) |_| {
                            data = vmem.?.slice();
                            // Host window: zeroing the fresh pages is host
                            // work on guest memory — grant this thread
                            // access to the memory's key for the write and
                            // restore the previous state afterwards.
                            var host_window = hardware_sandbox.AccessWindow{};
                            if (vmem.?.sandbox) |*sb| host_window.grant(sb);
                            @memset(data, 0);
                            host_window.close();
                        } else |_| {
                            if (vmem) |*v_to_free| v_to_free.deinit();
                            vmem = null;
                            use_software = true;
                        }
                    } else if (@intFromPtr(vmem.?.base_ptr) != 0) {
                        data = vmem.?.base_ptr[0..0];
                    }
                    if (vmem) |v_ok| {
                        if (builtin.os.tag == .windows and @intFromPtr(v_ok.base_ptr) != 0) {
                            try traps_windows.WindowsTrapHandler.init(@intFromPtr(v_ok.base_ptr), 4096);
                        }
                    }
                } else {
                    use_software = true;
                }
            }
        } else {
            use_software = true;
        }

        if (use_software) {
            data = try allocator.alloc(u8, initial_bytes);
            if (registered_quota) {
                // The buffer is a plain allocation through the quota
                // allocator, which already accounts for these bytes.
                // Withdraw the manual registration made above so the
                // initial bytes carry a single record, the one the
                // allocator keeps and releases on free.
                const qa: *QuotaAllocator = @ptrCast(@alignCast(allocator.ptr));
                _ = qa.allocated_memory.fetchSub(initial_bytes, .monotonic);
                registered_quota = false;
            }
            if (initial_bytes > 0) {
                @memset(data, 0);
            }
        }

        errdefer {
            if (vmem) |*v_to_free| {
                v_to_free.deinit();
            } else if (data.len > 0) {
                allocator.free(data);
            }
        }

        const shared_state = try allocator.create(MemorySharedState);
        shared_state.* = .{};

        const checker_mode: bounds_check.HardwareTrapMode = if (vmem != null) .hardware_mmu else .software_explicit;
        return MemoryInstance{
            .data = data,
            .limits = limits,
            .shared_state = shared_state,
            .virtual_mem = vmem,
            .bounds_checker = bounds_check.BoundsChecker.initWithMode(checker_mode, data.ptr, data.len),
        };
    }

    pub fn deinit(self: *MemoryInstance, allocator: std.mem.Allocator) void {
        if (self.data_race_detector) |dr| {
            dr.deinit();
            self.data_race_detector = null;
        }

        const initial_bytes = self.data.len;
        if (self.virtual_mem) |*v_to_free| {
            if (comptime builtin.os.tag == .windows) {
                traps_windows.WindowsTrapHandler.deinit();
            }
            v_to_free.deinit();
            if (allocator.vtable == &QuotaAllocator.vtable) {
                const qa: *QuotaAllocator = @ptrCast(@alignCast(allocator.ptr));
                _ = qa.allocated_memory.fetchSub(initial_bytes, .monotonic);
            }
        } else {
            allocator.free(self.data);
        }

        self.data = &.{};
        if (self.tenant_quota) |tq| {
            tq.releaseMemory(initial_bytes);
            tq.unref();
            self.tenant_quota = null;
        }
        allocator.destroy(self.shared_state);
    }

    pub fn createSharedMemoryFabric(mem1: *MemoryInstance, mem2: *MemoryInstance) void {
        mem2.data = mem1.data;
        mem2.shared_state = mem1.shared_state;
        mem2.virtual_mem = mem1.virtual_mem;
        mem2.bounds_checker = mem1.bounds_checker;
        mem2.data_race_detector = mem1.data_race_detector;
    }

    pub fn grow(self: *MemoryInstance, allocator: std.mem.Allocator, delta_pages: u64) !i64 {
        self.shared_state.rwlock.lock();
        defer self.shared_state.rwlock.unlock();

        const current_pages = @as(u64, @divExact(self.data.len, PAGE_SIZE));
        const new_pages = std.math.add(u64, current_pages, delta_pages) catch return -1;

        const max_pages: u64 = if (self.limits.is_64) 0x1000000000000 else 65536;
        if (new_pages > max_pages) return -1;
        if (self.limits.max) |max| {
            if (new_pages > max) return -1;
        }

        const res = @mulWithOverflow(new_pages, PAGE_SIZE);
        if (res[1] != 0) return -1;
        const new_size: usize = @intCast(res[0]);
        const commit_size = @as(usize, @intCast(delta_pages)) * PAGE_SIZE;

        if (self.tenant_quota) |tq| {
            if (!tq.reserveMemory(commit_size)) return -1;
        }

        if (self.virtual_mem != null) {
            var registered_quota: bool = false;

            if (allocator.vtable == &QuotaAllocator.vtable) {
                const qa: *QuotaAllocator = @ptrCast(@alignCast(allocator.ptr));
                var current = qa.allocated_memory.load(.acquire);
                while (true) {
                    const next_total = std.math.add(usize, current, commit_size) catch {
                        if (self.tenant_quota) |tq| tq.releaseMemory(commit_size);
                        return -1;
                    };
                    if (next_total > qa.max_memory.load(.acquire)) {
                        if (self.tenant_quota) |tq| tq.releaseMemory(commit_size);
                        return -1;
                    }
                    current = qa.allocated_memory.cmpxchgWeak(current, next_total, .release, .acquire) orelse break;
                }
                registered_quota = true;
            }

            if (self.virtual_mem) |*v| {
                v.grow(new_size) catch {
                    if (registered_quota) {
                        const qa: *QuotaAllocator = @ptrCast(@alignCast(allocator.ptr));
                        _ = qa.allocated_memory.fetchSub(commit_size, .monotonic);
                    }
                    if (self.tenant_quota) |tq| tq.releaseMemory(commit_size);
                    return -1;
                };
                self.data = v.slice();
                // Host window (see MemoryInstance.init): zeroing the newly
                // committed pages is host work on guest memory.
                var host_window = hardware_sandbox.AccessWindow{};
                if (v.sandbox) |*sb| host_window.grant(sb);
                @memset(self.data[self.data.len - commit_size ..], 0);
                host_window.close();
            }
        } else {
            const new_data = allocator.realloc(self.data, new_size) catch {
                if (self.tenant_quota) |tq| tq.releaseMemory(commit_size);
                return -1;
            };
            @memset(new_data[self.data.len..], 0);
            self.data = new_data;
        }

        self.bounds_checker.mem_base = self.data.ptr;
        self.bounds_checker.mem_size = self.data.len;
        return @intCast(current_pages);
    }

    pub fn registerIoUringBuffer(self: *MemoryInstance, ring_fd: i32) !void {
        if (self.virtual_mem) |*vmem| {
            try vmem.registerIoUringBuffer(ring_fd);
        } else {
            return error.Unsupported;
        }
    }

    pub fn unregisterIoUringBuffer(self: *MemoryInstance, ring_fd: i32) void {
        if (self.virtual_mem) |*vmem| {
            vmem.unregisterIoUringBuffer(ring_fd);
        }
    }
};
