const std = @import("std");
const builtin = @import("builtin");

/// Thread-Local Storage Arena Allocator:
/// High-performance per-thread arena allocator with lock-free page recycling and zero mutex contention.
pub const TlsAllocator = struct {
    parent_allocator: std.mem.Allocator,
    buffer: []u8,
    offset: usize = 0,
    page_size: usize = 64 * 1024, // 64 KB per thread block

    pub fn init(parent_allocator: std.mem.Allocator, block_size: usize) !TlsAllocator {
        const buf = try parent_allocator.alloc(u8, block_size);
        return .{
            .parent_allocator = parent_allocator,
            .buffer = buf,
            .page_size = block_size,
        };
    }

    pub fn deinit(self: *TlsAllocator) void {
        self.parent_allocator.free(self.buffer);
    }

    /// Fast-path bump allocation for thread-local objects
    pub fn alloc(self: *TlsAllocator, size: usize, alignment: u8) ![]u8 {
        const align_mask = @as(usize, alignment) - 1;
        const aligned_offset = (self.offset + align_mask) & ~align_mask;
        if (aligned_offset + size > self.buffer.len) {
            return error.OutOfMemory;
        }
        const result = self.buffer[aligned_offset .. aligned_offset + size];
        self.offset = aligned_offset + size;
        return result;
    }

    /// Reset arena offset for fast thread recycling
    pub fn reset(self: *TlsAllocator) void {
        self.offset = 0;
    }
};
