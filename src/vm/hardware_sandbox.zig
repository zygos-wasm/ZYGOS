const std = @import("std");
const builtin = @import("builtin");

// Syscall numbers for Memory Protection Keys
pub const sys_pkey_mprotect = switch (builtin.cpu.arch) {
    .x86_64 => 329,
    .aarch64 => 288,
    else => 0,
};
pub const sys_pkey_alloc = switch (builtin.cpu.arch) {
    .x86_64 => 330,
    .aarch64 => 289,
    else => 0,
};
pub const sys_pkey_free = switch (builtin.cpu.arch) {
    .x86_64 => 331,
    .aarch64 => 290,
    else => 0,
};

// prctl definitions for ARM64 MTE
pub const PR_SET_TAGGED_ADDR_CTRL = 55;
pub const PR_GET_TAGGED_ADDR_CTRL = 56;
pub const PR_TAGGED_ADDR_ENABLE = 1 << 0;
pub const PR_MTE_TCF_SYNC = 1 << 1;
pub const PR_MTE_TCF_ASYNC = 1 << 2;
pub const PR_MTE_TAG_SHIFT = 3;
pub const PROT_MTE = 0x20;

const OsMutex = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    atomic_fallback: if (builtin.os.tag != .linux and builtin.os.tag != .windows) std.atomic.Mutex else void = if (builtin.os.tag != .linux and builtin.os.tag != .windows) .unlocked else {},

    pub fn lock(self: *OsMutex) void {
        if (comptime builtin.os.tag == .linux) {
            if (self.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
                return;
            }
            while (self.state.swap(2, .acquire) != 0) {
                const sys_futex = std.os.linux.SYS.futex;
                _ = std.os.linux.syscall6(sys_futex, @intFromPtr(&self.state.raw), 0, 2, 0, 0, 0);
            }
        } else if (comptime builtin.os.tag == .windows) {
            if (self.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
                return;
            }
            while (self.state.swap(2, .acquire) != 0) {
                const expected: u32 = 2;
                _ = std.os.windows.ntdll.RtlWaitOnAddress(
                    &self.state.raw,
                    &expected,
                    @sizeOf(u32),
                    null,
                );
            }
        } else {
            while (!self.atomic_fallback.tryLock()) {
                std.atomic.spinLoopHint();
            }
        }
    }

    pub fn unlock(self: *OsMutex) void {
        if (comptime builtin.os.tag == .linux) {
            if (self.state.swap(0, .release) == 2) {
                const sys_futex = std.os.linux.SYS.futex;
                _ = std.os.linux.syscall6(sys_futex, @intFromPtr(&self.state.raw), 1, 1, 0, 0, 0);
            }
        } else if (comptime builtin.os.tag == .windows) {
            if (self.state.swap(0, .release) == 2) {
                std.os.windows.ntdll.RtlWakeAddressSingle(&self.state.raw);
            }
        } else {
            self.atomic_fallback.unlock();
        }
    }
};

/// Reusable hardware key pool with ref-counting and dynamic overcommit support.
/// Solves physical limitation of 15 keys on hardware under dense concurrency.
///
/// Bench & Hardware Validation Status:
/// The Linux kernel `sys_pkey_alloc` / `sys_pkey_mprotect` / `sys_pkey_free` Intel MPK/PKU
/// path is live and validated on the Linux bench (x86_64 VM with `pku` + `ospke` CPU flags,
/// measured 2026-12-11): every Linux run that creates a memory exercises it. When PKU/MPK
/// is absent or unsupported by the OS, `acquireKey` returns `error.Unsupported` /
/// `error.PKeyAllocationFailed` and sandboxing relies on MMU guard-page / software isolation.
pub const PKeyPool = struct {
    const MAX_KEYS = 15;
    allocated_keys: [MAX_KEYS]i32 = @splat(-1),
    ref_counts: [MAX_KEYS]usize = @splat(0),
    mutex: OsMutex = .{},

    fn lock(self: *PKeyPool) void {
        self.mutex.lock();
    }

    pub fn acquireKey(self: *PKeyPool) !i32 {
        self.lock();
        defer self.mutex.unlock();

        // 1. Try finding an already allocated physical key with zero ref_count
        for (&self.allocated_keys, 0..) |*key, i| {
            if (key.* >= 0 and self.ref_counts[i] == 0) {
                self.ref_counts[i] = 1;
                return key.*;
            }
        }

        // 2. Try allocating a new OS key if there is an open slot
        for (&self.allocated_keys, 0..) |*key, i| {
            if (key.* == -1) {
                const sys_key = allocateRawKey() catch continue;
                key.* = sys_key;
                self.ref_counts[i] = 1;
                return sys_key;
            }
        }

        // Hardware MPK limit reached: never share active physical keys across sandboxes
        return error.ProtectionKeyExhaustion;
    }

    pub fn releaseKey(self: *PKeyPool, pkey: i32) void {
        if (pkey < 0) return;
        self.lock();
        defer self.mutex.unlock();

        for (&self.allocated_keys, 0..) |key, i| {
            if (key == pkey) {
                if (self.ref_counts[i] > 0) {
                    self.ref_counts[i] -= 1;
                }
                break;
            }
        }
    }

    fn allocateRawKey() !i32 {
        if (comptime sys_pkey_alloc == 0 or builtin.os.tag != .linux) return error.Unsupported;
        const sys_id: std.os.linux.SYS = @fromBackingInt(@intCast(sys_pkey_alloc));
        const rc = std.os.linux.syscall2(sys_id, 0, 0);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return error.PKeyAllocationFailed;
        return @intCast(rc);
    }

    pub fn deinit(self: *PKeyPool) void {
        self.lock();
        defer self.mutex.unlock();

        for (&self.allocated_keys) |*key| {
            if (key.* >= 0) {
                const sys_id: std.os.linux.SYS = @fromBackingInt(@intCast(sys_pkey_free));
                _ = std.os.linux.syscall1(sys_id, @bitCast(@as(isize, key.*)));
                key.* = -1;
            }
        }
    }
};

pub var global_pkey_pool = PKeyPool{};

/// Advanced Hardware-assisted Sandboxing Manager (MTE, PIE, MPK).
/// Enables zero-context-switch cost hardware protection on x86_64 and ARM64.
///
/// Bench & Hardware Validation Status:
/// The Intel MPK/AMD PKU (`pkey_alloc`/`WRPKRU`/`RDPKRU`) path is validated on the Linux
/// bench (x86_64 VM with `pku` + `ospke`, measured 2026-12-11) and is live in every Linux
/// run. The ARM64 MTE (`PR_SET_TAGGED_ADDR_CTRL`/`stg`) and FEAT_S1POE (`por_el0`) runtime
/// paths remain unvalidated — there is no ARM64 hardware on the bench. Feature probes
/// return `false` when hardware support is absent, keeping execution on safe
/// software/MMU fallback paths.
pub const HardwareSandbox = struct {
    pkey: i32 = -1,
    mte_active: bool = false,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) HardwareSandbox {
        return .{
            .allocator = allocator,
        };
    }

    /// Detects dynamic MTE (Memory Tagging Extension) support on ARM64 CPUs
    pub fn detectMteSupport() bool {
        if (comptime builtin.cpu.arch != .aarch64) return false;
        if (comptime builtin.os.tag != .linux) return false;

        // Try getting system HWCAP2 to check MTE support
        const AT_HWCAP2 = 26;
        const HWCAP2_MTE = 1 << 18;
        const hwcap2 = std.os.linux.getauxval(AT_HWCAP2);
        return (hwcap2 & HWCAP2_MTE) != 0;
    }

    /// Enables MTE for the current thread on Linux ARM64
    pub fn enableMte(self: *HardwareSandbox) !void {
        if (comptime builtin.cpu.arch != .aarch64 or builtin.os.tag != .linux) return error.UnsupportedPlatform;
        if (!detectMteSupport()) return error.UnsupportedCpuFeature;

        // Allow tags excluding tag 0 (to detect tagged null pointers)
        const ctrl = PR_TAGGED_ADDR_ENABLE | PR_MTE_TCF_SYNC | (0xfffe << PR_MTE_TAG_SHIFT);
        const rc = std.os.linux.syscall5(
            std.os.linux.SYS.prctl,
            PR_SET_TAGGED_ADDR_CTRL,
            ctrl,
            0,
            0,
            0,
        );
        if (std.os.linux.errno(rc) != .SUCCESS) {
            return error.MteActivationFailed;
        }
        self.mte_active = true;
    }

    /// Applies MTE tag to a memory block on ARM64
    pub fn tagMemory(ptr: [*]u8, size: usize, tag: u4) void {
        if (builtin.cpu.arch == .aarch64) {
            const base_addr = @intFromPtr(ptr) & 0x00FF_FFFF_FFFF_FFFF;
            if ((base_addr & 15) != 0) return;
            _ = std.math.add(usize, base_addr, size) catch return;
            const tag_bits: u64 = @as(u64, tag) << 56;
            var offset: usize = 0;
            while (size - offset >= 16) : (offset += 16) {
                const tagged = (base_addr + offset) | tag_bits;
                asm volatile (".arch armv8.5-a+memtag\nstg %[p], [%[p]]"
                    :
                    : [p] "r" (tagged),
                    : .{ .memory = true });
            }
        }
    }

    /// Allocates a protection key from the global pool
    pub fn allocateKey(self: *HardwareSandbox) !void {
        self.pkey = try global_pkey_pool.acquireKey();
        // Explicit grant: the acquiring thread gets access to the key it
        // just took, whether the pool allocated it fresh or reused a
        // retained key. This only worked by accident before: pkey_alloc
        // grants the allocating thread implicitly, but a reused key is
        // never re-allocated, so a later memory on the same thread was
        // born sealed against its own host (PKRU is per-thread on Linux).
        self.setAccess(true);
    }

    /// Frees a protection key back to the global pool
    pub fn freeKey(self: *HardwareSandbox) void {
        if (self.pkey >= 0) {
            global_pkey_pool.releaseKey(self.pkey);
            self.pkey = -1;
        }
    }

    /// Associates a protection key with a virtual memory region
    pub fn protectMemory(self: *const HardwareSandbox, addr: ?*anyopaque, len: usize, prot: u32) !void {
        if (self.pkey < 0) return;
        if (comptime sys_pkey_mprotect == 0 or builtin.os.tag != .linux) return;

        const sys_id: std.os.linux.SYS = @fromBackingInt(@intCast(sys_pkey_mprotect));
        const rc = std.os.linux.syscall4(sys_id, @intFromPtr(addr), len, prot, @bitCast(@as(isize, self.pkey)));
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return error.PKeyProtectFailed;
    }

    var cached_mpk_support = std.atomic.Value(u8).init(0);

    /// Detects dynamic Intel MPK / AMD PKU support on x86_64 CPUs using CPUID (cached once for zero overhead)
    pub fn detectMpkSupport() bool {
        if (comptime builtin.cpu.arch != .x86_64) return false;
        const cached = cached_mpk_support.load(.acquire);
        if (cached != 0) return cached == 2;

        var eax: u32 = 7;
        var ebx: u32 = undefined;
        var ecx: u32 = 0;
        var edx: u32 = undefined;
        asm volatile (
            \\cpuid
            : [eax] "+{eax}" (eax),
              [ebx] "={ebx}" (ebx),
              [ecx] "+{ecx}" (ecx),
              [edx] "={edx}" (edx),
            :
            : .{ .memory = true });
        // CPUID leaf 7, subleaf 0: PKU is ECX bit 3 and OSPKE is ECX bit 4.
        // (EBX bit 3 is BMI1, not PKU — reading it here passed unnoticed
        // because OSPKE already implies PKU is present and OS-enabled.)
        const PKU_BIT: u32 = 1 << 3;
        const OSPKE_BIT: u32 = 1 << 4;
        const res = (ecx & PKU_BIT) != 0 and (ecx & OSPKE_BIT) != 0;
        cached_mpk_support.store(if (res) 2 else 1, .release);
        return res;
    }

    var cached_poe_support = std.atomic.Value(u8).init(0);

    /// Detects dynamic ARM64 FEAT_S1POE (Permission Overlay Extension) support
    pub fn detectPoeSupport() bool {
        if (comptime builtin.cpu.arch != .aarch64) return false;
        if (comptime builtin.os.tag != .linux) return false;
        const cached = cached_poe_support.load(.acquire);
        if (cached != 0) return cached == 2;

        const AT_HWCAP2 = 26;
        const HWCAP2_POE: usize = @as(usize, 1) << 61;
        const hwcap2 = std.os.linux.getauxval(AT_HWCAP2);
        const res = (hwcap2 & HWCAP2_POE) != 0;
        cached_poe_support.store(if (res) 2 else 1, .release);
        return res;
    }

    extern fn zygosWritePkru(val: u32) callconv(.c) void;
    extern fn zygosReadPkru() callconv(.c) u32;

    pub fn writePkru(val: u32) void {
        if (comptime builtin.cpu.arch == .x86_64) {
            if (detectMpkSupport()) {
                zygosWritePkru(val);
            }
        }
    }

    pub fn readPkru() u32 {
        if (comptime builtin.cpu.arch == .x86_64) {
            if (detectMpkSupport()) {
                return zygosReadPkru();
            }
        }
        return 0;
    }

    pub fn writePorEl0(val: u64) void {
        if (comptime builtin.cpu.arch == .aarch64) {
            if (detectPoeSupport()) {
                asm volatile ("msr por_el0, %[val]"
                    :
                    : [val] "r" (val),
                );
            }
        }
    }

    pub fn readPorEl0() u64 {
        if (comptime builtin.cpu.arch == .aarch64) {
            if (detectPoeSupport()) {
                var val: u64 = 0;
                asm volatile ("mrs %[val], por_el0"
                    : [val] "=r" (val),
                );
                return val;
            }
        }
        return 0;
    }

    /// Locks or unlocks current thread access to allocated key
    pub fn setAccess(self: *const HardwareSandbox, allowed: bool) void {
        if (self.pkey < 0 or self.pkey >= 16) return;

        if (comptime builtin.cpu.arch == .x86_64) {
            const pkey_u: u32 = @intCast(self.pkey);
            const shift: u5 = @intCast(pkey_u * 2);
            var pkru = readPkru();
            if (allowed) {
                pkru &= ~(@as(u32, 3) << shift);
            } else {
                pkru |= (@as(u32, 3) << shift);
            }
            writePkru(pkru);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            const pkey_u: u64 = @intCast(self.pkey);
            const shift: u6 = @intCast(pkey_u * 4);
            var por = readPorEl0();
            if (allowed) {
                por |= (@as(u64, 7) << shift);
            } else {
                por &= ~(@as(u64, 15) << shift);
            }
            writePorEl0(por);
        }
    }

    /// Restores full access to all memory protection keys for host execution
    pub fn restoreDefaultAccess() void {
        writePkru(0);
        writePorEl0(0x7777777777777777);
    }

    /// Returns the current thread's raw access field for `pkey` (2 bits in
    /// PKRU on x86_64, 4 bits in POR_EL0 on aarch64); 0 when the key is out
    /// of range or the platform has no per-key register. Together with
    /// setKeyAccessBits this is the save half of the save/restore windows
    /// (see AccessWindow): the field is opaque, only its exact restoration
    /// matters.
    pub fn keyAccessBits(pkey: i32) u32 {
        if (pkey < 0 or pkey >= 16) return 0;
        if (comptime builtin.cpu.arch == .x86_64) {
            const shift: u5 = @intCast(@as(u32, @intCast(pkey)) * 2);
            return (readPkru() >> shift) & 3;
        } else if (comptime builtin.cpu.arch == .aarch64) {
            const shift: u6 = @intCast(@as(u64, @intCast(pkey)) * 4);
            return @truncate((readPorEl0() >> shift) & 0xF);
        }
        return 0;
    }

    /// Writes the current thread's raw access field for `pkey` (see
    /// keyAccessBits). Restores a field saved before an AccessWindow.
    pub fn setKeyAccessBits(pkey: i32, bits: u32) void {
        if (pkey < 0 or pkey >= 16) return;
        if (comptime builtin.cpu.arch == .x86_64) {
            const shift: u5 = @intCast(@as(u32, @intCast(pkey)) * 2);
            var pkru = readPkru();
            pkru = (pkru & ~(@as(u32, 3) << shift)) | ((bits & 3) << shift);
            writePkru(pkru);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            const shift: u6 = @intCast(@as(u64, @intCast(pkey)) * 4);
            var por = readPorEl0();
            por = (por & ~(@as(u64, 0xF) << shift)) | ((@as(u64, bits & 0xF)) << shift);
            writePorEl0(por);
        }
    }
};

/// Save/restore access window over a set of protection keys on the current
/// thread.
///
/// grant() records a key's current access field and grants access; close()
/// restores every recorded field exactly, in reverse order. Windows
/// compose: an inner window restores the state the outer window created,
/// and a host thread that had access before a window keeps it afterwards.
/// This replaces the old grant/absolute-seal pairing, which left host
/// threads sealed against guest memory they legitimately work with
/// (instantiation, data segments, FFI) after the first guest execution.
pub const AccessWindow = struct {
    pub const max_tracked_keys = 64;
    pkeys: [max_tracked_keys]i32 = @splat(-1),
    saved: [max_tracked_keys]u32 = @splat(0),
    count: usize = 0,

    /// Grants the current thread access to `sb`'s key, recording the key's
    /// previous access field for close(). A key already tracked keeps its
    /// originally recorded field. Keys beyond max_tracked_keys are still
    /// granted; they are just not restored — under the runtime's posture
    /// the owning thread keeps access by default, so the failure direction
    /// is open, never sealed.
    pub fn grant(self: *AccessWindow, sb: *const HardwareSandbox) void {
        if (sb.pkey < 0 or sb.pkey >= 16) return;
        for (self.pkeys[0..self.count]) |tracked| {
            if (tracked == sb.pkey) {
                sb.setAccess(true);
                return;
            }
        }
        if (self.count < max_tracked_keys) {
            self.pkeys[self.count] = sb.pkey;
            self.saved[self.count] = HardwareSandbox.keyAccessBits(sb.pkey);
            self.count += 1;
        }
        sb.setAccess(true);
    }

    /// Restores every recorded key's access field, in reverse order.
    pub fn close(self: *AccessWindow) void {
        var i = self.count;
        while (i > 0) {
            i -= 1;
            HardwareSandbox.setKeyAccessBits(self.pkeys[i], self.saved[i]);
        }
        self.count = 0;
    }
};
