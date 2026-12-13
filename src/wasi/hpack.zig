const std = @import("std");
const wasi_http = @import("wasi_http.zig");
const tables = @import("hpack_tables.zig");

pub const HeaderEntry = wasi_http.HeaderEntry;

pub const HuffmanNode = struct {
    left: u16 = 0,
    right: u16 = 0,
    symbol: u16 = 0xFFFF,
};

fn buildHuffmanTree() [512]HuffmanNode {
    @setEvalBranchQuota(100000);
    var tree: [512]HuffmanNode = undefined;
    for (&tree) |*n| n.* = .{};
    var next_node: u16 = 1;

    for (0..256) |sym| {
        const code = tables.HUFFMAN_CODES[sym];
        const bit_len = tables.HUFFMAN_BITS[sym];
        var curr: u16 = 0;

        var b: usize = bit_len;
        while (b > 0) {
            b -= 1;
            const bit = (code >> @intCast(b)) & 1;
            if (bit == 0) {
                if (tree[curr].left == 0) {
                    tree[curr].left = next_node;
                    next_node += 1;
                }
                curr = tree[curr].left;
            } else {
                if (tree[curr].right == 0) {
                    tree[curr].right = next_node;
                    next_node += 1;
                }
                curr = tree[curr].right;
            }
        }
        tree[curr].symbol = @intCast(sym);
    }
    return tree;
}

pub const HUFFMAN_TREE = buildHuffmanTree();

pub fn decodeHuffman(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    var curr: u16 = 0;
    var bits_since_emit: usize = 0;
    var all_ones: bool = true;
    for (input) |byte| {
        var b: usize = 8;
        while (b > 0) {
            b -= 1;
            const bit = (byte >> @intCast(b)) & 1;
            bits_since_emit += 1;
            if (bit == 0) all_ones = false;
            curr = if (bit == 0) HUFFMAN_TREE[curr].left else HUFFMAN_TREE[curr].right;
            if (curr == 0) return error.InvalidHuffmanData;
            if (HUFFMAN_TREE[curr].symbol != 0xFFFF) {
                try out.append(allocator, @intCast(HUFFMAN_TREE[curr].symbol));
                curr = 0;
                bits_since_emit = 0;
                all_ones = true;
            }
        }
    }
    if (curr != 0 and (bits_since_emit > 7 or !all_ones)) {
        return error.InvalidHuffmanData;
    }
    if (curr == 0 and bits_since_emit >= 8) {
        return error.InvalidHuffmanData;
    }
    return out.toOwnedSlice(allocator);
}

pub fn encodeInteger(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, prefix_mask: u8, prefix_bits: u4, value: usize) !void {
    const max_prefix: usize = (@as(usize, 1) << @intCast(prefix_bits)) - 1;
    if (value < max_prefix) {
        try buf.append(allocator, prefix_mask | @as(u8, @intCast(value)));
        return;
    }

    try buf.append(allocator, prefix_mask | @as(u8, @intCast(max_prefix)));
    var rem = value - max_prefix;
    while (rem >= 128) {
        try buf.append(allocator, @as(u8, @intCast((rem % 128) + 128)));
        rem /= 128;
    }
    try buf.append(allocator, @as(u8, @intCast(rem)));
}

pub fn decodeInteger(input: []const u8, pos: *usize, prefix_bits: u4) !usize {
    if (pos.* >= input.len) return error.UnexpectedEof;
    const max_prefix: usize = (@as(usize, 1) << @intCast(prefix_bits)) - 1;
    const first_byte = input[pos.*];
    pos.* += 1;

    const prefix_val = @as(usize, first_byte) & max_prefix;
    if (prefix_val < max_prefix) {
        return prefix_val;
    }

    var value: usize = max_prefix;
    var shift: usize = 0;
    while (pos.* < input.len) {
        const b = input[pos.*];
        pos.* += 1;
        if (shift >= @bitSizeOf(usize)) return error.IntegerOverflow;
        const sh_amt: std.math.Log2Int(usize) = @intCast(shift);
        const low_bits: usize = @as(usize, b & 0x7F);
        const shifted_res = @shlWithOverflow(low_bits, sh_amt);
        if (shifted_res[1] != 0) return error.IntegerOverflow;
        const add_res = @addWithOverflow(value, shifted_res[0]);
        if (add_res[1] != 0) return error.IntegerOverflow;
        value = add_res[0];
        if ((b & 0x80) == 0) {
            return value;
        }
        shift += 7;
    }
    return error.UnexpectedEof;
}

pub fn encodeString(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, str: []const u8) !void {
    // Encode as raw string literal with H=0
    try encodeInteger(buf, allocator, 0x00, 7, str.len);
    try buf.appendSlice(allocator, str);
}

pub fn decodeString(allocator: std.mem.Allocator, input: []const u8, pos: *usize) ![]u8 {
    if (pos.* >= input.len) return error.UnexpectedEof;
    const is_huffman = (input[pos.*] & 0x80) != 0;
    const len = try decodeInteger(input, pos, 7);
    if (len > input.len - pos.*) return error.UnexpectedEof;

    const raw_slice = input[pos.*..][0..len];
    pos.* += len;

    if (is_huffman) {
        return decodeHuffman(allocator, raw_slice);
    } else {
        return try allocator.dupe(u8, raw_slice);
    }
}

pub const DynamicTable = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(HeaderEntry),
    max_size: usize = 4096,
    protocol_max_size: usize = 4096,
    current_size: usize = 0,

    pub fn init(allocator: std.mem.Allocator) DynamicTable {
        return .{
            .allocator = allocator,
            .entries = std.ArrayList(HeaderEntry).empty,
        };
    }

    pub fn deinit(self: *DynamicTable) void {
        for (self.entries.items) |e| {
            self.allocator.free(e.name);
            self.allocator.free(e.value);
        }
        self.entries.deinit(self.allocator);
    }

    pub fn setMaxSize(self: *DynamicTable, new_size: usize) !void {
        if (new_size > self.protocol_max_size) return error.InvalidTableSizeUpdate;
        self.max_size = new_size;
        self.evictToMaxSize();
    }

    fn evictToMaxSize(self: *DynamicTable) void {
        while (self.current_size > self.max_size and self.entries.items.len > 0) {
            if (self.entries.pop()) |p| {
                const popped_size = p.name.len + p.value.len + 32;
                self.allocator.free(p.name);
                self.allocator.free(p.value);
                self.current_size -|= popped_size;
            }
        }
    }

    pub fn insert(self: *DynamicTable, name: []const u8, value: []const u8) !void {
        const entry_size = name.len + value.len + 32;
        if (entry_size > self.max_size) {
            // Drop all dynamic entries
            self.deinit();
            self.entries = std.ArrayList(HeaderEntry).empty;
            self.current_size = 0;
            return;
        }

        while (self.current_size + entry_size > self.max_size and self.entries.items.len > 0) {
            const popped = self.entries.pop();
            if (popped) |p| {
                const popped_size = p.name.len + p.value.len + 32;
                self.allocator.free(p.name);
                self.allocator.free(p.value);
                self.current_size -= popped_size;
            }
        }

        const n = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(n);
        const v = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(v);

        try self.entries.insert(self.allocator, 0, .{ .name = n, .value = v });
        self.current_size += entry_size;
    }

    pub fn get(self: *const DynamicTable, index: usize) ?HeaderEntry {
        if (index < 1 or index > self.entries.items.len) return null;
        return self.entries.items[index - 1];
    }
};

pub fn findStaticEntry(name: []const u8, value: []const u8) ?struct { index: usize, exact: bool } {
    var name_match_index: ?usize = null;
    for (tables.STATIC_TABLE, 0..) |entry, i| {
        if (std.mem.eql(u8, entry.name, name)) {
            if (std.mem.eql(u8, entry.value, value)) {
                return .{ .index = i + 1, .exact = true };
            }
            if (name_match_index == null) {
                name_match_index = i + 1;
            }
        }
    }
    if (name_match_index) |idx| {
        return .{ .index = idx, .exact = false };
    }
    return null;
}

pub fn encodeHeadersBlock(allocator: std.mem.Allocator, headers: []const HeaderEntry) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    for (headers) |h| {
        if (findStaticEntry(h.name, h.value)) |entry| {
            if (entry.exact) {
                // RFC 7541 6.1: Indexed Header Field Representation: 1xxxxxxx
                try encodeInteger(&buf, allocator, 0x80, 7, entry.index);
            } else {
                // RFC 7541 6.2.2: Literal Header Field without Indexing - Indexed Name: 0000xxxx
                try encodeInteger(&buf, allocator, 0x00, 4, entry.index);
                try encodeString(&buf, allocator, h.value);
            }
        } else {
            // RFC 7541 6.2.2: Literal Header Field without Indexing - New Name: 00000000
            try buf.append(allocator, 0x00);
            try encodeString(&buf, allocator, h.name);
            try encodeString(&buf, allocator, h.value);
        }
    }
    return buf.toOwnedSlice(allocator);
}

pub fn decodeHeadersBlock(allocator: std.mem.Allocator, block: []const u8) !std.ArrayList(HeaderEntry) {
    var dyn_table = DynamicTable.init(allocator);
    defer dyn_table.deinit();
    return try decodeHeadersBlockWithTable(allocator, block, &dyn_table);
}

pub fn decodeHeadersBlockWithTable(allocator: std.mem.Allocator, block: []const u8, dyn_table: *DynamicTable) !std.ArrayList(HeaderEntry) {
    var list = std.ArrayList(HeaderEntry).empty;
    errdefer {
        for (list.items) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        list.deinit(allocator);
    }

    var pos: usize = 0;
    var allow_size_update = true;
    while (pos < block.len) {
        const b = block[pos];
        if ((b & 0x80) != 0) {
            allow_size_update = false;
            // 6.1: Indexed Header Field: 1xxxxxxx (7-bit prefix)
            const idx = try decodeInteger(block, &pos, 7);
            if (idx == 0) return error.InvalidTableIndex;
            if (idx <= 61) {
                const s = tables.STATIC_TABLE[idx - 1];
                const n = try allocator.dupe(u8, s.name);
                errdefer allocator.free(n);
                const v = try allocator.dupe(u8, s.value);
                errdefer allocator.free(v);
                try list.append(allocator, .{ .name = n, .value = v });
            } else {
                const dyn_idx = idx - 61;
                if (dyn_table.get(dyn_idx)) |d| {
                    const n = try allocator.dupe(u8, d.name);
                    errdefer allocator.free(n);
                    const v = try allocator.dupe(u8, d.value);
                    errdefer allocator.free(v);
                    try list.append(allocator, .{ .name = n, .value = v });
                } else return error.InvalidTableIndex;
            }
        } else if ((b & 0xC0) == 0x40) {
            allow_size_update = false;
            // 6.2.1: Literal Header Field with Incremental Indexing: 01xxxxxx (6-bit prefix)
            const idx = try decodeInteger(block, &pos, 6);
            var name: []u8 = undefined;
            const free_name = true;
            if (idx > 0) {
                if (idx <= 61) {
                    name = try allocator.dupe(u8, tables.STATIC_TABLE[idx - 1].name);
                } else {
                    const d = dyn_table.get(idx - 61) orelse return error.InvalidTableIndex;
                    name = try allocator.dupe(u8, d.name);
                }
            } else {
                name = try decodeString(allocator, block, &pos);
            }
            errdefer if (free_name) allocator.free(name);

            const value = try decodeString(allocator, block, &pos);
            errdefer allocator.free(value);

            try dyn_table.insert(name, value);
            try list.append(allocator, .{ .name = name, .value = value });
        } else if ((b & 0xF0) == 0x00 or (b & 0xF0) == 0x10) {
            allow_size_update = false;
            // 6.2.2 / 6.2.3: Literal Header Field without Indexing / Never Indexed: 0000xxxx / 0001xxxx (4-bit prefix)
            const idx = try decodeInteger(block, &pos, 4);
            var name: []u8 = undefined;
            if (idx > 0) {
                if (idx <= 61) {
                    name = try allocator.dupe(u8, tables.STATIC_TABLE[idx - 1].name);
                } else {
                    const d = dyn_table.get(idx - 61) orelse return error.InvalidTableIndex;
                    name = try allocator.dupe(u8, d.name);
                }
            } else {
                name = try decodeString(allocator, block, &pos);
            }
            errdefer allocator.free(name);

            const value = try decodeString(allocator, block, &pos);
            errdefer allocator.free(value);

            try list.append(allocator, .{ .name = name, .value = value });
        } else if ((b & 0xE0) == 0x20) {
            // 6.3: Dynamic Table Size Update: 001xxxxx (5-bit prefix)
            if (!allow_size_update) return error.InvalidHeaderBlock;
            const new_size = try decodeInteger(block, &pos, 5);
            try dyn_table.setMaxSize(new_size);
        } else {
            return error.InvalidHeaderBlock;
        }
    }
    return list;
}
