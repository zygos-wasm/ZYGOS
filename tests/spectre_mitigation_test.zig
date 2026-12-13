const std = @import("std");
const zygos = @import("zygos");
const spectre = zygos.jit_spectre;

test "Spectre Mitigation: Emission of Speculation Barriers (lfence)" {
    const allocator = std.testing.allocator;

    var hardener = spectre.SpectreHardener.init(allocator, .speculation_fence);
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);

    try hardener.emitSpeculationFence(&code);

    // On x86_64, lfence is 0x0F, 0xAE, 0xE8
    if (comptime @import("builtin").cpu.arch == .x86_64) {
        try std.testing.expectEqualSlices(u8, &[_]u8{ 0x0F, 0xAE, 0xE8 }, code.items);
    }
}

test "Spectre Mitigation: Bounds Check with Immediate Speculation Barrier" {
    const allocator = std.testing.allocator;

    var hardener = spectre.SpectreHardener.init(allocator, .speculation_fence);
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);

    try hardener.emitBoundsCheckWithLfence(&code, 1024);

    if (comptime @import("builtin").cpu.arch == .x86_64) {
        // Must contain bounds check comparison and lfence barrier
        try std.testing.expect(std.mem.indexOf(u8, code.items, &[_]u8{ 0x0F, 0xAE, 0xE8 }) != null);
    }
}

test "Spectre Mitigation: Authentic x86_64 Retpoline Indirect Thunk" {
    const allocator = std.testing.allocator;

    var hardener = spectre.SpectreHardener.init(allocator, .retpoline_indirect_thunk);
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);

    try hardener.emitRetpolineThunk(&code);

    if (comptime @import("builtin").cpu.arch == .x86_64) {
        // Must contain speculation trap (pause; lfence; jmp)
        const trap_seq = &[_]u8{ 0xF3, 0x90, 0x0F, 0xAE, 0xE8, 0xEB, 0xF9 };
        try std.testing.expect(std.mem.indexOf(u8, code.items, trap_seq) != null);
        // Must contain return instruction
        try std.testing.expect(std.mem.indexOfScalar(u8, code.items, 0xC3) != null);
    }
}

test "Spectre Mitigation: Opcode Auditor Detects Unmitigated Indirect Branches" {
    const allocator = std.testing.allocator;

    var hardener = spectre.SpectreHardener.init(allocator, .speculation_fence);

    // Unmitigated indirect branch: call *%rax (FF D0) without barrier
    const unmitigated_call = &[_]u8{ 0x90, 0xFF, 0xD0, 0x90 };
    const is_safe_unmitigated = try hardener.fuzzOpcodeSequence(unmitigated_call);
    try std.testing.expect(!is_safe_unmitigated);

    // Mitigated indirect branch: lfence followed by call *%rax
    const mitigated_call = &[_]u8{ 0x0F, 0xAE, 0xE8, 0xFF, 0xD0 };
    const is_safe_mitigated = try hardener.fuzzOpcodeSequence(mitigated_call);
    try std.testing.expect(is_safe_mitigated);

    // Retpoline indirect branch
    var retpoline_code = std.ArrayList(u8).empty;
    defer retpoline_code.deinit(allocator);
    try hardener.emitRetpolineThunk(&retpoline_code);
    const is_safe_retpoline = try hardener.fuzzOpcodeSequence(retpoline_code.items);
    try std.testing.expect(is_safe_retpoline);
}

test "Spectre-BHB Clearing & Constant-Time Primitives" {
    const allocator = std.testing.allocator;
    const ct = zygos.constant_time;

    var hardener = spectre.SpectreHardener.init(allocator, .full_bhi_hardened);
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    try hardener.emitIndirectCallMitigated(&code);
    try std.testing.expect(code.items.len > 0);
    if (comptime @import("builtin").cpu.arch == .x86_64) {
        try std.testing.expect(std.mem.indexOf(u8, code.items, &[_]u8{ 0xB9, 0x1D, 0x00, 0x00, 0x00 }) != null);
        try std.testing.expect(std.mem.indexOf(u8, code.items, &[_]u8{ 0x0F, 0xAE, 0xE8 }) != null);
    } else if (comptime @import("builtin").cpu.arch == .aarch64) {
        try std.testing.expect(std.mem.indexOf(u8, code.items, &[_]u8{ 0xDF, 0x22, 0x03, 0xD5 }) != null);
    }
    _ = spectre.SpectreHardener.enableSpeculativeStoreBypassDisable();

    try std.testing.expectEqual(@as(u64, 0xAA), ct.ctSelectU64(1, 0xAA, 0xBB));
    try std.testing.expectEqual(@as(u64, 0xBB), ct.ctSelectU64(0, 0xAA, 0xBB));
    try std.testing.expect(ct.ctMemEql("zygos-enclave", "zygos-enclave"));
    try std.testing.expect(!ct.ctMemEql("zygos-enclave", "zygos-enclavf"));

    const table = [_]u8{ 10, 20, 30, 40, 50 };
    try std.testing.expectEqual(@as(u8, 40), ct.ctTableLookup(&table, 3));

    const dm = ct.ctDivModU64(123456789, 97);
    try std.testing.expectEqual(@as(u64, 123456789 / 97), dm.q);
    try std.testing.expectEqual(@as(u64, 123456789 % 97), dm.r);
}

test "SGX DCAP & AMD SEV-SNP Cryptographic Attestation Verification" {
    const att = zygos.attestation_verify;

    // 1. Intel SGX DCAP Quote v3 ECDSA-P256 verification + tamper rejection
    const kp256 = att.EcdsaP256.KeyPair.generate(std.testing.io);
    const pk256_sec1 = kp256.public_key.toUncompressedSec1();
    var quote: [432 + 4 + 64]u8 = std.mem.zeroes([432 + 4 + 64]u8);
    std.mem.writeInt(u16, quote[0..2], 3, .little);
    const expected_mrenclave: [32]u8 = @splat(0xAB);
    const expected_rdata: [64]u8 = @splat(0xCD);
    @memcpy(quote[48 + 64 ..][0..32], &expected_mrenclave);
    @memcpy(quote[48 + 320 ..][0..64], &expected_rdata);
    const sig256 = try kp256.sign(quote[0..432], null);
    @memcpy(quote[436..][0..64], &sig256.toBytes());

    try att.verifyIntelDcapQuote(&quote, &expected_mrenclave, &expected_rdata, &pk256_sec1);
    quote[100] ^= 0x01;
    try std.testing.expectError(error.InvalidQuoteSignature, att.verifyIntelDcapQuote(&quote, &expected_mrenclave, &expected_rdata, &pk256_sec1));

    // 2. AMD SEV-SNP Report ECDSA-P384 verification + tamper rejection
    const kp384 = att.EcdsaP384.KeyPair.generate(std.testing.io);
    const pk384_sec1 = kp384.public_key.toUncompressedSec1();
    var report: [0x4A0]u8 = std.mem.zeroes([0x4A0]u8);
    const expected_meas: [48]u8 = @splat(0x5A);
    @memcpy(report[0x90..0xC0], &expected_meas);
    @memcpy(report[0x50..0x90], &expected_rdata);
    const sig384 = try kp384.sign(report[0..0x2A0], null);
    const sig384_bytes = sig384.toBytes();
    for (0..48) |i| {
        report[0x2A0 + 47 - i] = sig384_bytes[i];
        report[0x2E8 + 47 - i] = sig384_bytes[48 + i];
    }

    try att.verifySevSnpReport(&report, &expected_meas, &expected_rdata, &pk384_sec1);
    report[0x10] ^= 0x80;
    try std.testing.expectError(error.InvalidReportSignature, att.verifySevSnpReport(&report, &expected_meas, &expected_rdata, &pk384_sec1));
}
