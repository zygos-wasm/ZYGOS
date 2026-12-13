//! async/tls.zig - TLS and SOCKS5 Support
const std = @import("std");
const builtin = @import("builtin");
const os = @import("os.zig");
const is_unsupported = os.is_unsupported;
const getRandomBytes = os.getRandomBytes;
const send = os.send;
const recv = os.recv;
const socket_mod = @import("socket.zig");
const AsyncSocket = socket_mod.AsyncSocket;
const BlockingMutex = @import("../../module.zig").BlockingMutex;

pub const TLSSecretsState = struct {
    master_secret: [48]u8 = @splat(0),
    client_write_key: [32]u8 = @splat(0),
    server_write_key: [32]u8 = @splat(0),
    client_write_iv: [12]u8 = @splat(0),
    server_write_iv: [12]u8 = @splat(0),
    sequence_number: u64 = 0,
    cipher_suite: u8 = 2, // 0=AES128-GCM, 1=AES256-GCM, 2=ChaCha20-Poly1305
    read_sequence_number: u64 = 0,
};

pub const Socks5 = struct {
    pub fn handshake(fd: std.posix.socket_t, target_host: []const u8, target_port: u16) !void {
        if (comptime is_unsupported) return error.Unsupported;
        if (target_host.len > 255) return error.Socks5ConnectFailed;

        // Initial greeting: no auth (method 0x00)
        const greeting = [_]u8{ 0x05, 0x01, 0x00 };
        try sendAll(fd, &greeting);

        var resp: [2]u8 = undefined;
        try recvExact(fd, &resp);
        if (resp[0] != 0x05 or resp[1] != 0x00) return error.Socks5AuthFailed;

        // Connection request (CONNECT = 0x01, ATYP=0x03 domain)
        var req_buf: [263]u8 = undefined;
        req_buf[0] = 0x05;
        req_buf[1] = 0x01;
        req_buf[2] = 0x00;
        req_buf[3] = 0x03;
        const host_len: u8 = @intCast(target_host.len);
        req_buf[4] = host_len;
        @memcpy(req_buf[5..][0..host_len], target_host);
        const port_offset: usize = 5 + host_len;
        req_buf[port_offset] = @intCast((target_port >> 8) & 0xFF);
        req_buf[port_offset + 1] = @intCast(target_port & 0xFF);
        const req_len = port_offset + 2;
        try sendAll(fd, req_buf[0..req_len]);

        // Variable-length RFC 1928 reply parsing (ATYP IPv4=1, Domain=3, IPv6=4)
        var hdr: [4]u8 = undefined;
        try recvExact(fd, &hdr);
        if (hdr[0] != 0x05 or hdr[1] != 0x00) return error.Socks5ConnectFailed;

        var skip_buf: [257]u8 = undefined;
        switch (hdr[3]) {
            0x01 => try recvExact(fd, skip_buf[0..6]), // 4B IPv4 + 2B port
            0x04 => try recvExact(fd, skip_buf[0..18]), // 16B IPv6 + 2B port
            0x03 => {
                var len_byte: [1]u8 = undefined;
                try recvExact(fd, &len_byte);
                const dlen: usize = len_byte[0];
                try recvExact(fd, skip_buf[0 .. dlen + 2]);
            },
            else => return error.Socks5ConnectFailed,
        }
    }

    fn waitFdReady(fd: std.posix.socket_t, for_read: bool, timeout_ms: u32) bool {
        if (comptime builtin.os.tag == .windows) {
            var fds = os.fd_set{ .fd_count = 1, .fd_array = undefined };
            fds.fd_array[0] = fd;
            var tv = os.timeval{
                .tv_sec = @intCast(timeout_ms / 1000),
                .tv_usec = @intCast((timeout_ms % 1000) * 1000),
            };
            const rc = if (for_read)
                os.select(0, &fds, null, null, &tv)
            else
                os.select(0, null, &fds, null, &tv);
            return rc > 0;
        } else {
            var pfd = [1]std.posix.pollfd{.{
                .fd = fd,
                .events = if (for_read) std.posix.POLL.IN else std.posix.POLL.OUT,
                .revents = 0,
            }};
            return (std.posix.poll(&pfd, @intCast(timeout_ms)) catch 0) > 0;
        }
    }

    fn sendAll(fd: std.posix.socket_t, data: []const u8) !void {
        var sent: usize = 0;
        while (sent < data.len) {
            if (comptime builtin.os.tag == .windows) {
                const rc = send(fd, data[sent..].ptr, @intCast(data.len - sent), 0);
                if (rc < 0) {
                    if (os.WSAGetLastError() == 10035 and waitFdReady(fd, false, 5000)) continue;
                    return error.Unsupported;
                }
                if (rc == 0) return error.Unsupported;
                sent += @intCast(rc);
            } else {
                const n = std.c.send(fd, data[sent..].ptr, data.len - sent, 0);
                if (n < 0) {
                    const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
                    if (err == .INTR) continue;
                    if (err == .AGAIN and waitFdReady(fd, false, 5000)) continue;
                    return error.Unsupported;
                }
                if (n == 0) return error.Unsupported;
                sent += @intCast(n);
            }
        }
    }

    fn recvExact(fd: std.posix.socket_t, buf: []u8) !void {
        var received: usize = 0;
        while (received < buf.len) {
            if (comptime builtin.os.tag == .windows) {
                const rc = recv(fd, buf[received..].ptr, @intCast(buf.len - received), 0);
                if (rc < 0) {
                    if (os.WSAGetLastError() == 10035 and waitFdReady(fd, true, 5000)) continue;
                    return error.Unsupported;
                }
                if (rc == 0) return error.Unsupported;
                received += @intCast(rc);
            } else {
                const n = std.c.recv(fd, buf[received..].ptr, buf.len - received, 0);
                if (n < 0) {
                    const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
                    if (err == .INTR) continue;
                    if (err == .AGAIN and waitFdReady(fd, true, 5000)) continue;
                    return error.Unsupported;
                }
                if (n == 0) return error.Unsupported;
                received += @intCast(n);
            }
        }
    }
};

// TLS Client Stream Helper for std.crypto.tls.Client
pub const AsyncSocketStream = struct {
    socket: *AsyncSocket,
    reader: std.Io.Reader,
    writer: std.Io.Writer,
    last_would_block: bool = false,

    pub fn init(socket: *AsyncSocket, read_buf: []u8, write_buf: []u8) AsyncSocketStream {
        return .{
            .socket = socket,
            .reader = .{
                .vtable = &reader_vtable,
                .buffer = read_buf,
                .seek = 0,
                .end = 0,
            },
            .writer = .{
                .vtable = &writer_vtable,
                .buffer = write_buf,
                .end = 0,
            },
            .last_would_block = false,
        };
    }

    const reader_vtable = std.Io.Reader.VTable{
        .stream = readStream,
    };

    const writer_vtable = std.Io.Writer.VTable{
        .drain = writeDrain,
    };

    fn readStream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *AsyncSocketStream = @alignCast(@fieldParentPtr("reader", r));
        const max_to_read = @min(4096, @backingInt(limit));
        var tmp: [4096]u8 = undefined;
        self.last_would_block = false;

        switch (self.socket.readRawStatus(tmp[0..max_to_read]) catch return error.ReadFailed) {
            .eof => return error.EndOfStream,
            .would_block => {
                if (self.socket.waitIoReady(true, 50) catch false) {
                    switch (self.socket.readRawStatus(tmp[0..max_to_read]) catch return error.ReadFailed) {
                        .eof => return error.EndOfStream,
                        .would_block => {
                            self.last_would_block = true;
                            return error.ReadFailed;
                        },
                        .data => |n| {
                            w.writeAll(tmp[0..n]) catch return error.WriteFailed;
                            return n;
                        },
                    }
                }
                self.last_would_block = true;
                return error.ReadFailed;
            },
            .data => |n| {
                w.writeAll(tmp[0..n]) catch return error.WriteFailed;
                return n;
            },
        }
    }

    fn writeDrain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *AsyncSocketStream = @alignCast(@fieldParentPtr("writer", w));
        if (w.end > 0) {
            const rc = self.socket.writeRaw(w.buffer[0..w.end]) catch return error.WriteFailed;
            if (rc == 0) return error.WriteFailed;
            @memmove(w.buffer[0 .. w.end - rc], w.buffer[rc..w.end]);
            w.end -= rc;
            if (w.end > 0) return 0;
        }

        if (data.len == 0) return 0;
        var total_written: usize = 0;
        for (data, 0..) |slice, idx| {
            var splat_i: usize = 0;
            const repeat_count = if (idx == data.len - 1) splat else 1;
            while (splat_i < repeat_count) : (splat_i += 1) {
                var sent: usize = 0;
                while (sent < slice.len) {
                    const rc = self.socket.writeRaw(slice[sent..]) catch return error.WriteFailed;
                    if (rc == 0) {
                        return total_written;
                    }
                    sent += rc;
                    total_written += rc;
                }
            }
        }
        return total_written;
    }
};

// TLS Context with Certificate Verification and Bundle Loading
pub const TlsContext = struct {
    allocator: std.mem.Allocator,
    client_cert_data: ?[]const u8 = null,
    client_key_data: ?[]u8 = null,
    active: bool = false,
    allow_insecure_ca: bool = false,
    ca_bundle: std.crypto.Certificate.Bundle = .empty,
    ca_lock: std.Io.RwLock = .init,
    ca_init_mutex: BlockingMutex = .{},
    ca_initialized: bool = false,

    pub fn init(allocator: std.mem.Allocator) TlsContext {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *TlsContext) void {
        if (self.client_cert_data) |cert| self.allocator.free(cert);
        if (self.client_key_data) |key| {
            std.crypto.secureZero(u8, key);
            self.allocator.free(key);
        }
        self.ca_init_mutex.lock();
        const initialized = self.ca_initialized;
        self.ca_initialized = false;
        self.ca_init_mutex.unlock();
        if (initialized) self.ca_bundle.deinit(self.allocator);
    }

    fn ensureCaBundle(self: *TlsContext) !void {
        if (self.allow_insecure_ca) return;
        self.ca_init_mutex.lock();
        if (self.ca_initialized) {
            self.ca_init_mutex.unlock();
            return;
        }
        self.ca_init_mutex.unlock();

        const io = std.Options.debug_io;
        const now = std.Io.Clock.real.now(io);
        var bundle: std.crypto.Certificate.Bundle = .empty;
        errdefer bundle.deinit(self.allocator);
        try bundle.rescan(self.allocator, io, now);

        self.ca_init_mutex.lock();
        defer self.ca_init_mutex.unlock();
        try self.ca_lock.lock(io);
        defer self.ca_lock.unlock(io);
        if (!self.ca_initialized) {
            self.ca_bundle = bundle;
            self.ca_initialized = true;
        } else {
            bundle.deinit(self.allocator);
        }
    }

    /// Load client certificate and key from file paths for mTLS.
    /// Returns true if files were loaded, false if paths invalid.
    pub fn loadClientCerts(self: *TlsContext, cert_path: ?[]const u8, key_path: ?[]const u8) !bool {
        if (self.client_cert_data) |cert| {
            self.allocator.free(cert);
            self.client_cert_data = null;
        }
        if (self.client_key_data) |key| {
            std.crypto.secureZero(u8, key);
            self.allocator.free(key);
            self.client_key_data = null;
        }
        self.active = false;

        const c_path = cert_path orelse return false;
        const k_path = key_path orelse return false;
        if (c_path.len == 0 or k_path.len == 0) return false;

        // Read cert file
        self.client_cert_data = readFileContents(self.allocator, c_path) catch |err| {
            std.debug.print("[WASI TLS] Failed to read cert file '{s}': {}\n", .{ c_path, err });
            return false;
        };

        errdefer {
            if (self.client_cert_data) |cert| {
                self.allocator.free(cert);
                self.client_cert_data = null;
            }
        }

        self.client_key_data = readFileContents(self.allocator, k_path) catch |err| {
            std.debug.print("[WASI TLS] Failed to read key file '{s}': {}\n", .{ k_path, err });
            return false;
        };

        self.active = true;
        if (!builtin.is_test) std.debug.print("[WASI TLS] Loaded client cert ({d} bytes) and key ({d} bytes) for mTLS\n", .{
            self.client_cert_data.?.len, self.client_key_data.?.len,
        });
        return true;
    }

    fn readFileContents(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, path, allocator, std.Io.Limit.limited(64 * 1024)) catch return error.Unsupported;
    }

    /// Upgrade a plain socket to TLS using Zig's embedded TLS 1.3 engine.
    /// Uses std.crypto.tls.Client which is a pure-Zig TLS 1.3 implementation.
    pub fn wrapConnection(self: *TlsContext, allocator: std.mem.Allocator, host: []const u8, socket: *AsyncSocket) !*TlsConnection {
        if (!self.allow_insecure_ca) {
            try self.ensureCaBundle();
        }
        const conn = try allocator.create(TlsConnection);
        errdefer allocator.destroy(conn);

        const host_copy = try allocator.dupe(u8, host);
        errdefer allocator.free(host_copy);

        conn.* = .{
            .allocator = allocator,
            .host = host_copy,
            .active = true,
            .tls_client = null,
            .read_buffer = &.{},
            .write_buffer = &.{},
            .allow_insecure_ca = self.allow_insecure_ca,
            .ca_bundle = if (!self.allow_insecure_ca) &self.ca_bundle else null,
            .ca_lock = if (!self.allow_insecure_ca) &self.ca_lock else null,
        };
        try conn.initClient(socket);
        return conn;
    }
};

pub const TlsConnection = struct {
    allocator: std.mem.Allocator,
    host: []const u8,
    active: bool = false,
    tls_client: ?*std.crypto.tls.Client = null,
    stream: ?*AsyncSocketStream = null,
    read_buffer: []u8 = &.{},
    write_buffer: []u8 = &.{},
    secrets: TLSSecretsState = .{},
    has_active_secrets: bool = false,
    allow_insecure_ca: bool = false,
    ca_bundle: ?*std.crypto.Certificate.Bundle = null,
    ca_lock: ?*std.Io.RwLock = null,
    owned_ca_bundle: ?std.crypto.Certificate.Bundle = null,
    owned_ca_lock: std.Io.RwLock = .init,

    pub fn getSecrets(self: *const TlsConnection) TLSSecretsState {
        var s = self.secrets;
        if (self.tls_client) |client| {
            s.sequence_number = client.write_seq;
            s.read_sequence_number = client.read_seq;
        }
        return s;
    }

    pub fn deinit(self: *TlsConnection) void {
        self.allocator.free(self.host);
        if (self.tls_client) |client| {
            self.allocator.destroy(client);
        }
        if (self.stream) |stream| {
            self.allocator.destroy(stream);
        }
        if (self.read_buffer.len > 0) {
            std.crypto.secureZero(u8, self.read_buffer);
            self.allocator.free(self.read_buffer);
        }
        if (self.write_buffer.len > 0) {
            std.crypto.secureZero(u8, self.write_buffer);
            self.allocator.free(self.write_buffer);
        }
        if (self.owned_ca_bundle) |*b| b.deinit(self.allocator);
        std.crypto.secureZero(u8, &self.secrets.master_secret);
        std.crypto.secureZero(u8, &self.secrets.client_write_key);
        std.crypto.secureZero(u8, &self.secrets.server_write_key);
        std.crypto.secureZero(u8, &self.secrets.client_write_iv);
        std.crypto.secureZero(u8, &self.secrets.server_write_iv);
        self.has_active_secrets = false;
        self.active = false;
    }

    fn getRandom(buffer: []u8) void {
        getRandomBytes(buffer);
    }

    pub fn readTls(self: *TlsConnection, socket: *AsyncSocket, buf: []u8) !usize {
        if (self.tls_client) |client| {
            return client.reader.readSliceShort(buf) catch |err| {
                if (self.stream) |strm| {
                    if (strm.last_would_block) {
                        strm.last_would_block = false;
                        return 0;
                    }
                }
                return err;
            };
        }
        if (!self.has_active_secrets) return error.TlsConnectionTruncated;
        // Restored session TLS 1.3 record decryption via migrated traffic secrets
        while (true) {
            var rec_hdr: [5]u8 = undefined;
            var hdr_got: usize = 0;
            while (hdr_got < 5) {
                const st = try socket.readRawStatus(rec_hdr[hdr_got..]);
                switch (st) {
                    .would_block => {
                        if (hdr_got == 0) return 0;
                        if (!(socket.waitIoReady(true, 1000) catch false)) return error.WouldBlock;
                    },
                    .eof => {
                        if (hdr_got == 0) return 0;
                        return error.TlsConnectionTruncated;
                    },
                    .data => |k| hdr_got += k,
                }
            }

            if (rec_hdr[0] != 23) return error.TlsDecodeError;
            const rec_len = std.mem.readInt(u16, rec_hdr[3..5], .big);
            if (rec_len < 17 or rec_len > std.crypto.tls.max_ciphertext_len) return error.TlsRecordOverflow;

            const record = try self.allocator.alloc(u8, rec_len);
            defer self.allocator.free(record);
            var rec_got: usize = 0;
            while (rec_got < rec_len) {
                const sub = try socket.readRawStatus(record[rec_got..]);
                switch (sub) {
                    .data => |k| rec_got += k,
                    .would_block => {
                        if (!(socket.waitIoReady(true, 1000) catch false)) return error.WouldBlock;
                    },
                    .eof => return error.TlsConnectionTruncated,
                }
            }
            const ct_len = rec_len - 16;
            const ct = record[0..ct_len];
            const tag = record[ct_len..][0..16].*;
            const cleartext = try self.allocator.alloc(u8, ct_len);
            defer {
                std.crypto.secureZero(u8, cleartext);
                self.allocator.free(cleartext);
            }

            var nonce: [12]u8 = self.secrets.server_write_iv;
            var seq_be: [8]u8 = undefined;
            std.mem.writeInt(u64, &seq_be, self.secrets.read_sequence_number, .big);
            for (0..8) |i| nonce[4 + i] ^= seq_be[i];

            switch (self.secrets.cipher_suite) {
                0 => std.crypto.aead.aes_gcm.Aes128Gcm.decrypt(cleartext, ct, tag, &rec_hdr, nonce, self.secrets.server_write_key[0..16].*) catch return error.TlsBadRecordMac,
                1 => std.crypto.aead.aes_gcm.Aes256Gcm.decrypt(cleartext, ct, tag, &rec_hdr, nonce, self.secrets.server_write_key) catch return error.TlsBadRecordMac,
                else => std.crypto.aead.chacha_poly.ChaCha20Poly1305.decrypt(cleartext, ct, tag, &rec_hdr, nonce, self.secrets.server_write_key) catch return error.TlsBadRecordMac,
            }
            self.secrets.read_sequence_number += 1;
            const trimmed = std.mem.trimEnd(u8, cleartext, "\x00");
            if (trimmed.len == 0) return error.TlsDecodeError;
            const inner_content_type = trimmed[trimmed.len - 1];
            if (inner_content_type == 22) {
                continue;
            }
            if (inner_content_type == 21) {
                return error.TlsConnectionTruncated;
            }
            if (inner_content_type != 23) {
                return error.TlsDecodeError;
            }
            const inner_len = trimmed.len - 1;
            const copy_n = @min(buf.len, inner_len);
            @memcpy(buf[0..copy_n], trimmed[0..copy_n]);
            return copy_n;
        }
    }

    pub fn writeTls(self: *TlsConnection, socket: *AsyncSocket, data: []const u8) !usize {
        if (self.tls_client) |client| {
            const n = try client.writer.write(data);
            try client.writer.flush();
            return n;
        }
        if (!self.has_active_secrets) return error.WriteFailed;
        if (data.len == 0) return 0;
        const chunk_len: usize = @min(data.len, std.crypto.tls.max_ciphertext_inner_record_len);
        const pt_len = chunk_len + 1;
        const total_len = 5 + pt_len + 16;
        const rec = try self.allocator.alloc(u8, total_len);
        defer self.allocator.free(rec);

        const pt_buf = try self.allocator.alloc(u8, pt_len);
        defer {
            std.crypto.secureZero(u8, pt_buf);
            self.allocator.free(pt_buf);
        }
        @memcpy(pt_buf[0..chunk_len], data[0..chunk_len]);
        pt_buf[chunk_len] = 23; // application_data inner content type

        rec[0] = 23;
        rec[1] = 0x03;
        rec[2] = 0x03;
        std.mem.writeInt(u16, rec[3..5], @intCast(pt_len + 16), .big);

        var nonce: [12]u8 = self.secrets.client_write_iv;
        var seq_be: [8]u8 = undefined;
        std.mem.writeInt(u64, &seq_be, self.secrets.sequence_number, .big);
        for (0..8) |i| nonce[4 + i] ^= seq_be[i];

        var tag: [16]u8 = undefined;
        switch (self.secrets.cipher_suite) {
            0 => std.crypto.aead.aes_gcm.Aes128Gcm.encrypt(rec[5 .. 5 + pt_len], &tag, pt_buf, rec[0..5], nonce, self.secrets.client_write_key[0..16].*),
            1 => std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(rec[5 .. 5 + pt_len], &tag, pt_buf, rec[0..5], nonce, self.secrets.client_write_key),
            else => std.crypto.aead.chacha_poly.ChaCha20Poly1305.encrypt(rec[5 .. 5 + pt_len], &tag, pt_buf, rec[0..5], nonce, self.secrets.client_write_key),
        }
        @memcpy(rec[5 + pt_len ..][0..16], &tag);
        self.secrets.sequence_number += 1;

        var sent: usize = 0;
        while (sent < rec.len) {
            const n = try socket.writeRaw(rec[sent..]);
            if (n == 0) {
                if (!(socket.waitIoReady(false, 1000) catch false)) return error.WouldBlock;
                continue;
            }
            sent += n;
        }
        return chunk_len;
    }

    pub fn initClient(self: *TlsConnection, socket: *AsyncSocket) !void {
        const buf_len = @max(16384, std.crypto.tls.Client.min_buffer_len);
        self.read_buffer = try self.allocator.alloc(u8, buf_len);
        errdefer {
            self.allocator.free(self.read_buffer);
            self.read_buffer = &.{};
        }
        self.write_buffer = try self.allocator.alloc(u8, buf_len);
        errdefer {
            self.allocator.free(self.write_buffer);
            self.write_buffer = &.{};
        }

        const stream = try self.allocator.create(AsyncSocketStream);
        errdefer self.allocator.destroy(stream);
        stream.* = AsyncSocketStream.init(socket, self.read_buffer, self.write_buffer);
        self.stream = stream;

        const client = try self.allocator.create(std.crypto.tls.Client);
        errdefer self.allocator.destroy(client);

        var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
        getRandom(&entropy);

        const io = std.Options.debug_io;
        const realtime_now = std.Io.Clock.real.now(io);

        var active_bundle = self.ca_bundle;
        var active_lock = self.ca_lock;
        if (!self.allow_insecure_ca and active_bundle == null) {
            var local_bundle: std.crypto.Certificate.Bundle = .empty;
            errdefer local_bundle.deinit(self.allocator);
            try local_bundle.rescan(self.allocator, io, realtime_now);
            self.owned_ca_bundle = local_bundle;
            active_bundle = &self.owned_ca_bundle.?;
            active_lock = &self.owned_ca_lock;
        }

        try socket.setBlocking(true);
        defer socket.setBlocking(false) catch {};
        try socket.setTimeouts(5000);
        defer socket.setTimeouts(0) catch {};

        client.* = try std.crypto.tls.Client.init(&stream.reader, &stream.writer, .{
            .ca = if (self.allow_insecure_ca) .no_verification else .{
                .bundle = .{
                    .gpa = self.allocator,
                    .io = io,
                    .lock = active_lock.?,
                    .bundle = active_bundle.?,
                },
            },
            .host = .{ .explicit = self.host },
            .write_buffer = self.write_buffer,
            .read_buffer = self.read_buffer,
            .entropy = &entropy,
            .realtime_now = realtime_now,
        });
        self.tls_client = client;

        if (client.tls_version == .tls_1_3) {
            self.secrets.sequence_number = client.write_seq;
            self.secrets.read_sequence_number = client.read_seq;
            switch (client.application_cipher) {
                .AES_128_GCM_SHA256 => |c| {
                    self.secrets.cipher_suite = 0;
                    @memcpy(self.secrets.master_secret[0..c.tls_1_3.client_secret.len], &c.tls_1_3.client_secret);
                    @memcpy(self.secrets.client_write_key[0..16], &c.tls_1_3.client_key);
                    @memcpy(self.secrets.server_write_key[0..16], &c.tls_1_3.server_key);
                    @memcpy(&self.secrets.client_write_iv, &c.tls_1_3.client_iv);
                    @memcpy(&self.secrets.server_write_iv, &c.tls_1_3.server_iv);
                },
                .AES_256_GCM_SHA384 => |c| {
                    self.secrets.cipher_suite = 1;
                    @memcpy(&self.secrets.master_secret, &c.tls_1_3.client_secret);
                    @memcpy(&self.secrets.client_write_key, &c.tls_1_3.client_key);
                    @memcpy(&self.secrets.server_write_key, &c.tls_1_3.server_key);
                    @memcpy(&self.secrets.client_write_iv, &c.tls_1_3.client_iv);
                    @memcpy(&self.secrets.server_write_iv, &c.tls_1_3.server_iv);
                },
                .CHACHA20_POLY1305_SHA256 => |c| {
                    self.secrets.cipher_suite = 2;
                    @memcpy(self.secrets.master_secret[0..c.tls_1_3.client_secret.len], &c.tls_1_3.client_secret);
                    @memcpy(&self.secrets.client_write_key, &c.tls_1_3.client_key);
                    @memcpy(&self.secrets.server_write_key, &c.tls_1_3.server_key);
                    @memcpy(&self.secrets.client_write_iv, &c.tls_1_3.client_iv);
                    @memcpy(&self.secrets.server_write_iv, &c.tls_1_3.server_iv);
                },
                else => {},
            }
            self.has_active_secrets = true;
        }
    }
};
