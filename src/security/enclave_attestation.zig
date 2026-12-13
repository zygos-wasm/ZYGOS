const std = @import("std");
const builtin = @import("builtin");
const abi = @import("enclave_abi.zig");
const driver = @import("enclave_driver.zig");

pub const EnclavePlatform = abi.EnclavePlatform;
pub const RemoteAttestationReport = abi.RemoteAttestationReport;
pub const SnpReportReq = abi.SnpReportReq;
pub const SnpReportResp = abi.SnpReportResp;
pub const HardwareDriverBridge = driver.HardwareDriverBridge;

/// Cryptographic Remote Attestation Generator & Verifier
pub const RemoteAttestationEngine = struct {
    var sw_key_init_state = std.atomic.Value(u8).init(0);
    var sw_signing_key: std.crypto.sign.Ed25519.KeyPair = undefined;

    fn getSoftwareEmulationKeyPair() !std.crypto.sign.Ed25519.KeyPair {
        if (sw_key_init_state.load(.acquire) == 2) return sw_signing_key;
        while (true) {
            const state = sw_key_init_state.load(.acquire);
            if (state == 2) return sw_signing_key;
            if (state == 0 and sw_key_init_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
                var seed: [32]u8 = undefined;
                defer std.crypto.secureZero(u8, &seed);
                std.Options.debug_io.random(&seed);
                sw_signing_key = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
                sw_key_init_state.store(2, .release);
                return sw_signing_key;
            }
            std.atomic.spinLoopHint();
        }
    }

    fn computeAttestationTranscript(
        platform_type: u32,
        isv_prod_id: u16,
        isv_svn: u16,
        mrenclave: *const [48]u8,
        user_data_hash: *const [32]u8,
    ) [32]u8 {
        var digest: [32]u8 = undefined;
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        var hdr: [8]u8 = undefined;
        std.mem.writeInt(u32, hdr[0..4], platform_type, .little);
        std.mem.writeInt(u16, hdr[4..6], isv_prod_id, .little);
        std.mem.writeInt(u16, hdr[6..8], isv_svn, .little);
        hasher.update(&hdr);
        hasher.update(mrenclave);
        hasher.update(user_data_hash);
        hasher.final(&digest);
        return digest;
    }

    pub fn generateReport(
        allocator: std.mem.Allocator,
        platform: EnclavePlatform,
        wasm_bytecode: []const u8,
    ) !RemoteAttestationReport {
        _ = allocator;

        var hw_driver: ?HardwareDriverBridge = null;
        defer if (hw_driver) |*d| d.closeDriver();

        if (platform != .software_emulation) {
            if (!driver.detectHardwareCpuCapabilities(platform)) {
                return error.HardwareEnclaveUnavailable;
            }
            const d = HardwareDriverBridge.openDriver(platform);
            if (d.fd < 0) {
                return error.HardwareEnclaveUnavailable;
            }
            hw_driver = d;
        }

        // 1. Calculate MRENCLAVE (SHA-384 of initial state)
        var mrenclave_buf: [48]u8 = undefined;
        var sha384 = std.crypto.hash.sha2.Sha384.init(.{});
        sha384.update("ZYGOS_ENCLAVE_INITIAL_STATE");
        sha384.update(wasm_bytecode);
        sha384.final(&mrenclave_buf);

        // 2. Calculate User Data Hash (SHA-256 of bytecode)
        var user_hash_buf: [32]u8 = undefined;
        var sha256 = std.crypto.hash.sha2.Sha256.init(.{});
        sha256.update(wasm_bytecode);
        sha256.final(&user_hash_buf);

        const ptype: u32 = @backingInt(platform);
        const prod_id: u16 = if (platform != .software_emulation) 1 else 0;
        const svn: u16 = if (platform != .software_emulation) 2 else 0;

        if (platform == .software_emulation) {
            const kp = try getSoftwareEmulationKeyPair();
            const transcript = computeAttestationTranscript(ptype, prod_id, svn, &mrenclave_buf, &user_hash_buf);
            const sig = try kp.sign(&transcript, null);
            var full_sig: [96]u8 = @splat(0);
            const sig_bytes = sig.toBytes();
            @memcpy(full_sig[0..64], &sig_bytes);
            return RemoteAttestationReport{
                .platform_type = ptype,
                .isv_prod_id = prod_id,
                .isv_svn = svn,
                .signature_len = 64,
                .mrenclave = mrenclave_buf,
                .mrsigner = kp.public_key.toBytes(),
                .user_data_hash = user_hash_buf,
                .quote_signature = full_sig,
            };
        } else if (platform == .amd_sev_snp) {
            var req = SnpReportReq{
                .user_data = @splat(0),
                .vmpl = 0,
            };
            @memcpy(req.user_data[0..32], &user_hash_buf);
            var resp: SnpReportResp = std.mem.zeroes(SnpReportResp);
            try hw_driver.?.snpGetReport(&req, &resp);
            if (resp.status != 0 or resp.report_size < 0x318 or resp.report_size > resp.data.len) {
                return error.SnpReportFailed;
            }
            var hw_sig: [96]u8 = @splat(0);
            for (0..48) |i| {
                hw_sig[i] = resp.data[0x2A0 + 47 - i];
                hw_sig[48 + i] = resp.data[0x2E8 + 47 - i];
            }
            var measurement: [48]u8 = undefined;
            @memcpy(&measurement, resp.data[0x90..][0..48]);
            var chip_id: [32]u8 = undefined;
            @memcpy(&chip_id, resp.data[0x1A0..][0..32]);
            var signed_body: [0x2A0]u8 = undefined;
            @memcpy(&signed_body, resp.data[0..0x2A0]);
            return RemoteAttestationReport{
                .platform_type = ptype,
                .isv_prod_id = prod_id,
                .isv_svn = svn,
                .signature_len = 96,
                .mrenclave = measurement,
                .mrsigner = chip_id,
                .user_data_hash = user_hash_buf,
                .quote_signature = hw_sig,
                .hw_signed_body_len = 0x2A0,
                .hw_signed_body = signed_body,
            };
        } else {
            return error.HardwareEnclaveUnavailable;
        }
    }

    pub fn verifyReport(report: RemoteAttestationReport) !bool {
        if (report.platform_type != @backingInt(EnclavePlatform.software_emulation)) {
            return false;
        }
        if (report.signature_len != 64) return false;
        if (sw_key_init_state.load(.acquire) != 2) return false;
        const expected_pk = sw_signing_key.public_key.toBytes();
        if (!std.crypto.timing_safe.eql([32]u8, report.mrsigner, expected_pk)) return false;

        const transcript = computeAttestationTranscript(
            report.platform_type,
            report.isv_prod_id,
            report.isv_svn,
            &report.mrenclave,
            &report.user_data_hash,
        );
        const pk = std.crypto.sign.Ed25519.PublicKey.fromBytes(report.mrsigner) catch return false;
        const sig = std.crypto.sign.Ed25519.Signature.fromBytes(report.quote_signature[0..64].*);
        sig.verify(&transcript, pk) catch return false;
        return true;
    }

    pub fn verifyHardwareReport(
        report: RemoteAttestationReport,
        trusted_root_pk: []const u8,
        expected_platform: EnclavePlatform,
        min_svn: u16,
    ) bool {
        if (report.platform_type != @backingInt(expected_platform)) return false;
        if (report.isv_svn < min_svn) return false;

        switch (expected_platform) {
            .amd_sev_snp => {
                if (report.signature_len != 96) return false;
                if (report.hw_signed_body_len != 0x2A0) return false;
                const body = &report.hw_signed_body;
                const sig_algo = std.mem.readInt(u32, body[0x18..0x1C], .little);
                if (sig_algo != 1) return false;
                const policy = std.mem.readInt(u64, body[0x08..0x10], .little);
                if ((policy & (@as(u64, 1) << 19)) != 0) return false;
                if (!std.crypto.timing_safe.eql([48]u8, body[0x90..0xC0].*, report.mrenclave)) return false;
                if (!std.crypto.timing_safe.eql([32]u8, body[0x50..0x70].*, report.user_data_hash)) return false;
                if (!std.crypto.timing_safe.eql([32]u8, body[0x1A0..0x1C0].*, report.mrsigner)) return false;
                const pk = std.crypto.sign.ecdsa.EcdsaP384Sha384.PublicKey.fromSec1(trusted_root_pk) catch return false;
                const sig = std.crypto.sign.ecdsa.EcdsaP384Sha384.Signature.fromBytes(report.quote_signature);
                sig.verify(body, pk) catch return false;
                return true;
            },
            .intel_sgx => {
                if (report.signature_len != 64) return false;
                const pk = std.crypto.sign.ecdsa.EcdsaP256Sha256.PublicKey.fromSec1(trusted_root_pk) catch return false;
                const sig = std.crypto.sign.ecdsa.EcdsaP256Sha256.Signature.fromBytes(report.quote_signature[0..64].*);
                if (report.hw_signed_body_len > 0 and report.hw_signed_body_len <= report.hw_signed_body.len) {
                    sig.verify(report.hw_signed_body[0..report.hw_signed_body_len], pk) catch return false;
                } else {
                    const transcript = computeAttestationTranscript(
                        report.platform_type,
                        report.isv_prod_id,
                        report.isv_svn,
                        &report.mrenclave,
                        &report.user_data_hash,
                    );
                    sig.verify(&transcript, pk) catch return false;
                }
                return true;
            },
            .software_emulation => {
                if (report.signature_len != 64 or trusted_root_pk.len != 32) return false;
                const expected_pk: [32]u8 = trusted_root_pk[0..32].*;
                if (!std.crypto.timing_safe.eql([32]u8, report.mrsigner, expected_pk)) return false;
                const transcript = computeAttestationTranscript(
                    report.platform_type,
                    report.isv_prod_id,
                    report.isv_svn,
                    &report.mrenclave,
                    &report.user_data_hash,
                );
                const pk = std.crypto.sign.Ed25519.PublicKey.fromBytes(expected_pk) catch return false;
                const sig = std.crypto.sign.Ed25519.Signature.fromBytes(report.quote_signature[0..64].*);
                sig.verify(&transcript, pk) catch return false;
                return true;
            },
            .arm_trustzone_realm => return false,
        }
    }
};

/// Intel SGX DCAP Quoting Service Client
pub const IntelDcapQuotingClient = struct {
    pub fn generateIntelDcapQuote(mrenclave: []const u8, quote_out: []u8) !usize {
        if (mrenclave.len < 48 or quote_out.len == 0) return error.InvalidArgument;
        const lib_name = if (comptime builtin.os.tag == .linux)
            "libsgx_dcap_ql.so.1"
        else if (comptime builtin.os.tag == .windows)
            "sgx_dcap_ql.dll"
        else
            return error.IntelDcapQuotingServiceUnavailable;

        var lib = std.DynLib.open(lib_name) catch {
            return error.IntelDcapQuotingServiceUnavailable;
        };
        defer lib.close();

        const get_quote_size_fn = lib.lookup(*const fn (*u32) callconv(.c) c_int, "sgx_qe_get_quote_size") orelse {
            return error.IntelDcapQuotingServiceUnavailable;
        };
        const get_quote_fn = lib.lookup(*const fn (*const anyopaque, u32, [*]u8) callconv(.c) c_int, "sgx_qe_get_quote") orelse {
            return error.IntelDcapQuotingServiceUnavailable;
        };

        var quote_size: u32 = 0;
        if (get_quote_size_fn(&quote_size) != 0 or quote_size == 0) {
            return error.IntelDcapQuoteFailed;
        }
        if (quote_size > quote_out.len) return error.BufferTooSmall;

        var sgx_report: [432]u8 = std.mem.zeroes([432]u8);
        @memcpy(sgx_report[64..][0..32], mrenclave[0..32]);

        if (get_quote_fn(&sgx_report, quote_size, quote_out.ptr) != 0) {
            return error.IntelDcapQuoteFailed;
        }
        return quote_size;
    }
};
