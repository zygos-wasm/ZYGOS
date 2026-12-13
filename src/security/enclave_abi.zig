/// Hardware Enclave Platform Technology
pub const EnclavePlatform = enum {
    intel_sgx,
    amd_sev_snp,
    arm_trustzone_realm,
    software_emulation,
};

/// Enclave Memory Access Permissions
pub const EnclavePermission = struct {
    read: bool = true,
    write: bool = true,
    execute: bool = true,
};

/// Intel SGX Enclave Page Cache (EPC) Page Descriptor
pub const SgxEpcPage = extern struct {
    physical_addr: u64,
    secinfo_flags: u32,
    is_swapped: bool,
};

/// AMD SEV-SNP Reverse Map Table (RMT) Entry
pub const SevRmtEntry = extern struct {
    gfn: u64,
    vmpl: u8,
    validated: bool,
    assigned: bool,
};

/// ARM Realm Management Extension (RME) Granule Descriptor
pub const ArmRmeGranule = extern struct {
    pas: u8,
    state: u8,
};

/// Intel SGX SIGSTRUCT (1808 bytes)
/// Format specified by Intel SGX Architecture Reference Manual
pub const SgxSigstruct = extern struct {
    pub const SIZE: usize = 1808;
    pub const ALIGNMENT: usize = 128;

    header: [16]u8 = [_]u8{ 0x06, 0x00, 0x00, 0x00, 0xe1, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00 },
    vendor: u32 = 0x00008086,
    date: u32 = 0x20260901,
    header2: [16]u8 = [_]u8{ 0x01, 0x01, 0x00, 0x00, 0x60, 0x00, 0x00, 0x00, 0x60, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 },
    swdefined: u32 = 0,
    reserved1: [84]u8 = @splat(0),
    miscselect: u32 = 0,
    miscmask: u32 = 0xFFFFFFFF,
    reserved2: [20]u8 = @splat(0),
    attributes: [16]u8 = [_]u8{ 0x07, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 },
    attributemask: [16]u8 = [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF },
    mrenclave: [32]u8 = @splat(0),
    reserved3: [32]u8 = @splat(0),
    isvprodid: u16 = 1,
    isvsvn: u16 = 1,
    reserved4: [12]u8 = @splat(0),
    modulus: [384]u8 = @splat(0),
    exponent: u32 = 3,
    signature: [384]u8 = @splat(0),
    q1: [384]u8 = @splat(0),
    q2: [384]u8 = @splat(0),
};

/// Intel SGX Linux Driver ioctl definitions (/dev/sgx_enclave)
pub const SgxEnclaveCreate = extern struct {
    src: u64,
};

pub const SgxEnclaveAddPages = extern struct {
    src: u64,
    offset: u64,
    length: u64,
    secinfo: u64,
    flags: u64,
    count: u64 = 0,
};

pub const SgxEnclaveInit = extern struct {
    sigstruct: u64,
};

pub const SgxSecinfo = extern struct {
    flags: u64,
    reserved: [56]u8 = @splat(0),
};

pub const SgxSecs = extern struct {
    size: u64,
    base: u64,
    ssa_frame_size: u32,
    miscselect: u32,
    reserved1: [24]u8 = @splat(0),
    attributes: [16]u8,
    mrenclave: [32]u8,
    reserved2: [32]u8 = @splat(0),
    mrsigner: [32]u8,
    reserved3: [96]u8 = @splat(0),
    isvprodid: u16,
    isvsvn: u16,
    reserved4: [3836]u8 = @splat(0),
};

pub const SGX_IOC_ENCLAVE_CREATE = 0x4008A400;
pub const SGX_IOC_ENCLAVE_ADD_PAGES = 0xC030A401;
pub const SGX_IOC_ENCLAVE_INIT = 0x4008A402;

/// AMD SEV-SNP ioctls & data structures (/dev/sev-guest)
pub const SnpReportReq = extern struct {
    user_data: [64]u8,
    vmpl: u32,
    rsvd: [28]u8 = @splat(0),
};

pub const SnpReportResp = extern struct {
    status: u32,
    report_size: u32,
    rsvd: [24]u8 = @splat(0),
    data: [3968]u8,
};

pub const SnpGuestRequest = extern struct {
    msg_version: u8,
    req_data: u64,
    resp_data: u64,
    fw_err: u64,
};

pub const SNP_GET_REPORT = 0xc0205300;

/// Windows Enclave API constants and structures (Kernel32)
pub const ENCLAVE_TYPE_SGX: u32 = 0x00000001;
pub const ENCLAVE_TYPE_SGX2: u32 = 0x00000002;
pub const ENCLAVE_TYPE_VBS: u32 = 0x00000010;

/// Hardware Enclave Descriptor & Memory Range
pub const EnclaveDescriptor = struct {
    platform: EnclavePlatform,
    enclave_id: u64,
    base_address: usize,
    size_bytes: usize,
    permissions: EnclavePermission,
    is_sealed: bool = false,
    epc_pages: []SgxEpcPage = &[_]SgxEpcPage{},
    rmt_entries: []SevRmtEntry = &[_]SevRmtEntry{},
    rme_granules: []ArmRmeGranule = &[_]ArmRmeGranule{},
};

/// Cryptographic Remote Attestation Quote Report
pub const RemoteAttestationReport = extern struct {
    version: u32 = 1,
    platform_type: u32,
    isv_prod_id: u16,
    isv_svn: u16,
    signature_len: u32 = 64,
    mrenclave: [48]u8,
    mrsigner: [32]u8,
    user_data_hash: [32]u8,
    quote_signature: [96]u8 = @splat(0),
    hw_signed_body_len: u32 = 0,
    hw_signed_body: [0x2A0]u8 = @splat(0),
};

/// Hardware Key Request Structure for EGETKEY / SEV Secret Injection
pub const SgxKeyRequest = extern struct {
    key_policy: u16,
    isv_svn: u16,
    isv_prod_id: u16,
    key_id: [32]u8,
};
