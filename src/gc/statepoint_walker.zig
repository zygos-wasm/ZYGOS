const std = @import("std");
const types = @import("../types.zig");
const card_table = @import("card_table.zig");
const gc_statepoints = @import("../jit/gc_statepoints.zig");
const stackmap_rle = @import("../jit/stackmap_rle.zig");

const Value = types.Value;

/// Captured machine frame and register state at a JIT GC safepoint.
pub const JitFrameState = struct {
    code_offset: usize = 0,
    statepoint_id: ?u64 = null,
    registers: [32]u64 = @splat(0),
    /// Frame pointer (e.g., x86_64 RBP or ARM64 FP). Falls back to registers[5] when 0.
    frame_pointer: usize = 0,
    /// Optional stack bounds [stack_low, stack_high) for validated stack slot reads.
    stack_low: usize = 0,
    stack_high: usize = 0,
    /// True for downward-growing `[rbp - offset]` slots; false for `[rbp + offset]`.
    negative_frame_offsets: bool = true,
    statepoints: ?*const gc_statepoints.GcStatepointTable = null,
    rle_table: ?*const stackmap_rle.CompressedStatepointTable = null,

    /// Populates a JitFrameState from an x86_64 CpuContext-compatible struct.
    pub fn fromCpuContext(
        code_offset: usize,
        cpu_ctx: anytype,
        stack_low: usize,
        stack_high: usize,
    ) JitFrameState {
        var frame = JitFrameState{
            .code_offset = code_offset,
            .stack_low = stack_low,
            .stack_high = stack_high,
        };
        const T = @TypeOf(cpu_ctx);
        const info = @typeInfo(T);
        const Ctx = if (info == .pointer) info.pointer.child else T;
        const val = if (info == .pointer) cpu_ctx.* else cpu_ctx;

        if (@hasField(Ctx, "rax")) frame.registers[0] = val.rax;
        if (@hasField(Ctx, "rcx")) frame.registers[1] = val.rcx;
        if (@hasField(Ctx, "rdx")) frame.registers[2] = val.rdx;
        if (@hasField(Ctx, "rbx")) frame.registers[3] = val.rbx;
        if (@hasField(Ctx, "rsp")) frame.registers[4] = val.rsp;
        if (@hasField(Ctx, "rbp")) {
            frame.registers[5] = val.rbp;
            frame.frame_pointer = std.math.cast(usize, val.rbp) orelse 0;
        }
        if (@hasField(Ctx, "rsi")) frame.registers[6] = val.rsi;
        if (@hasField(Ctx, "rdi")) frame.registers[7] = val.rdi;
        if (@hasField(Ctx, "r8")) frame.registers[8] = val.r8;
        if (@hasField(Ctx, "r9")) frame.registers[9] = val.r9;
        if (@hasField(Ctx, "r10")) frame.registers[10] = val.r10;
        if (@hasField(Ctx, "r11")) frame.registers[11] = val.r11;
        if (@hasField(Ctx, "r12")) frame.registers[12] = val.r12;
        if (@hasField(Ctx, "r13")) frame.registers[13] = val.r13;
        if (@hasField(Ctx, "r14")) frame.registers[14] = val.r14;
        if (@hasField(Ctx, "r15")) frame.registers[15] = val.r15;
        return frame;
    }

    pub fn readRegister(self: *const JitFrameState, reg_idx: u32) ?u64 {
        if (reg_idx >= self.registers.len) return null;
        return self.registers[reg_idx];
    }

    pub fn readStackSlot(self: *const JitFrameState, offset: u32) ?u64 {
        const bp: usize = if (self.frame_pointer != 0)
            self.frame_pointer
        else
            std.math.cast(usize, self.registers[5]) orelse return null;
        if (bp == 0) return null;

        const slot_addr: usize = if (self.negative_frame_offsets) blk: {
            if (bp < offset) return null;
            break :blk bp - offset;
        } else blk: {
            break :blk std.math.add(usize, bp, offset) catch return null;
        };

        if (slot_addr < 0x10000) return null;
        if (self.stack_high > self.stack_low) {
            if (slot_addr < self.stack_low) return null;
            if (self.stack_high - self.stack_low < @sizeOf(u64)) return null;
            if (slot_addr > self.stack_high - @sizeOf(u64)) return null;
        }

        const ptr: *align(1) const u64 = @ptrFromInt(slot_addr);
        return ptr.*;
    }
};

/// Reads live GC roots from saved registers and stack slots matching `locations`.
pub fn extractRootsFromLocations(
    allocator: std.mem.Allocator,
    locations: []const gc_statepoints.GcRootLocation,
    frame_state: *const JitFrameState,
) !std.ArrayList(Value) {
    var roots: std.ArrayList(Value) = .empty;
    errdefer roots.deinit(allocator);

    for (locations) |loc| {
        const raw_opt: ?u64 = switch (loc.kind) {
            .register => frame_state.readRegister(loc.index),
            .stack_slot => frame_state.readStackSlot(loc.index),
        };
        const raw_val = raw_opt orelse continue;
        if (raw_val == 0) continue;
        const addr = std.math.cast(usize, raw_val) orelse continue;
        try roots.append(allocator, .{ .anyref = @ptrFromInt(addr) });
    }
    return roots;
}

/// Extracts live GC roots for a frame from a GcStatepointTable.
pub fn collectLiveJitRoots(
    allocator: std.mem.Allocator,
    table: *const gc_statepoints.GcStatepointTable,
    frame_state: *const JitFrameState,
) !std.ArrayList(Value) {
    const sp = if (frame_state.statepoint_id) |id|
        table.findStatepointById(id)
    else
        table.findStatepoint(frame_state.code_offset);

    if (sp == null) return .empty;
    return extractRootsFromLocations(allocator, sp.?.gc_roots.items, frame_state);
}

/// Extracts live GC roots for a frame directly from an RLE-compressed statepoint table.
pub fn collectLiveJitRootsFromRle(
    allocator: std.mem.Allocator,
    rle_table: *const stackmap_rle.CompressedStatepointTable,
    frame_state: *const JitFrameState,
) !std.ArrayList(Value) {
    const hdr = if (frame_state.statepoint_id) |id|
        rle_table.findById(id)
    else
        rle_table.findByCodeOffset(frame_state.code_offset);

    if (hdr == null) return .empty;
    const compressor = stackmap_rle.StackMapRleCompressor.init(allocator);
    var locs = try compressor.collectActiveRootsFromRle(rle_table.entriesFor(hdr.?));
    defer locs.deinit(allocator);
    return extractRootsFromLocations(allocator, locs.items, frame_state);
}

/// Resolves live JIT roots using either statepoints or RLE metadata from frame_state or heap fallbacks.
pub fn collectFrameRoots(
    allocator: std.mem.Allocator,
    frame_state: *const JitFrameState,
    fallback_table: ?*const gc_statepoints.GcStatepointTable,
    fallback_rle: ?*const stackmap_rle.CompressedStatepointTable,
) !std.ArrayList(Value) {
    if (frame_state.rle_table orelse fallback_rle) |rle| {
        return collectLiveJitRootsFromRle(allocator, rle, frame_state);
    }
    if (frame_state.statepoints orelse fallback_table) |table| {
        return collectLiveJitRoots(allocator, table, frame_state);
    }
    return .empty;
}

/// Resolves the live JIT roots of a whole published frame chain
/// (GC Phase 3.1): every slot names one suspended frame by its
/// statepoint site and frame pointer, and each frame contributes the
/// roots of its site. A slot whose site is unknown to the table
/// contributes nothing, exactly as a single frame with an unknown
/// site does.
pub fn collectFrameChainRoots(
    allocator: std.mem.Allocator,
    chain: []const gc_statepoints.GcFrameSlot,
    fallback_table: ?*const gc_statepoints.GcStatepointTable,
    fallback_rle: ?*const stackmap_rle.CompressedStatepointTable,
) !std.ArrayList(Value) {
    var roots: std.ArrayList(Value) = .empty;
    errdefer roots.deinit(allocator);
    for (chain) |slot| {
        if (slot.statepoint_id == 0 or slot.frame_ptr == 0) continue;
        const fp = std.math.cast(usize, slot.frame_ptr) orelse continue;
        const frame_state = JitFrameState{
            .frame_pointer = fp,
            .statepoint_id = slot.statepoint_id,
        };
        var frame_roots = try collectFrameRoots(allocator, &frame_state, fallback_table, fallback_rle);
        defer frame_roots.deinit(allocator);
        try roots.appendSlice(allocator, frame_roots.items);
    }
    return roots;
}

/// Walks a published frame chain and merges the roots of the heap's
/// active JIT frame on top. Chain slots carry only a statepoint id and
/// a frame pointer, so a suspended caller's stack-slot roots resolve
/// exactly; the innermost frame, however, may hold roots in registers
/// (optimized tiers, GC Phase 3.2), and those exist only on the active
/// frame state built from the register capture at the allocation
/// helper. The innermost chain slot duplicates that frame with its
/// registers zeroed, so without this merge its register roots would be
/// dropped. Duplicate roots are harmless for marking.
pub fn collectFrameChainRootsWithActive(
    allocator: std.mem.Allocator,
    chain: []const gc_statepoints.GcFrameSlot,
    active_frame: ?JitFrameState,
    fallback_table: ?*const gc_statepoints.GcStatepointTable,
    fallback_rle: ?*const stackmap_rle.CompressedStatepointTable,
) !std.ArrayList(Value) {
    var roots = try collectFrameChainRoots(allocator, chain, fallback_table, fallback_rle);
    errdefer roots.deinit(allocator);
    if (active_frame) |*frame| {
        var active_roots = try collectFrameRoots(allocator, frame, fallback_table, fallback_rle);
        defer active_roots.deinit(allocator);
        try roots.appendSlice(allocator, active_roots.items);
    }
    return roots;
}

/// Reclaims TLAB blocks no longer referenced by any live segment item or field/element slice.
pub fn reclaimDeadTlabBlocks(
    allocator: std.mem.Allocator,
    tlab_blocks: anytype,
    segments: anytype,
) void {
    var idx: usize = 0;
    while (idx < tlab_blocks.items.len) {
        const blk = tlab_blocks.items[idx];
        const start = @intFromPtr(blk.memory.ptr);
        const end = start + blk.memory.len;
        var in_use = false;

        outer: for (segments) |maybe_segment| {
            if (maybe_segment) |segment| {
                for (segment) |maybe_item| {
                    if (maybe_item) |item| {
                        const item_addr = @intFromPtr(item);
                        if (item_addr >= start and item_addr < end) {
                            in_use = true;
                            break :outer;
                        }
                        switch (item.object) {
                            .@"struct" => |s| if (s.fields.len > 0) {
                                const fa = @intFromPtr(s.fields.ptr);
                                if (fa >= start and fa < end) {
                                    in_use = true;
                                    break :outer;
                                }
                            },
                            .array => |a| if (a.elements.len > 0) {
                                const ea = @intFromPtr(a.elements.ptr);
                                if (ea >= start and ea < end) {
                                    in_use = true;
                                    break :outer;
                                }
                            },
                        }
                    }
                }
            }
        }

        if (!in_use) {
            allocator.free(blk.memory);
            allocator.destroy(blk);
            _ = tlab_blocks.swapRemove(idx);
        } else {
            idx += 1;
        }
    }
}

/// Initializes or expands a CardTable covering active TLAB blocks upon young-gen promotion.
pub fn ensureCardTableForPromoted(
    allocator: std.mem.Allocator,
    ct_slot: *?card_table.CardTable,
    tlab_blocks: anytype,
) void {
    if (tlab_blocks.items.len == 0) return;
    var min_addr: usize = std.math.maxInt(usize);
    var max_addr: usize = 0;
    for (tlab_blocks.items) |blk| {
        const start = @intFromPtr(blk.memory.ptr);
        const end = start + blk.memory.len;
        if (start < min_addr) min_addr = start;
        if (end > max_addr) max_addr = end;
    }
    const aligned_min = min_addr & ~(@as(usize, card_table.CardTable.CARD_SIZE - 1));
    if (ct_slot.*) |*existing| {
        if (aligned_min >= existing.heap_base and max_addr <= existing.heap_base + existing.heap_size) {
            return;
        }
        if (max_addr > aligned_min and (max_addr - aligned_min) <= 16 * 1024 * 1024) {
            existing.deinit();
            ct_slot.* = card_table.CardTable.init(allocator, aligned_min, max_addr - aligned_min) catch null;
        }
        return;
    }
    if (max_addr > aligned_min and (max_addr - aligned_min) <= 16 * 1024 * 1024) {
        ct_slot.* = card_table.CardTable.init(allocator, aligned_min, max_addr - aligned_min) catch null;
    } else {
        const first_start = @intFromPtr(tlab_blocks.items[0].memory.ptr) & ~(@as(usize, card_table.CardTable.CARD_SIZE - 1));
        ct_slot.* = card_table.CardTable.init(allocator, first_start, tlab_blocks.items[0].memory.len) catch null;
    }
}

const RelocEntry = struct {
    seg_idx: usize,
    ent_idx: usize,
    old_pad: u8,
};

fn finalizeRelocatedTlabItem(heap: anytype, entry: RelocEntry, new_raw_payload: [*]u8) void {
    const seg = heap.segments[entry.seg_idx] orelse return;
    const old_item_ptr = seg[entry.ent_idx] orelse return;
    const ItemType = @TypeOf(old_item_ptr.*);
    const item_align = @max(@alignOf(ItemType), @alignOf(Value));
    const header_stride = std.mem.alignForward(usize, @sizeOf(ItemType), @alignOf(Value));

    const snap_item: ItemType = @as(*align(1) const ItemType, @ptrCast(new_raw_payload + entry.old_pad)).*;
    const elem_count: usize = switch (snap_item.object) {
        .@"struct" => |s| s.fields.len,
        .array => |a| a.elements.len,
    };
    const total_bytes = header_stride + elem_count * @sizeOf(Value);
    const new_raw_addr = @intFromPtr(new_raw_payload);
    const new_aligned_addr = std.mem.alignForward(usize, new_raw_addr, item_align);
    const new_pad: u8 = @intCast(new_aligned_addr - new_raw_addr);

    const dst_bytes = @as([*]u8, @ptrFromInt(new_aligned_addr))[0..total_bytes];
    const src_bytes = (new_raw_payload + entry.old_pad)[0..total_bytes];
    if (new_pad < entry.old_pad) {
        std.mem.copyForwards(u8, dst_bytes, src_bytes);
    } else if (new_pad > entry.old_pad) {
        std.mem.copyBackwards(u8, dst_bytes, src_bytes);
    }

    const new_item: *ItemType = @ptrFromInt(new_aligned_addr);
    new_item.tlab_pad = new_pad;
    new_item.generation = 1;
    new_item.color = .white;
    if (elem_count > 0) {
        const data_ptr: [*]Value = @ptrFromInt(new_aligned_addr + header_stride);
        switch (new_item.object) {
            .@"struct" => |*s| s.fields = data_ptr[0..elem_count],
            .array => |*a| a.elements = data_ptr[0..elem_count],
        }
    }
    seg[entry.ent_idx] = new_item;
}

pub fn evacuateAndCompactTlabLocked(heap: anytype, major: bool) !void {
    var young_entries: std.ArrayList(RelocEntry) = .empty;
    defer young_entries.deinit(heap.allocator);
    var young_ptrs: std.ArrayList(?[*]u8) = .empty;
    defer young_ptrs.deinit(heap.allocator);

    for (heap.segments, 0..) |maybe_seg, s_idx| {
        const seg = maybe_seg orelse continue;
        for (seg, 0..) |maybe_item, e_idx| {
            const item = maybe_item orelse continue;
            if (item.tlab_pad != 0xFF and heap.tlab.isInYoungBlock(item)) {
                const raw_addr = @intFromPtr(item) - item.tlab_pad;
                try young_entries.append(heap.allocator, .{
                    .seg_idx = s_idx,
                    .ent_idx = e_idx,
                    .old_pad = item.tlab_pad,
                });
                try young_ptrs.append(heap.allocator, @ptrFromInt(raw_addr));
            }
        }
    }

    _ = try heap.tlab.scavengeNurseryWithRoots(1, young_ptrs.items);
    for (young_entries.items, young_ptrs.items) |entry, relocated_opt| {
        if (relocated_opt) |new_raw| {
            finalizeRelocatedTlabItem(heap, entry, new_raw);
        }
    }

    if (major) {
        var old_entries: std.ArrayList(RelocEntry) = .empty;
        defer old_entries.deinit(heap.allocator);
        var old_ptrs: std.ArrayList(?[*]u8) = .empty;
        defer old_ptrs.deinit(heap.allocator);

        for (heap.segments, 0..) |maybe_seg, s_idx| {
            const seg = maybe_seg orelse continue;
            for (seg, 0..) |maybe_item, e_idx| {
                const item = maybe_item orelse continue;
                if (item.tlab_pad != 0xFF and heap.tlab.containsPtr(item)) {
                    const raw_addr = @intFromPtr(item) - item.tlab_pad;
                    try old_entries.append(heap.allocator, .{
                        .seg_idx = s_idx,
                        .ent_idx = e_idx,
                        .old_pad = item.tlab_pad,
                    });
                    try old_ptrs.append(heap.allocator, @ptrFromInt(raw_addr));
                }
            }
        }

        _ = try heap.tlab.compactOldBlocks(old_ptrs.items);
        for (old_entries.items, old_ptrs.items) |entry, relocated_opt| {
            if (relocated_opt) |new_raw| {
                finalizeRelocatedTlabItem(heap, entry, new_raw);
            }
        }
    }
}

/// Adjusts adaptive nursery capacity based on young-generation survival rate.
pub fn updateAdaptiveNursery(
    nursery_capacity: *usize,
    gen0_allocs: *usize,
    gen0_pre_gc: usize,
    promoted_survivors: usize,
) void {
    if (gen0_pre_gc > 0) {
        const survival_rate = @as(f64, @floatFromInt(promoted_survivors)) / @as(f64, @floatFromInt(gen0_pre_gc));
        var new_cap = @atomicLoad(usize, nursery_capacity, .acquire);
        const capacity_f = @as(f64, @floatFromInt(new_cap));
        if (survival_rate > 0.30) {
            new_cap = @intFromFloat(capacity_f * 1.5);
        } else if (survival_rate < 0.10) {
            new_cap = @intFromFloat(capacity_f * 0.8);
        }
        if (new_cap < 10) new_cap = 10;
        @atomicStore(usize, nursery_capacity, new_cap, .release);
    }
    _ = @atomicRmw(usize, gen0_allocs, .Xchg, 0, .seq_cst);
}

pub fn resetMarkMetadataLocked(heap: anytype) usize {
    var gen0_pre_gc: usize = 0;
    for (heap.segments) |maybe_segment| {
        if (maybe_segment) |segment| {
            for (segment) |maybe_item| {
                if (maybe_item) |item| {
                    item.marked = false;
                    item.color = .white;
                    if (item.generation == 0) gen0_pre_gc += 1;
                }
            }
        }
    }
    return gen0_pre_gc;
}

pub fn pushMarkCandidate(heap: anytype, mark_stack: *std.ArrayList(usize), id: usize, major: bool) !void {
    if (id >= heap.global_index) return;
    const segment_idx = id / 65536;
    const entry_idx = id % 65536;
    if (segment_idx >= 1024) return;
    if (heap.segments[segment_idx]) |segment| {
        if (segment[entry_idx]) |item| {
            if (!item.marked and (major or item.generation == 0)) {
                item.marked = true;
                item.color = .grey;
                try mark_stack.append(heap.allocator, id);
            }
        }
    }
}

pub fn markChildren(heap: anytype, mark_stack: *std.ArrayList(usize), item: anytype, major: bool) !void {
    const vals: []const Value = switch (item.object) {
        .@"struct" => |s| s.fields,
        .array => |a| a.elements,
    };
    for (vals) |v| {
        if (heap.resolveRefIdLocked(v)) |child_id| {
            try pushMarkCandidate(heap, mark_stack, child_id, major);
        }
    }
}

pub fn seedRootsLocked(heap: anytype, mark_stack: *std.ArrayList(usize), roots: []const Value, major: bool) !void {
    for (roots) |root| {
        if (heap.resolveRefIdLocked(root)) |id| {
            try pushMarkCandidate(heap, mark_stack, id, major);
        }
    }
    var pin_iter = heap.pinned_objects.keyIterator();
    while (pin_iter.next()) |pin_id_ptr| {
        try pushMarkCandidate(heap, mark_stack, pin_id_ptr.*, major);
    }
    if (!major) {
        var iter = heap.remembered_set.keyIterator();
        while (iter.next()) |key_ptr| {
            const id = key_ptr.*;
            const seg = id / 65536;
            const ent = id % 65536;
            if (seg < 1024 and heap.segments[seg] != null) {
                if (heap.segments[seg].?[ent]) |item| {
                    if (item.generation > 0) try markChildren(heap, mark_stack, item, false);
                }
            }
        }
        if (heap.card_table) |*ct| {
            for (heap.segments, 0..) |maybe_segment, s_idx| {
                const segment = maybe_segment orelse continue;
                for (segment, 0..) |maybe_item, e_idx| {
                    const item = maybe_item orelse continue;
                    if (item.generation > 0 and ct.isCardDirty(@intFromPtr(item))) {
                        const id = s_idx * 65536 + e_idx;
                        if (!heap.remembered_set.contains(id)) {
                            try markChildren(heap, mark_stack, item, false);
                        }
                    }
                }
            }
        }
    }
}

pub fn isItemMarkedLocked(heap: anytype, id: usize) bool {
    const seg = id / 65536;
    const ent = id % 65536;
    if (seg >= 1024 or heap.segments[seg] == null) return false;
    const item = heap.segments[seg].?[ent] orelse return false;
    return item.marked;
}

pub fn onCrossBoundaryFreeLocked(heap: anytype, id: usize) void {
    _ = heap.hybrid_objects.remove(id);
    const seg = id / 65536;
    const ent = id % 65536;
    if (seg >= 1024 or heap.segments[seg] == null) return;
    if (heap.segments[seg].?[ent]) |item| {
        _ = heap.remembered_set.remove(id);
        _ = heap.pinned_objects.remove(id);
        heap.freeObject(item);
        heap.segments[seg].?[ent] = null;
    }
}

pub fn finishMarkAndSweepLocked(heap: anytype, mark_stack: *std.ArrayList(usize), major: bool, gen0_pre_gc: usize) !void {
    errdefer @atomicStore(bool, &heap.force_major_gc, true, .release);

    while (mark_stack.items.len > 0) {
        const id = mark_stack.pop().?;
        const item = heap.segments[id / 65536].?[id % 65536] orelse continue;
        item.color = .black;
        try markChildren(heap, mark_stack, item, major);
    }

    if (major and heap.hybrid_objects.count() > 0) {
        const HeapPtr = @TypeOf(heap);
        const Cbs = struct {
            fn isMarked(h: HeapPtr, id: usize) bool {
                return isItemMarkedLocked(h, id);
            }
            fn onFree(h: HeapPtr, id: usize) void {
                onCrossBoundaryFreeLocked(h, id);
            }
        };
        _ = heap.cycle_collector.collectCyclesWithContext(heap, Cbs.isMarked, Cbs.onFree);
        var hybrid_it = heap.hybrid_objects.keyIterator();
        while (hybrid_it.next()) |hid_ptr| {
            if (heap.cycle_collector.nodes.contains(hid_ptr.*)) {
                try pushMarkCandidate(heap, mark_stack, hid_ptr.*, true);
            }
        }
        while (mark_stack.items.len > 0) {
            const id = mark_stack.pop().?;
            const item = heap.segments[id / 65536].?[id % 65536] orelse continue;
            item.color = .black;
            try markChildren(heap, mark_stack, item, true);
        }
    }

    if (!major or heap.remembered_set.count() > 0) {
        heap.remembered_set.clearRetainingCapacity();
    }
    if (heap.card_table) |*ct| ct.clear();

    if (heap.weak_ref_registry) |wreg| {
        const WeakCtx = struct { heap: @TypeOf(heap), major: bool };
        const checkFn = struct {
            fn check(ctx: WeakCtx, tid: usize) bool {
                const seg = tid / 65536;
                const ent = tid % 65536;
                if (seg >= 1024 or ctx.heap.segments[seg] == null) return false;
                const target_item = ctx.heap.segments[seg].?[ent] orelse return false;
                return target_item.marked or (!ctx.major and target_item.generation > 0);
            }
        }.check;
        wreg.sweepWithContext(WeakCtx{ .heap = heap, .major = major }, checkFn);
    }

    var promoted_survivors: usize = 0;
    for (heap.segments, 0..) |maybe_segment, seg_idx| {
        if (maybe_segment) |segment| {
            for (segment, 0..) |maybe_item, i| {
                if (maybe_item) |item| {
                    if (major or item.generation == 0) {
                        if (!item.marked) {
                            _ = heap.hybrid_objects.remove(seg_idx * 65536 + i);
                            heap.freeObject(item);
                            segment[i] = null;
                            if (heap.compressed_ptrs[seg_idx]) |cseg| {
                                cseg[i] = @TypeOf(cseg[i]).nullPointer();
                            }
                        } else {
                            if (item.generation == 0) promoted_survivors += 1;
                            if (item.tlab_pad == 0xFF or !heap.tlab.isInYoungBlock(item)) {
                                item.generation = 1;
                                item.color = .white;
                            }
                        }
                    }
                }
            }
        }
    }

    try evacuateAndCompactTlabLocked(heap, major);
    if (major) {
        reclaimDeadTlabBlocks(heap.allocator, &heap.tlab.allocated_blocks, &heap.segments);
    }
    if (promoted_survivors > 0 or major) {
        ensureCardTableForPromoted(heap.allocator, &heap.card_table, &heap.tlab.allocated_blocks);
    }
    heap.rebuildCompressedTableLocked();

    while (heap.global_index > 1) {
        const last_id = heap.global_index - 1;
        const seg_idx = last_id / 65536;
        const ent_idx = last_id % 65536;
        if (heap.segments[seg_idx]) |segment| {
            if (segment[ent_idx] != null) break;
            if (ent_idx == 0) {
                heap.allocator.destroy(segment);
                heap.segments[seg_idx] = null;
                if (heap.compressed_ptrs[seg_idx]) |cseg| {
                    heap.allocator.destroy(cseg);
                    heap.compressed_ptrs[seg_idx] = null;
                }
            }
        }
        heap.global_index = last_id;
    }

    updateAdaptiveNursery(&heap.nursery_capacity, &heap.gen0_allocs, gen0_pre_gc, promoted_survivors);
}

pub fn stepIncrementalMarkLocked(heap: anytype, max_steps: usize) !bool {
    if (!@atomicLoad(bool, &heap.incremental_active, .acquire)) return true;
    var steps: usize = 0;
    while (steps < max_steps and heap.incremental_grey_stack.items.len > 0) : (steps += 1) {
        const id = heap.incremental_grey_stack.pop().?;
        const item = heap.segments[id / 65536].?[id % 65536] orelse continue;
        item.color = .black;
        item.marked = true;
        try markChildren(heap, &heap.incremental_grey_stack, item, heap.incremental_major);
    }
    const tri_done = if (heap.tri_color.head != null) try heap.tri_color.stepConcurrentMark(max_steps) else true;
    return heap.incremental_grey_stack.items.len == 0 and tri_done;
}

pub fn finishIncrementalLocked(heap: anytype, roots: []const Value) !void {
    defer @atomicStore(bool, &heap.incremental_active, false, .release);
    try seedRootsLocked(heap, &heap.incremental_grey_stack, roots, heap.incremental_major);
    for (heap.segments, 0..) |maybe_seg, s_idx| {
        const seg = maybe_seg orelse continue;
        for (seg, 0..) |maybe_item, e_idx| {
            const item = maybe_item orelse continue;
            if (item.color == .grey) {
                try heap.incremental_grey_stack.append(heap.allocator, s_idx * 65536 + e_idx);
            }
        }
    }
    if (heap.tri_color.head != null) {
        try heap.tri_color.remark(&.{});
        _ = heap.tri_color.sweepConcurrent();
    }
    try finishMarkAndSweepLocked(heap, &heap.incremental_grey_stack, heap.incremental_major, heap.incremental_gen0_pre_gc);
    heap.incremental_grey_stack.clearRetainingCapacity();
}

pub fn compactHeapLocked(heap: anytype) void {
    var highest_live: usize = 0;
    for (&heap.segments, 0..) |*slot, seg_idx| {
        if (slot.*) |segment| {
            var seg_live: usize = 0;
            for (segment, 0..) |maybe_item, ent_idx| {
                if (maybe_item != null) {
                    seg_live += 1;
                    highest_live = seg_idx * 65536 + ent_idx;
                }
            }
            if (seg_live == 0) {
                heap.allocator.destroy(segment);
                slot.* = null;
                if (heap.compressed_ptrs[seg_idx]) |cseg| {
                    heap.allocator.destroy(cseg);
                    heap.compressed_ptrs[seg_idx] = null;
                }
            }
        }
    }
    heap.global_index = if (highest_live == 0) 1 else highest_live + 1;
    reclaimDeadTlabBlocks(heap.allocator, &heap.tlab.allocated_blocks, &heap.segments);
}

test "statepoint_walker: extracts roots from saved registers and [rbp - offset] stack slots" {
    const allocator = std.testing.allocator;

    var table = gc_statepoints.GcStatepointTable.init(allocator);
    defer table.deinit();

    const sp = try table.recordStatepoint(7, 0x400);
    try sp.addRoot(.{ .kind = .register, .index = 3 });
    try sp.addRoot(.{ .kind = .stack_slot, .index = 16 });
    try sp.addRoot(.{ .kind = .stack_slot, .index = 24 });

    var stack_buf: [64]u8 align(8) = @splat(0);
    const rbp = @intFromPtr(&stack_buf) + stack_buf.len;
    const slot16_ptr: *u64 = @ptrFromInt(rbp - 16);
    slot16_ptr.* = 101;
    const slot24_ptr: *u64 = @ptrFromInt(rbp - 24);
    slot24_ptr.* = 0;

    var frame = JitFrameState{
        .code_offset = 0x400,
        .frame_pointer = rbp,
        .stack_low = @intFromPtr(&stack_buf),
        .stack_high = rbp,
    };
    frame.registers[3] = 55;

    var roots = try collectLiveJitRoots(allocator, &table, &frame);
    defer roots.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), roots.items.len);
    try std.testing.expectEqual(@as(usize, 55), @intFromPtr(roots.items[0].anyref.?));
    try std.testing.expectEqual(@as(usize, 101), @intFromPtr(roots.items[1].anyref.?));
}
