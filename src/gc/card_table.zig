const std = @import("std");

var global_card_table: std.atomic.Value(?*CardTable) = std.atomic.Value(?*CardTable).init(null);

pub fn setGlobalCardTable(ct: ?*CardTable) void {
    global_card_table.store(ct, .release);
}

pub fn getGlobalCardTable() ?*CardTable {
    return global_card_table.load(.acquire);
}

/// Generational GC Card Table Substrate:
/// Tracks dirty memory regions in the old generation heap to optimize minor GC collection pause times.
pub const CardTable = struct {
    cards: []u8,
    heap_base: usize,
    heap_size: usize,
    allocator: std.mem.Allocator,

    pub const CARD_SHIFT: u5 = 9; // 512 bytes per card
    pub const CARD_SIZE: usize = 1 << CARD_SHIFT;
    pub const CARD_DIRTY: u8 = 0x01;
    pub const CARD_CLEAN: u8 = 0x00;

    pub fn init(allocator: std.mem.Allocator, heap_base: usize, heap_size: usize) !CardTable {
        const num_cards: usize = if (heap_size == 0) 0 else ((heap_size - 1) >> CARD_SHIFT) + 1;
        const cards = try allocator.alloc(u8, num_cards);
        @memset(cards, CARD_CLEAN);
        return .{
            .cards = cards,
            .heap_base = heap_base,
            .heap_size = heap_size,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *CardTable) void {
        if (getGlobalCardTable() == self) {
            setGlobalCardTable(null);
        }
        if (self.cards.len > 0) {
            self.allocator.free(self.cards);
            self.cards = &.{};
        }
        self.heap_size = 0;
    }

    fn cardIndexFor(self: *const CardTable, obj_ptr: usize) ?usize {
        if (obj_ptr < self.heap_base) return null;
        const offset = obj_ptr - self.heap_base;
        if (offset >= self.heap_size) return null;
        const card_idx = offset >> CARD_SHIFT;
        if (card_idx >= self.cards.len) return null;
        return card_idx;
    }

    /// Marks the card corresponding to a modified heap address as dirty atomically
    pub fn markDirty(self: *CardTable, obj_ptr: usize) void {
        const card_idx = self.cardIndexFor(obj_ptr) orelse return;
        @atomicStore(u8, &self.cards[card_idx], CARD_DIRTY, .release);
    }

    pub fn markCard(self: *CardTable, obj_ptr: usize) void {
        self.markDirty(obj_ptr);
    }

    pub fn isCardDirty(self: *const CardTable, obj_ptr: usize) bool {
        const card_idx = self.cardIndexFor(obj_ptr) orelse return false;
        return @atomicLoad(u8, &self.cards[card_idx], .acquire) == CARD_DIRTY;
    }

    /// Clears all dirty cards back to clean state atomically
    pub fn clear(self: *CardTable) void {
        for (self.cards) |*c| {
            @atomicStore(u8, c, CARD_CLEAN, .release);
        }
    }
};

test "CardTable: atomic mark/query/clear and overflow-safe bounds" {
    const allocator = std.testing.allocator;
    const base: usize = std.math.maxInt(usize) - 2048;
    var ct = try CardTable.init(allocator, base, 2048);
    defer ct.deinit();

    ct.markDirty(base);
    try std.testing.expect(ct.isCardDirty(base));
    try std.testing.expect(!ct.isCardDirty(base - 1));
    try std.testing.expect(!ct.isCardDirty(std.math.maxInt(usize)));

    ct.clear();
    try std.testing.expect(!ct.isCardDirty(base));
}
