//! async/migration.zig - Socket State Migration and Cryptographic Handover
const std = @import("std");
const builtin = @import("builtin");
const os = @import("os.zig");
const is_unsupported = os.is_unsupported;
const getRandomBytes = os.getRandomBytes;
const socket_mod = @import("socket.zig");
const AsyncSocket = socket_mod.AsyncSocket;
const SocketType = AsyncSocket.SocketType;
const SocketState = AsyncSocket.SocketState;
const tls_mod = @import("tls.zig");
const TlsConnection = tls_mod.TlsConnection;
const TLSSecretsState = tls_mod.TLSSecretsState;

/// Serializes socket state (buffers, TLS session secrets) for
/// migration, always encrypted under `migration_key` with
/// AES-256-GCM. The key is a required value, not an option: an
/// earlier form of this function returned the state in plaintext
/// when no key was given, which put live TLS secrets on the wire in
/// the clear. There is no plaintext form anymore.
pub fn serializeMigration(self: *AsyncSocket, allocator: std.mem.Allocator, migration_key: [32]u8) ![]const u8 {
    self.lock();
    defer self.unlock();

    var host_str: []const u8 = "";
    var port_val: u16 = 0;
    if (self.tls_conn) |tls| {
        host_str = tls.host;
        port_val = 443;
    } else {
        port_val = 80;
    }

    const has_tls = (self.tls_conn != null);
    const tls_size: usize = if (has_tls) 48 + 32 + 32 + 12 + 12 + 8 + 1 + 8 else 0;
    const total_size = 1 + 1 + 4 + host_str.len + 2 + 4 + self.read_buf.len + 4 + self.write_buf.len + 1 + tls_size;

    const raw_buf = try allocator.alloc(u8, total_size);
    var raw_buf_freed = false;
    errdefer if (!raw_buf_freed) {
        std.crypto.secureZero(u8, raw_buf);
        allocator.free(raw_buf);
    };

    var offset: usize = 0;
    raw_buf[offset] = @backingInt(self.sock_type);
    offset += 1;
    raw_buf[offset] = @backingInt(self.state);
    offset += 1;

    std.mem.writeInt(u32, raw_buf[offset..][0..4], @intCast(host_str.len), .little);
    offset += 4;
    @memcpy(raw_buf[offset..][0..host_str.len], host_str);
    offset += host_str.len;

    std.mem.writeInt(u16, raw_buf[offset..][0..2], port_val, .little);
    offset += 2;

    std.mem.writeInt(u32, raw_buf[offset..][0..4], @intCast(self.read_buf.len), .little);
    offset += 4;
    @memcpy(raw_buf[offset..][0..self.read_buf.len], self.read_buf);
    offset += self.read_buf.len;

    std.mem.writeInt(u32, raw_buf[offset..][0..4], @intCast(self.write_buf.len), .little);
    offset += 4;
    @memcpy(raw_buf[offset..][0..self.write_buf.len], self.write_buf);
    offset += self.write_buf.len;

    if (has_tls) {
        raw_buf[offset] = 1;
        offset += 1;

        if (!self.tls_conn.?.has_active_secrets) {
            return error.TlsSessionLacksActiveKeyMaterial;
        }
        var secrets = self.tls_conn.?.getSecrets();
        defer std.crypto.secureZero(u8, std.mem.asBytes(&secrets));

        @memcpy(raw_buf[offset..][0..48], &secrets.master_secret);
        offset += 48;
        @memcpy(raw_buf[offset..][0..32], &secrets.client_write_key);
        offset += 32;
        @memcpy(raw_buf[offset..][0..32], &secrets.server_write_key);
        offset += 32;
        @memcpy(raw_buf[offset..][0..12], &secrets.client_write_iv);
        offset += 12;
        @memcpy(raw_buf[offset..][0..12], &secrets.server_write_iv);
        offset += 12;
        std.mem.writeInt(u64, raw_buf[offset..][0..8], secrets.sequence_number, .little);
        offset += 8;
        raw_buf[offset] = secrets.cipher_suite;
        offset += 1;
        std.mem.writeInt(u64, raw_buf[offset..][0..8], secrets.read_sequence_number, .little);
        offset += 8;
    } else {
        raw_buf[offset] = 0;
        offset += 1;
    }

    {
        const key = migration_key;
        const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;

        // Allocate final encrypted buffer: 12 bytes nonce + 16 bytes tag + ciphertext
        const enc_buf = try allocator.alloc(u8, Aes256Gcm.nonce_length + Aes256Gcm.tag_length + raw_buf.len);
        errdefer allocator.free(enc_buf);

        // Generate random nonce
        getRandomBytes(enc_buf[0..Aes256Gcm.nonce_length]);

        var tag: [Aes256Gcm.tag_length]u8 = undefined;
        Aes256Gcm.encrypt(
            enc_buf[Aes256Gcm.nonce_length + Aes256Gcm.tag_length ..],
            &tag,
            raw_buf,
            &.{},
            enc_buf[0..Aes256Gcm.nonce_length].*,
            key,
        );

        @memcpy(enc_buf[Aes256Gcm.nonce_length..][0..Aes256Gcm.tag_length], &tag);
        std.crypto.secureZero(u8, &tag);
        std.crypto.secureZero(u8, raw_buf);
        allocator.free(raw_buf);
        raw_buf_freed = true;
        return enc_buf;
    }
}

pub fn deserializeMigration(
    allocator: std.mem.Allocator,
    raw_data: []const u8,
    override_fd: ?std.posix.socket_t,
    migration_key: [32]u8,
) !*AsyncSocket {
    const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;

    var data_holder: ?[]u8 = null;
    defer if (data_holder) |dh| {
        std.crypto.secureZero(u8, dh);
        allocator.free(dh);
    };

    const data = blk: {
        const key = migration_key;
        if (raw_data.len < Aes256Gcm.nonce_length + Aes256Gcm.tag_length) return error.MalformedMigrationData;

        const nonce = raw_data[0..Aes256Gcm.nonce_length];
        const tag = raw_data[Aes256Gcm.nonce_length..][0..Aes256Gcm.tag_length];
        const ciphertext = raw_data[Aes256Gcm.nonce_length + Aes256Gcm.tag_length ..];

        const plaintext = try allocator.alloc(u8, ciphertext.len);
        errdefer allocator.free(plaintext);

        var tag_arr: [Aes256Gcm.tag_length]u8 = undefined;
        @memcpy(&tag_arr, tag);

        Aes256Gcm.decrypt(
            plaintext,
            ciphertext,
            tag_arr,
            &.{},
            nonce.*,
            key,
        ) catch return error.DecryptionFailed;

        data_holder = plaintext;
        break :blk plaintext;
    };

    var offset: usize = 0;

    if (offset + 2 > data.len) return error.MalformedMigrationData;
    const sock_type_raw = data[offset];
    offset += 1;
    const state_raw = data[offset];
    offset += 1;

    if (offset + 4 > data.len) return error.MalformedMigrationData;
    const host_len = std.mem.readInt(u32, data[offset..][0..4], .little);
    offset += 4;

    if (offset + host_len > data.len) return error.MalformedMigrationData;
    const host_buf = try allocator.alloc(u8, host_len);
    defer allocator.free(host_buf);
    @memcpy(host_buf, data[offset..][0..host_len]);
    offset += host_len;

    if (offset + 2 > data.len) return error.MalformedMigrationData;
    const port_val = std.mem.readInt(u16, data[offset..][0..2], .little);
    offset += 2;
    _ = port_val;

    if (offset + 4 > data.len) return error.MalformedMigrationData;
    const read_buf_len = std.mem.readInt(u32, data[offset..][0..4], .little);
    offset += 4;

    if (offset + read_buf_len > data.len) return error.MalformedMigrationData;
    const read_buf_data = try allocator.alloc(u8, read_buf_len);
    defer allocator.free(read_buf_data);
    @memcpy(read_buf_data, data[offset..][0..read_buf_len]);
    offset += read_buf_len;

    if (offset + 4 > data.len) return error.MalformedMigrationData;
    const write_buf_len = std.mem.readInt(u32, data[offset..][0..4], .little);
    offset += 4;

    if (offset + write_buf_len > data.len) return error.MalformedMigrationData;
    const write_buf_data = try allocator.alloc(u8, write_buf_len);
    defer allocator.free(write_buf_data);
    @memcpy(write_buf_data, data[offset..][0..write_buf_len]);
    offset += write_buf_len;

    if (offset + 1 > data.len) return error.MalformedMigrationData;
    const has_tls_raw = data[offset];
    offset += 1;

    var tls_secrets: ?TLSSecretsState = null;
    defer if (tls_secrets) |*ts| std.crypto.secureZero(u8, std.mem.asBytes(ts));
    if (has_tls_raw == 1) {
        var secrets = TLSSecretsState{};
        const expected_secrets_len = 48 + 32 + 32 + 12 + 12 + 8;
        if (offset + expected_secrets_len > data.len) return error.MalformedMigrationData;

        @memcpy(&secrets.master_secret, data[offset..][0..48]);
        offset += 48;
        @memcpy(&secrets.client_write_key, data[offset..][0..32]);
        offset += 32;
        @memcpy(&secrets.server_write_key, data[offset..][0..32]);
        offset += 32;
        @memcpy(&secrets.client_write_iv, data[offset..][0..12]);
        offset += 12;
        @memcpy(&secrets.server_write_iv, data[offset..][0..12]);
        offset += 12;
        secrets.sequence_number = std.mem.readInt(u64, data[offset..][0..8], .little);
        offset += 8;
        if (offset + 9 <= data.len) {
            secrets.cipher_suite = data[offset];
            offset += 1;
            secrets.read_sequence_number = std.mem.readInt(u64, data[offset..][0..8], .little);
            offset += 8;
        } else {
            secrets.read_sequence_number = secrets.sequence_number;
        }
        tls_secrets = secrets;
    }

    const sock_type = std.enums.fromInt(SocketType, sock_type_raw) orelse return error.MalformedMigrationData;
    const restored_state = std.enums.fromInt(SocketState, state_raw) orelse return error.MalformedMigrationData;

    // If override_fd provided, re-associate directly without allocating OS socket
    const self = if (override_fd) |ofd| blk: {
        const sock = try allocator.create(AsyncSocket);
        errdefer allocator.destroy(sock);
        const r_buf_s = try allocator.alloc(u8, 4096);
        errdefer allocator.free(r_buf_s);
        const w_buf_s = try allocator.alloc(u8, 4096);
        errdefer allocator.free(w_buf_s);

        sock.* = .{
            .allocator = allocator,
            .fd = ofd,
            .state = .closed,
            .sock_type = sock_type,
            .read_buf = r_buf_s,
            .write_buf = w_buf_s,
            .overlapped = undefined,
            .tls_conn = null,
        };
        try sock.setNonBlocking();
        break :blk sock;
    } else try AsyncSocket.init(allocator, sock_type);
    errdefer self.deinit();

    self.state = restored_state;

    // Copy restored buffers
    @memcpy(self.read_buf[0..@min(self.read_buf.len, read_buf_len)], read_buf_data[0..@min(self.read_buf.len, read_buf_len)]);
    @memcpy(self.write_buf[0..@min(self.write_buf.len, write_buf_len)], write_buf_data[0..@min(self.write_buf.len, write_buf_len)]);

    if (tls_secrets) |secrets| {
        const tls_conn = try allocator.create(TlsConnection);
        errdefer allocator.destroy(tls_conn);

        const buf_len = @max(16384, std.crypto.tls.Client.min_buffer_len);
        const r_buf = try allocator.alloc(u8, buf_len);
        errdefer allocator.free(r_buf);
        const w_buf = try allocator.alloc(u8, buf_len);
        errdefer allocator.free(w_buf);

        const stream = try allocator.create(tls_mod.AsyncSocketStream);
        errdefer allocator.destroy(stream);
        stream.* = tls_mod.AsyncSocketStream.init(self, r_buf, w_buf);

        const host_copy = try allocator.dupe(u8, host_buf);
        errdefer allocator.free(host_copy);

        tls_conn.* = .{
            .allocator = allocator,
            .host = host_copy,
            .active = true,
            .tls_client = null,
            .stream = stream,
            .read_buffer = r_buf,
            .write_buffer = w_buf,
            .secrets = secrets,
            .has_active_secrets = true,
        };
        self.tls_conn = tls_conn;
    }

    return self;
}
