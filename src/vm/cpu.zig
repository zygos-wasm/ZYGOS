const std = @import("std");
const builtin = @import("builtin");

/// Extended CPU feature detection (x86_64, x86, ARM, AArch64, RISC-V)
pub const CpuFeature = enum {
    ssse3,
    sse4_1,
    sse4_2,
    avx,
    avx2,
    avx512f,
    fma,
    bmi1,
    bmi2,
    popcnt,
    lzcnt,
    aes,
    sha,
    vaes,
    neon,
    sve,
    sve2,
    dotprod,
    // 2025-2026 Advanced CPU Extensions
    apx, // Intel Advanced Performance Extensions (32 GPRs)
    avx10, // Intel AVX10 Converged Vector ISA
    amx_tile, // Intel Advanced Matrix Extensions
    vcache3d, // AMD 3D V-Cache Topology
    sme, // ARMv9 Scalable Matrix Extension (FEAT_SME)
    sme2, // ARMv9 Scalable Matrix Extension 2 (FEAT_SME2)
};

fn isArm(arch: std.Target.Cpu.Arch) bool {
    return switch (arch) {
        .arm, .armeb, .thumb, .thumbeb => true,
        else => false,
    };
}

fn isAarch64(arch: std.Target.Cpu.Arch) bool {
    return switch (arch) {
        .aarch64, .aarch64_be => true,
        else => false,
    };
}

fn compileTimeHasFeature(feature: CpuFeature) bool {
    const arch = builtin.cpu.arch;
    if (arch == .x86_64 or arch == .x86) {
        return switch (feature) {
            .ssse3 => builtin.cpu.features.isEnabled(@backingInt(std.Target.x86.Feature.ssse3)),
            .sse4_1 => builtin.cpu.features.isEnabled(@backingInt(std.Target.x86.Feature.sse4_1)),
            .sse4_2 => builtin.cpu.features.isEnabled(@backingInt(std.Target.x86.Feature.sse4_2)),
            .avx => builtin.cpu.features.isEnabled(@backingInt(std.Target.x86.Feature.avx)),
            .avx2 => builtin.cpu.features.isEnabled(@backingInt(std.Target.x86.Feature.avx2)),
            .avx512f => builtin.cpu.features.isEnabled(@backingInt(std.Target.x86.Feature.avx512f)),
            .fma => builtin.cpu.features.isEnabled(@backingInt(std.Target.x86.Feature.fma)),
            .bmi1 => builtin.cpu.features.isEnabled(@backingInt(std.Target.x86.Feature.bmi)),
            .bmi2 => builtin.cpu.features.isEnabled(@backingInt(std.Target.x86.Feature.bmi2)),
            .popcnt => builtin.cpu.features.isEnabled(@backingInt(std.Target.x86.Feature.popcnt)),
            .lzcnt => builtin.cpu.features.isEnabled(@backingInt(std.Target.x86.Feature.lzcnt)),
            .aes => builtin.cpu.features.isEnabled(@backingInt(std.Target.x86.Feature.aes)),
            .sha => builtin.cpu.features.isEnabled(@backingInt(std.Target.x86.Feature.sha)),
            .vaes => builtin.cpu.features.isEnabled(@backingInt(std.Target.x86.Feature.vaes)),
            else => false,
        };
    } else if (isArm(arch)) {
        return switch (feature) {
            .neon => builtin.cpu.features.isEnabled(@backingInt(std.Target.arm.Feature.neon)),
            else => false,
        };
    } else if (isAarch64(arch)) {
        return switch (feature) {
            .neon => builtin.cpu.features.isEnabled(@backingInt(std.Target.aarch64.Feature.neon)),
            .sve => builtin.cpu.features.isEnabled(@backingInt(std.Target.aarch64.Feature.sve)),
            .sve2 => builtin.cpu.features.isEnabled(@backingInt(std.Target.aarch64.Feature.sve2)),
            .dotprod => builtin.cpu.features.isEnabled(@backingInt(std.Target.aarch64.Feature.dotprod)),
            else => false,
        };
    }
    return false;
}

/// Detects if a specific CPU feature is dynamically supported by the host CPU at runtime.
pub fn hasFeature(feature: CpuFeature) bool {
    // 1. Compile-time check as a baseline
    if (compileTimeHasFeature(feature)) return true;

    // 2. Runtime dynamic checks based on OS/Arch
    if (builtin.os.tag == .windows) {
        const win32 = struct {
            const BOOL = i32;
            extern "kernel32" fn IsProcessorFeaturePresent(ProcessorFeature: u32) callconv(.winapi) BOOL;

            const PF_SSE3_INSTRUCTIONS_AVAILABLE = 13;
            const PF_ARM_VFP_32_REGISTERS_AVAILABLE = 18;
            const PF_SSE4_1_INSTRUCTIONS_AVAILABLE = 37;
            const PF_SSE4_2_INSTRUCTIONS_AVAILABLE = 38;
            const PF_AVX_INSTRUCTIONS_AVAILABLE = 39;
            const PF_AVX2_INSTRUCTIONS_AVAILABLE = 40;
            const PF_AVX512F_INSTRUCTIONS_AVAILABLE = 41;
        };

        switch (feature) {
            .sse4_1 => if (win32.IsProcessorFeaturePresent(win32.PF_SSE3_INSTRUCTIONS_AVAILABLE) == 0 or
                win32.IsProcessorFeaturePresent(win32.PF_SSE4_1_INSTRUCTIONS_AVAILABLE) == 0) return false,
            .sse4_2 => if (win32.IsProcessorFeaturePresent(win32.PF_SSE4_2_INSTRUCTIONS_AVAILABLE) == 0) return false,
            .avx => return win32.IsProcessorFeaturePresent(win32.PF_AVX_INSTRUCTIONS_AVAILABLE) != 0,
            .avx2 => return win32.IsProcessorFeaturePresent(win32.PF_AVX2_INSTRUCTIONS_AVAILABLE) != 0,
            .avx512f => return win32.IsProcessorFeaturePresent(win32.PF_AVX512F_INSTRUCTIONS_AVAILABLE) != 0,
            .neon => {
                const arch = builtin.cpu.arch;
                if (isArm(arch) or isAarch64(arch)) {
                    return win32.IsProcessorFeaturePresent(win32.PF_ARM_VFP_32_REGISTERS_AVAILABLE) != 0;
                }
                return false;
            },
            else => {},
        }
    }

    if (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .x86) {
        const max_leaf = cpuid(0).eax;
        const leaf1 = if (max_leaf >= 1) cpuid(1) else CpuidResult{ .eax = 0, .ebx = 0, .ecx = 0, .edx = 0 };
        const has_osxsave = (leaf1.ecx & (1 << 27)) != 0;
        const xcr0: u64 = if (has_osxsave) xgetbv0() else 0;
        const avx_os_enabled = has_osxsave and ((xcr0 & 0x6) == 0x6);
        const avx512_os_enabled = avx_os_enabled and ((xcr0 & 0xE6) == 0xE6);
        const amx_os_enabled = has_osxsave and ((xcr0 & (0b11 << 17)) == (0b11 << 17));
        const leaf7 = if (max_leaf >= 7) cpuid(7) else CpuidResult{ .eax = 0, .ebx = 0, .ecx = 0, .edx = 0 };

        switch (feature) {
            .ssse3 => return (leaf1.ecx & (1 << 9)) != 0,
            .sse4_1 => return (leaf1.ecx & (1 << 19)) != 0,
            .sse4_2 => return (leaf1.ecx & (1 << 20)) != 0,
            .popcnt => return (leaf1.ecx & (1 << 23)) != 0,
            .aes => return (leaf1.ecx & (1 << 25)) != 0,
            .avx => return avx_os_enabled and (leaf1.ecx & (1 << 28)) != 0,
            .fma => return avx_os_enabled and (leaf1.ecx & (1 << 12)) != 0,
            .bmi1 => return (leaf7.ebx & (1 << 3)) != 0,
            .avx2 => return avx_os_enabled and (leaf7.ebx & (1 << 5)) != 0,
            .bmi2 => return (leaf7.ebx & (1 << 8)) != 0,
            .avx512f => return avx512_os_enabled and (leaf7.ebx & (1 << 16)) != 0,
            .sha => return (leaf7.ebx & (1 << 29)) != 0,
            .vaes => return avx_os_enabled and (leaf7.ecx & (1 << 9)) != 0,
            .amx_tile => return amx_os_enabled and (leaf7.edx & (1 << 24)) != 0,
            .avx10 => return avx512_os_enabled and leaf7.eax >= 1 and (cpuidSubleaf(7, 1).edx & (1 << 19)) != 0,
            .apx => return has_osxsave and ((xcr0 & (@as(u64, 1) << 19)) != 0) and leaf7.eax >= 1 and (cpuidSubleaf(7, 1).edx & (1 << 21)) != 0,
            .vcache3d => {
                // AMD 3D V-Cache detection: Leaf 0x8000001D subleaf 3 (L3 Cache Size > 32MB per CCD)
                const leaf0 = cpuid(0);
                const is_amd = (leaf0.ebx == 0x68747541 and leaf0.edx == 0x69746e65 and leaf0.ecx == 0x444d4163);
                if (!is_amd) return false;

                const max_ext = cpuid(0x80000000).eax;
                if (max_ext >= 0x8000001D) {
                    const l3_info = cpuidSubleaf(0x8000001D, 3);
                    if ((l3_info.eax & 0x1F) == 0) return false;
                    const ways: u64 = @as(u64, l3_info.ebx >> 22) + 1;
                    const line_size: u64 = @as(u64, l3_info.ebx & 0x3FF) + 1;
                    const sets: u64 = @as(u64, l3_info.ecx) + 1;
                    const cache_size_kb = (ways * line_size * sets) / 1024;
                    return cache_size_kb >= 64 * 1024;
                }
                return false;
            },
            .lzcnt => {
                const max_ext = cpuid(0x80000000).eax;
                if (max_ext >= 0x80000001) {
                    return (cpuid(0x80000001).ecx & (1 << 5)) != 0;
                }
                return false;
            },
            else => return false,
        }
    } else if (isAarch64(builtin.cpu.arch) or isArm(builtin.cpu.arch)) {
        switch (feature) {
            .neon => {
                if (isAarch64(builtin.cpu.arch)) return true;
                if (builtin.os.tag == .linux) {
                    const linux = struct {
                        extern "c" fn getauxval(type_: u64) callconv(.c) u64;
                        const AT_HWCAP = 16;
                        const HWCAP_NEON = 4096;
                    };
                    return (linux.getauxval(linux.AT_HWCAP) & linux.HWCAP_NEON) != 0;
                }
                return false;
            },
            .sve => {
                if (builtin.os.tag == .linux) {
                    const linux = struct {
                        extern "c" fn getauxval(type_: u64) callconv(.c) u64;
                        const AT_HWCAP = 16;
                        const HWCAP_SVE = 1 << 22;
                    };
                    return (linux.getauxval(linux.AT_HWCAP) & linux.HWCAP_SVE) != 0;
                }
                return false;
            },
            .sve2 => {
                if (builtin.os.tag == .linux) {
                    const linux = struct {
                        extern "c" fn getauxval(type_: u64) callconv(.c) u64;
                        const AT_HWCAP2 = 26;
                        const HWCAP2_SVE2 = 1 << 1;
                    };
                    return (linux.getauxval(linux.AT_HWCAP2) & linux.HWCAP2_SVE2) != 0;
                }
                return false;
            },
            .dotprod => {
                if (builtin.os.tag == .linux) {
                    const linux = struct {
                        extern "c" fn getauxval(type_: u64) callconv(.c) u64;
                        const AT_HWCAP = 16;
                        const HWCAP_ASIMDDP = 1 << 20;
                    };
                    return (linux.getauxval(linux.AT_HWCAP) & linux.HWCAP_ASIMDDP) != 0;
                }
                return false;
            },
            .sme => {
                if (builtin.os.tag == .linux) {
                    const linux = struct {
                        extern "c" fn getauxval(type_: u64) callconv(.c) u64;
                        const AT_HWCAP2 = 26;
                        const HWCAP2_SME = @as(u64, 1) << 23;
                    };
                    return (linux.getauxval(linux.AT_HWCAP2) & linux.HWCAP2_SME) != 0;
                }
                return false;
            },
            .sme2 => {
                if (builtin.os.tag == .linux) {
                    const linux = struct {
                        extern "c" fn getauxval(type_: u64) callconv(.c) u64;
                        const AT_HWCAP2 = 26;
                        const HWCAP2_SME2 = @as(u64, 1) << 37;
                    };
                    return (linux.getauxval(linux.AT_HWCAP2) & linux.HWCAP2_SME2) != 0;
                }
                return false;
            },
            else => return false,
        }
    }

    return false;
}

pub const CpuidResult = struct {
    eax: u32,
    ebx: u32,
    ecx: u32,
    edx: u32,
};

fn cpuid(code: u32) CpuidResult {
    return cpuidSubleaf(code, 0);
}

fn xgetbv0() u64 {
    var eax: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("xgetbv"
        : [eax] "={eax}" (eax),
          [edx] "={edx}" (edx),
        : [xcr] "{ecx}" (@as(u32, 0)),
    );
    return (@as(u64, edx) << 32) | eax;
}

fn cpuidSubleaf(code: u32, sub: u32) CpuidResult {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    if (builtin.cpu.arch == .x86_64) {
        asm volatile (
            \\push %%rbx
            \\cpuid
            \\mov %%ebx, %%esi
            \\pop %%rbx
            : [eax] "={eax}" (eax),
              [ebx] "={esi}" (ebx),
              [ecx] "={ecx}" (ecx),
              [edx] "={edx}" (edx),
            : [code] "{eax}" (code),
              [sub] "{ecx}" (sub),
        );
    } else {
        asm volatile ("cpuid"
            : [eax] "={eax}" (eax),
              [ebx] "={ebx}" (ebx),
              [ecx] "={ecx}" (ecx),
              [edx] "={edx}" (edx),
            : [code] "{eax}" (code),
              [sub] "{ecx}" (sub),
        );
    }
    return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
}

/// Returns the supported Intel AVX10 minor version from CPUID Leaf 0x24.0 (`ebx & 0xff`),
/// returning 0 when AVX10 is unavailable, 1 for AVX10.1, and 2+ for AVX10.2.
pub fn avx10Version() u8 {
    if (comptime builtin.cpu.arch != .x86_64) return 0;
    if (!hasFeature(.avx10)) return 0;
    if (cpuid(0).eax < 0x24) return 1;
    const leaf24 = cpuidSubleaf(0x24, 0);
    const ver: u8 = @intCast(leaf24.ebx & 0xFF);
    return if (ver == 0) 1 else ver;
}

/// Calculates a u64 fingerprint identifying the host CPU architecture and active features.
/// Used to validate compatibility when loading cached AOT binaries.
pub fn getFingerprint() u64 {
    var mask: u64 = 0;

    // Encode arch ID in upper 16 bits
    const arch_id: u64 = switch (builtin.cpu.arch) {
        .x86_64 => 1,
        .x86 => 2,
        .aarch64, .aarch64_be => 3,
        .arm, .armeb, .thumb, .thumbeb => 4,
        .riscv64 => 5,
        else => 0,
    };
    mask |= (arch_id << 48);

    // Encode individual CPU features into lower bits
    inline for (std.meta.tags(CpuFeature)) |feat| {
        if (hasFeature(feat)) {
            const shift: u6 = @intCast(@backingInt(feat));
            mask |= (@as(u64, 1) << shift);
        }
    }

    return mask;
}
