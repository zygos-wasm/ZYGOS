const std = @import("std");
const live = @import("live_migration.zig");

const Blake3 = std.crypto.hash.Blake3;
const Sha256 = std.crypto.hash.sha2.Sha256;
const X25519 = std.crypto.dh.X25519;
const Ed25519 = std.crypto.sign.Ed25519;

pub const HANDSHAKE_HELLO_MAGIC: [8]u8 = "ZYGOSHND".*;
pub const HANDSHAKE_ACK_MAGIC: [8]u8 = "ZYGOSACK".*;
pub const FAST_HANDOFF_MAGIC: [8]u8 = "ZYGOSFST".*;
pub const SESSION_PROTOCOL_VERSION: u32 = 1;

pub const HandshakeHello = extern struct {
    magic: [8]u8 = HANDSHAKE_HELLO_MAGIC,
    version: u32 = SESSION_PROTOCOL_VERSION,
    reserved: u32 = 0,
    sender_pub_key: [32]u8,
    eph_pub_key: [32]u8,
    nonce: [32]u8,
    timestamp_ns: i64,
    signature: [64]u8,
};

pub const HandshakeAck = extern struct {
    magic: [8]u8 = HANDSHAKE_ACK_MAGIC,
    version: u32 = SESSION_PROTOCOL_VERSION,
    reserved: u32 = 0,
    receiver_pub_key: [32]u8,
    eph_pub_key: [32]u8,
    nonce: [32]u8,
    sender_nonce: [32]u8,
    timestamp_ns: i64,
    signature: [64]u8,
};

pub const FastHandoffHeader = extern struct {
    magic: [8]u8 = FAST_HANDOFF_MAGIC,
    version: u32 = SESSION_PROTOCOL_VERSION,
    flags: u32 = 0,
    seq: u64,
    timestamp_ns: i64,
    delta_bytes_len: u32,
    reserved: u32 = 0,
    cpu_registers: live.CpuRegisterState,
    mac: [32]u8,
};

pub const Role = enum {
    sender,
    receiver,
};

fn getTimestampNs() i64 {
    return @intCast(@import("../debug/telemetry.zig").getNsTimestamp());
}

fn deriveSessionKey(
    shared_secret: [32]u8,
    sender_eph_pub: [32]u8,
    receiver_eph_pub: [32]u8,
    sender_nonce: [32]u8,
    receiver_nonce: [32]u8,
    sender_id_pub: [32]u8,
    receiver_id_pub: [32]u8,
) [32]u8 {
    var out: [32]u8 = undefined;
    var hasher = Sha256.init(.{});
    hasher.update("ZYGOS_MIGRATION_SESSION_V1");
    hasher.update(&shared_secret);
    hasher.update(&sender_eph_pub);
    hasher.update(&receiver_eph_pub);
    hasher.update(&sender_nonce);
    hasher.update(&receiver_nonce);
    hasher.update(&sender_id_pub);
    hasher.update(&receiver_id_pub);
    hasher.final(&out);
    return out;
}

fn computeFastMac(key: [32]u8, header_prefix: []const u8, delta_payload: []const u8) [32]u8 {
    var mac: [32]u8 = undefined;
    var hasher = Blake3.init(.{ .key = key });
    hasher.update(header_prefix);
    hasher.update(delta_payload);
    hasher.final(&mac);
    return mac;
}

/// Authenticated live migration session using a one-time Ed25519 + X25519 handshake
/// to derive an ephemeral 32-byte symmetric key, followed by zero-allocation keyed BLAKE3
/// MAC verification and in-place RLE page patching (`< 30us` hot path).
pub const MigrationChannelSession = struct {
    role: Role,
    identity_pub_key: [32]u8,
    peer_pub_key: [32]u8 = @splat(0),
    eph_secret_key: [32]u8 = @splat(0),
    eph_public_key: [32]u8 = @splat(0),
    local_nonce: [32]u8 = @splat(0),
    session_key: [32]u8 = @splat(0),
    authenticated: bool = false,
    next_tx_seq: u64 = 1,
    expected_rx_seq: u64 = 1,
    max_ttl_ns: i64 = 5_000_000_000,

    pub fn deinit(self: *MigrationChannelSession) void {
        std.crypto.secureZero(u8, &self.eph_secret_key);
        std.crypto.secureZero(u8, &self.session_key);
        self.authenticated = false;
    }

    pub fn initUnauthenticated(role: Role) MigrationChannelSession {
        return .{
            .role = role,
            .identity_pub_key = @splat(0),
        };
    }

    /// Initiates a sender-side authenticated session and produces a signed `HandshakeHello`.
    pub fn initSenderHello(sender_kp: Ed25519.KeyPair) !struct { session: MigrationChannelSession, hello: HandshakeHello } {
        const eph = X25519.KeyPair.generate(std.Options.debug_io);
        var nonce: [32]u8 = undefined;
        std.Options.debug_io.random(&nonce);

        var hello = HandshakeHello{
            .sender_pub_key = sender_kp.public_key.toBytes(),
            .eph_pub_key = eph.public_key,
            .nonce = nonce,
            .timestamp_ns = getTimestampNs(),
            .signature = @splat(0),
        };
        const transcript_len = @offsetOf(HandshakeHello, "signature");
        const sig = try sender_kp.sign(std.mem.asBytes(&hello)[0..transcript_len], null);
        hello.signature = sig.toBytes();

        const session = MigrationChannelSession{
            .role = .sender,
            .identity_pub_key = hello.sender_pub_key,
            .eph_secret_key = eph.secret_key,
            .eph_public_key = eph.public_key,
            .local_nonce = nonce,
        };
        return .{ .session = session, .hello = hello };
    }

    /// Verifies the sender's Ed25519 identity against `trust_store`, derives the shared
    /// 32-byte session key via X25519 + SHA-256, and emits a signed `HandshakeAck`.
    pub fn acceptHandshake(
        receiver_kp: Ed25519.KeyPair,
        trust_store: *const live.NodeTrustStore,
        hello: HandshakeHello,
    ) !struct { session: MigrationChannelSession, ack: HandshakeAck } {
        if (!std.mem.eql(u8, &hello.magic, &HANDSHAKE_HELLO_MAGIC)) return error.InvalidMigrationMagic;
        if (hello.version != SESSION_PROTOCOL_VERSION) return error.InvalidMigrationVersion;
        if (!trust_store.isTrustedNode(hello.sender_pub_key)) return error.UntrustedMigrationSource;

        const now_ns = getTimestampNs();
        const age_ns = now_ns - hello.timestamp_ns;
        if (age_ns > 5_000_000_000 or age_ns < -5_000_000_000) return error.MigrationPayloadExpired;

        const hello_transcript_len = @offsetOf(HandshakeHello, "signature");
        try live.Ed25519MigrationSigner.verifySignature(
            std.mem.asBytes(&hello)[0..hello_transcript_len],
            hello.signature,
            hello.sender_pub_key,
        );

        var rx_eph = X25519.KeyPair.generate(std.Options.debug_io);
        defer std.crypto.secureZero(u8, &rx_eph.secret_key);
        var rx_nonce: [32]u8 = undefined;
        std.Options.debug_io.random(&rx_nonce);

        var shared_secret = X25519.scalarmult(rx_eph.secret_key, hello.eph_pub_key) catch return error.InvalidMigrationKeyExchange;
        defer std.crypto.secureZero(u8, &shared_secret);

        const receiver_pub = receiver_kp.public_key.toBytes();
        const session_key = deriveSessionKey(
            shared_secret,
            hello.eph_pub_key,
            rx_eph.public_key,
            hello.nonce,
            rx_nonce,
            hello.sender_pub_key,
            receiver_pub,
        );

        var ack = HandshakeAck{
            .receiver_pub_key = receiver_pub,
            .eph_pub_key = rx_eph.public_key,
            .nonce = rx_nonce,
            .sender_nonce = hello.nonce,
            .timestamp_ns = now_ns,
            .signature = @splat(0),
        };
        const ack_transcript_len = @offsetOf(HandshakeAck, "signature");
        const ack_sig = try receiver_kp.sign(std.mem.asBytes(&ack)[0..ack_transcript_len], null);
        ack.signature = ack_sig.toBytes();

        const session = MigrationChannelSession{
            .role = .receiver,
            .identity_pub_key = receiver_pub,
            .peer_pub_key = hello.sender_pub_key,
            .local_nonce = rx_nonce,
            .session_key = session_key,
            .authenticated = true,
        };
        return .{ .session = session, .ack = ack };
    }

    /// Completes the sender-side handshake after validating the receiver's signed `HandshakeAck`.
    pub fn completeHandshake(
        self: *MigrationChannelSession,
        ack: HandshakeAck,
        trust_store: ?*const live.NodeTrustStore,
    ) !void {
        if (self.role != .sender) return error.InvalidSessionRole;
        if (!std.mem.eql(u8, &ack.magic, &HANDSHAKE_ACK_MAGIC)) return error.InvalidMigrationMagic;
        if (ack.version != SESSION_PROTOCOL_VERSION) return error.InvalidMigrationVersion;
        if (!std.mem.eql(u8, &ack.sender_nonce, &self.local_nonce)) return error.CryptographicSignatureMismatch;
        if (trust_store) |ts| {
            if (!ts.isTrustedNode(ack.receiver_pub_key)) return error.UntrustedMigrationSource;
        }

        const ack_transcript_len = @offsetOf(HandshakeAck, "signature");
        try live.Ed25519MigrationSigner.verifySignature(
            std.mem.asBytes(&ack)[0..ack_transcript_len],
            ack.signature,
            ack.receiver_pub_key,
        );

        var shared_secret = X25519.scalarmult(self.eph_secret_key, ack.eph_pub_key) catch return error.InvalidMigrationKeyExchange;
        defer std.crypto.secureZero(u8, &shared_secret);
        std.crypto.secureZero(u8, &self.eph_secret_key);

        self.session_key = deriveSessionKey(
            shared_secret,
            self.eph_public_key,
            ack.eph_pub_key,
            self.local_nonce,
            ack.nonce,
            self.identity_pub_key,
            ack.receiver_pub_key,
        );
        self.peer_pub_key = ack.receiver_pub_key;
        self.authenticated = true;
    }

    /// Seals a fast handoff packet into `out_buf` with zero heap allocations using the
    /// session's ephemeral 32-byte key and keyed BLAKE3 MAC.
    pub fn sealFastHandoffInto(
        self: *MigrationChannelSession,
        out_buf: []u8,
        delta_payload: []const u8,
        cpu_regs: live.CpuRegisterState,
    ) ![]const u8 {
        if (!self.authenticated) return error.MigrationSessionNotAuthenticated;
        const delta_len = std.math.cast(u32, delta_payload.len) orelse return error.PayloadTooLarge;
        const total_len = @sizeOf(FastHandoffHeader) + delta_payload.len;
        if (out_buf.len < total_len) return error.BufferTooSmall;

        var hdr = FastHandoffHeader{
            .seq = self.next_tx_seq,
            .timestamp_ns = getTimestampNs(),
            .delta_bytes_len = delta_len,
            .cpu_registers = cpu_regs,
            .mac = @splat(0),
        };
        const prefix_len = @offsetOf(FastHandoffHeader, "mac");
        hdr.mac = computeFastMac(self.session_key, std.mem.asBytes(&hdr)[0..prefix_len], delta_payload);
        self.next_tx_seq += 1;

        @memcpy(out_buf[0..@sizeOf(FastHandoffHeader)], std.mem.asBytes(&hdr));
        if (delta_payload.len > 0) {
            @memcpy(out_buf[@sizeOf(FastHandoffHeader)..total_len], delta_payload);
        }
        return out_buf[0..total_len];
    }

    /// Verifies the packet MAC using the established session key and patches `restored_heap`
    /// in-place with zero heap allocations.
    pub fn transferAuthenticatedHandoffFast(
        self: *MigrationChannelSession,
        packet: []const u8,
        restored_heap: []u8,
        restored_regs: *live.CpuRegisterState,
    ) !live.MigrationHandoffProtocol.HandoffResult {
        const t_start = @import("../debug/telemetry.zig").getNsTimestamp();
        if (!self.authenticated) return error.MigrationSessionNotAuthenticated;
        if (packet.len < @sizeOf(FastHandoffHeader)) return error.PayloadTooSmall;

        var hdr: FastHandoffHeader = undefined;
        @memcpy(std.mem.asBytes(&hdr), packet[0..@sizeOf(FastHandoffHeader)]);

        if (!std.mem.eql(u8, &hdr.magic, &FAST_HANDOFF_MAGIC)) return error.InvalidMigrationMagic;
        if (hdr.version != SESSION_PROTOCOL_VERSION) return error.InvalidMigrationVersion;

        const expected_len = std.math.add(usize, @sizeOf(FastHandoffHeader), hdr.delta_bytes_len) catch return error.PayloadCorrupted;
        if (packet.len != expected_len) return error.PayloadCorrupted;

        if (hdr.seq < self.expected_rx_seq) return error.MigrationReplayDetected;
        if (hdr.timestamp_ns != 0) {
            const now_ns: i64 = @intCast(t_start);
            const age_ns = now_ns - hdr.timestamp_ns;
            if (age_ns > self.max_ttl_ns or age_ns < -self.max_ttl_ns) {
                return error.MigrationPayloadExpired;
            }
        }

        const prefix_len = @offsetOf(FastHandoffHeader, "mac");
        const delta_slice = packet[@sizeOf(FastHandoffHeader)..expected_len];
        const expected_mac = computeFastMac(self.session_key, packet[0..prefix_len], delta_slice);
        if (!std.crypto.timing_safe.eql([32]u8, expected_mac, hdr.mac)) {
            return error.CryptographicSignatureMismatch;
        }

        try live.MemoryDeltaCompressor.applyDeltaInPlace(restored_heap, delta_slice);
        self.expected_rx_seq = hdr.seq + 1;
        restored_regs.* = hdr.cpu_registers;

        const t_end = @import("../debug/telemetry.zig").getNsTimestamp();
        const duration_ns: u64 = if (t_end >= t_start) t_end - t_start else 0;
        return .{
            .success = true,
            .handoff_duration_ns = duration_ns,
        };
    }

    pub const OpenedHandoff = struct {
        header: FastHandoffHeader,
        delta: []const u8,
    };

    /// Verifies a fast handoff packet exactly like
    /// `transferAuthenticatedHandoffFast` (magic, version, length,
    /// replay window, TTL, keyed BLAKE3 MAC) but neither applies the
    /// delta nor consumes the packet: the sequence advances only when
    /// the caller commits the handoff by other means. Connection
    /// migration uses this to authenticate a packet before adopting the
    /// descriptor that arrived with it.
    pub fn openFastHandoff(
        self: *MigrationChannelSession,
        packet: []const u8,
    ) !OpenedHandoff {
        if (!self.authenticated) return error.MigrationSessionNotAuthenticated;
        if (packet.len < @sizeOf(FastHandoffHeader)) return error.PayloadTooSmall;

        var hdr: FastHandoffHeader = undefined;
        @memcpy(std.mem.asBytes(&hdr), packet[0..@sizeOf(FastHandoffHeader)]);

        if (!std.mem.eql(u8, &hdr.magic, &FAST_HANDOFF_MAGIC)) return error.InvalidMigrationMagic;
        if (hdr.version != SESSION_PROTOCOL_VERSION) return error.InvalidMigrationVersion;

        const expected_len = std.math.add(usize, @sizeOf(FastHandoffHeader), hdr.delta_bytes_len) catch return error.PayloadCorrupted;
        if (packet.len != expected_len) return error.PayloadCorrupted;

        if (hdr.seq < self.expected_rx_seq) return error.MigrationReplayDetected;
        if (hdr.timestamp_ns != 0) {
            const now_ns = getTimestampNs();
            const age_ns = now_ns - hdr.timestamp_ns;
            if (age_ns > self.max_ttl_ns or age_ns < -self.max_ttl_ns) {
                return error.MigrationPayloadExpired;
            }
        }

        const prefix_len = @offsetOf(FastHandoffHeader, "mac");
        const delta_slice = packet[@sizeOf(FastHandoffHeader)..expected_len];
        const expected_mac = computeFastMac(self.session_key, packet[0..prefix_len], delta_slice);
        if (!std.crypto.timing_safe.eql([32]u8, expected_mac, hdr.mac)) {
            return error.CryptographicSignatureMismatch;
        }

        return .{ .header = hdr, .delta = delta_slice };
    }
};
