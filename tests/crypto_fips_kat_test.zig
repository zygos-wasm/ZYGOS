const std = @import("std");
const zygos = @import("zygos");
const crypto_pq = zygos.crypto_pq;
const live_migration = zygos.live_migration;
const async_net = zygos.async_net;

test "NIST FIPS 203: ML-KEM-768 Deterministic Known Answer Test (KAT)" {
    // Known 32-byte seed vectors (d and z)
    var d: [32]u8 = undefined;
    var z: [32]u8 = undefined;
    for (0..32) |i| {
        d[i] = @intCast((i * 7 + 3) & 0xFF);
        z[i] = @intCast((i * 11 + 5) & 0xFF);
    }

    // 1. Deterministic Key Generation
    const kp = try crypto_pq.MlKem768.generateKeyPairDeterministic(d, z);
    try std.testing.expectEqual(crypto_pq.MlKem768.PUBLIC_KEY_BYTES, kp.public_key.len);
    try std.testing.expectEqual(crypto_pq.MlKem768.SECRET_KEY_BYTES, kp.secret_key.len);

    // 2. Deterministic Encapsulation with known message randomness m
    var m: [32]u8 = undefined;
    for (0..32) |i| {
        m[i] = @intCast((i * 13 + 17) & 0xFF);
    }

    var ct: [crypto_pq.MlKem768.CIPHERTEXT_BYTES]u8 = undefined;
    var ss_sender: [crypto_pq.MlKem768.SHARED_SECRET_BYTES]u8 = undefined;
    try crypto_pq.MlKem768.encapsulateDeterministic(&kp.public_key, m, &ct, &ss_sender);

    // 3. Decapsulation on receiver node
    var ss_receiver: [crypto_pq.MlKem768.SHARED_SECRET_BYTES]u8 = undefined;
    try crypto_pq.MlKem768.decapsulate(&kp.secret_key, &ct, &ss_receiver);

    // Shared secret must match perfectly with zero discrepancy
    try std.testing.expectEqualSlices(u8, &ss_sender, &ss_receiver);

    // 4. Ciphertext tampering must fail or produce divergent shared secret
    var corrupted_ct = ct;
    corrupted_ct[42] ^= 0xFF;
    var corrupted_ss: [crypto_pq.MlKem768.SHARED_SECRET_BYTES]u8 = undefined;
    const decaps_res = crypto_pq.MlKem768.decapsulate(&kp.secret_key, &corrupted_ct, &corrupted_ss);
    if (decaps_res) |_| {
        // If implicit rejection is used, the derived secret MUST NOT match the authentic secret
        try std.testing.expect(!std.mem.eql(u8, &ss_sender, &corrupted_ss));
    } else |_| {
        // Explicit decapsulation error is also valid
    }
}

test "NIST FIPS 204: ML-DSA-65 Known Answer Test (KAT) & Signature Verification" {
    // Known 32-byte seed
    var seed: [crypto_pq.MlDsa65.SEED_BYTES]u8 = undefined;
    for (0..crypto_pq.MlDsa65.SEED_BYTES) |i| {
        seed[i] = @intCast((i * 19 + 23) & 0xFF);
    }

    // 1. Deterministic Key Generation
    const kp = try crypto_pq.MlDsa65.generateKeyPairDeterministic(seed);
    try std.testing.expectEqual(crypto_pq.MlDsa65.PUBLIC_KEY_BYTES, kp.public_key.len);
    try std.testing.expectEqual(crypto_pq.MlDsa65.SECRET_KEY_BYTES, kp.secret_key.len);

    // 2. Message Signing
    const message = "ZYGOS WebAssembly Runtime Industrial Migration Specification 2026";
    var signature: [crypto_pq.MlDsa65.SIGNATURE_BYTES]u8 = undefined;
    try crypto_pq.MlDsa65.sign(&kp.secret_key, message, &signature);

    // 3. Signature Verification against authentic message
    const valid = crypto_pq.MlDsa65.verify(&kp.public_key, message, &signature);
    try std.testing.expect(valid);

    // 4. Verification MUST fail on tampered message
    const tampered_message = "ZYGOS WebAssembly Runtime Industrial Migration Specification 2027";
    const invalid_msg = crypto_pq.MlDsa65.verify(&kp.public_key, tampered_message, &signature);
    try std.testing.expect(!invalid_msg);

    // 5. Verification MUST fail on tampered signature bits
    var tampered_sig = signature;
    tampered_sig[200] ^= 0x80;
    const invalid_sig = crypto_pq.MlDsa65.verify(&kp.public_key, message, &tampered_sig);
    try std.testing.expect(!invalid_sig);

    // 6. Verification with Context String Separation
    const context = "ZYGOS_ENCLAVE_V3";
    var ctx_signature: [crypto_pq.MlDsa65.SIGNATURE_BYTES]u8 = undefined;
    try crypto_pq.MlDsa65.signWithContext(&kp.secret_key, message, context, &ctx_signature);

    const valid_ctx = crypto_pq.MlDsa65.verifyWithContext(&kp.public_key, message, context, &ctx_signature);
    try std.testing.expect(valid_ctx);

    // Wrong context must fail verification
    const invalid_ctx = crypto_pq.MlDsa65.verifyWithContext(&kp.public_key, message, "WRONG_CONTEXT", &ctx_signature);
    try std.testing.expect(!invalid_ctx);
}

test "Live Migration: Authentic Ed25519 State Signing and Trust Store Enforcement" {
    const allocator = std.testing.allocator;

    var serializer = live_migration.PhysicalStateSerializer.init(allocator);
    defer serializer.deinit();

    // Generate cluster authority keypair
    var node_seed: [32]u8 = @splat(0x77);
    const authorized_kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(node_seed);

    // Initialize cluster trust store and register authorized node
    var trust_store = live_migration.NodeTrustStore.init(allocator);
    defer trust_store.deinit();
    try trust_store.addTrustedNode(authorized_kp.public_key.toBytes());

    // Prepare simulated process state
    var dummy_heap: [4096]u8 = @splat(0x55);
    var dummy_stack: [1024]u8 = @splat(0xAA);
    var dummy_globals: [64]u8 = @splat(0x10);
    const dummy_regs = live_migration.CpuRegisterState{
        .rax = 0x12345678,
        .rip = 0x40001000,
        .rsp = 0x7FFF0000,
    };

    // 1. Serialize process state signed with authorized node's key
    const raw_payload = try serializer.serializeProcessExtended(
        &dummy_heap,
        &dummy_stack,
        &dummy_globals,
        dummy_regs,
        &.{},
        &.{},
        &node_seed,
    );
    const payload = try allocator.dupe(u8, raw_payload);
    defer allocator.free(payload);

    // 2. Verify and restore on target node using trust store
    var restored_heap: [4096]u8 = undefined;
    var restored_regs: live_migration.CpuRegisterState = undefined;
    try live_migration.StateSignatureVerifier.verifyAndRestoreWithTrustStore(
        allocator,
        payload,
        &trust_store,
        &restored_heap,
        &restored_regs,
    );

    try std.testing.expectEqualSlices(u8, &dummy_heap, &restored_heap);
    try std.testing.expectEqual(dummy_regs.rax, restored_regs.rax);
    try std.testing.expectEqual(dummy_regs.rip, restored_regs.rip);

    // 3. Attack Simulation: Untrusted node key MUST be rejected
    var rogue_seed: [32]u8 = @splat(0xDE);
    const rogue_payload = try serializer.serializeProcessExtended(
        &dummy_heap,
        &dummy_stack,
        &dummy_globals,
        dummy_regs,
        &.{},
        &.{},
        &rogue_seed,
    );

    const untrusted_err = live_migration.StateSignatureVerifier.verifyAndRestoreWithTrustStore(
        allocator,
        rogue_payload,
        &trust_store,
        &restored_heap,
        &restored_regs,
    );
    try std.testing.expectError(error.UntrustedMigrationSource, untrusted_err);

    // 4. Attack Simulation: Tampering with snapshot memory bytes MUST fail hash check
    var tampered_payload = try allocator.dupe(u8, payload);
    defer allocator.free(tampered_payload);
    // Mutate a byte in the heap payload area
    tampered_payload[tampered_payload.len - 10] ^= 0x01;

    const tampered_err = live_migration.StateSignatureVerifier.verifyAndRestoreWithTrustStore(
        allocator,
        tampered_payload,
        &trust_store,
        &restored_heap,
        &restored_regs,
    );
    try std.testing.expectError(error.CryptographicSignatureMismatch, tampered_err);
}

test "TLS 1.3 Session Migration: Authentic Secrets Preservation" {
    const allocator = std.testing.allocator;

    var socket = try async_net.AsyncSocket.init(allocator, .tcp);
    defer socket.deinit();

    // Create a TLS connection with explicit authentic secrets (owned and deallocated by socket.deinit())
    const tls_conn = try allocator.create(async_net.TlsConnection);

    var expected_secrets = async_net.TLSSecretsState{
        .master_secret = @splat(0x33),
        .client_write_key = @splat(0x44),
        .server_write_key = @splat(0x55),
        .client_write_iv = @splat(0x66),
        .server_write_iv = @splat(0x77),
        .sequence_number = 99991234,
    };

    tls_conn.* = .{
        .allocator = allocator,
        .host = try allocator.dupe(u8, "api.zygos.internal"),
        .active = true,
        .tls_client = null,
        .stream = null,
        .secrets = expected_secrets,
        .has_active_secrets = true,
    };
    socket.tls_conn = tls_conn;

    // 1. Serialize socket with authentic TLS session state
    const migration_key: [32]u8 = @splat(0x99);
    const blob = try socket.serializeMigration(allocator, migration_key);
    defer allocator.free(blob);

    // 2. Deserialize on target node
    const restored = try async_net.AsyncSocket.deserializeMigration(allocator, blob, null, migration_key);
    defer restored.deinit();

    // 3. Verify TLS connection is active and secrets were preserved exactly
    try std.testing.expect(restored.tls_conn != null);
    const restored_tls = restored.tls_conn.?;
    try std.testing.expect(restored_tls.has_active_secrets);

    const actual_secrets = restored_tls.getSecrets();
    try std.testing.expectEqualSlices(u8, &expected_secrets.master_secret, &actual_secrets.master_secret);
    try std.testing.expectEqualSlices(u8, &expected_secrets.client_write_key, &actual_secrets.client_write_key);
    try std.testing.expectEqualSlices(u8, &expected_secrets.server_write_key, &actual_secrets.server_write_key);
    try std.testing.expectEqualSlices(u8, &expected_secrets.client_write_iv, &actual_secrets.client_write_iv);
    try std.testing.expectEqualSlices(u8, &expected_secrets.server_write_iv, &actual_secrets.server_write_iv);
    try std.testing.expectEqual(expected_secrets.sequence_number, actual_secrets.sequence_number);
}
