const std = @import("std");

pub const CompressedPointerError = error{
    PointerUnderflow,
    PointerOverflow,
    UnalignedPointer,
};

/// 32-bit Compressed Pointer Substrate:
/// Encodes 64-bit WASM GC object heap addresses into 32-bit biased offset values relative to heap base,
/// reducing heap memory footprint by 50% on 64-bit target architectures.
/// Encoding uses +1 compressed-unit (+8 byte) bias so offset 0 never collides with NULL_COMPRESSED (0).
pub const CompressedPointer = struct {
    compressed_val: u32,

    pub const NULL_COMPRESSED: u32 = 0x00000000;
    pub const SHIFT_ALIGNMENT: u5 = 3; // 8-byte alignment shift
    pub const ALIGNMENT_BYTES: usize = 1 << SHIFT_ALIGNMENT;
    pub const NON_NULL_BIAS: usize = 1;
    // Maximum encodable offset: (maxInt(u32) - 1) << 3 = 32 GiB - 16 bytes
    pub const MAX_OFFSET: usize = (@as(usize, std.math.maxInt(u32)) - NON_NULL_BIAS) << SHIFT_ALIGNMENT;

    /// Creates a null compressed pointer representation
    pub fn nullPointer() CompressedPointer {
        return .{ .compressed_val = NULL_COMPRESSED };
    }

    /// Checks if compressed pointer represents a null reference
    pub fn isNull(self: CompressedPointer) bool {
        return self.compressed_val == NULL_COMPRESSED;
    }

    /// Encodes a raw 64-bit virtual memory address into a compressed 32-bit biased offset
    pub fn encode(heap_base: usize, raw_ptr: ?usize) CompressedPointerError!CompressedPointer {
        const ptr = raw_ptr orelse return nullPointer();
        if (ptr == 0) return nullPointer();
        if (ptr < heap_base) return error.PointerUnderflow;

        const offset = ptr - heap_base;
        if ((offset & (ALIGNMENT_BYTES - 1)) != 0) return error.UnalignedPointer;
        if (offset > MAX_OFFSET) return error.PointerOverflow;

        const shifted = offset >> SHIFT_ALIGNMENT;
        const compressed: u32 = @intCast(shifted + NON_NULL_BIAS);
        return .{ .compressed_val = compressed };
    }

    /// Decodes a 32-bit compressed biased offset back into a full 64-bit virtual address
    pub fn decode(self: CompressedPointer, heap_base: usize) ?usize {
        if (self.isNull()) return null;
        const offset = (@as(usize, self.compressed_val) - NON_NULL_BIAS) << SHIFT_ALIGNMENT;
        return std.math.add(usize, heap_base, offset) catch null;
    }

    /// Decodes a slice of compressed pointers in batch mode for GC scanning
    pub fn decodeBatch(slice: []const CompressedPointer, heap_base: usize, out_ptrs: []?usize) void {
        const count = @min(slice.len, out_ptrs.len);
        for (0..count) |i| {
            out_ptrs[i] = slice[i].decode(heap_base);
        }
    }

    /// Encodes a nullable raw pointer into a 32-bit compressed GC pointer.
    pub fn encodePtr(heap_base: usize, ptr: ?*const anyopaque) CompressedPointerError!CompressedPointer {
        const raw: ?usize = if (ptr) |p| @intFromPtr(p) else null;
        return encode(heap_base, raw);
    }

    /// Decodes a 32-bit compressed GC pointer back into a typed mutable pointer.
    pub fn decodePtr(self: CompressedPointer, comptime T: type, heap_base: usize) ?*T {
        const addr = self.decode(heap_base) orelse return null;
        return @ptrFromInt(addr);
    }

    /// Decodes a 32-bit compressed GC pointer back into a typed const pointer.
    pub fn decodeConstPtr(self: CompressedPointer, comptime T: type, heap_base: usize) ?*const T {
        const addr = self.decode(heap_base) orelse return null;
        return @ptrFromInt(addr);
    }
};

pub const CompressedGcPtr = CompressedPointer;

test "CompressedPointer: offset 0 distinct from null and bounds validation" {
    const base: usize = 0x1000_0000;
    const null_cp = try CompressedPointer.encode(base, null);
    try std.testing.expect(null_cp.isNull());
    try std.testing.expectEqual(@as(?usize, null), null_cp.decode(base));

    const zero_off_cp = try CompressedPointer.encode(base, base);
    try std.testing.expect(!zero_off_cp.isNull());
    try std.testing.expectEqual(@as(?usize, base), zero_off_cp.decode(base));

    const off8_cp = try CompressedPointer.encode(base, base + 8);
    try std.testing.expectEqual(@as(?usize, base + 8), off8_cp.decode(base));

    try std.testing.expectError(error.PointerUnderflow, CompressedPointer.encode(base, base - 8));
    try std.testing.expectError(error.UnalignedPointer, CompressedPointer.encode(base, base + 4));
    try std.testing.expectError(error.PointerOverflow, CompressedPointer.encode(base, base + (@as(usize, 1) << 35)));
}
