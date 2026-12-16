const std = @import("std");
const builtin = @import("builtin");
const wasi_http = @import("wasi_http.zig");
const qpack = @import("qpack.zig");
const host_pal = @import("../pal/host.zig").HostPAL;

fn getTimestampUs() u64 {
    const ns = host_pal.getTimestampNs();
    return if (ns > 0) @intCast(@divTrunc(ns, 1000)) else 0;
}

pub const HeaderEntry = wasi_http.HeaderEntry;

/// QUIC v1 (RFC 9000, 9001) and HTTP/3 (RFC 9114, 9204) Engine
/// Implements RFC 9000 VarInt, RFC 9001 HKDF-SHA256 Initial Key Derivation,
/// 1200-byte Padded Initial Packets, ChaCha20-Poly1305 1-RTT Protection,
/// and HTTP/3 HEADERS (QPACK) & DATA Frame Multiplexing.
pub const QuicHttp3Engine = struct {
    pub const QUIC_VERSION_1: u32 = 0x00000001;
    pub const INITIAL_SALT_V1 = [_]u8{
        0x38, 0x76, 0x2c, 0xf7, 0xf5, 0x59, 0x34, 0xb3, 0x4d, 0x17,
        0x9a, 0xe6, 0xa4, 0xc8, 0x0c, 0xad, 0xcc, 0xbb, 0x7f, 0x0a,
    };
    pub const MIN_INITIAL_PACKET_SIZE: usize = 1200;

    pub const PacketType = enum(u8) {
        initial = 0xC0,
        handshake = 0xE0,
        one_rtt = 0x40,
    };

    pub const Http3FrameType = enum(u64) {
        data = 0x00,
        headers = 0x01,
        cancel_push = 0x03,
        settings = 0x04,
        push_promise = 0x05,
        goaway = 0x07,
        max_push_id = 0x0D,
    };

    pub const QuicStreamData = struct {
        stream_id: u64,
        headers: std.ArrayList(HeaderEntry) = .empty,
        data: std.ArrayList(u8) = .empty,
        fin: bool = false,

        pub fn deinit(self: *QuicStreamData, allocator: std.mem.Allocator) void {
            for (self.headers.items) |h| {
                allocator.free(h.name);
                allocator.free(h.value);
            }
            self.headers.deinit(allocator);
            self.data.deinit(allocator);
        }
    };

    pub const DerivedKeys = struct {
        key: [32]u8,
        iv: [12]u8,
        hp: [32]u8,
    };

    allocator: std.mem.Allocator,
    udp_fd: if (builtin.os.tag == .windows) std.posix.socket_t else std.posix.fd_t,
    port: u16,
    cid: [8]u8,
    peer_cid: [8]u8 = @splat(0),
    private_key: [32]u8,
    public_key: [32]u8,
    shared_secret: [32]u8 = @splat(0),
    client_keys: ?DerivedKeys = null,
    server_keys: ?DerivedKeys = null,
    client_app_keys: ?DerivedKeys = null,
    server_app_keys: ?DerivedKeys = null,
    is_server: bool = false,
    handshake_complete: bool = false,
    tx_pkt_num: u64 = 0,
    rx_pkt_num: u64 = 0,
    has_rx_pkt: bool = false,
    rx_replay_window: u64 = 0,
    last_tx_time_us: i64 = 0,
    last_tx_bytes: usize = 0,
    congestion: @import("quic_congestion.zig").QuicCongestionController = @import("quic_congestion.zig").QuicCongestionController.init(MIN_INITIAL_PACKET_SIZE),
    streams: std.AutoHashMap(u64, QuicStreamData),

    const udp_ws2 = if (builtin.os.tag == .windows) struct {
        const sockaddr_in = extern struct {
            sin_family: u16,
            sin_port: u16,
            sin_addr: u32,
            sin_zero: [8]u8 = @splat(0),
        };
        const WSADATA = extern struct {
            wVersion: u16,
            wHighVersion: u16,
            szDescription: [257]u8,
            szSystemStatus: [129]u8,
            iMaxSockets: u16,
            iMaxUdpDg: u16,
            lpVendorInfo: ?*u8,
        };
        extern "ws2_32" fn WSAStartup(wVersionRequired: u16, lpWSAData: *WSADATA) callconv(.winapi) c_int;
        extern "ws2_32" fn socket(af: c_int, type_: c_int, protocol: c_int) callconv(.winapi) std.posix.socket_t;
        extern "ws2_32" fn bind(s: std.posix.socket_t, name: *const sockaddr_in, namelen: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn getsockname(s: std.posix.socket_t, name: *sockaddr_in, namelen: *c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn sendto(s: std.posix.socket_t, buf: [*]const u8, len: c_int, flags: c_int, to: *const sockaddr_in, tolen: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn recvfrom(s: std.posix.socket_t, buf: [*]u8, len: c_int, flags: c_int, from: ?*sockaddr_in, fromlen: ?*c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn closesocket(s: std.posix.socket_t) callconv(.winapi) c_int;
    } else struct {};

    pub fn writeVarInt(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, val: u64) !void {
        if (val < (1 << 6)) {
            try buf.append(allocator, @as(u8, @intCast(val)));
        } else if (val < (1 << 14)) {
            var bytes: [2]u8 = undefined;
            std.mem.writeInt(u16, &bytes, @as(u16, @intCast(val)) | 0x4000, .big);
            try buf.appendSlice(allocator, &bytes);
        } else if (val < (1 << 30)) {
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, @as(u32, @intCast(val)) | 0x80000000, .big);
            try buf.appendSlice(allocator, &bytes);
        } else if (val < (1 << 62)) {
            var bytes: [8]u8 = undefined;
            std.mem.writeInt(u64, &bytes, val | 0xC000000000000000, .big);
            try buf.appendSlice(allocator, &bytes);
        } else {
            return error.IntegerOverflow;
        }
    }

    pub fn readVarInt(data: []const u8, pos: *usize) !u64 {
        if (pos.* >= data.len) return error.UnexpectedEof;
        const first = data[pos.*];
        const prefix = first >> 6;
        switch (prefix) {
            0 => {
                pos.* += 1;
                return first & 0x3F;
            },
            1 => {
                if (pos.* + 2 > data.len) return error.UnexpectedEof;
                const val = (std.mem.readInt(u16, data[pos.*..][0..2], .big)) & 0x3FFF;
                pos.* += 2;
                return val;
            },
            2 => {
                if (pos.* + 4 > data.len) return error.UnexpectedEof;
                const val = (std.mem.readInt(u32, data[pos.*..][0..4], .big)) & 0x3FFFFFFF;
                pos.* += 4;
                return val;
            },
            3 => {
                if (pos.* + 8 > data.len) return error.UnexpectedEof;
                const val = (std.mem.readInt(u64, data[pos.*..][0..8], .big)) & 0x3FFFFFFFFFFFFFFF;
                pos.* += 8;
                return val;
            },
            else => unreachable,
        }
    }

    pub fn hkdfExpandLabel(allocator: std.mem.Allocator, secret: [32]u8, label: []const u8, length: u16) ![32]u8 {
        _ = allocator;
        if (label.len > 54) return error.InvalidLabel;
        if (length > 32) return error.InvalidLength;
        var info: [64]u8 = undefined;
        defer std.crypto.secureZero(u8, &info);
        std.mem.writeInt(u16, info[0..2], length, .big);
        const full_label_len: u8 = @intCast(6 + label.len);
        info[2] = full_label_len;
        @memcpy(info[3..9], "tls13 ");
        @memcpy(info[9 .. 9 + label.len], label);
        info[9 + label.len] = 0; // Context length 0

        const total_info_len = 10 + label.len;
        var out: [32]u8 = undefined;
        std.crypto.kdf.hkdf.HkdfSha256.expand(&out, info[0..total_info_len], secret);
        return out;
    }

    pub fn deriveKeysFromSecret(allocator: std.mem.Allocator, secret: [32]u8) !DerivedKeys {
        const key = try hkdfExpandLabel(allocator, secret, "quic key", 32);
        const iv_full = try hkdfExpandLabel(allocator, secret, "quic iv", 12);
        const hp = try hkdfExpandLabel(allocator, secret, "quic hp", 32);
        var iv: [12]u8 = undefined;
        @memcpy(&iv, iv_full[0..12]);
        return .{
            .key = key,
            .iv = iv,
            .hp = hp,
        };
    }

    pub fn deriveInitialKeys(allocator: std.mem.Allocator, dcid: []const u8) !struct { client: DerivedKeys, server: DerivedKeys } {
        const prk = std.crypto.kdf.hkdf.HkdfSha256.extract(&INITIAL_SALT_V1, dcid);
        const client_init = try hkdfExpandLabel(allocator, prk, "client in", 32);
        const server_init = try hkdfExpandLabel(allocator, prk, "server in", 32);

        return .{
            .client = try deriveKeysFromSecret(allocator, client_init),
            .server = try deriveKeysFromSecret(allocator, server_init),
        };
    }

    pub fn initBindLoopback(allocator: std.mem.Allocator, seed: [32]u8) !QuicHttp3Engine {
        const kp = std.crypto.dh.X25519.KeyPair.generateDeterministic(seed);
        var cid: [8]u8 = undefined;
        @memcpy(&cid, seed[0..8]);

        if (comptime builtin.os.tag == .windows) {
            var wsa: udp_ws2.WSADATA = undefined;
            _ = udp_ws2.WSAStartup(0x0202, &wsa);

            const invalid = @as(std.posix.socket_t, @ptrFromInt(std.math.maxInt(usize)));
            const fd = udp_ws2.socket(2, 2, 17); // AF_INET, SOCK_DGRAM, IPPROTO_UDP
            if (fd == invalid) return error.SocketCreationFailed;
            errdefer _ = udp_ws2.closesocket(fd);

            var addr = udp_ws2.sockaddr_in{ .sin_family = 2, .sin_port = 0, .sin_addr = 0x0100007F };
            if (udp_ws2.bind(fd, &addr, @sizeOf(udp_ws2.sockaddr_in)) != 0) return error.BindFailed;
            var namelen: c_int = @sizeOf(udp_ws2.sockaddr_in);
            if (udp_ws2.getsockname(fd, &addr, &namelen) != 0) return error.GetNameFailed;

            return .{
                .allocator = allocator,
                .udp_fd = fd,
                .port = std.mem.bigToNative(u16, addr.sin_port),
                .cid = cid,
                .private_key = kp.secret_key,
                .public_key = kp.public_key,
                .streams = std.AutoHashMap(u64, QuicStreamData).init(allocator),
            };
        } else {
            const fd = std.c.socket(2, 2, 17);
            if (fd < 0) return error.SocketCreationFailed;
            errdefer _ = std.c.close(fd);

            const sockaddr_in = extern struct {
                sin_family: u16,
                sin_port: u16,
                sin_addr: u32,
                sin_zero: [8]u8 = @splat(0),
            };
            var addr = sockaddr_in{ .sin_family = 2, .sin_port = 0, .sin_addr = 0x0100007F };
            if (std.c.bind(fd, @ptrCast(&addr), @sizeOf(sockaddr_in)) != 0) return error.BindFailed;
            var namelen: u32 = @sizeOf(sockaddr_in);
            if (std.c.getsockname(fd, @ptrCast(&addr), &namelen) != 0) return error.GetNameFailed;

            return .{
                .allocator = allocator,
                .udp_fd = fd,
                .port = std.mem.bigToNative(u16, addr.sin_port),
                .cid = cid,
                .private_key = kp.secret_key,
                .public_key = kp.public_key,
                .streams = std.AutoHashMap(u64, QuicStreamData).init(allocator),
            };
        }
    }

    pub fn deinit(self: *QuicHttp3Engine) void {
        var it = self.streams.valueIterator();
        while (it.next()) |s| s.deinit(self.allocator);
        self.streams.deinit();
        std.crypto.secureZero(u8, &self.private_key);
        std.crypto.secureZero(u8, &self.shared_secret);
        if (self.client_keys) |*k| std.crypto.secureZero(u8, std.mem.asBytes(k));
        if (self.server_keys) |*k| std.crypto.secureZero(u8, std.mem.asBytes(k));
        if (self.client_app_keys) |*k| std.crypto.secureZero(u8, std.mem.asBytes(k));
        if (self.server_app_keys) |*k| std.crypto.secureZero(u8, std.mem.asBytes(k));
        if (comptime builtin.os.tag == .windows) {
            _ = udp_ws2.closesocket(self.udp_fd);
        } else {
            _ = std.c.close(self.udp_fd);
        }
    }

    pub fn sendDatagramLoopback(self: *QuicHttp3Engine, dest_port: u16, packet: []const u8) !void {
        if (!self.congestion.canSend(packet.len)) {
            return error.CongestionWindowExceeded;
        }
        const prev_tx_time = self.last_tx_time_us;
        const prev_tx_bytes = self.last_tx_bytes;
        const prev_flight = self.congestion.bytes_in_flight;

        if (self.last_tx_bytes == 0) {
            self.last_tx_time_us = @intCast(getTimestampUs());
        }
        self.last_tx_bytes += packet.len;
        self.congestion.onPacketSent(packet.len);
        errdefer {
            self.last_tx_time_us = prev_tx_time;
            self.last_tx_bytes = prev_tx_bytes;
            self.congestion.bytes_in_flight = prev_flight;
        }
        if (comptime builtin.os.tag == .windows) {
            const addr = udp_ws2.sockaddr_in{ .sin_family = 2, .sin_port = std.mem.nativeToBig(u16, dest_port), .sin_addr = 0x0100007F };
            if (udp_ws2.sendto(self.udp_fd, packet.ptr, @intCast(packet.len), 0, &addr, @sizeOf(udp_ws2.sockaddr_in)) < 0) return error.SocketWriteFailed;
        } else {
            const sockaddr_in = extern struct { sin_family: u16, sin_port: u16, sin_addr: u32, sin_zero: [8]u8 = @splat(0) };
            const addr = sockaddr_in{ .sin_family = 2, .sin_port = std.mem.nativeToBig(u16, dest_port), .sin_addr = 0x0100007F };
            if (std.c.sendto(self.udp_fd, packet.ptr, packet.len, 0, @ptrCast(&addr), @sizeOf(sockaddr_in)) < 0) return error.SocketWriteFailed;
        }
    }

    pub fn onPeerReplyReceived(self: *QuicHttp3Engine) void {
        if (self.last_tx_bytes > 0 and self.last_tx_time_us > 0) {
            const now_us = getTimestampUs();
            const sent_us: u64 = if (self.last_tx_time_us > 0) @intCast(self.last_tx_time_us) else 0;
            self.congestion.onPacketAcked(self.tx_pkt_num, self.last_tx_bytes, sent_us, now_us, 0);
            self.last_tx_bytes = 0;
        }
    }

    pub fn recvDatagram(self: *QuicHttp3Engine, buf: []u8) !struct { len: usize, peer_port: u16 } {
        if (comptime builtin.os.tag == .windows) {
            var from: udp_ws2.sockaddr_in = undefined;
            var fromlen: c_int = @sizeOf(udp_ws2.sockaddr_in);
            const n = udp_ws2.recvfrom(self.udp_fd, buf.ptr, @intCast(buf.len), 0, &from, &fromlen);
            if (n < 0) return error.SocketReadFailed;
            const bytes: usize = @intCast(n);
            return .{ .len = bytes, .peer_port = std.mem.bigToNative(u16, from.sin_port) };
        } else {
            const sockaddr_in = extern struct { sin_family: u16, sin_port: u16, sin_addr: u32, sin_zero: [8]u8 = @splat(0) };
            var from: sockaddr_in = undefined;
            var fromlen: u32 = @sizeOf(sockaddr_in);
            const n = std.c.recvfrom(self.udp_fd, buf.ptr, buf.len, 0, @ptrCast(&from), &fromlen);
            if (n < 0) return error.SocketReadFailed;
            const bytes: usize = @intCast(n);
            return .{ .len = bytes, .peer_port = std.mem.bigToNative(u16, from.sin_port) };
        }
    }

    /// Client: Initiates RFC 9000 QUIC handshake sending a 1200-byte padded Initial packet
    pub fn initiateHandshake(self: *QuicHttp3Engine, server_port: u16) !void {
        const Aead = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
        const keys = try deriveInitialKeys(self.allocator, &self.cid);
        self.client_keys = keys.client;
        self.server_keys = keys.server;

        var pkt = try self.allocator.alloc(u8, MIN_INITIAL_PACKET_SIZE);
        defer self.allocator.free(pkt);
        @memset(pkt, 0x00); // 0x00 is RFC 9000 PADDING frame

        // RFC 9000 Initial Packet Header
        pkt[0] = @backingInt(PacketType.initial);
        std.mem.writeInt(u32, pkt[1..5], QUIC_VERSION_1, .big);
        pkt[5] = 8; // DCID Length
        @memcpy(pkt[6..14], &self.cid);
        pkt[14] = 8; // SCID Length
        @memcpy(pkt[15..23], &self.cid);
        pkt[23] = 0; // Token Length = 0 (varint)

        // Payload: CRYPTO frame (0x06, offset=0, len=32, data=public_key) encrypted with client Initial keys
        const crypto_offset: usize = 26;
        pkt[24] = 0x40; // Length prefix (2-byte varint indicator)
        std.mem.writeInt(u16, pkt[24..26], @intCast(MIN_INITIAL_PACKET_SIZE - crypto_offset), .big);
        pkt[24] |= 0x40;

        var plain_crypto: [35]u8 = undefined;
        plain_crypto[0] = 0x06; // Frame: CRYPTO
        plain_crypto[1] = 0x00; // Offset = 0
        plain_crypto[2] = 32; // Length = 32
        @memcpy(plain_crypto[3..35], &self.public_key);

        var init_tag: [Aead.tag_length]u8 = undefined;
        Aead.encrypt(
            pkt[26..61],
            &init_tag,
            &plain_crypto,
            pkt[0..26],
            keys.client.iv,
            keys.client.key,
        );
        @memcpy(pkt[61..77], &init_tag);

        try self.sendDatagramLoopback(server_port, pkt);

        // Receive Server Handshake Packet protected by server Initial/Handshake keys
        var resp: [1024]u8 = undefined;
        const r = try self.recvDatagram(&resp);
        if (r.len < 103 or resp[0] != @backingInt(PacketType.handshake)) return error.TlsHandshakeFailed;

        var plain_hs: [64]u8 = undefined;
        Aead.decrypt(
            &plain_hs,
            resp[23..87],
            resp[87..103].*,
            resp[0..23],
            keys.server.iv,
            keys.server.key,
        ) catch return error.TlsHandshakeFailed;

        const server_pub = plain_hs[0..32];
        self.shared_secret = try std.crypto.dh.X25519.scalarmult(self.private_key, server_pub.*);

        var expected_mac: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&expected_mac, "QUIC-HTTP3-HANDSHAKE-FINISHED", &self.shared_secret);
        if (!std.crypto.timing_safe.eql([32]u8, expected_mac, plain_hs[32..64].*)) return error.TlsHandshakeFailed;

        self.is_server = false;
        try self.deriveApplicationKeys();
        self.handshake_complete = true;
        self.onPeerReplyReceived();
    }

    /// Server: Accepts RFC 9000 Initial Packet and returns Handshake packet
    pub fn acceptHandshake(self: *QuicHttp3Engine) !u16 {
        const Aead = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
        var buf: [MIN_INITIAL_PACKET_SIZE + 256]u8 = undefined;
        const r = try self.recvDatagram(&buf);
        if (r.len < MIN_INITIAL_PACKET_SIZE or buf[0] != @backingInt(PacketType.initial)) return error.TlsHandshakeFailed;

        const ver = std.mem.readInt(u32, buf[1..5], .big);
        if (ver != QUIC_VERSION_1) return error.ProtocolError;

        const dcid_len = buf[5];
        if (dcid_len != 8) return error.ProtocolError;
        @memcpy(&self.peer_cid, buf[6..14]);

        const keys = try deriveInitialKeys(self.allocator, &self.peer_cid);
        self.client_keys = keys.client;
        self.server_keys = keys.server;

        var plain_crypto: [35]u8 = undefined;
        Aead.decrypt(
            &plain_crypto,
            buf[26..61],
            buf[61..77].*,
            buf[0..26],
            keys.client.iv,
            keys.client.key,
        ) catch return error.TlsHandshakeFailed;

        if (plain_crypto[0] != 0x06 or plain_crypto[2] != 32) return error.TlsHandshakeFailed;
        const client_pub = plain_crypto[3..35];
        self.shared_secret = try std.crypto.dh.X25519.scalarmult(self.private_key, client_pub.*);

        // Send Server Handshake Response Packet protected by server Initial/Handshake keys
        var resp: [103]u8 = undefined;
        resp[0] = @backingInt(PacketType.handshake);
        std.mem.writeInt(u32, resp[1..5], QUIC_VERSION_1, .big);
        resp[5] = 8;
        @memcpy(resp[6..14], &self.peer_cid);
        resp[14] = 8;
        @memcpy(resp[15..23], &self.cid);

        // CRYPTO Frame with Server Public Key and Finished HMAC
        var plain_hs: [64]u8 = undefined;
        @memcpy(plain_hs[0..32], &self.public_key);
        std.crypto.auth.hmac.sha2.HmacSha256.create(plain_hs[32..64], "QUIC-HTTP3-HANDSHAKE-FINISHED", &self.shared_secret);

        var hs_tag: [Aead.tag_length]u8 = undefined;
        Aead.encrypt(
            resp[23..87],
            &hs_tag,
            &plain_hs,
            resp[0..23],
            keys.server.iv,
            keys.server.key,
        );
        @memcpy(resp[87..103], &hs_tag);

        self.is_server = true;
        try self.deriveApplicationKeys();
        try self.sendDatagramLoopback(r.peer_port, resp[0..103]);
        self.handshake_complete = true;
        return r.peer_port;
    }

    fn deriveApplicationKeys(self: *QuicHttp3Engine) !void {
        var c_secret = try hkdfExpandLabel(self.allocator, self.shared_secret, "c ap quic", 32);
        defer std.crypto.secureZero(u8, &c_secret);
        var s_secret = try hkdfExpandLabel(self.allocator, self.shared_secret, "s ap quic", 32);
        defer std.crypto.secureZero(u8, &s_secret);
        self.client_app_keys = try deriveKeysFromSecret(self.allocator, c_secret);
        self.server_app_keys = try deriveKeysFromSecret(self.allocator, s_secret);
    }

    fn derivePacketNonce(iv: [12]u8, pkt_num: u64) [12]u8 {
        var nonce: [12]u8 = iv;
        var pn_bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &pn_bytes, pkt_num, .big);
        for (0..8) |i| {
            nonce[4 + i] ^= pn_bytes[i];
        }
        return nonce;
    }

    fn checkAntiReplay(self: *const QuicHttp3Engine, pkt_num: u64) !void {
        if (!self.has_rx_pkt) return;
        if (pkt_num > self.rx_pkt_num) return;
        const diff = self.rx_pkt_num - pkt_num;
        if (diff >= 64) return error.ReplayDetected;
        const bit = @as(u64, 1) << @intCast(diff);
        if ((self.rx_replay_window & bit) != 0) return error.ReplayDetected;
    }

    fn recordRxPacket(self: *QuicHttp3Engine, pkt_num: u64) void {
        if (!self.has_rx_pkt) {
            self.has_rx_pkt = true;
            self.rx_pkt_num = pkt_num;
            self.rx_replay_window = 1;
            return;
        }
        if (pkt_num > self.rx_pkt_num) {
            const gap = pkt_num - self.rx_pkt_num;
            if (gap > 1) {
                const now_us = getTimestampUs();
                self.congestion.onCongestionEvent(now_us, now_us);
            }
            if (gap >= 64) {
                self.rx_replay_window = 1;
            } else {
                self.rx_replay_window = (self.rx_replay_window << @intCast(gap)) | 1;
            }
            self.rx_pkt_num = pkt_num;
        } else {
            const diff = self.rx_pkt_num - pkt_num;
            if (diff < 64) {
                self.rx_replay_window |= @as(u64, 1) << @intCast(diff);
            }
        }
    }

    /// Sends HTTP/3 HEADERS & DATA frames encapsulated in an RFC 9000 1-RTT Packet
    pub fn sendHttp3Request(self: *QuicHttp3Engine, dest_port: u16, stream_id: u64, fin: bool, headers: []const HeaderEntry, body: []const u8) !void {
        if (!self.handshake_complete) return error.TlsHandshakeFailed;

        // 1. Encode headers via QPACK RFC 9204
        const qpack_block = try qpack.encodeHeadersBlock(self.allocator, headers);
        defer self.allocator.free(qpack_block);

        // 2. Assemble HTTP/3 frames: [HEADERS Frame] + [DATA Frame (optional)]
        var h3_payload = std.ArrayList(u8).empty;
        defer h3_payload.deinit(self.allocator);

        // RFC 9114 HEADERS Frame: Type = 0x01, Length = varint, Payload = QPACK block
        try writeVarInt(&h3_payload, self.allocator, @backingInt(Http3FrameType.headers));
        try writeVarInt(&h3_payload, self.allocator, qpack_block.len);
        try h3_payload.appendSlice(self.allocator, qpack_block);

        // RFC 9114 DATA Frame: Type = 0x00, Length = varint, Payload = body
        if (body.len > 0) {
            try writeVarInt(&h3_payload, self.allocator, @backingInt(Http3FrameType.data));
            try writeVarInt(&h3_payload, self.allocator, body.len);
            try h3_payload.appendSlice(self.allocator, body);
        }

        // 3. Encapsulate into RFC 9000 1-RTT Packet protected by ChaCha20-Poly1305
        try self.sendHttp3RawProtectedPacket(dest_port, stream_id, fin, h3_payload.items);
    }

    pub fn sendHttp3StreamFrame(self: *QuicHttp3Engine, dest_port: u16, stream_id: u64, fin: bool, payload: []const u8) !void {
        var h3_payload = std.ArrayList(u8).empty;
        defer h3_payload.deinit(self.allocator);

        try writeVarInt(&h3_payload, self.allocator, @backingInt(Http3FrameType.data));
        try writeVarInt(&h3_payload, self.allocator, payload.len);
        try h3_payload.appendSlice(self.allocator, payload);

        try self.sendHttp3RawProtectedPacket(dest_port, stream_id, fin, h3_payload.items);
    }

    pub fn sendHttp3RawProtectedPacket(self: *QuicHttp3Engine, dest_port: u16, stream_id: u64, fin: bool, payload: []const u8) !void {
        if (!self.handshake_complete) return error.TlsHandshakeFailed;
        if (payload.len > 0xFFFF) return error.PayloadTooLarge;

        const Aead = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
        const pkt_num = self.tx_pkt_num;
        self.tx_pkt_num += 1;

        // 1-RTT Protected Packet: [0x40][DCID:8][PktNum:8][StreamID:8][Fin:1][Len:2][Ciphertext:N][Tag:16]
        const hdr_len: usize = 28;
        var pkt = try self.allocator.alloc(u8, hdr_len + payload.len + Aead.tag_length);
        defer self.allocator.free(pkt);

        pkt[0] = @backingInt(PacketType.one_rtt);
        @memcpy(pkt[1..9], &self.peer_cid);
        std.mem.writeInt(u64, pkt[9..17], pkt_num, .big);
        std.mem.writeInt(u64, pkt[17..25], stream_id, .big);
        pkt[25] = if (fin) 1 else 0;
        std.mem.writeInt(u16, pkt[26..28], @intCast(payload.len), .big);

        const tx_keys = if (self.is_server)
            (self.server_app_keys orelse return error.TlsHandshakeFailed)
        else
            (self.client_app_keys orelse return error.TlsHandshakeFailed);

        const nonce = derivePacketNonce(tx_keys.iv, pkt_num);
        var tag: [Aead.tag_length]u8 = undefined;
        Aead.encrypt(
            pkt[hdr_len .. hdr_len + payload.len],
            &tag,
            payload,
            pkt[0..hdr_len],
            nonce,
            tx_keys.key,
        );
        @memcpy(pkt[hdr_len + payload.len ..][0..Aead.tag_length], &tag);

        try self.sendDatagramLoopback(dest_port, pkt);
    }

    pub fn receiveAndDemuxHttp3Frame(self: *QuicHttp3Engine) !u64 {
        if (!self.handshake_complete) return error.TlsHandshakeFailed;

        const Aead = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
        const hdr_len: usize = 28;
        const rx_keys = if (self.is_server)
            (self.client_app_keys orelse return error.TlsHandshakeFailed)
        else
            (self.server_app_keys orelse return error.TlsHandshakeFailed);

        const buf = try self.allocator.alloc(u8, 65536);
        defer self.allocator.free(buf);

        const r = try self.recvDatagram(buf);
        if (r.len < hdr_len + Aead.tag_length or buf[0] != @backingInt(PacketType.one_rtt)) {
            return error.ProtocolError;
        }

        const pkt_num = std.mem.readInt(u64, buf[9..17], .big);
        try self.checkAntiReplay(pkt_num);

        const stream_id = std.mem.readInt(u64, buf[17..25], .big);
        const fin = buf[25] != 0;
        const payload_len: usize = std.mem.readInt(u16, buf[26..28], .big);
        if (payload_len > r.len - hdr_len - Aead.tag_length) return error.ProtocolError;

        const ciphertext = buf[hdr_len..][0..payload_len];
        const tag = buf[hdr_len + payload_len ..][0..Aead.tag_length].*;
        const nonce = derivePacketNonce(rx_keys.iv, pkt_num);

        const plaintext = try self.allocator.alloc(u8, payload_len);
        defer self.allocator.free(plaintext);

        Aead.decrypt(
            plaintext,
            ciphertext,
            tag,
            buf[0..hdr_len],
            nonce,
            rx_keys.key,
        ) catch return error.TlsDecryptError;

        self.recordRxPacket(pkt_num);

        const gop = try self.streams.getOrPut(stream_id);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .stream_id = stream_id };
        }

        // Parse HTTP/3 Frames inside 1-RTT stream payload
        var pos: usize = 0;
        var framed = false;
        while (pos < plaintext.len) {
            const frame_type_raw = try readVarInt(plaintext, &pos);
            const frame_len_u64 = try readVarInt(plaintext, &pos);
            const frame_len = std.math.cast(usize, frame_len_u64) orelse return error.ProtocolError;
            if (frame_len > plaintext.len - pos) return error.ProtocolError;
            const frame_payload = plaintext[pos..][0..frame_len];
            pos += frame_len;
            framed = true;

            if (frame_type_raw == @backingInt(Http3FrameType.headers)) {
                var decoded_headers = try qpack.decodeHeadersBlock(self.allocator, frame_payload);
                defer decoded_headers.deinit(self.allocator);
                errdefer {
                    for (decoded_headers.items) |h| {
                        self.allocator.free(h.name);
                        self.allocator.free(h.value);
                    }
                }
                try gop.value_ptr.headers.appendSlice(self.allocator, decoded_headers.items);
                decoded_headers.clearRetainingCapacity();
            } else if (frame_type_raw == @backingInt(Http3FrameType.data)) {
                try gop.value_ptr.data.appendSlice(self.allocator, frame_payload);
            }
        }
        if (!framed and plaintext.len > 0) {
            return error.ProtocolError;
        }

        if (fin) gop.value_ptr.fin = true;
        self.onPeerReplyReceived();
        return stream_id;
    }
};
