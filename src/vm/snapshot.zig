const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../vm.zig");
const types = @import("../types.zig");
const virtual_mem_cow = @import("virtual_mem_cow.zig");

pub const Snapshot = struct {
    allocator: std.mem.Allocator,
    memory_backing: ?*anyopaque = null,
    baseline_view: ?[]const u8 = null,
    owns_baseline_alloc: bool = false,
    globals: []types.Value,
    cow_manager: virtual_mem_cow.CowMemoryManager,
    cow_snapshot: ?virtual_mem_cow.CowSnapshot = null,

    const INCREMENTAL_DIRTY_PAGE_THRESHOLD: usize = 16;

    pub fn create(allocator: std.mem.Allocator, store: *vm.Store, instance: *vm.Instance) !*Snapshot {
        const self = try allocator.create(Snapshot);
        errdefer allocator.destroy(self);

        var backing: ?*anyopaque = null;
        var baseline_view: ?[]const u8 = null;
        var owns_baseline_alloc = false;
        var cow_mgr = virtual_mem_cow.CowMemoryManager.init(allocator);
        var cow_snap: ?virtual_mem_cow.CowSnapshot = null;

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
                var cs = try cow_mgr.createSnapshot(page_count);
                errdefer cs.deinit();
                @memcpy(cs.base_ptr[0..mem.data.len], mem.data);
                if (cs.size > mem.data.len) {
                    @memset(cs.base_ptr[mem.data.len..cs.size], 0);
                }
                cow_snap = cs;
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
        };
        return self;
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

    pub fn init(allocator: std.mem.Allocator, snap: *const Snapshot, count: usize) !*InstancePool {
        const self = try allocator.create(InstancePool);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .snapshot = snap,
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

    pub fn acquire(self: *InstancePool, store: *vm.Store) !*vm.Instance {
        self.mutex.lock();
        const inst = if (self.available.items.len > 0) self.available.pop().? else null;
        self.mutex.unlock();

        if (inst) |pooled_inst| {
            if (pooled_inst.mem_addrs.len > 0 and pooled_inst.mem_addrs[0] < store.mems.items.len) {
                const mem = &store.mems.items[pooled_inst.mem_addrs[0]];
                try self.snapshot.restoreMemoryFromCow(mem);
            }

            const globals_len = @min(pooled_inst.global_addrs.len, self.snapshot.globals.len);
            for (pooled_inst.global_addrs[0..globals_len], 0..) |addr, i| {
                store.globals.items[addr].value = self.snapshot.globals[i];
            }

            if (store.wasi_ctx) |ctx_ptr| {
                if (store.wasi_version == 2) {
                    const Preview2Context = @import("../wasi/preview2.zig").Preview2Context;
                    const ctx = @as(*Preview2Context, @ptrCast(@alignCast(ctx_ptr)));
                    ctx.resources.clearDynamicResources();
                }
            }

            return pooled_inst;
        }
        return error.PoolEmpty;
    }

    pub fn release(self: *InstancePool, inst: *vm.Instance) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.available.append(self.allocator, inst);
    }

    pub fn deinit(self: *InstancePool) void {
        self.mutex.lock();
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

/// Deterministic Full-State VM Checkpoint (Version + Linear Memory + Globals + Tables + Call Frames + BLAKE3).
pub const FullStateCheckpoint = struct {
    pub const MAGIC: [8]u8 = "ZYGOSCKP".*;
    pub const FORMAT_VERSION: u32 = 1;
    const Blake3 = std.crypto.hash.Blake3;

    pub fn verifyIntegrity(bytes: []const u8) ![32]u8 {
        if (bytes.len < 48 or !std.mem.eql(u8, bytes[0..8], &MAGIC)) return error.InvalidCheckpointFormat;
        if (std.mem.readInt(u32, bytes[8..12], .little) != FORMAT_VERSION) return error.UnsupportedCheckpointVersion;
        var actual: [32]u8 = undefined;
        Blake3.hash(bytes[0 .. bytes.len - 32], &actual, .{});
        if (!std.mem.eql(u8, &actual, bytes[bytes.len - 32 ..][0..32])) return error.CheckpointIntegrityMismatch;
        return actual;
    }

    fn normalizeFuncAddr(inst: *const vm.Instance, func_addr: u32) u32 {
        for (inst.func_addrs, 0..) |addr, idx| if (addr == func_addr) return @intCast(idx);
        return std.math.maxInt(u32);
    }

    fn writeValue(w: *std.Io.Writer, inst: *const vm.Instance, val: types.Value) !void {
        const tag: u8 = switch (val) {
            .i32 => 0,
            .i64 => 1,
            .f32 => 2,
            .f64 => 3,
            .v128 => 4,
            .funcref => 5,
            .externref => 6,
            .i31ref => 7,
            else => 8,
        };
        try w.writeByte(tag);
        switch (val) {
            .i32 => |v| try w.writeInt(i32, v, .little),
            .i64 => |v| try w.writeInt(i64, v, .little),
            .f32 => |v| try w.writeInt(u32, @bitCast(v), .little),
            .f64 => |v| try w.writeInt(u64, @bitCast(v), .little),
            .v128 => |v| try w.writeInt(u128, v, .little),
            .funcref => |a| try w.writeInt(u32, if (a) |x| normalizeFuncAddr(inst, x) else std.math.maxInt(u32), .little),
            .externref => |idx| try w.writeInt(u32, idx orelse std.math.maxInt(u32), .little),
            .i31ref => |v| try w.writeInt(u32, v, .little),
            else => try w.writeInt(u32, 0, .little),
        }
    }

    fn readValue(r: *std.Io.Reader, inst: *const vm.Instance) !types.Value {
        return switch (try r.takeByte()) {
            0 => .{ .i32 = try r.takeInt(i32, .little) },
            1 => .{ .i64 = try r.takeInt(i64, .little) },
            2 => .{ .f32 = @bitCast(try r.takeInt(u32, .little)) },
            3 => .{ .f64 = @bitCast(try r.takeInt(u64, .little)) },
            4 => .{ .v128 = try r.takeInt(u128, .little) },
            5 => blk: {
                const idx = try r.takeInt(u32, .little);
                break :blk .{ .funcref = if (idx < inst.func_addrs.len) inst.func_addrs[idx] else null };
            },
            6 => blk: {
                const idx = try r.takeInt(u32, .little);
                break :blk .{ .externref = if (idx == std.math.maxInt(u32)) null else idx };
            },
            7 => .{ .i31ref = @truncate(try r.takeInt(u32, .little)) },
            8 => blk: {
                _ = try r.takeInt(u32, .little);
                break :blk .{ .anyref = null };
            },
            else => error.InvalidCheckpointFormat,
        };
    }

    pub fn capture(allocator: std.mem.Allocator, store: *const vm.Store, inst: *const vm.Instance, opt_interp: ?*const vm.Interpreter) ![]u8 {
        const interp = opt_interp orelse store.suspended_interpreter;
        var aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        const w = &aw.writer;

        try w.writeAll(&MAGIC);
        try w.writeInt(u32, FORMAT_VERSION, .little);
        try w.writeInt(u32, @intFromBool(interp != null), .little);

        try w.writeInt(u32, @intCast(inst.mem_addrs.len), .little);
        for (inst.mem_addrs) |m_addr| {
            const mem = &store.mems.items[m_addr];
            const flags: u8 = @as(u8, @intFromBool(mem.limits.max != null)) | (@as(u8, @intFromBool(mem.limits.is_64)) << 1) | (@as(u8, @intFromBool(mem.limits.shared)) << 2);
            try w.writeByte(flags);
            try w.writeInt(u32, mem.limits.min, .little);
            try w.writeInt(u32, mem.limits.max orelse 0, .little);
            try w.writeInt(u64, mem.data.len, .little);
            try w.writeAll(mem.data);
        }

        try w.writeInt(u32, @intCast(inst.global_addrs.len), .little);
        for (inst.global_addrs) |g_addr| {
            const g = store.globals.items[g_addr];
            try w.writeAll(&.{ @backingInt(g.val_type), @intFromBool(g.mutable) });
            try writeValue(w, inst, g.value);
        }

        try w.writeInt(u32, @intCast(inst.table_addrs.len), .little);
        for (inst.table_addrs) |t_addr| {
            const tab = &store.tables.items[t_addr];
            try w.writeByte(@backingInt(tab.ref_type));
            try w.writeInt(u32, tab.limits.min, .little);
            try w.writeInt(u32, @intCast(tab.elements.len), .little);
            for (tab.elements) |elem| {
                try w.writeByte(@intFromBool(elem != null));
                try w.writeInt(u32, if (elem) |f_addr| normalizeFuncAddr(inst, f_addr) else 0, .little);
            }
        }

        try w.writeByte(@intFromBool(store.fuel != null));
        try w.writeInt(u64, store.fuel orelse 0, .little);
        try w.writeInt(u64, store.epoch, .little);
        try w.writeInt(u64, store.epoch_deadline, .little);
        try w.writeInt(u64, store.call_stack_depth, .little);

        if (interp) |ip| {
            try w.writeAll(&.{ 1, @intFromBool(ip.is_suspended) });
            try w.writeInt(u64, ip.current_pc, .little);
            try w.writeInt(u64, ip.suspended_pc, .little);
            try w.writeInt(u64, ip.suspended_results_len, .little);
            try w.writeInt(u64, ip.suspended_epoch, .little);
            try w.writeInt(u32, normalizeFuncAddr(inst, ip.func_addr), .little);
            try w.writeInt(u32, @intCast(ip.stack.values.items.len), .little);
            for (ip.stack.values.items) |sv| try writeValue(w, inst, sv);
            try w.writeInt(u32, @intCast(ip.frame_stack.frames.items.len), .little);
            for (ip.frame_stack.frames.items) |fr| {
                try w.writeInt(u64, fr.pc, .little);
                try w.writeInt(u32, normalizeFuncAddr(inst, fr.func_addr), .little);
                try w.writeInt(u32, @intCast(fr.locals.len), .little);
                for (fr.locals) |lv| try writeValue(w, inst, lv);
            }
            try w.writeInt(u32, @intCast(ip.control_frames.items.len), .little);
            for (ip.control_frames.items) |cf| {
                try w.writeInt(u64, cf.pc, .little);
                try w.writeByte(cf.opcode);
                try w.writeInt(u64, cf.stack_size, .little);
                try w.writeInt(u32, cf.arity, .little);
                try w.writeInt(u64, cf.try_pc, .little);
            }
        } else try w.writeByte(0);

        var digest: [32]u8 = undefined;
        Blake3.hash(aw.written(), &digest, .{});
        try w.writeAll(&digest);
        return try aw.toOwnedSlice();
    }

    pub fn restore(allocator: std.mem.Allocator, bytes: []const u8, store: *vm.Store, inst: *vm.Instance, opt_interp: ?*vm.Interpreter) !void {
        _ = try verifyIntegrity(bytes);
        var r = std.Io.Reader.fixed(bytes[16 .. bytes.len - 32]);

        if ((try r.takeInt(u32, .little)) != inst.mem_addrs.len) return error.CheckpointLayoutMismatch;
        for (inst.mem_addrs) |m_addr| {
            _ = try r.take(9);
            const data_len: usize = @intCast(try r.takeInt(u64, .little));
            const mem = &store.mems.items[m_addr];
            if (mem.data.len != data_len) return error.CheckpointMemorySizeMismatch;
            @memcpy(mem.data, try r.take(data_len));
            mem.dirty_bitset.clear();
        }

        if ((try r.takeInt(u32, .little)) != inst.global_addrs.len) return error.CheckpointLayoutMismatch;
        for (inst.global_addrs) |g_addr| {
            _ = try r.take(2);
            store.globals.items[g_addr].value = try readValue(&r, inst);
        }

        if ((try r.takeInt(u32, .little)) != inst.table_addrs.len) return error.CheckpointLayoutMismatch;
        for (inst.table_addrs) |t_addr| {
            _ = try r.take(5);
            const elem_cnt = try r.takeInt(u32, .little);
            const tab = &store.tables.items[t_addr];
            if (elem_cnt != tab.elements.len) return error.CheckpointLayoutMismatch;
            for (tab.elements) |*elem| {
                const present = try r.takeByte();
                const f_idx = try r.takeInt(u32, .little);
                elem.* = if (present != 0 and f_idx < inst.func_addrs.len) inst.func_addrs[f_idx] else null;
            }
        }

        const has_fuel = try r.takeByte();
        const fuel_val = try r.takeInt(u64, .little);
        store.fuel = if (has_fuel != 0) @intCast(fuel_val) else null;
        store.epoch = try r.takeInt(u64, .little);
        store.epoch_deadline = try r.takeInt(u64, .little);
        store.call_stack_depth = @intCast(try r.takeInt(u64, .little));

        if ((try r.takeByte()) != 0) {
            const is_susp = (try r.takeByte()) != 0;
            const cur_pc = try r.takeInt(u64, .little);
            const susp_pc = try r.takeInt(u64, .little);
            const susp_res_len = try r.takeInt(u64, .little);
            const susp_epoch = try r.takeInt(u64, .little);
            const f_idx = try r.takeInt(u32, .little);

            const stack_cnt = try r.takeInt(u32, .little);
            var r_stack: std.ArrayList(types.Value) = .empty;
            defer r_stack.deinit(allocator);
            for (0..stack_cnt) |_| try r_stack.append(allocator, try readValue(&r, inst));

            const target_ip = opt_interp orelse store.suspended_interpreter;
            const frame_alloc = if (target_ip) |ip| ip.allocator else allocator;
            const frame_cnt = try r.takeInt(u32, .little);
            var r_frames: std.ArrayList(vm.Frame) = .empty;
            var moved_frames = false;
            defer if (!moved_frames) {
                for (r_frames.items) |f| frame_alloc.free(f.locals);
                r_frames.deinit(frame_alloc);
            };
            for (0..frame_cnt) |_| {
                const f_pc = try r.takeInt(u64, .little);
                const fr_fidx = try r.takeInt(u32, .little);
                const locals = try frame_alloc.alloc(types.Value, try r.takeInt(u32, .little));
                errdefer frame_alloc.free(locals);
                for (locals) |*lv| lv.* = try readValue(&r, inst);
                try r_frames.append(frame_alloc, .{
                    .module_instance = inst,
                    .locals = locals,
                    .pc = @intCast(f_pc),
                    .func_addr = if (fr_fidx < inst.func_addrs.len) inst.func_addrs[fr_fidx] else 0,
                });
            }

            const cf_cnt = try r.takeInt(u32, .little);
            var r_cfs: std.ArrayList(vm.RuntimeControlFrame) = .empty;
            defer r_cfs.deinit(allocator);
            for (0..cf_cnt) |_| {
                try r_cfs.append(allocator, .{
                    .pc = @intCast(try r.takeInt(u64, .little)),
                    .opcode = try r.takeByte(),
                    .stack_size = @intCast(try r.takeInt(u64, .little)),
                    .arity = try r.takeInt(u32, .little),
                    .try_pc = @intCast(try r.takeInt(u64, .little)),
                });
            }

            if (target_ip) |ip| {
                ip.current_pc = @intCast(cur_pc);
                ip.is_suspended = is_susp;
                ip.suspended_pc = @intCast(susp_pc);
                ip.suspended_results_len = @intCast(susp_res_len);
                ip.suspended_epoch = susp_epoch;
                if (f_idx < inst.func_addrs.len) ip.func_addr = inst.func_addrs[f_idx];
                ip.stack.values.clearRetainingCapacity();
                try ip.stack.values.appendSlice(ip.allocator, r_stack.items);
                for (ip.frame_stack.frames.items) |*old_f| ip.allocator.free(old_f.locals);
                ip.frame_stack.frames.deinit(ip.allocator);
                ip.frame_stack.frames = r_frames;
                moved_frames = true;
                ip.control_frames.clearRetainingCapacity();
                try ip.control_frames.appendSlice(ip.allocator, r_cfs.items);
            }
        }
    }
};
