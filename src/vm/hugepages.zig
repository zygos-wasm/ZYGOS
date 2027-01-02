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
pub var contiguous_alloc_count = std.atomic.Value(u32).init(0);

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

pub const ByteRange = struct { start: usize, end: usize };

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
    hugetlb_2mb_blocks: u8 = 0,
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

    pub fn anyHugetlbBlocks(self: HugePageState) u8 {
        return self.hugetlb_1gb_blocks | self.hugetlb_2mb_blocks;
    }

    pub fn isHugetlbBlock(self: HugePageState, block_index: usize) bool {
        const bit = blockBit(block_index) orelse return false;
        return (self.anyHugetlbBlocks() & bit) != 0;
    }

    pub fn hugetlb1GbByteCount(self: HugePageState) usize {
        const bytes: u64 = @as(u64, @popCount(self.hugetlb_1gb_blocks)) * @as(u64, PAGE_SIZE_1GB);
        return @intCast(@min(bytes, @as(u64, std.math.maxInt(usize))));
    }

    /// Whole untouched 1 GiB blocks crossed while growing from `old_committed`
    /// to `new_size`. Returns 0 unless `prefer_1gb_hugetlb` is explicitly set.
    pub fn promotable1GbBlockMask(self: HugePageState, old_committed: usize, new_size: usize) u8 {
        if (!self.prefer_1gb_hugetlb or new_size <= old_committed) return 0;
        const max_addr_u64: u64 = @as(u64, MAX_1GB_BLOCKS) * @as(u64, PAGE_SIZE_1GB);
        const max_addr: usize = @intCast(@min(max_addr_u64, @as(u64, std.math.maxInt(usize))));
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
        return mask & ~self.anyHugetlbBlocks();
    }

    /// Contiguous non-hugetlb spans in `[0, committed_size)`, skipping every
    /// 1 GiB block backed by explicit 1 GiB or 2 MiB hugetlb pages.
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
            const next = if (block_idx < MAX_1GB_BLOCKS) blk: {
                const block_end_u64: u64 = @as(u64, block_idx + 1) * @as(u64, PAGE_SIZE_1GB);
                const block_end: usize = @intCast(@min(block_end_u64, @as(u64, std.math.maxInt(usize))));
                break :blk @min(committed_size, block_end);
            } else committed_size;
            const is_hugetlb = (block_idx < MAX_1GB_BLOCKS) and self.isHugetlbBlock(block_idx);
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
    const MEM_COMMIT: u32 = 0x00001000;
    const MEM_RESERVE: u32 = 0x00002000;
    const MEM_RELEASE: u32 = 0x00008000;
    const PAGE_NOACCESS: u32 = 0x01;
    const PAGE_READWRITE: u32 = 0x04;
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
    extern "kernel32" fn GetLargePageMinimum() callconv(.winapi) usize;
    extern "kernel32" fn VirtualAlloc(lpAddress: ?*anyopaque, dwSize: usize, flAllocationType: u32, flProtect: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn VirtualFree(lpAddress: *anyopaque, dwSize: usize, dwFreeType: u32) callconv(.winapi) i32;

    fn tryAllocAligned(size: usize, alloc_flags: u32, prot: u32, alignment: usize) ?[*]u8 {
        const kernelbase = GetModuleHandleA("kernelbase.dll") orelse return null;
        const proc = GetProcAddress(kernelbase, "VirtualAlloc2") orelse return null;
        const virtualAlloc2: VirtualAlloc2Fn = @ptrCast(proc);
        var reqs = MEM_ADDRESS_REQUIREMENTS{ .alignment = alignment };
        var params = [_]MEM_EXTENDED_PARAMETER{.{ .type_and_reserved = EXTENDED_PARAM_ADDR_REQS, .pointer = @ptrCast(&reqs) }};
        const raw = virtualAlloc2(null, null, size, alloc_flags, prot, &params, params.len) orelse return null;
        if (@intFromPtr(raw) % alignment != 0) {
            _ = VirtualFree(raw, 0, MEM_RELEASE);
            return null;
        }
        return @ptrCast(raw);
    }

    fn tryReserve(reserve_size: usize, tier: HugePageTier) ?[*]u8 {
        if (tier == .none) {
            const raw = VirtualAlloc(null, reserve_size, MEM_RESERVE, PAGE_NOACCESS) orelse return null;
            return @ptrCast(raw);
        }
        return tryAllocAligned(reserve_size, MEM_RESERVE, PAGE_NOACCESS, tier.alignmentBytes());
    }

    fn tryAllocLargePages(size: usize) ?[*]u8 {
        const min_lp = GetLargePageMinimum();
        if (min_lp == 0 or size % min_lp != 0) return null;
        const raw = VirtualAlloc(null, size, MEM_RESERVE | MEM_COMMIT | MEM_LARGE_PAGES, PAGE_READWRITE) orelse return null;
        if (@intFromPtr(raw) % PAGE_SIZE_2MB != 0) {
            _ = VirtualFree(raw, 0, MEM_RELEASE);
            return null;
        }
        return @ptrCast(raw);
    }

    fn freeReservation(ptr: [*]u8) void {
        _ = VirtualFree(ptr, 0, MEM_RELEASE);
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

pub const PromotionError = error{HugetlbPromotionFailed};

pub const PromotionResult = struct { promoted_1gb_mask: u8 = 0, promoted_2mb_mask: u8 = 0 };

/// Injectable mapping backend for deterministic per-block promotion tests.
pub const PromotionOps = struct {
    mapHugetlb1Gb: *const fn (ctx: ?*anyopaque, addr: usize, len: usize) bool,
    mapHugetlb2Mb: *const fn (ctx: ?*anyopaque, addr: usize, len: usize) bool,
    remapProtNone: *const fn (ctx: ?*anyopaque, addr: usize, len: usize) void,
    ctx: ?*anyopaque = null,
};

/// Promotes whole untouched 1 GiB blocks selected by `promotable1GbBlockMask`.
/// On failure, never assumes the prior mapping survived `MAP_FIXED`: always
/// remaps the failed block and any block promoted earlier in this batch to
/// `PROT_NONE`, clears their bits, records the downgrade, and returns an error.
pub fn promote1GbBlocksWithOps(
    state: *HugePageState,
    base_addr: usize,
    old_committed: usize,
    new_size: usize,
    ops: PromotionOps,
) PromotionError!PromotionResult {
    const candidates = state.promotable1GbBlockMask(old_committed, new_size);
    if (candidates == 0) return .{};

    var promoted_1gb: u8 = 0;
    var promoted_2mb: u8 = 0;

    for (0..MAX_1GB_BLOCKS) |block_idx| {
        const bit = @as(u8, 1) << @intCast(block_idx);
        if ((candidates & bit) == 0) continue;
        const block_addr = base_addr + block_idx * PAGE_SIZE_1GB;

        if (ops.mapHugetlb1Gb(ops.ctx, block_addr, PAGE_SIZE_1GB)) {
            state.hugetlb_1gb_blocks |= bit;
            promoted_1gb |= bit;
            continue;
        }
        if (state.prefer_2mb_hugetlb and ops.mapHugetlb2Mb(ops.ctx, block_addr, PAGE_SIZE_1GB)) {
            state.hugetlb_2mb_blocks |= bit;
            promoted_2mb |= bit;
            state.actual_tier = .huge_2mb;
            state.downgraded = true;
            state.downgrade_reason = .hugetlb_pool_unavailable;
            _ = tier_downgrade_count.fetchAdd(1, .monotonic);
            continue;
        }

        ops.remapProtNone(ops.ctx, block_addr, PAGE_SIZE_1GB);
        const batch = promoted_1gb | promoted_2mb;
        for (0..MAX_1GB_BLOCKS) |j| {
            const rb_bit = @as(u8, 1) << @intCast(j);
            if ((batch & rb_bit) != 0) {
                ops.remapProtNone(ops.ctx, base_addr + j * PAGE_SIZE_1GB, PAGE_SIZE_1GB);
            }
        }
        state.hugetlb_1gb_blocks &= ~promoted_1gb;
        state.hugetlb_2mb_blocks &= ~promoted_2mb;
        state.downgraded = true;
        state.downgrade_reason = .hugetlb_pool_unavailable;
        _ = tier_downgrade_count.fetchAdd(1, .monotonic);
        return error.HugetlbPromotionFailed;
    }

    return .{ .promoted_1gb_mask = promoted_1gb, .promoted_2mb_mask = promoted_2mb };
}

fn linuxMmap(addr: usize, len: usize, prot: u32, extra_flags: u32, fixed: bool) ?[*]u8 {
    if (comptime builtin.os.tag != .linux) return null;
    const base_flags: u32 = @bitCast(std.os.linux.MAP{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = fixed });
    const rc = std.os.linux.mmap(
        @ptrFromInt(addr),
        len,
        @bitCast(prot),
        @bitCast(base_flags | extra_flags),
        -1,
        0,
    );
    if (std.os.linux.errno(rc) != .SUCCESS) return null;
    if (fixed and rc != addr) return null;
    return @ptrFromInt(rc);
}

fn nativeMapHugetlb1Gb(_: ?*anyopaque, addr: usize, len: usize) bool {
    return linuxMmap(addr, len, 0x3, MAP_HUGETLB | MAP_HUGE_1GB, true) != null;
}

fn nativeMapHugetlb2Mb(_: ?*anyopaque, addr: usize, len: usize) bool {
    return linuxMmap(addr, len, 0x3, MAP_HUGETLB | MAP_HUGE_2MB, true) != null;
}

fn nativeRemapProtNone(_: ?*anyopaque, addr: usize, len: usize) void {
    _ = linuxMmap(addr, len, 0x0, 0, true);
}

pub fn promote1GbBlocks(
    state: *HugePageState,
    base_ptr: [*]u8,
    old_committed: usize,
    new_size: usize,
) PromotionError!PromotionResult {
    if (comptime builtin.os.tag != .linux) return .{};
    return promote1GbBlocksWithOps(state, @intFromPtr(base_ptr), old_committed, new_size, .{
        .mapHugetlb1Gb = nativeMapHugetlb1Gb,
        .mapHugetlb2Mb = nativeMapHugetlb2Mb,
        .remapProtNone = nativeRemapProtNone,
    });
}

/// Remaps every block in `mask` back to anonymous `PROT_NONE` and clears its
/// bits from both hugetlb masks.
pub fn demoteBlocksToProtNone(state: *HugePageState, base_ptr: [*]u8, mask: u8) void {
    if (mask == 0) return;
    const base_addr = @intFromPtr(base_ptr);
    if (comptime builtin.os.tag == .linux) {
        for (0..MAX_1GB_BLOCKS) |block_idx| {
            const bit = @as(u8, 1) << @intCast(block_idx);
            if ((mask & bit) != 0) {
                nativeRemapProtNone(null, base_addr + block_idx * PAGE_SIZE_1GB, PAGE_SIZE_1GB);
            }
        }
    }
    state.hugetlb_1gb_blocks &= ~mask;
    state.hugetlb_2mb_blocks &= ~mask;
}

pub fn demoteAllHugetlbToProtNone(state: *HugePageState, base_ptr: [*]u8) void {
    demoteBlocksToProtNone(state, base_ptr, state.anyHugetlbBlocks());
}

/// Injectable callbacks for span-aware reset and reclaim operations.
pub const SpanActionOps = struct {
    zeroHugetlbBlock: *const fn (ctx: ?*anyopaque, offset: usize, len: usize) void,
    madviseDontNeed: *const fn (ctx: ?*anyopaque, offset: usize, len: usize) void,
    ctx: ?*anyopaque = null,
};

pub fn resetPagesWithOps(state: HugePageState, committed_size: usize, ops: SpanActionOps) void {
    if (committed_size == 0) return;
    for (0..MAX_1GB_BLOCKS) |block_idx| {
        if (!state.isHugetlbBlock(block_idx)) continue;
        const start = block_idx * PAGE_SIZE_1GB;
        if (start >= committed_size) break;
        const len = @min(PAGE_SIZE_1GB, committed_size - start);
        ops.zeroHugetlbBlock(ops.ctx, start, len);
    }
    var buf: [MAX_1GB_BLOCKS + 1]ByteRange = undefined;
    for (state.nonHugetlbSpans(committed_size, &buf)) |span| {
        ops.madviseDontNeed(ops.ctx, span.start, span.end - span.start);
    }
}

pub fn discardPagesWithOps(
    state: HugePageState,
    committed_size: usize,
    madviseDontNeed: *const fn (ctx: ?*anyopaque, offset: usize, len: usize) void,
    ctx: ?*anyopaque,
) void {
    if (committed_size == 0) return;
    var buf: [MAX_1GB_BLOCKS + 1]ByteRange = undefined;
    for (state.nonHugetlbSpans(committed_size, &buf)) |span| {
        madviseDontNeed(ctx, span.start, span.end - span.start);
    }
}

fn protectSpanPosix(addr: usize, len: usize, pkey: i32) !void {
    if (len == 0) return;
    if (comptime builtin.os.tag == .linux) {
        if (pkey >= 0) {
            const sys_id: std.os.linux.SYS = @fromBackingInt(@intCast(@import("hardware_sandbox.zig").sys_pkey_mprotect));
            const rc = std.os.linux.syscall4(sys_id, addr, len, 0x3, @bitCast(@as(isize, pkey)));
            if (std.os.linux.errno(rc) != .SUCCESS) return error.OutOfMemory;
            return;
        }
    }
    const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(addr);
    try std.process.protectMemory(ptr[0..len], .{ .read = true, .write = true });
}

/// Applies read/write protection (and Linux PKU key when present) separately
/// to newly promoted 1 GiB hugetlb blocks and to non-hugetlb spans.
pub fn protectRegionPosix(
    state: HugePageState,
    base_ptr: [*]u8,
    aligned_size: usize,
    pkey: i32,
    promoted_mask: u8,
) !void {
    const base_addr = @intFromPtr(base_ptr);
    if (state.anyHugetlbBlocks() == 0) {
        try protectSpanPosix(base_addr, aligned_size, pkey);
        return;
    }
    if (comptime builtin.os.tag == .linux) {
        if (pkey >= 0 and promoted_mask != 0) {
            for (0..MAX_1GB_BLOCKS) |block_idx| {
                const bit = @as(u8, 1) << @intCast(block_idx);
                if ((promoted_mask & bit) != 0) {
                    try protectSpanPosix(base_addr + block_idx * PAGE_SIZE_1GB, PAGE_SIZE_1GB, pkey);
                }
            }
        }
    }
    var buf: [MAX_1GB_BLOCKS + 1]ByteRange = undefined;
    for (state.nonHugetlbSpans(aligned_size, &buf)) |span| {
        try protectSpanPosix(base_addr + span.start, span.end - span.start, pkey);
    }
}

pub fn adviseHugepageNonHugetlb(state: HugePageState, base_ptr: [*]u8, aligned_size: usize) void {
    if (comptime builtin.os.tag != .linux) return;
    if (aligned_size == 0) return;
    const base_addr = @intFromPtr(base_ptr);
    var buf: [MAX_1GB_BLOCKS + 1]ByteRange = undefined;
    for (state.nonHugetlbSpans(aligned_size, &buf)) |span| {
        const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(base_addr + span.start);
        std.posix.madvise(ptr, span.end - span.start, std.posix.MADV.HUGEPAGE) catch {};
    }
}

pub fn rollbackGrowPosix(
    state: *HugePageState,
    base_ptr: [*]u8,
    old_committed: usize,
    aligned_size: usize,
    promoted_mask: u8,
) void {
    demoteBlocksToProtNone(state, base_ptr, promoted_mask);
    if (aligned_size <= old_committed) return;
    const base_addr = @intFromPtr(base_ptr);
    var buf: [MAX_1GB_BLOCKS + 1]ByteRange = undefined;
    for (state.nonHugetlbSpans(aligned_size, &buf)) |span| {
        const s = @max(span.start, old_committed);
        if (s >= span.end) continue;
        const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(base_addr + s);
        const chunk: []align(std.heap.page_size_min) u8 = @alignCast(ptr[0 .. span.end - s]);
        std.process.protectMemory(chunk, .{ .read = false, .write = false }) catch {};
    }
}

fn nativeZeroHugetlb(raw_ctx: ?*anyopaque, offset: usize, len: usize) void {
    const base_ptr: [*]u8 = @ptrCast(raw_ctx.?);
    @memset(base_ptr[offset .. offset + len], 0);
}

fn nativeMadviseDontNeed(raw_ctx: ?*anyopaque, offset: usize, len: usize) void {
    if (comptime builtin.os.tag == .windows) return;
    const base_addr = @intFromPtr(raw_ctx.?);
    const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(base_addr + offset);
    std.posix.madvise(ptr, len, std.posix.MADV.DONTNEED) catch {};
}

pub fn resetPagesPosix(state: HugePageState, base_ptr: [*]u8, committed_size: usize) void {
    resetPagesWithOps(state, committed_size, .{
        .zeroHugetlbBlock = nativeZeroHugetlb,
        .madviseDontNeed = nativeMadviseDontNeed,
        .ctx = base_ptr,
    });
}

pub fn discardPagesLinux(state: HugePageState, base_ptr: [*]u8, committed_size: usize) void {
    if (comptime builtin.os.tag != .linux) return;
    discardPagesWithOps(state, committed_size, nativeMadviseDontNeed, base_ptr);
}

pub const ContiguousBacking = enum(u8) { none, heap_aligned, os_mmap, win_virtual_alloc, injected };

pub const ContiguousAttempt = struct {
    ptr: [*]u8,
    len: usize,
    tier: HugePageTier,
    hugetlb_1gb: bool = false,
    hugetlb_2mb: bool = false,
    backing: ContiguousBacking = .injected,
    raw_heap: ?[]u8 = null,
};

pub const ContiguousOps = struct {
    alloc: *const fn (?*anyopaque, std.mem.Allocator, usize, HugePagePolicy) ?ContiguousAttempt,
    free: *const fn (?*anyopaque, std.mem.Allocator, *ContiguousAllocation) void,
    ctx: ?*anyopaque = null,
};

pub const ContiguousAllocation = struct {
    ptr: [*]u8 = @ptrFromInt(PAGE_SIZE_2MB),
    len: usize = 0,
    raw_heap: ?[]u8 = null,
    backing: ContiguousBacking = .none,
    state: HugePageState = .{},
    ops: ?ContiguousOps = null,

    pub fn deinit(self: *ContiguousAllocation, allocator: std.mem.Allocator) void {
        freeContiguous(self, allocator);
    }
};

fn blockMaskForSize(len: usize) u8 {
    if (len == 0) return 0;
    const blocks = @min(MAX_1GB_BLOCKS, (len - 1) / PAGE_SIZE_1GB + 1);
    return if (blocks >= MAX_1GB_BLOCKS) 0xFF else (@as(u8, 1) << @intCast(blocks)) - 1;
}

/// Allocates a contiguous 2 MiB-aligned region via the provided backend,
/// populating observable tier, downgrade reason, and per-block bitmasks.
pub fn allocContiguousWithOps(
    allocator: std.mem.Allocator,
    size: usize,
    policy: HugePagePolicy,
    ops: ContiguousOps,
) error{OutOfMemory}!ContiguousAllocation {
    const padded = std.math.add(usize, size, PAGE_SIZE_2MB - 1) catch return error.OutOfMemory;
    const rounded = padded & ~(PAGE_SIZE_2MB - 1);
    const alloc_size = if (rounded == 0) PAGE_SIZE_2MB else rounded;
    const attempt = ops.alloc(ops.ctx, allocator, alloc_size, policy) orelse return error.OutOfMemory;
    const want_explicit = policy.prefer_1gb_hugetlb or policy.prefer_2mb_hugetlb;
    const got_hugetlb = (!policy.prefer_1gb_hugetlb or attempt.hugetlb_1gb) and
        (!policy.prefer_2mb_hugetlb or attempt.hugetlb_2mb or attempt.hugetlb_1gb);
    const tier_down = @backingInt(attempt.tier) < @backingInt(policy.requested_tier);
    const downgraded = tier_down or (want_explicit and !got_hugetlb);
    const reason: DowngradeReason = if (want_explicit and !got_hugetlb) .hugetlb_pool_unavailable else if (tier_down) .requested_tier_unavailable else .none;
    if (downgraded) _ = tier_downgrade_count.fetchAdd(1, .monotonic);
    _ = contiguous_alloc_count.fetchAdd(1, .monotonic);
    return .{
        .ptr = attempt.ptr,
        .len = attempt.len,
        .raw_heap = attempt.raw_heap,
        .backing = attempt.backing,
        .state = .{
            .requested_tier = policy.requested_tier,
            .actual_tier = attempt.tier,
            .base_alignment = if (attempt.hugetlb_1gb) PAGE_SIZE_1GB else PAGE_SIZE_2MB,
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
        .win_virtual_alloc => if (comptime builtin.os.tag == .windows) win32.freeReservation(self.ptr),
        .none => {},
    }
    self.state.hugetlb_1gb_blocks = 0;
    self.state.hugetlb_2mb_blocks = 0;
    self.raw_heap = null;
    self.len = 0;
    self.backing = .none;
}

fn allocHeapAligned2Mb(allocator: std.mem.Allocator, alloc_size: usize, tier: HugePageTier) ?ContiguousAttempt {
    const total = std.math.add(usize, alloc_size, PAGE_SIZE_2MB - 1) catch return null;
    const raw = allocator.alloc(u8, total) catch return null;
    const ptr: [*]u8 = @ptrFromInt(std.mem.alignForward(usize, @intFromPtr(raw.ptr), PAGE_SIZE_2MB));
    @memset(ptr[0..alloc_size], 0);
    return .{ .ptr = ptr, .len = alloc_size, .tier = tier, .backing = .heap_aligned, .raw_heap = raw };
}

fn nativeAllocContiguous(_: ?*anyopaque, allocator: std.mem.Allocator, alloc_size: usize, policy: HugePagePolicy) ?ContiguousAttempt {
    if (comptime builtin.os.tag == .linux) {
        if (policy.prefer_1gb_hugetlb and policy.requested_tier == .huge_1gb and alloc_size >= PAGE_SIZE_1GB) {
            const len_1gb = std.mem.alignForward(usize, alloc_size, PAGE_SIZE_1GB);
            if (linuxMmap(0, len_1gb, 0x3, MAP_HUGETLB | MAP_HUGE_1GB, false)) |ptr| {
                return .{ .ptr = ptr, .len = len_1gb, .tier = .huge_1gb, .hugetlb_1gb = true, .backing = .os_mmap };
            }
        }
        if (policy.prefer_2mb_hugetlb and policy.requested_tier != .none) {
            if (linuxMmap(0, alloc_size, 0x3, MAP_HUGETLB | MAP_HUGE_2MB, false)) |ptr| {
                return .{ .ptr = ptr, .len = alloc_size, .tier = .huge_2mb, .hugetlb_2mb = true, .backing = .os_mmap };
            }
        }
        const a = allocHeapAligned2Mb(allocator, alloc_size, .huge_2mb) orelse return null;
        std.posix.madvise(@as([*]align(std.heap.page_size_min) u8, @alignCast(a.ptr)), alloc_size, std.posix.MADV.HUGEPAGE) catch {};
        return a;
    } else if (comptime builtin.os.tag == .windows) {
        if (policy.prefer_2mb_hugetlb and policy.requested_tier != .none) {
            if (win32.tryAllocLargePages(alloc_size)) |ptr| {
                return .{ .ptr = ptr, .len = alloc_size, .tier = .huge_2mb, .hugetlb_2mb = true, .backing = .win_virtual_alloc };
            }
        }
        if (win32.tryAllocAligned(alloc_size, win32.MEM_RESERVE | win32.MEM_COMMIT, win32.PAGE_READWRITE, PAGE_SIZE_2MB)) |ptr| {
            return .{ .ptr = ptr, .len = alloc_size, .tier = .none, .backing = .win_virtual_alloc };
        }
    } else if (comptime builtin.os.tag == .macos and builtin.cpu.arch == .x86_64) {
        if (policy.prefer_2mb_hugetlb and policy.requested_tier != .none) {
            if (std.posix.mmap(null, alloc_size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, @bitCast(VM_FLAGS_SUPERPAGE_SIZE_2MB), 0)) |res| {
                return .{ .ptr = res.ptr, .len = res.len, .tier = .huge_2mb, .hugetlb_2mb = true, .backing = .os_mmap };
            } else |_| {}
        }
    }
    return allocHeapAligned2Mb(allocator, alloc_size, .none);
}

fn nativeFreeNoop(_: ?*anyopaque, _: std.mem.Allocator, _: *ContiguousAllocation) void {}

pub fn allocContiguous(allocator: std.mem.Allocator, size: usize, policy: HugePagePolicy) error{OutOfMemory}!ContiguousAllocation {
    return allocContiguousWithOps(allocator, size, policy, .{ .alloc = nativeAllocContiguous, .free = nativeFreeNoop });
}
