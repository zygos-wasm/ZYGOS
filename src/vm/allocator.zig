const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const wasm_decls = if (builtin.cpu.arch.isWasm()) struct {
    extern var __heap_base: u8;
} else struct {};

pub const FreestandingMinimalAllocator = struct {
    var fba: std.heap.FixedBufferAllocator = undefined;
    var initialized: u8 = 0;
    var init_lock = std.atomic.Value(u8).init(0);
    var alloc_lock = std.atomic.Value(u8).init(0);

    const fallback_size = if (builtin.cpu.arch.isWasm()) 4096 else 2 * 1024 * 1024;
    var fallback_buf: [fallback_size]u8 align(16) = undefined;

    pub const SpinLockAllocator = struct {
        pub fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            _ = ctx;
            while (alloc_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
                std.atomic.spinLoopHint();
            }
            defer alloc_lock.store(0, .release);

            return fba.allocator().vtable.alloc(fba.allocator().ptr, len, alignment, ret_addr);
        }

        pub fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            _ = ctx;
            while (alloc_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
                std.atomic.spinLoopHint();
            }
            defer alloc_lock.store(0, .release);

            return fba.allocator().vtable.resize(fba.allocator().ptr, buf, alignment, new_len, ret_addr);
        }

        pub fn remap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            _ = ctx;
            while (alloc_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
                std.atomic.spinLoopHint();
            }
            defer alloc_lock.store(0, .release);

            return fba.allocator().vtable.remap(fba.allocator().ptr, buf, alignment, new_len, ret_addr);
        }

        pub fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            _ = ctx;
            while (alloc_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
                std.atomic.spinLoopHint();
            }
            defer alloc_lock.store(0, .release);

            fba.allocator().vtable.free(fba.allocator().ptr, buf, alignment, ret_addr);
        }

        pub const vtable = std.mem.Allocator.VTable{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        };
    };

    pub fn getAllocator() std.mem.Allocator {
        if (@atomicLoad(u8, &initialized, .acquire) == 0) {
            while (init_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
                std.atomic.spinLoopHint();
            }
            defer init_lock.store(0, .release);

            if (initialized == 0) {
                if (comptime !builtin.cpu.arch.isWasm()) {
                    fba = std.heap.FixedBufferAllocator.init(&fallback_buf);
                } else {
                    const heap_start = @intFromPtr(&wasm_decls.__heap_base);
                    const pages = @wasmMemorySize(0);
                    const limit = @as(usize, pages) * 65536;
                    const aligned_start = std.mem.alignForward(usize, heap_start, 16);
                    if (aligned_start < limit) {
                        const len = limit - aligned_start;
                        const ptr = @as([*]u8, @ptrFromInt(aligned_start));
                        fba = std.heap.FixedBufferAllocator.init(ptr[0..len]);
                    } else {
                        fba = std.heap.FixedBufferAllocator.init(&fallback_buf);
                    }
                }
                @atomicStore(u8, &initialized, 1, .release);
            }
        }
        return .{
            .ptr = @ptrCast(&initialized),
            .vtable = &SpinLockAllocator.vtable,
        };
    }
};

pub const is_minimal_profile = @hasDecl(build_options, "wasm_freestanding_minimal") and build_options.wasm_freestanding_minimal;

pub fn getMinimalAllocator() std.mem.Allocator {
    return FreestandingMinimalAllocator.getAllocator();
}

pub fn getDefaultAllocator() std.mem.Allocator {
    if (is_minimal_profile) {
        return getMinimalAllocator();
    }
    return std.heap.page_allocator;
}

pub const QuotaAllocator = struct {
    parent_allocator: std.mem.Allocator,
    max_memory: std.atomic.Value(usize),
    allocated_memory: std.atomic.Value(usize),

    pub const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    pub fn init(parent: std.mem.Allocator, max_mem: usize) QuotaAllocator {
        return .{
            .parent_allocator = parent,
            .max_memory = std.atomic.Value(usize).init(max_mem),
            .allocated_memory = std.atomic.Value(usize).init(0),
        };
    }

    pub fn allocator(self: *QuotaAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    pub fn setMaxMemory(self: *QuotaAllocator, limit: usize) void {
        self.max_memory.store(limit, .release);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *QuotaAllocator = @ptrCast(@alignCast(ctx));

        var current = self.allocated_memory.load(.acquire);
        const max_mem = self.max_memory.load(.acquire);
        while (true) {
            const next = std.math.add(usize, current, len) catch return null;
            if (next > max_mem) {
                return null;
            }
            current = self.allocated_memory.cmpxchgWeak(current, next, .release, .acquire) orelse break;
        }

        const result = self.parent_allocator.vtable.alloc(self.parent_allocator.ptr, len, alignment, ret_addr) orelse {
            _ = self.allocated_memory.fetchSub(len, .monotonic);
            return null;
        };
        return result;
    }

    fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *QuotaAllocator = @ptrCast(@alignCast(ctx));
        const max_mem = self.max_memory.load(.acquire);

        if (new_len > buf.len) {
            const diff = new_len - buf.len;
            var current = self.allocated_memory.load(.acquire);
            while (true) {
                const next = std.math.add(usize, current, diff) catch return false;
                if (next > max_mem) {
                    return false;
                }
                current = self.allocated_memory.cmpxchgWeak(current, next, .release, .acquire) orelse break;
            }
            if (self.parent_allocator.vtable.resize(self.parent_allocator.ptr, buf, alignment, new_len, ret_addr)) {
                return true;
            } else {
                _ = self.allocated_memory.fetchSub(diff, .monotonic);
                return false;
            }
        } else {
            const diff = buf.len - new_len;
            if (self.parent_allocator.vtable.resize(self.parent_allocator.ptr, buf, alignment, new_len, ret_addr)) {
                _ = self.allocated_memory.fetchSub(diff, .monotonic);
                return true;
            }
        }
        return false;
    }

    fn remap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *QuotaAllocator = @ptrCast(@alignCast(ctx));
        const max_mem = self.max_memory.load(.acquire);

        if (new_len > buf.len) {
            const diff = new_len - buf.len;
            var current = self.allocated_memory.load(.acquire);
            while (true) {
                const next = std.math.add(usize, current, diff) catch return null;
                if (next > max_mem) {
                    return null;
                }
                current = self.allocated_memory.cmpxchgWeak(current, next, .release, .acquire) orelse break;
            }
            const result = self.parent_allocator.vtable.remap(self.parent_allocator.ptr, buf, alignment, new_len, ret_addr) orelse {
                _ = self.allocated_memory.fetchSub(diff, .monotonic);
                return null;
            };
            return result;
        } else {
            const diff = buf.len - new_len;
            const result = self.parent_allocator.vtable.remap(self.parent_allocator.ptr, buf, alignment, new_len, ret_addr) orelse return null;
            _ = self.allocated_memory.fetchSub(diff, .monotonic);
            return result;
        }
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *QuotaAllocator = @ptrCast(@alignCast(ctx));
        const len = buf.len;
        self.parent_allocator.vtable.free(self.parent_allocator.ptr, buf, alignment, ret_addr);
        _ = self.allocated_memory.fetchSub(len, .monotonic);
    }
};
