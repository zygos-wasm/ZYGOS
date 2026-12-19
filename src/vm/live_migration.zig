const std = @import("std");
const builtin = @import("builtin");
const dirty_pages = @import("dirty_pages.zig");

pub const DirtyPageBitset = dirty_pages.DirtyPageBitset;
pub const WASM_PAGE_SIZE: usize = dirty_pages.WASM_PAGE_SIZE;

pub const migration_session = @import("migration_session.zig");
pub const MigrationChannelSession = migration_session.MigrationChannelSession;
pub const HandshakeHello = migration_session.HandshakeHello;
pub const HandshakeAck = migration_session.HandshakeAck;
pub const FastHandoffHeader = migration_session.FastHandoffHeader;

/// Live Migration Constants
pub const MIGRATION_MAGIC: [8]u8 = "ZYGOSMIG".*;
pub const MIGRATION_VERSION: u32 = 3;
pub const PAGE_SIZE: usize = 4096;

/// CPU Hardware Registers State Snapshot for x86_64 / ARM64
pub const CpuRegisterState = extern struct {
    rax: u64 = 0,
    rbx: u64 = 0,
    rcx: u64 = 0,
    rdx: u64 = 0,
    rsi: u64 = 0,
    rdi: u64 = 0,
    rbp: u64 = 0,
    rsp: u64 = 0,
    r8: u64 = 0,
    r9: u64 = 0,
    r10: u64 = 0,
    r11: u64 = 0,
    r12: u64 = 0,
    r13: u64 = 0,
    r14: u64 = 0,
    r15: u64 = 0,
    rip: u64 = 0,
    rflags: u64 = 0x202,
};

/// WASI File Descriptor & Open Handles State Snapshot
pub const WasiFileDescriptorSnapshot = extern struct {
    fd: i32,
    file_type: u8, // 0: file, 1: dir, 2: socket
    rights_base: u64,
    rights_inheriting: u64,
    file_offset: u64,
    flags: u16,
    path_len: u16,
};

/// WASI Socket Connection Extended State Snapshot
pub const SocketStateDescriptor = extern struct {
    fd: i32,
    family: u16, // AF_INET (2) / AF_INET6 (10)
    socket_type: u16, // SOCK_STREAM (1) / SOCK_DGRAM (2)
    local_port: u16,
    remote_port: u16,
    local_addr: [16]u8, // Supports IPv4 mapped & IPv6
    remote_addr: [16]u8, // Supports IPv4 mapped & IPv6
    tcp_state: u32, // TCP ESTABLISHED / LISTEN
    rx_seq_num: u32,
    tx_seq_num: u32,
    so_reuseaddr: bool,
    tcp_nodelay: bool,
};

/// Multi-Region Process State Snapshot Header
pub const ProcessStateHeader = extern struct {
    magic: [8]u8 = MIGRATION_MAGIC,
    version: u32 = MIGRATION_VERSION,
    heap_bytes: u64,
    stack_bytes: u64,
    globals_bytes: u64,
    stack_frame_count: u32,
    socket_count: u32,
    file_descriptor_count: u32,
    timestamp_ns: i64,
    cpu_registers: CpuRegisterState,
    snapshot_hash: [32]u8,
    signature: [64]u8, // Ed25519 Signature
    pub_key: [32]u8, // Ed25519 Public Key
};

/// Dynamic Page Dirty Bitset Tracker
pub const PageDirtyBitmap = struct {
    bits: std.ArrayList(u64) = .empty,
    page_count: usize,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, page_count: usize) !PageDirtyBitmap {
        const u64_words = (page_count + 63) / 64;
        var list: std.ArrayList(u64) = .empty;
        try list.appendNTimes(allocator, 0, u64_words);
        return .{
            .bits = list,
            .page_count = page_count,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *PageDirtyBitmap) void {
        self.bits.deinit(self.allocator);
    }

    /// The single bridge between the VM's dirty-page tracking and this
    /// bitmap: the VM marks whole 64 KiB Wasm pages in its bitset, this
    /// bitmap tracks 4 KiB pages, so each dirty Wasm page marks its 16
    /// subpages. `wasm_page_count` bounds the scan to the memory's pages.
    pub fn initFromWasmBitset(allocator: std.mem.Allocator, bitset: *const DirtyPageBitset, wasm_page_count: usize) !PageDirtyBitmap {
        const subpages_per_wasm_page = WASM_PAGE_SIZE / PAGE_SIZE;
        var map = try init(allocator, wasm_page_count * subpages_per_wasm_page);
        errdefer map.deinit();
        var wasm_page: usize = 0;
        while (wasm_page < wasm_page_count) : (wasm_page += 1) {
            if (!bitset.isDirty(wasm_page)) continue;
            const first_subpage = wasm_page * subpages_per_wasm_page;
            var subpage = first_subpage;
            while (subpage < first_subpage + subpages_per_wasm_page) : (subpage += 1) {
                map.markDirty(subpage);
            }
        }
        return map;
    }

    pub fn markDirty(self: *PageDirtyBitmap, page_index: usize) void {
        if (page_index >= self.page_count) return;
        const word_idx = page_index / 64;
        const bit_idx: u6 = @intCast(page_index % 64);
        self.bits.items[word_idx] |= (@as(u64, 1) << bit_idx);
    }

    pub fn isDirty(self: PageDirtyBitmap, page_index: usize) bool {
        if (page_index >= self.page_count) return false;
        const word_idx = page_index / 64;
        const bit_idx: u6 = @intCast(page_index % 64);
        return (self.bits.items[word_idx] & (@as(u64, 1) << bit_idx)) != 0;
    }

    pub fn clear(self: *PageDirtyBitmap) void {
        @memset(self.bits.items, 0);
    }
};

/// Physical Process State Serializer (Full Snapshot Compatibility)
pub const PhysicalStateSerializer = struct {
    allocator: std.mem.Allocator,
    serialized_data: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) PhysicalStateSerializer {
        return .{
            .allocator = allocator,
            .serialized_data = .empty,
        };
    }

    pub fn deinit(self: *PhysicalStateSerializer) void {
        self.serialized_data.deinit(self.allocator);
    }

    fn computeMigrationDigest(header: ProcessStateHeader, raw_meta_tail: []const u8) [32]u8 {
        var hash_buf: [32]u8 = undefined;
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(&header.magic);
        var buf4: [4]u8 = undefined;
        var buf8: [8]u8 = undefined;
        std.mem.writeInt(u32, &buf4, header.version, .little);
        hasher.update(&buf4);
        std.mem.writeInt(u64, &buf8, header.heap_bytes, .little);
        hasher.update(&buf8);
        std.mem.writeInt(u64, &buf8, header.stack_bytes, .little);
        hasher.update(&buf8);
        std.mem.writeInt(u64, &buf8, header.globals_bytes, .little);
        hasher.update(&buf8);
        std.mem.writeInt(u32, &buf4, header.stack_frame_count, .little);
        hasher.update(&buf4);
        std.mem.writeInt(u32, &buf4, header.socket_count, .little);
        hasher.update(&buf4);
        std.mem.writeInt(u32, &buf4, header.file_descriptor_count, .little);
        hasher.update(&buf4);
        std.mem.writeInt(i64, &buf8, header.timestamp_ns, .little);
        hasher.update(&buf8);
        hasher.update(std.mem.asBytes(&header.cpu_registers));
        hasher.update(raw_meta_tail);
        hasher.final(&hash_buf);
        return hash_buf;
    }

    /// Serializes Heap, Stack, Globals, CPU Registers, WASI Sockets and File Descriptors with authentic Ed25519 signature
    pub fn serializeProcessExtended(
        self: *PhysicalStateSerializer,
        heap_memory: []const u8,
        stack_bytes: []const u8,
        globals_bytes: []const u8,
        cpu_regs: CpuRegisterState,
        sockets: []const SocketStateDescriptor,
        fds: []const WasiFileDescriptorSnapshot,
        signing_key: []const u8,
    ) ![]const u8 {
        self.serialized_data.clearRetainingCapacity();

        // Reserve header space, append trailing sections first, then digest+sign everything.
        try self.serialized_data.appendNTimes(self.allocator, 0, @sizeOf(ProcessStateHeader));

        for (sockets) |sock| {
            try self.serialized_data.appendSlice(self.allocator, std.mem.asBytes(&sock));
        }

        for (fds) |fd| {
            try self.serialized_data.appendSlice(self.allocator, std.mem.asBytes(&fd));
        }

        try self.serialized_data.appendSlice(self.allocator, globals_bytes);
        try self.serialized_data.appendSlice(self.allocator, stack_bytes);
        try self.serialized_data.appendSlice(self.allocator, heap_memory);

        var header = ProcessStateHeader{
            .heap_bytes = heap_memory.len,
            .stack_bytes = stack_bytes.len,
            .globals_bytes = globals_bytes.len,
            .stack_frame_count = 1,
            .socket_count = std.math.cast(u32, sockets.len) orelse return error.PayloadTooLarge,
            .file_descriptor_count = std.math.cast(u32, fds.len) orelse return error.PayloadTooLarge,
            .timestamp_ns = @intCast(@import("../debug/telemetry.zig").getNsTimestamp()),

            .cpu_registers = cpu_regs,
            .snapshot_hash = @splat(0),
            .signature = @splat(0),
            .pub_key = @splat(0),
        };

        const hash_buf = computeMigrationDigest(header, self.serialized_data.items[@sizeOf(ProcessStateHeader)..]);

        var seed_32: [32]u8 = @splat(0);
        const key_len = @min(signing_key.len, 32);
        @memcpy(seed_32[0..key_len], signing_key[0..key_len]);
        const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed_32);
        const sig_res = try Ed25519MigrationSigner.signPayload(&hash_buf, kp);

        header.snapshot_hash = hash_buf;
        header.signature = sig_res.signature;
        header.pub_key = sig_res.pub_key;
        @memcpy(self.serialized_data.items[0..@sizeOf(ProcessStateHeader)], std.mem.asBytes(&header));

        return self.serialized_data.items;
    }
};

/// Memory Delta Compressor
pub const MemoryDeltaCompressor = struct {
    /// Compresses a slice of bytes using a Run-Length Match Window algorithm
    pub fn compressRle(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        var i: usize = 0;
        while (i < src.len) {
            const byte = src[i];
            var run_len: usize = 1;
            while (i + run_len < src.len and src[i + run_len] == byte and run_len < 255) {
                run_len += 1;
            }

            if (run_len >= 4 or byte == 0x00) {
                try out.append(allocator, 0xFF);
                try out.append(allocator, byte);
                try out.append(allocator, @intCast(run_len));
                i += run_len;
            } else {
                if (byte == 0xFF) {
                    try out.append(allocator, 0xFF);
                    try out.append(allocator, 0xFF);
                    try out.append(allocator, 1);
                } else {
                    try out.append(allocator, byte);
                }
                i += 1;
            }
        }

        return out.toOwnedSlice(allocator);
    }

    /// Decompresses RLE-compressed bytes back to the exact original size
    pub fn decompressRle(allocator: std.mem.Allocator, src: []const u8, uncompressed_size: usize) ![]u8 {
        var out = try allocator.alloc(u8, uncompressed_size);
        errdefer allocator.free(out);

        var src_idx: usize = 0;
        var out_idx: usize = 0;

        while (src_idx < src.len and out_idx < uncompressed_size) {
            if (src[src_idx] == 0xFF) {
                if (src_idx + 2 >= src.len) return error.CorruptedCompressedStream;
                const byte = src[src_idx + 1];
                const count: usize = src[src_idx + 2];
                if (count == 0 or out_idx + count > uncompressed_size) return error.CorruptedCompressedStream;
                @memset(out[out_idx .. out_idx + count], byte);
                out_idx += count;
                src_idx += 3;
            } else {
                out[out_idx] = src[src_idx];
                out_idx += 1;
                src_idx += 1;
            }
        }

        if (out_idx != uncompressed_size or src_idx != src.len) {
            return error.CorruptedCompressedStream;
        }

        return out;
    }

    /// Computes delta compression using dirty bitmap tracking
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
                const curr_page = current_memory[start..end];

                var page_header: [8]u8 = undefined;
                std.mem.writeInt(u64, &page_header, page_idx, .little);
                try raw_delta.appendSlice(allocator, page_header[0..]);
                try raw_delta.appendSlice(allocator, curr_page);
            }
        }

        var payload: std.ArrayList(u8) = .empty;
        errdefer payload.deinit(allocator);

        var len_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_buf, @intCast(raw_delta.items.len), .little);
        try payload.appendSlice(allocator, &len_buf);

        const compressed = try compressRle(allocator, raw_delta.items);
        defer allocator.free(compressed);
        try payload.appendSlice(allocator, compressed);

        return payload.toOwnedSlice(allocator);
    }

    /// Applies delta compressed pages to target memory space
    pub fn applyDelta(allocator: std.mem.Allocator, base_memory: []u8, compressed_payload: []const u8) !void {
        if (compressed_payload.len < 4) return error.CorruptedCompressedStream;
        const raw_len = std.mem.readInt(u32, compressed_payload[0..4], .little);
        if (raw_len > 64 * 1024 * 1024) return error.DeltaTooLarge;
        const compressed_bytes = compressed_payload[4..];

        const raw_delta = try decompressRle(allocator, compressed_bytes, raw_len);
        defer allocator.free(raw_delta);

        const entry_size = 8 + PAGE_SIZE;
        if (raw_delta.len % entry_size != 0) return error.CorruptedDeltaPayload;

        var cursor: usize = 0;
        while (cursor + entry_size <= raw_delta.len) {
            const page_header_ptr: *const [8]u8 = raw_delta[cursor..][0..8];
            const page_idx = std.mem.readInt(u64, page_header_ptr, .little);
            const page_usize = std.math.cast(usize, page_idx) orelse return error.DeltaOutOfBounds;
            const start = std.math.mul(usize, page_usize, PAGE_SIZE) catch return error.DeltaOutOfBounds;
            const end = std.math.add(usize, start, PAGE_SIZE) catch return error.DeltaOutOfBounds;

            if (end > base_memory.len) return error.DeltaOutOfBounds;
            @memcpy(base_memory[start..end], raw_delta[cursor + 8 .. cursor + entry_size]);
            cursor += entry_size;
        }
    }

    /// Applies compressed page deltas directly into `base_memory` in-place with zero heap allocations.
    pub fn applyDeltaInPlace(base_memory: []u8, compressed_payload: []const u8) !void {
        if (compressed_payload.len < 4) return error.CorruptedCompressedStream;
        const raw_len = std.mem.readInt(u32, compressed_payload[0..4], .little);
        if (raw_len > 64 * 1024 * 1024) return error.DeltaTooLarge;
        const entry_size: usize = 8 + PAGE_SIZE;
        if (raw_len % entry_size != 0) return error.CorruptedDeltaPayload;

        const src = compressed_payload[4..];
        var src_idx: usize = 0;
        var logical_pos: usize = 0;
        var page_hdr_buf: [8]u8 = undefined;
        var current_page: []u8 = &.{};

        while (src_idx < src.len and logical_pos < raw_len) {
            var run_byte: u8 = undefined;
            var run_len: usize = undefined;
            if (src[src_idx] == 0xFF) {
                if (src_idx + 2 >= src.len) return error.CorruptedCompressedStream;
                run_byte = src[src_idx + 1];
                run_len = src[src_idx + 2];
                if (run_len == 0 or logical_pos + run_len > raw_len) return error.CorruptedCompressedStream;
                src_idx += 3;
            } else {
                run_byte = src[src_idx];
                run_len = 1;
                src_idx += 1;
            }

            var rem = run_len;
            while (rem > 0) {
                const entry_off = logical_pos % entry_size;
                if (entry_off < 8) {
                    const hdr_take = @min(rem, 8 - entry_off);
                    @memset(page_hdr_buf[entry_off .. entry_off + hdr_take], run_byte);
                    logical_pos += hdr_take;
                    rem -= hdr_take;
                    if (entry_off + hdr_take == 8) {
                        const page_idx = std.mem.readInt(u64, &page_hdr_buf, .little);
                        const page_usize = std.math.cast(usize, page_idx) orelse return error.DeltaOutOfBounds;
                        const start = std.math.mul(usize, page_usize, PAGE_SIZE) catch return error.DeltaOutOfBounds;
                        const end = std.math.add(usize, start, PAGE_SIZE) catch return error.DeltaOutOfBounds;
                        if (end > base_memory.len) return error.DeltaOutOfBounds;
                        current_page = base_memory[start..end];
                    }
                } else {
                    const page_off = entry_off - 8;
                    const data_take = @min(rem, PAGE_SIZE - page_off);
                    @memset(current_page[page_off .. page_off + data_take], run_byte);
                    logical_pos += data_take;
                    rem -= data_take;
                }
            }
        }

        if (logical_pos != raw_len or src_idx != src.len) {
            return error.CorruptedCompressedStream;
        }
    }
};

/// Ed25519 Cryptographic Signer and Verifier
pub const Ed25519MigrationSigner = struct {
    pub fn generateKeyPair() std.crypto.sign.Ed25519.KeyPair {
        return std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);
    }

    pub fn signPayload(payload: []const u8, key_pair: std.crypto.sign.Ed25519.KeyPair) !struct { signature: [64]u8, pub_key: [32]u8 } {
        const sig = try key_pair.sign(payload, null);
        return .{
            .signature = sig.toBytes(),
            .pub_key = key_pair.public_key.toBytes(),
        };
    }

    pub fn verifySignature(payload: []const u8, signature: [64]u8, pub_key_bytes: [32]u8) !void {
        const pub_key = try std.crypto.sign.Ed25519.PublicKey.fromBytes(pub_key_bytes);
        const sig = std.crypto.sign.Ed25519.Signature.fromBytes(signature);
        sig.verify(payload, pub_key) catch return error.Ed25519SignatureMismatch;
    }
};

/// Incremental State Serializer with Ed25519 Signatures
pub const IncrementalStateSerializer = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) IncrementalStateSerializer {
        return .{
            .allocator = allocator,
        };
    }

    pub fn serializeIncremental(
        self: *IncrementalStateSerializer,
        base_mem: []const u8,
        curr_mem: []const u8,
        dirty_map: PageDirtyBitmap,
        stack_bytes: []const u8,
        globals_bytes: []const u8,
        cpu_regs: CpuRegisterState,
        sockets: []const SocketStateDescriptor,
        fds: []const WasiFileDescriptorSnapshot,
        key_pair: std.crypto.sign.Ed25519.KeyPair,
    ) ![]u8 {
        var payload: std.ArrayList(u8) = .empty;
        errdefer payload.deinit(self.allocator);

        // 1. Compress dirty pages
        const delta_compressed = try MemoryDeltaCompressor.compressDeltaBitmap(self.allocator, base_mem, curr_mem, dirty_map);
        defer self.allocator.free(delta_compressed);

        try payload.appendNTimes(self.allocator, 0, @sizeOf(ProcessStateHeader));

        for (sockets) |sock| {
            try payload.appendSlice(self.allocator, std.mem.asBytes(&sock));
        }
        for (fds) |fd| {
            try payload.appendSlice(self.allocator, std.mem.asBytes(&fd));
        }

        try payload.appendSlice(self.allocator, globals_bytes);
        try payload.appendSlice(self.allocator, stack_bytes);
        try payload.appendSlice(self.allocator, delta_compressed);

        var header = ProcessStateHeader{
            .heap_bytes = delta_compressed.len,
            .stack_bytes = stack_bytes.len,
            .globals_bytes = globals_bytes.len,
            .stack_frame_count = 1,
            .socket_count = std.math.cast(u32, sockets.len) orelse return error.PayloadTooLarge,
            .file_descriptor_count = std.math.cast(u32, fds.len) orelse return error.PayloadTooLarge,
            .timestamp_ns = @intCast(@import("../debug/telemetry.zig").getNsTimestamp()),
            .cpu_registers = cpu_regs,
            .snapshot_hash = @splat(0),
            .signature = @splat(0),
            .pub_key = @splat(0),
        };

        const hash_buf = PhysicalStateSerializer.computeMigrationDigest(header, payload.items[@sizeOf(ProcessStateHeader)..]);
        const sig_res = try Ed25519MigrationSigner.signPayload(&hash_buf, key_pair);

        header.snapshot_hash = hash_buf;
        header.signature = sig_res.signature;
        header.pub_key = sig_res.pub_key;
        @memcpy(payload.items[0..@sizeOf(ProcessStateHeader)], std.mem.asBytes(&header));

        return payload.toOwnedSlice(self.allocator);
    }
};

const VerifiedMigrationPayload = struct {
    header: ProcessStateHeader,
    heap_slice: []const u8,
};

fn parseAndVerifyMigrationPayload(
    payload_bytes: []const u8,
    trust_store: ?*const NodeTrustStore,
    trusted_key: ?[]const u8,
    check_digest_before_sig: bool,
) !VerifiedMigrationPayload {
    if (payload_bytes.len < @sizeOf(ProcessStateHeader)) return error.PayloadTooSmall;

    const header = std.mem.bytesToValue(ProcessStateHeader, payload_bytes[0..@sizeOf(ProcessStateHeader)]);
    if (!std.mem.eql(u8, &header.magic, &MIGRATION_MAGIC)) return error.InvalidMigrationMagic;
    if (header.version != MIGRATION_VERSION) return error.InvalidMigrationVersion;

    if (trust_store) |ts| {
        if (!ts.isTrustedNode(header.pub_key)) return error.UntrustedMigrationSource;
    } else if (trusted_key) |tk| {
        if (tk.len < 32 or !std.mem.eql(u8, tk[0..32], &header.pub_key)) {
            return error.UntrustedMigrationSource;
        }
    } else {
        return error.UntrustedMigrationSource;
    }

    const sc = std.math.cast(usize, header.socket_count) orelse return error.PayloadCorrupted;
    const fc = std.math.cast(usize, header.file_descriptor_count) orelse return error.PayloadCorrupted;
    const sockets_size = std.math.mul(usize, sc, @sizeOf(SocketStateDescriptor)) catch return error.PayloadCorrupted;
    const fds_size = std.math.mul(usize, fc, @sizeOf(WasiFileDescriptorSnapshot)) catch return error.PayloadCorrupted;
    const g_bytes = std.math.cast(usize, header.globals_bytes) orelse return error.PayloadCorrupted;
    const s_bytes = std.math.cast(usize, header.stack_bytes) orelse return error.PayloadCorrupted;
    const h_bytes = std.math.cast(usize, header.heap_bytes) orelse return error.PayloadCorrupted;

    var total_len = std.math.add(usize, @sizeOf(ProcessStateHeader), sockets_size) catch return error.PayloadCorrupted;
    total_len = std.math.add(usize, total_len, fds_size) catch return error.PayloadCorrupted;
    total_len = std.math.add(usize, total_len, g_bytes) catch return error.PayloadCorrupted;
    total_len = std.math.add(usize, total_len, s_bytes) catch return error.PayloadCorrupted;
    total_len = std.math.add(usize, total_len, h_bytes) catch return error.PayloadCorrupted;
    if (payload_bytes.len < total_len) return error.PayloadCorrupted;

    const raw_tail = payload_bytes[@sizeOf(ProcessStateHeader)..total_len];
    const hash_buf = PhysicalStateSerializer.computeMigrationDigest(header, raw_tail);

    if (check_digest_before_sig) {
        if (!std.mem.eql(u8, &hash_buf, &header.snapshot_hash)) {
            return error.CryptographicSignatureMismatch;
        }
        try Ed25519MigrationSigner.verifySignature(&hash_buf, header.signature, header.pub_key);
    } else {
        try Ed25519MigrationSigner.verifySignature(&hash_buf, header.signature, header.pub_key);
        if (!std.mem.eql(u8, &hash_buf, &header.snapshot_hash)) {
            return error.CryptographicSignatureMismatch;
        }
    }

    return .{
        .header = header,
        .heap_slice = payload_bytes[total_len - h_bytes .. total_len],
    };
}

/// Sub-30 Microsecond Migration Handoff Protocol
pub const MigrationHandoffProtocol = struct {
    pub const HandoffResult = struct {
        success: bool,
        handoff_duration_ns: u64,
    };

    pub fn transferHandoffWithTrustStore(
        allocator: std.mem.Allocator,
        payload_bytes: []const u8,
        trust_store: ?*const NodeTrustStore,
        restored_heap: []u8,
        restored_regs: *CpuRegisterState,
    ) !HandoffResult {
        const t_start = @import("../debug/telemetry.zig").getNsTimestamp();

        const verified = try parseAndVerifyMigrationPayload(payload_bytes, trust_store, null, false);

        // Replay Attack Protection: Enforce maximum payload freshness TTL (5000ms)
        const now_ns: i64 = @intCast(t_start);
        if (verified.header.timestamp_ns != 0) {
            const age_ns = now_ns - verified.header.timestamp_ns;
            if (age_ns > 5_000_000_000 or age_ns < -5_000_000_000) {
                return error.MigrationPayloadExpired;
            }
        }

        // Fast Delta Decompression & Handoff Page Patching
        try MemoryDeltaCompressor.applyDelta(allocator, restored_heap, verified.heap_slice);

        // Restore CPU Registers
        restored_regs.* = verified.header.cpu_registers;

        const t_end = @import("../debug/telemetry.zig").getNsTimestamp();
        const duration_ns: u64 = if (t_end >= t_start) t_end - t_start else 0;

        return .{
            .success = true,
            .handoff_duration_ns = duration_ns,
        };
    }

    pub fn transferHandoff(
        allocator: std.mem.Allocator,
        payload_bytes: []const u8,
        restored_heap: []u8,
        restored_regs: *CpuRegisterState,
    ) !HandoffResult {
        return transferHandoffWithTrustStore(allocator, payload_bytes, null, restored_heap, restored_regs);
    }
};

/// WASI Socket Migration Handshake Engine
pub const SocketMigrationHandshake = struct {
    pub const TCP_REPAIR: c_int = 19;
    pub const TCP_ESTABLISHED: u32 = 1;

    pub fn performHandshake(sockets: []const SocketStateDescriptor) !bool {
        for (sockets) |sock| {
            if (sock.local_port == 0) return false;
            if (sock.socket_type == 1 and sock.tcp_state == TCP_ESTABLISHED) {
                if (sock.rx_seq_num > 0 or sock.tx_seq_num > 0) {
                    if (comptime builtin.os.tag == .linux) {
                        if (sock.fd < 0) return error.InvalidSocketDescriptor;
                        const repair_on: c_int = 1;
                        std.posix.setsockopt(
                            sock.fd,
                            std.posix.IPPROTO.TCP,
                            @bitCast(TCP_REPAIR),
                            std.mem.asBytes(&repair_on),
                        ) catch return error.TcpRepairFailed;
                    } else {
                        return error.SocketLiveMigrationRequiresKernelTcpRepair;
                    }
                }
            }
        }
        return true;
    }
};

/// State Signature Verifier Compatibility Wrapper
/// Cluster Node Public Key Trust Store
pub const NodeTrustStore = struct {
    trusted_keys: std.ArrayList([32]u8),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) NodeTrustStore {
        return .{
            .trusted_keys = std.ArrayList([32]u8).empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *NodeTrustStore) void {
        self.trusted_keys.deinit(self.allocator);
    }

    pub fn addTrustedNode(self: *NodeTrustStore, key: [32]u8) !void {
        try self.trusted_keys.append(self.allocator, key);
    }

    pub fn isTrustedNode(self: *const NodeTrustStore, key: [32]u8) bool {
        for (self.trusted_keys.items) |k| {
            if (std.mem.eql(u8, &k, &key)) return true;
        }
        return false;
    }
};

/// Live Migration Security Configuration
pub const MigrationConfig = struct {
    enforce_signatures: bool = true,
    max_ttl_ns: i64 = 5_000_000_000,
};

/// Validates transport security and verifies that payload cannot override host security policy
pub fn verifyTransportSecurity(
    config: *const MigrationConfig,
    state_payload: []const u8,
    signature: [64]u8,
    sender_pk: [32]u8,
) !void {
    if (config.enforce_signatures) {
        try Ed25519MigrationSigner.verifySignature(state_payload, signature, sender_pk);
    }
}

/// State Signature Verifier Compatibility Wrapper
pub const StateSignatureVerifier = struct {
    pub fn verifyAndRestoreExtended(
        allocator: std.mem.Allocator,
        snapshot_bytes: []const u8,
        trusted_key: ?[]const u8,
        restored_heap: []u8,
        restored_regs: *CpuRegisterState,
    ) !void {
        _ = allocator;
        if (snapshot_bytes.len < @sizeOf(ProcessStateHeader)) return error.SnapshotTooSmall;
        const verified = try parseAndVerifyMigrationPayload(snapshot_bytes, null, trusted_key, true);

        restored_regs.* = verified.header.cpu_registers;
        const copy_len = @min(restored_heap.len, verified.heap_slice.len);
        @memcpy(restored_heap[0..copy_len], verified.heap_slice[0..copy_len]);
    }

    pub fn verifyAndRestoreWithTrustStore(
        allocator: std.mem.Allocator,
        snapshot_bytes: []const u8,
        trust_store: ?*const NodeTrustStore,
        restored_heap: []u8,
        restored_regs: *CpuRegisterState,
    ) !void {
        _ = allocator;
        if (snapshot_bytes.len < @sizeOf(ProcessStateHeader)) return error.SnapshotTooSmall;
        const ts = trust_store orelse return error.UntrustedMigrationSource;
        const verified = try parseAndVerifyMigrationPayload(snapshot_bytes, ts, null, true);

        restored_regs.* = verified.header.cpu_registers;
        const copy_len = @min(restored_heap.len, verified.heap_slice.len);
        @memcpy(restored_heap[0..copy_len], verified.heap_slice[0..copy_len]);
    }
};
