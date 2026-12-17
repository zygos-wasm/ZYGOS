const std = @import("std");
const builtin = @import("builtin");

pub const MemoryRegion = struct {
    base: usize,
    size: usize,
};

pub const OldBufferNode = struct {
    ptr: [*]MemoryRegion,
    cap: usize,
    next: ?*OldBufferNode,
};

pub const LockFreeRegionTable = struct {
    ptr: std.atomic.Value(?[*]MemoryRegion) = std.atomic.Value(?[*]MemoryRegion).init(null),
    cap: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    mutex: std.atomic.Mutex = .unlocked,
    old_buffers: ?*OldBufferNode = null,

    fn regionAllocator() std.mem.Allocator {
        return if (comptime builtin.os.tag == .freestanding)
            @import("allocator.zig").getDefaultAllocator()
        else
            std.heap.c_allocator;
    }

    fn lock(self: *LockFreeRegionTable) void {
        while (!self.mutex.tryLock()) {
            if (comptime builtin.os.tag != .freestanding) {
                std.Thread.yield() catch {};
            }
        }
    }

    pub fn register(self: *LockFreeRegionTable, base: usize, size: usize) void {
        if (size == 0) return;
        self.lock();
        defer self.mutex.unlock();

        const count = self.count.load(.acquire);
        var cap = self.cap.load(.acquire);
        var current_ptr = self.ptr.load(.acquire);

        if (current_ptr) |p| {
            var idx: usize = 0;
            while (idx < count) : (idx += 1) {
                if (p[idx].base == base) {
                    p[idx].size = size;
                    return;
                }
            }
        }

        if (current_ptr == null or count >= cap) {
            const allocator = regionAllocator();
            const new_cap = if (cap == 0) 128 else cap * 2;
            const new_ptr = allocator.alloc(MemoryRegion, new_cap) catch return;

            if (current_ptr) |old_ptr| {
                @memcpy(new_ptr[0..count], old_ptr[0..count]);
                if (allocator.create(OldBufferNode)) |node| {
                    node.* = .{ .ptr = old_ptr, .cap = cap, .next = self.old_buffers };
                    self.old_buffers = node;
                } else |_| {
                    self.ptr.store(new_ptr.ptr, .release);
                    self.cap.store(new_cap, .release);
                    return;
                }
            }
            current_ptr = new_ptr.ptr;
            self.ptr.store(new_ptr.ptr, .release);
            self.cap.store(new_cap, .release);
            cap = new_cap;
        }

        var i: usize = count;
        while (i > 0 and current_ptr.?[i - 1].base > base) : (i -= 1) {
            current_ptr.?[i] = current_ptr.?[i - 1];
        }
        current_ptr.?[i] = .{ .base = base, .size = size };
        self.count.store(count + 1, .release);
    }

    pub fn unregister(self: *LockFreeRegionTable, base: usize) void {
        self.lock();
        defer self.mutex.unlock();

        const count = self.count.load(.acquire);
        const current_ptr = self.ptr.load(.acquire) orelse return;
        var i: usize = 0;
        var found = false;
        while (i < count) : (i += 1) {
            if (current_ptr[i].base == base) {
                found = true;
                break;
            }
        }
        if (found) {
            while (i < count - 1) : (i += 1) {
                current_ptr[i] = current_ptr[i + 1];
            }
            current_ptr[count - 1] = .{ .base = 0, .size = 0 };
            self.count.store(count - 1, .release);
        }
    }

    pub fn update(self: *LockFreeRegionTable, base: usize, new_size: usize) void {
        self.lock();
        defer self.mutex.unlock();

        const count = self.count.load(.acquire);
        const current_ptr = self.ptr.load(.acquire) orelse return;
        for (current_ptr[0..count]) |*region| {
            if (region.base == base) {
                region.size = new_size;
                break;
            }
        }
    }

    pub fn contains(self: *const LockFreeRegionTable, addr: usize) bool {
        const count = self.count.load(.acquire);
        if (count == 0) return false;
        const current_ptr = self.ptr.load(.acquire) orelse return false;

        var low: usize = 0;
        var high: usize = count;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const region = current_ptr[mid];
            if (addr >= region.base and (addr - region.base) < region.size) {
                return true;
            } else if (addr < region.base) {
                high = mid;
            } else {
                low = mid + 1;
            }
        }
        return false;
    }

    /// End (exclusive) of the region containing addr, or null when addr
    /// is outside every registered region.
    pub fn containingEnd(self: *const LockFreeRegionTable, addr: usize) ?usize {
        const count = self.count.load(.acquire);
        if (count == 0) return null;
        const current_ptr = self.ptr.load(.acquire) orelse return null;

        var low: usize = 0;
        var high: usize = count;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const region = current_ptr[mid];
            if (addr >= region.base and (addr - region.base) < region.size) {
                return region.base + region.size;
            } else if (addr < region.base) {
                high = mid;
            } else {
                low = mid + 1;
            }
        }
        return null;
    }

    pub fn sizeOf(self: *const LockFreeRegionTable, base: usize) ?usize {
        const count = self.count.load(.acquire);
        if (count == 0) return null;
        const current_ptr = self.ptr.load(.acquire) orelse return null;
        for (current_ptr[0..count]) |region| {
            if (region.base == base) return region.size;
        }
        return null;
    }

    pub fn deinit(self: *LockFreeRegionTable) void {
        self.lock();
        defer self.mutex.unlock();

        const allocator = regionAllocator();
        const cap = self.cap.load(.acquire);
        if (self.ptr.load(.acquire)) |p| {
            allocator.free(p[0..cap]);
            self.ptr.store(null, .release);
            self.cap.store(0, .release);
            self.count.store(0, .release);
        }
        var curr = self.old_buffers;
        while (curr) |node| {
            const next = node.next;
            allocator.free(node.ptr[0..node.cap]);
            allocator.destroy(node);
            curr = next;
        }
        self.old_buffers = null;
    }
};
