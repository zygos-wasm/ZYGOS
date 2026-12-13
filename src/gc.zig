const std = @import("std");
pub const card_table = @import("gc/card_table.zig");
pub const compressed_ptr = @import("gc/compressed_ptr.zig");
pub const CompressedGcPtr = compressed_ptr.CompressedGcPtr;
pub const concurrent_gc = @import("gc/concurrent_gc.zig");
pub const cycle_collector = @import("gc/cycle_collector.zig");
pub const stw = @import("gc/stw.zig");
pub const tlab_allocator = @import("gc/tlab_allocator.zig");
pub const weak_ref = @import("gc/weak_ref.zig");
pub const statepoint_walker = @import("gc/statepoint_walker.zig");
pub const jit_registration = @import("gc/jit_registration.zig");
pub const JitFrameState = statepoint_walker.JitFrameState;
pub const gc_statepoints = @import("jit/gc_statepoints.zig");
pub const stackmap_rle = @import("jit/stackmap_rle.zig");
const types = @import("types.zig");
const BlockingMutex = @import("module.zig").BlockingMutex;

const Value = types.Value;
const WasmError = @import("errors.zig").WasmError;

/// Objects allocated in the Wasm GC managed Heap
pub const GcObject = union(enum) {
    @"struct": struct {
        type_idx: u32,
        fields: []Value,
    },
    array: struct {
        type_idx: u32,
        elements: []Value,
    },
};

/// Heap control item with metadata for GC counting and marking
pub const HeapItem = struct {
    object: GcObject,
    marked: bool,
    generation: u8 = 0, // 0 = young (Gen0), 1 = old (Gen1)
    fast_len: u32 = 0,
    fast_type_idx: u32 = 0,
    fast_kind: u8 = 0, // 1 = struct, 2 = array
    color: concurrent_gc.Color = .white,
    tlab_pad: u8 = 0, // 0/8 = TLAB-allocated alignment pad, 0xFF = direct allocator fallback
};

pub fn getThreadTlabPtr() *tlab_allocator.TlabState {
    return &tlab_allocator.thread_tlab;
}

/// Managed Heap for the Wasm GC Garbage Collector
pub const GcHeap = struct {
    allocator: std.mem.Allocator,
    segments: [1024]?*[65536]?*HeapItem = @splat(null),
    compressed_ptrs: [1024]?*[65536]CompressedGcPtr = @splat(null),
    compressed_heap_base: usize = 0,
    gc_count: usize = 0,
    nursery_capacity: usize = 100,
    gen0_allocs: usize = 0,
    collect_garbage_fn: ?*const fn (ctx: ?*anyopaque) WasmError!void = null,
    collect_garbage_ctx: ?*anyopaque = null,
    mutex: BlockingMutex = .{},
    global_index: usize = 1,
    tlab: tlab_allocator.TlabAllocator,
    remembered_set: std.AutoHashMap(usize, void),
    pinned_objects: std.AutoHashMap(usize, void),
    card_table: ?@import("gc/card_table.zig").CardTable = null,
    weak_ref_registry: ?*weak_ref.WeakRefRegistry = null,
    force_major_gc: bool = false,
    tri_color: concurrent_gc.TriColorCollector,
    stw_sync: stw.StwSynchronizer = .{},
    cycle_collector: cycle_collector.CrossBoundaryCycleCollector,
    hybrid_objects: std.AutoHashMap(usize, void),
    incremental_grey_stack: std.ArrayList(usize) = .empty,
    incremental_active: bool = false,
    incremental_major: bool = true,
    incremental_gen0_pre_gc: usize = 0,
    jit_statepoints: ?*const gc_statepoints.GcStatepointTable = null,
    jit_rle_table: ?*const stackmap_rle.CompressedStatepointTable = null,
    owned_statepoints: ?gc_statepoints.GcStatepointTable = null,
    owned_rle_table: ?stackmap_rle.CompressedStatepointTable = null,
    /// The innermost live JIT frame, published by an allocation helper
    /// for the duration of its call (GC Phase 2). The collector reads
    /// it through collectGarbageWithJitRoots; null outside JIT
    /// allocation helpers.
    jit_active_frame: ?JitFrameState = null,
    /// The published JIT frame chain (GC Phase 3.1): every live JIT
    /// frame of the current execution, innermost first, materialized
    /// into jit_chain_levels by the publication points. The collector
    /// reads it through collectGarbageWithJitChain.
    jit_frame_chain: []const gc_statepoints.GcFrameSlot = &.{},
    /// Scratch levels for nested chain publications: each active
    /// publication owns one level, restored in LIFO order.
    jit_chain_levels: [8][96]gc_statepoints.GcFrameSlot = @splat(@splat(.{})),
    jit_chain_level: usize = 0,

    pub fn initCardTable(self: *GcHeap, heap_base: usize, heap_size: usize) !void {
        self.lockMutex();
        defer self.mutex.unlock();
        if (self.card_table) |*old_ct| {
            old_ct.deinit();
            self.card_table = null;
        }
        self.card_table = try card_table.CardTable.init(self.allocator, heap_base, heap_size);
    }

    fn recordGenerationalBarrierLocked(self: *GcHeap, source_id: usize, source_item: *const HeapItem, target_item: *const HeapItem) void {
        if (source_item.generation > 0 and target_item.generation == 0) {
            if (self.card_table == null) {
                const src_addr = @intFromPtr(source_item);
                const aligned_base = src_addr & ~@as(usize, 4095);
                const half_span: usize = 32 * 1024 * 1024;
                const base = aligned_base -| half_span;
                self.card_table = card_table.CardTable.init(self.allocator, base, 64 * 1024 * 1024) catch null;
            }
            if (self.card_table) |*ct| {
                ct.markDirty(@intFromPtr(source_item));
            }
            self.remembered_set.put(source_id, {}) catch {
                @atomicStore(bool, &self.force_major_gc, true, .release);
            };
        }
    }

    pub fn writeBarrier(self: *GcHeap, source_id: usize, target_id: usize) void {
        self.writeBarrierIncremental(source_id, target_id);
    }

    /// Generational + Steele-Dijkstra incremental write barrier preserving strong tri-color invariant.
    pub fn writeBarrierIncremental(self: *GcHeap, source_id: usize, target_id: usize) void {
        const src_seg = source_id / 65536;
        const src_ent = source_id % 65536;
        const tgt_seg = target_id / 65536;
        const tgt_ent = target_id % 65536;
        if (src_seg >= 1024 or tgt_seg >= 1024) return;

        self.lockMutex();
        defer self.mutex.unlock();

        if (self.segments[src_seg] == null or self.segments[tgt_seg] == null) return;
        const source_item = self.segments[src_seg].?[src_ent] orelse return;
        const target_item = self.segments[tgt_seg].?[tgt_ent] orelse return;

        self.recordGenerationalBarrierLocked(source_id, source_item, target_item);

        if (@atomicLoad(bool, &self.incremental_active, .acquire) and
            source_item.color == .black and
            target_item.color == .white)
        {
            target_item.color = .grey;
            target_item.marked = true;
            self.incremental_grey_stack.append(self.allocator, target_id) catch {
                @atomicStore(bool, &self.force_major_gc, true, .release);
            };
        }
    }

    pub fn getRefId(_: *const GcHeap, val: Value) ?usize {
        return switch (val) {
            .structref => |r| if (r) |p| @intFromPtr(p) else null,
            .arrayref => |r| if (r) |p| @intFromPtr(p) else null,
            .anyref => |r| if (r) |p| @intFromPtr(p) else null,
            .eqref => |r| if (r) |p| @intFromPtr(p) else null,
            else => null,
        };
    }

    pub fn resolveRefIdLocked(self: *const GcHeap, val: Value) ?usize {
        const raw = self.getRefId(val) orelse return null;
        if (raw > 0 and raw < self.global_index) return raw;
        if (raw >= 0x10000) {
            for (self.segments, 0..) |maybe_seg, s_idx| {
                const seg = maybe_seg orelse continue;
                for (seg, 0..) |maybe_item, e_idx| {
                    const item = maybe_item orelse continue;
                    if (@intFromPtr(item) == raw) return s_idx * 65536 + e_idx;
                }
            }
        }
        return null;
    }

    pub fn init(allocator: std.mem.Allocator) GcHeap {
        return .{
            .allocator = allocator,
            .tlab = tlab_allocator.TlabAllocator.init(allocator),
            .remembered_set = std.AutoHashMap(usize, void).init(allocator),
            .pinned_objects = std.AutoHashMap(usize, void).init(allocator),
            .force_major_gc = false,
            .global_index = 1,
            .tri_color = concurrent_gc.TriColorCollector.init(allocator),
            .cycle_collector = cycle_collector.CrossBoundaryCycleCollector.init(allocator),
            .hybrid_objects = std.AutoHashMap(usize, void).init(allocator),
        };
    }

    pub fn lockMutex(self: *GcHeap) void {
        self.mutex.lock();
    }

    pub fn deinit(self: *GcHeap) void {
        self.lockMutex();
        for (self.segments) |maybe_segment| {
            if (maybe_segment) |segment| {
                for (segment) |maybe_item| {
                    if (maybe_item) |item| {
                        self.freeObject(item);
                    }
                }
                self.allocator.destroy(segment);
            }
        }
        for (self.compressed_ptrs) |maybe_cseg| {
            if (maybe_cseg) |cseg| {
                self.allocator.destroy(cseg);
            }
        }
        self.remembered_set.deinit();
        self.pinned_objects.deinit();
        self.incremental_grey_stack.deinit(self.allocator);
        self.hybrid_objects.deinit();
        self.cycle_collector.deinit();
        self.tri_color.deinit();
        if (self.card_table) |*ct| {
            ct.deinit();
            self.card_table = null;
        }
        if (self.owned_rle_table) |*rle| {
            rle.deinit();
            self.owned_rle_table = null;
        }
        if (self.owned_statepoints) |*sp| {
            sp.deinit();
            self.owned_statepoints = null;
        }
        self.jit_statepoints = null;
        self.jit_rle_table = null;
        self.mutex.unlock();

        self.tlab.deinit();
    }

    pub fn pin(self: *GcHeap, id: usize) !void {
        self.lockMutex();
        defer self.mutex.unlock();
        try self.pinned_objects.put(id, {});
    }

    pub fn unpin(self: *GcHeap, id: usize) void {
        self.lockMutex();
        defer self.mutex.unlock();
        _ = self.pinned_objects.remove(id);
    }

    fn isFromTlab(self: *GcHeap, ptr: ?*const anyopaque) bool {
        return self.tlab.containsPtr(ptr);
    }

    pub fn freeObject(self: *GcHeap, item: *HeapItem) void {
        const item_val = @intFromPtr(item);
        if (item_val < 0x10000 or item_val % @alignOf(HeapItem) != 0) return;
        if (item.tlab_pad != 0xFF or self.isFromTlab(item)) return;

        switch (item.object) {
            .@"struct" => |s| {
                if (s.fields.len > 0 and !self.isFromTlab(s.fields.ptr)) {
                    self.allocator.free(s.fields);
                }
            },
            .array => |a| {
                if (a.elements.len > 0 and !self.isFromTlab(a.elements.ptr)) {
                    self.allocator.free(a.elements);
                }
            },
        }
        self.allocator.destroy(item);
    }

    fn allocItemAndSlice(self: *GcHeap, type_idx: u32, elem_count: usize) !struct { item: *HeapItem, slice: []Value } {
        const align_req = @max(@alignOf(HeapItem), @alignOf(Value));
        const header_stride = std.mem.alignForward(usize, @sizeOf(HeapItem), @alignOf(Value));
        const data_bytes = std.math.mul(usize, elem_count, @sizeOf(Value)) catch return error.GcHeapExhausted;
        const total_bytes = std.math.add(usize, header_stride, data_bytes) catch return error.GcHeapExhausted;
        const req_bytes = std.math.add(usize, total_bytes, align_req) catch return error.GcHeapExhausted;

        if (req_bytes <= tlab_allocator.MAX_TLAB_PAYLOAD_SIZE) {
            var raw_opt = self.tlab.allocateFastFor(req_bytes, type_idx);
            if (raw_opt == null) {
                self.tlab.refillTlab(req_bytes) catch |err| switch (err) {
                    error.ObjectTooLarge => return error.GcHeapExhausted,
                    error.OutOfMemory => return error.GcHeapExhausted,
                };
                raw_opt = self.tlab.allocateFastFor(req_bytes, type_idx);
            }
            if (raw_opt) |raw_ptr| {
                const raw_addr = @intFromPtr(raw_ptr);
                const aligned_addr = std.mem.alignForward(usize, raw_addr, align_req);
                const pad: u8 = @intCast(aligned_addr - raw_addr);
                const item: *HeapItem = @ptrFromInt(aligned_addr);
                const slice: []Value = if (elem_count > 0)
                    @as([*]Value, @ptrFromInt(aligned_addr + header_stride))[0..elem_count]
                else
                    &.{};
                item.tlab_pad = pad;
                return .{ .item = item, .slice = slice };
            }
        }

        const item = self.allocator.create(HeapItem) catch return error.GcHeapExhausted;
        errdefer self.allocator.destroy(item);
        const slice: []Value = if (elem_count > 0)
            self.allocator.alloc(Value, elem_count) catch return error.GcHeapExhausted
        else
            &.{};
        item.tlab_pad = 0xFF;
        return .{ .item = item, .slice = slice };
    }

    fn encodeCompressedLocked(self: *GcHeap, item: *const HeapItem) CompressedGcPtr {
        if (self.compressed_heap_base == 0) {
            self.compressed_heap_base = @intFromPtr(item);
        }
        return CompressedGcPtr.encodePtr(self.compressed_heap_base, item) catch |err| switch (err) {
            error.PointerUnderflow => blk: {
                const new_base = @intFromPtr(item);
                if (self.compressed_heap_base - new_base <= CompressedGcPtr.MAX_OFFSET) {
                    self.compressed_heap_base = new_base;
                    self.rebuildCompressedTableLocked();
                    break :blk CompressedGcPtr.encodePtr(self.compressed_heap_base, item) catch CompressedGcPtr.nullPointer();
                }
                break :blk CompressedGcPtr.nullPointer();
            },
            else => CompressedGcPtr.nullPointer(),
        };
    }

    pub fn rebuildCompressedTableLocked(self: *GcHeap) void {
        var min_addr: usize = std.math.maxInt(usize);
        for (self.segments) |maybe_seg| {
            const seg = maybe_seg orelse continue;
            for (seg) |maybe_item| {
                const item = maybe_item orelse continue;
                const addr = @intFromPtr(item);
                if (addr < min_addr) min_addr = addr;
            }
        }
        if (min_addr == std.math.maxInt(usize)) {
            self.compressed_heap_base = 0;
            for (self.compressed_ptrs) |maybe_cseg| {
                const cseg = maybe_cseg orelse continue;
                @memset(cseg, CompressedGcPtr.nullPointer());
            }
            return;
        }
        self.compressed_heap_base = min_addr;
        for (self.segments, 0..) |maybe_seg, s_idx| {
            const seg = maybe_seg orelse continue;
            const cseg = self.compressed_ptrs[s_idx] orelse continue;
            for (seg, 0..) |maybe_item, e_idx| {
                cseg[e_idx] = if (maybe_item) |item|
                    CompressedGcPtr.encodePtr(min_addr, item) catch CompressedGcPtr.nullPointer()
                else
                    CompressedGcPtr.nullPointer();
            }
        }
    }

    fn insertItemLocked(self: *GcHeap, item: *HeapItem) !usize {
        const id = @atomicRmw(usize, &self.global_index, .Add, 1, .seq_cst);

        self.pinned_objects.put(id, {}) catch |err| {
            _ = @atomicRmw(usize, &self.global_index, .Sub, 1, .seq_cst);
            if (err == error.OutOfMemory) return error.GcHeapExhausted;
            return err;
        };

        const segment_idx = id / 65536;
        const entry_idx = id % 65536;

        if (segment_idx >= 1024) {
            _ = self.pinned_objects.remove(id);
            _ = @atomicRmw(usize, &self.global_index, .Sub, 1, .seq_cst);
            return error.GcHeapExhausted;
        }

        if (self.segments[segment_idx] == null) {
            const new_segment = self.allocator.create([65536]?*HeapItem) catch |err| {
                _ = self.pinned_objects.remove(id);
                _ = @atomicRmw(usize, &self.global_index, .Sub, 1, .seq_cst);
                if (err == error.OutOfMemory) return error.GcHeapExhausted;
                return err;
            };
            @memset(new_segment, null);
            self.segments[segment_idx] = new_segment;
        }

        if (self.compressed_ptrs[segment_idx] == null) {
            const new_cseg = self.allocator.create([65536]CompressedGcPtr) catch |err| {
                _ = self.pinned_objects.remove(id);
                _ = @atomicRmw(usize, &self.global_index, .Sub, 1, .seq_cst);
                if (err == error.OutOfMemory) return error.GcHeapExhausted;
                return err;
            };
            @memset(new_cseg, CompressedGcPtr.nullPointer());
            self.compressed_ptrs[segment_idx] = new_cseg;
        }

        @atomicStore(?*HeapItem, &self.segments[segment_idx].?[entry_idx], item, .release);
        self.compressed_ptrs[segment_idx].?[entry_idx] = self.encodeCompressedLocked(item);
        return id;
    }

    fn maybeTriggerGc(self: *GcHeap) !void {
        const cap = @atomicLoad(usize, &self.nursery_capacity, .acquire);
        const gen0 = @atomicRmw(usize, &self.gen0_allocs, .Add, 1, .seq_cst) + 1;
        if (gen0 >= cap) {
            if (@atomicLoad(?*const fn (ctx: ?*anyopaque) WasmError!void, &self.collect_garbage_fn, .acquire)) |gc_fn| {
                try gc_fn(@atomicLoad(?*anyopaque, &self.collect_garbage_ctx, .acquire));
            }
        }
    }

    /// Allocates a new struct on the GC heap via lock-free TLAB fast-path.
    pub fn allocStruct(self: *GcHeap, type_idx: u32, fields: []const Value) !usize {
        const fast_len = std.math.cast(u32, fields.len) orelse return error.GcHeapExhausted;
        if (@atomicLoad(usize, &self.gen0_allocs, .seq_cst) >= @atomicLoad(usize, &self.nursery_capacity, .acquire)) {
            if (@atomicLoad(?*const fn (ctx: ?*anyopaque) WasmError!void, &self.collect_garbage_fn, .acquire)) |gc_fn| {
                try gc_fn(@atomicLoad(?*anyopaque, &self.collect_garbage_ctx, .acquire));
            }
        }
        const alloc_res = try self.allocItemAndSlice(type_idx, fields.len);
        const item = alloc_res.item;
        const fields_copy = alloc_res.slice;
        if (fields.len > 0) {
            @memcpy(fields_copy, fields);
        }

        const saved_pad = item.tlab_pad;
        item.* = .{
            .object = .{
                .@"struct" = .{
                    .type_idx = type_idx,
                    .fields = fields_copy,
                },
            },
            .marked = false,
            .generation = 0,
            .fast_len = fast_len,
            .fast_type_idx = type_idx,
            .fast_kind = 1,
            .tlab_pad = saved_pad,
        };

        self.lockMutex();
        const id = self.insertItemLocked(item) catch |err| {
            self.mutex.unlock();
            if (saved_pad == 0xFF) self.freeObject(item);
            return err;
        };
        self.mutex.unlock();

        defer self.unpin(id);
        try self.maybeTriggerGc();
        return id;
    }

    /// Allocates a new array on the GC heap via lock-free TLAB fast-path.
    pub fn allocArray(self: *GcHeap, type_idx: u32, len: usize, init_val: Value) !usize {
        const fast_len = std.math.cast(u32, len) orelse return error.GcHeapExhausted;
        if (@atomicLoad(usize, &self.gen0_allocs, .seq_cst) >= @atomicLoad(usize, &self.nursery_capacity, .acquire)) {
            if (@atomicLoad(?*const fn (ctx: ?*anyopaque) WasmError!void, &self.collect_garbage_fn, .acquire)) |gc_fn| {
                try gc_fn(@atomicLoad(?*anyopaque, &self.collect_garbage_ctx, .acquire));
            }
        }
        const alloc_res = try self.allocItemAndSlice(type_idx, len);
        const item = alloc_res.item;
        const elements = alloc_res.slice;
        if (len > 0) {
            @memset(elements, init_val);
        }

        const saved_pad = item.tlab_pad;
        item.* = .{
            .object = .{
                .array = .{
                    .type_idx = type_idx,
                    .elements = elements,
                },
            },
            .marked = false,
            .generation = 0,
            .fast_len = fast_len,
            .fast_type_idx = type_idx,
            .fast_kind = 2,
            .tlab_pad = saved_pad,
        };

        self.lockMutex();
        const id = self.insertItemLocked(item) catch |err| {
            self.mutex.unlock();
            if (saved_pad == 0xFF) self.freeObject(item);
            return err;
        };
        self.mutex.unlock();

        defer self.unpin(id);
        try self.maybeTriggerGc();
        return id;
    }

    /// Retrieves a struct object from the heap with bounds checking.
    pub fn getStruct(self: *GcHeap, id: usize) !struct { type_idx: u32, fields: []Value } {
        self.lockMutex();
        defer self.mutex.unlock();
        const segment_idx = id / 65536;
        const entry_idx = id % 65536;
        if (segment_idx >= 1024 or self.segments[segment_idx] == null) return error.NullPointerDereference;
        const item = self.segments[segment_idx].?[entry_idx] orelse return error.NullPointerDereference;
        switch (item.object) {
            .@"struct" => |s| return .{ .type_idx = s.type_idx, .fields = s.fields },
            else => return error.TypeMismatch,
        }
    }

    /// Retrieves an array object from the heap with bounds checking.
    pub fn getArray(self: *GcHeap, id: usize) ![]Value {
        self.lockMutex();
        defer self.mutex.unlock();
        const segment_idx = id / 65536;
        const entry_idx = id % 65536;
        if (segment_idx >= 1024 or self.segments[segment_idx] == null) return error.NullPointerDereference;
        const item = self.segments[segment_idx].?[entry_idx] orelse return error.NullPointerDereference;
        switch (item.object) {
            .array => |a| return a.elements,
            else => return error.TypeMismatch,
        }
    }

    /// Frees a non-escaping local object immediately from heap
    pub fn freeLocalObject(self: *GcHeap, id: usize) void {
        self.lockMutex();
        defer self.mutex.unlock();
        const segment_idx = id / 65536;
        const entry_idx = id % 65536;
        if (segment_idx >= 1024 or self.segments[segment_idx] == null) return;
        if (self.segments[segment_idx].?[entry_idx]) |item| {
            _ = self.remembered_set.remove(id);
            _ = self.pinned_objects.remove(id);
            self.freeObject(item);
            self.segments[segment_idx].?[entry_idx] = null;
            if (self.compressed_ptrs[segment_idx]) |cseg| {
                cseg[entry_idx] = CompressedGcPtr.nullPointer();
            }
        }
    }

    /// Returns the 32-bit CompressedGcPtr stored for object handle `id`.
    pub fn getCompressedPtr(self: *GcHeap, id: usize) CompressedGcPtr {
        self.lockMutex();
        defer self.mutex.unlock();
        const seg = id / 65536;
        const ent = id % 65536;
        if (seg >= 1024 or self.compressed_ptrs[seg] == null) return CompressedGcPtr.nullPointer();
        return self.compressed_ptrs[seg].?[ent];
    }

    /// Resolves a 32-bit CompressedGcPtr relative to `self.compressed_heap_base`.
    pub fn resolveCompressedPtr(self: *GcHeap, cptr: CompressedGcPtr) ?*HeapItem {
        self.lockMutex();
        defer self.mutex.unlock();
        if (self.compressed_heap_base == 0) return null;
        return cptr.decodePtr(HeapItem, self.compressed_heap_base);
    }

    /// Compresses a raw pointer relative to a heap base into a 32-bit CompressedGcPtr.
    pub fn compressHeapPtr(heap_base: usize, ptr: ?*const anyopaque) compressed_ptr.CompressedPointerError!CompressedGcPtr {
        return CompressedGcPtr.encodePtr(heap_base, ptr);
    }

    /// Decompresses a 32-bit CompressedGcPtr back into a typed pointer.
    pub fn decompressHeapPtr(cptr: CompressedGcPtr, heap_base: usize, comptime T: type) ?*T {
        return cptr.decodePtr(T, heap_base);
    }

    pub fn registerMutatorThread(self: *GcHeap) void {
        self.stw_sync.registerThread();
    }

    pub fn unregisterMutatorThread(self: *GcHeap) void {
        self.stw_sync.unregisterThread();
    }

    pub fn safepointPoll(self: *GcHeap) void {
        self.stw_sync.yieldIfRequested();
    }

    /// Registers a single JIT statepoint site with the heap through
    /// the batch path (`jit_registration.registerBatch`), so one code
    /// path records sites and refreshes the RLE table (GC Phase 3.4).
    pub fn registerJitStatepoint(
        self: *GcHeap,
        id: u64,
        code_offset: usize,
        roots: []const gc_statepoints.GcRootLocation,
    ) !void {
        const site = gc_statepoints.GcStatepointSite{
            .id = id,
            .code_offset = @intCast(code_offset),
            .roots = roots,
        };
        try jit_registration.registerBatch(self, &.{site}, 0, &.{});
    }

    pub fn setJitStatepoints(
        self: *GcHeap,
        table: ?*const gc_statepoints.GcStatepointTable,
        rle: ?*const stackmap_rle.CompressedStatepointTable,
    ) void {
        self.lockMutex();
        defer self.mutex.unlock();
        self.jit_statepoints = table;
        if (rle != null) {
            self.jit_rle_table = rle;
            return;
        }
        if (table) |tbl| {
            const compressor = stackmap_rle.StackMapRleCompressor.init(self.allocator);
            if (compressor.compressStatepointTable(tbl)) |compressed| {
                if (self.owned_rle_table) |*old_rle| {
                    old_rle.deinit();
                }
                self.owned_rle_table = compressed;
                self.jit_rle_table = &self.owned_rle_table.?;
            } else |_| {
                self.jit_rle_table = null;
            }
        } else {
            self.jit_rle_table = null;
        }
    }

    pub fn registerCrossBoundaryObject(self: *GcHeap, id: usize) !void {
        self.lockMutex();
        defer self.mutex.unlock();
        try self.cycle_collector.addNode(id);
        try self.hybrid_objects.put(id, {});
    }

    pub fn retainCrossBoundary(self: *GcHeap, id: usize) void {
        self.lockMutex();
        defer self.mutex.unlock();
        self.cycle_collector.retain(id);
    }

    pub fn addCrossBoundaryEdge(self: *GcHeap, from_id: usize, to_id: usize) !void {
        self.writeBarrierIncremental(from_id, to_id);
        self.lockMutex();
        defer self.mutex.unlock();
        try self.cycle_collector.addEdge(from_id, to_id);
    }

    pub fn removeCrossBoundaryEdge(self: *GcHeap, from_id: usize, to_id: usize) !void {
        self.lockMutex();
        defer self.mutex.unlock();
        try self.cycle_collector.removeEdge(from_id, to_id);
    }

    pub fn releaseCrossBoundary(self: *GcHeap, id: usize) !void {
        self.lockMutex();
        defer self.mutex.unlock();
        try self.cycle_collector.release(id);
    }

    pub fn collectCrossBoundaryCycles(self: *GcHeap) usize {
        self.lockMutex();
        defer self.mutex.unlock();
        const Cbs = struct {
            fn onFree(h: *GcHeap, id: usize) void {
                statepoint_walker.onCrossBoundaryFreeLocked(h, id);
            }
        };
        return self.cycle_collector.collectCyclesWithContext(self, null, Cbs.onFree);
    }

    /// Executes the Generational Garbage Collector with cooperative STW pauses on major sweeps.
    pub fn collectGarbage(self: *GcHeap, roots: []const Value) !void {
        const next_gc = @atomicRmw(usize, &self.gc_count, .Add, 1, .acq_rel) + 1;
        const forced = @atomicRmw(bool, &self.force_major_gc, .Xchg, false, .acq_rel);
        const major = (roots.len == 0 or next_gc % 5 == 0 or forced);
        try self.collectGarbageStw(roots, major, false);
    }

    /// Collects garbage using explicit roots plus live JIT roots extracted from `frame_state`.
    pub fn collectGarbageWithJitRoots(
        self: *GcHeap,
        roots: []const Value,
        frame_state: *const JitFrameState,
    ) !void {
        var jit_roots = try statepoint_walker.collectFrameRoots(
            self.allocator,
            frame_state,
            self.jit_statepoints,
            self.jit_rle_table,
        );
        defer jit_roots.deinit(self.allocator);

        var combined: std.ArrayList(Value) = .empty;
        defer combined.deinit(self.allocator);
        try combined.appendSlice(self.allocator, roots);
        try combined.appendSlice(self.allocator, jit_roots.items);
        try self.collectGarbage(combined.items);
    }

    /// Collects garbage using explicit roots plus the live JIT roots
    /// of a whole published frame chain (GC Phase 3.1).
    pub fn collectGarbageWithJitChain(
        self: *GcHeap,
        roots: []const Value,
        chain: []const gc_statepoints.GcFrameSlot,
    ) !void {
        var jit_roots = try statepoint_walker.collectFrameChainRootsWithActive(
            self.allocator,
            chain,
            self.jit_active_frame,
            self.jit_statepoints,
            self.jit_rle_table,
        );
        defer jit_roots.deinit(self.allocator);

        var combined: std.ArrayList(Value) = .empty;
        defer combined.deinit(self.allocator);
        try combined.appendSlice(self.allocator, roots);
        try combined.appendSlice(self.allocator, jit_roots.items);
        try self.collectGarbage(combined.items);
    }

    pub fn collectGarbageGenerational(self: *GcHeap, roots: []const Value, major: bool) !void {
        try self.collectGarbageStw(roots, major, false);
    }

    pub fn collectGarbageStw(self: *GcHeap, roots: []const Value, major: bool, caller_is_mutator: bool) !void {
        const stw_paused = if (major) self.stw_sync.beginPause(caller_is_mutator) else false;
        defer if (stw_paused) self.stw_sync.endPause(caller_is_mutator);
        self.lockMutex();
        defer self.mutex.unlock();
        try self.collectGarbageGenerationalLocked(roots, major);
    }

    /// Starts an incremental tri-color marking cycle.
    pub fn beginIncrementalCollection(self: *GcHeap, roots: []const Value, major: bool) !void {
        self.lockMutex();
        defer self.mutex.unlock();

        self.incremental_grey_stack.clearRetainingCapacity();
        self.incremental_gen0_pre_gc = statepoint_walker.resetMarkMetadataLocked(self);
        self.incremental_major = major;
        @atomicStore(bool, &self.incremental_active, true, .release);
        errdefer @atomicStore(bool, &self.incremental_active, false, .release);

        try statepoint_walker.seedRootsLocked(self, &self.incremental_grey_stack, roots, major);
        if (self.tri_color.head != null) {
            try self.tri_color.beginConcurrentMark(&.{});
        }
    }

    /// Advances incremental tri-color marking by up to `max_steps` objects.
    pub fn stepIncrementalMark(self: *GcHeap, max_steps: usize) !bool {
        self.lockMutex();
        defer self.mutex.unlock();
        return statepoint_walker.stepIncrementalMarkLocked(self, max_steps);
    }

    /// Performs cooperative STW remark, cross-boundary cycle reclamation, and sweep.
    pub fn finishIncrementalCollection(self: *GcHeap, roots: []const Value) !void {
        const stw_paused = self.stw_sync.beginPause(false);
        defer if (stw_paused) self.stw_sync.endPause(false);

        self.lockMutex();
        defer self.mutex.unlock();
        try statepoint_walker.finishIncrementalLocked(self, roots);
    }

    fn collectGarbageGenerationalLocked(self: *GcHeap, roots: []const Value, major: bool) !void {
        const gen0_pre_gc = statepoint_walker.resetMarkMetadataLocked(self);
        var mark_stack = std.ArrayList(usize).empty;
        defer mark_stack.deinit(self.allocator);
        errdefer @atomicStore(bool, &self.force_major_gc, true, .release);

        try statepoint_walker.seedRootsLocked(self, &mark_stack, roots, major);
        try statepoint_walker.finishMarkAndSweepLocked(self, &mark_stack, major, gen0_pre_gc);
    }

    /// Reclaims empty heap segments, compacts TLAB old generation, and updates compressed pointer base.
    pub fn compactGarbageHeap(self: *GcHeap) void {
        self.lockMutex();
        defer self.mutex.unlock();
        statepoint_walker.evacuateAndCompactTlabLocked(self, true) catch {};
        statepoint_walker.compactHeapLocked(self);
        self.rebuildCompressedTableLocked();
    }
};
