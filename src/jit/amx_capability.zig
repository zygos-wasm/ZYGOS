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
//!
//! The final layer is execution itself. Every announced layer passed
//! on the cycle-90 CI runner and LDTILECFG still raised #GP, so
//! `detect` reports the capability usable only once the AMX
//! instruction sequence has actually run to completion on this host,
//! proven by the once-per-process probe in `probeExecution`. A host is
//! classified by what it does, not by what it announces.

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

/// One detection result: CPU features, OS-enabled tile state, OS
/// permission and the execution proof, kept separate so each layer can
/// be inspected and the decision stays a pure function of the four.
pub const Capability = struct {
    cpu: CpuFeatures = .{},
    /// XCR0 bits 17 (XTILECFG) and 18 (XTILEDATA) both set: the OS has
    /// enabled tile state for this thread.
    tile_state_enabled: bool = false,
    /// The OS granted this process permission to use tile data state
    /// (Linux `arch_prctl(ARCH_REQ_XCOMP_PERM)`).
    os_permission: bool = false,
    /// The AMX instruction sequence ran to completion on this host
    /// under the execution probe: the machine does not merely announce
    /// the capability, it delivers it.
    execution_proven: bool = false,

    /// True only when every layer the AMX instructions need is present:
    /// the CPU features the emitted instructions use (TILE and BF16),
    /// OS-enabled tile state, OS permission, and the execution proof.
    pub fn usable(self: Capability) bool {
        return self.cpu.tile and self.cpu.bf16 and self.tile_state_enabled and self.os_permission and self.execution_proven;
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
    var cap = Capability{ .cpu = cpu };
    // Permission before the tile-state read: a granted request is what
    // sets XTILEDATA in this thread's XCR0, so reading XCR0 first (the
    // previous order) reported the state disabled on the first call a
    // thread made even on a host with genuine AMX.
    cap.os_permission = requestOsPermission();
    cap.tile_state_enabled = tileStateEnabled();
    // The probe runs only once every announced layer already passes;
    // anywhere else the answer is "not usable" without executing.
    if (cap.cpu.tile and cap.cpu.bf16 and cap.tile_state_enabled and cap.os_permission) {
        cap.execution_proven = probeExecution();
    }
    return cap;
}

// ---------------------------------------------------------------------
// Execution probe
//
// Bits describe a machine; only execution proves it. Once per process,
// the first caller whose announced layers all pass runs the sequence
// the GEMM path starts with (LDTILECFG with the engine's tile geometry,
// TILEZERO, TILERELEASE) under a temporary signal disposition that
// recovers from the fault the sequence raises on a host that announces
// AMX but cannot execute it (#UD reaches the process as SIGILL, #GP as
// SIGSEGV). The verdict is cached for the rest of the process: tile
// execution is a property of the host and its hypervisor, identical on
// every vCPU, while the per-thread layers above are still re-read on
// every detection.
//
// The probe handler claims a fault only while the probing thread is
// armed; any other fault is forwarded to the disposition it replaced,
// so the trap handlers the runtime installs for guest code observe
// exactly the behaviour they would have had without the probe.

const probe_supported = builtin.os.tag == .linux and builtin.cpu.arch == .x86_64;

const ProbeState = enum(u8) { not_run, running, proven, not_proven };

var probe_state: std.atomic.Value(ProbeState) = .init(.not_run);
threadlocal var probe_jmp_buf: probe_c.sigjmp_buf = undefined;
threadlocal var probe_armed: bool = false;
var probe_prev_ill: std.posix.Sigaction = undefined;
var probe_prev_segv: std.posix.Sigaction = undefined;

const probe_c = struct {
    pub const sigjmp_buf = [64]u64;
    pub extern "c" fn __sigsetjmp(env: *sigjmp_buf, savemask: c_int) c_int;
    pub extern "c" fn siglongjmp(env: *sigjmp_buf, val: c_int) noreturn;
};

/// The 64-byte TILECFG image the probe loads: palette 1 with tiles
/// 0-2 at 16 rows x 64 bytes per row, the geometry the GEMM path loads
/// through the engine's tile configuration. The architectural layout
/// (Intel SDM, LDTILECFG) places colsb at byte 16 and rows at byte 48
/// with every reserved byte zero; the directed guard test pins this
/// image byte for byte against the engine's configuration struct.
pub fn probeTileConfig() [64]u8 {
    var cfg: [64]u8 = @splat(0);
    cfg[0] = 1; // palette_id: palette 1
    for (0..3) |t| {
        std.mem.writeInt(u16, cfg[16 + 2 * t ..][0..2], 64, .little);
        cfg[48 + t] = 16;
    }
    return cfg;
}

const amx_asm = struct {
    extern fn zygosAmxLoadTileConfig(config: *const [64]u8) callconv(.c) void;
    extern fn zygosAmxTileZero() callconv(.c) void;
    extern fn zygosAmxReleaseTiles() callconv(.c) void;
};

fn probeSequence() void {
    const cfg = probeTileConfig();
    // The AMX instruction encodings live in src/vm/traps_x86_64.S with
    // the rest of the engine's AMX helpers: LDTILECFG with the probe
    // configuration, TILEZERO tmm0, TILERELEASE.
    amx_asm.zygosAmxLoadTileConfig(&cfg);
    amx_asm.zygosAmxTileZero();
    amx_asm.zygosAmxReleaseTiles();
}

fn probeSignalHandler(sig: std.posix.SIG, info: *const std.posix.siginfo_t, ctx: ?*const anyopaque) callconv(.c) void {
    if (probe_armed) {
        probe_c.siglongjmp(&probe_jmp_buf, 1);
    }
    const prev = if (sig == std.posix.SIG.ILL) &probe_prev_ill else &probe_prev_segv;
    chainPrevious(prev, sig, info, ctx);
}

/// Forwards a fault that is not the probe's to the disposition the
/// probe replaced, with the semantics that disposition would have had
/// on its own: ignored stays ignored, a handler is invoked, and the
/// default disposition is restored so the faulting instruction
/// re-executes into the default action.
fn chainPrevious(prev: *const std.posix.Sigaction, sig: std.posix.SIG, info: *const std.posix.siginfo_t, ctx: ?*const anyopaque) void {
    const raw: usize = if (prev.handler.handler) |h| @intFromPtr(h) else 0;
    if (raw == 1) return; // SIG_IGN
    if (raw == 0) {
        // SIG_DFL
        const dfl: std.posix.Sigaction = .{
            .handler = .{ .handler = null },
            .mask = std.mem.zeroes(std.posix.sigset_t),
            .flags = 0,
        };
        std.posix.sigaction(sig, &dfl, null);
        return;
    }
    const flags_u: usize = @intCast(prev.flags);
    if ((flags_u & @as(usize, @intCast(std.posix.SA.SIGINFO))) != 0) {
        if (prev.handler.sigaction) |h| h(sig, info, @constCast(ctx));
    } else {
        if (prev.handler.handler) |h| h(sig);
    }
}

fn runProbeProtected() bool {
    const act: std.posix.Sigaction = .{
        .handler = .{ .sigaction = &probeSignalHandler },
        .mask = std.mem.zeroes(std.posix.sigset_t),
        .flags = std.posix.SA.SIGINFO,
    };
    std.posix.sigaction(std.posix.SIG.ILL, &act, &probe_prev_ill);
    std.posix.sigaction(std.posix.SIG.SEGV, &act, &probe_prev_segv);
    probe_armed = true;
    const jumped = probe_c.__sigsetjmp(&probe_jmp_buf, 1);
    var completed = false;
    if (jumped == 0) {
        probeSequence();
        completed = true;
    }
    probe_armed = false;
    std.posix.sigaction(std.posix.SIG.ILL, &probe_prev_ill, null);
    std.posix.sigaction(std.posix.SIG.SEGV, &probe_prev_segv, null);
    return completed;
}

/// Runs the AMX instruction sequence once per process, under the
/// recoverable fault context above, and reports whether it completed.
/// Later calls return the cached verdict. Only Linux on x86_64 has a
/// probe; elsewhere the execution layer is never proven, which keeps
/// the hardware path off (the OS-permission layer already reports
/// false there as well).
pub fn probeExecution() bool {
    if (comptime !probe_supported) return false;
    while (true) {
        switch (probe_state.load(.acquire)) {
            .proven => return true,
            .not_proven => return false,
            // The probing thread cannot leave this state behind: the
            // sequence either completes or its fault is recovered by
            // the probe handler, and a fatal signal would take the
            // whole process with it.
            .running => std.atomic.spinLoopHint(),
            .not_run => {
                if (probe_state.cmpxchgStrong(.not_run, .running, .acq_rel, .acquire) == null) {
                    const ok = runProbeProtected();
                    probe_state.store(if (ok) .proven else .not_proven, .release);
                    return ok;
                }
            },
        }
    }
}
