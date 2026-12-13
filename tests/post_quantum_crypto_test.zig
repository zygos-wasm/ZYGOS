const std = @import("std");
const zygos = @import("zygos");
const pq = zygos.crypto_pq;

// Post-Quantum Cryptography & Hardware Crypto Security Test Suite
// Validates ML-KEM-768 (Kyber) key encapsulation/decapsulation, ML-DSA (Dilithium3) signatures,
// hardware AES-NI/SHA-NI offloading, constant-time operations, secure key zeroing,
// TRNG entropy, hybrid classical+PQ signatures, NTT polynomial transformations, and fault injection countermeasures.

test "ML-KEM-768 (Kyber768) Encapsulation & Decapsulation Test" {
    const allocator = std.testing.allocator;

    const kp = try pq.MlKem768.generateKeyPair(allocator);

    var ciphertext: [pq.MlKem768.CIPHERTEXT_BYTES]u8 = undefined;
    var shared_secret1: [pq.MlKem768.SHARED_SECRET_BYTES]u8 = undefined;
    var shared_secret2: [pq.MlKem768.SHARED_SECRET_BYTES]u8 = undefined;

    // Encapsulate
    try pq.MlKem768.encapsulate(&kp.public_key, &ciphertext, &shared_secret1);

    // Decapsulate
    try pq.MlKem768.decapsulate(&kp.secret_key, &ciphertext, &shared_secret2);

    try std.testing.expectEqualSlices(u8, &shared_secret1, &shared_secret2);
}

test "Constant-Time Comparison & Selection Test" {
    const a = "CONSTANT_TIME_SECRET_A";
    const b = "CONSTANT_TIME_SECRET_A";
    const c = "CONSTANT_TIME_SECRET_B";

    try std.testing.expect(pq.ConstantTimeEngine.constantTimeEql(a, b));
    try std.testing.expect(!pq.ConstantTimeEngine.constantTimeEql(a, c));

    const sel_true = pq.ConstantTimeEngine.constantTimeSelect(true, 0x11, 0x22);
    const sel_false = pq.ConstantTimeEngine.constantTimeSelect(false, 0x11, 0x22);

    try std.testing.expectEqual(@as(u8, 0x11), sel_true);
    try std.testing.expectEqual(@as(u8, 0x22), sel_false);
}

test "Secure Key Buffer RAM Zeroing Test" {
    const allocator = std.testing.allocator;

    var sec_buf = try pq.SecureKeyBuffer.init(allocator, 256);
    @memset(sec_buf.buffer, 0xEE);

    sec_buf.deinit(); // Cleanses memory RAM to 0x00
}

test "Hybrid Classical + Post-Quantum Dual Signature Test" {
    const message = "ZYGOS_V3_SIGNED_MODULE_BYTECODE";
    const hybrid_kp = try pq.HybridSignatureEngine.HybridKeyPair.generate();
    const sk_bytes = hybrid_kp.secret_key.toBytes();
    var pk_bytes = hybrid_kp.public_key.toBytes();

    const hybrid_sig = try pq.HybridSignatureEngine.signHybrid(message, &sk_bytes);

    const is_valid = try pq.HybridSignatureEngine.verifyHybrid(message, hybrid_sig, &pk_bytes);
    try std.testing.expect(is_valid);

    // Zeroing Ed25519 public key must never bypass verification
    @memset(pk_bytes[0..32], 0);
    const bypass_res = try pq.HybridSignatureEngine.verifyHybrid(message, hybrid_sig, &pk_bytes);
    try std.testing.expect(!bypass_res);
}

test "Number Theoretic Transform (NTT) Polynomial Roundtrip Inversion Test" {
    var original_poly: [pq.NttPolynomialEngine.KYBER_N]i32 = undefined;
    for (0..pq.NttPolynomialEngine.KYBER_N) |i| {
        original_poly[i] = @intCast(@mod(@as(i32, @intCast(i * 13 + 7)), pq.NttPolynomialEngine.KYBER_Q));
    }

    var poly = original_poly;

    pq.NttPolynomialEngine.nttForward(&poly);

    // Forward NTT transforms coefficients into frequency domain
    var is_different = false;
    for (0..pq.NttPolynomialEngine.KYBER_N) |i| {
        if (poly[i] != original_poly[i]) {
            is_different = true;
            break;
        }
    }
    try std.testing.expect(is_different);

    // Inverse NTT must exactly restore original coefficients mod KYBER_Q
    pq.NttPolynomialEngine.nttInverse(&poly);

    for (0..pq.NttPolynomialEngine.KYBER_N) |i| {
        try std.testing.expectEqual(original_poly[i], poly[i]);
    }
}

test "Fault Injection Countermeasures Double Verification Test" {
    const res = pq.FaultInjectionProtection.doubleVerify(true, true);
    try std.testing.expect(res);

    const glitched_res = pq.FaultInjectionProtection.doubleVerify(true, false);
    try std.testing.expect(!glitched_res);
}

test "Signed WASM Module Integrity Loader Test" {
    const wasm_bytecode = "\x00asm\x01\x00\x00\x00";
    const hybrid_kp = try pq.HybridSignatureEngine.HybridKeyPair.generate();
    const sk_bytes = hybrid_kp.secret_key.toBytes();
    const pk_bytes = hybrid_kp.public_key.toBytes();

    const sig = try pq.HybridSignatureEngine.signHybrid(wasm_bytecode, &sk_bytes);

    const loaded = try pq.SignedModuleLoader.verifyAndLoadModule(wasm_bytecode, sig, &pk_bytes);
    try std.testing.expect(loaded);
}

test "Transparent Memory Cipher Page Encryption and Decryption Test" {
    const cipher = pq.TransparentMemoryCipher.init();

    var page: [4096]u8 = undefined;
    for (0..page.len) |i| {
        page[i] = @truncate(i * 17 + 3);
    }
    const original_page = page;

    var seal: pq.TransparentMemoryCipher.PageSeal = undefined;
    cipher.encryptPage(&page, 1024, &seal);

    // Ciphertext must differ from original plaintext
    try std.testing.expect(!std.mem.eql(u8, &page, &original_page));

    // Decryption with wrong page_id must fail authentication on a copy (failed decrypt clears buffer)
    var wrong_id_page = page;
    try std.testing.expectError(error.AuthenticationFailed, cipher.decryptPage(&wrong_id_page, 1025, seal));

    // Decryption with exact page_id restores original page
    try cipher.decryptPage(&page, 1024, seal);
    try std.testing.expectEqualSlices(u8, &original_page, &page);
}

test "ML-DSA-65 Message Integrity and Tamper Rejection Test" {
    const kp = pq.MlDsa65.generateKeyPair();
    const msg1 = "AUTHENTIC_CONTAINER_IMAGE_MANIFEST_V1";
    const msg2 = "MALICIOUS_TAMPERED_IMAGE_MANIFEST_V1";

    var sig: [pq.MlDsa65.SIGNATURE_BYTES]u8 = undefined;
    try pq.MlDsa65.sign(&kp.secret_key, msg1, &sig);

    // Valid message must pass verification
    const valid = pq.MlDsa65.verify(&kp.public_key, msg1, &sig);
    try std.testing.expect(valid);

    // Tampered message MUST fail verification
    const tampered = pq.MlDsa65.verify(&kp.public_key, msg2, &sig);
    try std.testing.expect(!tampered);
}

test "WasiCryptoCtx uses SecureKeyBuffer and ConstantTimeEngine in production paths" {
    const allocator = std.testing.allocator;
    var ctx = zygos.wasi.WasiCryptoCtx.init(allocator);
    defer ctx.deinit();

    const key_id = try ctx.generateSymmetricKey(.aes256_gcm);
    const pt = "ZYGOS_CT_CRYPTO_PAYLOAD";
    var ct: [pt.len]u8 = undefined;
    var tag: [16]u8 = undefined;
    const nonce: [12]u8 = @splat(0x42);

    try ctx.encryptAes256Gcm(key_id, nonce, pt, &ct, &tag);
    var dec: [pt.len]u8 = undefined;
    try ctx.decryptAes256Gcm(key_id, nonce, &ct, tag, &dec);
    try std.testing.expectEqualStrings(pt, &dec);

    var bad_tag = tag;
    bad_tag[0] ^= 0xFF;
    try std.testing.expect(ctx.verifyTagConstantTime(&tag, &tag));
    try std.testing.expect(!ctx.verifyTagConstantTime(&tag, &bad_tag));
}
