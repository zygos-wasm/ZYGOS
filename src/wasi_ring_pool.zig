const std = @import("std");
const builtin = @import("builtin");

/// Contiguous 100k Socket Descriptor Memory Arena for WASI Preview 2.
/// Mapped via real OS mmap (anonymous memory page mapping) for zero-copy kernel memory on POSIX,
/// and page-aligned memory pool on Windows.
pub const KernelRingBufferPool = struct {
    allocator: std.mem.Allocator,
    pool_memory: []u8 = &.{},
    max_descriptors: usize = 0,
    slot_allocated_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    is_mmapped: bool = false,

    pub fn init(allocator: std.mem.Allocator, max_descriptors: usize) !KernelRingBufferPool {
        const size = std.math.mul(usize, max_descriptors, 64) catch return error.InvalidSize;
        if (size == 0) return error.InvalidSize;

        if (comptime builtin.os.tag != .windows) {
            const mapped = std.posix.mmap(
                null,
                size,
                std.posix.PROT{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            ) catch {
                const memory = try allocator.alloc(u8, size);
                @memset(memory, 0);
                return .{
                    .allocator = allocator,
                    .pool_memory = memory,
                    .max_descriptors = max_descriptors,
                    .slot_allocated_count = std.atomic.Value(usize).init(0),
                    .is_mmapped = false,
                };
            };

            @memset(mapped, 0);
            return .{
                .allocator = allocator,
                .pool_memory = mapped,
                .max_descriptors = max_descriptors,
                .slot_allocated_count = std.atomic.Value(usize).init(0),
                .is_mmapped = true,
            };
        } else {
            const memory = try allocator.alloc(u8, size);
            @memset(memory, 0);
            return .{
                .allocator = allocator,
                .pool_memory = memory,
                .max_descriptors = max_descriptors,
                .slot_allocated_count = std.atomic.Value(usize).init(0),
                .is_mmapped = false,
            };
        }
    }

    pub fn deinit(self: *KernelRingBufferPool) void {
        if (self.pool_memory.len > 0) {
            if (self.is_mmapped) {
                if (comptime builtin.os.tag != .windows) {
                    const aligned_ptr: [*]align(std.heap.page_size_min) const u8 = @alignCast(self.pool_memory.ptr);
                    std.posix.munmap(aligned_ptr[0..self.pool_memory.len]);
                }
            } else {
                self.allocator.free(self.pool_memory);
            }
            self.pool_memory = &.{};
        }
    }

    /// Thread-safe atomic acquisition of next available socket descriptor slot
    pub fn acquireSlot(self: *KernelRingBufferPool) ?usize {
        const slot = self.slot_allocated_count.fetchAdd(1, .seq_cst);
        if (slot < self.max_descriptors) {
            return slot;
        }
        return null;
    }

    /// Fast-path zero-allocation descriptor lookup
    pub inline fn getDescriptorBuffer(self: KernelRingBufferPool, slot: usize) ?[]u8 {
        if (slot >= self.max_descriptors) return null;
        const offset = slot * 64;
        if (offset + 64 <= self.pool_memory.len) {
            return self.pool_memory[offset .. offset + 64];
        }
        return null;
    }
};
