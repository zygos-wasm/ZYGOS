const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const hp = zygos.vm.virtual_mem.hugepages;
const VirtualMemory = zygos.vm.virtual_mem.VirtualMemory;

const MockOpsCtx = struct {
    allow_1gb: bool,
    allow_2mb: bool,
    allow_none: bool,
    calls: [3]hp.HugePageTier = undefined,
    call_count: usize = 0,
    dummy_buf: [64]u8 align(64) = @splat(0),

    fn tryReserve(raw_ctx: ?*anyopaque, _: usize, tier: hp.HugePageTier) ?[*]u8 {
        const self: *MockOpsCtx = @ptrCast(@alignCast(raw_ctx.?));
        if (self.call_count < self.calls.len) {
            self.calls[self.call_count] = tier;
        }
        self.call_count += 1;
        const ok = switch (tier) {
            .huge_1gb => self.allow_1gb,
            .huge_2mb => self.allow_2mb,
            .none => self.allow_none,
        };
        return if (ok) &self.dummy_buf else null;
    }
};

fn expectTrimInvariants(raw_base: usize, reserve_size: usize, alignment: usize) !hp.TrimPlan {
    const plan = try hp.computeTrimPlan(raw_base, reserve_size, alignment);
    try std.testing.expectEqual(reserve_size + alignment, plan.overreserve_size);
    try std.testing.expectEqual(@as(usize, 0), plan.aligned_base % alignment);
    try std.testing.expect(plan.aligned_base >= raw_base);
    try std.testing.expect(plan.prefix_size < alignment);
    try std.testing.expectEqual(alignment, plan.prefix_size + plan.suffix_size);
    try std.testing.expectEqual(reserve_size, plan.overreserve_size - plan.prefix_size - plan.suffix_size);
    try std.testing.expectEqual(plan.aligned_base + reserve_size, plan.suffix_offset);
    return plan;
}

test "alignment arithmetic keeps prefix plus suffix equal to alignment" {
    const reserve_8gb = VirtualMemory.RESERVATION_SIZE;
    const p1 = try expectTrimInvariants(0x7fd0_0e3f_3000, reserve_8gb, hp.PAGE_SIZE_1GB);
    try std.testing.expectEqual(@as(usize, 0x7fd0_4000_0000), p1.aligned_base);
    try std.testing.expectEqual(@as(usize, 9) * hp.PAGE_SIZE_1GB, p1.overreserve_size);

    const p2 = try expectTrimInvariants(0x7fd0_4000_0000, reserve_8gb, hp.PAGE_SIZE_1GB);
    try std.testing.expectEqual(@as(usize, 0), p2.prefix_size);
    try std.testing.expectEqual(hp.PAGE_SIZE_1GB, p2.suffix_size);

    const p3 = try expectTrimInvariants(0x7fd0_3fff_f000, reserve_8gb, hp.PAGE_SIZE_1GB);
    try std.testing.expectEqual(@as(usize, hp.PAGE_SIZE_4KB), p3.prefix_size);
    try std.testing.expectEqual(hp.PAGE_SIZE_1GB - hp.PAGE_SIZE_4KB, p3.suffix_size);

    _ = try expectTrimInvariants(0x1000, reserve_8gb, hp.PAGE_SIZE_1GB);
    _ = try expectTrimInvariants(0x7f00_0010_1000, reserve_8gb, hp.PAGE_SIZE_2MB);
    _ = try expectTrimInvariants(0x7f00_0020_0000, reserve_8gb, hp.PAGE_SIZE_2MB);
}

test "alignment arithmetic rejects invalid size, alignment, and overflow" {
    try std.testing.expectError(error.InvalidSize, hp.computeOverreserveSize(0, hp.PAGE_SIZE_1GB));
    try std.testing.expectError(error.InvalidAlignment, hp.computeOverreserveSize(hp.PAGE_SIZE_4KB, 0));
    try std.testing.expectError(error.InvalidAlignment, hp.computeOverreserveSize(hp.PAGE_SIZE_4KB, 3 * hp.PAGE_SIZE_4KB));
    try std.testing.expectError(error.Overflow, hp.computeOverreserveSize(std.math.maxInt(usize), hp.PAGE_SIZE_1GB));
    try std.testing.expectError(error.Overflow, hp.computeTrimPlan(std.math.maxInt(usize) - 16, hp.PAGE_SIZE_4KB, hp.PAGE_SIZE_1GB));
}

test "fallback ladder records every tier downgrade explicitly" {
    const reserve_8gb = VirtualMemory.RESERVATION_SIZE;
    const before_count = hp.tier_downgrade_count.load(.monotonic);

    var ctx1 = MockOpsCtx{ .allow_1gb = true, .allow_2mb = true, .allow_none = true };
    const r1 = try hp.reserveAlignedWithOps(reserve_8gb, .{}, .{ .tryReserveTier = MockOpsCtx.tryReserve, .ctx = &ctx1 });
    try std.testing.expectEqual(@as(usize, 1), ctx1.call_count);
    try std.testing.expectEqual(hp.HugePageTier.huge_1gb, r1.state.actual_tier);
    try std.testing.expectEqual(hp.PAGE_SIZE_1GB, r1.state.base_alignment);
    try std.testing.expect(!r1.state.downgraded);
    try std.testing.expectEqual(hp.DowngradeReason.none, r1.state.downgrade_reason);
    try std.testing.expectEqual(@as(u8, 0), r1.state.hugetlb_1gb_blocks);
    try std.testing.expectEqual(before_count, hp.tier_downgrade_count.load(.monotonic));

    var ctx2 = MockOpsCtx{ .allow_1gb = false, .allow_2mb = true, .allow_none = true };
    const r2 = try hp.reserveAlignedWithOps(reserve_8gb, .{}, .{ .tryReserveTier = MockOpsCtx.tryReserve, .ctx = &ctx2 });
    try std.testing.expectEqual(@as(usize, 2), ctx2.call_count);
    try std.testing.expectEqual(hp.HugePageTier.huge_1gb, ctx2.calls[0]);
    try std.testing.expectEqual(hp.HugePageTier.huge_2mb, ctx2.calls[1]);
    try std.testing.expectEqual(hp.HugePageTier.huge_2mb, r2.state.actual_tier);
    try std.testing.expectEqual(hp.PAGE_SIZE_2MB, r2.state.base_alignment);
    try std.testing.expect(r2.state.downgraded);
    try std.testing.expectEqual(hp.DowngradeReason.requested_tier_unavailable, r2.state.downgrade_reason);
    try std.testing.expectEqual(before_count + 1, hp.tier_downgrade_count.load(.monotonic));

    var ctx3 = MockOpsCtx{ .allow_1gb = false, .allow_2mb = false, .allow_none = true };
    const r3 = try hp.reserveAlignedWithOps(reserve_8gb, .{}, .{ .tryReserveTier = MockOpsCtx.tryReserve, .ctx = &ctx3 });
    try std.testing.expectEqual(@as(usize, 3), ctx3.call_count);
    try std.testing.expectEqual(hp.HugePageTier.none, r3.state.actual_tier);
    try std.testing.expectEqual(hp.defaultBaseAlignment(), r3.state.base_alignment);
    try std.testing.expect(r3.state.downgraded);
    try std.testing.expectEqual(hp.DowngradeReason.requested_tier_unavailable, r3.state.downgrade_reason);
    try std.testing.expectEqual(before_count + 2, hp.tier_downgrade_count.load(.monotonic));

    var ctx4 = MockOpsCtx{ .allow_1gb = false, .allow_2mb = false, .allow_none = false };
    try std.testing.expectError(
        error.SystemResources,
        hp.reserveAlignedWithOps(reserve_8gb, .{}, .{ .tryReserveTier = MockOpsCtx.tryReserve, .ctx = &ctx4 }),
    );
    try std.testing.expectEqual(@as(usize, 3), ctx4.call_count);

    var ctx5 = MockOpsCtx{ .allow_1gb = true, .allow_2mb = true, .allow_none = true };
    const r5 = try hp.reserveAlignedWithOps(
        reserve_8gb,
        .{ .requested_tier = .huge_2mb, .prefer_1gb_hugetlb = false },
        .{ .tryReserveTier = MockOpsCtx.tryReserve, .ctx = &ctx5 },
    );
    try std.testing.expectEqual(@as(usize, 1), ctx5.call_count);
    try std.testing.expectEqual(hp.HugePageTier.huge_2mb, ctx5.calls[0]);
    try std.testing.expect(!r5.state.downgraded);
}

test "prefer_1gb_hugetlb gates promotion and jumping grow tracks exact blocks" {
    const gib = hp.PAGE_SIZE_1GB;
    const half_gib = gib / 2;

    var auto_state = hp.HugePageState{ .prefer_1gb_hugetlb = false };
    try std.testing.expectEqual(@as(u8, 0), auto_state.promotable1GbBlockMask(0, 4 * gib));
    try std.testing.expectEqual(@as(u8, 0), auto_state.promotable1GbBlockMask(gib + half_gib, 3 * gib + half_gib));

    var opt_in = hp.HugePageState{ .prefer_1gb_hugetlb = true };
    const jump_mask = opt_in.promotable1GbBlockMask(gib + half_gib, 3 * gib + half_gib);
    try std.testing.expectEqual(@as(u8, 0b0000_0100), jump_mask);

    try opt_in.mark1GbBlock(2);
    try std.testing.expect(!opt_in.is1GbBlock(0));
    try std.testing.expect(!opt_in.is1GbBlock(1));
    try std.testing.expect(opt_in.is1GbBlock(2));
    try std.testing.expect(!opt_in.is1GbBlock(3));
    try std.testing.expectEqual(gib, opt_in.hugetlb1GbByteCount());

    var spans_buf: [hp.MAX_1GB_BLOCKS + 1]hp.ByteRange = undefined;
    const spans = opt_in.nonHugetlbSpans(3 * gib + half_gib, &spans_buf);
    try std.testing.expectEqual(@as(usize, 2), spans.len);
    try std.testing.expectEqual(hp.ByteRange{ .start = 0, .end = 2 * gib }, spans[0]);
    try std.testing.expectEqual(hp.ByteRange{ .start = 3 * gib, .end = 3 * gib + half_gib }, spans[1]);

    // Already marked block 2 must not be offered for promotion a second time.
    try std.testing.expectEqual(@as(u8, 0b0000_1011), opt_in.promotable1GbBlockMask(0, 4 * gib));
    try std.testing.expectEqual(@as(u8, 0b0000_1000), opt_in.promotable1GbBlockMask(2 * gib, 4 * gib));

    try opt_in.mark1GbBlock(0);
    try opt_in.mark1GbBlock(5);
    try std.testing.expectEqual(@as(u8, 0b0010_0101), opt_in.hugetlb_1gb_blocks);
    try std.testing.expectEqual(3 * gib, opt_in.hugetlb1GbByteCount());

    const multi_spans = opt_in.nonHugetlbSpans(6 * gib + half_gib, &spans_buf);
    try std.testing.expectEqual(@as(usize, 3), multi_spans.len);
    try std.testing.expectEqual(hp.ByteRange{ .start = gib, .end = 2 * gib }, multi_spans[0]);
    try std.testing.expectEqual(hp.ByteRange{ .start = 3 * gib, .end = 5 * gib }, multi_spans[1]);
    try std.testing.expectEqual(hp.ByteRange{ .start = 6 * gib, .end = 6 * gib + half_gib }, multi_spans[2]);

    try opt_in.clear1GbBlock(2);
    try std.testing.expectEqual(@as(u8, 0b0010_0001), opt_in.hugetlb_1gb_blocks);
    try std.testing.expectError(error.BlockIndexOutOfRange, opt_in.mark1GbBlock(hp.MAX_1GB_BLOCKS));
    try std.testing.expectError(error.BlockIndexOutOfRange, opt_in.clear1GbBlock(hp.MAX_1GB_BLOCKS));
    try std.testing.expect(!opt_in.is1GbBlock(hp.MAX_1GB_BLOCKS));
}

test "VirtualMemory.init aligns reservation and exposes observable hugepage state" {
    const allocator = std.testing.allocator;
    var vmem = try VirtualMemory.init(allocator);
    defer vmem.deinit();

    const state = vmem.hugepage_state;
    try std.testing.expectEqual(VirtualMemory.RESERVATION_SIZE, vmem.reserved_size);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(vmem.base_ptr) % state.base_alignment);
    try std.testing.expectEqual(hp.HugePageTier.huge_1gb, state.requested_tier);
    try std.testing.expectEqual(state.actual_tier.alignmentBytes(), state.base_alignment);
    try std.testing.expectEqual(@as(u8, 0), state.hugetlb_1gb_blocks);
    try std.testing.expect(!state.prefer_1gb_hugetlb);

    if (comptime builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64) {
        if (!state.downgraded) {
            try std.testing.expectEqual(hp.HugePageTier.huge_1gb, state.actual_tier);
            try std.testing.expectEqual(@as(usize, 0), @intFromPtr(vmem.base_ptr) % hp.PAGE_SIZE_1GB);
        }
    }

    try vmem.grow(64 * 1024);
    vmem.base_ptr[0] = 0xA5;
    vmem.base_ptr[64 * 1024 - 1] = 0x5A;
    try std.testing.expectEqual(@as(u8, 0xA5), vmem.base_ptr[0]);
    try std.testing.expectEqual(@as(u8, 0x5A), vmem.base_ptr[64 * 1024 - 1]);
    try vmem.reset_pages();
    try std.testing.expectEqual(@as(u8, 0), vmem.base_ptr[0]);
}

test "VirtualMemory.initWithPolicy preserves explicit tier and opt-in flag" {
    const allocator = std.testing.allocator;
    var vmem = try VirtualMemory.initWithPolicy(allocator, .{
        .requested_tier = .huge_2mb,
        .prefer_1gb_hugetlb = true,
    });
    defer vmem.deinit();

    const state = vmem.hugepage_state;
    try std.testing.expectEqual(hp.HugePageTier.huge_2mb, state.requested_tier);
    try std.testing.expect(state.prefer_1gb_hugetlb);
    try std.testing.expectEqual(@as(u8, 0), state.hugetlb_1gb_blocks);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(vmem.base_ptr) % state.base_alignment);
}

const PromoCall = struct {
    addr: usize,
    len: usize,
};

const MockPromoCtx = struct {
    fail_1gb_at: ?usize = null,
    allow_2mb_fallback: bool = false,
    calls_1gb: [8]PromoCall = undefined,
    count_1gb: usize = 0,
    calls_2mb: [8]PromoCall = undefined,
    count_2mb: usize = 0,
    remaps: [8]PromoCall = undefined,
    count_remap: usize = 0,

    fn map1Gb(raw: ?*anyopaque, addr: usize, len: usize) bool {
        const self: *MockPromoCtx = @ptrCast(@alignCast(raw.?));
        self.calls_1gb[self.count_1gb] = .{ .addr = addr, .len = len };
        self.count_1gb += 1;
        if (self.fail_1gb_at) |fa| {
            if (addr == fa) return false;
        }
        return true;
    }

    fn map2Mb(raw: ?*anyopaque, addr: usize, len: usize) bool {
        const self: *MockPromoCtx = @ptrCast(@alignCast(raw.?));
        self.calls_2mb[self.count_2mb] = .{ .addr = addr, .len = len };
        self.count_2mb += 1;
        return self.allow_2mb_fallback;
    }

    fn remapNone(raw: ?*anyopaque, addr: usize, len: usize) void {
        const self: *MockPromoCtx = @ptrCast(@alignCast(raw.?));
        self.remaps[self.count_remap] = .{ .addr = addr, .len = len };
        self.count_remap += 1;
    }

    fn ops(self: *MockPromoCtx) hp.PromotionOps {
        return .{
            .mapHugetlb1Gb = map1Gb,
            .mapHugetlb2Mb = map2Mb,
            .remapProtNone = remapNone,
            .ctx = self,
        };
    }
};

const SpanCall = struct {
    offset: usize,
    len: usize,
};

const MockSpanCtx = struct {
    zeros: [8]SpanCall = undefined,
    zero_count: usize = 0,
    dontneeds: [8]SpanCall = undefined,
    dontneed_count: usize = 0,

    fn zeroBlock(raw: ?*anyopaque, offset: usize, len: usize) void {
        const self: *MockSpanCtx = @ptrCast(@alignCast(raw.?));
        self.zeros[self.zero_count] = .{ .offset = offset, .len = len };
        self.zero_count += 1;
    }

    fn dontNeed(raw: ?*anyopaque, offset: usize, len: usize) void {
        const self: *MockSpanCtx = @ptrCast(@alignCast(raw.?));
        self.dontneeds[self.dontneed_count] = .{ .offset = offset, .len = len };
        self.dontneed_count += 1;
    }
};

test "promotion marks exact block, preserves prior content, and skips hugetlb in reset" {
    const gib = hp.PAGE_SIZE_1GB;
    const base_addr: usize = 0x4000_0000_0000;
    var state = hp.HugePageState{ .prefer_1gb_hugetlb = true, .actual_tier = .huge_1gb, .base_alignment = gib };
    var pctx = MockPromoCtx{};

    const res = try hp.promote1GbBlocksWithOps(&state, base_addr, gib / 2, 2 * gib + gib / 4, pctx.ops());
    try std.testing.expectEqual(@as(u8, 0b0000_0010), res.promoted_1gb_mask);
    try std.testing.expectEqual(@as(u8, 0), res.promoted_2mb_mask);
    try std.testing.expectEqual(@as(u8, 0b0000_0010), state.hugetlb_1gb_blocks);
    try std.testing.expectEqual(@as(usize, 1), pctx.count_1gb);
    try std.testing.expectEqual(PromoCall{ .addr = base_addr + gib, .len = gib }, pctx.calls_1gb[0]);
    try std.testing.expectEqual(@as(usize, 0), pctx.count_remap);

    var sctx = MockSpanCtx{};
    hp.resetPagesWithOps(state, 2 * gib + gib / 4, .{
        .zeroHugetlbBlock = MockSpanCtx.zeroBlock,
        .madviseDontNeed = MockSpanCtx.dontNeed,
        .ctx = &sctx,
    });
    try std.testing.expectEqual(@as(usize, 1), sctx.zero_count);
    try std.testing.expectEqual(SpanCall{ .offset = gib, .len = gib }, sctx.zeros[0]);
    try std.testing.expectEqual(@as(usize, 2), sctx.dontneed_count);
    try std.testing.expectEqual(SpanCall{ .offset = 0, .len = gib }, sctx.dontneeds[0]);
    try std.testing.expectEqual(SpanCall{ .offset = 2 * gib, .len = gib / 4 }, sctx.dontneeds[1]);

    // Existing data across VirtualMemory grow remains intact when promotion is off.
    const allocator = std.testing.allocator;
    var vmem = try VirtualMemory.init(allocator);
    defer vmem.deinit();
    try vmem.grow(64 * 1024);
    @memset(vmem.base_ptr[0..4096], 0x3C);
    try vmem.grow(4 * 1024 * 1024);
    try std.testing.expectEqual(@as(u8, 0x3C), vmem.base_ptr[0]);
    try std.testing.expectEqual(@as(u8, 0x3C), vmem.base_ptr[4095]);
    try std.testing.expectEqual(@as(u8, 0), vmem.hugepage_state.anyHugetlbBlocks());
}

test "jumping grow promotes only crossed blocks and respects opt-in and 2mb fallback" {
    const gib = hp.PAGE_SIZE_1GB;
    const base_addr: usize = 0x5000_0000_0000;

    // Flag off: zero promotion calls even on a multi-gigabyte jump.
    var disabled = hp.HugePageState{ .prefer_1gb_hugetlb = false };
    var dctx = MockPromoCtx{};
    const d_res = try hp.promote1GbBlocksWithOps(&disabled, base_addr, gib + gib / 2, 3 * gib + gib / 2, dctx.ops());
    try std.testing.expectEqual(@as(u8, 0), d_res.promoted_1gb_mask);
    try std.testing.expectEqual(@as(usize, 0), dctx.count_1gb);
    try std.testing.expectEqual(@as(u8, 0), disabled.hugetlb_1gb_blocks);

    // Jumping grow 1.5 GiB -> 3.5 GiB promotes block 2 only, never blocks 0 or 1.
    var state = hp.HugePageState{ .prefer_1gb_hugetlb = true };
    var pctx = MockPromoCtx{};
    const r_first = try hp.promote1GbBlocksWithOps(&state, base_addr, gib + gib / 2, 3 * gib + gib / 2, pctx.ops());
    try std.testing.expectEqual(@as(u8, 0b0000_0100), r_first.promoted_1gb_mask);
    try std.testing.expectEqual(@as(u8, 0b0000_0100), state.hugetlb_1gb_blocks);
    try std.testing.expectEqual(@as(usize, 1), pctx.count_1gb);
    try std.testing.expectEqual(PromoCall{ .addr = base_addr + 2 * gib, .len = gib }, pctx.calls_1gb[0]);

    // Second jump 3.5 GiB -> 6.25 GiB promotes blocks 4 and 5 only.
    const r_second = try hp.promote1GbBlocksWithOps(&state, base_addr, 3 * gib + gib / 2, 6 * gib + gib / 4, pctx.ops());
    try std.testing.expectEqual(@as(u8, 0b0011_0000), r_second.promoted_1gb_mask);
    try std.testing.expectEqual(@as(u8, 0b0011_0100), state.hugetlb_1gb_blocks);
    try std.testing.expectEqual(@as(usize, 3), pctx.count_1gb);
    try std.testing.expectEqual(PromoCall{ .addr = base_addr + 4 * gib, .len = gib }, pctx.calls_1gb[1]);
    try std.testing.expectEqual(PromoCall{ .addr = base_addr + 5 * gib, .len = gib }, pctx.calls_1gb[2]);

    // Discard skips hugetlb blocks 2, 4, and 5 strictly.
    var sctx = MockSpanCtx{};
    hp.discardPagesWithOps(state, 6 * gib + gib / 4, MockSpanCtx.dontNeed, &sctx);
    try std.testing.expectEqual(@as(usize, 3), sctx.dontneed_count);
    try std.testing.expectEqual(SpanCall{ .offset = 0, .len = 2 * gib }, sctx.dontneeds[0]);
    try std.testing.expectEqual(SpanCall{ .offset = 3 * gib, .len = gib }, sctx.dontneeds[1]);
    try std.testing.expectEqual(SpanCall{ .offset = 6 * gib, .len = gib / 4 }, sctx.dontneeds[2]);

    // Explicit 2 MiB hugetlb fallback when 1 GiB pool fails and opt-in is enabled.
    var fb_state = hp.HugePageState{ .prefer_1gb_hugetlb = true, .prefer_2mb_hugetlb = true, .actual_tier = .huge_1gb };
    var fb_ctx = MockPromoCtx{ .fail_1gb_at = base_addr + 2 * gib, .allow_2mb_fallback = true };
    const fb_res = try hp.promote1GbBlocksWithOps(&fb_state, base_addr, gib + gib / 2, 3 * gib + gib / 2, fb_ctx.ops());
    try std.testing.expectEqual(@as(u8, 0), fb_res.promoted_1gb_mask);
    try std.testing.expectEqual(@as(u8, 0b0000_0100), fb_res.promoted_2mb_mask);
    try std.testing.expectEqual(@as(u8, 0), fb_state.hugetlb_1gb_blocks);
    try std.testing.expectEqual(@as(u8, 0b0000_0100), fb_state.hugetlb_2mb_blocks);
    try std.testing.expect(fb_state.downgraded);
    try std.testing.expectEqual(hp.DowngradeReason.hugetlb_pool_unavailable, fb_state.downgrade_reason);
    try std.testing.expectEqual(hp.HugePageTier.huge_2mb, fb_state.actual_tier);

    var fb_spans = MockSpanCtx{};
    hp.discardPagesWithOps(fb_state, 3 * gib + gib / 2, MockSpanCtx.dontNeed, &fb_spans);
    try std.testing.expectEqual(@as(usize, 2), fb_spans.dontneed_count);
    try std.testing.expectEqual(SpanCall{ .offset = 0, .len = 2 * gib }, fb_spans.dontneeds[0]);
    try std.testing.expectEqual(SpanCall{ .offset = 3 * gib, .len = gib / 2 }, fb_spans.dontneeds[1]);
}

test "promotion failure remaps PROT_NONE, rolls back batch, and clears bitmask" {
    const gib = hp.PAGE_SIZE_1GB;
    const base_addr: usize = 0x6000_0000_0000;
    const before_downgrades = hp.tier_downgrade_count.load(.monotonic);

    var state = hp.HugePageState{ .prefer_1gb_hugetlb = true, .actual_tier = .huge_1gb };
    var single_fail = MockPromoCtx{ .fail_1gb_at = base_addr + 2 * gib };
    try std.testing.expectError(
        error.HugetlbPromotionFailed,
        hp.promote1GbBlocksWithOps(&state, base_addr, gib + gib / 2, 3 * gib + gib / 2, single_fail.ops()),
    );
    try std.testing.expectEqual(@as(usize, 1), single_fail.count_remap);
    try std.testing.expectEqual(PromoCall{ .addr = base_addr + 2 * gib, .len = gib }, single_fail.remaps[0]);
    try std.testing.expectEqual(@as(u8, 0), state.hugetlb_1gb_blocks);
    try std.testing.expect(state.downgraded);
    try std.testing.expectEqual(hp.DowngradeReason.hugetlb_pool_unavailable, state.downgrade_reason);
    try std.testing.expectEqual(before_downgrades + 1, hp.tier_downgrade_count.load(.monotonic));

    // Mid-batch failure: block 4 promoted, block 5 fails -> both remapped PROT_NONE.
    var batch_state = hp.HugePageState{ .prefer_1gb_hugetlb = true, .actual_tier = .huge_1gb };
    var batch_fail = MockPromoCtx{ .fail_1gb_at = base_addr + 5 * gib };
    try std.testing.expectError(
        error.HugetlbPromotionFailed,
        hp.promote1GbBlocksWithOps(&batch_state, base_addr, 3 * gib + gib / 2, 6 * gib + gib / 4, batch_fail.ops()),
    );
    try std.testing.expectEqual(@as(usize, 2), batch_fail.count_remap);
    try std.testing.expectEqual(PromoCall{ .addr = base_addr + 5 * gib, .len = gib }, batch_fail.remaps[0]);
    try std.testing.expectEqual(PromoCall{ .addr = base_addr + 4 * gib, .len = gib }, batch_fail.remaps[1]);
    try std.testing.expectEqual(@as(u8, 0), batch_state.anyHugetlbBlocks());

    // Live Linux grow failure leaves reservation intact and usable without hugetlb.
    if (comptime builtin.os.tag == .linux) {
        const allocator = std.testing.allocator;
        var vmem = try VirtualMemory.initWithPolicy(allocator, .{ .prefer_1gb_hugetlb = true });
        defer vmem.deinit();
        if (vmem.hugepage_state.base_alignment >= gib) {
            const grow_res = vmem.grow(gib);
            if (grow_res) |_| {
                try std.testing.expectEqual(@as(u8, 0b0000_0001), vmem.hugepage_state.hugetlb_1gb_blocks);
                vmem.base_ptr[0] = 0x77;
                try std.testing.expectEqual(@as(u8, 0x77), vmem.base_ptr[0]);
                try vmem.reset_pages();
                try std.testing.expectEqual(@as(u8, 0), vmem.base_ptr[0]);
            } else |err| {
                try std.testing.expectEqual(error.HugetlbPromotionFailed, err);
                try std.testing.expectEqual(@as(usize, 0), vmem.committed_size);
                try std.testing.expectEqual(@as(u8, 0), vmem.hugepage_state.anyHugetlbBlocks());
                try std.testing.expect(vmem.hugepage_state.downgraded);
                try std.testing.expectEqual(hp.DowngradeReason.hugetlb_pool_unavailable, vmem.hugepage_state.downgrade_reason);
                vmem.hugepage_state.prefer_1gb_hugetlb = false;
                try vmem.grow(64 * 1024);
                vmem.base_ptr[0] = 0x99;
                try std.testing.expectEqual(@as(u8, 0x99), vmem.base_ptr[0]);
            }
        }
    }
}

const MockContigCtx = struct {
    allow_1gb: bool = false,
    allow_2mb: bool = false,
    free_count: usize = 0,
    alloc_count: usize = 0,
    const synthetic_base: [*]u8 = @ptrFromInt(hp.PAGE_SIZE_1GB);

    fn allocFn(raw: ?*anyopaque, _: std.mem.Allocator, alloc_size: usize, policy: hp.HugePagePolicy) ?hp.ContiguousAttempt {
        const self: *MockContigCtx = @ptrCast(@alignCast(raw.?));
        self.alloc_count += 1;
        if (policy.prefer_1gb_hugetlb and policy.requested_tier == .huge_1gb and self.allow_1gb) {
            return .{
                .ptr = synthetic_base,
                .len = 2 * hp.PAGE_SIZE_1GB,
                .tier = .huge_1gb,
                .hugetlb_1gb = true,
                .backing = .injected,
            };
        }
        if (policy.prefer_2mb_hugetlb and policy.requested_tier != .none and self.allow_2mb) {
            return .{
                .ptr = synthetic_base,
                .len = alloc_size,
                .tier = .huge_2mb,
                .hugetlb_2mb = true,
                .backing = .injected,
            };
        }
        return .{
            .ptr = synthetic_base,
            .len = alloc_size,
            .tier = .none,
            .backing = .injected,
        };
    }

    fn freeFn(raw: ?*anyopaque, _: std.mem.Allocator, _: *hp.ContiguousAllocation) void {
        const self: *MockContigCtx = @ptrCast(@alignCast(raw.?));
        self.free_count += 1;
    }

    fn ops(self: *MockContigCtx) hp.ContiguousOps {
        return .{ .alloc = allocFn, .free = freeFn, .ctx = self };
    }
};

test "HugePageAllocator delegates to allocContiguous and clears bitmask on release" {
    const allocator = std.testing.allocator;
    const hpa = zygos.v3_omnipresent.HugePageAllocator;

    const before_allocs = hp.contiguous_alloc_count.load(.monotonic);
    var alloc = try hpa.allocHugePages(allocator, 1024 * 1024);
    try std.testing.expectEqual(before_allocs + 1, hp.contiguous_alloc_count.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(alloc.data.ptr) % hp.PAGE_SIZE_2MB);
    try std.testing.expectEqual(hp.PAGE_SIZE_2MB, alloc.data.len);
    try std.testing.expectEqual(@as(u8, 0), alloc.data[0]);
    alloc.data[0] = 0xC3;
    alloc.data[alloc.data.len - 1] = 0x3C;
    try std.testing.expectEqual(@as(u8, 0xC3), alloc.data[0]);
    try std.testing.expectEqual(@as(u8, 0x3C), alloc.data[alloc.data.len - 1]);
    try std.testing.expectEqual(hp.HugePageTier.huge_2mb, alloc.state().requested_tier);
    try std.testing.expectEqual(@as(u8, 0), alloc.state().anyHugetlbBlocks());
    alloc.release(allocator);
    try std.testing.expectEqual(@as(usize, 0), alloc.data.len);
    try std.testing.expectEqual(@as(u8, 0), alloc.state().anyHugetlbBlocks());

    var opt2mb = try hpa.allocHugePagesWithPolicy(allocator, hp.PAGE_SIZE_2MB, .{
        .requested_tier = .huge_2mb,
        .prefer_2mb_hugetlb = true,
    });
    defer opt2mb.release(allocator);
    try std.testing.expectEqual(before_allocs + 2, hp.contiguous_alloc_count.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(opt2mb.data.ptr) % hp.PAGE_SIZE_2MB);
    if (!opt2mb.state().downgraded) {
        try std.testing.expect(opt2mb.state().hugetlb_2mb_blocks != 0);
    } else {
        try std.testing.expectEqual(hp.DowngradeReason.hugetlb_pool_unavailable, opt2mb.state().downgrade_reason);
        try std.testing.expectEqual(@as(u8, 0), opt2mb.state().anyHugetlbBlocks());
    }
    opt2mb.release(allocator);
    try std.testing.expectEqual(@as(u8, 0), opt2mb.state().anyHugetlbBlocks());
}

test "allocHugePagesWithOps tracks 1gb and 2mb tiers and keeps bitmask coherent on release" {
    const allocator = std.testing.allocator;
    const hpa = zygos.v3_omnipresent.HugePageAllocator;
    const before_downgrades = hp.tier_downgrade_count.load(.monotonic);

    var ctx1 = MockContigCtx{ .allow_1gb = true };
    var a1 = try hpa.allocHugePagesWithOps(allocator, hp.PAGE_SIZE_1GB, .{
        .requested_tier = .huge_1gb,
        .prefer_1gb_hugetlb = true,
    }, ctx1.ops());
    try std.testing.expectEqual(hp.HugePageTier.huge_1gb, a1.state().actual_tier);
    try std.testing.expectEqual(@as(u8, 0b0000_0011), a1.state().hugetlb_1gb_blocks);
    try std.testing.expectEqual(@as(u8, 0), a1.state().hugetlb_2mb_blocks);
    try std.testing.expect(!a1.state().downgraded);
    a1.release(allocator);
    try std.testing.expectEqual(@as(usize, 1), ctx1.free_count);
    try std.testing.expectEqual(@as(u8, 0), a1.state().hugetlb_1gb_blocks);
    try std.testing.expectEqual(@as(u8, 0), a1.state().anyHugetlbBlocks());

    var ctx2 = MockContigCtx{ .allow_1gb = false, .allow_2mb = true };
    var a2 = try hpa.allocHugePagesWithOps(allocator, hp.PAGE_SIZE_2MB, .{
        .requested_tier = .huge_1gb,
        .prefer_1gb_hugetlb = true,
        .prefer_2mb_hugetlb = true,
    }, ctx2.ops());
    try std.testing.expectEqual(hp.HugePageTier.huge_2mb, a2.state().actual_tier);
    try std.testing.expectEqual(@as(u8, 0), a2.state().hugetlb_1gb_blocks);
    try std.testing.expectEqual(@as(u8, 0b0000_0001), a2.state().hugetlb_2mb_blocks);
    try std.testing.expect(a2.state().downgraded);
    try std.testing.expectEqual(hp.DowngradeReason.hugetlb_pool_unavailable, a2.state().downgrade_reason);
    try std.testing.expectEqual(before_downgrades + 1, hp.tier_downgrade_count.load(.monotonic));
    a2.release(allocator);
    try std.testing.expectEqual(@as(usize, 1), ctx2.free_count);
    try std.testing.expectEqual(@as(u8, 0), a2.state().hugetlb_2mb_blocks);
    try std.testing.expectEqual(@as(u8, 0), a2.state().anyHugetlbBlocks());

    var ctx3 = MockContigCtx{ .allow_1gb = false, .allow_2mb = false };
    var a3 = try hpa.allocHugePagesWithOps(allocator, hp.PAGE_SIZE_2MB, .{
        .requested_tier = .huge_1gb,
        .prefer_1gb_hugetlb = true,
        .prefer_2mb_hugetlb = true,
    }, ctx3.ops());
    try std.testing.expectEqual(@as(u8, 0), a3.state().anyHugetlbBlocks());
    try std.testing.expect(a3.state().downgraded);
    try std.testing.expectEqual(hp.DowngradeReason.hugetlb_pool_unavailable, a3.state().downgrade_reason);
    try std.testing.expectEqual(before_downgrades + 2, hp.tier_downgrade_count.load(.monotonic));
    a3.release(allocator);
    try std.testing.expectEqual(@as(usize, 1), ctx3.free_count);
}

test "spanResetStrategy selects zeroing anonymous remap on macOS and non-Linux POSIX" {
    try std.testing.expectEqual(hp.SpanResetStrategy.madvise_dontneed, hp.spanResetStrategy(.linux));
    try std.testing.expectEqual(hp.SpanResetStrategy.noop, hp.spanResetStrategy(.windows));
    try std.testing.expectEqual(hp.SpanResetStrategy.remap_anonymous_zero, hp.spanResetStrategy(.macos));
    try std.testing.expectEqual(hp.SpanResetStrategy.remap_anonymous_zero, hp.spanResetStrategy(.freebsd));
    try std.testing.expectEqual(hp.SpanResetStrategy.remap_anonymous_zero, hp.spanResetStrategy(.openbsd));
}

test "remapAnonymousZero clears written 0xA5 bytes back to zero" {
    if (comptime builtin.os.tag == .windows) {
        var buf: [64 * 1024]u8 = undefined;
        @memset(&buf, 0xA5);
        buf[buf.len - 1] = 0x5A;
        hp.remapAnonymousZero(&buf, 0, buf.len);
        try std.testing.expectEqual(@as(u8, 0), buf[0]);
        try std.testing.expectEqual(@as(u8, 0), buf[buf.len - 1]);
        return;
    }

    const len: usize = 64 * 1024;
    const mapped = try std.posix.mmap(
        null,
        len * 2,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(mapped);

    mapped[0] = 0xA5;
    mapped[len - 1] = 0x5A;
    mapped[len] = 0xC3;
    hp.remapAnonymousZero(mapped.ptr, 0, len);
    try std.testing.expectEqual(@as(u8, 0), mapped[0]);
    try std.testing.expectEqual(@as(u8, 0), mapped[len - 1]);
    try std.testing.expectEqual(@as(u8, 0xC3), mapped[len]);
}
