const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const Value = types.Value;

test "Deterministic Guest Thread Scheduler" {
    const allocator = std.testing.allocator;
    var scheduler = vm.scheduler_mod.DeterministicGuestThreadScheduler.init(allocator, 100);
    defer scheduler.deinit();

    try std.testing.expectEqual(@as(u64, 0), scheduler.current_time);
}

test "Guest Deadlock Detector - Dynamic Wait-For Graph" {
    const allocator = std.testing.allocator;
    var wfg = vm.deadlock.WaitForGraph.init(allocator);
    defer wfg.deinit();

    // Thread 1 acquires lock A (address 100)
    try wfg.recordAcquire(1, 100);
    // Thread 2 acquires lock B (address 200)
    try wfg.recordAcquire(2, 200);
    // Thread 3 acquires lock C (address 300)
    try wfg.recordAcquire(3, 300);

    // Thread 1 waits for B (address 200) -> 1 -> 2
    try wfg.recordWait(1, 200);
    // Thread 2 waits for C (address 300) -> 2 -> 3
    try wfg.recordWait(2, 300);

    // No deadlock yet
    try std.testing.expectEqual(false, try wfg.checkGlobalDeadlock());

    // Thread 3 waits for A (address 100) -> 3 -> 1 -> 2 -> 3 (DEADLOCK CYCLE!)
    const err_res = wfg.recordWait(3, 100);
    try std.testing.expectError(error.GuestDeadlockDetected, err_res);
}

test "Wasm Async Lift & Lower Canonical ABI" {
    const allocator = std.testing.allocator;
    var async_mgr = zygos.component.AsyncCanonicalAbiManager.init(allocator);
    defer async_mgr.deinit();

    const fut_id = try async_mgr.futureNew();
    try std.testing.expectEqual(@as(?Value, null), try async_mgr.futurePoll(fut_id));

    try async_mgr.futureFulfill(fut_id, Value{ .i32 = 42 });
    const val = try async_mgr.futurePoll(fut_id);
    try std.testing.expect(val != null);
    try std.testing.expectEqual(@as(i32, 42), val.?.i32);

    // Stream test
    const strm_id = try async_mgr.streamNew();
    try async_mgr.streamPush(strm_id, Value{ .i32 = 100 });
    try async_mgr.streamPush(strm_id, Value{ .i32 = 200 });

    const s1 = (try async_mgr.streamRead(strm_id)).?.i32;
    const s2 = (try async_mgr.streamRead(strm_id)).?.i32;
    try std.testing.expectEqual(@as(i32, 100), s1);
    try std.testing.expectEqual(@as(i32, 200), s2);
}

test "WASI Cryptography Proposal" {
    const allocator = std.testing.allocator;
    var crypto_ctx = zygos.wasi.WasiCryptoCtx.init(allocator);
    defer crypto_ctx.deinit();

    // Test Hashing (SHA-256)
    const msg = "zygos-crypto-test";
    const sha256_hash = try crypto_ctx.hash(.sha256, msg);
    defer allocator.free(sha256_hash);
    try std.testing.expectEqual(@as(usize, 32), sha256_hash.len);

    // Test Ed25519 Key Generation, Signing, and Verification
    const kp_id = try crypto_ctx.generateEd25519KeyPair();
    const sig = try crypto_ctx.signEd25519(kp_id, msg);
    const pub_key = crypto_ctx.keypairs.get(kp_id).?.public_key;

    const is_valid = try crypto_ctx.verifyEd25519(pub_key, msg, sig);
    try std.testing.expect(is_valid);

    // Test AES-256-GCM Symmetric Encryption
    const key_id = try crypto_ctx.generateSymmetricKey(.aes256_gcm);
    const nonce = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };

    var ciphertext: [17]u8 = undefined;
    var tag: [16]u8 = undefined;
    try crypto_ctx.encryptAes256Gcm(key_id, nonce, msg, &ciphertext, &tag);

    var decrypted: [17]u8 = undefined;
    try crypto_ctx.decryptAes256Gcm(key_id, nonce, &ciphertext, tag, &decrypted);
    try std.testing.expectEqualSlices(u8, msg, &decrypted);
}
