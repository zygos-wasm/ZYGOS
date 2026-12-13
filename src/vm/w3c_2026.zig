const std = @import("std");
const builtin = @import("builtin");
const cpu = @import("cpu.zig");

/// WebAssembly 3.0 Memory64 Proposal Implementation.
/// Breaks the 4GB linear memory ceiling, allowing 64-bit index addressing (u64 / usize).
pub const Memory64Engine = struct {
    base_ptr: [*]u8,
    size_bytes: u64,
    is_mem64: bool,

    pub fn init(base_ptr: [*]u8, size_bytes: u64, is_mem64: bool) Memory64Engine {
        return .{
            .base_ptr = base_ptr,
            .size_bytes = size_bytes,
            .is_mem64 = is_mem64,
        };
    }

    pub inline fn readByte64(self: *const Memory64Engine, addr64: u64) !u8 {
        if (addr64 >= self.size_bytes) return error.MemoryOutOfBounds;
        return self.base_ptr[addr64];
    }

    pub inline fn writeByte64(self: *Memory64Engine, addr64: u64, val: u8) !void {
        if (addr64 >= self.size_bytes) return error.MemoryOutOfBounds;
        self.base_ptr[addr64] = val;
    }

    /// 64-bit Memory Slice Read with wrapping integer overflow protection.
    pub fn readSlice64(self: *const Memory64Engine, addr64: u64, dest: []u8) !void {
        if (dest.len == 0) return;
        const end_addr, const overflow = @addWithOverflow(addr64, dest.len);
        if (overflow != 0 or end_addr > self.size_bytes) return error.MemoryOutOfBounds;
        @memcpy(dest, self.base_ptr[addr64 .. addr64 + dest.len]);
    }

    /// 64-bit Memory Slice Write with wrapping integer overflow protection.
    pub fn writeSlice64(self: *Memory64Engine, addr64: u64, src: []const u8) !void {
        if (src.len == 0) return;
        const end_addr, const overflow = @addWithOverflow(addr64, src.len);
        if (overflow != 0 or end_addr > self.size_bytes) return error.MemoryOutOfBounds;
        @memcpy(self.base_ptr[addr64 .. addr64 + src.len], src);
    }
};

/// Wasm Threads v2 Proposal Engine (Shared-Everything-Threads & Atomic Operations).
pub const ThreadsV2Engine = struct {
    /// Atomic Add i64 at specified 64-bit memory address
    pub fn atomicRmwAddI64(ptr: *u64, value: u64) u64 {
        const atomic_ptr = @as(*std.atomic.Value(u64), @ptrCast(ptr));
        return atomic_ptr.fetchAdd(value, .seq_cst);
    }

    /// Atomic Load i64
    pub fn atomicLoadI64(ptr: *const u64) u64 {
        const atomic_ptr = @as(*const std.atomic.Value(u64), @ptrCast(ptr));
        return atomic_ptr.load(.seq_cst);
    }

    /// Atomic Store i64
    pub fn atomicStoreI64(ptr: *u64, value: u64) void {
        const atomic_ptr = @as(*std.atomic.Value(u64), @ptrCast(ptr));
        atomic_ptr.store(value, .seq_cst);
    }

    /// Atomic Compare-And-Swap i64
    pub fn atomicCompareAndSwapI64(ptr: *u64, expected: u64, new_val: u64) bool {
        const atomic_ptr = @as(*std.atomic.Value(u64), @ptrCast(ptr));
        return (atomic_ptr.cmpxchgStrong(expected, new_val, .seq_cst, .seq_cst) == null);
    }
};

pub const CpuExtension2026 = enum {
    intel_apx,
    intel_avx10_2,
    amd_zen5_avx512,
    arm_sme_sve2,
    riscv_rvv1_0,
};

/// Target feature detector and lowering engine for next-gen CPUs with runtime CPUID checks.
pub const Hardware2026Codegen = struct {
    pub fn isExtensionSupported(ext: CpuExtension2026) bool {
        if (comptime builtin.cpu.arch == .x86_64) {
            return switch (ext) {
                .intel_apx => cpu.hasFeature(.apx),
                .intel_avx10_2 => cpu.hasFeature(.avx10),
                .amd_zen5_avx512 => cpu.hasFeature(.avx512f),
                else => false,
            };
        } else if (comptime builtin.cpu.arch == .aarch64) {
            return switch (ext) {
                .arm_sme_sve2 => cpu.hasFeature(.sve2),
                else => false,
            };
        } else if (comptime builtin.cpu.arch == .riscv64) {
            return switch (ext) {
                .riscv_rvv1_0 => detectRiscvRvv(),
                else => false,
            };
        }
        return false;
    }

    fn detectRiscvRvv() bool {
        const ParamT = @typeInfo(@TypeOf(cpu.hasFeature)).@"fn".params[0].type.?;
        if (comptime @hasField(ParamT, "rvv")) {
            return cpu.hasFeature(.rvv);
        }
        if (comptime builtin.os.tag == .linux and builtin.link_libc) {
            const c = struct {
                extern "c" fn getauxval(type: c_ulong) c_ulong;
            };
            const AT_HWCAP: c_ulong = 16;
            const COMPAT_HWCAP_ISA_V: c_ulong = @as(c_ulong, 1) << ('V' - 'A');
            return (c.getauxval(AT_HWCAP) & COMPAT_HWCAP_ISA_V) != 0;
        }
        if (comptime builtin.cpu.arch == .riscv64) {
            return std.Target.riscv.featureSetHas(builtin.cpu.features, .v);
        }
        return false;
    }
};
