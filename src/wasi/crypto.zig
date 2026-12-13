const std = @import("std");
const vm = @import("../vm.zig");
const MemoryInstance = vm.MemoryInstance;
const BlockingMutex = @import("../module.zig").BlockingMutex;
const crypto_pq = @import("../security/crypto_pq.zig");
const constant_time = @import("../security/constant_time.zig");

/// WASI Cryptography Proposal (wasi-crypto) implementation
pub const WasiCryptoError = error{
    Success,
    InvalidHandle,
    InvalidAlgorithm,
    KeyLengthInvalid,
    VerificationFailed,
    BufferTooSmall,
    CryptoPanic,
};

pub const CryptoAlgorithm = enum(u32) {
    sha256 = 1,
    sha512 = 2,
    aes256_gcm = 3,
    chacha20_poly1305 = 4,
    ed25519 = 5,
};

pub const SymmetricKey = struct {
    id: u32,
    key_bytes: [32]u8,
    algorithm: CryptoAlgorithm,
};

pub const KeyPair = struct {
    id: u32,
    public_key: [32]u8,
    secret_key: [64]u8,
    algorithm: CryptoAlgorithm,
};

pub const WasiCryptoCtx = struct {
    allocator: std.mem.Allocator,
    keys: std.AutoHashMap(u32, SymmetricKey),
    keypairs: std.AutoHashMap(u32, KeyPair),
    array_outputs: std.AutoHashMap(u32, []u8),
    next_handle_id: u32 = 1,
    mutex: BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator) WasiCryptoCtx {
        return .{
            .allocator = allocator,
            .keys = std.AutoHashMap(u32, SymmetricKey).init(allocator),
            .keypairs = std.AutoHashMap(u32, KeyPair).init(allocator),
            .array_outputs = std.AutoHashMap(u32, []u8).init(allocator),
            .next_handle_id = 1,
        };
    }

    pub fn deinit(self: *WasiCryptoCtx) void {
        var k_it = self.keys.valueIterator();
        while (k_it.next()) |k| {
            std.crypto.secureZero(u8, &k.key_bytes);
        }
        self.keys.deinit();

        var kp_it = self.keypairs.valueIterator();
        while (kp_it.next()) |kp| {
            std.crypto.secureZero(u8, &kp.secret_key);
        }
        self.keypairs.deinit();

        var arr_it = self.array_outputs.valueIterator();
        while (arr_it.next()) |arr| {
            std.crypto.secureZero(u8, arr.*);
            self.allocator.free(arr.*);
        }
        self.array_outputs.deinit();
    }

    fn lock(self: *WasiCryptoCtx) void {
        self.mutex.lock();
    }

    fn unlock(self: *WasiCryptoCtx) void {
        self.mutex.unlock();
    }

    // WASI Random
    pub fn randomBytes(self: *WasiCryptoCtx, memory: *MemoryInstance, buf_ptr: u32, buf_len: u32) !void {
        _ = self;
        try memory.bounds_checker.checkAccess(buf_ptr, buf_len);
        const start: usize = @intCast(buf_ptr);
        const len: usize = @intCast(buf_len);
        if (start > memory.data.len or len > memory.data.len - start) return error.MemoryOutOfBounds;
        const dest = memory.data[start .. start + len];
        std.Io.Threaded.global_single_threaded.io().random(dest);
    }

    // WASI Hash
    pub fn hash(self: *WasiCryptoCtx, algorithm: CryptoAlgorithm, data: []const u8) ![]u8 {
        switch (algorithm) {
            .sha256 => {
                const res = try self.allocator.alloc(u8, 32);
                std.crypto.hash.sha2.Sha256.hash(data, res[0..32], .{});
                return res;
            },
            .sha512 => {
                const res = try self.allocator.alloc(u8, 64);
                std.crypto.hash.sha2.Sha512.hash(data, res[0..64], .{});
                return res;
            },
            else => return error.InvalidAlgorithm,
        }
    }

    // Key Generation
    pub fn generateSymmetricKey(self: *WasiCryptoCtx, algorithm: CryptoAlgorithm) !u32 {
        switch (algorithm) {
            .aes256_gcm, .chacha20_poly1305 => {},
            else => return error.InvalidAlgorithm,
        }
        self.lock();
        defer self.unlock();

        if (self.next_handle_id == std.math.maxInt(u32)) return error.InvalidHandle;
        const id = self.next_handle_id;

        var key: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &key);
        std.Io.Threaded.global_single_threaded.io().random(&key);

        try self.keys.put(id, .{
            .id = id,
            .key_bytes = key,
            .algorithm = algorithm,
        });
        self.next_handle_id += 1;

        return id;
    }

    pub fn generateEd25519KeyPair(self: *WasiCryptoCtx) !u32 {
        self.lock();
        defer self.unlock();

        if (self.next_handle_id == std.math.maxInt(u32)) return error.InvalidHandle;
        const id = self.next_handle_id;

        const kp = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);

        const pub_bytes: [32]u8 = kp.public_key.bytes;
        var sec_bytes: [64]u8 = undefined;
        defer std.crypto.secureZero(u8, &sec_bytes);
        @memcpy(sec_bytes[0..32], kp.secret_key.bytes[0..32]);
        @memcpy(sec_bytes[32..64], kp.public_key.bytes[0..32]);

        try self.keypairs.put(id, .{
            .id = id,
            .public_key = pub_bytes,
            .secret_key = sec_bytes,
            .algorithm = .ed25519,
        });
        self.next_handle_id += 1;

        return id;
    }

    // Symmetric Encryption AES-256-GCM
    pub fn encryptAes256Gcm(self: *WasiCryptoCtx, key_id: u32, nonce: [12]u8, plaintext: []const u8, ciphertext_out: []u8, tag_out: *[16]u8) !void {
        if (ciphertext_out.len != plaintext.len) return error.BufferTooSmall;
        self.lock();
        const sym_key = self.keys.get(key_id) orelse {
            self.unlock();
            return error.InvalidHandle;
        };
        if (sym_key.algorithm != .aes256_gcm) {
            self.unlock();
            return error.InvalidAlgorithm;
        }
        var sec_buf = try crypto_pq.SecureKeyBuffer.init(self.allocator, 32);
        defer sec_buf.deinit();
        @memcpy(sec_buf.buffer, &sym_key.key_bytes);
        self.unlock();

        const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
        Aes256Gcm.encrypt(ciphertext_out, tag_out, plaintext, "", nonce, sec_buf.buffer[0..32].*);
    }

    pub fn decryptAes256Gcm(self: *WasiCryptoCtx, key_id: u32, nonce: [12]u8, ciphertext: []const u8, tag: [16]u8, plaintext_out: []u8) !void {
        if (plaintext_out.len != ciphertext.len) return error.BufferTooSmall;
        self.lock();
        const sym_key = self.keys.get(key_id) orelse {
            self.unlock();
            return error.InvalidHandle;
        };
        if (sym_key.algorithm != .aes256_gcm) {
            self.unlock();
            return error.InvalidAlgorithm;
        }
        var sec_buf = try crypto_pq.SecureKeyBuffer.init(self.allocator, 32);
        defer sec_buf.deinit();
        @memcpy(sec_buf.buffer, &sym_key.key_bytes);
        self.unlock();

        const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
        try Aes256Gcm.decrypt(plaintext_out, ciphertext, tag, "", nonce, sec_buf.buffer[0..32].*);
    }

    pub fn verifyTagConstantTime(_: *const WasiCryptoCtx, expected: []const u8, actual: []const u8) bool {
        return crypto_pq.ConstantTimeEngine.constantTimeEql(expected, actual) and constant_time.ctMemEql(expected, actual);
    }

    // Ed25519 Signature & Verification
    pub fn signEd25519(self: *WasiCryptoCtx, keypair_id: u32, message: []const u8) ![64]u8 {
        self.lock();
        const kp = self.keypairs.get(keypair_id) orelse {
            self.unlock();
            return error.InvalidHandle;
        };
        if (kp.algorithm != .ed25519) {
            self.unlock();
            return error.InvalidAlgorithm;
        }
        var sec_bytes = kp.secret_key;
        self.unlock();
        defer std.crypto.secureZero(u8, &sec_bytes);

        const keypair = std.crypto.sign.Ed25519.KeyPair{
            .public_key = .{ .bytes = sec_bytes[32..64].* },
            .secret_key = .{ .bytes = sec_bytes[0..64].* },
        };

        const sig = try keypair.sign(message, null);
        return sig.toBytes();
    }

    pub fn verifyEd25519(self: *WasiCryptoCtx, public_key_bytes: [32]u8, message: []const u8, signature_bytes: [64]u8) !bool {
        _ = self;
        const pk = std.crypto.sign.Ed25519.PublicKey.fromBytes(public_key_bytes) catch return false;
        const sig = std.crypto.sign.Ed25519.Signature.fromBytes(signature_bytes);
        sig.verify(message, pk) catch return false;
        return true;
    }
};
