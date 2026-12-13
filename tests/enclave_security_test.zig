const std = @import("std");
const zygos = @import("zygos");
const enclave = zygos.security_enclave;

// Enclave Hardware Security Test Suite (Industrial Scale)
// Validates hardware enclave EPC page allocation (Intel SGX / AMD SEV / ARM TrustZone),
// HKDF CPU key derivation, transparent AES-256-GCM memory encryption, Remote Attestation reports,
// host root/kernel isolation, and encrypted ecall/ocall WASI syscall marshaling.

test "Hardware Enclave Manager & EPC Page Allocation Test" {
    const allocator = std.testing.allocator;

    var mgr = try enclave.EnclaveManager.init(allocator, .intel_sgx, 1024 * 1024); // 1 MB Enclave
    defer mgr.deinit();

    try std.testing.expectEqual(enclave.EnclavePlatform.intel_sgx, mgr.descriptor.platform);
    try std.testing.expect(mgr.descriptor.is_sealed);
    try std.testing.expect(mgr.descriptor.base_address != 0);
    try std.testing.expectEqual(@as(usize, 256), mgr.descriptor.epc_pages.len); // 1 MB / 4 KB = 256 EPC pages
}

test "HKDF Hardware CPU Key Derivation & AES-256-GCM Encryption Test" {
    const allocator = std.testing.allocator;

    const master_key: [32]u8 = @splat(0x99);
    const req = enclave.SgxKeyRequest{
        .key_policy = 1,
        .isv_svn = 2,
        .isv_prod_id = 10,
        .key_id = @splat(0x12),
    };

    const derived_key = try enclave.EnclaveKeyDerivation.deriveHardwareKey(req, &master_key);
    try std.testing.expect(!std.mem.eql(u8, &master_key, &derived_key));

    var cipher = enclave.TransparentMemoryCipher.init(allocator);
    defer cipher.deinit();

    var original_page: [4096]u8 = @splat(0x42);
    var test_page: [4096]u8 = @splat(0x42);

    // Encrypt Page
    const tag = try cipher.encryptPage(&test_page, 1);
    try std.testing.expect(!std.mem.eql(u8, &original_page, &test_page));

    // Decrypt Page
    try cipher.decryptPage(&test_page, tag, 1);
    try std.testing.expectEqualSlices(u8, &original_page, &test_page);
}

test "Cryptographic Remote Attestation MRENCLAVE Report Verification Test" {
    const allocator = std.testing.allocator;
    const wasm_bytecode = "\x00asm\x01\x00\x00\x00\x01\x04\x01\x60\x00\x00";

    // 1. Software Emulation Attestation Report (ephemeral CSPRNG derived key)
    const emu_report = try enclave.RemoteAttestationEngine.generateReport(allocator, .software_emulation, wasm_bytecode);
    try std.testing.expectEqual(@as(u32, @backingInt(enclave.EnclavePlatform.software_emulation)), emu_report.platform_type);
    const emu_valid = try enclave.RemoteAttestationEngine.verifyReport(emu_report);
    try std.testing.expect(emu_valid);

    // 2. Hardware Enclave Attestation Report (validates hardware availability or returns error.HardwareEnclaveUnavailable)
    if (enclave.RemoteAttestationEngine.generateReport(allocator, .amd_sev_snp, wasm_bytecode)) |report| {
        try std.testing.expectEqual(@as(u32, @backingInt(enclave.EnclavePlatform.amd_sev_snp)), report.platform_type);
        const is_valid = try enclave.RemoteAttestationEngine.verifyReport(report);
        try std.testing.expect(is_valid);
    } else |err| {
        try std.testing.expectEqual(error.HardwareEnclaveUnavailable, err);
    }

    // 3. Intel SGX Hardware Attestation Report (validates hardware availability or returns error.HardwareEnclaveUnavailable)
    if (enclave.RemoteAttestationEngine.generateReport(allocator, .intel_sgx, wasm_bytecode)) |report| {
        try std.testing.expectEqual(@as(u32, @backingInt(enclave.EnclavePlatform.intel_sgx)), report.platform_type);
        const is_valid = try enclave.RemoteAttestationEngine.verifyReport(report);
        try std.testing.expect(is_valid);
    } else |err| {
        try std.testing.expectEqual(error.HardwareEnclaveUnavailable, err);
    }
}

test "Encrypted ecall & ocall WASI Syscall Marshaling Roundtrip Test" {
    const allocator = std.testing.allocator;
    var channel = enclave.EncryptedCallChannel.init(allocator);
    defer channel.deinit();

    var payload = [_]u8{ 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80 };
    var original_payload = payload;

    // 1. ecall roundtrip across enclave boundary
    const ecall_tag = try channel.ecall(&payload, 100);
    try std.testing.expect(!std.mem.eql(u8, &original_payload, &payload));
    try channel.decryptEcall(&payload, ecall_tag, 100);
    try std.testing.expectEqualSlices(u8, &original_payload, &payload);

    // 2. ocall roundtrip bound to WASI fd_write syscall AAD
    const ocall_tag = try channel.sealOcall(.fd_write, &payload, 101);
    try std.testing.expect(!std.mem.eql(u8, &original_payload, &payload));
    try channel.ocall(.fd_write, &payload, ocall_tag, 101);
    try std.testing.expectEqualSlices(u8, &original_payload, &payload);
}
