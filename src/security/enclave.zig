const std = @import("std");
const abi = @import("enclave_abi.zig");
const crypto = @import("enclave_crypto.zig");
const driver_mod = @import("enclave_driver.zig");
const attestation = @import("enclave_attestation.zig");

pub const EnclavePlatform = abi.EnclavePlatform;
pub const EnclavePermission = abi.EnclavePermission;
pub const SgxEpcPage = abi.SgxEpcPage;
pub const SevRmtEntry = abi.SevRmtEntry;
pub const ArmRmeGranule = abi.ArmRmeGranule;
pub const SgxSigstruct = abi.SgxSigstruct;
pub const SgxEnclaveCreate = abi.SgxEnclaveCreate;
pub const SgxEnclaveAddPages = abi.SgxEnclaveAddPages;
pub const SgxEnclaveInit = abi.SgxEnclaveInit;
pub const SgxSecinfo = abi.SgxSecinfo;
pub const SgxSecs = abi.SgxSecs;
pub const SGX_IOC_ENCLAVE_CREATE = abi.SGX_IOC_ENCLAVE_CREATE;
pub const SGX_IOC_ENCLAVE_ADD_PAGES = abi.SGX_IOC_ENCLAVE_ADD_PAGES;
pub const SGX_IOC_ENCLAVE_INIT = abi.SGX_IOC_ENCLAVE_INIT;
pub const SnpReportReq = abi.SnpReportReq;
pub const SnpReportResp = abi.SnpReportResp;
pub const SnpGuestRequest = abi.SnpGuestRequest;
pub const SNP_GET_REPORT = abi.SNP_GET_REPORT;
pub const ENCLAVE_TYPE_SGX = abi.ENCLAVE_TYPE_SGX;
pub const ENCLAVE_TYPE_SGX2 = abi.ENCLAVE_TYPE_SGX2;
pub const ENCLAVE_TYPE_VBS = abi.ENCLAVE_TYPE_VBS;
pub const EnclaveDescriptor = abi.EnclaveDescriptor;
pub const RemoteAttestationReport = abi.RemoteAttestationReport;
pub const SgxKeyRequest = abi.SgxKeyRequest;

pub const EnclaveKeyDerivation = crypto.EnclaveKeyDerivation;
pub const TransparentMemoryCipher = crypto.TransparentMemoryCipher;
pub const EncryptedCallChannel = crypto.EncryptedCallChannel;

pub const HostIsolationGuard = driver_mod.HostIsolationGuard;
pub const EnclaveTransitionTrampoline = driver_mod.EnclaveTransitionTrampoline;
pub const HardwareDriverBridge = driver_mod.HardwareDriverBridge;

pub const RemoteAttestationEngine = attestation.RemoteAttestationEngine;
pub const IntelDcapQuotingClient = attestation.IntelDcapQuotingClient;

/// Enclave execution mode selected at initialization.
///
/// Bench & Hardware Validation Status:
/// The native hardware enclave driver path (`hardware_driver_native` for Intel SGX `/dev/sgx_enclave`
/// and AMD SEV-SNP `/dev/sev-guest` ioctls) has not been validated on physical SGX/SEV silicon on
/// the current testbench (x86_64 host with `avx2` + `fma`, without `sgx`/`sev` or `/dev/sgx*`/`/dev/sev*`).
/// When physical enclave hardware or kernel driver interfaces are absent, initialization safely falls
/// back to `.software_emulation_sandbox` backed by OS page-locking (`HostIsolationGuard`).
pub const ExecutionMode = enum {
    hardware_driver_native,
    software_emulation_sandbox,
};

pub const EnclaveManager = struct {
    descriptor: EnclaveDescriptor,
    cipher: TransparentMemoryCipher,
    channel: EncryptedCallChannel,
    allocator: std.mem.Allocator,
    execution_mode: ExecutionMode,
    driver_handle_opened: bool = false,
    driver: HardwareDriverBridge,
    sigstruct: SgxSigstruct,

    pub const detectHardwareCpuCapabilities = driver_mod.detectHardwareCpuCapabilities;

    fn isZeroSlice(bytes: []const u8) bool {
        var acc: u8 = 0;
        for (bytes) |b| acc |= b;
        return acc == 0;
    }

    fn isAllSameByte(bytes: []const u8, val: u8) bool {
        for (bytes) |b| {
            if (b != val) return false;
        }
        return true;
    }

    pub fn validateSignedSigstruct(sigstruct: *const SgxSigstruct) !void {
        if (sigstruct.vendor != 0x00008086 or sigstruct.exponent != 3) {
            return error.InvalidSigstruct;
        }
        if (isZeroSlice(&sigstruct.modulus) or isAllSameByte(&sigstruct.modulus, 0xFF)) {
            return error.InvalidSigstruct;
        }
        if (isZeroSlice(&sigstruct.signature)) {
            return error.UnsignedSigstruct;
        }
        if (isZeroSlice(&sigstruct.mrenclave)) {
            return error.InvalidSigstruct;
        }
    }

    pub fn init(allocator: std.mem.Allocator, platform: EnclavePlatform, size_bytes: usize) !EnclaveManager {
        return initWithSigstruct(allocator, platform, size_bytes, null);
    }

    pub fn initWithSigstruct(
        allocator: std.mem.Allocator,
        platform: EnclavePlatform,
        size_bytes: usize,
        signed_sigstruct: ?*const SgxSigstruct,
    ) !EnclaveManager {
        const mem = try allocator.alignedAlloc(u8, .fromByteUnits(4096), size_bytes);
        errdefer {
            std.crypto.secureZero(u8, mem);
            allocator.free(mem);
        }
        @memset(mem, 0);

        var driver = HardwareDriverBridge.openDriver(platform);
        errdefer driver.closeDriver();
        var mode: ExecutionMode = .software_emulation_sandbox;
        var driver_handle_opened = false;

        if (driver.kind != .emulated and detectHardwareCpuCapabilities(platform)) {
            mode = .hardware_driver_native;
            driver_handle_opened = true;
        } else {
            driver.closeDriver();
        }

        const epc_count = (size_bytes + 4095) / 4096;
        const epc_pages = try allocator.alloc(SgxEpcPage, epc_count);
        errdefer allocator.free(epc_pages);
        for (epc_pages, 0..) |*page, i| {
            page.* = .{
                .physical_addr = @intFromPtr(mem.ptr) + (i * 4096),
                .secinfo_flags = 0x7,
                .is_swapped = false,
            };
        }

        var sigstruct = SgxSigstruct{};
        if (mode == .hardware_driver_native and platform == .intel_sgx) {
            const provided = signed_sigstruct orelse return error.MissingSignedSigstruct;
            try validateSignedSigstruct(provided);
            sigstruct = provided.*;

            var mrsigner: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(&sigstruct.modulus, &mrsigner, .{});

            var secs = SgxSecs{
                .size = size_bytes,
                .base = @intFromPtr(mem.ptr),
                .ssa_frame_size = 1,
                .miscselect = sigstruct.miscselect,
                .attributes = sigstruct.attributes,
                .mrenclave = sigstruct.mrenclave,
                .mrsigner = mrsigner,
                .isvprodid = sigstruct.isvprodid,
                .isvsvn = sigstruct.isvsvn,
            };
            driver.sgxCreateEnclave(&secs) catch return error.HardwareEnclaveUnavailable;
            var secinfo = SgxSecinfo{ .flags = 0x7 };
            driver.sgxAddPages(@intFromPtr(mem.ptr), 0, size_bytes, &secinfo) catch return error.HardwareEnclaveUnavailable;
            driver.sgxInitEnclave(&sigstruct) catch return error.HardwareEnclaveUnavailable;
        } else {
            var sha256 = std.crypto.hash.sha2.Sha256.init(.{});
            sha256.update("ZYGOS_SW_ENCLAVE");
            sha256.update(mem);
            sha256.final(&sigstruct.mrenclave);
        }

        const desc = EnclaveDescriptor{
            .platform = platform,
            .enclave_id = 0x5741534D_00000001,
            .base_address = @intFromPtr(mem.ptr),
            .size_bytes = size_bytes,
            .permissions = .{},
            .is_sealed = true,
            .epc_pages = epc_pages,
        };

        try HostIsolationGuard.enforceHostIsolation(desc.base_address, desc.size_bytes);

        return .{
            .descriptor = desc,
            .cipher = TransparentMemoryCipher.init(allocator),
            .channel = EncryptedCallChannel.init(allocator),
            .allocator = allocator,
            .execution_mode = mode,
            .driver_handle_opened = driver_handle_opened,
            .driver = driver,
            .sigstruct = sigstruct,
        };
    }

    pub fn deinit(self: *EnclaveManager) void {
        self.cipher.deinit();
        self.channel.deinit();
        std.crypto.secureZero(u8, std.mem.asBytes(&self.sigstruct));
        self.driver.closeDriver();
        const ptr: [*]align(4096) u8 = @ptrFromInt(self.descriptor.base_address);
        const mem_slice = ptr[0..self.descriptor.size_bytes];
        std.crypto.secureZero(u8, mem_slice);
        self.allocator.free(self.descriptor.epc_pages);
        self.allocator.free(mem_slice);
    }
};
