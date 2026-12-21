//! Memory Compaction Policy for Long-Running Instances
//!
//! Problem: The instance pool resets linear memory quickly via CoW
//! snapshots, but repeated instantiation of variable-size WASM components causes
//! long-term heap fragmentation in the host allocator. Over thousands of
//! instantiation cycles, free-list holes accumulate and RSS grows unboundedly
//! even when live memory is stable.
//!
//! Solution: A pluggable `MemoryCompactor` that:
//!   1. Tracks live bytes: the pool it is attached to reports the linear
//!      memory it manages on every release.
//!   2. Detects fragmentation: (rss - live_bytes) / rss > threshold.
//!   3. Triggers compaction: resets the pool's idle stores to the snapshot
//!      baseline, returning their dirty pages to the OS.
//!   4. Integrates with `InstancePool.release()` to run compaction checks
//!      periodically without blocking the hot path.

const std = @import("std");
const vm = @import("../vm.zig");
const snapshot = @import("snapshot.zig");
const module = @import("../module.zig");
const types = @import("../types.zig");

/// Statistics tracked by the compactor to measure fragmentation.
pub const CompactionStats = struct {
    /// Total bytes ever allocated through this compactor
    total_allocated: usize = 0,
    /// Current live bytes (allocated - freed)
    live_bytes: usize = 0,
    /// Peak RSS observed
    peak_rss: usize = 0,
    /// Number of compaction cycles executed
    compaction_count: usize = 0,
    /// Number of bytes reclaimed in last compaction
    last_reclaimed: usize = 0,

    /// Fragmentation ratio: (rss - live) / rss
    /// Returns 0.0 if rss is 0.
    pub fn fragmentationRatio(self: *const CompactionStats, current_rss: usize) f64 {
        if (current_rss == 0) return 0.0;
        const live = @as(f64, @floatFromInt(self.live_bytes));
        const rss = @as(f64, @floatFromInt(current_rss));
        if (rss <= live) return 0.0;
        return (rss - live) / rss;
    }
};

const Mutex = struct {
    impl: std.atomic.Mutex = .unlocked,

    pub fn lock(self: *Mutex) void {
        while (!self.impl.tryLock()) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *Mutex) void {
        self.impl.unlock();
    }
};

/// Instrumented allocator wrapper that tracks live allocation size.
/// Wraps any `std.mem.Allocator` and records total / live bytes.
pub const InstrumentedAllocator = struct {
    parent: std.mem.Allocator,
    stats: CompactionStats = .{},
    mutex: Mutex = .{},

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    pub fn allocator(self: *InstrumentedAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *InstrumentedAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.parent.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.mutex.lock();
        self.stats.total_allocated += len;
        self.stats.live_bytes += len;
        self.mutex.unlock();
        return ptr;
    }

    fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *InstrumentedAllocator = @ptrCast(@alignCast(ctx));
        const ok = self.parent.rawResize(buf, alignment, new_len, ret_addr);
        if (ok) {
            self.mutex.lock();
            if (new_len > buf.len) {
                const diff = new_len - buf.len;
                self.stats.total_allocated += diff;
                self.stats.live_bytes += diff;
            } else {
                const diff = buf.len - new_len;
                self.stats.live_bytes -|= diff;
            }
            self.mutex.unlock();
        }
        return ok;
    }

    fn remap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *InstrumentedAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.parent.rawRemap(buf, alignment, new_len, ret_addr) orelse return null;
        self.mutex.lock();
        self.stats.live_bytes -|= buf.len;
        self.stats.total_allocated += new_len;
        self.stats.live_bytes += new_len;
        self.mutex.unlock();
        return ptr;
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *InstrumentedAllocator = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(buf, alignment, ret_addr);
        self.mutex.lock();
        self.stats.live_bytes -|= buf.len;
        self.mutex.unlock();
    }
};

/// Compaction trigger policy.
pub const CompactionPolicy = struct {
    /// Trigger compaction when fragmentation ratio exceeds this threshold.
    fragmentation_threshold: f64 = 0.35,
    /// Minimum number of releases between compaction checks.
    min_release_interval: u32 = 100,
    /// Maximum bytes of RSS before forced compaction regardless of ratio.
    max_rss_bytes: usize = 512 * 1024 * 1024, // 512 MB

    pub fn shouldCompact(
        self: *const CompactionPolicy,
        stats: *const CompactionStats,
        current_rss: usize,
        releases_since_last_check: u32,
    ) bool {
        if (releases_since_last_check < self.min_release_interval) return false;
        if (current_rss > self.max_rss_bytes) return true;
        return stats.fragmentationRatio(current_rss) > self.fragmentation_threshold;
    }
};

/// Returns current process RSS (Resident Set Size) in bytes.
/// Linux reads /proc/self/status, Windows queries GetProcessMemoryInfo
/// and macOS queries the Mach task_info interface. Returns 0 on other
/// platforms and when the query fails.
pub fn getCurrentRss() usize {
    const builtin = @import("builtin");
    if (builtin.os.tag == .linux) {
        var file = std.Io.Dir.cwd().openFile(std.Options.debug_io, "/proc/self/status", .{}) catch return 0;
        defer file.close(std.Options.debug_io);
        var r_obj = std.Io.File.Reader.init(file, std.Options.debug_io, &.{});
        var buf: [4096]u8 = undefined;
        const n = r_obj.interface.readSliceShort(&buf) catch return 0;
        const text = buf[0..n];
        // Find "VmRSS:" line
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            if (std.mem.startsWith(u8, line, "VmRSS:")) {
                // Format: "VmRSS:   12345 kB"
                const trimmed = std.mem.trim(u8, line[6..], " \t");
                const end = std.mem.indexOfScalar(u8, trimmed, ' ') orelse trimmed.len;
                const kb = std.fmt.parseInt(usize, trimmed[0..end], 10) catch return 0;
                return kb * 1024;
            }
        }
        return 0;
    } else if (builtin.os.tag == .windows) {
        const PROCESS_MEMORY_COUNTERS = extern struct {
            cb: u32,
            PageFaultCount: u32,
            PeakWorkingSetSize: usize,
            WorkingSetSize: usize,
            QuotaPeakPagedPoolUsage: usize,
            QuotaPagedPoolUsage: usize,
            QuotaPeakNonPagedPoolUsage: usize,
            QuotaNonPagedPoolUsage: usize,
            PagefileUsage: usize,
            PeakPagefileUsage: usize,
        };
        const psapi = struct {
            pub extern "psapi" fn GetProcessMemoryInfo(
                Process: ?*anyopaque,
                ppsmemCounters: *PROCESS_MEMORY_COUNTERS,
                cb: u32,
            ) callconv(.winapi) i32;
            pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) ?*anyopaque;
        };
        var pmc: PROCESS_MEMORY_COUNTERS = std.mem.zeroes(PROCESS_MEMORY_COUNTERS);
        pmc.cb = @sizeOf(PROCESS_MEMORY_COUNTERS);
        const ok = psapi.GetProcessMemoryInfo(psapi.GetCurrentProcess(), &pmc, pmc.cb);
        if (ok != 0) return pmc.WorkingSetSize;
        return 0;
    } else if (builtin.os.tag == .macos) {
        // macOS has no /proc; the resident size comes from the Mach
        // task_info interface (MACH_TASK_BASIC_INFO).
        const MachTaskBasicInfo = extern struct {
            virtual_size: u64,
            resident_size: u64,
            resident_size_max: u64,
            user_time_seconds: i32,
            user_time_useconds: i32,
            system_time_seconds: i32,
            system_time_useconds: i32,
            policy: i32,
            suspend_count: i32,
        };
        const mach = struct {
            pub extern "c" fn mach_task_self() callconv(.c) u32;
            pub extern "c" fn task_info(
                target_task: u32,
                flavor: i32,
                task_info_out: *u32,
                task_info_count: *u32,
            ) callconv(.c) i32;
        };
        // MACH_TASK_BASIC_INFO flavor; the count is in units of u32.
        const mach_task_basic_info_flavor: i32 = 20;
        var info: MachTaskBasicInfo = std.mem.zeroes(MachTaskBasicInfo);
        var count: u32 = @intCast(@sizeOf(MachTaskBasicInfo) / @sizeOf(u32));
        const kr = mach.task_info(mach.mach_task_self(), mach_task_basic_info_flavor, @ptrCast(&info), &count);
        if (kr != 0) return 0;
        return @intCast(info.resident_size);
    }
    return 0;
}

/// The primary compaction engine. When a compactor is attached to an
/// `InstancePool`, `InstancePool.release` runs its check through
/// `onPoolRelease`, so idle stores are reset to the snapshot baseline
/// under the configured policy.
pub const MemoryCompactor = struct {
    policy: CompactionPolicy,
    stats: CompactionStats = .{},
    releases_since_check: u32 = 0,
    allocator: std.mem.Allocator,
    /// Scratch list of the pool's idle stores, rebuilt by
    /// `onPoolRelease` on each call so the release path does not
    /// allocate on every release.
    pool_scratch: std.ArrayList(*vm.Store) = .empty,

    pub fn init(allocator: std.mem.Allocator, policy: CompactionPolicy) MemoryCompactor {
        return .{ .policy = policy, .allocator = allocator };
    }

    /// Releases the scratch state kept for pool integration. The
    /// compactor owns no other heap state.
    pub fn deinit(self: *MemoryCompactor) void {
        self.pool_scratch.deinit(self.allocator);
    }

    fn storeMemoryBytes(store: *const vm.Store) usize {
        var total: usize = 0;
        for (store.mems.items) |*mem| total += mem.data.len;
        return total;
    }

    /// Pool integration entry point: `InstancePool.release` calls
    /// this after a store returns to the pool, while the pool mutex
    /// is held. Refreshes `live_bytes` from the linear memory the
    /// pool actually manages, then runs the release check over the
    /// pool's idle stores. Checked-out stores are serving live
    /// guests and are never reset here. One compactor serves one
    /// pool: the pool mutex is what serializes these calls.
    pub fn onPoolRelease(self: *MemoryCompactor, pool: *snapshot.InstancePool) !void {
        var live: usize = 0;
        for (pool.warm_stores.items) |w| live += storeMemoryBytes(w.store);
        for (pool.checked_out_stores.items) |w| live += storeMemoryBytes(w.store);
        self.stats.live_bytes = live;

        self.pool_scratch.clearRetainingCapacity();
        for (pool.warm_stores.items) |w| {
            try self.pool_scratch.append(self.allocator, w.store);
        }
        try self.onRelease(self.pool_scratch.items, pool.snapshot);
    }

    pub fn onRelease(
        self: *MemoryCompactor,
        pool_stores: []*vm.Store,
        snap: *const snapshot.Snapshot,
    ) !void {
        self.releases_since_check += 1;
        const rss = getCurrentRss();
        if (rss > self.stats.peak_rss) {
            self.stats.peak_rss = rss;
        }

        if (!self.policy.shouldCompact(&self.stats, rss, self.releases_since_check)) {
            return;
        }

        // Compaction cycle
        self.releases_since_check = 0;
        const rss_before = rss;

        // For each store in the pool, restore to snapshot baseline
        // This resets linear memory CoW pages and releases dirty pages back to OS.
        for (pool_stores) |store| {
            if (snap.memory_backing) |backing| {
                for (store.mems.items) |*mem| {
                    if (mem.virtual_mem) |*vmem| {
                        try vmem.reset_pages();
                        try vmem.map_from_handle(backing);
                    }
                }
            }
        }

        // Measure RSS after compaction
        std.Thread.yield() catch {}; // Let OS reclaim pages
        const rss_after = getCurrentRss();
        const reclaimed = if (rss_before > rss_after) rss_before - rss_after else 0;

        self.stats.compaction_count += 1;
        self.stats.last_reclaimed = reclaimed;
    }

    /// Report current compaction statistics.
    pub fn report(self: *const MemoryCompactor) CompactionStats {
        return self.stats;
    }
};

test "MemoryCompactor fragmentation ratio" {
    const stats = CompactionStats{
        .live_bytes = 100 * 1024 * 1024, // 100 MB live
        .total_allocated = 200 * 1024 * 1024,
        .peak_rss = 200 * 1024 * 1024,
        .compaction_count = 0,
        .last_reclaimed = 0,
    };
    const rss: usize = 200 * 1024 * 1024; // 200 MB RSS

    const ratio = stats.fragmentationRatio(rss);
    // (200 - 100) / 200 = 0.5
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), ratio, 0.001);
}

test "CompactionPolicy trigger" {
    const policy = CompactionPolicy{
        .fragmentation_threshold = 0.35,
        .min_release_interval = 10,
        .max_rss_bytes = 512 * 1024 * 1024,
    };
    const stats = CompactionStats{
        .live_bytes = 50 * 1024 * 1024,
        .total_allocated = 200 * 1024 * 1024,
        .peak_rss = 200 * 1024 * 1024,
        .compaction_count = 0,
        .last_reclaimed = 0,
    };
    // RSS = 200 MB, live = 50 MB → fragmentation = 0.75 > 0.35 → should compact
    const should = policy.shouldCompact(&stats, 200 * 1024 * 1024, 15);
    try std.testing.expect(should);
}

test "InstrumentedAllocator tracking" {
    var instrumented = InstrumentedAllocator{ .parent = std.testing.allocator };
    const alloc = instrumented.allocator();

    const buf = try alloc.alloc(u8, 1024);
    try std.testing.expectEqual(@as(usize, 1024), instrumented.stats.live_bytes);
    try std.testing.expectEqual(@as(usize, 1024), instrumented.stats.total_allocated);

    alloc.free(buf);
    try std.testing.expectEqual(@as(usize, 0), instrumented.stats.live_bytes);
    // total_allocated does not decrease on free
    try std.testing.expectEqual(@as(usize, 1024), instrumented.stats.total_allocated);
}

test "MemoryCompactor onRelease execution" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    const limits = module.Limits{ .min = 1, .max = 2 };
    const mem_inst = try vm.MemoryInstance.init(allocator, limits);

    try store.mems.append(allocator, mem_inst);

    const globals_array = try allocator.alloc(types.Value, 0);
    const snap = try allocator.create(snapshot.Snapshot);
    snap.* = .{
        .allocator = allocator,
        .memory_backing = if (store.mems.items[0].virtual_mem) |vmem| try @constCast(&vmem).get_cow_backing() else null,
        .globals = globals_array,
        .cow_manager = @import("virtual_mem_cow.zig").CowMemoryManager.init(allocator),
    };
    defer snap.deinit();

    const policy = CompactionPolicy{
        .fragmentation_threshold = 0.1,
        .min_release_interval = 1,
        .max_rss_bytes = 100 * 1024 * 1024,
    };

    var compactor_obj = MemoryCompactor.init(allocator, policy);
    defer compactor_obj.deinit();
    compactor_obj.stats.live_bytes = 1024;

    var pool_stores = [_]*vm.Store{&store};
    try compactor_obj.onRelease(&pool_stores, snap);

    try std.testing.expectEqual(@as(usize, 1), compactor_obj.stats.compaction_count);
}
