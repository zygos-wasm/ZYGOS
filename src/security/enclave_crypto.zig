const std = @import("std");
const abi = @import("enclave_abi.zig");

pub const SgxKeyRequest = abi.SgxKeyRequest;

/// Hardware Key Derivation Engine
pub const EnclaveKeyDerivation = struct {
    pub fn deriveHardwareKey(request: SgxKeyRequest, cpu_master_root_key: []const u8) ![32]u8 {
        var derived: [32]u8 = undefined;
        const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
        var prk = Hkdf.extract(cpu_master_root_key, &request.key_id);
        defer std.crypto.secureZero(u8, &prk);
        var info_buf: [16]u8 = undefined;
        defer std.crypto.secureZero(u8, &info_buf);
        std.mem.writeInt(u16, info_buf[0..2], request.key_policy, .little);
        std.mem.writeInt(u16, info_buf[2..4], request.isv_svn, .little);
        std.mem.writeInt(u16, info_buf[4..6], request.isv_prod_id, .little);
        Hkdf.expand(&derived, info_buf[0..6], prk);
        return derived;
    }
};

/// Transparent Runtime Memory Cipher (AES-256-GCM Page Encryption)
pub const TransparentMemoryCipher = struct {
    key: [32]u8,
    allocator: std.mem.Allocator,
    last_tx_nonce: u64 = 0,
    has_tx_nonce: bool = false,
    last_rx_nonce: u64 = 0,
    has_rx_nonce: bool = false,

    pub fn init(allocator: std.mem.Allocator) TransparentMemoryCipher {
        var master_root: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &master_root);
        std.Options.debug_io.random(&master_root);

        const req = SgxKeyRequest{
            .key_policy = 1,
            .isv_svn = 1,
            .isv_prod_id = 100,
            .key_id = @splat(0x42),
        };
        const derived_key = EnclaveKeyDerivation.deriveHardwareKey(req, &master_root) catch master_root;
        return .{
            .key = derived_key,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *TransparentMemoryCipher) void {
        std.crypto.secureZero(u8, &self.key);
        self.last_tx_nonce = 0;
        self.has_tx_nonce = false;
        self.last_rx_nonce = 0;
        self.has_rx_nonce = false;
    }

    fn buildPageAad(page_context: ?u64, aad_buf: *[16]u8) []const u8 {
        if (page_context) |ctx| {
            @memcpy(aad_buf[0..8], "ZYGOS_PG");
            std.mem.writeInt(u64, aad_buf[8..16], ctx, .little);
            return aad_buf[0..16];
        }
        return "";
    }

    pub fn encryptPage(self: *TransparentMemoryCipher, page_bytes: []u8, nonce_counter: u64) ![16]u8 {
        return self.encryptPageWithAad(page_bytes, nonce_counter, null);
    }

    pub fn encryptPageWithAad(self: *TransparentMemoryCipher, page_bytes: []u8, nonce_counter: u64, page_context: ?u64) ![16]u8 {
        if (self.has_tx_nonce and nonce_counter <= self.last_tx_nonce) {
            return error.NonceReuseOrRegression;
        }
        var tag: [16]u8 = undefined;
        var nonce: [12]u8 = @splat(0);
        std.mem.writeInt(u64, nonce[0..8], nonce_counter, .little);

        var aad_buf: [16]u8 = undefined;
        const aad = buildPageAad(page_context, &aad_buf);

        const cipher = std.crypto.aead.aes_gcm.Aes256Gcm;
        cipher.encrypt(page_bytes, &tag, page_bytes, aad, nonce, self.key);
        self.last_tx_nonce = nonce_counter;
        self.has_tx_nonce = true;
        return tag;
    }

    pub fn decryptPage(self: *TransparentMemoryCipher, page_bytes: []u8, tag: [16]u8, nonce_counter: u64) !void {
        return self.decryptPageWithAad(page_bytes, tag, nonce_counter, null);
    }

    pub fn decryptPageWithAad(self: *TransparentMemoryCipher, page_bytes: []u8, tag: [16]u8, nonce_counter: u64, page_context: ?u64) !void {
        if (self.has_rx_nonce and nonce_counter <= self.last_rx_nonce) {
            return error.NonceReuseOrRegression;
        }
        var nonce: [12]u8 = @splat(0);
        std.mem.writeInt(u64, nonce[0..8], nonce_counter, .little);

        var aad_buf: [16]u8 = undefined;
        const aad = buildPageAad(page_context, &aad_buf);

        const cipher = std.crypto.aead.aes_gcm.Aes256Gcm;
        try cipher.decrypt(page_bytes, page_bytes, tag, aad, nonce, self.key);
        self.last_rx_nonce = nonce_counter;
        self.has_rx_nonce = true;
    }
};

/// Encrypted ecall & ocall Syscall Marshaling Table
pub const EncryptedCallChannel = struct {
    cipher: TransparentMemoryCipher,
    last_ecall_tx_nonce: u64 = 0,
    has_ecall_tx_nonce: bool = false,
    last_ecall_rx_nonce: u64 = 0,
    has_ecall_rx_nonce: bool = false,
    last_ocall_tx_nonce: u64 = 0,
    has_ocall_tx_nonce: bool = false,
    last_ocall_rx_nonce: u64 = 0,
    has_ocall_rx_nonce: bool = false,

    pub const OcallSyscallId = enum(u32) {
        fd_write = 1,
        fd_read = 2,
        clock_time_get = 3,
        sock_send = 4,
        sock_recv = 5,
    };

    pub fn init(allocator: std.mem.Allocator) EncryptedCallChannel {
        return .{
            .cipher = TransparentMemoryCipher.init(allocator),
        };
    }

    pub fn deinit(self: *EncryptedCallChannel) void {
        self.cipher.deinit();
        self.last_ecall_tx_nonce = 0;
        self.has_ecall_tx_nonce = false;
        self.last_ecall_rx_nonce = 0;
        self.has_ecall_rx_nonce = false;
        self.last_ocall_tx_nonce = 0;
        self.has_ocall_tx_nonce = false;
        self.last_ocall_rx_nonce = 0;
        self.has_ocall_rx_nonce = false;
    }

    fn buildSyscallAad(direction: [4]u8, syscall_id: OcallSyscallId) [12]u8 {
        var aad: [12]u8 = undefined;
        @memcpy(aad[0..4], &direction);
        @memcpy(aad[4..8], "ZYGS");
        std.mem.writeInt(u32, aad[8..12], @backingInt(syscall_id), .little);
        return aad;
    }

    fn buildNonce(dir_tag: u32, nonce_val: u64) [12]u8 {
        var nonce: [12]u8 = undefined;
        std.mem.writeInt(u64, nonce[0..8], nonce_val, .little);
        std.mem.writeInt(u32, nonce[8..12], dir_tag, .little);
        return nonce;
    }

    pub fn ecall(self: *EncryptedCallChannel, payload: []u8, nonce: u64) ![16]u8 {
        if (self.has_ecall_tx_nonce and nonce <= self.last_ecall_tx_nonce) {
            return error.NonceReuseOrRegression;
        }
        var tag: [16]u8 = undefined;
        const n = buildNonce(0x4543414C, nonce);
        std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(payload, &tag, payload, "ECALZYGS", n, self.cipher.key);
        self.last_ecall_tx_nonce = nonce;
        self.has_ecall_tx_nonce = true;
        return tag;
    }

    pub fn decryptEcall(self: *EncryptedCallChannel, payload: []u8, tag: [16]u8, nonce: u64) !void {
        if (self.has_ecall_rx_nonce and nonce <= self.last_ecall_rx_nonce) {
            return error.NonceReuseOrRegression;
        }
        const n = buildNonce(0x4543414C, nonce);
        try std.crypto.aead.aes_gcm.Aes256Gcm.decrypt(payload, payload, tag, "ECALZYGS", n, self.cipher.key);
        self.last_ecall_rx_nonce = nonce;
        self.has_ecall_rx_nonce = true;
    }

    pub fn sealOcall(self: *EncryptedCallChannel, syscall_id: OcallSyscallId, payload: []u8, nonce: u64) ![16]u8 {
        if (self.has_ocall_tx_nonce and nonce <= self.last_ocall_tx_nonce) {
            return error.NonceReuseOrRegression;
        }
        var tag: [16]u8 = undefined;
        const aad = buildSyscallAad("OCAL".*, syscall_id);
        const n = buildNonce(0x4F43414C, nonce);
        std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(payload, &tag, payload, &aad, n, self.cipher.key);
        self.last_ocall_tx_nonce = nonce;
        self.has_ocall_tx_nonce = true;
        return tag;
    }

    pub fn ocall(self: *EncryptedCallChannel, syscall_id: OcallSyscallId, payload: []u8, tag: [16]u8, nonce: u64) !void {
        if (self.has_ocall_rx_nonce and nonce <= self.last_ocall_rx_nonce) {
            return error.NonceReuseOrRegression;
        }
        const aad = buildSyscallAad("OCAL".*, syscall_id);
        const n = buildNonce(0x4F43414C, nonce);
        try std.crypto.aead.aes_gcm.Aes256Gcm.decrypt(payload, payload, tag, &aad, n, self.cipher.key);
        self.last_ocall_rx_nonce = nonce;
        self.has_ocall_rx_nonce = true;
    }
};
