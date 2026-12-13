//! Root live_migration facade module and standard LZ4 block codec for ZYGOS live migration
const std = @import("std");
pub const vm_live_migration = @import("vm/live_migration.zig");

pub const MIGRATION_MAGIC = vm_live_migration.MIGRATION_MAGIC;
pub const MIGRATION_VERSION = vm_live_migration.MIGRATION_VERSION;
pub const PAGE_SIZE = vm_live_migration.PAGE_SIZE;
pub const CpuRegisterState = vm_live_migration.CpuRegisterState;
pub const WasiFileDescriptorSnapshot = vm_live_migration.WasiFileDescriptorSnapshot;
pub const SocketStateDescriptor = vm_live_migration.SocketStateDescriptor;
pub const ProcessStateHeader = vm_live_migration.ProcessStateHeader;
pub const PageDirtyBitmap = vm_live_migration.PageDirtyBitmap;
pub const PhysicalStateSerializer = vm_live_migration.PhysicalStateSerializer;
pub const MemoryDeltaCompressor = vm_live_migration.MemoryDeltaCompressor;
pub const Ed25519MigrationSigner = vm_live_migration.Ed25519MigrationSigner;
pub const IncrementalStateSerializer = vm_live_migration.IncrementalStateSerializer;
pub const MigrationHandoffProtocol = vm_live_migration.MigrationHandoffProtocol;
pub const SocketMigrationHandshake = vm_live_migration.SocketMigrationHandshake;
pub const NodeTrustStore = vm_live_migration.NodeTrustStore;
pub const MigrationConfig = vm_live_migration.MigrationConfig;
pub const verifyTransportSecurity = vm_live_migration.verifyTransportSecurity;
pub const StateSignatureVerifier = vm_live_migration.StateSignatureVerifier;

/// Standard LZ4 Block format encoder/decoder in pure Zig (no framing header; raw LZ4 block sequences).
pub const Lz4Block = struct {
    const MINMATCH: usize = 4;
    const LASTLITERALS: usize = 5;
    const MFLIMIT: usize = 12;
    const MAX_DISTANCE: usize = 65535;
    const HASH_LOG: u5 = 12;
    const HASH_SIZE: usize = 1 << HASH_LOG;
    const HASH_MULT: u32 = 2654435761;

    inline fn hashSeq(ptr: [*]const u8) usize {
        const val = std.mem.readInt(u32, ptr[0..4], .little);
        const shift: u5 = @intCast(32 - @as(u6, HASH_LOG));
        return @intCast((val *% HASH_MULT) >> shift);
    }

    fn appendLengthExtension(out: *std.ArrayList(u8), allocator: std.mem.Allocator, extra_len: usize) !void {
        var rem = extra_len;
        while (rem >= 255) {
            try out.append(allocator, 255);
            rem -= 255;
        }
        try out.append(allocator, @intCast(rem));
    }

    pub fn compress(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        if (src.len == 0) {
            return out.toOwnedSlice(allocator);
        }

        if (src.len <= MFLIMIT) {
            const lit_nibble: u8 = @intCast(@min(src.len, 15));
            try out.append(allocator, lit_nibble << 4);
            if (src.len >= 15) {
                try appendLengthExtension(&out, allocator, src.len - 15);
            }
            try out.appendSlice(allocator, src);
            return out.toOwnedSlice(allocator);
        }

        var hash_table: [HASH_SIZE]usize = @splat(0);
        var anchor: usize = 0;
        var ip: usize = 0;
        const limit = src.len - MFLIMIT;
        const match_limit = src.len - LASTLITERALS;

        while (ip <= limit) {
            const h = hashSeq(src.ptr + ip);
            const candidate = hash_table[h];
            hash_table[h] = ip + 1;

            if (candidate > 0) {
                const match_pos = candidate - 1;
                const distance = ip - match_pos;
                if (distance > 0 and distance <= MAX_DISTANCE and
                    std.mem.eql(u8, src[match_pos..][0..4], src[ip..][0..4]))
                {
                    var match_len: usize = MINMATCH;
                    while (ip + match_len < match_limit and src[match_pos + match_len] == src[ip + match_len]) {
                        match_len += 1;
                    }

                    const lit_len = ip - anchor;
                    const ml_code = match_len - MINMATCH;
                    const token: u8 = (@as(u8, @intCast(@min(lit_len, 15))) << 4) | @as(u8, @intCast(@min(ml_code, 15)));
                    try out.append(allocator, token);

                    if (lit_len >= 15) {
                        try appendLengthExtension(&out, allocator, lit_len - 15);
                    }
                    if (lit_len > 0) {
                        try out.appendSlice(allocator, src[anchor .. anchor + lit_len]);
                    }

                    var off_buf: [2]u8 = undefined;
                    std.mem.writeInt(u16, &off_buf, @intCast(distance), .little);
                    try out.appendSlice(allocator, &off_buf);

                    if (ml_code >= 15) {
                        try appendLengthExtension(&out, allocator, ml_code - 15);
                    }

                    ip += match_len;
                    anchor = ip;
                    if (ip >= 2 and ip + 4 <= src.len) {
                        hash_table[hashSeq(src.ptr + ip - 2)] = ip - 1;
                    }
                    continue;
                }
            }
            ip += 1;
        }

        const last_lits = src.len - anchor;
        const last_token: u8 = @as(u8, @intCast(@min(last_lits, 15))) << 4;
        try out.append(allocator, last_token);
        if (last_lits >= 15) {
            try appendLengthExtension(&out, allocator, last_lits - 15);
        }
        if (last_lits > 0) {
            try out.appendSlice(allocator, src[anchor..]);
        }

        return out.toOwnedSlice(allocator);
    }

    pub fn decompress(allocator: std.mem.Allocator, src: []const u8, uncompressed_size: usize) ![]u8 {
        var out = try allocator.alloc(u8, uncompressed_size);
        errdefer allocator.free(out);

        if (uncompressed_size == 0) {
            if (src.len != 0) return error.CorruptedCompressedStream;
            return out;
        }
        if (src.len == 0) return error.CorruptedCompressedStream;

        var src_idx: usize = 0;
        var out_idx: usize = 0;

        while (src_idx < src.len) {
            const token = src[src_idx];
            src_idx += 1;

            var lit_len: usize = token >> 4;
            if (lit_len == 15) {
                while (true) {
                    if (src_idx >= src.len) return error.CorruptedCompressedStream;
                    const extra = src[src_idx];
                    src_idx += 1;
                    lit_len = std.math.add(usize, lit_len, extra) catch return error.CorruptedCompressedStream;
                    if (extra != 255) break;
                }
            }

            const src_end = std.math.add(usize, src_idx, lit_len) catch return error.CorruptedCompressedStream;
            const out_end = std.math.add(usize, out_idx, lit_len) catch return error.CorruptedCompressedStream;
            if (src_end > src.len or out_end > uncompressed_size) return error.CorruptedCompressedStream;

            if (lit_len > 0) {
                @memcpy(out[out_idx..out_end], src[src_idx..src_end]);
                src_idx = src_end;
                out_idx = out_end;
            }

            if (src_idx == src.len) break;

            if (src_idx + 2 > src.len) return error.CorruptedCompressedStream;
            const offset = std.mem.readInt(u16, src[src_idx..][0..2], .little);
            src_idx += 2;
            if (offset == 0 or offset > out_idx) return error.CorruptedCompressedStream;

            var match_len: usize = (token & 0x0F) + MINMATCH;
            if ((token & 0x0F) == 15) {
                while (true) {
                    if (src_idx >= src.len) return error.CorruptedCompressedStream;
                    const extra = src[src_idx];
                    src_idx += 1;
                    match_len = std.math.add(usize, match_len, extra) catch return error.CorruptedCompressedStream;
                    if (extra != 255) break;
                }
            }

            const match_out_end = std.math.add(usize, out_idx, match_len) catch return error.CorruptedCompressedStream;
            if (match_out_end > uncompressed_size) return error.CorruptedCompressedStream;

            var match_src = out_idx - offset;
            if (offset >= match_len) {
                @memcpy(out[out_idx..match_out_end], out[match_src .. match_src + match_len]);
                out_idx = match_out_end;
            } else {
                while (out_idx < match_out_end) {
                    out[out_idx] = out[match_src];
                    out_idx += 1;
                    match_src += 1;
                }
            }
        }

        if (out_idx != uncompressed_size or src_idx != src.len) {
            return error.CorruptedCompressedStream;
        }

        return out;
    }
};

/// Delta compressor combining dirty-page bitmaps with standard LZ4 block compression.
pub const Lz4MemoryDeltaCompressor = struct {
    pub fn compressDeltaBitmap(
        allocator: std.mem.Allocator,
        base_memory: []const u8,
        current_memory: []const u8,
        dirty_map: PageDirtyBitmap,
    ) ![]u8 {
        if (base_memory.len != current_memory.len) return error.MemorySizeMismatch;

        var raw_delta: std.ArrayList(u8) = .empty;
        defer raw_delta.deinit(allocator);

        const total_pages = current_memory.len / PAGE_SIZE;
        for (0..total_pages) |page_idx| {
            if (dirty_map.isDirty(page_idx)) {
                const start = page_idx * PAGE_SIZE;
                const end = start + PAGE_SIZE;
                var page_header: [8]u8 = undefined;
                std.mem.writeInt(u64, &page_header, page_idx, .little);
                try raw_delta.appendSlice(allocator, &page_header);
                try raw_delta.appendSlice(allocator, current_memory[start..end]);
            }
        }

        const compressed = try Lz4Block.compress(allocator, raw_delta.items);
        defer allocator.free(compressed);

        var payload: std.ArrayList(u8) = .empty;
        errdefer payload.deinit(allocator);

        var len_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_buf, @intCast(raw_delta.items.len), .little);
        try payload.appendSlice(allocator, &len_buf);
        try payload.appendSlice(allocator, compressed);

        return payload.toOwnedSlice(allocator);
    }

    pub fn applyDelta(allocator: std.mem.Allocator, base_memory: []u8, compressed_payload: []const u8) !void {
        if (compressed_payload.len < 4) return error.CorruptedCompressedStream;
        const raw_len = std.mem.readInt(u32, compressed_payload[0..4], .little);
        if (raw_len > 64 * 1024 * 1024) return error.DeltaTooLarge;

        const raw_delta = try Lz4Block.decompress(allocator, compressed_payload[4..], raw_len);
        defer allocator.free(raw_delta);

        const entry_size = 8 + PAGE_SIZE;
        if (raw_delta.len % entry_size != 0) return error.CorruptedDeltaPayload;

        var cursor: usize = 0;
        while (cursor + entry_size <= raw_delta.len) {
            const page_idx = std.mem.readInt(u64, raw_delta[cursor..][0..8], .little);
            const page_usize = std.math.cast(usize, page_idx) orelse return error.DeltaOutOfBounds;
            const start = std.math.mul(usize, page_usize, PAGE_SIZE) catch return error.DeltaOutOfBounds;
            const end = std.math.add(usize, start, PAGE_SIZE) catch return error.DeltaOutOfBounds;
            if (end > base_memory.len) return error.DeltaOutOfBounds;
            @memcpy(base_memory[start..end], raw_delta[cursor + 8 .. cursor + entry_size]);
            cursor += entry_size;
        }
    }
};
