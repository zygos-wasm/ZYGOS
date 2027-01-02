//! Contiguous 2 MiB / 1 GiB aligned huge-page allocator split from `hugepages.zig`.

const std = @import("std");
const builtin = @import("builtin");
const hp = @import("hugepages.zig");

pub const ContiguousBacking = enum(u8) { none, heap_aligned, os_mmap, win_virtual_alloc, injected };

pub const ContiguousAttempt = struct {
    ptr: [*]u8,
    len: usize,
    tier: hp.HugePageTier,
    hugetlb_1gb: bool = false,
    hugetlb_2mb: bool = false,
    backing: ContiguousBacking = .injected,
    raw_heap: ?[]u8 = null,
};

pub const ContiguousOps = struct {
    alloc: *const fn (?*anyopaque, std.mem.Allocator, usize, hp.HugePagePolicy) ?ContiguousAttempt,
    free: *const fn (?*anyopaque, std.mem.Allocator, *ContiguousAllocation) void,
    ctx: ?*anyopaque = null,
};

pub const ContiguousAllocation = struct {
    ptr: [*]u8 = @ptrFromInt(hp.PAGE_SIZE_2MB),
    len: usize = 0,
    raw_heap: ?[]u8 = null,
    backing: ContiguousBacking = .none,
    state: hp.HugePageState = .{},
    ops: ?ContiguousOps = null,

    pub fn deinit(self: *ContiguousAllocation, allocator: std.mem.Allocator) void {
        freeContiguous(self, allocator);
    }
};

fn blockMaskForSize(len: usize) u8 {
    if (len == 0) return 0;
    const blocks = @min(hp.MAX_1GB_BLOCKS, (len - 1) / hp.PAGE_SIZE_1GB + 1);
    return if (blocks >= hp.MAX_1GB_BLOCKS) 0xFF else (@as(u8, 1) << @intCast(blocks)) - 1;
}

/// Allocates a contiguous 2 MiB-aligned region via the provided backend,
/// populating observable tier, downgrade reason, and per-block bitmasks.
pub fn allocContiguousWithOps(
    allocator: std.mem.Allocator,
    size: usize,
    policy: hp.HugePagePolicy,
    ops: ContiguousOps,
) error{OutOfMemory}!ContiguousAllocation {
    const padded = std.math.add(usize, size, hp.PAGE_SIZE_2MB - 1) catch return error.OutOfMemory;
    const rounded = padded & ~(hp.PAGE_SIZE_2MB - 1);
    const alloc_size = if (rounded == 0) hp.PAGE_SIZE_2MB else rounded;
    const attempt = ops.alloc(ops.ctx, allocator, alloc_size, policy) orelse return error.OutOfMemory;
    const want_explicit = policy.prefer_1gb_hugetlb or policy.prefer_2mb_hugetlb;
    const got_hugetlb = (!policy.prefer_1gb_hugetlb or attempt.hugetlb_1gb) and
        (!policy.prefer_2mb_hugetlb or attempt.hugetlb_2mb or attempt.hugetlb_1gb);
    const tier_down = @backingInt(attempt.tier) < @backingInt(policy.requested_tier);
    const downgraded = tier_down or (want_explicit and !got_hugetlb);
    const reason: hp.DowngradeReason = if (want_explicit and !got_hugetlb) .hugetlb_pool_unavailable else if (tier_down) .requested_tier_unavailable else .none;
    if (downgraded) _ = hp.tier_downgrade_count.fetchAdd(1, .monotonic);
    _ = hp.contiguous_alloc_count.fetchAdd(1, .monotonic);
    return .{
        .ptr = attempt.ptr,
        .len = attempt.len,
        .raw_heap = attempt.raw_heap,
        .backing = attempt.backing,
        .state = .{
            .requested_tier = policy.requested_tier,
            .actual_tier = attempt.tier,
            .base_alignment = if (attempt.hugetlb_1gb) hp.PAGE_SIZE_1GB else hp.PAGE_SIZE_2MB,
            .prefer_1gb_hugetlb = policy.prefer_1gb_hugetlb,
            .prefer_2mb_hugetlb = policy.prefer_2mb_hugetlb,
            .hugetlb_1gb_blocks = if (attempt.hugetlb_1gb) blockMaskForSize(attempt.len) else 0,
            .hugetlb_2mb_blocks = if (attempt.hugetlb_2mb) blockMaskForSize(attempt.len) else 0,
            .downgraded = downgraded,
            .downgrade_reason = reason,
        },
        .ops = if (attempt.backing == .injected) ops else null,
    };
}

/// Releases a contiguous allocation and clears all per-block hugetlb bits.
pub fn freeContiguous(self: *ContiguousAllocation, allocator: std.mem.Allocator) void {
    switch (self.backing) {
        .injected => if (self.ops) |ops| ops.free(ops.ctx, allocator, self),
        .heap_aligned => if (self.raw_heap) |raw| allocator.free(raw),
        .os_mmap => if (comptime builtin.os.tag != .windows) {
            std.posix.munmap(@as([*]align(std.heap.page_size_min) u8, @alignCast(self.ptr))[0..self.len]);
        },
        .win_virtual_alloc => if (comptime builtin.os.tag == .windows) hp.win32.freeReservation(self.ptr),
        .none => {},
    }
    self.state.hugetlb_1gb_blocks = 0;
    self.state.hugetlb_2mb_blocks = 0;
    self.raw_heap = null;
    self.len = 0;
    self.backing = .none;
}

fn allocHeapAligned2Mb(allocator: std.mem.Allocator, alloc_size: usize, tier: hp.HugePageTier) ?ContiguousAttempt {
    const total = std.math.add(usize, alloc_size, hp.PAGE_SIZE_2MB - 1) catch return null;
    const raw = allocator.alloc(u8, total) catch return null;
    const ptr: [*]u8 = @ptrFromInt(std.mem.alignForward(usize, @intFromPtr(raw.ptr), hp.PAGE_SIZE_2MB));
    @memset(ptr[0..alloc_size], 0);
    return .{ .ptr = ptr, .len = alloc_size, .tier = tier, .backing = .heap_aligned, .raw_heap = raw };
}

fn nativeAllocContiguous(_: ?*anyopaque, allocator: std.mem.Allocator, alloc_size: usize, policy: hp.HugePagePolicy) ?ContiguousAttempt {
    if (comptime builtin.os.tag == .linux) {
        if (policy.prefer_1gb_hugetlb and policy.requested_tier == .huge_1gb and alloc_size >= hp.PAGE_SIZE_1GB) {
            const len_1gb = std.mem.alignForward(usize, alloc_size, hp.PAGE_SIZE_1GB);
            if (hp.linuxMmap(0, len_1gb, 0x3, hp.MAP_HUGETLB | hp.MAP_HUGE_1GB, false)) |ptr| {
                return .{ .ptr = ptr, .len = len_1gb, .tier = .huge_1gb, .hugetlb_1gb = true, .backing = .os_mmap };
            }
        }
        if (policy.prefer_2mb_hugetlb and policy.requested_tier != .none) {
            if (hp.linuxMmap(0, alloc_size, 0x3, hp.MAP_HUGETLB | hp.MAP_HUGE_2MB, false)) |ptr| {
                return .{ .ptr = ptr, .len = alloc_size, .tier = .huge_2mb, .hugetlb_2mb = true, .backing = .os_mmap };
            }
        }
        const a = allocHeapAligned2Mb(allocator, alloc_size, .huge_2mb) orelse return null;
        std.posix.madvise(@as([*]align(std.heap.page_size_min) u8, @alignCast(a.ptr)), alloc_size, std.posix.MADV.HUGEPAGE) catch {};
        return a;
    } else if (comptime builtin.os.tag == .windows) {
        if (policy.prefer_2mb_hugetlb and policy.requested_tier != .none) {
            if (hp.win32.tryAllocLargePages(alloc_size)) |ptr| {
                return .{ .ptr = ptr, .len = alloc_size, .tier = .huge_2mb, .hugetlb_2mb = true, .backing = .win_virtual_alloc };
            }
        }
        if (hp.win32.tryAllocAligned(alloc_size, hp.win32.MEM_RESERVE | hp.win32.MEM_COMMIT, hp.win32.PAGE_READWRITE, hp.PAGE_SIZE_2MB)) |ptr| {
            return .{ .ptr = ptr, .len = alloc_size, .tier = .none, .backing = .win_virtual_alloc };
        }
    } else if (comptime builtin.os.tag == .macos and builtin.cpu.arch == .x86_64) {
        if (policy.prefer_2mb_hugetlb and policy.requested_tier != .none) {
            if (std.posix.mmap(null, alloc_size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, @bitCast(hp.VM_FLAGS_SUPERPAGE_SIZE_2MB), 0)) |res| {
                return .{ .ptr = res.ptr, .len = res.len, .tier = .huge_2mb, .hugetlb_2mb = true, .backing = .os_mmap };
            } else |_| {}
        }
    }
    return allocHeapAligned2Mb(allocator, alloc_size, .none);
}

fn nativeFreeNoop(_: ?*anyopaque, _: std.mem.Allocator, _: *ContiguousAllocation) void {}

pub fn allocContiguous(allocator: std.mem.Allocator, size: usize, policy: hp.HugePagePolicy) error{OutOfMemory}!ContiguousAllocation {
    return allocContiguousWithOps(allocator, size, policy, .{ .alloc = nativeAllocContiguous, .free = nativeFreeNoop });
}
