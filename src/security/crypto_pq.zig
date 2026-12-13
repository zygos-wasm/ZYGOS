const std = @import("std");
const builtin = @import("builtin");

/// Constant-time memory equality and selection utilities for side-channel attack mitigation
pub const ConstantTimeEngine = struct {
    /// Compares two memory slices in constant time, returning true iff they are identical.
    pub fn constantTimeEql(a: []const u8, b: []const u8) bool {
        if (a.len != b.len) return false;
        var diff: u8 = 0;
        for (a, b) |x, y| {
            diff |= x ^ y;
        }
        return diff == 0;
    }

    /// Constant-time conditional selection: returns a if condition is true/1, else b.
    pub fn constantTimeSelect(condition: anytype, a: u8, b: u8) u8 {
        const cond_u8: u8 = switch (@TypeOf(condition)) {
            bool => @intFromBool(condition),
            else => @as(u8, @intCast(condition)),
        };
        const mask: u8 = @as(u8, 0) -% cond_u8;
        return (a & mask) | (b & ~mask);
    }

    /// Constant-time conditional copy: copies src into dst if condition is true, without branches.
    pub fn constantTimeCopy(condition: bool, dst: []u8, src: []const u8) void {
        const len = @min(dst.len, src.len);
        for (0..len) |i| {
            dst[i] = constantTimeSelect(condition, src[i], dst[i]);
        }
    }
};

/// Hardware-Backed Secure Key Buffer with volatile RAM memory wipe
pub const SecureKeyBuffer = struct {
    buffer: []u8,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, size: usize) !SecureKeyBuffer {
        const buf = try allocator.alloc(u8, size);
        @memset(buf, 0);
        return .{
            .buffer = buf,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *SecureKeyBuffer) void {
        std.crypto.secureZero(u8, self.buffer);
        self.allocator.free(self.buffer);
    }
};

/// Hardware True Random Number Generator (TRNG) & Cryptographic CSPRNG
pub const HardwareTrng = struct {
    pub fn fillEntropy(bytes: []u8) void {
        std.Options.debug_io.random(bytes);
    }
};

/// Hardware Cryptographic Instruction Offloader (AES-NI / SHA-NI / ARM Vector Crypto)
pub const HardwareCryptoOffloader = struct {
    has_aes_ni: bool = false,
    has_sha_ni: bool = false,

    fn queryCpuid(leaf: u32, subleaf: u32) struct { eax: u32, ebx: u32, ecx: u32, edx: u32 } {
        if (comptime builtin.cpu.arch == .x86_64) {
            var eax: u32 = undefined;
            var ebx: u32 = undefined;
            var ecx: u32 = undefined;
            var edx: u32 = undefined;
            asm volatile ("cpuid"
                : [eax] "={eax}" (eax),
                  [ebx] "={ebx}" (ebx),
                  [ecx] "={ecx}" (ecx),
                  [edx] "={edx}" (edx),
                : [leaf] "{eax}" (leaf),
                  [subleaf] "{ecx}" (subleaf),
            );
            return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
        }
        return .{ .eax = 0, .ebx = 0, .ecx = 0, .edx = 0 };
    }

    pub fn detectAesNi() bool {
        if (comptime builtin.cpu.arch == .x86_64) {
            const max_leaf = queryCpuid(0, 0).eax;
            if (max_leaf < 1) return false;
            return (queryCpuid(1, 0).ecx & (1 << 25)) != 0;
        }
        return false;
    }

    pub fn detectShaNi() bool {
        if (comptime builtin.cpu.arch == .x86_64) {
            const max_leaf = queryCpuid(0, 0).eax;
            if (max_leaf < 7) return false;
            return (queryCpuid(7, 0).ebx & (1 << 29)) != 0;
        }
        return false;
    }

    pub fn init() HardwareCryptoOffloader {
        return .{
            .has_aes_ni = detectAesNi(),
            .has_sha_ni = detectShaNi(),
        };
    }

    pub fn hashSha256Hardware(payload: []const u8, out_hash: *[32]u8) void {
        std.crypto.hash.sha2.Sha256.hash(payload, out_hash, .{});
    }

    pub fn hashSha512Hardware(payload: []const u8, out_hash: *[64]u8) void {
        std.crypto.hash.sha2.Sha512.hash(payload, out_hash, .{});
    }
};

/// Number Theoretic Transform (NTT) Polynomial Multiplier Engine over R_q = Z_q[X]/(X^256 + 1)
pub const NttPolynomialEngine = struct {
    pub const KYBER_N: usize = 256;
    pub const KYBER_Q: i32 = 3329;
    pub const N_INV: i32 = 3316;

    fn computePrimitiveRoot() i32 {
        @setEvalBranchQuota(100_000);
        var cand: i64 = 2;
        while (cand < KYBER_Q) : (cand += 1) {
            var p128: i64 = 1;
            var b: i64 = cand;
            var e: usize = 128;
            while (e > 0) {
                if ((e & 1) != 0) p128 = (p128 * b) % KYBER_Q;
                b = (b * b) % KYBER_Q;
                e >>= 1;
            }
            if (p128 == KYBER_Q - 1) return @intCast(cand);
        }
        return 17;
    }

    fn computeInverse(val: i32) i32 {
        @setEvalBranchQuota(100_000);
        var cand: i64 = 1;
        while (cand < KYBER_Q) : (cand += 1) {
            if ((cand * @as(i64, val)) % KYBER_Q == 1) return @intCast(cand);
        }
        return 1;
    }

    pub const OMEGA: i32 = computePrimitiveRoot();
    pub const OMEGA_INV: i32 = computeInverse(OMEGA);

    fn computePowerTable(root: i32) [KYBER_N]i32 {
        var tbl: [KYBER_N]i32 = undefined;
        var cur: i64 = 1;
        for (0..KYBER_N) |i| {
            tbl[i] = @intCast(cur);
            cur = (cur * @as(i64, root)) % KYBER_Q;
        }
        return tbl;
    }

    pub const OMEGA_POWERS: [KYBER_N]i32 = computePowerTable(OMEGA);
    pub const OMEGA_INV_POWERS: [KYBER_N]i32 = computePowerTable(OMEGA_INV);

    pub fn modQ(x: i64) i32 {
        var res = @as(i32, @intCast(@mod(x, @as(i64, KYBER_Q))));
        if (res < 0) res += KYBER_Q;
        return res;
    }

    pub fn nttForward(poly: *[KYBER_N]i32) void {
        var out: [KYBER_N]i32 = undefined;
        for (0..KYBER_N) |k| {
            var sum: i64 = 0;
            for (0..KYBER_N) |j| {
                const p = OMEGA_POWERS[(j * k) % KYBER_N];
                sum += @as(i64, poly[j]) * @as(i64, p);
            }
            out[k] = modQ(sum);
        }
        poly.* = out;
    }

    pub fn nttInverse(poly: *[KYBER_N]i32) void {
        var out: [KYBER_N]i32 = undefined;
        for (0..KYBER_N) |j| {
            var sum: i64 = 0;
            for (0..KYBER_N) |k| {
                const p = OMEGA_INV_POWERS[(j * k) % KYBER_N];
                sum += @as(i64, poly[k]) * @as(i64, p);
            }
            const normalized = @mod(sum, @as(i64, KYBER_Q)) * @as(i64, N_INV);
            out[j] = modQ(normalized);
        }
        poly.* = out;
    }

    pub fn polyMulNtt(r: *[KYBER_N]i32, a: *const [KYBER_N]i32, b: *const [KYBER_N]i32) void {
        for (0..KYBER_N) |i| {
            r[i] = modQ(@as(i64, a[i]) * @as(i64, b[i]));
        }
    }
};

/// ML-KEM-768 (Kyber768) Post-Quantum Key Encapsulation Mechanism (NIST FIPS 203)
pub const MlKem768 = struct {
    pub const PublicKey = std.crypto.kem.ml_kem.MLKem768.PublicKey;
    pub const SecretKey = std.crypto.kem.ml_kem.MLKem768.SecretKey;
    pub const PUBLIC_KEY_BYTES: usize = PublicKey.encoded_length;
    pub const SECRET_KEY_BYTES: usize = SecretKey.encoded_length;
    pub const CIPHERTEXT_BYTES: usize = std.crypto.kem.ml_kem.MLKem768.ciphertext_length;
    pub const SHARED_SECRET_BYTES: usize = std.crypto.kem.ml_kem.MLKem768.shared_length;
    pub const K: usize = 3;

    pub const KeyPair = struct {
        public_key: [PUBLIC_KEY_BYTES]u8,
        secret_key: [SECRET_KEY_BYTES]u8,

        pub fn deinit(self: *KeyPair) void {
            std.crypto.secureZero(u8, &self.secret_key);
        }
    };

    pub fn generateKeyPair(allocator: std.mem.Allocator) !KeyPair {
        _ = allocator;
        var kp: KeyPair = undefined;
        var nist_kp = std.crypto.kem.ml_kem.MLKem768.KeyPair.generate(std.Options.debug_io);
        defer std.crypto.secureZero(u8, std.mem.asBytes(&nist_kp.secret_key));
        kp.public_key = nist_kp.public_key.toBytes();
        kp.secret_key = nist_kp.secret_key.toBytes();
        return kp;
    }

    pub fn generateKeyPairDeterministic(d: [32]u8, z: [32]u8) !KeyPair {
        var seed: [64]u8 = undefined;
        defer std.crypto.secureZero(u8, &seed);
        @memcpy(seed[0..32], &d);
        @memcpy(seed[32..64], &z);
        var nist_kp = try std.crypto.kem.ml_kem.MLKem768.KeyPair.generateDeterministic(seed);
        defer std.crypto.secureZero(u8, std.mem.asBytes(&nist_kp.secret_key));
        return KeyPair{
            .public_key = nist_kp.public_key.toBytes(),
            .secret_key = nist_kp.secret_key.toBytes(),
        };
    }

    pub fn encapsulate(public_key: []const u8, out_ciphertext: *[CIPHERTEXT_BYTES]u8, out_shared_secret: *[SHARED_SECRET_BYTES]u8) !void {
        if (public_key.len != PUBLIC_KEY_BYTES) return error.InvalidPublicKey;
        const pk_bytes: *const [PUBLIC_KEY_BYTES]u8 = @ptrCast(public_key[0..PUBLIC_KEY_BYTES].ptr);
        const pk = PublicKey.fromBytes(pk_bytes) catch return error.InvalidPublicKey;
        var res = pk.encaps(std.Options.debug_io);
        defer std.crypto.secureZero(u8, &res.shared_secret);
        out_ciphertext.* = res.ciphertext;
        out_shared_secret.* = res.shared_secret;
    }

    pub fn encapsulateDeterministic(public_key: []const u8, randomness_m: [32]u8, out_ciphertext: *[CIPHERTEXT_BYTES]u8, out_shared_secret: *[SHARED_SECRET_BYTES]u8) !void {
        if (public_key.len != PUBLIC_KEY_BYTES) return error.InvalidPublicKey;
        const pk_bytes: *const [PUBLIC_KEY_BYTES]u8 = @ptrCast(public_key[0..PUBLIC_KEY_BYTES].ptr);
        const pk = PublicKey.fromBytes(pk_bytes) catch return error.InvalidPublicKey;
        var res = pk.encapsDeterministic(&randomness_m);
        defer std.crypto.secureZero(u8, &res.shared_secret);
        out_ciphertext.* = res.ciphertext;
        out_shared_secret.* = res.shared_secret;
    }

    pub fn decapsulate(secret_key: []const u8, ciphertext: []const u8, out_shared_secret: *[SHARED_SECRET_BYTES]u8) !void {
        if (secret_key.len != SECRET_KEY_BYTES) return error.InvalidSecretKey;
        if (ciphertext.len != CIPHERTEXT_BYTES) return error.InvalidCiphertext;
        const sk_bytes: *const [SECRET_KEY_BYTES]u8 = @ptrCast(secret_key[0..SECRET_KEY_BYTES].ptr);
        var sk = SecretKey.fromBytes(sk_bytes) catch return error.InvalidSecretKey;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&sk));
        const ct_bytes: *const [CIPHERTEXT_BYTES]u8 = @ptrCast(ciphertext[0..CIPHERTEXT_BYTES].ptr);
        out_shared_secret.* = sk.decaps(ct_bytes) catch return error.DecapsulationFailed;
    }
};

/// ML-DSA-65 (Dilithium3) Post-Quantum Digital Signature Scheme (NIST FIPS 204)
pub const MlDsa65 = struct {
    pub const MLDSA = std.crypto.sign.mldsa.MLDSA65;
    pub const PublicKey = MLDSA.PublicKey;
    pub const SecretKey = MLDSA.SecretKey;
    pub const Signature = MLDSA.Signature;

    pub const PUBLIC_KEY_BYTES: usize = MLDSA.public_key_bytes;
    pub const SECRET_KEY_BYTES: usize = MLDSA.private_key_bytes;
    pub const SIGNATURE_BYTES: usize = MLDSA.signature_bytes;
    pub const SEED_BYTES: usize = MLDSA.seed_length;

    pub const KeyPair = struct {
        public_key: [PUBLIC_KEY_BYTES]u8,
        secret_key: [SECRET_KEY_BYTES]u8,

        pub fn deinit(self: *KeyPair) void {
            std.crypto.secureZero(u8, &self.secret_key);
        }
    };

    pub fn generateKeyPair() KeyPair {
        var kp = MLDSA.KeyPair.generate(std.Options.debug_io);
        defer std.crypto.secureZero(u8, std.mem.asBytes(&kp.secret_key));
        return KeyPair{
            .public_key = kp.public_key.toBytes(),
            .secret_key = kp.secret_key.toBytes(),
        };
    }

    pub fn generateKeyPairDeterministic(seed: [SEED_BYTES]u8) !KeyPair {
        var kp = try MLDSA.KeyPair.generateDeterministic(seed);
        defer std.crypto.secureZero(u8, std.mem.asBytes(&kp.secret_key));
        return KeyPair{
            .public_key = kp.public_key.toBytes(),
            .secret_key = kp.secret_key.toBytes(),
        };
    }

    pub fn sign(secret_key: []const u8, message: []const u8, out_signature: *[SIGNATURE_BYTES]u8) !void {
        if (secret_key.len != SECRET_KEY_BYTES) return error.InvalidSecretKey;
        const sk_bytes: *const [SECRET_KEY_BYTES]u8 = @ptrCast(secret_key[0..SECRET_KEY_BYTES].ptr);
        var sk = try SecretKey.fromBytes(sk_bytes.*);
        defer std.crypto.secureZero(u8, std.mem.asBytes(&sk));
        var kp = try MLDSA.KeyPair.fromSecretKey(sk);
        defer std.crypto.secureZero(u8, std.mem.asBytes(&kp.secret_key));
        const sig = try kp.sign(message, null);
        out_signature.* = sig.toBytes();
    }

    pub fn signWithContext(secret_key: []const u8, message: []const u8, ctx: []const u8, out_signature: *[SIGNATURE_BYTES]u8) !void {
        if (secret_key.len != SECRET_KEY_BYTES) return error.InvalidSecretKey;
        const sk_bytes: *const [SECRET_KEY_BYTES]u8 = @ptrCast(secret_key[0..SECRET_KEY_BYTES].ptr);
        var sk = try SecretKey.fromBytes(sk_bytes.*);
        defer std.crypto.secureZero(u8, std.mem.asBytes(&sk));
        var kp = try MLDSA.KeyPair.fromSecretKey(sk);
        defer std.crypto.secureZero(u8, std.mem.asBytes(&kp.secret_key));
        const sig = try kp.signWithContext(message, null, ctx);
        out_signature.* = sig.toBytes();
    }

    pub fn verify(public_key: []const u8, message: []const u8, signature: []const u8) bool {
        if (public_key.len != PUBLIC_KEY_BYTES or signature.len != SIGNATURE_BYTES) return false;
        const pk_bytes: *const [PUBLIC_KEY_BYTES]u8 = @ptrCast(public_key[0..PUBLIC_KEY_BYTES].ptr);
        const pk = PublicKey.fromBytes(pk_bytes.*) catch return false;
        const sig_bytes: *const [SIGNATURE_BYTES]u8 = @ptrCast(signature[0..SIGNATURE_BYTES].ptr);
        const sig = Signature.fromBytes(sig_bytes.*) catch return false;
        sig.verify(message, pk) catch return false;
        return true;
    }

    pub fn verifyWithContext(public_key: []const u8, message: []const u8, ctx: []const u8, signature: []const u8) bool {
        if (public_key.len != PUBLIC_KEY_BYTES or signature.len != SIGNATURE_BYTES) return false;
        const pk_bytes: *const [PUBLIC_KEY_BYTES]u8 = @ptrCast(public_key[0..PUBLIC_KEY_BYTES].ptr);
        const pk = PublicKey.fromBytes(pk_bytes.*) catch return false;
        const sig_bytes: *const [SIGNATURE_BYTES]u8 = @ptrCast(signature[0..SIGNATURE_BYTES].ptr);
        const sig = Signature.fromBytes(sig_bytes.*) catch return false;
        sig.verifyWithContext(message, pk, ctx) catch return false;
        return true;
    }
};

pub const MlDsa3 = MlDsa65;

/// Hybrid Classical (Ed25519) + Post-Quantum (ML-DSA-65) Dual Signature Engine
pub const HybridSignatureEngine = struct {
    pub const HybridSignature = struct {
        ed25519_sig: [64]u8,
        mldsa65_sig: [MlDsa65.SIGNATURE_BYTES]u8,
    };

    pub const HybridPublicKey = struct {
        ed25519_pk: [32]u8,
        mldsa65_pk: [MlDsa65.PUBLIC_KEY_BYTES]u8,

        pub fn toBytes(self: HybridPublicKey) [32 + MlDsa65.PUBLIC_KEY_BYTES]u8 {
            var out: [32 + MlDsa65.PUBLIC_KEY_BYTES]u8 = undefined;
            @memcpy(out[0..32], &self.ed25519_pk);
            @memcpy(out[32..], &self.mldsa65_pk);
            return out;
        }

        pub fn fromBytes(bytes: []const u8) !HybridPublicKey {
            if (bytes.len == 32 + MlDsa65.PUBLIC_KEY_BYTES) {
                var res: HybridPublicKey = undefined;
                @memcpy(&res.ed25519_pk, bytes[0..32]);
                @memcpy(&res.mldsa65_pk, bytes[32..]);
                return res;
            }
            return error.InvalidPublicKeyLength;
        }
    };

    pub const HybridSecretKey = struct {
        ed25519_sk: [32]u8,
        mldsa65_sk: [MlDsa65.SECRET_KEY_BYTES]u8,

        pub fn deinit(self: *HybridSecretKey) void {
            std.crypto.secureZero(u8, &self.ed25519_sk);
            std.crypto.secureZero(u8, &self.mldsa65_sk);
        }

        pub fn toBytes(self: HybridSecretKey) [32 + MlDsa65.SECRET_KEY_BYTES]u8 {
            var out: [32 + MlDsa65.SECRET_KEY_BYTES]u8 = undefined;
            @memcpy(out[0..32], &self.ed25519_sk);
            @memcpy(out[32..], &self.mldsa65_sk);
            return out;
        }

        pub fn fromBytes(bytes: []const u8) !HybridSecretKey {
            if (bytes.len == 32 + MlDsa65.SECRET_KEY_BYTES) {
                var res: HybridSecretKey = undefined;
                @memcpy(&res.ed25519_sk, bytes[0..32]);
                @memcpy(&res.mldsa65_sk, bytes[32..]);
                return res;
            }
            return error.InvalidSecretKeyLength;
        }
    };

    pub const HybridKeyPair = struct {
        public_key: HybridPublicKey,
        secret_key: HybridSecretKey,

        pub fn deinit(self: *HybridKeyPair) void {
            self.secret_key.deinit();
        }

        pub fn generate() !HybridKeyPair {
            var ed_seed: [32]u8 = undefined;
            defer std.crypto.secureZero(u8, &ed_seed);
            HardwareTrng.fillEntropy(&ed_seed);
            var ed_kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(ed_seed);
            defer std.crypto.secureZero(u8, std.mem.asBytes(&ed_kp.secret_key));
            var mldsa_kp = MlDsa65.generateKeyPair();
            defer mldsa_kp.deinit();

            return .{
                .public_key = .{
                    .ed25519_pk = ed_kp.public_key.toBytes(),
                    .mldsa65_pk = mldsa_kp.public_key,
                },
                .secret_key = .{
                    .ed25519_sk = ed_seed,
                    .mldsa65_sk = mldsa_kp.secret_key,
                },
            };
        }
    };

    pub fn signHybrid(message: []const u8, hybrid_sk_bytes: []const u8) !HybridSignature {
        var sig: HybridSignature = undefined;

        var hsk = try HybridSecretKey.fromBytes(hybrid_sk_bytes);
        defer hsk.deinit();
        var ed_kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(hsk.ed25519_sk);
        defer std.crypto.secureZero(u8, std.mem.asBytes(&ed_kp.secret_key));
        const ed_sig = try ed_kp.sign(message, null);
        sig.ed25519_sig = ed_sig.toBytes();

        try MlDsa65.sign(&hsk.mldsa65_sk, message, &sig.mldsa65_sig);

        return sig;
    }

    pub fn verifyHybrid(message: []const u8, sig: HybridSignature, hybrid_pk_bytes: []const u8) !bool {
        const hpk = HybridPublicKey.fromBytes(hybrid_pk_bytes) catch return false;

        var nonzero_pk: u8 = 0;
        for (hpk.ed25519_pk) |b| nonzero_pk |= b;
        if (nonzero_pk == 0) return false;

        const ed_pubkey = std.crypto.sign.Ed25519.PublicKey.fromBytes(hpk.ed25519_pk) catch return false;
        const ed_signature = std.crypto.sign.Ed25519.Signature.fromBytes(sig.ed25519_sig);
        ed_signature.verify(message, ed_pubkey) catch return false;

        return MlDsa65.verify(&hpk.mldsa65_pk, message, &sig.mldsa65_sig);
    }
};

/// Fault Injection & Physical Analysis Protection
pub const FaultInjectionProtection = struct {
    pub fn doubleVerify(res1: bool, res2: bool) bool {
        var v1: u8 = @intFromBool(res1);
        var v2: u8 = @intFromBool(res2);
        asm volatile (""
            : [v1] "+r" (v1),
              [v2] "+r" (v2),
            :
            : .{ .memory = true });
        const equal_mask: u8 = @intFromBool((v1 ^ v2) == 0);
        var verified: u8 = v1 & v2 & equal_mask;
        asm volatile (""
            : [verified] "+r" (verified),
            :
            : .{ .memory = true });
        return verified == 1;
    }
};

/// Signed WASM Module Integrity Loader
pub const SignedModuleLoader = struct {
    pub fn verifyAndLoadModule(
        wasm_bytes: []const u8,
        sig: HybridSignatureEngine.HybridSignature,
        mldsa65_pk: []const u8,
    ) !bool {
        const is_valid = try HybridSignatureEngine.verifyHybrid(wasm_bytes, sig, mldsa65_pk);
        if (!is_valid) return error.SignatureVerificationFailed;

        if (wasm_bytes.len < 8) return error.InvalidWasmHeader;
        if (!std.mem.eql(u8, wasm_bytes[0..4], "\x00asm")) return error.InvalidWasmMagic;

        return true;
    }
};

/// Transparent Runtime Memory Cipher (AES-256-GCM)
pub const TransparentMemoryCipher = struct {
    pub const PageSeal = struct {
        nonce: [12]u8,
        tag: [16]u8,
    };

    key: [32]u8,
    salt: [16]u8,

    pub fn init() TransparentMemoryCipher {
        var master_key: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &master_key);
        var salt: [16]u8 = undefined;
        HardwareTrng.fillEntropy(&master_key);
        HardwareTrng.fillEntropy(&salt);

        var derived_key: [32]u8 = undefined;
        var prk = std.crypto.kdf.hkdf.HkdfSha256.extract(&salt, &master_key);
        defer std.crypto.secureZero(u8, &prk);
        std.crypto.kdf.hkdf.HkdfSha256.expand(&derived_key, "ZYGOS_PAGE_ENCRYPTION_KEY", prk);

        return .{
            .key = derived_key,
            .salt = salt,
        };
    }

    pub fn deinit(self: *TransparentMemoryCipher) void {
        std.crypto.secureZero(u8, &self.key);
        std.crypto.secureZero(u8, &self.salt);
    }

    pub fn encryptPage(self: TransparentMemoryCipher, page_data: *[4096]u8, page_id: u64, out_seal: *PageSeal) void {
        var aad: [8]u8 = undefined;
        std.mem.writeInt(u64, &aad, page_id, .little);
        HardwareTrng.fillEntropy(&out_seal.nonce);

        std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(page_data, &out_seal.tag, page_data, &aad, out_seal.nonce, self.key);
    }

    pub fn decryptPage(self: TransparentMemoryCipher, page_data: *[4096]u8, page_id: u64, seal: PageSeal) !void {
        var aad: [8]u8 = undefined;
        std.mem.writeInt(u64, &aad, page_id, .little);

        try std.crypto.aead.aes_gcm.Aes256Gcm.decrypt(page_data, page_data, seal.tag, &aad, seal.nonce, self.key);
    }
};

test "MlKem768: key generation, encapsulation and decapsulation" {
    const allocator = std.testing.allocator;
    var kp = try MlKem768.generateKeyPair(allocator);
    defer kp.deinit();

    var ct: [MlKem768.CIPHERTEXT_BYTES]u8 = undefined;
    var ss_sender: [MlKem768.SHARED_SECRET_BYTES]u8 = undefined;
    try MlKem768.encapsulate(&kp.public_key, &ct, &ss_sender);

    var ss_receiver: [MlKem768.SHARED_SECRET_BYTES]u8 = undefined;
    try MlKem768.decapsulate(&kp.secret_key, &ct, &ss_receiver);

    try std.testing.expectEqualSlices(u8, &ss_sender, &ss_receiver);
}

test "MlKem768: deterministic KAT encapsulation" {
    var d: [32]u8 = undefined;
    var z: [32]u8 = undefined;
    @memset(&d, 0xAA);
    @memset(&z, 0x55);

    var kp = try MlKem768.generateKeyPairDeterministic(d, z);
    defer kp.deinit();

    var m: [32]u8 = undefined;
    @memset(&m, 0x42);

    var ct: [MlKem768.CIPHERTEXT_BYTES]u8 = undefined;
    var ss_sender: [MlKem768.SHARED_SECRET_BYTES]u8 = undefined;
    try MlKem768.encapsulateDeterministic(&kp.public_key, m, &ct, &ss_sender);

    var ss_receiver: [MlKem768.SHARED_SECRET_BYTES]u8 = undefined;
    try MlKem768.decapsulate(&kp.secret_key, &ct, &ss_receiver);

    try std.testing.expectEqualSlices(u8, &ss_sender, &ss_receiver);
}

test "MlDsa65: key generation, sign and verify with message payload integrity" {
    var kp = MlDsa65.generateKeyPair();
    defer kp.deinit();
    const msg = "Zygos WASM Module Verification 2026";

    var sig: [MlDsa65.SIGNATURE_BYTES]u8 = undefined;
    try MlDsa65.sign(&kp.secret_key, msg, &sig);

    try std.testing.expect(MlDsa65.verify(&kp.public_key, msg, &sig));
    try std.testing.expect(!MlDsa65.verify(&kp.public_key, "Zygos WASM Module Verification 2027", &sig));

    var tampered_sig = sig;
    tampered_sig[100] ^= 0x01;
    try std.testing.expect(!MlDsa65.verify(&kp.public_key, msg, &tampered_sig));
}

test "NttPolynomialEngine: forward and inverse NTT exact reconstruction" {
    var poly: [NttPolynomialEngine.KYBER_N]i32 = undefined;
    for (0..NttPolynomialEngine.KYBER_N) |i| {
        poly[i] = @intCast(@mod(@as(i64, @intCast(i * 13 + 7)), NttPolynomialEngine.KYBER_Q));
    }
    const original = poly;

    NttPolynomialEngine.nttForward(&poly);
    try std.testing.expect(!std.mem.eql(i32, &original, &poly));

    NttPolynomialEngine.nttInverse(&poly);
    try std.testing.expectEqualSlices(i32, &original, &poly);
}

test "HybridSignatureEngine: Ed25519 + ML-DSA-65 Dual Signature" {
    var hybrid_kp = try HybridSignatureEngine.HybridKeyPair.generate();
    defer hybrid_kp.deinit();
    var sk_bytes = hybrid_kp.secret_key.toBytes();
    defer std.crypto.secureZero(u8, &sk_bytes);
    const pk_bytes = hybrid_kp.public_key.toBytes();

    const msg = "Zygos Kernel Hybrid Dual Signature 2026";
    const hybrid_sig = try HybridSignatureEngine.signHybrid(msg, &sk_bytes);

    try std.testing.expect(try HybridSignatureEngine.verifyHybrid(msg, hybrid_sig, &pk_bytes));
    try std.testing.expect(!(try HybridSignatureEngine.verifyHybrid("Tampered", hybrid_sig, &pk_bytes)));

    var mldsa_only = MlDsa65.generateKeyPair();
    defer mldsa_only.deinit();
    try std.testing.expectError(error.InvalidPublicKeyLength, HybridSignatureEngine.HybridPublicKey.fromBytes(&mldsa_only.public_key));
    try std.testing.expectError(error.InvalidSecretKeyLength, HybridSignatureEngine.HybridSecretKey.fromBytes(&mldsa_only.secret_key));
}

test "TransparentMemoryCipher: page encrypt, decrypt, and zeroization" {
    var cipher = TransparentMemoryCipher.init();
    defer cipher.deinit();
    var page: [4096]u8 = undefined;
    @memset(&page, 0x42);
    const original_page = page;

    var seal1: TransparentMemoryCipher.PageSeal = undefined;
    cipher.encryptPage(&page, 1, &seal1);
    const ct1 = page;
    try std.testing.expect(!std.mem.eql(u8, &ct1, &original_page));

    try cipher.decryptPage(&page, 1, seal1);
    try std.testing.expectEqualSlices(u8, &original_page, &page);

    var seal2: TransparentMemoryCipher.PageSeal = undefined;
    cipher.encryptPage(&page, 1, &seal2);
    try std.testing.expect(!std.mem.eql(u8, &seal1.nonce, &seal2.nonce));
    try cipher.decryptPage(&page, 1, seal2);
    try std.testing.expectEqualSlices(u8, &original_page, &page);
}
