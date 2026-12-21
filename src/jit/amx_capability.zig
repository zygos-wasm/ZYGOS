//! Layered host capability detection for Intel AMX.
//!
//! Executing an AMX instruction requires every layer below to hold at
//! once; a CPUID feature bit alone is not sufficient. A hypervisor can
//! advertise AMX in CPUID while the guest never gets usable tile state,
//! and the BF16 tile instructions used by the GEMM path are a separate
//! feature bit from AMX-TILE. The hardware path in `IntelAmxEngine` is
//! gated on `Capability.usable`, a pure function of the detected layers,
//! so tests can inject a simulated CPU layer and still exercise the
//! real OS layers of the machine they run on.

const std = @import("std");
const builtin = @import("builtin");

/// CPUID leaf 7 feature bits for the AMX family.
pub const CpuFeatures = struct {
    /// CPUID.7.0:EDX bit 24 (AMX-TILE).
    tile: bool = false,
    /// CPUID.7.0:EDX bit 22 (AMX-BF16).
    bf16: bool = false,
    /// CPUID.7.0:EDX bit 25 (AMX-INT8). Reported for completeness; the
    /// BF16 GEMM path does not execute INT8 tile instructions.
    int8: bool = false,
};

/// One detection result: CPU features, OS-enabled tile state and OS
/// permission, kept separate so each layer can be inspected and the
/// decision stays a pure function of the three.
pub const Capability = struct {
    cpu: CpuFeatures = .{},
    /// XCR0 bits 17 (XTILECFG) and 18 (XTILEDATA) both set: the OS has
    /// enabled tile state for this thread.
    tile_state_enabled: bool = false,
    /// The OS granted this process permission to use tile data state
    /// (Linux `arch_prctl(ARCH_REQ_XCOMP_PERM)`).
    os_permission: bool = false,

    /// True only when every layer the AMX instructions need is present:
    /// the CPU features the emitted instructions use (TILE and BF16),
    /// OS-enabled tile state, and OS permission.
    pub fn usable(self: Capability) bool {
        return self.cpu.tile and self.cpu.bf16 and self.tile_state_enabled and self.os_permission;
    }
};

const XFEATURE_XTILECFG: u64 = 17;
const XFEATURE_XTILEDATA: u64 = 18;
const ARCH_REQ_XCOMP_PERM: usize = 0x1023;

/// Reads the AMX CPUID bits. Returns all-false when the architecture is
/// not x86_64 or the CPU does not implement leaf 7.
pub fn detectCpuFeatures() CpuFeatures {
    if (comptime builtin.cpu.arch != .x86_64) return .{};
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [eax] "={eax}" (eax),
          [ebx] "={ebx}" (ebx),
          [ecx] "={ecx}" (ecx),
          [edx] "={edx}" (edx),
        : [leaf] "{eax}" (@as(u32, 0)),
          [subleaf] "{ecx}" (@as(u32, 0)),
    );
    // Leaf 7 output is only defined when the maximum basic leaf reaches it.
    if (eax < 7) return .{};
    asm volatile ("cpuid"
        : [eax] "={eax}" (eax),
          [ebx] "={ebx}" (ebx),
          [ecx] "={ecx}" (ecx),
          [edx] "={edx}" (edx),
        : [leaf] "{eax}" (@as(u32, 7)),
          [subleaf] "{ecx}" (@as(u32, 0)),
    );
    return .{
        .tile = (edx & (1 << 24)) != 0,
        .bf16 = (edx & (1 << 22)) != 0,
        .int8 = (edx & (1 << 25)) != 0,
    };
}

fn readXcr0() u64 {
    var eax: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("xgetbv"
        : [eax] "={eax}" (eax),
          [edx] "={edx}" (edx),
        : [xcr] "{ecx}" (@as(u32, 0)),
    );
    return (@as(u64, edx) << 32) | @as(u64, eax);
}

/// True when the OS has enabled both tile xfeatures in XCR0. Without
/// XTILECFG, LDTILECFG faults even on a CPU that advertises AMX.
pub fn tileStateEnabled() bool {
    if (comptime builtin.cpu.arch != .x86_64) return false;
    const xcr0 = readXcr0();
    return (xcr0 & (@as(u64, 1) << XFEATURE_XTILECFG)) != 0 and
        (xcr0 & (@as(u64, 1) << XFEATURE_XTILEDATA)) != 0;
}

/// Requests OS permission for the tile data xfeature. Only Linux has a
/// permission route in this codebase; elsewhere this is false, which
/// keeps the hardware path off.
pub fn requestOsPermission() bool {
    if (comptime builtin.os.tag == .linux and builtin.cpu.arch == .x86_64) {
        const res = std.os.linux.syscall2(.arch_prctl, ARCH_REQ_XCOMP_PERM, XFEATURE_XTILEDATA);
        return res == 0;
    }
    return false;
}

/// Full real detection of every layer.
pub fn detect() Capability {
    return detectWithCpu(detectCpuFeatures());
}

/// Detection with a caller-supplied CPU layer and the real OS layers.
/// Tests use this to simulate a CPU that advertises AMX on a machine
/// whose OS layers are genuinely absent: the decision must still be
/// "not usable", and no AMX instruction may execute.
pub fn detectWithCpu(cpu: CpuFeatures) Capability {
    return .{
        .cpu = cpu,
        .tile_state_enabled = tileStateEnabled(),
        .os_permission = requestOsPermission(),
    };
}
