const std = @import("std");
const gc_statepoints = @import("gc_statepoints.zig");

pub const REGISTER_MASK_LOW_OFFSET: u32 = std.math.maxInt(u32);
pub const REGISTER_MASK_HIGH_OFFSET: u32 = std.math.maxInt(u32) - 1;
pub const DEFAULT_STACK_SLOT_MASK: u16 = 0x0001;

pub const RleEntry = struct {
    offset_delta: u32,
    gc_root_mask: u16,
    run_length: u8,
};

pub const RawStackMapEntry = struct {
    offset: u32,
    mask: u16 = DEFAULT_STACK_SLOT_MASK,
};

pub const StatepointRleHeader = struct {
    statepoint_id: u64,
    code_offset: usize,
    entry_start: usize,
    entry_count: usize,
};

pub const CompressedStatepointTable = struct {
    allocator: std.mem.Allocator,
    headers: std.ArrayList(StatepointRleHeader) = .empty,
    entries: std.ArrayList(RleEntry) = .empty,

    pub fn init(allocator: std.mem.Allocator) CompressedStatepointTable {
        return .{
            .allocator = allocator,
            .headers = .empty,
            .entries = .empty,
        };
    }

    pub fn deinit(self: *CompressedStatepointTable) void {
        self.headers.deinit(self.allocator);
        self.entries.deinit(self.allocator);
    }

    pub fn findByCodeOffset(self: *const CompressedStatepointTable, code_offset: usize) ?StatepointRleHeader {
        for (self.headers.items) |hdr| {
            if (hdr.code_offset == code_offset) return hdr;
        }
        return null;
    }

    pub fn findById(self: *const CompressedStatepointTable, id: u64) ?StatepointRleHeader {
        for (self.headers.items) |hdr| {
            if (hdr.statepoint_id == id) return hdr;
        }
        return null;
    }

    pub fn entriesFor(self: *const CompressedStatepointTable, header: StatepointRleHeader) []const RleEntry {
        const end = @min(header.entry_start + header.entry_count, self.entries.items.len);
        if (header.entry_start >= end) return &.{};
        return self.entries.items[header.entry_start..end];
    }
};

/// Run-Length Encoded StackMap Compressor:
/// Compacts JIT stackmaps using RLE compression to track GC roots in machine frames with minimal metadata overhead.
pub const StackMapRleCompressor = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) StackMapRleCompressor {
        return .{ .allocator = allocator };
    }

    /// Compresses a sequence of raw stackmap offsets using RLE.
    pub fn compressStackMap(self: StackMapRleCompressor, raw_offsets: []const u32) !std.ArrayList(RleEntry) {
        var list: std.ArrayList(RleEntry) = .empty;
        errdefer list.deinit(self.allocator);
        if (raw_offsets.len == 0) return list;

        var i: usize = 0;
        while (i < raw_offsets.len) {
            const current = raw_offsets[i];
            var count: u8 = 1;
            while (i + count < raw_offsets.len and raw_offsets[i + count] == current and count < 255) {
                count += 1;
            }
            try list.append(self.allocator, .{
                .offset_delta = current,
                .gc_root_mask = DEFAULT_STACK_SLOT_MASK,
                .run_length = count,
            });
            i += count;
        }
        return list;
    }

    /// Compresses raw stackmap entries with explicit GC root bitmasks using RLE.
    pub fn compressStackMapWithMasks(self: StackMapRleCompressor, raw_entries: []const RawStackMapEntry) !std.ArrayList(RleEntry) {
        var list: std.ArrayList(RleEntry) = .empty;
        errdefer list.deinit(self.allocator);
        if (raw_entries.len == 0) return list;

        var i: usize = 0;
        while (i < raw_entries.len) {
            const current = raw_entries[i];
            var count: u8 = 1;
            while (i + count < raw_entries.len and raw_entries[i + count].offset == current.offset and raw_entries[i + count].mask == current.mask and count < 255) {
                count += 1;
            }
            try list.append(self.allocator, .{
                .offset_delta = current.offset,
                .gc_root_mask = current.mask,
                .run_length = count,
            });
            i += count;
        }
        return list;
    }

    /// Decompresses RLE stackmap entries back to raw offset and mask pairs.
    pub fn decompressStackMap(self: StackMapRleCompressor, rle_entries: []const RleEntry) !std.ArrayList(RawStackMapEntry) {
        var list: std.ArrayList(RawStackMapEntry) = .empty;
        errdefer list.deinit(self.allocator);
        for (rle_entries) |entry| {
            var k: u8 = 0;
            while (k < entry.run_length) : (k += 1) {
                try list.append(self.allocator, .{
                    .offset = entry.offset_delta,
                    .mask = entry.gc_root_mask,
                });
            }
        }
        return list;
    }

    /// Compresses all root locations of a single GcStatepoint into RLE entries.
    pub fn compressStatepoint(self: StackMapRleCompressor, sp: *const gc_statepoints.GcStatepoint) !std.ArrayList(RleEntry) {
        var raw_entries: std.ArrayList(RawStackMapEntry) = .empty;
        defer raw_entries.deinit(self.allocator);

        var low_reg_mask: u16 = 0;
        var high_reg_mask: u16 = 0;

        for (sp.gc_roots.items) |loc| {
            switch (loc.kind) {
                .register => {
                    if (loc.index < 16) {
                        low_reg_mask |= @as(u16, 1) << @intCast(loc.index);
                    } else if (loc.index < 32) {
                        high_reg_mask |= @as(u16, 1) << @intCast(loc.index - 16);
                    }
                },
                .stack_slot => {
                    try raw_entries.append(self.allocator, .{
                        .offset = loc.index,
                        .mask = DEFAULT_STACK_SLOT_MASK,
                    });
                },
            }
        }

        if (raw_entries.items.len > 1) {
            std.mem.sort(RawStackMapEntry, raw_entries.items, {}, struct {
                fn lessThan(_: void, a: RawStackMapEntry, b: RawStackMapEntry) bool {
                    return a.offset < b.offset;
                }
            }.lessThan);
        }

        if (low_reg_mask != 0) {
            try raw_entries.append(self.allocator, .{
                .offset = REGISTER_MASK_LOW_OFFSET,
                .mask = low_reg_mask,
            });
        }
        if (high_reg_mask != 0) {
            try raw_entries.append(self.allocator, .{
                .offset = REGISTER_MASK_HIGH_OFFSET,
                .mask = high_reg_mask,
            });
        }

        return self.compressStackMapWithMasks(raw_entries.items);
    }

    /// Converts an entire GcStatepointTable into a compact RLE-compressed table.
    pub fn compressStatepointTable(self: StackMapRleCompressor, table: *const gc_statepoints.GcStatepointTable) !CompressedStatepointTable {
        var compressed = CompressedStatepointTable.init(self.allocator);
        errdefer compressed.deinit();

        for (table.statepoints.items) |*sp| {
            var sp_entries = try self.compressStatepoint(sp);
            defer sp_entries.deinit(self.allocator);

            const start = compressed.entries.items.len;
            try compressed.entries.appendSlice(self.allocator, sp_entries.items);
            try compressed.headers.append(self.allocator, .{
                .statepoint_id = sp.id,
                .code_offset = sp.code_offset,
                .entry_start = start,
                .entry_count = sp_entries.items.len,
            });
        }

        return compressed;
    }

    fn appendUniqueRoot(
        self: StackMapRleCompressor,
        out: *std.ArrayList(gc_statepoints.GcRootLocation),
        loc: gc_statepoints.GcRootLocation,
    ) !void {
        for (out.items) |existing| {
            if (existing.kind == loc.kind and existing.index == loc.index) return;
        }
        try out.append(self.allocator, loc);
    }

    /// Decompresses RLE entries directly into active GC root locations (registers and stack slots).
    pub fn collectActiveRootsFromRle(
        self: StackMapRleCompressor,
        rle_entries: []const RleEntry,
    ) !std.ArrayList(gc_statepoints.GcRootLocation) {
        var out: std.ArrayList(gc_statepoints.GcRootLocation) = .empty;
        errdefer out.deinit(self.allocator);

        for (rle_entries) |entry| {
            if (entry.run_length == 0 or entry.gc_root_mask == 0) continue;
            if (entry.offset_delta == REGISTER_MASK_LOW_OFFSET) {
                for (0..16) |bit| {
                    if ((entry.gc_root_mask & (@as(u16, 1) << @intCast(bit))) != 0) {
                        try self.appendUniqueRoot(&out, .{ .kind = .register, .index = @intCast(bit) });
                    }
                }
            } else if (entry.offset_delta == REGISTER_MASK_HIGH_OFFSET) {
                for (0..16) |bit| {
                    if ((entry.gc_root_mask & (@as(u16, 1) << @intCast(bit))) != 0) {
                        try self.appendUniqueRoot(&out, .{ .kind = .register, .index = @intCast(16 + bit) });
                    }
                }
            } else {
                for (0..16) |bit| {
                    if ((entry.gc_root_mask & (@as(u16, 1) << @intCast(bit))) != 0) {
                        const slot_offset = std.math.add(u32, entry.offset_delta, @as(u32, @intCast(bit)) * 8) catch continue;
                        try self.appendUniqueRoot(&out, .{ .kind = .stack_slot, .index = slot_offset });
                    }
                }
            }
        }

        return out;
    }
};

test "StackMapRleCompressor: RLE roundtrip and GcStatepointTable root extraction" {
    const allocator = std.testing.allocator;
    const compressor = StackMapRleCompressor.init(allocator);

    var rle = try compressor.compressStackMap(&.{ 16, 16, 16, 24 });
    defer rle.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), rle.items.len);
    try std.testing.expectEqual(@as(u8, 3), rle.items[0].run_length);

    var raw = try compressor.decompressStackMap(rle.items);
    defer raw.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4), raw.items.len);

    var table = gc_statepoints.GcStatepointTable.init(allocator);
    defer table.deinit();

    const sp = try table.recordStatepoint(42, 0x200);
    try sp.addRoot(.{ .kind = .register, .index = 0 });
    try sp.addRoot(.{ .kind = .register, .index = 19 });
    try sp.addRoot(.{ .kind = .stack_slot, .index = 16 });
    try sp.addRoot(.{ .kind = .stack_slot, .index = 32 });

    var compressed = try compressor.compressStatepointTable(&table);
    defer compressed.deinit();

    const hdr = compressed.findByCodeOffset(0x200) orelse unreachable;
    var active = try compressor.collectActiveRootsFromRle(compressed.entriesFor(hdr));
    defer active.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4), active.items.len);
}
