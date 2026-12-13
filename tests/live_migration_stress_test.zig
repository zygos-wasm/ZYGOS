const std = @import("std");
const zygos = @import("zygos");

test "Live Migration - Instance State Snapshot & Ed25519 Verification" {
    const allocator = std.testing.allocator;

    var sec_mgr = zygos.SecurityManager.init(allocator);
    defer sec_mgr.deinit();

    // 1. Serialize instance state snapshot
    const mock_snapshot = [_]u8{
        0x5A, 0x59, 0x47, 0x4F, 0x53, // ZYGOS magic header
        0x01, 0x00, 0x00, 0x00, // Version 1.0
        0x2A, 0x00, 0x00, 0x00, // State ID 42
    };

    var snapshot_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&mock_snapshot, &snapshot_hash, .{});

    try sec_mgr.authorizeHash(snapshot_hash);

    // 2. Verify snapshot integrity before restoration on target host
    try std.testing.expect(sec_mgr.verifyModuleHash(&mock_snapshot));

    const corrupted_snapshot = [_]u8{ 0x5A, 0x59, 0x47, 0x4F, 0x53, 0x01, 0x00, 0x00, 0x00, 0x99 };
    try std.testing.expect(!sec_mgr.verifyModuleHash(&corrupted_snapshot));
}

test "Live Migration - Asymmetric Ed25519 Cryptographic State Signing & Tamper Rejection" {
    const lm = zygos.live_migration;

    const kp = lm.Ed25519MigrationSigner.generateKeyPair();
    const state_payload = "ZYGOS_MIGRATION_VM_STATE_V1_SNAPSHOT_PAYLOAD_2026";

    // Sign state
    const signed = try lm.Ed25519MigrationSigner.signPayload(state_payload, kp);

    // Verify valid signature
    try lm.Ed25519MigrationSigner.verifySignature(state_payload, signed.signature, signed.pub_key);

    // Tampered payload must fail
    const tampered_payload = "ZYGOS_MIGRATION_VM_STATE_V1_SNAPSHOT_PAYLOAD_TAMPERED";
    try std.testing.expectError(error.Ed25519SignatureMismatch, lm.Ed25519MigrationSigner.verifySignature(tampered_payload, signed.signature, signed.pub_key));

    // Tampered signature must fail
    var tampered_sig = signed.signature;
    tampered_sig[0] ^= 0xFF;
    try std.testing.expectError(error.Ed25519SignatureMismatch, lm.Ed25519MigrationSigner.verifySignature(state_payload, tampered_sig, signed.pub_key));

    // Tampered public key must fail
    var tampered_pk = signed.pub_key;
    tampered_pk[0] ^= 0xFF;
    if (lm.Ed25519MigrationSigner.verifySignature(state_payload, signed.signature, tampered_pk)) |_| {
        return error.TestExpectedError;
    } else |_| {}
}

test "Live Migration - NodeTrustStore Pre-Deserialization Authentication" {
    const allocator = std.testing.allocator;
    const lm = zygos.live_migration;

    var trust_store = lm.NodeTrustStore.init(allocator);
    defer trust_store.deinit();

    const authorized_kp = lm.Ed25519MigrationSigner.generateKeyPair();
    const rogue_kp = lm.Ed25519MigrationSigner.generateKeyPair();

    try trust_store.addTrustedNode(authorized_kp.public_key.toBytes());

    try std.testing.expect(trust_store.isTrustedNode(authorized_kp.public_key.toBytes()));
    try std.testing.expect(!trust_store.isTrustedNode(rogue_kp.public_key.toBytes()));

    // Serialize a valid process state
    var serializer = lm.PhysicalStateSerializer.init(allocator);
    defer serializer.deinit();

    const heap_data = [_]u8{ 1, 2, 3, 4 };
    const stack_data = [_]u8{ 5, 6 };
    const globals_data = [_]u8{ 7, 8 };
    const cpu_regs: lm.CpuRegisterState = .{
        .rip = 0x1000,
        .rsp = 0x2000,
        .rbp = 0x2010,
        .rflags = 0x202,
    };

    const payload = try serializer.serializeProcessExtended(
        &heap_data,
        &stack_data,
        &globals_data,
        cpu_regs,
        &[_]lm.SocketStateDescriptor{},
        &[_]lm.WasiFileDescriptorSnapshot{},
        &authorized_kp.secret_key.bytes,
    );

    var restored_heap: [4]u8 = undefined;
    var restored_regs: lm.CpuRegisterState = undefined;

    // Authorized node: restore succeeds
    try lm.StateSignatureVerifier.verifyAndRestoreWithTrustStore(
        allocator,
        payload,
        &trust_store,
        &restored_heap,
        &restored_regs,
    );
    try std.testing.expectEqualSlices(u8, &heap_data, &restored_heap);
    try std.testing.expectEqual(cpu_regs.rip, restored_regs.rip);

    // Empty trust store: sender not trusted
    var empty_trust_store = lm.NodeTrustStore.init(allocator);
    defer empty_trust_store.deinit();

    const restore_err = lm.StateSignatureVerifier.verifyAndRestoreWithTrustStore(
        allocator,
        payload,
        &empty_trust_store,
        &restored_heap,
        &restored_regs,
    );
    try std.testing.expectError(error.UntrustedMigrationSource, restore_err);
}

test "Security Analyzer - Call Graph Cycle Detection via DFS O(V + E)" {
    const allocator = std.testing.allocator;
    const analyzer = zygos.security;

    // Direct recursion cycle: 0 -> 1 -> 0
    const cyclic_adj = [_][]const u32{
        &[_]u32{1},
        &[_]u32{0},
    };

    const has_cycle = try analyzer.CycleDetector.hasRecursionCycle(allocator, 2, &cyclic_adj);
    try std.testing.expect(has_cycle);

    // Acyclic DAG: 0 -> 1 -> 2
    const acyclic_adj = [_][]const u32{
        &[_]u32{1},
        &[_]u32{2},
        &[_]u32{},
    };

    const no_cycle = try analyzer.CycleDetector.hasRecursionCycle(allocator, 3, &acyclic_adj);
    try std.testing.expect(!no_cycle);
}
