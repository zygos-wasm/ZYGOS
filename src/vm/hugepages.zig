//! Huge page tier policy, alignment arithmetic, aligned virtual memory
//! reservation with observable fallback, and per-block hugetlb state.

const std = @import("std");
const builtin = @import("builtin");

pub const PAGE_SIZE_4KB: usize = 4 * 1024;
pub const PAGE_SIZE_64KB: usize = 64 * 1024;
pub const PAGE_SIZE_2MB: usize = 2 * 1024 * 1024;
pub const PAGE_SIZE_1GB: usize = 1024 * 1024 * 1024;
pub const MAX_1GB_BLOCKS: usize = 8;

pub const MAP_HUGETLB: u32 = 0x40000;
pub const MAP_HUGE_SHIFT: u5 = 26;
pub const MAP_HUGE_2MB: u32 = @as(u32, 21) << MAP_HUGE_SHIFT;
pub const MAP_HUGE_1GB: u32 = @as(u32, 30) << MAP_HUGE_SHIFT;
pub const MEM_LARGE_PAGES: u32 = 0x20000000;
pub const VM_FLAGS_SUPERPAGE_SIZE_2MB: u32 = 0x20000000;

/// Counts reservations that downgraded below their requested alignment tier.
pub var tier_downgrade_count = std.atomic.Value(u32).init(0);

pub fn defaultBaseAlignment() usize {
    return if (comptime builtin.os.tag == .windows) PAGE_SIZE_64KB else std.heap.page_size_min;
}

pub const HugePageTier = enum(u8) {
    none,
    huge_2mb,
    huge_1gb,

    pub fn alignmentBytes(self: HugePageTier) usize {
        return switch (self) {
            .huge_1gb => PAGE_SIZE_1GB,
            .huge_2mb => PAGE_SIZE_2MB,
            .none => defaultBaseAlignment(),
        };
    }

    pub fn nextFallback(self: HugePageTier) ?HugePageTier {
        return switch (self) {
            .huge_1gb => .huge_2mb,
            .huge_2mb => .none,
            .none => null,
        };
    }
};

pub const DowngradeReason = enum(u8) {
    none,
    requested_tier_unavailable,
    os_alignment_unsupported,
    hugetlb_pool_unavailable,
};

/// Virtual alignment and opt-in hugetlb policy (`prefer_1gb_hugetlb` governs
/// explicitly; no silent automatic promotion occurs when crossing 1 GiB).
pub const HugePagePolicy = struct {
    requested_tier: HugePageTier = .huge_1gb,
    prefer_1gb_hugetlb: bool = false,
    prefer_2mb_hugetlb: bool = false,
};

pub const ByteRange = struct {
    start: usize,
    end: usize,
};

/// Observable huge-page reservation and per-block hugetlb backing state.
/// Bit `k` in `hugetlb_1gb_blocks` tracks `[k * 1 GiB, (k + 1) * 1 GiB)` so
/// jumping grows never misclassify a hugetlb VMA as ordinary memory.
pub const HugePageState = struct {
    requested_tier: HugePageTier = .huge_1gb,
    actual_tier: HugePageTier = .none,
    base_alignment: usize = defaultBaseAlignment(),
    prefer_1gb_hugetlb: bool = false,
    prefer_2mb_hugetlb: bool = false,
    hugetlb_1gb_blocks: u8 = 0,
    downgraded: bool = false,
    downgrade_reason: DowngradeReason = .none,

    pub fn blockBit(block_index: usize) ?u8 {
        if (block_index >= MAX_1GB_BLOCKS) return null;
        return @as(u8, 1) << @intCast(block_index);
    }

    pub fn mark1GbBlock(self: *HugePageState, block_index: usize) error{BlockIndexOutOfRange}!void {
        self.hugetlb_1gb_blocks |= blockBit(block_index) orelse return error.BlockIndexOutOfRange;
    }

    pub fn clear1GbBlock(self: *HugePageState, block_index: usize) error{BlockIndexOutOfRange}!void {
        self.hugetlb_1gb_blocks &= ~(blockBit(block_index) orelse return error.BlockIndexOutOfRange);
    }

    pub fn is1GbBlock(self: HugePageState, block_index: usize) bool {
        const bit = blockBit(block_index) orelse return false;
        return (self.hugetlb_1gb_blocks & bit) != 0;
    }

    pub fn hugetlb1GbByteCount(self: HugePageState) usize {
        return @as(usize, @popCount(self.hugetlb_1gb_blocks)) * PAGE_SIZE_1GB;
    }

    /// Whole untouched 1 GiB blocks crossed while growing from `old_committed`
    /// to `new_size`. Returns 0 unless `prefer_1gb_hugetlb` is explicitly set.
    pub fn promotable1GbBlockMask(self: HugePageState, old_committed: usize, new_size: usize) u8 {
        if (!self.prefer_1gb_hugetlb or new_size <= old_committed) return 0;
        const max_addr = MAX_1GB_BLOCKS * PAGE_SIZE_1GB;
        if (old_committed >= max_addr) return 0;
        if (old_committed > std.math.maxInt(usize) - (PAGE_SIZE_1GB - 1)) return 0;
        const first_addr = std.mem.alignForward(usize, old_committed, PAGE_SIZE_1GB);
        const end_addr = std.mem.alignBackward(usize, @min(new_size, max_addr), PAGE_SIZE_1GB);
        if (end_addr <= first_addr) return 0;
        var mask: u8 = 0;
        var idx = first_addr / PAGE_SIZE_1GB;
        const end_block = end_addr / PAGE_SIZE_1GB;
        while (idx < end_block and idx < MAX_1GB_BLOCKS) : (idx += 1) {
            mask |= @as(u8, 1) << @intCast(idx);
        }
        return mask & ~self.hugetlb_1gb_blocks;
    }

    /// Contiguous non-hugetlb spans in `[0, committed_size)`, skipping every
    /// 1 GiB block whose bit is set in `hugetlb_1gb_blocks`.
    pub fn nonHugetlbSpans(
        self: HugePageState,
        committed_size: usize,
        out: *[MAX_1GB_BLOCKS + 1]ByteRange,
    ) []ByteRange {
        if (committed_size == 0) return out[0..0];
        var count: usize = 0;
        var span_start: ?usize = null;
        var offset: usize = 0;
        var block_idx: usize = 0;
        while (offset < committed_size) {
            const next = if (block_idx < MAX_1GB_BLOCKS)
                @min(committed_size, (block_idx + 1) * PAGE_SIZE_1GB)
            else
                committed_size;
            const is_hugetlb = (block_idx < MAX_1GB_BLOCKS) and self.is1GbBlock(block_idx);
            if (!is_hugetlb) {
                if (span_start == null) span_start = offset;
            } else if (span_start) |s| {
                out[count] = .{ .start = s, .end = offset };
                count += 1;
                span_start = null;
            }
            offset = next;
            block_idx += 1;
        }
        if (span_start) |s| {
            out[count] = .{ .start = s, .end = committed_size };
            count += 1;
        }
        return out[0..count];
    }
};

pub const AlignmentError = error{ InvalidSize, InvalidAlignment, Overflow };

/// Trimmed over-reservation geometry (`prefix_size + suffix_size == alignment`).
pub const TrimPlan = struct {
    overreserve_size: usize,
    aligned_base: usize,
    prefix_size: usize,
    suffix_offset: usize,
    suffix_size: usize,
};

pub fn computeOverreserveSize(reserve_size: usize, alignment: usize) AlignmentError!usize {
    if (reserve_size == 0) return error.InvalidSize;
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidAlignment;
    return std.math.add(usize, reserve_size, alignment) catch return error.Overflow;
}

pub fn computeTrimPlan(raw_base: usize, reserve_size: usize, alignment: usize) AlignmentError!TrimPlan {
    const overreserve_size = try computeOverreserveSize(reserve_size, alignment);
    if (raw_base > std.math.maxInt(usize) - (alignment - 1)) return error.Overflow;
    const aligned_base = std.mem.alignForward(usize, raw_base, alignment);
    const prefix_size = aligned_base - raw_base;
    const suffix_size = alignment - prefix_size;
    const suffix_offset = std.math.add(usize, aligned_base, reserve_size) catch return error.Overflow;
    return .{
        .overreserve_size = overreserve_size,
        .aligned_base = aligned_base,
        .prefix_size = prefix_size,
        .suffix_offset = suffix_offset,
        .suffix_size = suffix_size,
    };
}

pub const ReservationResult = struct {
    base_ptr: [*]u8,
    reserved_size: usize,
    state: HugePageState,
};

pub const ReserveOps = struct {
    tryReserveTier: *const fn (ctx: ?*anyopaque, reserve_size: usize, tier: HugePageTier) ?[*]u8,
    ctx: ?*anyopaque = null,
};

/// Reserves address space via `huge_1gb -> huge_2mb -> none`, recording any
/// downgrade on the returned state and in `tier_downgrade_count`.
pub fn reserveAlignedWithOps(
    reserve_size: usize,
    policy: HugePagePolicy,
    ops: ReserveOps,
) error{ InvalidSize, SystemResources }!ReservationResult {
    if (reserve_size == 0) return error.InvalidSize;
    var maybe_tier: ?HugePageTier = policy.requested_tier;
    while (maybe_tier) |tier| : (maybe_tier = tier.nextFallback()) {
        if (ops.tryReserveTier(ops.ctx, reserve_size, tier)) |base_ptr| {
            const downgraded = tier != policy.requested_tier;
            if (downgraded) _ = tier_downgrade_count.fetchAdd(1, .monotonic);
            return .{
                .base_ptr = base_ptr,
                .reserved_size = reserve_size,
                .state = .{
                    .requested_tier = policy.requested_tier,
                    .actual_tier = tier,
                    .base_alignment = tier.alignmentBytes(),
                    .prefer_1gb_hugetlb = policy.prefer_1gb_hugetlb,
                    .prefer_2mb_hugetlb = policy.prefer_2mb_hugetlb,
                    .hugetlb_1gb_blocks = 0,
                    .downgraded = downgraded,
                    .downgrade_reason = if (downgraded) .requested_tier_unavailable else .none,
                },
            };
        }
    }
    return error.SystemResources;
}

pub fn reserveAligned(
    reserve_size: usize,
    policy: HugePagePolicy,
) error{ InvalidSize, SystemResources }!ReservationResult {
    return reserveAlignedWithOps(reserve_size, policy, .{ .tryReserveTier = nativeTryReserveTier });
}

const win32 = if (builtin.os.tag == .windows) struct {
    const MEM_RESERVE: u32 = 0x00002000;
    const MEM_RELEASE: u32 = 0x00008000;
    const PAGE_NOACCESS: u32 = 0x01;
    const EXTENDED_PARAM_ADDR_REQS: u64 = 1;

    const MEM_ADDRESS_REQUIREMENTS = extern struct {
        lowest_starting_address: ?*anyopaque = null,
        highest_ending_address: ?*anyopaque = null,
        alignment: usize = 0,
    };

    const MEM_EXTENDED_PARAMETER = extern struct {
        type_and_reserved: u64,
        pointer: ?*anyopaque,
    };

    const VirtualAlloc2Fn = *const fn (?*anyopaque, ?*anyopaque, usize, u32, u32, ?[*]MEM_EXTENDED_PARAMETER, u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetModuleHandleA(lpModuleName: ?[*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(hModule: *anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn VirtualAlloc(lpAddress: ?*anyopaque, dwSize: usize, flAllocationType: u32, flProtect: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn VirtualFree(lpAddress: *anyopaque, dwSize: usize, dwFreeType: u32) callconv(.winapi) i32;

    fn tryReserve(reserve_size: usize, tier: HugePageTier) ?[*]u8 {
        if (tier == .none) {
            const raw = VirtualAlloc(null, reserve_size, MEM_RESERVE, PAGE_NOACCESS) orelse return null;
            return @ptrCast(raw);
        }
        const kernelbase = GetModuleHandleA("kernelbase.dll") orelse return null;
        const proc = GetProcAddress(kernelbase, "VirtualAlloc2") orelse return null;
        const virtualAlloc2: VirtualAlloc2Fn = @ptrCast(proc);
        const alignment = tier.alignmentBytes();
        var reqs = MEM_ADDRESS_REQUIREMENTS{ .alignment = alignment };
        var params = [_]MEM_EXTENDED_PARAMETER{.{
            .type_and_reserved = EXTENDED_PARAM_ADDR_REQS,
            .pointer = @ptrCast(&reqs),
        }};
        const raw = virtualAlloc2(null, null, reserve_size, MEM_RESERVE, PAGE_NOACCESS, &params, params.len) orelse return null;
        if (@intFromPtr(raw) % alignment != 0) {
            _ = VirtualFree(raw, 0, MEM_RELEASE);
            return null;
        }
        return @ptrCast(raw);
    }
} else struct {};

fn nativeTryReserveTier(_: ?*anyopaque, reserve_size: usize, tier: HugePageTier) ?[*]u8 {
    if (comptime builtin.os.tag == .windows) return win32.tryReserve(reserve_size, tier);
    const posix = std.posix;
    const prot = posix.PROT{};
    const flags = posix.MAP{ .TYPE = .PRIVATE, .ANONYMOUS = true };
    if (tier == .none) {
        const res = posix.mmap(null, reserve_size, prot, flags, -1, 0) catch return null;
        return res.ptr;
    }
    const alignment = tier.alignmentBytes();
    const overreserve = computeOverreserveSize(reserve_size, alignment) catch return null;
    const res = posix.mmap(null, overreserve, prot, flags, -1, 0) catch return null;
    const plan = computeTrimPlan(@intFromPtr(res.ptr), reserve_size, alignment) catch {
        posix.munmap(res);
        return null;
    };
    if (plan.prefix_size > 0) posix.munmap(res[0..plan.prefix_size]);
    if (plan.suffix_size > 0) {
        const suffix_ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(plan.suffix_offset);
        posix.munmap(suffix_ptr[0..plan.suffix_size]);
    }
    return @ptrFromInt(plan.aligned_base);
}
