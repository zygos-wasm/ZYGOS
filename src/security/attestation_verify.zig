const std = @import("std");
const ct = @import("constant_time.zig");
const x509 = @import("x509.zig");

pub const EcdsaP256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;
pub const EcdsaP384 = std.crypto.sign.ecdsa.EcdsaP384Sha384;

pub const TEE_TYPE_SGX: u32 = 0x0000_0000;
pub const TEE_TYPE_TDX: u32 = 0x0000_0081;
pub const SGX_FLAGS_DEBUG: u8 = 0x02;
pub const SEV_SNP_POLICY_DEBUG_BIT: u64 = @as(u64, 1) << 19;
pub const SEV_SNP_SIG_ALGO_ECDSA_P384_SHA384: u32 = 1;

pub const DcapQuotePolicy = struct {
    expected_mrenclave: *const [32]u8,
    expected_report_data: ?*const [64]u8 = null,
    expected_tee_type: ?u32 = null,
    min_isv_prod_id: u16 = 0,
    min_isv_svn: u16 = 0,
    require_non_debug: bool = true,
    pck_chain: ?[]const x509.X509Certificate = null,
    pck_trusted_root: ?*const x509.X509Certificate = null,
    now_unix_sec: i64 = 0,
};

pub const SevSnpPolicy = struct {
    expected_measurement: *const [48]u8,
    expected_report_data: ?*const [64]u8 = null,
    min_version: u32 = 2,
    min_guest_svn: u32 = 0,
    max_vmpl: u32 = 0,
    require_non_debug: bool = true,
    vcek_chain: ?[]const x509.X509Certificate = null,
    ark_root: ?*const x509.X509Certificate = null,
    now_unix_sec: i64 = 0,
};

fn verifyX509CaChain(
    chain: []const x509.X509Certificate,
    root: *const x509.X509Certificate,
    now_unix_sec: i64,
) !void {
    if (chain.len == 0) return error.EmptyCertificateChain;
    if (!root.is_ca) return error.UntrustedCertificateAuthority;
    if (root.has_key_usage and !root.key_cert_sign) return error.UntrustedCertificateAuthority;
    if (now_unix_sec < root.not_before) return error.CertificateNotYetValid;
    if (now_unix_sec > root.not_after) return error.CertificateExpired;

    for (chain, 0..) |*cert, i| {
        if (now_unix_sec < cert.not_before) return error.CertificateNotYetValid;
        if (now_unix_sec > cert.not_after) return error.CertificateExpired;
        if (i > 0) {
            if (!cert.is_ca) return error.IntermediateNotCertificateAuthority;
            if (cert.has_key_usage and !cert.key_cert_sign) return error.IntermediateNotCertificateAuthority;
        }
        const issuer = if (i + 1 < chain.len) &chain[i + 1] else root;
        if (cert.issuer_raw.len > 0 or issuer.subject_raw.len > 0) {
            if (cert.issuer_raw.len == 0 or !std.mem.eql(u8, cert.issuer_raw, issuer.subject_raw)) {
                return error.UntrustedCertificateAuthority;
            }
        } else {
            if (cert.issuer_common_name.len == 0 or !std.mem.eql(u8, cert.issuer_common_name, issuer.subject_common_name)) {
                return error.UntrustedCertificateAuthority;
            }
        }
        try x509.X509ChainValidator.verifySignature(issuer, cert);
    }
}

/// Verifies an Intel SGX DCAP Quote (header 48B + report body 384B + 4B sig_len + ECDSA-P256 signature)
/// against expected MRENCLAVE, expected report_data, and the Attestation Key public key.
pub fn verifyIntelDcapQuote(
    quote: []const u8,
    expected_mrenclave: *const [32]u8,
    expected_report_data: ?*const [64]u8,
    ak_public_key_sec1: []const u8,
) !void {
    return verifyIntelDcapQuoteInternal(quote, .{
        .expected_mrenclave = expected_mrenclave,
        .expected_report_data = expected_report_data,
    }, ak_public_key_sec1, false);
}

pub fn verifyIntelDcapQuoteWithPolicy(
    quote: []const u8,
    policy: DcapQuotePolicy,
    ak_public_key_sec1: []const u8,
) !void {
    return verifyIntelDcapQuoteInternal(quote, policy, ak_public_key_sec1, true);
}

fn verifyIntelDcapQuoteInternal(
    quote: []const u8,
    policy: DcapQuotePolicy,
    ak_public_key_sec1: []const u8,
    strict_sig_len: bool,
) !void {
    if (quote.len < 432 + 4 + 64) return error.InvalidQuoteLength;

    const version = std.mem.readInt(u16, quote[0..2], .little);
    if (version != 3 and version != 4) return error.UnsupportedQuoteVersion;

    const tee_type = std.mem.readInt(u32, quote[4..8], .little);
    if (policy.expected_tee_type) |exp_tee| {
        if (tee_type != exp_tee) return error.UnsupportedTeeType;
    } else if (tee_type != TEE_TYPE_SGX and tee_type != TEE_TYPE_TDX) {
        return error.UnsupportedTeeType;
    }

    const body = quote[48..432];
    if (policy.require_non_debug and (body[48] & SGX_FLAGS_DEBUG) != 0) {
        return error.DebugEnclaveNotAllowed;
    }

    const isv_prod_id = std.mem.readInt(u16, body[256..258], .little);
    const isv_svn = std.mem.readInt(u16, body[258..260], .little);
    if (isv_prod_id < policy.min_isv_prod_id or isv_svn < policy.min_isv_svn) {
        return error.InsufficientIsvSvnOrProdId;
    }

    const mrenclave = body[64..96];
    if (!ct.ctMemEql(mrenclave, policy.expected_mrenclave)) {
        return error.MeasurementMismatch;
    }

    if (policy.expected_report_data) |exp_data| {
        const report_data = body[320..384];
        if (!ct.ctMemEql(report_data, exp_data)) {
            return error.ReportDataMismatch;
        }
    }

    const sig_len = std.mem.readInt(u32, quote[432..436], .little);
    const sig_offset: usize = 436;
    if (strict_sig_len or sig_len != 0) {
        if (sig_len < 64 or sig_len > quote.len - sig_offset) {
            return error.InvalidQuoteLength;
        }
    }

    const sig = EcdsaP256.Signature.fromBytes(quote[sig_offset..][0..64].*);
    const pk = EcdsaP256.PublicKey.fromSec1(ak_public_key_sec1) catch return error.InvalidAttestationKey;
    sig.verify(quote[0..432], pk) catch return error.InvalidQuoteSignature;

    if (policy.pck_chain) |chain| {
        const root = policy.pck_trusted_root orelse return error.MissingTrustedRoot;
        try verifyX509CaChain(chain, root, policy.now_unix_sec);
        // Validate QE Report (384B) + QE Report Signature (64B) embedded at auth_data[64..512] when present
        if (sig_len >= 64 + 64 + 384 + 64) {
            const qe_report_off = sig_offset + 64 + 64;
            const qe_report = quote[qe_report_off..][0..384];
            const qe_sig_bytes = quote[qe_report_off + 384 ..][0..64].*;
            const pck_pk = EcdsaP256.PublicKey.fromSec1(chain[0].public_key_bytes) catch return error.InvalidAttestationKey;
            const qe_sig = EcdsaP256.Signature.fromBytes(qe_sig_bytes);
            qe_sig.verify(qe_report, pck_pk) catch return error.InvalidQuoteSignature;

            var ak_hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(quote[sig_offset + 64 ..][0..64], &ak_hash, .{});
            if (!ct.ctMemEql(qe_report[320..352], &ak_hash)) {
                return error.InvalidAttestationKey;
            }
        }
    }
}

/// Verifies an AMD SEV-SNP Attestation Report (1184B hardware structure)
/// against expected 48-byte launch measurement, optional 64-byte report_data, and VCEK/ASK P-384 SEC1 public key.
pub fn verifySevSnpReport(
    report: []const u8,
    expected_measurement: *const [48]u8,
    expected_report_data: ?*const [64]u8,
    vcek_public_key_sec1: []const u8,
) !void {
    return verifySevSnpReportInternal(report, .{
        .expected_measurement = expected_measurement,
        .expected_report_data = expected_report_data,
        .min_version = 0,
        .max_vmpl = 3,
    }, vcek_public_key_sec1, false);
}

pub fn verifySevSnpReportWithPolicy(
    report: []const u8,
    policy: SevSnpPolicy,
    vcek_public_key_sec1: []const u8,
) !void {
    return verifySevSnpReportInternal(report, policy, vcek_public_key_sec1, true);
}

fn verifySevSnpReportInternal(
    report: []const u8,
    policy: SevSnpPolicy,
    vcek_public_key_sec1: []const u8,
    strict_header: bool,
) !void {
    if (report.len < 0x4A0) return error.InvalidReportLength;

    const version = std.mem.readInt(u32, report[0x00..0x04], .little);
    const guest_svn = std.mem.readInt(u32, report[0x04..0x08], .little);
    const guest_policy = std.mem.readInt(u64, report[0x08..0x10], .little);
    const sig_algo = std.mem.readInt(u32, report[0x18..0x1C], .little);
    const vmpl = std.mem.readInt(u32, report[0x30..0x34], .little);

    if (strict_header) {
        if (version < policy.min_version) return error.UnsupportedReportVersion;
        if (sig_algo != SEV_SNP_SIG_ALGO_ECDSA_P384_SHA384) return error.UnsupportedSignatureAlgorithm;
    } else {
        if (sig_algo != 0 and sig_algo != SEV_SNP_SIG_ALGO_ECDSA_P384_SHA384) return error.UnsupportedSignatureAlgorithm;
    }

    if (vmpl > policy.max_vmpl or vmpl > 3) return error.InvalidVmpl;
    if (guest_svn < policy.min_guest_svn) return error.InsufficientGuestSvn;
    if (policy.require_non_debug and (guest_policy & SEV_SNP_POLICY_DEBUG_BIT) != 0) {
        return error.DebugEnclaveNotAllowed;
    }

    if (policy.vcek_chain) |chain| {
        const ark = policy.ark_root orelse return error.MissingTrustedRoot;
        try verifyX509CaChain(chain, ark, policy.now_unix_sec);
        if (!ct.ctMemEql(chain[0].public_key_bytes, vcek_public_key_sec1)) {
            return error.InvalidAttestationKey;
        }
    }

    const report_data = report[0x50..0x90];
    const measurement = report[0x90..0xC0];

    if (!ct.ctMemEql(measurement, policy.expected_measurement)) {
        return error.MeasurementMismatch;
    }

    if (policy.expected_report_data) |exp_data| {
        if (!ct.ctMemEql(report_data, exp_data)) {
            return error.ReportDataMismatch;
        }
    }

    var sig_be: [96]u8 = undefined;
    for (0..48) |i| {
        sig_be[i] = report[0x2A0 + 47 - i];
        sig_be[48 + i] = report[0x2E8 + 47 - i];
    }

    const sig = EcdsaP384.Signature.fromBytes(sig_be);
    const pk = EcdsaP384.PublicKey.fromSec1(vcek_public_key_sec1) catch return error.InvalidAttestationKey;
    sig.verify(report[0..0x2A0], pk) catch return error.InvalidReportSignature;
}
