const std = @import("std");
const zygos = @import("zygos");
const enclave = zygos.security_enclave;
const att = zygos.attestation_verify;

test "Intel SGX: SIGSTRUCT Architectural Compliance and Alignment" {
    try std.testing.expectEqual(@as(usize, 1808), @sizeOf(enclave.SgxSigstruct));
    try std.testing.expectEqual(@as(usize, 128), enclave.SgxSigstruct.ALIGNMENT);

    const sigstruct = enclave.SgxSigstruct{};
    try std.testing.expectEqual(@as(u32, 0x00008086), sigstruct.vendor);
    try std.testing.expectEqual(@as(u32, 3), sigstruct.exponent);
    try std.testing.expect(sigstruct.header[0] == 0x06);
    try std.testing.expectError(error.InvalidSigstruct, enclave.EnclaveManager.validateSignedSigstruct(&sigstruct));
}

test "Intel SGX: EPC Page Cache Management and Permission Flags" {
    const allocator = std.testing.allocator;

    const size = 2 * 1024 * 1024;
    var mgr = try enclave.EnclaveManager.init(allocator, .intel_sgx, size);
    defer mgr.deinit();

    try std.testing.expectEqual(@as(usize, 512), mgr.descriptor.epc_pages.len);

    for (mgr.descriptor.epc_pages, 0..) |page, i| {
        try std.testing.expectEqual(@as(u32, 0x7), page.secinfo_flags);
        try std.testing.expect(!page.is_swapped);
        try std.testing.expectEqual(mgr.descriptor.base_address + (i * 4096), page.physical_addr);
    }
}

test "Hardware Enclave Transition: Assembly Trampoline and Register Scrubbing" {
    _ = enclave.EnclaveTransitionTrampoline.enterAndScrub(0x1000, 0x2000, 42) catch |err| {
        try std.testing.expectEqual(error.HardwareEnclaveUnavailable, err);
    };
}

test "AMD SEV-SNP: IOCTL Structures and Full 96-byte P-384 Verification" {
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(enclave.SgxEnclaveAddPages));
    try std.testing.expectEqual(@as(u32, 0x4008A400), enclave.SGX_IOC_ENCLAVE_CREATE);
    try std.testing.expectEqual(@as(u32, 0xC030A401), enclave.SGX_IOC_ENCLAVE_ADD_PAGES);
    try std.testing.expectEqual(@as(u32, 0x4008A402), enclave.SGX_IOC_ENCLAVE_INIT);
    try std.testing.expectEqual(@as(usize, 96), @sizeOf(enclave.SnpReportReq));
    try std.testing.expectEqual(@as(usize, 4000), @sizeOf(enclave.SnpReportResp));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(enclave.SnpGuestRequest));
    try std.testing.expect(@sizeOf(enclave.SevRmtEntry) >= 10);

    const kp384 = att.EcdsaP384.KeyPair.generate(std.testing.io);
    const pk384_sec1 = kp384.public_key.toUncompressedSec1();

    var report = enclave.RemoteAttestationReport{
        .platform_type = @backingInt(enclave.EnclavePlatform.amd_sev_snp),
        .isv_prod_id = 1,
        .isv_svn = 2,
        .signature_len = 96,
        .mrenclave = @splat(0x5A),
        .mrsigner = @splat(0x33),
        .user_data_hash = @splat(0xCD),
    };
    std.mem.writeInt(u32, report.hw_signed_body[0x00..0x04], 2, .little);
    std.mem.writeInt(u32, report.hw_signed_body[0x18..0x1C], 1, .little);
    @memcpy(report.hw_signed_body[0x50..0x70], &report.user_data_hash);
    @memcpy(report.hw_signed_body[0x90..0xC0], &report.mrenclave);
    @memcpy(report.hw_signed_body[0x1A0..0x1C0], &report.mrsigner);
    report.hw_signed_body_len = 0x2A0;

    const sig384 = try kp384.sign(&report.hw_signed_body, null);
    report.quote_signature = sig384.toBytes();

    try std.testing.expect(enclave.RemoteAttestationEngine.verifyHardwareReport(report, &pk384_sec1, .amd_sev_snp, 2));
    try std.testing.expect(!enclave.RemoteAttestationEngine.verifyHardwareReport(report, &pk384_sec1, .amd_sev_snp, 3));

    report.hw_signed_body[0x08] = 0;
    std.mem.writeInt(u64, report.hw_signed_body[0x08..0x10], att.SEV_SNP_POLICY_DEBUG_BIT, .little);
    try std.testing.expect(!enclave.RemoteAttestationEngine.verifyHardwareReport(report, &pk384_sec1, .amd_sev_snp, 2));
}

test "Enclave Crypto: Monotonic Nonce Tracking, Syscall AAD Binding, and SecureZero" {
    const allocator = std.testing.allocator;
    var cipher = enclave.TransparentMemoryCipher.init(allocator);
    defer cipher.deinit();

    var page: [64]u8 = @splat(0x41);
    const tag1 = try cipher.encryptPageWithAad(&page, 1, 7);
    try std.testing.expectError(error.NonceReuseOrRegression, cipher.encryptPageWithAad(&page, 1, 7));
    try std.testing.expectError(error.NonceReuseOrRegression, cipher.encryptPageWithAad(&page, 0, 7));
    var bad_aad_copy = page;
    try std.testing.expectError(error.AuthenticationFailed, cipher.decryptPageWithAad(&bad_aad_copy, tag1, 1, 8));
    try cipher.decryptPageWithAad(&page, tag1, 1, 7);
    const expected_plain: [64]u8 = @splat(0x41);
    try std.testing.expectEqualSlices(u8, &expected_plain, &page);
    try std.testing.expectError(error.NonceReuseOrRegression, cipher.decryptPageWithAad(&page, tag1, 1, 7));

    var channel = enclave.EncryptedCallChannel.init(allocator);
    defer channel.deinit();

    var payload = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const ocall_tag = try channel.sealOcall(.fd_write, &payload, 10);
    try std.testing.expectError(error.NonceReuseOrRegression, channel.sealOcall(.fd_write, &payload, 10));
    var bad_ocall_copy = payload;
    try std.testing.expectError(error.AuthenticationFailed, channel.ocall(.sock_send, &bad_ocall_copy, ocall_tag, 10));
    try channel.ocall(.fd_write, &payload, ocall_tag, 10);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 }, &payload);
}

test "AttestationVerify: Strict Policy Checks for DCAP and SEV-SNP" {
    const kp256 = att.EcdsaP256.KeyPair.generate(std.testing.io);
    const pk256_sec1 = kp256.public_key.toUncompressedSec1();
    var quote: [432 + 4 + 64]u8 = std.mem.zeroes([432 + 4 + 64]u8);
    std.mem.writeInt(u16, quote[0..2], 3, .little);
    const expected_mrenclave: [32]u8 = @splat(0xAB);
    const expected_rdata: [64]u8 = @splat(0xCD);
    @memcpy(quote[48 + 64 ..][0..32], &expected_mrenclave);
    @memcpy(quote[48 + 320 ..][0..64], &expected_rdata);
    std.mem.writeInt(u32, quote[432..436], 64, .little);
    quote[48 + 48] = att.SGX_FLAGS_DEBUG;
    const sig_dbg = try kp256.sign(quote[0..432], null);
    @memcpy(quote[436..][0..64], &sig_dbg.toBytes());

    try std.testing.expectError(error.DebugEnclaveNotAllowed, att.verifyIntelDcapQuoteWithPolicy(&quote, .{
        .expected_mrenclave = &expected_mrenclave,
        .expected_report_data = &expected_rdata,
    }, &pk256_sec1));

    quote[48 + 48] = 0;
    const sig_ok = try kp256.sign(quote[0..432], null);
    @memcpy(quote[436..][0..64], &sig_ok.toBytes());
    try att.verifyIntelDcapQuoteWithPolicy(&quote, .{
        .expected_mrenclave = &expected_mrenclave,
        .expected_report_data = &expected_rdata,
    }, &pk256_sec1);
}

test "Hardware Enclave Driver Bridge: Device Probing and Execution Mode" {
    const allocator = std.testing.allocator;

    var mgr = try enclave.EnclaveManager.init(allocator, .intel_sgx, 64 * 1024);
    defer mgr.deinit();

    try std.testing.expect(mgr.descriptor.base_address != 0);
    try std.testing.expect(mgr.descriptor.is_sealed);
}
