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
