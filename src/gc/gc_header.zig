const std = @import("std");
const atomic64 = @import("../sync/atomic64.zig");

pub const GcMarkColor = enum(u2) {
    white = 0, // Unvisited / Candidate for collection
    grey = 1, // Visited, children pending scan
    black = 2, // Live object, all children scanned
};

/// Garbage Collection Object Header Word:
/// Exactly 64-bit packed object header for WASM 3.0 GC heap objects tracking mark colors,
/// type indexes, and object size metadata.
pub const GcObjectHeader = packed struct(u64) {
    mark_color: GcMarkColor = .white,
    is_pinned: bool = false,
    is_array: bool = false,
    type_index: u28 = 0,
    object_size: u32 = 0,

    comptime {
        std.debug.assert(@bitSizeOf(GcObjectHeader) == 64);
        std.debug.assert(@sizeOf(GcObjectHeader) == 8);
    }

    pub fn pack(color: GcMarkColor, type_index: u28, size: u32) GcObjectHeader {
        return .{
            .mark_color = color,
            .type_index = type_index,
            .object_size = size,
        };
    }

    pub fn setMarkColorAtomic(self: *align(@alignOf(u64)) GcObjectHeader, color: GcMarkColor) void {
        const word_ptr: *u64 = @ptrCast(self);
        var expected = atomic64.loadPtr(u64, word_ptr, .monotonic);
        while (true) {
            var updated: GcObjectHeader = @bitCast(expected);
            updated.mark_color = color;
            const desired: u64 = @bitCast(updated);
            if (atomic64.cmpxchgWeakPtr(u64, word_ptr, expected, desired, .acq_rel, .monotonic)) |actual| {
                expected = actual;
            } else {
                return;
            }
        }
    }

    pub fn getMarkColorAtomic(self: *align(@alignOf(u64)) const GcObjectHeader) GcMarkColor {
        const word_ptr: *const u64 = @ptrCast(self);
        const hdr: GcObjectHeader = @bitCast(atomic64.loadPtr(u64, word_ptr, .acquire));
        return hdr.mark_color;
    }

    pub fn markAsGrey(self: *align(@alignOf(u64)) GcObjectHeader) void {
        self.setMarkColorAtomic(.grey);
    }

    pub fn markAsBlack(self: *align(@alignOf(u64)) GcObjectHeader) void {
        self.setMarkColorAtomic(.black);
    }
};

test "GcObjectHeader: atomic mark color transitions" {
    var hdr align(8) = GcObjectHeader.pack(.white, 7, 128);
    try std.testing.expectEqual(GcMarkColor.white, hdr.getMarkColorAtomic());
    hdr.markAsGrey();
    try std.testing.expectEqual(GcMarkColor.grey, hdr.getMarkColorAtomic());
    hdr.markAsBlack();
    try std.testing.expectEqual(GcMarkColor.black, hdr.getMarkColorAtomic());
    try std.testing.expectEqual(@as(u28, 7), hdr.type_index);
    try std.testing.expectEqual(@as(u32, 128), hdr.object_size);
}
