const std = @import("std");
const builtin = @import("builtin");
const gc_header = @import("gc_header.zig");
const card_table = @import("card_table.zig");
const compressed_ptr = @import("compressed_ptr.zig");
const BlockingMutex = @import("../module.zig").BlockingMutex;
const atomic64 = @import("../sync/atomic64.zig");
const AtomicU64 = atomic64.AtomicU64;

pub const CompressedGcPtr = compressed_ptr.CompressedGcPtr;

pub const INITIAL_TLAB_SIZE: usize = 64 * 1024; // 64 KB
pub const MAX_TLAB_SIZE: usize = 2 * 1024 * 1024; // 2 MB
pub const MAX_TLAB_PAYLOAD_SIZE: usize = 0xFFFFFF; // 16 MiB - 1 (24-bit payload_size max)
pub const CACHELINE_SIZE: usize = 64; // Cache-Line alignment

const MAX_LIVE_MANAGERS: usize = 1024;
var next_manager_id: AtomicU64 align(CACHELINE_SIZE) = AtomicU64.init(1);
var manager_generations: [MAX_LIVE_MANAGERS]AtomicU64 align(CACHELINE_SIZE) = @splat(AtomicU64.init(0));

/// Extended Single Word Header including payload size for exact variable-sized scavenging
pub const TlabObjectHeader = packed struct(u64) {
    type_idx: u24, // 24 bits for Wasm GC type index
    payload_size: u24, // 24 bits for payload size (up to 16MB - 1 per object)
    generation: u8, // 8 bits for generation age (Gen0..Gen255)
    marked: bool, // 1 bit GC mark bit
    pinned: bool, // 1 bit retention flag
    forwarded: bool, // 1 bit evacuation/copying flag
    reserved: u5 = 0, // 5 bits reserved

    pub fn init(type_idx: u32, size: usize) error{ObjectTooLarge}!TlabObjectHeader {
        if (size > MAX_TLAB_PAYLOAD_SIZE) return error.ObjectTooLarge;
        return .{
            .type_idx = @intCast(type_idx & 0xFFFFFF),
            .payload_size = @intCast(size),
            .generation = 0,
            .marked = false,
            .pinned = false,
            .forwarded = false,
            .reserved = 0,
        };
    }

    pub inline fn fromPayloadPtr(payload_ptr: [*]u8) *TlabObjectHeader {
        return @ptrCast(@alignCast(payload_ptr - @sizeOf(TlabObjectHeader)));
    }

    pub inline fn fromPayloadPtrConst(payload_ptr: [*]const u8) *const TlabObjectHeader {
        return @ptrCast(@alignCast(payload_ptr - @sizeOf(TlabObjectHeader)));
    }
};

pub const TlabBlock = struct {
    memory: []align(16) u8 align(CACHELINE_SIZE),
    used_offset: std.atomic.Value(usize) align(CACHELINE_SIZE),
    is_old: bool = false,
};

/// Thread-Local Allocation Buffer (TLAB) Structure with Cache-Line Padding to prevent False Sharing
pub const TlabState = extern struct {
    bump_ptr: [*]u8 = undefined,
    bump_end: [*]u8 = undefined,
    base_ptr: [*]u8 = undefined,
    current_size: usize = INITIAL_TLAB_SIZE,
    alloc_count: u64 = 0,
    active_block: ?*TlabBlock = null,
    manager_id: u64 = 0,
    survival_age: u8 = 0,
    padding: [7]u8 = @splat(0),

    comptime {
        if (@sizeOf(usize) >= 8) {
            std.debug.assert(@sizeOf(TlabState) == CACHELINE_SIZE);
        } else {
            std.debug.assert(@sizeOf(TlabState) <= CACHELINE_SIZE);
        }
    }
};

// Thread-local TLAB state storage with 64-byte cacheline alignment
pub threadlocal var thread_tlab: TlabState align(CACHELINE_SIZE) = .{};
pub threadlocal var tlab_initialized: bool = false;

fn registerManagerId(id: u64) usize {
    const start = @as(usize, @intCast(id % MAX_LIVE_MANAGERS));
    for (0..MAX_LIVE_MANAGERS) |offset| {
        const idx = (start + offset) % MAX_LIVE_MANAGERS;
        if (manager_generations[idx].cmpxchgStrong(0, id, .acq_rel, .monotonic) == null) {
            return idx;
        }
    }
    // Fallback slot reuse if > 1024 simultaneous managers exist
    manager_generations[start].store(id, .release);
    return start;
}

fn isManagerAlive(id: u64) bool {
    if (id == 0) return false;
    const start = @as(usize, @intCast(id % MAX_LIVE_MANAGERS));
    if (manager_generations[start].load(.acquire) == id) return true;
    for (&manager_generations) |*slot| {
        if (slot.load(.acquire) == id) return true;
    }
    return false;
}

/// Thread-Local Allocation Buffer Manager for Lock-Free Wasm GC Object Allocation
pub const TlabAllocator = struct {
    global_allocator: std.mem.Allocator align(CACHELINE_SIZE),
    mutex: BlockingMutex align(CACHELINE_SIZE) = .{},
    allocated_blocks: std.ArrayList(*TlabBlock),
    manager_id: u64 align(CACHELINE_SIZE),
    registry_slot: usize,

    pub fn init(allocator: std.mem.Allocator) TlabAllocator {
        const id = next_manager_id.fetchAdd(1, .monotonic);
        const slot = registerManagerId(id);
        return .{
            .global_allocator = allocator,
            .allocated_blocks = .empty,
            .manager_id = id,
            .registry_slot = slot,
        };
    }

    pub fn deinit(self: *TlabAllocator) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (manager_generations[self.registry_slot].load(.acquire) == self.manager_id) {
            manager_generations[self.registry_slot].store(0, .release);
        }

        if (tlab_initialized and thread_tlab.manager_id == self.manager_id) {
            tlab_initialized = false;
            thread_tlab = .{};
        }

        for (self.allocated_blocks.items) |blk| {
            self.global_allocator.free(blk.memory);
            self.global_allocator.destroy(blk);
        }
        self.allocated_blocks.deinit(self.global_allocator);
        atomic64.storePtr(u64, &self.manager_id, 0, .release);
    }

    /// Fast-path bump-pointer allocation in thread-local TLAB scoped to this allocator instance.
    pub inline fn allocateFastFor(self: *const TlabAllocator, size: usize, type_id: u32) ?[*]u8 {
        if (!tlab_initialized) return null;
        const mgr_id = atomic64.loadPtr(u64, &self.manager_id, .acquire);
        if (mgr_id == 0 or thread_tlab.manager_id != mgr_id) return null;
        return allocateFast(size, type_id);
    }

    /// Returns true if `ptr` lies within a young (non-old) TLAB block owned by this allocator.
    pub fn isInYoungBlock(self: *const TlabAllocator, ptr: *const anyopaque) bool {
        const addr = @intFromPtr(ptr);
        for (self.allocated_blocks.items) |blk| {
            if (blk.is_old) continue;
            const start = @intFromPtr(blk.memory.ptr);
            const end = start + blk.memory.len;
            if (addr >= start and addr < end) return true;
        }
        return false;
    }

    /// Returns true if `ptr` lies within any TLAB block owned by this allocator.
    pub fn containsPtr(self: *const TlabAllocator, ptr: ?*const anyopaque) bool {
        const p = ptr orelse return false;
        const addr = @intFromPtr(p);
        for (self.allocated_blocks.items) |blk| {
            const start = @intFromPtr(blk.memory.ptr);
            const end = start + blk.memory.len;
            if (addr >= start and addr < end) return true;
        }
        return false;
    }

    /// Fast-path bump-pointer allocation in thread-local TLAB
    pub inline fn allocateFast(size: usize, type_id: u32) ?[*]u8 {
        if (!tlab_initialized) return null;
        if (!isManagerAlive(thread_tlab.manager_id)) {
            tlab_initialized = false;
            thread_tlab = .{};
            return null;
        }
        if (size > MAX_TLAB_PAYLOAD_SIZE) return null;

        const header_plus_size = std.math.add(usize, size, @sizeOf(TlabObjectHeader)) catch return null;
        if (header_plus_size > std.math.maxInt(usize) - 7) return null;
        const aligned_size = std.mem.alignForward(usize, header_plus_size, 8);

        const cur_addr = @intFromPtr(thread_tlab.bump_ptr);
        const end_addr = @intFromPtr(thread_tlab.bump_end);
        if (end_addr < cur_addr or aligned_size > end_addr - cur_addr) {
            return null; // TLAB exhausted -> Trigger Slow-Path Refill
        }

        const current_ptr = thread_tlab.bump_ptr;
        const new_ptr = current_ptr + aligned_size;
        thread_tlab.bump_ptr = new_ptr;
        thread_tlab.alloc_count += 1;

        if (thread_tlab.active_block) |blk| {
            const used = @intFromPtr(new_ptr) - @intFromPtr(blk.memory.ptr);
            blk.used_offset.store(used, .release);
        }

        // Initialize 64-bit TlabObjectHeader with exact payload size
        const header = @as(*TlabObjectHeader, @ptrCast(@alignCast(current_ptr)));
        header.* = TlabObjectHeader.init(type_id, size) catch return null;
        header.generation = thread_tlab.survival_age;

        return current_ptr + @sizeOf(TlabObjectHeader);
    }

    /// Slow-path TLAB refill from shared heap with minimum 8-byte alignment
    pub fn refillTlab(self: *TlabAllocator, min_size: usize) !void {
        if (min_size > MAX_TLAB_PAYLOAD_SIZE) return error.ObjectTooLarge;
        const min_obj_bytes = std.mem.alignForward(usize, min_size + @sizeOf(TlabObjectHeader), 8);

        self.mutex.lock();
        defer self.mutex.unlock();

        const same_mgr = tlab_initialized and thread_tlab.manager_id == self.manager_id;
        var new_size = if (same_mgr) @min(thread_tlab.current_size * 2, MAX_TLAB_SIZE) else INITIAL_TLAB_SIZE;
        new_size = @max(new_size, min_obj_bytes);
        new_size = std.mem.alignForward(usize, new_size, 8);

        const memory_block = try self.global_allocator.alignedAlloc(u8, .fromByteUnits(16), new_size);
        errdefer self.global_allocator.free(memory_block);

        const blk = try self.global_allocator.create(TlabBlock);
        errdefer self.global_allocator.destroy(blk);
        blk.* = .{
            .memory = memory_block,
            .used_offset = std.atomic.Value(usize).init(0),
        };

        try self.allocated_blocks.append(self.global_allocator, blk);

        thread_tlab.base_ptr = memory_block.ptr;
        thread_tlab.bump_ptr = memory_block.ptr;
        thread_tlab.bump_end = memory_block.ptr + new_size;
        thread_tlab.current_size = new_size;
        thread_tlab.active_block = blk;
        thread_tlab.manager_id = self.manager_id;
        thread_tlab.survival_age = 0;
        tlab_initialized = true;
    }

    /// Card-Table Write Barrier using a specific CardTable instance
    pub inline fn writeBarrierWithTable(ct: *card_table.CardTable, source_obj: [*]const u8, target_obj: [*]const u8) void {
        if (@intFromPtr(target_obj) != 0) {
            ct.markDirty(@intFromPtr(source_obj));
        }
    }

    /// Card-Table Write Barrier using the globally registered CardTable
    pub inline fn writeBarrierCardTable(source_obj: [*]u8, target_obj: [*]u8) void {
        if (@intFromPtr(target_obj) != 0) {
            if (card_table.getGlobalCardTable()) |ct| {
                ct.markDirty(@intFromPtr(source_obj));
            }
        }
    }

    pub const ScavengeResult = struct {
        scavenged_bytes: usize,
        copied_bytes: usize,
        reclaimed_bytes: usize,
        freed_blocks: usize,
        survivor_count: usize,
        promoted_count: usize,
        old_block_base: usize,
        survivor_block_base: usize,
    };

    /// Compresses a raw heap payload or header pointer into a 32-bit biased offset.
    pub fn compressPtr(heap_base: usize, ptr: ?*const anyopaque) compressed_ptr.CompressedPointerError!CompressedGcPtr {
        return CompressedGcPtr.encodePtr(heap_base, ptr);
    }

    /// Decompresses a 32-bit compressed GC pointer back into a raw byte pointer.
    pub fn decompressPtr(cptr: CompressedGcPtr, heap_base: usize) ?[*]u8 {
        const addr = cptr.decode(heap_base) orelse return null;
        return @ptrFromInt(addr);
    }

    /// Young Generation Scavenger scanning strictly up to each block's exact bump pointer
    pub fn scavengeYoungGen(self: *TlabAllocator, survivor_age_threshold: u8) !struct { scavenged_bytes: usize, promoted_count: usize } {
        self.mutex.lock();
        defer self.mutex.unlock();

        var promoted_count: usize = 0;
        var scavenged_bytes: usize = 0;

        for (self.allocated_blocks.items) |blk| {
            const used = @min(blk.used_offset.load(.acquire), blk.memory.len);
            var scan_ptr: [*]u8 = blk.memory.ptr;
            const end_ptr = blk.memory.ptr + used;

            while (@intFromPtr(scan_ptr) < @intFromPtr(end_ptr)) {
                const remaining = @intFromPtr(end_ptr) - @intFromPtr(scan_ptr);
                if (remaining < @sizeOf(TlabObjectHeader)) break;

                const header_mut = @as(*TlabObjectHeader, @ptrCast(@alignCast(scan_ptr)));
                const obj_size = std.mem.alignForward(usize, @sizeOf(TlabObjectHeader) + @as(usize, header_mut.payload_size), 8);
                if (obj_size > remaining) break;

                if (header_mut.generation >= survivor_age_threshold) {
                    header_mut.marked = true;
                    promoted_count += 1;
                } else {
                    header_mut.generation +|= 1;
                    scavenged_bytes += obj_size;
                }

                scan_ptr += obj_size;
            }
        }

        return .{
            .scavenged_bytes = scavenged_bytes,
            .promoted_count = promoted_count,
        };
    }

    fn containsYoungPayloadLocked(self: *const TlabAllocator, payload_ptr: [*]const u8) bool {
        const addr = @intFromPtr(payload_ptr);
        if (addr < @sizeOf(TlabObjectHeader)) return false;
        const hdr_addr = addr - @sizeOf(TlabObjectHeader);
        for (self.allocated_blocks.items) |blk| {
            if (blk.is_old) continue;
            const start = @intFromPtr(blk.memory.ptr);
            const used = @min(blk.used_offset.load(.acquire), blk.memory.len);
            if (hdr_addr >= start and addr <= start + used) {
                return true;
            }
        }
        return false;
    }

    /// Evacuates marked/pinned nursery survivors into fresh survivor/old blocks and frees dead young blocks.
    pub fn scavengeNursery(self: *TlabAllocator, survivor_age_threshold: u8) !ScavengeResult {
        return self.scavengeNurseryWithRoots(survivor_age_threshold, &.{});
    }

    /// Evacuates marked/pinned nursery survivors and updates `root_ptrs` to their relocated addresses.
    pub fn scavengeNurseryWithRoots(
        self: *TlabAllocator,
        survivor_age_threshold: u8,
        root_ptrs: []?[*]u8,
    ) !ScavengeResult {
        self.mutex.lock();
        defer self.mutex.unlock();

        for (root_ptrs) |maybe_ptr| {
            if (maybe_ptr) |p| {
                if (self.containsYoungPayloadLocked(p)) {
                    TlabObjectHeader.fromPayloadPtr(p).marked = true;
                }
            }
        }

        var old_copy_bytes: usize = 0;
        var young_copy_bytes: usize = 0;
        var total_used_young_bytes: usize = 0;
        var survivor_count: usize = 0;
        var promoted_count: usize = 0;

        for (self.allocated_blocks.items) |blk| {
            if (blk.is_old) continue;
            const used = @min(blk.used_offset.load(.acquire), blk.memory.len);
            var scan_ptr: [*]u8 = blk.memory.ptr;
            const end_ptr = blk.memory.ptr + used;

            while (@intFromPtr(scan_ptr) < @intFromPtr(end_ptr)) {
                const remaining = @intFromPtr(end_ptr) - @intFromPtr(scan_ptr);
                if (remaining < @sizeOf(TlabObjectHeader)) break;

                const hdr = @as(*const TlabObjectHeader, @ptrCast(@alignCast(scan_ptr)));
                const obj_size = std.mem.alignForward(usize, @sizeOf(TlabObjectHeader) + @as(usize, hdr.payload_size), 8);
                if (obj_size > remaining) break;

                total_used_young_bytes += obj_size;
                if (hdr.marked or hdr.pinned) {
                    const next_gen = hdr.generation +| 1;
                    if (next_gen >= survivor_age_threshold) {
                        old_copy_bytes += obj_size;
                        promoted_count += 1;
                    } else {
                        young_copy_bytes += obj_size;
                    }
                    survivor_count += 1;
                }
                scan_ptr += obj_size;
            }
        }

        var old_blk_opt: ?*TlabBlock = null;
        errdefer if (old_blk_opt) |b| {
            self.global_allocator.free(b.memory);
            self.global_allocator.destroy(b);
        };
        if (old_copy_bytes > 0) {
            const mem = try self.global_allocator.alignedAlloc(u8, .fromByteUnits(16), old_copy_bytes);
            errdefer self.global_allocator.free(mem);
            const b = try self.global_allocator.create(TlabBlock);
            b.* = .{ .memory = mem, .used_offset = std.atomic.Value(usize).init(old_copy_bytes), .is_old = true };
            old_blk_opt = b;
        }

        var surv_blk_opt: ?*TlabBlock = null;
        errdefer if (surv_blk_opt) |b| {
            self.global_allocator.free(b.memory);
            self.global_allocator.destroy(b);
        };
        if (young_copy_bytes > 0) {
            const mem = try self.global_allocator.alignedAlloc(u8, .fromByteUnits(16), young_copy_bytes);
            errdefer self.global_allocator.free(mem);
            const b = try self.global_allocator.create(TlabBlock);
            b.* = .{ .memory = mem, .used_offset = std.atomic.Value(usize).init(young_copy_bytes), .is_old = false };
            surv_blk_opt = b;
        }

        var fwd_map = std.AutoHashMap(usize, usize).init(self.global_allocator);
        defer fwd_map.deinit();

        const extra_blocks: usize = @as(usize, @intFromBool(old_blk_opt != null)) + @as(usize, @intFromBool(surv_blk_opt != null));
        try self.allocated_blocks.ensureUnusedCapacity(self.global_allocator, extra_blocks);

        var old_off: usize = 0;
        var surv_off: usize = 0;

        for (self.allocated_blocks.items) |blk| {
            if (blk.is_old) continue;
            const used = @min(blk.used_offset.load(.acquire), blk.memory.len);
            var scan_ptr: [*]u8 = blk.memory.ptr;
            const end_ptr = blk.memory.ptr + used;

            while (@intFromPtr(scan_ptr) < @intFromPtr(end_ptr)) {
                const remaining = @intFromPtr(end_ptr) - @intFromPtr(scan_ptr);
                if (remaining < @sizeOf(TlabObjectHeader)) break;

                const hdr_mut = @as(*TlabObjectHeader, @ptrCast(@alignCast(scan_ptr)));
                const obj_size = std.mem.alignForward(usize, @sizeOf(TlabObjectHeader) + @as(usize, hdr_mut.payload_size), 8);
                if (obj_size > remaining) break;

                if (hdr_mut.marked or hdr_mut.pinned) {
                    const next_gen = hdr_mut.generation +| 1;
                    const dst_slice = if (next_gen >= survivor_age_threshold) blk_dst: {
                        const s = old_blk_opt.?.memory[old_off .. old_off + obj_size];
                        old_off += obj_size;
                        break :blk_dst s;
                    } else blk_dst: {
                        const s = surv_blk_opt.?.memory[surv_off .. surv_off + obj_size];
                        surv_off += obj_size;
                        break :blk_dst s;
                    };

                    @memcpy(dst_slice, scan_ptr[0..obj_size]);
                    const dst_hdr = @as(*TlabObjectHeader, @ptrCast(@alignCast(dst_slice.ptr)));
                    dst_hdr.generation = next_gen;
                    dst_hdr.marked = false;
                    dst_hdr.forwarded = false;
                    hdr_mut.forwarded = true;

                    if (root_ptrs.len > 0) {
                        const old_payload = @intFromPtr(scan_ptr + @sizeOf(TlabObjectHeader));
                        const new_payload = @intFromPtr(dst_slice.ptr + @sizeOf(TlabObjectHeader));
                        try fwd_map.put(old_payload, new_payload);
                    }
                }
                scan_ptr += obj_size;
            }
        }

        for (root_ptrs) |*slot| {
            if (slot.*) |p| {
                if (fwd_map.get(@intFromPtr(p))) |new_addr| {
                    slot.* = @ptrFromInt(new_addr);
                }
            }
        }

        var freed_blocks: usize = 0;
        var idx: usize = 0;
        while (idx < self.allocated_blocks.items.len) {
            const blk = self.allocated_blocks.items[idx];
            if (blk.is_old) {
                idx += 1;
                continue;
            }
            if (tlab_initialized and thread_tlab.manager_id == self.manager_id and thread_tlab.active_block == blk) {
                tlab_initialized = false;
                thread_tlab = .{};
            }
            self.global_allocator.free(blk.memory);
            self.global_allocator.destroy(blk);
            _ = self.allocated_blocks.swapRemove(idx);
            freed_blocks += 1;
        }

        if (old_blk_opt) |b| {
            self.allocated_blocks.appendAssumeCapacity(b);
        }
        if (surv_blk_opt) |b| {
            self.allocated_blocks.appendAssumeCapacity(b);
        }

        const new_mgr_id = next_manager_id.fetchAdd(1, .monotonic);
        atomic64.storePtr(u64, &self.manager_id, new_mgr_id, .release);
        manager_generations[self.registry_slot].store(new_mgr_id, .release);
        tlab_initialized = false;
        thread_tlab = .{};

        const copied_bytes = old_copy_bytes + young_copy_bytes;
        const reclaimed_bytes = if (total_used_young_bytes >= copied_bytes) total_used_young_bytes - copied_bytes else 0;

        return .{
            .scavenged_bytes = total_used_young_bytes,
            .copied_bytes = copied_bytes,
            .reclaimed_bytes = reclaimed_bytes,
            .freed_blocks = freed_blocks,
            .survivor_count = survivor_count,
            .promoted_count = promoted_count,
            .old_block_base = if (old_blk_opt) |b| @intFromPtr(b.memory.ptr) else 0,
            .survivor_block_base = if (surv_blk_opt) |b| @intFromPtr(b.memory.ptr) else 0,
        };
    }

    fn containsOldPayloadLocked(self: *const TlabAllocator, payload_ptr: [*]const u8) bool {
        const addr = @intFromPtr(payload_ptr);
        if (addr < @sizeOf(TlabObjectHeader)) return false;
        const hdr_addr = addr - @sizeOf(TlabObjectHeader);
        for (self.allocated_blocks.items) |blk| {
            if (!blk.is_old) continue;
            const start = @intFromPtr(blk.memory.ptr);
            const used = @min(blk.used_offset.load(.acquire), blk.memory.len);
            if (hdr_addr >= start and addr <= start + used) {
                return true;
            }
        }
        return false;
    }

    /// Compacts surviving old-generation TLAB blocks into a single contiguous block and frees dead fragments.
    pub fn compactOldBlocks(self: *TlabAllocator, live_old_ptrs: []?[*]u8) !ScavengeResult {
        self.mutex.lock();
        defer self.mutex.unlock();

        var old_block_count: usize = 0;
        for (self.allocated_blocks.items) |blk| {
            if (blk.is_old) old_block_count += 1;
        }
        if (old_block_count == 0) {
            return .{
                .scavenged_bytes = 0,
                .copied_bytes = 0,
                .reclaimed_bytes = 0,
                .freed_blocks = 0,
                .survivor_count = 0,
                .promoted_count = 0,
                .old_block_base = 0,
                .survivor_block_base = 0,
            };
        }

        for (self.allocated_blocks.items) |blk| {
            if (!blk.is_old) continue;
            const used = @min(blk.used_offset.load(.acquire), blk.memory.len);
            var scan_ptr: [*]u8 = blk.memory.ptr;
            const end_ptr = blk.memory.ptr + used;
            while (@intFromPtr(scan_ptr) < @intFromPtr(end_ptr)) {
                const remaining = @intFromPtr(end_ptr) - @intFromPtr(scan_ptr);
                if (remaining < @sizeOf(TlabObjectHeader)) break;
                const hdr = @as(*TlabObjectHeader, @ptrCast(@alignCast(scan_ptr)));
                const obj_size = std.mem.alignForward(usize, @sizeOf(TlabObjectHeader) + @as(usize, hdr.payload_size), 8);
                if (obj_size > remaining) break;
                hdr.marked = false;
                scan_ptr += obj_size;
            }
        }

        for (live_old_ptrs) |maybe_ptr| {
            if (maybe_ptr) |p| {
                if (self.containsOldPayloadLocked(p)) {
                    TlabObjectHeader.fromPayloadPtr(p).marked = true;
                }
            }
        }

        var total_old_bytes: usize = 0;
        var live_old_bytes: usize = 0;
        var survivor_count: usize = 0;
        for (self.allocated_blocks.items) |blk| {
            if (!blk.is_old) continue;
            const used = @min(blk.used_offset.load(.acquire), blk.memory.len);
            var scan_ptr: [*]u8 = blk.memory.ptr;
            const end_ptr = blk.memory.ptr + used;
            while (@intFromPtr(scan_ptr) < @intFromPtr(end_ptr)) {
                const remaining = @intFromPtr(end_ptr) - @intFromPtr(scan_ptr);
                if (remaining < @sizeOf(TlabObjectHeader)) break;
                const hdr = @as(*const TlabObjectHeader, @ptrCast(@alignCast(scan_ptr)));
                const obj_size = std.mem.alignForward(usize, @sizeOf(TlabObjectHeader) + @as(usize, hdr.payload_size), 8);
                if (obj_size > remaining) break;
                total_old_bytes += obj_size;
                if (hdr.marked or hdr.pinned) {
                    live_old_bytes += obj_size;
                    survivor_count += 1;
                }
                scan_ptr += obj_size;
            }
        }

        if (live_old_bytes == total_old_bytes and old_block_count <= 1) {
            return .{
                .scavenged_bytes = total_old_bytes,
                .copied_bytes = 0,
                .reclaimed_bytes = 0,
                .freed_blocks = 0,
                .survivor_count = survivor_count,
                .promoted_count = 0,
                .old_block_base = 0,
                .survivor_block_base = 0,
            };
        }

        var compact_blk_opt: ?*TlabBlock = null;
        errdefer if (compact_blk_opt) |b| {
            self.global_allocator.free(b.memory);
            self.global_allocator.destroy(b);
        };
        if (live_old_bytes > 0) {
            const mem = try self.global_allocator.alignedAlloc(u8, .fromByteUnits(16), live_old_bytes);
            errdefer self.global_allocator.free(mem);
            const b = try self.global_allocator.create(TlabBlock);
            b.* = .{ .memory = mem, .used_offset = std.atomic.Value(usize).init(live_old_bytes), .is_old = true };
            compact_blk_opt = b;
        }

        var fwd_map = std.AutoHashMap(usize, usize).init(self.global_allocator);
        defer fwd_map.deinit();
        if (compact_blk_opt != null) {
            try self.allocated_blocks.ensureUnusedCapacity(self.global_allocator, 1);
        }

        var dst_off: usize = 0;
        for (self.allocated_blocks.items) |blk| {
            if (!blk.is_old) continue;
            const used = @min(blk.used_offset.load(.acquire), blk.memory.len);
            var scan_ptr: [*]u8 = blk.memory.ptr;
            const end_ptr = blk.memory.ptr + used;
            while (@intFromPtr(scan_ptr) < @intFromPtr(end_ptr)) {
                const remaining = @intFromPtr(end_ptr) - @intFromPtr(scan_ptr);
                if (remaining < @sizeOf(TlabObjectHeader)) break;
                const hdr_mut = @as(*TlabObjectHeader, @ptrCast(@alignCast(scan_ptr)));
                const obj_size = std.mem.alignForward(usize, @sizeOf(TlabObjectHeader) + @as(usize, hdr_mut.payload_size), 8);
                if (obj_size > remaining) break;
                if (hdr_mut.marked or hdr_mut.pinned) {
                    const dst_slice = compact_blk_opt.?.memory[dst_off .. dst_off + obj_size];
                    dst_off += obj_size;
                    @memcpy(dst_slice, scan_ptr[0..obj_size]);
                    const dst_hdr = @as(*TlabObjectHeader, @ptrCast(@alignCast(dst_slice.ptr)));
                    dst_hdr.marked = false;
                    dst_hdr.forwarded = false;
                    if (live_old_ptrs.len > 0) {
                        const old_payload = @intFromPtr(scan_ptr + @sizeOf(TlabObjectHeader));
                        const new_payload = @intFromPtr(dst_slice.ptr + @sizeOf(TlabObjectHeader));
                        try fwd_map.put(old_payload, new_payload);
                    }
                }
                scan_ptr += obj_size;
            }
        }

        for (live_old_ptrs) |*slot| {
            if (slot.*) |p| {
                if (fwd_map.get(@intFromPtr(p))) |new_addr| {
                    slot.* = @ptrFromInt(new_addr);
                }
            }
        }

        var freed_blocks: usize = 0;
        var idx: usize = 0;
        while (idx < self.allocated_blocks.items.len) {
            const blk = self.allocated_blocks.items[idx];
            if (!blk.is_old) {
                idx += 1;
                continue;
            }
            self.global_allocator.free(blk.memory);
            self.global_allocator.destroy(blk);
            _ = self.allocated_blocks.swapRemove(idx);
            freed_blocks += 1;
        }

        if (compact_blk_opt) |b| {
            self.allocated_blocks.appendAssumeCapacity(b);
        }

        return .{
            .scavenged_bytes = total_old_bytes,
            .copied_bytes = live_old_bytes,
            .reclaimed_bytes = if (total_old_bytes >= live_old_bytes) total_old_bytes - live_old_bytes else 0,
            .freed_blocks = freed_blocks,
            .survivor_count = survivor_count,
            .promoted_count = 0,
            .old_block_base = if (compact_blk_opt) |b| @intFromPtr(b.memory.ptr) else 0,
            .survivor_block_base = 0,
        };
    }
};

test "TlabAllocator fast-path allocation, dynamic refill, zero-payload scavenging, and post-deinit safety" {
    const allocator = std.testing.allocator;

    {
        var tlab_mgr = TlabAllocator.init(allocator);
        defer tlab_mgr.deinit();

        try tlab_mgr.refillTlab(1024);

        const empty_obj = TlabAllocator.allocateFast(0, 0) orelse unreachable;
        const obj1 = TlabAllocator.allocateFast(64, 1) orelse unreachable;
        const obj2 = TlabAllocator.allocateFast(128, 2) orelse unreachable;
        try std.testing.expect(@intFromPtr(obj1) % 8 == 0);
        try std.testing.expect(@intFromPtr(obj2) % 8 == 0);
        _ = empty_obj;

        const obj1_addr = @intFromPtr(obj1);
        var ct = try card_table.CardTable.init(allocator, obj1_addr & ~@as(usize, 511), 65536);
        defer ct.deinit();
        card_table.setGlobalCardTable(&ct);
        defer card_table.setGlobalCardTable(null);

        TlabAllocator.writeBarrierCardTable(obj1, obj2);
        try std.testing.expect(ct.isCardDirty(obj1_addr));

        try std.testing.expectEqual(@as(?[*]u8, null), TlabAllocator.allocateFast(MAX_TLAB_PAYLOAD_SIZE + 1, 1));
        try std.testing.expectError(error.ObjectTooLarge, tlab_mgr.refillTlab(MAX_TLAB_PAYLOAD_SIZE + 1));

        const scavenge_res = try tlab_mgr.scavengeYoungGen(2);
        try std.testing.expect(scavenge_res.scavenged_bytes >= 8 + 72 + 136);
    }

    // Post-deinit allocateFast must safely return null instead of touching freed TLS block
    try std.testing.expectEqual(@as(?[*]u8, null), TlabAllocator.allocateFast(32, 1));
}

test "TlabAllocator cache-line padding 64B alignment and hot-field separation" {
    try std.testing.expect(@alignOf(TlabBlock) >= 64);
    try std.testing.expect(@offsetOf(TlabBlock, "used_offset") >= 64);
    try std.testing.expect(@alignOf(TlabAllocator) >= 64);
    try std.testing.expect(@offsetOf(TlabAllocator, "mutex") >= 64);
    try std.testing.expect(@offsetOf(TlabAllocator, "manager_id") - @offsetOf(TlabAllocator, "mutex") >= 64);
}
