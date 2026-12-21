const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../vm.zig");
const types = @import("../types.zig");
const virtual_mem_cow = @import("virtual_mem_cow.zig");

pub const FullStateCheckpoint = @import("full_state_checkpoint.zig").FullStateCheckpoint;

pub const Snapshot = struct {
    allocator: std.mem.Allocator,
    memory_backing: ?*anyopaque = null,
    baseline_view: ?[]const u8 = null,
    owns_baseline_alloc: bool = false,
    globals: []types.Value,
    cow_manager: virtual_mem_cow.CowMemoryManager,
    cow_snapshot: ?virtual_mem_cow.CowSnapshot = null,
    /// Number of memory pages copied from live memory by the capture that produced this snapshot.
    last_capture_copied_pages: usize = 0,
    capture_epoch: u64 = 0,

    const INCREMENTAL_DIRTY_PAGE_THRESHOLD: usize = 16;

    pub fn create(allocator: std.mem.Allocator, store: *vm.Store, instance: *vm.Instance) !*Snapshot {
        return createWithParent(allocator, store, instance, null);
    }

    /// An empty snapshot: no memory image, no globals. The snapshot
    /// of a store with no live instance.
    pub fn createEmpty(allocator: std.mem.Allocator) !*Snapshot {
        const self = try allocator.create(Snapshot);
        self.* = .{
            .allocator = allocator,
            .globals = try allocator.alloc(types.Value, 0),
            .cow_manager = virtual_mem_cow.CowMemoryManager.init(allocator),
        };
        return self;
    }

    /// The captured memory image: the baseline view when one exists
    /// (exact captured length), else the CoW snapshot bytes.
    pub fn memoryImage(self: *const Snapshot) ?[]const u8 {
        if (self.baseline_view) |bv| return bv;
        if (self.cow_snapshot) |*cs| return cs.base_ptr[0..cs.size];
        return null;
    }

    /// Serializes this snapshot as a snapshot record of the single
    /// state format (see FullStateCheckpoint), sealed with its BLAKE3
    /// integrity trailer. A global holding a non-null heap reference
    /// is refused by name instead of being written as null.
    pub fn serialize(self: *const Snapshot, writer: *std.Io.Writer) !void {
        const image = self.memoryImage() orelse &.{};
        const bytes = try FullStateCheckpoint.captureSnapshotImage(self.allocator, image, self.globals);
        defer self.allocator.free(bytes);
        try writer.writeAll(bytes);
    }

    /// Rebuilds a snapshot from a record produced by `serialize`; the
    /// record's integrity is verified first. The result owns a plain
    /// allocation as its baseline plus a CoW snapshot over the same
    /// image, so it serves restores and pool construction like a
    /// captured snapshot; cloneCowReplica is unavailable on it.
    pub fn deserialize(allocator: std.mem.Allocator, bytes: []const u8) !*Snapshot {
        var img = try FullStateCheckpoint.parseSnapshotImage(allocator, bytes);
        // Field ownership moves into the snapshot; free the shells the
        // image arrived in only on the error paths below.
        var img_consumed = false;
        defer if (!img_consumed) img.deinit(allocator);

        const self = try allocator.create(Snapshot);
        errdefer allocator.destroy(self);
        var cow_mgr = virtual_mem_cow.CowMemoryManager.init(allocator);
        var cow_snap: ?virtual_mem_cow.CowSnapshot = null;
        errdefer if (cow_snap) |*cs| cs.deinit();
        if (img.memory.len > 0) {
            const page_count = (img.memory.len + 65535) / 65536;
            var cs = try cow_mgr.createSnapshot(page_count);
            @memcpy(cs.base_ptr[0..img.memory.len], img.memory);
            if (cs.size > img.memory.len) @memset(cs.base_ptr[img.memory.len..cs.size], 0);
            cow_snap = cs;
        }

        self.* = .{
            .allocator = allocator,
            .memory_backing = null,
            .baseline_view = if (img.memory.len > 0) img.memory else null,
            .owns_baseline_alloc = img.memory.len > 0,
            .globals = img.globals,
            .cow_manager = cow_mgr,
            .cow_snapshot = cow_snap,
        };
        if (img.memory.len == 0) allocator.free(img.memory);
        img_consumed = true;
        return self;
    }

    /// Captures a snapshot whose image is the parent's image with only
    /// the pages dirtied since the parent's capture copied from live
    /// memory; clean pages read through the parent's CoW backing. Falls
    /// back to a full capture when the parent cannot serve as the base.
    pub fn createIncremental(allocator: std.mem.Allocator, store: *vm.Store, instance: *vm.Instance, parent: *const Snapshot) !*Snapshot {
        return createWithParent(allocator, store, instance, parent);
    }

    fn createWithParent(allocator: std.mem.Allocator, store: *vm.Store, instance: *vm.Instance, parent: ?*const Snapshot) !*Snapshot {
        const self = try allocator.create(Snapshot);
        errdefer allocator.destroy(self);

        var backing: ?*anyopaque = null;
        var baseline_view: ?[]const u8 = null;
        var owns_baseline_alloc = false;
        var cow_mgr = virtual_mem_cow.CowMemoryManager.init(allocator);
        var cow_snap: ?virtual_mem_cow.CowSnapshot = null;
        var copied_pages: usize = 0;

        if (instance.mem_addrs.len > 0) {
            const mem = &store.mems.items[instance.mem_addrs[0]];
            if (mem.virtual_mem) |*vmem| {
                backing = try vmem.get_cow_backing();
                if (mem.data.len > 0) {
                    baseline_view = mapReadOnlyBaseline(backing.?, mem.data.len);
                }
            } else if (mem.data.len > 0) {
                baseline_view = try allocator.dupe(u8, mem.data);
                owns_baseline_alloc = true;
            }

            if (mem.data.len > 0) {
                const page_count = (mem.data.len + 65535) / 65536;
                var incremental_cs: ?virtual_mem_cow.CowSnapshot = null;
                if (parent) |p| {
                    if (p.cow_snapshot) |*pcs| {
                        if (pcs.page_count == page_count and pcs.size >= mem.data.len and p.capture_epoch == mem.snapshot_epoch) {
                            incremental_cs = try buildIncrementalCow(allocator, pcs, mem, &copied_pages);
                        }
                    }
                }
                if (incremental_cs) |cs| {
                    cow_snap = cs;
                } else {
                    var cs = try cow_mgr.createSnapshot(page_count);
                    errdefer cs.deinit();
                    @memcpy(cs.base_ptr[0..mem.data.len], mem.data);
                    if (cs.size > mem.data.len) {
                        @memset(cs.base_ptr[mem.data.len..cs.size], 0);
                    }
                    cow_snap = cs;
                    copied_pages = page_count;
                }
            }
        }
        errdefer {
            if (cow_snap) |*cs| {
                cs.deinit();
            }
            if (baseline_view) |bv| {
                unmapOrFreeBaseline(allocator, bv, owns_baseline_alloc);
            }
            closeBackingHandle(backing);
        }

        const globals = try allocator.alloc(types.Value, instance.global_addrs.len);
        for (instance.global_addrs, 0..) |addr, i| {
            globals[i] = store.globals.items[addr].value;
        }

        self.* = .{
            .allocator = allocator,
            .memory_backing = backing,
            .baseline_view = baseline_view,
            .owns_baseline_alloc = owns_baseline_alloc,
            .globals = globals,
            .cow_manager = cow_mgr,
            .cow_snapshot = cow_snap,
            .last_capture_copied_pages = copied_pages,
        };
        if (instance.mem_addrs.len > 0) {
            const mem = &store.mems.items[instance.mem_addrs[0]];
            mem.snapshot_epoch += 1;
            self.capture_epoch = mem.snapshot_epoch;
            mem.dirty_bitset.clear();
        }
        return self;
    }

    fn buildIncrementalCow(allocator: std.mem.Allocator, parent_cs: *const virtual_mem_cow.CowSnapshot, mem: *vm.MemoryInstance, copied_pages_out: *usize) !?virtual_mem_cow.CowSnapshot {
        var cow_mgr = virtual_mem_cow.CowMemoryManager.init(allocator);
        var replica = try cow_mgr.instantiateReplica(parent_cs);
        var replica_alive = true;
        defer if (replica_alive) replica.deinit();

        const fallback_copy = builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding;
        if (!replica.os_cow_backed and !fallback_copy) {
            return null;
        }

        const total_pages = mem.data.len / 65536;
        const max_words = (total_pages + 63) / 64;
        var copied_pages: usize = 0;
        var word_idx: usize = 0;
        while (word_idx < max_words) : (word_idx += 1) {
            var word = mem.dirty_bitset.words[word_idx].load(.monotonic);
            while (word != 0) {
                const bit: usize = @ctz(word);
                word &= word - 1;
                const page_idx = word_idx * 64 + bit;
                if (page_idx >= total_pages) break;
                const offset = page_idx * 65536;
                const len = @min(65536, mem.data.len - offset);
                @memcpy(replica.base_ptr[offset .. offset + len], mem.data[offset .. offset + len]);
                copied_pages += 1;
            }
        }

        replica.dirty_pages.deinit();
        replica_alive = false;
        copied_pages_out.* = copied_pages;
        return .{
            .allocator = allocator,
            .base_ptr = replica.base_ptr,
            .size = replica.size,
            .page_count = parent_cs.page_count,
            .mapping_handle = null,
            .backing_fd = -1,
            .is_replica_view = true,
        };
    }

    pub fn cloneCowReplica(self: *const Snapshot) !virtual_mem_cow.CowReplica {
        const cs = &(self.cow_snapshot orelse return error.InvalidMemoryAccess);
        var mgr = virtual_mem_cow.CowMemoryManager.init(self.allocator);
        return try mgr.instantiateReplica(cs);
    }

    pub fn restoreMemoryFromCow(self: *const Snapshot, mem: *vm.MemoryInstance) !void {
        const cow_slice: ?[]const u8 = if (self.cow_snapshot) |*cs|
            cs.base_ptr[0..@min(cs.size, mem.data.len)]
        else
            self.baseline_view;

        if (mem.virtual_mem) |*vmem| {
            if (self.memory_backing) |backing| {
                if (vmem.backing_handle != backing) {
                    try vmem.reset_pages();
                    try vmem.map_from_handle(backing);
                    mem.dirty_bitset.clear();
                    return;
                }
                const dirty_pages = mem.dirtyPageCount();
                if (dirty_pages > 0) {
                    if (dirty_pages <= INCREMENTAL_DIRTY_PAGE_THRESHOLD) {
                        if (cow_slice) |baseline| {
                            _ = mem.restoreDirtyPages(baseline);
                            return;
                        }
                    }
                    try vmem.reset_pages();
                    try vmem.map_from_handle(backing);
                    mem.dirty_bitset.clear();
                }
                return;
            }
        }
        if (cow_slice) |baseline| {
            _ = mem.restoreDirtyPages(baseline);
        }
    }

    fn mapReadOnlyBaseline(backing: *anyopaque, len: usize) ?[]const u8 {
        if (len == 0 or @intFromPtr(backing) == std.math.maxInt(usize)) return null;
        if (builtin.os.tag == .windows) {
            const kernel32 = struct {
                extern "kernel32" fn MapViewOfFile(
                    hFileMappingObject: *anyopaque,
                    dwDesiredAccess: u32,
                    dwFileOffsetHigh: u32,
                    dwFileOffsetLow: u32,
                    dwNumberOfBytesToMap: usize,
                ) callconv(.winapi) ?*anyopaque;
            };
            const FILE_MAP_READ: u32 = 0x0004;
            const view = kernel32.MapViewOfFile(backing, FILE_MAP_READ, 0, 0, len) orelse return null;
            return @as([*]const u8, @ptrCast(view))[0..len];
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            const fd: std.posix.fd_t = @intCast(@intFromPtr(backing));
            const res = std.posix.mmap(
                null,
                len,
                .{ .READ = true },
                .{ .TYPE = .SHARED },
                fd,
                0,
            ) catch return null;
            return res;
        }
        return null;
    }

    fn unmapOrFreeBaseline(allocator: std.mem.Allocator, view: []const u8, owns_alloc: bool) void {
        if (owns_alloc) {
            allocator.free(view);
            return;
        }
        if (builtin.os.tag == .windows) {
            const kernel32 = struct {
                extern "kernel32" fn UnmapViewOfFile(lpBaseAddress: *const anyopaque) callconv(.winapi) i32;
            };
            _ = kernel32.UnmapViewOfFile(view.ptr);
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            const aligned_ptr: [*]align(std.heap.page_size_min) const u8 = @alignCast(view.ptr);
            std.posix.munmap(aligned_ptr[0..view.len]);
        }
    }

    fn closeBackingHandle(maybe_backing: ?*anyopaque) void {
        const backing = maybe_backing orelse return;
        if (@intFromPtr(backing) == std.math.maxInt(usize)) return;
        if (builtin.os.tag == .windows) {
            const kernel32 = struct {
                extern "kernel32" fn CloseHandle(hObject: *anyopaque) callconv(.winapi) std.os.windows.BOOL;
            };
            _ = kernel32.CloseHandle(backing);
        } else {
            const fd: c_int = @intCast(@intFromPtr(backing));
            if (comptime builtin.link_libc) {
                const c = struct {
                    extern "c" fn close(c_int) c_int;
                };
                _ = c.close(fd);
            } else {
                _ = std.os.linux.close(fd);
            }
        }
    }

    pub fn deinit(self: *Snapshot) void {
        if (self.cow_snapshot) |*cs| {
            cs.deinit();
            self.cow_snapshot = null;
        }
        if (self.baseline_view) |bv| {
            unmapOrFreeBaseline(self.allocator, bv, self.owns_baseline_alloc);
        }
        closeBackingHandle(self.memory_backing);
        self.allocator.free(self.globals);
        self.allocator.destroy(self);
    }
};

const LAZY_OS_PAGE_SIZE: usize = 4096;
const LAZY_CHUNK_PAGES: usize = 4096; // 16 MB virtual reservation per chunk
const LAZY_CHUNK_BYTES: usize = LAZY_OS_PAGE_SIZE * LAZY_CHUNK_PAGES;

const win_lazy_api = if (builtin.os.tag == .windows) struct {
    const MEM_COMMIT: u32 = 0x1000;
    const MEM_RESERVE: u32 = 0x2000;
    const MEM_RELEASE: u32 = 0x8000;
    const PAGE_NOACCESS: u32 = 0x01;
    const PAGE_READWRITE: u32 = 0x04;
    extern "kernel32" fn VirtualAlloc(lpAddress: ?*anyopaque, dwSize: usize, flAllocationType: u32, flProtect: u32) callconv(.winapi) ?[*]u8;
    extern "kernel32" fn VirtualFree(lpAddress: *anyopaque, dwSize: usize, dwFreeType: u32) callconv(.winapi) i32;
} else struct {};

const LazyPageArena = struct {
    chunks: std.ArrayList([*]u8) = .empty,
    free_pages: std.ArrayList([*]u8) = .empty,
    next_page_in_chunk: usize = LAZY_CHUNK_PAGES,

    fn allocChunk() ![*]u8 {
        if (builtin.os.tag == .windows) {
            return win_lazy_api.VirtualAlloc(
                null,
                LAZY_CHUNK_BYTES,
                win_lazy_api.MEM_RESERVE,
                win_lazy_api.PAGE_NOACCESS,
            ) orelse return error.OutOfMemory;
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            const mapped = try std.posix.mmap(
                null,
                LAZY_CHUNK_BYTES,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true },
                -1,
                0,
            );
            return mapped.ptr;
        }
        return error.OutOfMemory;
    }

    fn freeChunk(ptr: [*]u8) void {
        if (builtin.os.tag == .windows) {
            _ = win_lazy_api.VirtualFree(ptr, 0, win_lazy_api.MEM_RELEASE);
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            const aligned: [*]align(std.heap.page_size_min) u8 = @alignCast(ptr);
            std.posix.munmap(aligned[0..LAZY_CHUNK_BYTES]);
        }
    }

    fn acquirePage(self: *LazyPageArena, allocator: std.mem.Allocator) ![*]u8 {
        if (self.free_pages.items.len > 0) {
            return self.free_pages.pop().?;
        }
        if (builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) {
            const page = try allocator.alloc(u8, LAZY_OS_PAGE_SIZE);
            return page.ptr;
        }
        if (self.next_page_in_chunk >= LAZY_CHUNK_PAGES or self.chunks.items.len == 0) {
            const chunk = try allocChunk();
            errdefer freeChunk(chunk);
            try self.chunks.append(allocator, chunk);
            self.next_page_in_chunk = 0;
        }
        const chunk_base = self.chunks.items[self.chunks.items.len - 1];
        const page_ptr = chunk_base + self.next_page_in_chunk * LAZY_OS_PAGE_SIZE;
        if (builtin.os.tag == .windows) {
            _ = win_lazy_api.VirtualAlloc(
                page_ptr,
                LAZY_OS_PAGE_SIZE,
                win_lazy_api.MEM_COMMIT,
                win_lazy_api.PAGE_READWRITE,
            ) orelse return error.OutOfMemory;
        }
        self.next_page_in_chunk += 1;
        return page_ptr;
    }

    fn releasePage(self: *LazyPageArena, allocator: std.mem.Allocator, page_ptr: [*]u8) void {
        self.free_pages.append(allocator, page_ptr) catch {};
    }

    fn deinit(self: *LazyPageArena, allocator: std.mem.Allocator) void {
        if (builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) {
            for (self.free_pages.items) |p| allocator.free(p[0..LAZY_OS_PAGE_SIZE]);
        } else {
            for (self.chunks.items) |chunk| freeChunk(chunk);
        }
        self.chunks.deinit(allocator);
        self.free_pages.deinit(allocator);
    }
};

const LazyDirtyEntry = struct {
    page_idx: u32,
    page_ptr: [*]u8,
};

pub const PoolSlot = struct {
    pub const INVALID_REPLICA: u32 = std.math.maxInt(u32);
    replica_idx: u32 = INVALID_REPLICA,
    active: bool = false,
};

pub const InstancePool = struct {
    allocator: std.mem.Allocator,
    snapshot: *const Snapshot,
    /// Module and linker handed to the pool at init: `acquire` (the
    /// store form) instantiates them into each fresh warm store. Null
    /// when the pool only serves the instance form (`acquireInstance`).
    module: ?*const vm.Module = null,
    linker: ?*const vm.Linker = null,
    /// How many warm stores the pool may hold at once (the count given
    /// at init): checked-out plus idle stores never exceed it.
    warm_capacity: usize = 0,
    warm_stores: std.ArrayList(WarmStore) = .empty,
    checked_out_stores: std.ArrayList(WarmStore) = .empty,
    available: std.ArrayList(*vm.Instance) = .empty,
    cow_mgr: virtual_mem_cow.CowMemoryManager,
    slots: std.ArrayList(PoolSlot) = .empty,
    free_slot_ids: std.ArrayList(u32) = .empty,
    replicas: std.ArrayList(virtual_mem_cow.CowReplica) = .empty,
    warm_replica_indices: std.ArrayList(u32) = .empty,
    max_warm_replicas: usize = 4096,
    max_os_cow_replicas: usize = 512,
    lazy_arena: LazyPageArena = .{},
    lazy_slot_pages: std.AutoHashMapUnmanaged(u32, std.ArrayListUnmanaged(LazyDirtyEntry)) = .empty,
    mutex: @import("../module.zig").BlockingMutex = .{},
    compactor: ?*@import("compactor.zig").MemoryCompactor = null,

    /// A store the pool created for the store form of acquire, with
    /// the instance that carries the snapshot state inside it.
    pub const WarmStore = struct {
        store: *vm.Store,
        instance: *vm.Instance,
    };

    pub fn init(allocator: std.mem.Allocator, snap: *const Snapshot, module: ?*const vm.Module, linker: ?*const vm.Linker, count: usize) !*InstancePool {
        const self = try allocator.create(InstancePool);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .snapshot = snap,
            .module = module,
            .linker = linker,
            .warm_capacity = count,
            .available = .empty,
            .cow_mgr = virtual_mem_cow.CowMemoryManager.init(allocator),
            .slots = .empty,
            .free_slot_ids = .empty,
            .replicas = .empty,
            .warm_replica_indices = .empty,
        };
        errdefer {
            self.available.deinit(allocator);
            self.slots.deinit(allocator);
            self.free_slot_ids.deinit(allocator);
        }
        try self.available.ensureTotalCapacity(allocator, @min(count, 1024));
        try self.reserveCowSlots(count);
        return self;
    }

    pub fn reserveCowSlots(self: *InstancePool, count: usize) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const start_idx = self.slots.items.len;
        try self.slots.ensureTotalCapacity(self.allocator, start_idx + count);
        try self.free_slot_ids.ensureTotalCapacity(self.allocator, self.free_slot_ids.items.len + count);
        for (0..count) |offset| {
            const slot_id: u32 = @intCast(start_idx + offset);
            self.slots.appendAssumeCapacity(.{});
            self.free_slot_ids.appendAssumeCapacity(slot_id);
        }
    }

    pub fn totalSlotCount(self: *const InstancePool) usize {
        return self.slots.items.len;
    }

    pub fn availableSlotCount(self: *const InstancePool) usize {
        return self.free_slot_ids.items.len;
    }

    pub fn activeSlotCount(self: *const InstancePool) usize {
        return self.slots.items.len - self.free_slot_ids.items.len;
    }

    pub fn acquireSlot(self: *InstancePool) !u32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.free_slot_ids.items.len == 0) return error.PoolEmpty;

        const slot_id = self.free_slot_ids.pop().?;
        const slot = &self.slots.items[slot_id];
        if (slot.replica_idx == PoolSlot.INVALID_REPLICA) {
            if (self.warm_replica_indices.items.len > 0) {
                slot.replica_idx = self.warm_replica_indices.pop().?;
            } else if (self.replicas.items.len < self.max_os_cow_replicas) {
                if (self.snapshot.cow_snapshot) |*cs| {
                    var rep = try self.cow_mgr.instantiateReplica(cs);
                    errdefer rep.deinit();
                    const rep_idx: u32 = @intCast(self.replicas.items.len);
                    try self.replicas.append(self.allocator, rep);
                    slot.replica_idx = rep_idx;
                }
            }
        }
        slot.active = true;
        return slot_id;
    }

    pub fn getSlotReplica(self: *InstancePool, slot_id: u32) ?*virtual_mem_cow.CowReplica {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (slot_id >= self.slots.items.len) return null;
        const slot = &self.slots.items[slot_id];
        if (!slot.active or slot.replica_idx == PoolSlot.INVALID_REPLICA) return null;
        return &self.replicas.items[slot.replica_idx];
    }

    pub fn readSlotByte(self: *InstancePool, slot_id: u32, offset: usize) u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (slot_id >= self.slots.items.len) return 0;
        const slot = &self.slots.items[slot_id];
        if (!slot.active) return 0;
        if (slot.replica_idx != PoolSlot.INVALID_REPLICA) {
            return self.replicas.items[slot.replica_idx].readByte(offset);
        }
        const cs = &(self.snapshot.cow_snapshot orelse return 0);
        if (offset >= cs.size) return 0;
        const page_idx: u32 = @intCast(offset / LAZY_OS_PAGE_SIZE);
        if (self.lazy_slot_pages.getPtr(slot_id)) |pages| {
            for (pages.items) |entry| {
                if (entry.page_idx == page_idx) {
                    return entry.page_ptr[offset % LAZY_OS_PAGE_SIZE];
                }
            }
        }
        return cs.base_ptr[offset];
    }

    pub fn writeSlotByte(self: *InstancePool, slot_id: u32, offset: usize, val: u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (slot_id >= self.slots.items.len) return error.InvalidMemoryAccess;
        const slot = &self.slots.items[slot_id];
        if (!slot.active) return error.InvalidMemoryAccess;
        if (slot.replica_idx != PoolSlot.INVALID_REPLICA) {
            self.replicas.items[slot.replica_idx].writeByte(offset, val);
            return;
        }
        const cs = &(self.snapshot.cow_snapshot orelse return error.InvalidMemoryAccess);
        if (offset >= cs.size) return error.InvalidMemoryAccess;
        const page_idx: u32 = @intCast(offset / LAZY_OS_PAGE_SIZE);
        const page_in_off = offset % LAZY_OS_PAGE_SIZE;

        const gop = try self.lazy_slot_pages.getOrPut(self.allocator, slot_id);
        if (!gop.found_existing) {
            gop.value_ptr.* = .empty;
        }
        for (gop.value_ptr.items) |entry| {
            if (entry.page_idx == page_idx) {
                entry.page_ptr[page_in_off] = val;
                return;
            }
        }

        const page_ptr = try self.lazy_arena.acquirePage(self.allocator);
        errdefer self.lazy_arena.releasePage(self.allocator, page_ptr);
        const page_base = @as(usize, page_idx) * LAZY_OS_PAGE_SIZE;
        const copy_len = @min(LAZY_OS_PAGE_SIZE, cs.size - page_base);
        @memcpy(page_ptr[0..copy_len], cs.base_ptr[page_base .. page_base + copy_len]);
        try gop.value_ptr.append(self.allocator, .{ .page_idx = page_idx, .page_ptr = page_ptr });
        page_ptr[page_in_off] = val;
    }

    pub fn releaseSlot(self: *InstancePool, slot_id: u32) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (slot_id >= self.slots.items.len) return;
        const slot = &self.slots.items[slot_id];
        if (!slot.active) return;

        if (slot.replica_idx != PoolSlot.INVALID_REPLICA) {
            const rep_idx = slot.replica_idx;
            self.replicas.items[rep_idx].resetToSnapshot();
            if (self.warm_replica_indices.items.len < self.max_warm_replicas) {
                try self.warm_replica_indices.append(self.allocator, rep_idx);
                slot.replica_idx = PoolSlot.INVALID_REPLICA;
            }
        } else if (self.lazy_slot_pages.fetchRemove(slot_id)) |kv| {
            var pages = kv.value;
            for (pages.items) |entry| {
                self.lazy_arena.releasePage(self.allocator, entry.page_ptr);
            }
            pages.deinit(self.allocator);
        }
        slot.active = false;
        try self.free_slot_ids.append(self.allocator, slot_id);
    }

    /// Resets one instance inside `store` to the snapshot state:
    /// memory restored, globals rewritten, dynamic Preview2 resources
    /// dropped. Shared by both acquire forms.
    fn resetInstanceState(self: *InstancePool, store: *vm.Store, inst: *vm.Instance) !void {
        if (inst.mem_addrs.len > 0 and inst.mem_addrs[0] < store.mems.items.len) {
            const mem = &store.mems.items[inst.mem_addrs[0]];
            try self.snapshot.restoreMemoryFromCow(mem);
        }

        const globals_len = @min(inst.global_addrs.len, self.snapshot.globals.len);
        for (inst.global_addrs[0..globals_len], 0..) |addr, i| {
            store.globals.items[addr].value = self.snapshot.globals[i];
        }

        if (store.wasi_ctx) |ctx_ptr| if (store.wasi_version == 2) {
            const Preview2Context = @import("../wasi/preview2.zig").Preview2Context;
            @as(*Preview2Context, @ptrCast(@alignCast(ctx_ptr))).resources.clearDynamicResources();
        };
    }

    pub fn acquireInstance(self: *InstancePool, store: *vm.Store) !*vm.Instance {
        self.mutex.lock();
        const inst = if (self.available.items.len > 0) self.available.pop().? else null;
        self.mutex.unlock();

        if (inst) |pooled_inst| {
            try self.resetInstanceState(store, pooled_inst);
            return pooled_inst;
        }
        return error.PoolEmpty;
    }

    pub fn releaseInstance(self: *InstancePool, inst: *vm.Instance) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.available.append(self.allocator, inst);
    }

    /// Lays the snapshot state onto a freshly instantiated instance:
    /// the image copied whole, the globals written. A layout that does
    /// not match the instance's is refused by name.
    fn applySnapshotToFresh(self: *InstancePool, store: *vm.Store, inst: *vm.Instance) !void {
        if (self.snapshot.memoryImage()) |image| {
            if (inst.mem_addrs.len == 0) return error.SnapshotLayoutMismatch;
            const mem = &store.mems.items[inst.mem_addrs[0]];
            if (mem.data.len != image.len) return error.SnapshotLayoutMismatch;
            @memcpy(mem.data, image);
            mem.dirty_bitset.clear();
        }
        if (self.snapshot.globals.len > 0 and self.snapshot.globals.len != inst.global_addrs.len) return error.SnapshotLayoutMismatch;
        const globals_len = @min(inst.global_addrs.len, self.snapshot.globals.len);
        for (inst.global_addrs[0..globals_len], 0..) |addr, i| {
            store.globals.items[addr].value = self.snapshot.globals[i];
        }
    }

    /// Acquires a warm store: a store holding an instance of the
    /// pool's module, pre-initialized to the snapshot state. Idle
    /// stores are reset before being handed out again; stores are
    /// created lazily up to the init count (beyond it, PoolEmpty).
    pub fn acquire(self: *InstancePool) !*vm.Store {
        const module = self.module orelse return error.PoolNotConfigured;
        const linker = self.linker orelse return error.PoolNotConfigured;

        self.mutex.lock();
        const idle = if (self.warm_stores.items.len > 0) self.warm_stores.pop() else null;
        const total = self.warm_stores.items.len + self.checked_out_stores.items.len;
        self.mutex.unlock();

        if (idle) |w| {
            try self.resetInstanceState(w.store, w.instance);
            self.mutex.lock();
            defer self.mutex.unlock();
            try self.checked_out_stores.append(self.allocator, w);
            return w.store;
        }
        if (total >= self.warm_capacity) return error.PoolEmpty;

        const store = try self.allocator.create(vm.Store);
        errdefer self.allocator.destroy(store);
        store.* = vm.Store.init(self.allocator);
        errdefer store.deinit();
        const inst = try vm.instantiate(self.allocator, store, module, linker);
        errdefer inst.deinit();
        try self.applySnapshotToFresh(store, inst);

        self.mutex.lock();
        defer self.mutex.unlock();
        try self.checked_out_stores.append(self.allocator, .{ .store = store, .instance = inst });
        return store;
    }

    /// Returns a warm store to the pool (reset on the next acquire, not here) and
    /// runs the attached compactor's check, if any; a foreign store is error.StoreNotFromPool.
    pub fn release(self: *InstancePool, store: *vm.Store) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.checked_out_stores.items, 0..) |w, i| {
            if (w.store == store) {
                _ = self.checked_out_stores.swapRemove(i);
                try self.warm_stores.append(self.allocator, w);
                if (self.compactor) |c| try c.onPoolRelease(self);
                return;
            }
        }
        return error.StoreNotFromPool;
    }

    pub fn deinit(self: *InstancePool) void {
        self.mutex.lock();
        // Warm stores are torn down whether idle or still checked out:
        // the pool created them and owns them end to end.
        for (self.warm_stores.items) |w| {
            w.instance.deinit();
            w.store.deinit();
            self.allocator.destroy(w.store);
        }
        self.warm_stores.deinit(self.allocator);
        for (self.checked_out_stores.items) |w| {
            w.instance.deinit();
            w.store.deinit();
            self.allocator.destroy(w.store);
        }
        self.checked_out_stores.deinit(self.allocator);
        for (self.available.items) |inst| {
            inst.deinit();
        }
        self.available.deinit(self.allocator);
        for (self.replicas.items) |*rep| {
            rep.deinit();
        }
        self.replicas.deinit(self.allocator);
        self.warm_replica_indices.deinit(self.allocator);
        var lazy_it = self.lazy_slot_pages.valueIterator();
        while (lazy_it.next()) |pages| {
            if (builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) {
                for (pages.items) |entry| self.allocator.free(entry.page_ptr[0..LAZY_OS_PAGE_SIZE]);
            }
            pages.deinit(self.allocator);
        }
        self.lazy_slot_pages.deinit(self.allocator);
        self.lazy_arena.deinit(self.allocator);
        self.slots.deinit(self.allocator);
        self.free_slot_ids.deinit(self.allocator);
        self.mutex.unlock();
        self.allocator.destroy(self);
    }
};
